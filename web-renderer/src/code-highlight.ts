import hljs from 'highlight.js/lib/core';
import langJavascript from 'highlight.js/lib/languages/javascript';
import langTypescript from 'highlight.js/lib/languages/typescript';
import langPython from 'highlight.js/lib/languages/python';
import langBash from 'highlight.js/lib/languages/bash';
import langShell from 'highlight.js/lib/languages/shell';
import langSql from 'highlight.js/lib/languages/sql';
import langJson from 'highlight.js/lib/languages/json';
import langYaml from 'highlight.js/lib/languages/yaml';
import langMarkdown from 'highlight.js/lib/languages/markdown';
import langCss from 'highlight.js/lib/languages/css';
import langXml from 'highlight.js/lib/languages/xml';
import langGo from 'highlight.js/lib/languages/go';
import langRust from 'highlight.js/lib/languages/rust';
import langJava from 'highlight.js/lib/languages/java';
import langC from 'highlight.js/lib/languages/c';
import langCpp from 'highlight.js/lib/languages/cpp';
import langSwift from 'highlight.js/lib/languages/swift';
import langKotlin from 'highlight.js/lib/languages/kotlin';
import langRuby from 'highlight.js/lib/languages/ruby';
import langPhp from 'highlight.js/lib/languages/php';
import langCsharp from 'highlight.js/lib/languages/csharp';
import langDiff from 'highlight.js/lib/languages/diff';
import langDockerfile from 'highlight.js/lib/languages/dockerfile';
import langNginx from 'highlight.js/lib/languages/nginx';
import langScala from 'highlight.js/lib/languages/scala';
import langPerl from 'highlight.js/lib/languages/perl';
import langR from 'highlight.js/lib/languages/r';
import langDart from 'highlight.js/lib/languages/dart';
import langLua from 'highlight.js/lib/languages/lua';
import langHaskell from 'highlight.js/lib/languages/haskell';
import langElixir from 'highlight.js/lib/languages/elixir';
import langGroovy from 'highlight.js/lib/languages/groovy';
import langVerilog from 'highlight.js/lib/languages/verilog';
import langVhdl from 'highlight.js/lib/languages/vhdl';
import langMakefile from 'highlight.js/lib/languages/makefile';
import langToml from 'highlight.js/lib/languages/ini';
import langProtobuf from 'highlight.js/lib/languages/protobuf';
import langGraphql from 'highlight.js/lib/languages/graphql';
import langPlaintext from 'highlight.js/lib/languages/plaintext';
import langPowershell from 'highlight.js/lib/languages/powershell';
import langObjectivec from 'highlight.js/lib/languages/objectivec';
import { queryRoots } from './follow-file';
import { recordPreSnapshot } from './block-copy';

hljs.registerLanguage('javascript', langJavascript);
hljs.registerLanguage('typescript', langTypescript);
hljs.registerLanguage('python', langPython);
hljs.registerLanguage('bash', langBash);
hljs.registerLanguage('shell', langShell);
hljs.registerLanguage('sql', langSql);
hljs.registerLanguage('json', langJson);
hljs.registerLanguage('yaml', langYaml);
hljs.registerLanguage('markdown', langMarkdown);
hljs.registerLanguage('css', langCss);
hljs.registerLanguage('xml', langXml);
hljs.registerLanguage('html', langXml);
hljs.registerLanguage('go', langGo);
hljs.registerLanguage('rust', langRust);
hljs.registerLanguage('java', langJava);
hljs.registerLanguage('c', langC);
hljs.registerLanguage('cpp', langCpp);
hljs.registerLanguage('swift', langSwift);
hljs.registerLanguage('kotlin', langKotlin);
hljs.registerLanguage('ruby', langRuby);
hljs.registerLanguage('php', langPhp);
hljs.registerLanguage('csharp', langCsharp);
hljs.registerLanguage('diff', langDiff);
hljs.registerLanguage('dockerfile', langDockerfile);
hljs.registerLanguage('nginx', langNginx);
hljs.registerLanguage('scala', langScala);
hljs.registerLanguage('perl', langPerl);
hljs.registerLanguage('r', langR);
hljs.registerLanguage('dart', langDart);
hljs.registerLanguage('lua', langLua);
hljs.registerLanguage('haskell', langHaskell);
hljs.registerLanguage('elixir', langElixir);
hljs.registerLanguage('groovy', langGroovy);
hljs.registerLanguage('verilog', langVerilog);
hljs.registerLanguage('vhdl', langVhdl);
hljs.registerLanguage('makefile', langMakefile);
hljs.registerLanguage('toml', langToml);
hljs.registerLanguage('ini', langToml);
hljs.registerLanguage('protobuf', langProtobuf);
hljs.registerLanguage('graphql', langGraphql);
hljs.registerLanguage('plaintext', langPlaintext);
hljs.registerLanguage('powershell', langPowershell);
hljs.registerLanguage('objectivec', langObjectivec);

export { hljs };

const LANG_ALIASES = new Map<string, string>([
    ['js', 'javascript'],
    ['ts', 'typescript'],
    ['py', 'python'],
    ['sh', 'bash'],
    ['rb', 'ruby'],
    ['kt', 'kotlin'],
    ['cs', 'csharp'],
    ['c++', 'cpp'],
    ['objc', 'objectivec'],
    ['ps1', 'powershell'],
    ['proto', 'protobuf'],
    ['gql', 'graphql'],
    ['mk', 'makefile'],
    ['text', 'plaintext'],
    ['hs', 'haskell'],
    ['ex', 'elixir'],
    ['exs', 'elixir'],
]);

export function resolveLanguage(lang: string): string {
    const lower = lang.toLowerCase();
    return LANG_ALIASES.get(lower) ?? lower;
}

const HLJS_THEMES = new Map<string, string>([
    ['github', `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{color:#24292e;background:#fff}.hljs-doctag,.hljs-keyword,.hljs-meta .hljs-keyword,.hljs-template-tag,.hljs-template-variable,.hljs-type,.hljs-variable.language_{color:#d73a49}.hljs-title,.hljs-title.class_,.hljs-title.class_.inherited__,.hljs-title.function_{color:#6f42c1}.hljs-attr,.hljs-attribute,.hljs-literal,.hljs-meta,.hljs-number,.hljs-operator,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-id,.hljs-variable{color:#005cc5}.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:#032f62}.hljs-built_in,.hljs-symbol{color:#e36209}.hljs-code,.hljs-comment,.hljs-formula{color:#6a737d}.hljs-name,.hljs-quote,.hljs-selector-pseudo,.hljs-selector-tag{color:#22863a}.hljs-subst{color:#24292e}.hljs-section{color:#005cc5;font-weight:700}.hljs-bullet{color:#735c0f}.hljs-emphasis{color:#24292e;font-style:italic}.hljs-strong{color:#24292e;font-weight:700}.hljs-addition{color:#22863a;background-color:#f0fff4}.hljs-deletion{color:#b31d28;background-color:#ffeef0}`],
    ['monokai', `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{background:#272822;color:#ddd}.hljs-keyword,.hljs-literal,.hljs-name,.hljs-number,.hljs-selector-tag,.hljs-strong,.hljs-tag{color:#f92672}.hljs-code{color:#66d9ef}.hljs-attr,.hljs-attribute,.hljs-link,.hljs-regexp,.hljs-symbol{color:#bf79db}.hljs-addition,.hljs-built_in,.hljs-bullet,.hljs-emphasis,.hljs-section,.hljs-selector-attr,.hljs-selector-pseudo,.hljs-string,.hljs-subst,.hljs-template-tag,.hljs-template-variable,.hljs-title,.hljs-type,.hljs-variable{color:#a6e22e}.hljs-class .hljs-title,.hljs-title.class_{color:#fff}.hljs-comment,.hljs-deletion,.hljs-meta,.hljs-quote{color:#75715e}.hljs-doctag,.hljs-keyword,.hljs-literal,.hljs-section,.hljs-selector-id,.hljs-selector-tag,.hljs-title,.hljs-type{font-weight:700}`],
    ['atom-one-dark', `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{color:#abb2bf;background:#282c34}.hljs-comment,.hljs-quote{color:#5c6370;font-style:italic}.hljs-doctag,.hljs-formula,.hljs-keyword{color:#c678dd}.hljs-deletion,.hljs-name,.hljs-section,.hljs-selector-tag,.hljs-subst{color:#e06c75}.hljs-literal{color:#56b6c2}.hljs-addition,.hljs-attribute,.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:#98c379}.hljs-attr,.hljs-number,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-pseudo,.hljs-template-variable,.hljs-type,.hljs-variable{color:#d19a66}.hljs-bullet,.hljs-link,.hljs-meta,.hljs-selector-id,.hljs-symbol,.hljs-title{color:#61aeee}.hljs-built_in,.hljs-class .hljs-title,.hljs-title.class_{color:#e6c07b}.hljs-emphasis{font-style:italic}.hljs-strong{font-weight:700}.hljs-link{text-decoration:underline}`],
]);

const GITHUB_DARK_OVERRIDE = `[data-theme="dark"] .hljs{color:#c9d1d9;background:#0d1117}[data-theme="dark"] .hljs-doctag,[data-theme="dark"] .hljs-keyword,[data-theme="dark"] .hljs-meta .hljs-keyword,[data-theme="dark"] .hljs-template-tag,[data-theme="dark"] .hljs-template-variable,[data-theme="dark"] .hljs-type,[data-theme="dark"] .hljs-variable.language_{color:#ff7b72}[data-theme="dark"] .hljs-title,[data-theme="dark"] .hljs-title.class_,[data-theme="dark"] .hljs-title.class_.inherited__,[data-theme="dark"] .hljs-title.function_{color:#d2a8ff}[data-theme="dark"] .hljs-attr,[data-theme="dark"] .hljs-attribute,[data-theme="dark"] .hljs-literal,[data-theme="dark"] .hljs-meta,[data-theme="dark"] .hljs-number,[data-theme="dark"] .hljs-operator,[data-theme="dark"] .hljs-selector-attr,[data-theme="dark"] .hljs-selector-class,[data-theme="dark"] .hljs-selector-id,[data-theme="dark"] .hljs-variable{color:#79c0ff}[data-theme="dark"] .hljs-meta .hljs-string,[data-theme="dark"] .hljs-regexp,[data-theme="dark"] .hljs-string{color:#a5d6ff}[data-theme="dark"] .hljs-built_in,[data-theme="dark"] .hljs-symbol{color:#ffa657}[data-theme="dark"] .hljs-code,[data-theme="dark"] .hljs-comment,[data-theme="dark"] .hljs-formula{color:#8b949e}[data-theme="dark"] .hljs-name,[data-theme="dark"] .hljs-quote,[data-theme="dark"] .hljs-selector-pseudo,[data-theme="dark"] .hljs-selector-tag{color:#7ee787}[data-theme="dark"] .hljs-subst{color:#c9d1d9}[data-theme="dark"] .hljs-section{color:#1f6feb;font-weight:700}[data-theme="dark"] .hljs-bullet{color:#f2cc60}[data-theme="dark"] .hljs-emphasis{color:#c9d1d9;font-style:italic}[data-theme="dark"] .hljs-strong{color:#c9d1d9;font-weight:700}[data-theme="dark"] .hljs-addition{color:#aff5b4;background-color:#033a16}[data-theme="dark"] .hljs-deletion{color:#ffdcd7;background-color:#67060c}`;

export function applyCodeTheme(theme: string): void {
    const styleId = 'hljs-override-theme';
    let styleEl = document.getElementById(styleId) as HTMLStyleElement | null;
    const css = HLJS_THEMES.get(theme);
    if (css) {
        if (!styleEl) {
            styleEl = document.createElement('style');
            styleEl.id = styleId;
            document.head.appendChild(styleEl);
        }
        const darkOverride = theme === 'github' ? GITHUB_DARK_OVERRIDE : '';
        styleEl.textContent = css + darkOverride;
    } else {
        styleEl?.remove();
    }
}

/**
 * Splits a highlighted `<code>` tree into sibling `.code-line` rows while preserving
 * and reopening any multiline ancestor elements by original node identity (never merging
 * distinct siblings such as adjacent `<a>` links with different `href` attributes).
 */
function buildLineNumberedFragment(codeEl: HTMLElement): DocumentFragment {
    interface LineEntry {
        fragment: DocumentFragment;
        clones: WeakMap<Element, Element>;
    }
    const newLine = (): LineEntry => ({
        fragment: document.createDocumentFragment(),
        clones: new WeakMap(),
    });
    const lines: LineEntry[] = [newLine()];
    const openStack: Element[] = [];

    function appendToCurrentLine(node: Node): void {
        const current = lines[lines.length - 1];
        let target: Node = current.fragment;
        for (const ancestor of openStack) {
            const existing = current.clones.get(ancestor);
            if (existing && existing.parentNode === target) {
                target = existing;
            } else {
                const clone = ancestor.cloneNode(false) as Element;
                target.appendChild(clone);
                current.clones.set(ancestor, clone);
                target = clone;
            }
        }
        target.appendChild(node);
    }

    function walk(node: Node): void {
        if (node.nodeType === Node.TEXT_NODE) {
            const text = node.textContent || '';
            const parts = text.split('\n');
            for (let i = 0; i < parts.length; i++) {
                if (parts[i].length > 0) {
                    appendToCurrentLine(document.createTextNode(parts[i]));
                }
                if (i < parts.length - 1) {
                    lines.push(newLine());
                }
            }
            return;
        }
        if (node instanceof Element) {
            if (!node.hasChildNodes()) {
                appendToCurrentLine(node.cloneNode(false));
                return;
            }
            openStack.push(node);
            for (const child of Array.from(node.childNodes)) {
                walk(child);
            }
            openStack.pop();
        }
    }

    for (const child of Array.from(codeEl.childNodes)) {
        walk(child);
    }

    // Trim a single trailing empty line produced by highlight.js's final `\n`.
    if (lines.length > 1 && !lines[lines.length - 1].fragment.hasChildNodes()) {
        lines.pop();
    }

    const result = document.createDocumentFragment();
    lines.forEach((lineEntry, index) => {
        if (index > 0) result.appendChild(document.createTextNode('\n'));
        const span = document.createElement('span');
        span.className = 'code-line';
        span.setAttribute('data-line', String(index + 1));
        span.appendChild(lineEntry.fragment);
        result.appendChild(span);
    });
    return result;
}

export function addLineNumbersToCodeBlocks(roots: readonly Element[]): void {
    const codeBlocks = queryRoots(roots, 'pre.hljs');
    for (const pre of codeBlocks) {
        const code = pre.querySelector('code');
        if (code && (
            code.classList.contains('language-mermaid') ||
            code.classList.contains('language-vega') ||
            code.classList.contains('language-vega-lite') ||
            code.classList.contains('language-dot') ||
            code.classList.contains('language-graphviz')
        )) {
            continue;
        }

        if (pre.classList.contains('line-numbers')) continue;
        // Preserve raw code text (including trailing LF) before line-number decoration strips it (W5-19).
        recordPreSnapshot(pre);
        pre.classList.add('line-numbers');
        const codeEl = pre.querySelector('code');
        if (!codeEl) continue;

        const numbered = buildLineNumberedFragment(codeEl);
        codeEl.replaceChildren(numbered);
    }
}
