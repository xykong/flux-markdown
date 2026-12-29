import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import { TextDecoder, TextEncoder } from 'util';
import vm from 'vm';
import ts from 'typescript';

function sha256(buf: Buffer): string {
    return crypto.createHash('sha256').update(buf).digest('hex');
}

export async function verifyPackagedTypstArtifacts(
    assetsDir: string,
    expectedSources: {
        compilerWasm: Buffer;
        rendererWasm: Buffer;
        mathFont: Buffer;
        textFont: Buffer;
    }
): Promise<void> {
    const assets = fs.readdirSync(assetsDir);

    const compilerWasm = assets.find(name => /typst_ts_web_compiler.*\.wasm$/i.test(name));
    const rendererWasm = assets.find(name => /typst_ts_renderer.*\.wasm$/i.test(name));
    const mathFont = assets.find(name => /NewCMMath-Regular.*\.otf$/i.test(name));
    const textFont = assets.find(name => /NewCM10-Regular.*\.otf$/i.test(name));

    if (!compilerWasm || !rendererWasm || compilerWasm === rendererWasm) {
        throw new Error('Missing or non-distinct Typst WASM assets');
    }
    if (!mathFont || !textFont || mathFont === textFont) {
        throw new Error('Missing or non-distinct NewCM OTF font assets');
    }

    const compilerBytes = fs.readFileSync(path.join(assetsDir, compilerWasm));
    const rendererBytes = fs.readFileSync(path.join(assetsDir, rendererWasm));
    const mathFontBytes = fs.readFileSync(path.join(assetsDir, mathFont));
    const textFontBytes = fs.readFileSync(path.join(assetsDir, textFont));

    // Validate complete WebAssembly binary structure (not just 4-byte magic) AND exact byte-for-byte
    // equality against locked source inputs so truncated/swapped/duplicated assets always fail (W17-14).
    if (!WebAssembly.validate(compilerBytes)) {
        throw new Error(`Invalid WebAssembly binary: ${compilerWasm}`);
    }
    if (!WebAssembly.validate(rendererBytes)) {
        throw new Error(`Invalid WebAssembly binary: ${rendererWasm}`);
    }
    if (sha256(compilerBytes) !== sha256(expectedSources.compilerWasm) || !compilerBytes.equals(expectedSources.compilerWasm)) {
        throw new Error(`Emitted ${compilerWasm} differs from locked compiler WASM source`);
    }
    if (sha256(rendererBytes) !== sha256(expectedSources.rendererWasm) || !rendererBytes.equals(expectedSources.rendererWasm)) {
        throw new Error(`Emitted ${rendererWasm} differs from locked renderer WASM source`);
    }
    if (sha256(compilerBytes) === sha256(rendererBytes)) {
        throw new Error('Compiler and renderer WASM bytes must be distinct');
    }
    if (sha256(mathFontBytes) !== sha256(expectedSources.mathFont) || !mathFontBytes.equals(expectedSources.mathFont)) {
        throw new Error(`Emitted ${mathFont} differs from locked NewCMMath-Regular.otf source`);
    }
    if (sha256(textFontBytes) !== sha256(expectedSources.textFont) || !textFontBytes.equals(expectedSources.textFont)) {
        throw new Error(`Emitted ${textFont} differs from locked NewCM10-Regular.otf source`);
    }
    if (sha256(mathFontBytes) === sha256(textFontBytes)) {
        throw new Error('Math and text OTF font bytes must be distinct');
    }

    const typstChunk = assets.find(name => /^typst-native-(?!worker-).*\.js$/i.test(name))
        ?? assets.find(name => /typst-native.*\.js$/i.test(name));
    if (!typstChunk) {
        throw new Error('Missing typst-native JS chunk');
    }
    const chunkText = fs.readFileSync(path.join(assetsDir, typstChunk), 'utf8');
    for (const ref of [compilerWasm, rendererWasm, mathFont, textFont]) {
        if (!chunkText.includes(ref)) {
            throw new Error(`typst-native chunk does not reference ${ref}`);
        }
    }

    // W26-14: Execute the emitted typst-native chunk inside an isolated VM context with stubbed
    // TypstSnippet & module loaders so lexical scopes, parameter remapping, and runtime
    // `new URL(..., import.meta.url).href` resolution are verified directly (no identifier guessing).
    const chunkBaseUrl = `https://bundle.test/assets/${typstChunk}`;
    const docBaseUrl = 'https://bundle.test/';
    const resolveAssetPathname = (rawUrl: unknown, base: string): string | null => {
        if (typeof rawUrl !== 'string') return null;
        try {
            const parsed = new URL(rawUrl, base);
            if (parsed.origin !== 'https://bundle.test') return null;
            return parsed.pathname;
        } catch {
            return null;
        }
    };

    // W27-12: Track distinct sentinel plugin objects per TypstSnippet instance so discarded factory
    // calls or plugins installed on a different instance are rejected!
    interface DisableFontsSentinel { __fluxDisableDefaultFonts: true }
    interface PreloadFontsSentinel { __fluxPreloadFonts: unknown[] }
    const isDisableSentinel = (v: unknown): v is DisableFontsSentinel =>
        typeof v === 'object' && v !== null && (v as DisableFontsSentinel).__fluxDisableDefaultFonts === true;
    const isPreloadSentinel = (v: unknown): v is PreloadFontsSentinel =>
        typeof v === 'object' && v !== null && Array.isArray((v as PreloadFontsSentinel).__fluxPreloadFonts);

    interface SvgCallSnapshot {
        compiler?: unknown;
        renderer?: unknown;
        usedDisableDefaultFonts: boolean;
        usedPreloadFonts: unknown[][];
    }
    const instances: StubTypstSnippet[] = [];
    const svgSnapshots: SvgCallSnapshot[] = [];

    class StubTypstSnippet {
        compiler?: unknown;
        renderer?: unknown;
        usedDisableDefaultFonts = false;
        usedPreloadFonts: unknown[][] = [];

        constructor() {
            instances.push(this);
        }
        static disableDefaultFontAssets(): DisableFontsSentinel {
            return { __fluxDisableDefaultFonts: true };
        }
        static preloadFonts(list: unknown[]): PreloadFontsSentinel {
            return { __fluxPreloadFonts: Array.isArray(list) ? list : [] };
        }
        use(...args: unknown[]): void {
            for (const arg of args) {
                if (isDisableSentinel(arg)) this.usedDisableDefaultFonts = true;
                if (isPreloadSentinel(arg)) this.usedPreloadFonts.push(arg.__fluxPreloadFonts);
            }
        }
        setCompilerInitOptions(opts: { getModule?: () => unknown }): void {
            this.compiler = typeof opts?.getModule === 'function' ? opts.getModule() : undefined;
        }
        setRendererInitOptions(opts: { getModule?: () => unknown }): void {
            this.renderer = typeof opts?.getModule === 'function' ? opts.getModule() : undefined;
        }
        async svg(): Promise<string> {
            // W29-15: Snapshot bindings at the exact moment `svg()` runs so post-render mutations
            // on the same snippet instance cannot retroactively satisfy resource configuration checks.
            svgSnapshots.push({
                compiler: this.compiler,
                renderer: this.renderer,
                usedDisableDefaultFonts: this.usedDisableDefaultFonts,
                usedPreloadFonts: this.usedPreloadFonts.map(group => [...group]),
            });
            return '<svg width="10" height="10"></svg>';
        }
    }

    // Rewrite ESM static imports/exports and `import.meta.url` for isolated vm execution.
    let runnable = chunkText.replace(/\bimport\.meta\.url\b/g, JSON.stringify(chunkBaseUrl));
    runnable = runnable.replace(
        /\bimport\s*\{([^}]*)\}\s*from\s*["'][^"']+["']\s*;?/g,
        (_m, specs: string) => {
            const decls = specs.split(',').map(s => s.trim()).filter(Boolean).map(spec => {
                const parts = spec.split(/\s+as\s+/);
                const orig = parts[0].trim();
                const local = (parts[1] ?? parts[0]).trim();
                if (orig === '_' || /preload/i.test(orig)) {
                    return `const ${local} = async (fn) => await fn();`;
                }
                return `const ${local} = (x) => x;`;
            });
            return decls.join('\n');
        }
    );
    runnable = runnable.replace(/\bimport\s*\(\s*([^)]+)\s*\)/g, '__fluxDynImport($1)');
    runnable = runnable.replace(
        /\bexport\s*\{([^}]*)\}\s*;?/g,
        (_m, specs: string) => {
            const assigns = specs.split(',').map(s => s.trim()).filter(Boolean).map(spec => {
                const parts = spec.split(/\s+as\s+/);
                const local = parts[0].trim();
                const exported = (parts[1] ?? parts[0]).trim();
                return `__fluxExports[${JSON.stringify(exported)}] = ${local};`;
            });
            return assigns.join('\n');
        }
    );

    // WR-14 & WR-04: Resolve dynamic import specifiers against the real emitted assets directory,
    // actually transpile and evaluate the target ESM module in an isolated sandbox, and verify
    // that the resolved `TypstSnippet` binding (direct or on a Rollup Module namespace) is a real
    // constructible function exposing the required static and instance methods BEFORE substituting
    // `StubTypstSnippet` for resource-binding instrumentation.
    const isValidTypstSnippetCtor = (candidate: unknown): boolean => {
        if (typeof candidate !== 'function') return false;
        const fn = candidate as unknown as Record<string, unknown> & { prototype?: Record<string, unknown> };
        const proto = fn.prototype;
        if (!proto || typeof proto !== 'object') return false;
        const hasStaticMethods =
            typeof fn.disableDefaultFontAssets === 'function'
            && typeof fn.preloadFonts === 'function';
        const hasProtoMethods =
            typeof proto.use === 'function'
            && typeof proto.setCompilerInitOptions === 'function'
            && typeof proto.setRendererInitOptions === 'function'
            && typeof proto.svg === 'function';
        if (!hasStaticMethods || !hasProtoMethods) return false;
        try {
            const probe = Reflect.construct(candidate as new (...args: unknown[]) => unknown, []);
            return probe !== null && typeof probe === 'object';
        } catch {
            return false;
        }
    };

    const workerExecutions: Array<{
        compilerUrl?: string;
        rendererUrl?: string;
        mathFontUrl?: string;
        textFontUrl?: string;
        fetchedPaths: Set<string | null>;
        readBodyPaths: Set<string>;
        instantiatedWasmHashes: Set<string>;
        usedOnlyLocalAssets: boolean;
        svg: string;
    }> = [];

    const createVmWorkerClass = () => {
        return class EmittedTypstVmWorker {
            private terminated = false;
            private readonly listeners: Record<string, Set<(evt: unknown) => void>> = {
                message: new Set(),
                error: new Set(),
            };
            private readonly workerSelf: Record<string, unknown>;
            private readonly fetchedUrls: string[] = [];
            private readonly readBodyPaths = new Set<string>();
            private readonly instantiatedWasmHashes = new Set<string>();

            constructor(scriptUrlInput: unknown) {
                const rawUrl = String(scriptUrlInput ?? '');
                const parsed = new URL(rawUrl, chunkBaseUrl);
                if (parsed.origin !== 'https://bundle.test' || !parsed.pathname.startsWith('/assets/')) {
                    throw new Error(`Worker script escaped assets directory: ${rawUrl}`);
                }
                const workerRel = parsed.pathname.slice('/assets/'.length);
                const workerPath = path.join(assetsDir, workerRel);
                if (!fs.existsSync(workerPath) || !fs.statSync(workerPath).isFile()) {
                    throw new Error(`Emitted worker bundle does not exist: ${workerRel}`);
                }
                const workerSource = fs.readFileSync(workerPath, 'utf8');
                const emitToHost = (type: 'message' | 'error', evt: unknown) => {
                    if (this.terminated) return;
                    for (const fn of Array.from(this.listeners[type])) {
                        fn(evt);
                    }
                };
                const readBodyPaths = this.readBodyPaths;
                const instantiatedWasmHashes = this.instantiatedWasmHashes;
                const { types: nodeTypes } = require('util') as typeof import('util');
                const recordWasmBytes = (source: unknown) => {
                    let buf: Buffer | null = null;
                    if (nodeTypes.isAnyArrayBuffer(source)) {
                        buf = Buffer.from(source as ArrayBuffer);
                    } else if (nodeTypes.isArrayBufferView(source)) {
                        const view = source as ArrayBufferView;
                        buf = Buffer.from(view.buffer, view.byteOffset, view.byteLength);
                    }
                    if (buf && buf.byteLength >= 8) {
                        instantiatedWasmHashes.add(crypto.createHash('sha256').update(buf).digest('hex'));
                    }
                };
                class VmResponse {
                    readonly ok = true;
                    readonly status = 200;
                    readonly url: string;
                    readonly headers: { get: (name: string) => string | null };
                    private readonly rawBytes: Buffer;
                    constructor(rawBytes: Buffer, url: string, contentType: string) {
                        this.rawBytes = rawBytes;
                        this.url = url;
                        const map = new Map<string, string>([['content-type', contentType]]);
                        this.headers = { get: (name: string) => map.get(name.toLowerCase()) ?? null };
                    }
                    private markRead() {
                        const resolved = resolveAssetPathname(this.url, docBaseUrl);
                        if (resolved) readBodyPaths.add(resolved);
                    }
                    async arrayBuffer(): Promise<ArrayBuffer> {
                        this.markRead();
                        return this.rawBytes.buffer.slice(
                            this.rawBytes.byteOffset,
                            this.rawBytes.byteOffset + this.rawBytes.byteLength
                        ) as ArrayBuffer;
                    }
                    async bytes(): Promise<Uint8Array> {
                        return new Uint8Array(await this.arrayBuffer());
                    }
                    async text(): Promise<string> {
                        this.markRead();
                        return this.rawBytes.toString('utf8');
                    }
                }
                const workerFetch = async (input: unknown): Promise<VmResponse> => {
                    const urlStr = typeof input === 'string'
                        ? input
                        : (input instanceof URL ? input.href : String((input as { url?: unknown })?.url ?? input));
                    this.fetchedUrls.push(urlStr);
                    const reqUrl = new URL(urlStr, parsed.href);
                    if (reqUrl.origin !== 'https://bundle.test' || !reqUrl.pathname.startsWith('/assets/')) {
                        throw new Error(`Unexpected external fetch inside emitted Typst worker: ${urlStr}`);
                    }
                    const rel = reqUrl.pathname.slice('/assets/'.length);
                    const filePath = path.join(assetsDir, rel);
                    if (!fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
                        throw new Error(`Missing local asset fetched by Typst worker: ${rel}`);
                    }
                    const bytes = fs.readFileSync(filePath);
                    const contentType = rel.endsWith('.wasm')
                        ? 'application/wasm'
                        : (rel.endsWith('.otf') ? 'font/otf' : 'application/octet-stream');
                    return new VmResponse(bytes, reqUrl.href, contentType);
                };

                const workerSelf: Record<string, unknown> = {
                    location: { href: parsed.href },
                    onmessage: null,
                    postMessage: (payload: unknown) => {
                        emitToHost('message', { data: payload });
                    },
                };
                this.workerSelf = workerSelf;
                const TrackedWasmModule = new Proxy(WebAssembly.Module, {
                    construct(target, args, newTarget) {
                        recordWasmBytes(args[0]);
                        return Reflect.construct(target, args, newTarget);
                    },
                });
                const workerWebAssembly = {
                    Module: TrackedWasmModule,
                    Instance: WebAssembly.Instance,
                    Memory: WebAssembly.Memory,
                    Table: WebAssembly.Table,
                    Global: WebAssembly.Global,
                    CompileError: WebAssembly.CompileError,
                    LinkError: WebAssembly.LinkError,
                    RuntimeError: WebAssembly.RuntimeError,
                    validate: WebAssembly.validate.bind(WebAssembly),
                    compile: async (bytes: BufferSource) => {
                        recordWasmBytes(bytes);
                        return WebAssembly.compile(bytes);
                    },
                    instantiate: async (src: BufferSource | WebAssembly.Module, imports?: WebAssembly.Imports) => {
                        if (!(src instanceof WebAssembly.Module)) recordWasmBytes(src);
                        return WebAssembly.instantiate(src as never, imports);
                    },
                    compileStreaming: async (src: Promise<VmResponse> | VmResponse) => {
                        const ab = await (await src).arrayBuffer();
                        recordWasmBytes(ab);
                        return WebAssembly.compile(ab);
                    },
                    instantiateStreaming: async (src: Promise<VmResponse> | VmResponse, imports?: WebAssembly.Imports) => {
                        const ab = await (await src).arrayBuffer();
                        recordWasmBytes(ab);
                        return WebAssembly.instantiate(ab, imports);
                    },
                };
                const workerContext: Record<string, unknown> = {
                    self: workerSelf,
                    globalThis: undefined,
                    URL,
                    Response: VmResponse,
                    WebAssembly: workerWebAssembly,
                    Promise,
                    Error,
                    TypeError,
                    RangeError,
                    Number,
                    String,
                    Boolean,
                    Array,
                    Object,
                    Map,
                    Set,
                    WeakMap,
                    WeakSet,
                    Symbol,
                    Reflect,
                    Math,
                    Date,
                    JSON,
                    RegExp,
                    Uint8Array,
                    Int8Array,
                    Uint16Array,
                    Int16Array,
                    Uint32Array,
                    Int32Array,
                    Float32Array,
                    Float64Array,
                    BigInt64Array,
                    BigUint64Array,
                    DataView,
                    ArrayBuffer,
                    TextEncoder,
                    TextDecoder,
                    AbortController,
                    console,
                    setTimeout,
                    clearTimeout,
                    setInterval,
                    clearInterval,
                    performance: globalThis.performance,
                    crypto: globalThis.crypto ?? { getRandomValues: (arr: NodeJS.ArrayBufferView) => crypto.randomFillSync(arr) },
                    fetch: workerFetch,
                };
                workerContext.globalThis = workerContext;
                vm.runInNewContext(workerSource, workerContext, { timeout: 10_000, filename: workerRel });
                if (typeof workerSelf.onmessage !== 'function') {
                    throw new Error(`Emitted Typst worker ${workerRel} did not register self.onmessage`);
                }
            }

            addEventListener(type: string, listener: (evt: unknown) => void): void {
                this.listeners[type]?.add(listener);
            }

            removeEventListener(type: string, listener: (evt: unknown) => void): void {
                this.listeners[type]?.delete(listener);
            }

            terminate(): void {
                this.terminated = true;
            }

            postMessage(message: unknown): void {
                if (this.terminated) return;
                const req = message as {
                    id?: number;
                    compilerWasmUrl?: string;
                    rendererWasmUrl?: string;
                    mathFontUrl?: string;
                    textFontUrl?: string;
                };
                const origPost = this.workerSelf.postMessage as (payload: unknown) => void;
                this.workerSelf.postMessage = (payload: unknown) => {
                    const res = payload as { ok?: boolean; svg?: string };
                    if (res?.ok && typeof res.svg === 'string') {
                        const fetchedPaths = new Set(this.fetchedUrls.map(u => resolveAssetPathname(u, docBaseUrl)));
                        const usedOnlyLocalAssets = this.fetchedUrls.every(
                            u => resolveAssetPathname(u, docBaseUrl)?.startsWith('/assets/')
                        );
                        workerExecutions.push({
                            compilerUrl: req.compilerWasmUrl,
                            rendererUrl: req.rendererWasmUrl,
                            mathFontUrl: req.mathFontUrl,
                            textFontUrl: req.textFontUrl,
                            fetchedPaths,
                            readBodyPaths: new Set(this.readBodyPaths),
                            instantiatedWasmHashes: new Set(this.instantiatedWasmHashes),
                            usedOnlyLocalAssets,
                            svg: res.svg,
                        });
                    }
                    origPost(payload);
                };
                (this.workerSelf.onmessage as (evt: { data: unknown }) => void)({ data: message });
            }
        };
    };
    const EmittedTypstVmWorker = createVmWorkerClass();

    const evaluatedDepCache = new Map<string, Record<string, unknown>>();
    const evaluateEmittedAssetModule = (relName: string): Record<string, unknown> => {
        const cached = evaluatedDepCache.get(relName);
        if (cached) return cached;
        const targetPath = path.join(assetsDir, relName);
        if (!fs.existsSync(targetPath) || !fs.statSync(targetPath).isFile()) {
            throw new Error(`Dynamic import target does not exist in emitted assets: ${relName}`);
        }
        const targetSource = fs.readFileSync(targetPath, 'utf8');
        const moduleUrl = `https://bundle.test/assets/${relName}`;
        const prepped = targetSource.replace(/\bimport\.meta\.url\b/g, JSON.stringify(moduleUrl));
        const transpiled = ts.transpileModule(prepped, {
            compilerOptions: {
                module: ts.ModuleKind.CommonJS,
                target: ts.ScriptTarget.ES2022,
                allowJs: true,
                esModuleInterop: false,
            },
            fileName: relName,
        }).outputText;
        const moduleExports: Record<string, unknown> = {};
        const moduleObj = { exports: moduleExports };
        evaluatedDepCache.set(relName, moduleExports);
        const localRequire = (reqSpec: string): Record<string, unknown> => {
            const parsed = new URL(reqSpec, moduleUrl);
            if (parsed.origin !== 'https://bundle.test' || !parsed.pathname.startsWith('/assets/')) {
                throw new Error(`Unexpected dependency import in ${relName}: ${reqSpec}`);
            }
            const depRel = parsed.pathname.slice('/assets/'.length);
            const depPath = path.join(assetsDir, depRel);
            if (fs.existsSync(depPath) && fs.statSync(depPath).isFile()) {
                return evaluateEmittedAssetModule(depRel);
            }
            // Minimal Vite preload helper fallback for synthetic single-file test fixtures.
            return { _: async (fn: () => Promise<unknown>) => await fn() };
        };
        const depSandbox: Record<string, unknown> = {
            exports: moduleExports,
            module: moduleObj,
            require: localRequire,
            URL,
            Promise,
            Error,
            TypeError,
            Number,
            String,
            Array,
            Object,
            Map,
            Set,
            Symbol,
            Reflect,
            Uint8Array,
            ArrayBuffer,
            TextEncoder,
            TextDecoder,
            AbortController,
            console,
            setTimeout,
            clearTimeout,
            setInterval,
            clearInterval,
            Worker: EmittedTypstVmWorker,
            window: {},
            self: {},
            globalThis: undefined,
            fetch: () => Promise.reject(new Error('Unexpected fetch during static export check')),
        };
        depSandbox.globalThis = depSandbox;
        vm.runInNewContext(transpiled, depSandbox, { timeout: 2000, filename: relName });
        const finalExports = (moduleObj.exports && typeof moduleObj.exports === 'object')
            ? (moduleObj.exports as Record<string, unknown>)
            : moduleExports;
        evaluatedDepCache.set(relName, finalExports);
        return finalExports;
    };

    const resolveDynamicImport = async (specifier: unknown): Promise<Record<string, unknown>> => {
        if (typeof specifier !== 'string' || !specifier.trim()) {
            throw new Error(`Invalid dynamic import specifier: ${String(specifier)}`);
        }
        let resolvedPathname: string;
        try {
            const parsed = new URL(specifier, chunkBaseUrl);
            if (parsed.origin !== 'https://bundle.test' || !parsed.pathname.startsWith('/assets/')) {
                throw new Error(`Dynamic import escaped assets directory: ${specifier}`);
            }
            resolvedPathname = parsed.pathname;
        } catch (err) {
            throw new Error(`Failed to resolve dynamic import ${specifier}: ${String(err)}`);
        }
        const relName = resolvedPathname.slice('/assets/'.length);
        if (!relName || relName.includes('/') || relName.includes('\\') || relName === '.' || relName === '..') {
            throw new Error(`Unexpected dynamic import target: ${specifier}`);
        }
        const evaluated = evaluateEmittedAssetModule(relName);
        const mod: Record<string, unknown> = {};
        if (Object.prototype.hasOwnProperty.call(evaluated, 'TypstSnippet')) {
            if (!isValidTypstSnippetCtor(evaluated.TypstSnippet)) {
                throw new Error(`Dynamic import target ${relName} exported an unusable TypstSnippet binding`);
            }
            mod.TypstSnippet = StubTypstSnippet;
        }
        for (const [exportedName, exportedValue] of Object.entries(evaluated)) {
            if (exportedName === 'TypstSnippet') continue;
            if (
                exportedValue
                && typeof exportedValue === 'object'
                && Object.prototype.hasOwnProperty.call(exportedValue, 'TypstSnippet')
            ) {
                const nsCandidate = (exportedValue as Record<string, unknown>).TypstSnippet;
                if (!isValidTypstSnippetCtor(nsCandidate)) {
                    throw new Error(`Dynamic import target ${relName} namespace ${exportedName} exported an unusable TypstSnippet binding`);
                }
                mod[exportedName] = { ...(exportedValue as Record<string, unknown>), TypstSnippet: StubTypstSnippet };
            }
        }
        if (Object.keys(mod).length === 0) {
            if (typeof evaluated.default === 'function') {
                return { default: evaluated.default };
            }
            throw new Error(`Dynamic import target ${relName} does not export TypstSnippet`);
        }
        return mod;
    };

    const createMinimalSvgDocument = () => ({
        createElement(tag: string) {
            if (tag.toLowerCase() !== 'template') {
                throw new Error(`Unexpected document.createElement(${tag}) in typst-native chunk`);
            }
            let rawHtml = '';
            return {
                get innerHTML() { return rawHtml; },
                set innerHTML(val: string) { rawHtml = String(val ?? ''); },
                content: {
                    querySelector(selector: string) {
                        if (selector !== 'svg') return null;
                        if (!/<svg\b/i.test(rawHtml)) return null;
                        const styleObj: Record<string, string> = {};
                        const widthMatch = /\b(?:data-width|width)="([^"]+)"/i.exec(rawHtml);
                        return {
                            style: styleObj,
                            querySelectorAll() { return []; },
                            getAttribute(attr: string) {
                                if (attr === 'data-width' || attr === 'width') return widthMatch?.[1] ?? '11';
                                return null;
                            },
                            get outerHTML() { return rawHtml; },
                        };
                    },
                },
            };
        },
    });

    const fluxExports: Record<string, unknown> = {};
    const sandbox: Record<string, unknown> = {
        URL,
        Promise,
        Error,
        TypeError,
        Number,
        String,
        Array,
        Object,
        Map,
        Set,
        AbortController,
        setTimeout,
        clearTimeout,
        setInterval,
        clearInterval,
        Worker: EmittedTypstVmWorker,
        document: { ...createMinimalSvgDocument(), baseURI: docBaseUrl },
        window: { location: { href: docBaseUrl } },
        __fluxExports: fluxExports,
        __fluxDynImport: resolveDynamicImport,
    };
    vm.runInNewContext(runnable, sandbox, { timeout: 2000 });

    const expectedCompilerPath = `/assets/${compilerWasm}`;
    const expectedRendererPath = `/assets/${rendererWasm}`;
    const expectedMathFontPath = `/assets/${mathFont}`;
    const expectedTextFontPath = `/assets/${textFont}`;

    // W28-17, WR-14 & R59 W-F15: Always invoke the exported `renderTypstViaNative` entry point,
    // propagate any runtime exception, verify usable `<svg` output, and verify real WASM
    // instantiation, font body consumption, glyph geometry, and input sensitivity on the worker path
    // separately from direct-snippet binding checks.
    if (typeof fluxExports.renderTypstViaNative !== 'function') {
        throw new Error('typst-native chunk does not export renderTypstViaNative');
    }
    const renderNative = fluxExports.renderTypstViaNative as (src: string, isCurrent?: () => boolean) => Promise<unknown>;
    const renderedResult = await renderNative('x', () => true);
    if (typeof renderedResult !== 'string' || !/<svg\b/i.test(renderedResult)) {
        throw new Error(`typst-native renderTypstViaNative did not produce usable SVG output: ${String(renderedResult)}`);
    }
    if (svgSnapshots.length === 0 && workerExecutions.length === 0) {
        throw new Error('typst-native renderTypstViaNative did not invoke svg() on any TypstSnippet instance or emitted worker');
    }

    if (workerExecutions.length > 0) {
        const expectedCompilerSha = crypto.createHash('sha256').update(expectedSources.compilerWasm).digest('hex');
        const expectedRendererSha = crypto.createHash('sha256').update(expectedSources.rendererWasm).digest('hex');
        const hasVisibleGlyphGeometry = (svg: string): boolean =>
            /<(?:path\b[^>]*\bd=["'][^"']+["']|use\b[^>]*\b(?:href|xlink:href)=["']#[^"']+["']|polygon\b|polyline\b|circle\b|ellipse\b|rect\b)/i.test(svg);

        for (const exec of workerExecutions) {
            if (!exec.usedOnlyLocalAssets) {
                throw new Error('Emitted Typst worker fetched an asset outside /assets/');
            }
            if (resolveAssetPathname(exec.compilerUrl, docBaseUrl) !== expectedCompilerPath) {
                throw new Error(`Worker compiler URL bound to ${String(exec.compilerUrl)} instead of ${expectedCompilerPath}`);
            }
            if (resolveAssetPathname(exec.rendererUrl, docBaseUrl) !== expectedRendererPath) {
                throw new Error(`Worker renderer URL bound to ${String(exec.rendererUrl)} instead of ${expectedRendererPath}`);
            }
            if (resolveAssetPathname(exec.mathFontUrl, docBaseUrl) !== expectedMathFontPath) {
                throw new Error(`Worker math font URL bound to ${String(exec.mathFontUrl)} instead of ${expectedMathFontPath}`);
            }
            if (resolveAssetPathname(exec.textFontUrl, docBaseUrl) !== expectedTextFontPath) {
                throw new Error(`Worker text font URL bound to ${String(exec.textFontUrl)} instead of ${expectedTextFontPath}`);
            }
            for (const requiredPath of [expectedCompilerPath, expectedRendererPath, expectedMathFontPath, expectedTextFontPath]) {
                if (!exec.readBodyPaths.has(requiredPath)) {
                    throw new Error(`Emitted Typst worker never consumed response body for ${requiredPath}`);
                }
            }
            if (!exec.instantiatedWasmHashes.has(expectedCompilerSha) || !exec.instantiatedWasmHashes.has(expectedRendererSha)) {
                throw new Error('Emitted Typst worker did not compile/instantiate both expected Typst compiler and renderer WebAssembly binaries');
            }
            if (!hasVisibleGlyphGeometry(exec.svg)) {
                throw new Error(`Emitted Typst worker returned SVG with no visible glyph geometry: ${exec.svg.slice(0, 120)}`);
            }
        }
        const renderedSecond = await renderNative('y + 1', () => true);
        if (typeof renderedSecond !== 'string' || !hasVisibleGlyphGeometry(renderedSecond)) {
            throw new Error('Emitted Typst worker failed to render visible glyph geometry for second distinct input');
        }
        if (renderedSecond === renderedResult) {
            throw new Error('Emitted Typst worker returned identical SVG output for distinct formulas ("x" vs "y + 1")');
        }
    }

    for (const configured of svgSnapshots) {
        if (configured.compiler === undefined || configured.renderer === undefined) {
            throw new Error('Active TypstSnippet svg() receiver missing setCompilerInitOptions or setRendererInitOptions getModule binding');
        }
        const boundCompiler = resolveAssetPathname(configured.compiler, docBaseUrl);
        const boundRenderer = resolveAssetPathname(configured.renderer, docBaseUrl);
        if (boundCompiler !== expectedCompilerPath) {
            throw new Error(`Compiler init options bound to ${String(boundCompiler)} instead of ${expectedCompilerPath}`);
        }
        if (boundRenderer !== expectedRendererPath) {
            throw new Error(`Renderer init options bound to ${String(boundRenderer)} instead of ${expectedRendererPath}`);
        }

        if (!configured.usedDisableDefaultFonts) {
            throw new Error('Active TypstSnippet svg() receiver did not install disableDefaultFontAssets() plugin');
        }
        if (configured.usedPreloadFonts.length === 0) {
            throw new Error('Active TypstSnippet svg() receiver did not install preloadFonts() plugin');
        }
        const boundFonts = configured.usedPreloadFonts.flat().map(part => resolveAssetPathname(part, docBaseUrl));
        if (!boundFonts.includes(expectedMathFontPath) || !boundFonts.includes(expectedTextFontPath)) {
            throw new Error(`preloadFonts bound to [${boundFonts.join(', ')}] instead of [${expectedMathFontPath}, ${expectedTextFontPath}]`);
        }
    }
}

describe('Post-build renderer bundle artifact assertions (W11-17)', () => {
    test('built dist/ does not eagerly modulepreload mermaid or ship legacy KaTeX .ttf/.woff fonts', () => {
        const distDir = path.resolve(__dirname, '../dist');
        const indexPath = path.join(distDir, 'index.html');
        expect(fs.existsSync(indexPath)).toBe(true);
        const indexHtml = fs.readFileSync(indexPath, 'utf8');
        expect(indexHtml).not.toMatch(/modulepreload[^>]*mermaid/i);

        const assetsDir = path.join(distDir, 'assets');
        const assets = fs.readdirSync(assetsDir);
        expect(assets.filter(name => /\.(?:ttf|woff)$/i.test(name))).toEqual([]);
    });

    test('W15-26, W17-14 & W26-14: built dist/ emits valid, byte-exact Typst WASMs and NewCM OTF fonts with lexically verified runtime bindings', async () => {
        const distDir = path.resolve(__dirname, '../dist');
        const assetsDir = path.join(distDir, 'assets');
        const expectedSources = {
            compilerWasm: fs.readFileSync(require.resolve('@myriaddreamin/typst-ts-web-compiler/wasm')),
            rendererWasm: fs.readFileSync(require.resolve('@myriaddreamin/typst-ts-renderer/wasm')),
            mathFont: fs.readFileSync(path.resolve(__dirname, '../src/assets/typst/NewCMMath-Regular.otf')),
            textFont: fs.readFileSync(path.resolve(__dirname, '../src/assets/typst/NewCM10-Regular.otf')),
        };
        await expect(verifyPackagedTypstArtifacts(assetsDir, expectedSources)).resolves.toBeUndefined();

        // Negative controls (W17-14): truncated 4-byte stubs and swapped binaries MUST fail verification!
        const os = require('os');
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-w17-14-'));
        try {
            const writeCase = (dir: string, files: Record<string, Buffer | string>) => {
                fs.mkdirSync(dir, { recursive: true });
                for (const [k, v] of Object.entries(files)) {
                    fs.writeFileSync(path.join(dir, k), v);
                }
            };
            const realDepJs = [
                'export class TypstSnippet {',
                '  static disableDefaultFontAssets(){ return {}; }',
                '  static preloadFonts(a){ return a; }',
                '  use(){} setCompilerInitOptions(){} setRendererInitOptions(){} async svg(){ return "<svg></svg>"; }',
                '}',
            ].join('\n');
            const chunkRef = [
                'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                'async function renderTypstViaNative(){',
                'const {TypstSnippet:n}=await import("./real-dep.js");',
                'const e=new n();',
                'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                'e.setCompilerInitOptions({getModule:()=>U});',
                'e.setRendererInitOptions({getModule:()=>$});',
                'return await e.svg();',
                '}',
                'export {renderTypstViaNative};',
            ].join('');

            // R44 F-15: Chunks relying on undeclared globals (`e` / `n`) without explicit imports
            // MUST fail verification with ReferenceError rather than passing via test-only VM globals.
            const unboundModuleGlobalDir = path.join(tmpDir, 'unbound-global-e');
            writeCase(unboundModuleGlobalDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'e.setCompilerInitOptions({getModule:()=>U});',
                    'e.setRendererInitOptions({getModule:()=>$});',
                    'async function renderTypstViaNative(){return await e.svg();}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(unboundModuleGlobalDir, expectedSources)).rejects.toThrow(/is not defined/i);

            const unboundLazyGlobalDir = path.join(tmpDir, 'unbound-global-n');
            writeCase(unboundLazyGlobalDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const configured=new n();',
                    'configured.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'configured.setCompilerInitOptions({getModule:()=>U});',
                    'configured.setRendererInitOptions({getModule:()=>$});',
                    'return await configured.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(unboundLazyGlobalDir, expectedSources)).rejects.toThrow(/is not defined/i);

            // R59 W-F15: Negative control — a stub worker that fetches all four asset URLs and
            // replies `{ id, ok: true, svg: '<svg></svg>' }` without instantiating WASM or
            // rendering visible glyph geometry MUST fail verification!
            const fakeWorkerDir = path.join(tmpDir, 'fake-stub-worker');
            writeCase(fakeWorkerDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'fake-typst-worker.js': [
                    'self.onmessage = async (evt) => {',
                    '  const m = evt.data;',
                    '  await fetch(m.compilerWasmUrl);',
                    '  await fetch(m.rendererWasmUrl);',
                    '  await fetch(m.mathFontUrl);',
                    '  await fetch(m.textFontUrl);',
                    '  self.postMessage({ id: m.id, ok: true, svg: "<svg></svg>" });',
                    '};',
                ].join('\n'),
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href,',
                    'W=new URL("fake-typst-worker.js",import.meta.url);',
                    'async function renderTypstViaNative(src){',
                    '  return await new Promise((resolve, reject) => {',
                    '    const w = new Worker(W);',
                    '    w.addEventListener("message", e => { w.terminate(); resolve(e.data.svg); });',
                    '    w.postMessage({ id: 1, src, compilerWasmUrl: U, rendererWasmUrl: $, mathFontUrl: A, textFontUrl: D });',
                    '  });',
                    '}',
                    'export {renderTypstViaNative};',
                ].join('\n'),
            });
            await expect(verifyPackagedTypstArtifacts(fakeWorkerDir, expectedSources)).rejects.toThrow(
                /never consumed response body|did not compile\/instantiate|no visible glyph geometry/i
            );

            const truncatedDir = path.join(tmpDir, 'truncated');
            writeCase(truncatedDir, {
                'typst_ts_web_compiler-a.wasm': Buffer.from([0x00, 0x61, 0x73, 0x6d]),
                'typst_ts_renderer-b.wasm': Buffer.from([0x00, 0x61, 0x73, 0x6d]),
                'NewCMMath-Regular-c.otf': Buffer.from('OTTO', 'ascii'),
                'NewCM10-Regular-d.otf': Buffer.from('OTTO', 'ascii'),
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef,
            });
            await expect(verifyPackagedTypstArtifacts(truncatedDir, expectedSources)).rejects.toThrow(/Invalid WebAssembly/i);

            const swappedDir = path.join(tmpDir, 'swapped');
            writeCase(swappedDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.rendererWasm,
                'typst_ts_renderer-b.wasm': expectedSources.compilerWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef,
            });
            await expect(verifyPackagedTypstArtifacts(swappedDir, expectedSources)).rejects.toThrow(/differs from locked/i);

            // Negative control (W24-23): files and bytes on disk stay intact, but ONLY the getter
            // bindings inside the emitted JS chunk are swapped between compiler and renderer.
            const swappedBindingsChunk = chunkRef
                .replace('setCompilerInitOptions({getModule:()=>U})', 'setCompilerInitOptions({getModule:()=>$})')
                .replace('setRendererInitOptions({getModule:()=>$})', 'setRendererInitOptions({getModule:()=>U})');
            const swappedBindingsDir = path.join(tmpDir, 'swapped-bindings');
            writeCase(swappedBindingsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': swappedBindingsChunk,
            });
            await expect(verifyPackagedTypstArtifacts(swappedBindingsDir, expectedSources)).rejects.toThrow(/Compiler init options bound to/i);

            // Negative & positive controls (W26-14): lexical parameter shadowing (`function init(U, $)`
            // called with reversed `init($, U)`) MUST be rejected, while `init(U, $)` MUST pass!
            const wrappedBase = (callExpr: string) => [
                'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                'function init(e,n,U,$){',
                'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                'e.setCompilerInitOptions({getModule:()=>U});',
                'e.setRendererInitOptions({getModule:()=>$});',
                '}',
                'async function renderTypstViaNative(){',
                'const {TypstSnippet:n}=await import("./real-dep.js");',
                'const e=new n();',
                callExpr,
                'return await e.svg();',
                '}',
                'export {renderTypstViaNative};',
            ].join('');
            const scopedSwapDir = path.join(tmpDir, 'scoped-swap');
            writeCase(scopedSwapDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': wrappedBase('init(e,n,$,U);'),
            });
            await expect(verifyPackagedTypstArtifacts(scopedSwapDir, expectedSources)).rejects.toThrow(/Compiler init options bound to/i);

            const scopedValidDir = path.join(tmpDir, 'scoped-valid');
            writeCase(scopedValidDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': wrappedBase('init(e,n,U,$);'),
            });
            await expect(verifyPackagedTypstArtifacts(scopedValidDir, expectedSources)).resolves.toBeUndefined();

            // Negative control (W25-18): wrong-subdirectory URL bindings MUST fail even when
            // valid files with identical basenames sit directly under assetsDir.
            for (const [label, brokenChunk, pattern] of [
                [
                    'compiler-subdir',
                    chunkRef.replace('typst_ts_web_compiler-a.wasm', 'missing/typst_ts_web_compiler-a.wasm'),
                    /Compiler init options bound to/i,
                ],
                [
                    'renderer-subdir',
                    chunkRef.replace('typst_ts_renderer-b.wasm', 'missing/typst_ts_renderer-b.wasm'),
                    /Renderer init options bound to/i,
                ],
                [
                    'math-font-subdir',
                    chunkRef.replace('NewCMMath-Regular-c.otf', 'missing/NewCMMath-Regular-c.otf'),
                    /preloadFonts bound to/i,
                ],
                [
                    'text-font-subdir',
                    chunkRef.replace('NewCM10-Regular-d.otf', 'missing/NewCM10-Regular-d.otf'),
                    /preloadFonts bound to/i,
                ],
            ] as const) {
                const subdirDir = path.join(tmpDir, label);
                writeCase(subdirDir, {
                    'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                    'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                    'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                    'NewCM10-Regular-d.otf': expectedSources.textFont,
                    'real-dep.js': realDepJs,
                    'typst-native-x.js': brokenChunk,
                });
                await expect(verifyPackagedTypstArtifacts(subdirDir, expectedSources)).rejects.toThrow(pattern);
            }

            // Negative controls (W27-12): discarded plugin factory calls AND plugins installed on
            // a different TypstSnippet instance than the one configured with WASMs MUST fail!
            const discardedPluginsDir = path.join(tmpDir, 'discarded-font-plugins');
            writeCase(discardedPluginsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef.replace(
                    'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'n.disableDefaultFontAssets();n.preloadFonts([A,D]);'
                ),
            });
            await expect(verifyPackagedTypstArtifacts(discardedPluginsDir, expectedSources)).rejects.toThrow(/did not install disableDefaultFontAssets/i);

            const wrongInstancePluginsDir = path.join(tmpDir, 'wrong-instance-font-plugins');
            writeCase(wrongInstancePluginsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef.replace(
                    'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'const other=new n();other.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));'
                ),
            });
            await expect(verifyPackagedTypstArtifacts(wrongInstancePluginsDir, expectedSources)).rejects.toThrow(/did not install disableDefaultFontAssets/i);

            // Negative & positive controls (W28-17): configuring `e` while rendering through an
            // unconfigured `other.svg()`, OR omitting `renderTypstViaNative`, MUST fail; lazy
            // explicit-import configuration of the active receiver MUST pass.
            const discardedReceiverDir = path.join(tmpDir, 'discarded-receiver');
            writeCase(discardedReceiverDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef.replace(
                    'return await e.svg();',
                    'const other=new n();return await other.svg();'
                ),
            });
            await expect(verifyPackagedTypstArtifacts(discardedReceiverDir, expectedSources)).rejects.toThrow(/Active TypstSnippet svg\(\) receiver/i);

            const missingExportDir = path.join(tmpDir, 'missing-export');
            writeCase(missingExportDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef.replace('export {renderTypstViaNative};', ''),
            });
            await expect(verifyPackagedTypstArtifacts(missingExportDir, expectedSources)).rejects.toThrow(/does not export renderTypstViaNative/i);

            const lazyWrongReceiverDir = path.join(tmpDir, 'lazy-wrong-receiver');
            writeCase(lazyWrongReceiverDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet:n}=await import("./real-dep.js");',
                    'const configured=new n();',
                    'configured.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'configured.setCompilerInitOptions({getModule:()=>U});',
                    'configured.setRendererInitOptions({getModule:()=>$});',
                    'const unconfigured=new n();',
                    'return await unconfigured.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(lazyWrongReceiverDir, expectedSources)).rejects.toThrow(/Active TypstSnippet svg\(\) receiver/i);

            const lazyValidReceiverDir = path.join(tmpDir, 'lazy-valid-receiver');
            writeCase(lazyValidReceiverDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet:n}=await import("./real-dep.js");',
                    'const configured=new n();',
                    'configured.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'configured.setCompilerInitOptions({getModule:()=>U});',
                    'configured.setRendererInitOptions({getModule:()=>$});',
                    'return await configured.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(lazyValidReceiverDir, expectedSources)).resolves.toBeUndefined();

            // W29-15 negative control: configuring the SAME snippet instance AFTER `await e.svg()`
            // must be rejected because resource bindings were absent when rendering ran.
            const postRenderConfigDir = path.join(tmpDir, 'post-render-config');
            writeCase(postRenderConfigDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet:n}=await import("./real-dep.js");',
                    'const e=new n();',
                    'const out=await e.svg();',
                    'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'e.setCompilerInitOptions({getModule:()=>U});',
                    'e.setRendererInitOptions({getModule:()=>$});',
                    'return out;',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(postRenderConfigDir, expectedSources)).rejects.toThrow(/Active TypstSnippet svg\(\) receiver/i);

            // WR-14 negative control 1: dynamic import pointing to an emitted module exporting only `q`
            // (not `TypstSnippet`) MUST fail verification.
            const wrongImportDir = path.join(tmpDir, 'wrong-import-export');
            writeCase(wrongImportDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'wrong-dep.js': 'const q = 1; export { q };',
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet}=await import("./wrong-dep.js");',
                    'const inst=new TypstSnippet();',
                    'inst.use(TypstSnippet.disableDefaultFontAssets(),TypstSnippet.preloadFonts([A,D]));',
                    'inst.setCompilerInitOptions({getModule:()=>U});',
                    'inst.setRendererInitOptions({getModule:()=>$});',
                    'return await inst.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(wrongImportDir, expectedSources)).rejects.toThrow(/does not export TypstSnippet/i);

            // WR-04 negative control 1: commented-out `// export class TypstSnippet {}` MUST fail!
            const commentOnlyDir = path.join(tmpDir, 'commented-export');
            writeCase(commentOnlyDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'comment-dep.js': 'export class Other {}\n// export class TypstSnippet {}\n',
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet}=await import("./comment-dep.js");',
                    'const inst=new TypstSnippet();',
                    'inst.use(TypstSnippet.disableDefaultFontAssets(),TypstSnippet.preloadFonts([A,D]));',
                    'inst.setCompilerInitOptions({getModule:()=>U});',
                    'inst.setRendererInitOptions({getModule:()=>$});',
                    'return await inst.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(commentOnlyDir, expectedSources)).rejects.toThrow(/does not export TypstSnippet/i);

            // WR-04 negative control 2: `export const TypstSnippet = undefined` MUST fail!
            const undefinedExportDir = path.join(tmpDir, 'undefined-export');
            writeCase(undefinedExportDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'undef-dep.js': 'export const TypstSnippet = undefined;\n',
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet}=await import("./undef-dep.js");',
                    'const inst=new TypstSnippet();',
                    'inst.use(TypstSnippet.disableDefaultFontAssets(),TypstSnippet.preloadFonts([A,D]));',
                    'inst.setCompilerInitOptions({getModule:()=>U});',
                    'inst.setRendererInitOptions({getModule:()=>$});',
                    'return await inst.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(undefinedExportDir, expectedSources)).rejects.toThrow(/unusable TypstSnippet/i);

            // WR-04 positive control: real constructible direct export passes!
            const validDirectDir = path.join(tmpDir, 'valid-direct-export');
            writeCase(validDirectDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': [
                    'export class TypstSnippet {',
                    '  static disableDefaultFontAssets(){ return {}; }',
                    '  static preloadFonts(a){ return a; }',
                    '  use(){} setCompilerInitOptions(){} setRendererInitOptions(){} async svg(){ return "<svg></svg>"; }',
                    '}',
                ].join('\n'),
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet}=await import("./real-dep.js");',
                    'const inst=new TypstSnippet();',
                    'inst.use(TypstSnippet.disableDefaultFontAssets(),TypstSnippet.preloadFonts([A,D]));',
                    'inst.setCompilerInitOptions({getModule:()=>U});',
                    'inst.setRendererInitOptions({getModule:()=>$});',
                    'return await inst.svg();',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(validDirectDir, expectedSources)).resolves.toBeUndefined();

            // WR-14 negative control 2: throwing after `await svg()` MUST fail verification rather
            // than being silently swallowed.
            const postSvgThrowDir = path.join(tmpDir, 'post-svg-throw');
            writeCase(postSvgThrowDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': [
                    'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                    'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                    'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                    '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                    'async function renderTypstViaNative(){',
                    'const {TypstSnippet:n}=await import("./real-dep.js");',
                    'const inst=new n();',
                    'inst.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'inst.setCompilerInitOptions({getModule:()=>U});',
                    'inst.setRendererInitOptions({getModule:()=>$});',
                    'await inst.svg();',
                    'throw new Error("post-svg formatting failure");',
                    '}',
                    'export {renderTypstViaNative};',
                ].join(''),
            });
            await expect(verifyPackagedTypstArtifacts(postSvgThrowDir, expectedSources)).rejects.toThrow(/post-svg formatting failure/i);

            // Positive control (W24-23): restoring the binding pair passes verification.
            const validBindingsDir = path.join(tmpDir, 'valid-bindings');
            writeCase(validBindingsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'real-dep.js': realDepJs,
                'typst-native-x.js': chunkRef,
            });
            await expect(verifyPackagedTypstArtifacts(validBindingsDir, expectedSources)).resolves.toBeUndefined();
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    });
});
