/**
 * @jest-environment node
 *
 * W15-26: Real-engine native Typst WASM compilation test supplying actual local WASM and OTF font
 * bytes (never mocking TypstSnippet), verifying real glyph output, absence of transpilation
 * fallback, and real Typst compiler diagnostics on invalid syntax.
 */
import fs from 'fs';
import path from 'path';
import { execFileSync } from 'child_process';

describe('W15-26: Real native Typst WASM engine with local compiler, renderer, and NewCM font bytes', () => {
    test('compiles valid Typst to real SVG glyphs via actual WASM + OTF fonts and surfaces diagnostics on invalid syntax', () => {
        const root = path.resolve(__dirname, '..');
        const mathFontPath = path.join(root, 'src/assets/typst/NewCMMath-Regular.otf');
        const textFontPath = path.join(root, 'src/assets/typst/NewCM10-Regular.otf');
        const compilerWasmPath = path.join(root, 'node_modules/@myriaddreamin/typst-ts-web-compiler/pkg/typst_ts_web_compiler_bg.wasm');
        const rendererWasmPath = path.join(root, 'node_modules/@myriaddreamin/typst-ts-renderer/pkg/typst_ts_renderer_bg.wasm');

        expect(fs.existsSync(mathFontPath)).toBe(true);
        expect(fs.existsSync(textFontPath)).toBe(true);
        expect(fs.existsSync(compilerWasmPath)).toBe(true);
        expect(fs.existsSync(rendererWasmPath)).toBe(true);

        // Execute production typst.ts ESM snippet directly in Node ESM with exact local bytes so
        // real WebAssembly compilation, font loading, glyph generation, and compiler diagnostics run end-to-end.
        const script = `
            import fs from 'fs';
            import { TypstSnippet } from './node_modules/@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs';
            const mathFont = new Uint8Array(fs.readFileSync(${JSON.stringify(mathFontPath)}));
            const textFont = new Uint8Array(fs.readFileSync(${JSON.stringify(textFontPath)}));
            const compilerWasm = new Uint8Array(fs.readFileSync(${JSON.stringify(compilerWasmPath)}));
            const rendererWasm = new Uint8Array(fs.readFileSync(${JSON.stringify(rendererWasmPath)}));
            const $typst = new TypstSnippet();
            $typst.use(TypstSnippet.disableDefaultFontAssets(), TypstSnippet.preloadFonts([mathFont, textFont]));
            $typst.setCompilerInitOptions({ getModule: () => compilerWasm });
            $typst.setRendererInitOptions({ getModule: () => rendererWasm });

            const fracSvg = await $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\\n$ a/b $' });
            const arrowSvg = await $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\\n$ x --> y $' });
            let invalidErr = '';
            try {
                await $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\\n$ #unknown_ident_xyz( $' });
            } catch (err) {
                invalidErr = err instanceof Error ? err.message : String(err);
            }
            process.stdout.write(JSON.stringify({
                fracHasSvg: fracSvg.includes('<svg'),
                fracHasGlyphs: fracSvg.includes('<use') && fracSvg.includes('<path'),
                fracLen: fracSvg.length,
                arrowHasGlyphs: arrowSvg.includes('<use') && arrowSvg.includes('<path'),
                invalidErr,
            }));
        `;

        const stdout = execFileSync(process.execPath, ['--input-type=module', '-e', script], {
            cwd: root,
            encoding: 'utf8',
            timeout: 30_000,
        });
        const result = JSON.parse(stdout) as {
            fracHasSvg: boolean;
            fracHasGlyphs: boolean;
            fracLen: number;
            arrowHasGlyphs: boolean;
            invalidErr: string;
        };

        expect(result.fracHasSvg).toBe(true);
        expect(result.fracHasGlyphs).toBe(true);
        expect(result.fracLen).toBeGreaterThan(500);
        expect(result.arrowHasGlyphs).toBe(true);
        expect(result.invalidErr.length).toBeGreaterThan(0);
    });
});
