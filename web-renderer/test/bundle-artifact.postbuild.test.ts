import crypto from 'crypto';
import fs from 'fs';
import path from 'path';

function sha256(buf: Buffer): string {
    return crypto.createHash('sha256').update(buf).digest('hex');
}

export function verifyPackagedTypstArtifacts(
    assetsDir: string,
    expectedSources: {
        compilerWasm: Buffer;
        rendererWasm: Buffer;
        mathFont: Buffer;
        textFont: Buffer;
    }
): void {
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

    // Verify the emitted JS chunk binds the compiler WASM strictly to setCompilerInitOptions,
    // the renderer WASM strictly to setRendererInitOptions, and both fonts to preloadFonts,
    // resolving each relative URL against the actual chunk/document base rather than basename (W24-23, W25-18).
    const chunkBaseUrl = `https://bundle.test/assets/${typstChunk}`;
    const docBaseUrl = 'https://bundle.test/';
    const resolveAssetPathname = (rawUrl: string, base: string): string | null => {
        try {
            const parsed = new URL(rawUrl, base);
            if (parsed.origin !== 'https://bundle.test') return null;
            return parsed.pathname;
        } catch {
            return null;
        }
    };
    const varToAssetPath = new Map<string, string>();
    const urlAssignRe = /([A-Za-z_$][\w$]*)\s*=\s*(?:""\s*\+\s*)?new\s+URL\(\s*["']([^"']+)["']\s*,\s*import\.meta\.url\s*\)\.href/g;
    let urlMatch: RegExpExecArray | null;
    while ((urlMatch = urlAssignRe.exec(chunkText)) !== null) {
        const resolved = resolveAssetPathname(urlMatch[2], chunkBaseUrl);
        if (resolved) varToAssetPath.set(urlMatch[1], resolved);
    }
    const strAssignRe = /([A-Za-z_$][\w$]*)\s*=\s*["']([^"']+\.(?:wasm|otf))["']/g;
    let strMatch: RegExpExecArray | null;
    while ((strMatch = strAssignRe.exec(chunkText)) !== null) {
        if (!varToAssetPath.has(strMatch[1])) {
            const resolved = resolveAssetPathname(strMatch[2], docBaseUrl);
            if (resolved) varToAssetPath.set(strMatch[1], resolved);
        }
    }
    const resolveBindingExpr = (expr: string): string | null => {
        const trimmed = expr.trim();
        const quoted = /^["']([^"']+)["']$/.exec(trimmed);
        if (quoted) return resolveAssetPathname(quoted[1], docBaseUrl);
        const inlineUrl = /^(?:""\s*\+\s*)?new\s+URL\(\s*["']([^"']+)["']\s*,\s*import\.meta\.url\s*\)\.href$/.exec(trimmed);
        if (inlineUrl) return resolveAssetPathname(inlineUrl[1], chunkBaseUrl);
        return varToAssetPath.get(trimmed) ?? null;
    };

    const expectedCompilerPath = `/assets/${compilerWasm}`;
    const expectedRendererPath = `/assets/${rendererWasm}`;
    const expectedMathFontPath = `/assets/${mathFont}`;
    const expectedTextFontPath = `/assets/${textFont}`;

    const compilerCall = /setCompilerInitOptions\(\s*\{\s*getModule\s*:\s*\(\s*\)\s*=>\s*([^}]+?)\s*\}\s*\)/.exec(chunkText);
    const rendererCall = /setRendererInitOptions\(\s*\{\s*getModule\s*:\s*\(\s*\)\s*=>\s*([^}]+?)\s*\}\s*\)/.exec(chunkText);
    if (!compilerCall || !rendererCall) {
        throw new Error('typst-native chunk missing setCompilerInitOptions or setRendererInitOptions getModule binding');
    }
    const boundCompiler = resolveBindingExpr(compilerCall[1]);
    const boundRenderer = resolveBindingExpr(rendererCall[1]);
    if (boundCompiler !== expectedCompilerPath) {
        throw new Error(`Compiler init options bound to ${String(boundCompiler)} instead of ${expectedCompilerPath}`);
    }
    if (boundRenderer !== expectedRendererPath) {
        throw new Error(`Renderer init options bound to ${String(boundRenderer)} instead of ${expectedRendererPath}`);
    }

    const fontsCall = /preloadFonts\(\s*\[([^\]]+)\]\s*\)/.exec(chunkText);
    if (!fontsCall) {
        throw new Error('typst-native chunk missing preloadFonts binding');
    }
    const boundFonts = fontsCall[1].split(',').map(part => resolveBindingExpr(part));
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

    test('W15-26 & W17-14: built dist/ emits valid, byte-exact Typst WASMs and NewCM OTF fonts referenced by typst-native chunk', () => {
        const distDir = path.resolve(__dirname, '../dist');
        const assetsDir = path.join(distDir, 'assets');
        const expectedSources = {
            compilerWasm: fs.readFileSync(require.resolve('@myriaddreamin/typst-ts-web-compiler/wasm')),
            rendererWasm: fs.readFileSync(require.resolve('@myriaddreamin/typst-ts-renderer/wasm')),
            mathFont: fs.readFileSync(path.resolve(__dirname, '../src/assets/typst/NewCMMath-Regular.otf')),
            textFont: fs.readFileSync(path.resolve(__dirname, '../src/assets/typst/NewCM10-Regular.otf')),
        };
        expect(() => verifyPackagedTypstArtifacts(assetsDir, expectedSources)).not.toThrow();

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
            expect(() => verifyPackagedTypstArtifacts(truncatedDir, expectedSources)).toThrow(/Invalid WebAssembly/i);

            const swappedDir = path.join(tmpDir, 'swapped');
            writeCase(swappedDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.rendererWasm,
                'typst_ts_renderer-b.wasm': expectedSources.compilerWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': chunkRef,
            });
            expect(() => verifyPackagedTypstArtifacts(swappedDir, expectedSources)).toThrow(/differs from locked/i);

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
            expect(() => verifyPackagedTypstArtifacts(swappedBindingsDir, expectedSources)).toThrow(/Compiler init options bound to/i);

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
                expect(() => verifyPackagedTypstArtifacts(subdirDir, expectedSources)).toThrow(pattern);
            }

            // Positive control (W24-23): restoring the binding pair passes verification.
            const validBindingsDir = path.join(tmpDir, 'valid-bindings');
            writeCase(validBindingsDir, {
                'typst_ts_web_compiler-a.wasm': expectedSources.compilerWasm,
                'typst_ts_renderer-b.wasm': expectedSources.rendererWasm,
                'NewCMMath-Regular-c.otf': expectedSources.mathFont,
                'NewCM10-Regular-d.otf': expectedSources.textFont,
                'typst-native-x.js': chunkRef,
            });
            expect(() => verifyPackagedTypstArtifacts(validBindingsDir, expectedSources)).not.toThrow();
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    });
});
