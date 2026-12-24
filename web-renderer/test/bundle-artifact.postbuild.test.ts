import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import vm from 'vm';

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

    const typstChunk = assets.find(name => /typst-native.*\.js$/i.test(name));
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

    const instances: StubTypstSnippet[] = [];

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
        DOMParser: class {
            parseFromString(): { documentElement: { querySelectorAll: () => unknown[]; getAttribute: () => string; style: Record<string, string>; outerHTML: string } } {
                return {
                    documentElement: {
                        querySelectorAll: () => [],
                        getAttribute: () => '11',
                        style: {},
                        outerHTML: '<svg></svg>',
                    },
                };
            }
        },
        __fluxExports: fluxExports,
        __fluxDynImport: async () => ({ s: { TypstSnippet: StubTypstSnippet }, TypstSnippet: StubTypstSnippet }),
        // Provide direct snippet globals (`e`, `n`) for compact unit test fixtures.
        e: new StubTypstSnippet(),
        n: StubTypstSnippet,
    };
    vm.runInNewContext(runnable, sandbox, { timeout: 2000 });

    // For real ES module chunks (where initialization happens lazily inside `renderTypstViaNative`),
    // invoke the exported render entry once to trigger actual runtime initialization.
    const findConfiguredInstance = () => instances.find(inst => inst.compiler !== undefined && inst.renderer !== undefined);
    if (!findConfiguredInstance() && typeof fluxExports.renderTypstViaNative === 'function') {
        try {
            await (fluxExports.renderTypstViaNative as (src: string, isCurrent?: () => boolean) => Promise<unknown>)('x', () => true);
        } catch {
            // Post-init DOM/render stubs may throw after options are registered; inspect captured options below.
        }
    }

    const expectedCompilerPath = `/assets/${compilerWasm}`;
    const expectedRendererPath = `/assets/${rendererWasm}`;
    const expectedMathFontPath = `/assets/${mathFont}`;
    const expectedTextFontPath = `/assets/${textFont}`;

    const configured = findConfiguredInstance();
    if (!configured) {
        throw new Error('typst-native chunk missing setCompilerInitOptions or setRendererInitOptions getModule binding on a single snippet instance');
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
        throw new Error('typst-native chunk did not install disableDefaultFontAssets() plugin on the configured snippet instance');
    }
    if (configured.usedPreloadFonts.length === 0) {
        throw new Error('typst-native chunk did not install preloadFonts() plugin on the configured snippet instance');
    }
    const boundFonts = configured.usedPreloadFonts.flat().map(part => resolveAssetPathname(part, docBaseUrl));
    if (!boundFonts.includes(expectedMathFontPath) || !boundFonts.includes(expectedTextFontPath)) {
        throw new Error(`preloadFonts bound to [${boundFonts.join(', ')}] instead of [${expectedMathFontPath}, ${expectedTextFontPath}]`);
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
            const chunkRef = [
                'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                'e.setCompilerInitOptions({getModule:()=>U});',
                'e.setRendererInitOptions({getModule:()=>$});',
            ].join('');

            const truncatedDir = path.join(tmpDir, 'truncated');
            writeCase(truncatedDir, {
                'typst_ts_web_compiler-a.wasm': Buffer.from([0x00, 0x61, 0x73, 0x6d]),
                'typst_ts_renderer-b.wasm': Buffer.from([0x00, 0x61, 0x73, 0x6d]),
                'NewCMMath-Regular-c.otf': Buffer.from('OTTO', 'ascii'),
                'NewCM10-Regular-d.otf': Buffer.from('OTTO', 'ascii'),
                'typst-native-x.js': chunkRef,
            });
            await expect(verifyPackagedTypstArtifacts(truncatedDir, expectedSources)).rejects.toThrow(/Invalid WebAssembly/i);

            const swappedDir = path.join(tmpDir, 'swapped');
            writeCase(swappedDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.rendererWasm,
                'typst_ts_renderer-b.wasm': expectedSources.compilerWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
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
                'typst-native-x.js': swappedBindingsChunk,
            });
            await expect(verifyPackagedTypstArtifacts(swappedBindingsDir, expectedSources)).rejects.toThrow(/Compiler init options bound to/i);

            // Negative & positive controls (W26-14): lexical parameter shadowing (`function init(U, $)`
            // called with reversed `init($, U)`) MUST be rejected, while `init(U, $)` MUST pass!
            const wrappedBase = [
                'const A=""+new URL("NewCMMath-Regular-c.otf",import.meta.url).href,',
                'D=""+new URL("NewCM10-Regular-d.otf",import.meta.url).href,',
                'U=""+new URL("typst_ts_web_compiler-a.wasm",import.meta.url).href,',
                '$=""+new URL("typst_ts_renderer-b.wasm",import.meta.url).href;',
                'function init(U,$){',
                'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                'e.setCompilerInitOptions({getModule:()=>U});',
                'e.setRendererInitOptions({getModule:()=>$});',
                '}',
            ].join('');
            const scopedSwapDir = path.join(tmpDir, 'scoped-swap');
            writeCase(scopedSwapDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': wrappedBase + 'init($,U);',
            });
            await expect(verifyPackagedTypstArtifacts(scopedSwapDir, expectedSources)).rejects.toThrow(/Compiler init options bound to/i);

            const scopedValidDir = path.join(tmpDir, 'scoped-valid');
            writeCase(scopedValidDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': wrappedBase + 'init(U,$);',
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
                'typst-native-x.js': chunkRef.replace(
                    'e.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));',
                    'const other=new n();other.use(n.disableDefaultFontAssets(),n.preloadFonts([A,D]));'
                ),
            });
            await expect(verifyPackagedTypstArtifacts(wrongInstancePluginsDir, expectedSources)).rejects.toThrow(/did not install disableDefaultFontAssets/i);

            // Positive control (W24-23): restoring the binding pair passes verification.
            const validBindingsDir = path.join(tmpDir, 'valid-bindings');
            writeCase(validBindingsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': chunkRef,
            });
            await expect(verifyPackagedTypstArtifacts(validBindingsDir, expectedSources)).resolves.toBeUndefined();
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    });
});
