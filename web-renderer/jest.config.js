module.exports = {
  preset: 'ts-jest',
  testEnvironment: 'jest-environment-jsdom',
  maxWorkers: '50%',
  testPathIgnorePatterns: [
    '/node_modules/',
    '\\.postbuild\\.test\\.ts$'
  ],
  moduleNameMapper: {
    '^\\./math-font-loader$': '<rootDir>/test/mathFontLoaderMock.js',
    '^\\./graphviz-worker\\?worker$': '<rootDir>/test/graphvizWorkerMock.js',
    '^\\./typst-native-worker\\?worker$': '<rootDir>/test/typstNativeWorkerMock.js',
    '^#default-font/(.*)$': '<rootDir>/node_modules/@mathjax/mathjax-newcm-font/cjs/$1',
    '^@mathjax/src/mjs/(.*)$': '<rootDir>/node_modules/@mathjax/src/cjs/$1',
    '^@myriaddreamin/typst-ts-web-compiler/wasm\\?url$': '<rootDir>/test/typstCompilerWasmMock.js',
    '^@myriaddreamin/typst-ts-renderer/wasm\\?url$': '<rootDir>/test/typstRendererWasmMock.js',
    '/NewCMMath-Regular\\.otf\\?url$': '<rootDir>/test/typstMathFontMock.js',
    '/NewCM10-Regular\\.otf\\?url$': '<rootDir>/test/typstTextFontMock.js',
    '(?:\\.(?:wasm|otf)|/wasm)\\?url$': '<rootDir>/test/assetMock.js',
    '\\.(css|less|scss|sass)$': '<rootDir>/test/styleMock.js',
    '^markdown-it$': '<rootDir>/node_modules/markdown-it/dist/markdown-it.js',
    '^vega$': '<rootDir>/test/__mocks__/vega.js',
    '^vega-lite$': '<rootDir>/test/__mocks__/vega-lite.js',
    '^@hpcc-js/wasm-graphviz$': '<rootDir>/test/__mocks__/@hpcc-js/wasm-graphviz.js'
  },
  transformIgnorePatterns: [
    'node_modules/(?!(?:tex2typst|markdown-it-github-alerts)/)'
  ],
  transform: {
    '^.+\\.tsx?$': ['ts-jest', {
      diagnostics: false,
      tsconfig: { module: 'commonjs', moduleResolution: 'node', isolatedModules: true, baseUrl: '.', paths: {
        '@mathjax/src/js/*': ['node_modules/@mathjax/src/cjs/*'],
        '@mathjax/mathjax-newcm-font/js/*': ['node_modules/@mathjax/mathjax-newcm-font/cjs/*']
      } }
    }],
    'node_modules/(?:tex2typst|markdown-it-github-alerts)/.+\\.m?js$': ['ts-jest', {
      diagnostics: false,
      tsconfig: { module: 'commonjs', moduleResolution: 'node', isolatedModules: true, allowJs: true }
    }]
  }
};
