import fs from 'fs';
import path from 'path';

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

    test('W15-26: built dist/ emits distinct, valid Typst compiler/renderer WASMs and NewCM OTF fonts referenced by typst-native chunk', () => {
        const distDir = path.resolve(__dirname, '../dist');
        const assetsDir = path.join(distDir, 'assets');
        const assets = fs.readdirSync(assetsDir);

        const compilerWasm = assets.find(name => /typst_ts_web_compiler.*\.wasm$/i.test(name));
        const rendererWasm = assets.find(name => /typst_ts_renderer.*\.wasm$/i.test(name));
        const mathFont = assets.find(name => /NewCMMath-Regular.*\.otf$/i.test(name));
        const textFont = assets.find(name => /NewCM10-Regular.*\.otf$/i.test(name));

        expect(compilerWasm).toBeDefined();
        expect(rendererWasm).toBeDefined();
        expect(compilerWasm).not.toBe(rendererWasm);
        expect(mathFont).toBeDefined();
        expect(textFont).toBeDefined();
        expect(mathFont).not.toBe(textFont);

        const wasmMagic = Buffer.from([0x00, 0x61, 0x73, 0x6d]);
        expect(fs.readFileSync(path.join(assetsDir, compilerWasm!)).subarray(0, 4).equals(wasmMagic)).toBe(true);
        expect(fs.readFileSync(path.join(assetsDir, rendererWasm!)).subarray(0, 4).equals(wasmMagic)).toBe(true);

        const otfMagic = Buffer.from('OTTO', 'ascii');
        expect(fs.readFileSync(path.join(assetsDir, mathFont!)).subarray(0, 4).equals(otfMagic)).toBe(true);
        expect(fs.readFileSync(path.join(assetsDir, textFont!)).subarray(0, 4).equals(otfMagic)).toBe(true);

        const typstChunk = assets.find(name => /typst-native.*\.js$/i.test(name));
        expect(typstChunk).toBeDefined();
        const chunkText = fs.readFileSync(path.join(assetsDir, typstChunk!), 'utf8');
        expect(chunkText).toContain(compilerWasm!);
        expect(chunkText).toContain(rendererWasm!);
        expect(chunkText).toContain(mathFont!);
        expect(chunkText).toContain(textFont!);
    });
});
