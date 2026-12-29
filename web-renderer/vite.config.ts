import { defineConfig } from 'vite';
import path from 'path';

export default defineConfig({
  base: './',
  plugins: [
    {
      name: 'webkit-bundle-attributes',
      transformIndexHtml: { order: 'post', handler: (html) => html.replace(/\s+crossorigin(?:="[^"]*")?/g, '') },
    },
    {
      name: 'katex-woff2-only',
      enforce: 'pre',
      transform(code, id) {
        if (!id.replace(/\\/g, '/').endsWith('/katex/dist/katex.min.css')) return null;
        // Safari 14+ natively supports WOFF2; omit redundant legacy WOFF and TTF font fallbacks.
        const trimmed = code.replace(
          /,url\(fonts\/[^)]+\.woff\) format\("woff"\),url\(fonts\/[^)]+\.ttf\) format\("truetype"\)/g,
          ''
        );
        return { code: trimmed, map: null };
      },
    },
  ],
  worker: {
    format: 'iife',
    rollupOptions: {
      output: {
        inlineDynamicImports: true,
      },
    },
  },
  build: {
    manifest: true,
    target: 'safari14',
    outDir: 'dist',
    assetsDir: 'assets',
    sourcemap: false,
    emptyOutDir: true,
    rollupOptions: {
      input: {
        main: path.resolve(__dirname, 'index.html'),
      },
      output: {
        manualChunks(id) {
          const normalized = id.replace(/\\/g, '/');
          // Keep the compatibility bootstrap and Vite preload helper dependency-free
          // so asset-closure.py and early runtime polyfills always execute first.
          // Heavy engines (mermaid, typst-native, math-engine, vega, graphviz)
          // are already dynamically imported; leaving them out of manualChunks prevents
          // Rollup from pulling shared eager helpers (such as dompurify) into lazy chunks.
          if (id === '\0vite/preload-helper.js' || normalized.endsWith('/src/math-compat.ts')) {
            return 'renderer-compat';
          }
          return undefined;
        },
      },
    },
    chunkSizeWarningLimit: 2000,
  },
  resolve: {
    alias: {
      '@': path.resolve(__dirname, 'src'),
    },
  },
  assetsInclude: ['**/*.wasm'],
  define: {
    'process.env': {},
  },
});
