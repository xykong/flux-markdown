// Real MathJax remains in use; Jest cannot evaluate Vite's import.meta.glob,
// so mirror src/math-font-loader.ts against the installed NewCM CJS dynamic chunks.
const { mathjax } = require('@mathjax/src/cjs/mathjax.js');

module.exports = {
  installMathFontLoader() {
    mathjax.asyncLoad = (name) => {
      const match = /^@mathjax\/mathjax-newcm-font\/js\/svg\/dynamic\/([\w-]+)\.js$/.exec(name);
      if (!match) return Promise.reject(new Error('Unbundled mathematical resource'));
      try {
        return Promise.resolve(require(`@mathjax/mathjax-newcm-font/cjs/svg/dynamic/${match[1]}.js`));
      } catch (err) {
        return Promise.reject(err);
      }
    };
  },
};
