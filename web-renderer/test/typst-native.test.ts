const DISABLE_DEFAULT_FONTS_SENTINEL = { __fluxDisableDefaultFonts: true };
const PRELOAD_FONTS_SENTINEL = { __fluxPreloadFonts: true };
const mockTypst = { use: jest.fn(), setCompilerInitOptions: jest.fn(), setRendererInitOptions: jest.fn(), svg: jest.fn().mockResolvedValue('<svg/>') };
const mockDisableDefaultFontAssets = jest.fn(() => DISABLE_DEFAULT_FONTS_SENTINEL);
const mockPreloadFonts = jest.fn(() => PRELOAD_FONTS_SENTINEL);
jest.mock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs', () => ({ TypstSnippet: Object.assign(jest.fn().mockImplementation(() => mockTypst), { disableDefaultFontAssets: mockDisableDefaultFontAssets, preloadFonts: mockPreloadFonts }) }));
import { renderTypstViaNative } from '../src/typst-renderer';
test('native Typst initializes bundled WASM and installs both font plugins on the configured snippet instance (W24-23, W27-12)', async () => {
 await expect(renderTypstViaNative('a/b')).resolves.toContain('typst-native');
 expect(mockTypst.setCompilerInitOptions).toHaveBeenCalledTimes(1);
 expect(mockTypst.setRendererInitOptions).toHaveBeenCalledTimes(1);

 const compilerOpts = mockTypst.setCompilerInitOptions.mock.calls[0][0] as { getModule: () => string };
 const rendererOpts = mockTypst.setRendererInitOptions.mock.calls[0][0] as { getModule: () => string };
 expect(typeof compilerOpts.getModule).toBe('function');
 expect(typeof rendererOpts.getModule).toBe('function');
 const compilerUrl = compilerOpts.getModule();
 const rendererUrl = rendererOpts.getModule();
 expect(compilerUrl).toBe('mock://typst-ts-web-compiler.wasm');
 expect(rendererUrl).toBe('mock://typst-ts-renderer.wasm');
 expect(compilerUrl).not.toBe(rendererUrl);

 expect(mockDisableDefaultFontAssets).toHaveBeenCalledTimes(1);
 expect(mockPreloadFonts).toHaveBeenCalledWith([
  'mock://NewCMMath-Regular.otf',
  'mock://NewCM10-Regular.otf',
 ]);
 expect(mockTypst.use).toHaveBeenCalledWith(DISABLE_DEFAULT_FONTS_SENTINEL, PRELOAD_FONTS_SENTINEL);
});

test('a failed native compile can be retried', async () => {
 mockTypst.svg.mockRejectedValueOnce(new Error('failed'));
 await expect(renderTypstViaNative('bad')).rejects.toThrow('failed');
 await expect(renderTypstViaNative('a/b')).resolves.toContain('typst-native');
});

test('native SVG selection metadata does not require well formed XML', async () => {
 mockTypst.svg.mockResolvedValueOnce('<svg><style>svg {fill:none}</style><defs><path id="g"/></defs><use href="#g"/><foreignObject data-label="a & b">hidden selection</foreignObject></svg>');
 const result = await renderTypstViaNative('sum_(i=1)^n i');
 expect(result).toContain('<use');
 expect(result).not.toContain('parsererror');
 expect(result).not.toContain('foreignObject');
 expect(result).not.toContain('<style');
});
