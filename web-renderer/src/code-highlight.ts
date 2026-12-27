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
import { recordPreSnapshot, soleCodeChild } from './block-copy';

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
    ['github', `html[data-code-theme="github"] pre code.hljs{display:block;overflow-x:auto;padding:1em}html[data-code-theme="github"] code.hljs{padding:3px 5px}html[data-code-theme="github"] .markdown-body pre.hljs,html[data-code-theme="github"] .hljs{color:#24292e;background:#fff}html[data-code-theme="github"] .hljs-doctag,html[data-code-theme="github"] .hljs-keyword,html[data-code-theme="github"] .hljs-meta .hljs-keyword,html[data-code-theme="github"] .hljs-template-tag,html[data-code-theme="github"] .hljs-template-variable,html[data-code-theme="github"] .hljs-type,html[data-code-theme="github"] .hljs-variable.language_{color:#d73a49}html[data-code-theme="github"] .hljs-title,html[data-code-theme="github"] .hljs-title.class_,html[data-code-theme="github"] .hljs-title.class_.inherited__,html[data-code-theme="github"] .hljs-title.function_{color:#6f42c1}html[data-code-theme="github"] .hljs-attr,html[data-code-theme="github"] .hljs-attribute,html[data-code-theme="github"] .hljs-literal,html[data-code-theme="github"] .hljs-meta,html[data-code-theme="github"] .hljs-number,html[data-code-theme="github"] .hljs-operator,html[data-code-theme="github"] .hljs-selector-attr,html[data-code-theme="github"] .hljs-selector-class,html[data-code-theme="github"] .hljs-selector-id,html[data-code-theme="github"] .hljs-variable{color:#005cc5}html[data-code-theme="github"] .hljs-meta .hljs-string,html[data-code-theme="github"] .hljs-regexp,html[data-code-theme="github"] .hljs-string{color:#032f62}html[data-code-theme="github"] .hljs-built_in,html[data-code-theme="github"] .hljs-symbol{color:#e36209}html[data-code-theme="github"] .hljs-code,html[data-code-theme="github"] .hljs-comment,html[data-code-theme="github"] .hljs-formula{color:#6a737d}html[data-code-theme="github"] .hljs-name,html[data-code-theme="github"] .hljs-quote,html[data-code-theme="github"] .hljs-selector-pseudo,html[data-code-theme="github"] .hljs-selector-tag{color:#22863a}html[data-code-theme="github"] .hljs-subst{color:#24292e}html[data-code-theme="github"] .hljs-section{color:#005cc5;font-weight:700}html[data-code-theme="github"] .hljs-bullet{color:#735c0f}html[data-code-theme="github"] .hljs-emphasis{color:#24292e;font-style:italic}html[data-code-theme="github"] .hljs-strong{color:#24292e;font-weight:700}html[data-code-theme="github"] .hljs-addition{color:#22863a;background-color:#f0fff4}html[data-code-theme="github"] .hljs-deletion{color:#b31d28;background-color:#ffeef0}`],
    ['monokai', `html[data-code-theme="monokai"] pre code.hljs{display:block;overflow-x:auto;padding:1em}html[data-code-theme="monokai"] code.hljs{padding:3px 5px}html[data-code-theme="monokai"] .markdown-body pre.hljs,html[data-code-theme="monokai"] .markdown-body pre.hljs code,html[data-code-theme="monokai"] .hljs{background:#272822;color:#ddd}html[data-code-theme="monokai"] .hljs-keyword,html[data-code-theme="monokai"] .hljs-literal,html[data-code-theme="monokai"] .hljs-name,html[data-code-theme="monokai"] .hljs-number,html[data-code-theme="monokai"] .hljs-selector-tag,html[data-code-theme="monokai"] .hljs-strong,html[data-code-theme="monokai"] .hljs-tag{color:#f92672}html[data-code-theme="monokai"] .hljs-code{color:#66d9ef}html[data-code-theme="monokai"] .hljs-attr,html[data-code-theme="monokai"] .hljs-attribute,html[data-code-theme="monokai"] .hljs-link,html[data-code-theme="monokai"] .hljs-regexp,html[data-code-theme="monokai"] .hljs-symbol{color:#bf79db}html[data-code-theme="monokai"] .hljs-addition,html[data-code-theme="monokai"] .hljs-built_in,html[data-code-theme="monokai"] .hljs-bullet,html[data-code-theme="monokai"] .hljs-emphasis,html[data-code-theme="monokai"] .hljs-section,html[data-code-theme="monokai"] .hljs-selector-attr,html[data-code-theme="monokai"] .hljs-selector-pseudo,html[data-code-theme="monokai"] .hljs-string,html[data-code-theme="monokai"] .hljs-subst,html[data-code-theme="monokai"] .hljs-template-tag,html[data-code-theme="monokai"] .hljs-template-variable,html[data-code-theme="monokai"] .hljs-title,html[data-code-theme="monokai"] .hljs-type,html[data-code-theme="monokai"] .hljs-variable{color:#a6e22e}html[data-code-theme="monokai"] .hljs-class .hljs-title,html[data-code-theme="monokai"] .hljs-title.class_{color:#fff}html[data-code-theme="monokai"] .hljs-comment,html[data-code-theme="monokai"] .hljs-deletion,html[data-code-theme="monokai"] .hljs-meta,html[data-code-theme="monokai"] .hljs-quote{color:#75715e}html[data-code-theme="monokai"] .hljs-doctag,html[data-code-theme="monokai"] .hljs-keyword,html[data-code-theme="monokai"] .hljs-literal,html[data-code-theme="monokai"] .hljs-section,html[data-code-theme="monokai"] .hljs-selector-id,html[data-code-theme="monokai"] .hljs-selector-tag,html[data-code-theme="monokai"] .hljs-title,html[data-code-theme="monokai"] .hljs-type{font-weight:700}`],
    ['atom-one-dark', `html[data-code-theme="atom-one-dark"] pre code.hljs{display:block;overflow-x:auto;padding:1em}html[data-code-theme="atom-one-dark"] code.hljs{padding:3px 5px}html[data-code-theme="atom-one-dark"] .markdown-body pre.hljs,html[data-code-theme="atom-one-dark"] .markdown-body pre.hljs code,html[data-code-theme="atom-one-dark"] .hljs{color:#abb2bf;background:#282c34}html[data-code-theme="atom-one-dark"] .hljs-comment,html[data-code-theme="atom-one-dark"] .hljs-quote{color:#5c6370;font-style:italic}html[data-code-theme="atom-one-dark"] .hljs-doctag,html[data-code-theme="atom-one-dark"] .hljs-formula,html[data-code-theme="atom-one-dark"] .hljs-keyword{color:#c678dd}html[data-code-theme="atom-one-dark"] .hljs-deletion,html[data-code-theme="atom-one-dark"] .hljs-name,html[data-code-theme="atom-one-dark"] .hljs-section,html[data-code-theme="atom-one-dark"] .hljs-selector-tag,html[data-code-theme="atom-one-dark"] .hljs-subst{color:#e06c75}html[data-code-theme="atom-one-dark"] .hljs-literal{color:#56b6c2}html[data-code-theme="atom-one-dark"] .hljs-addition,html[data-code-theme="atom-one-dark"] .hljs-attribute,html[data-code-theme="atom-one-dark"] .hljs-meta .hljs-string,html[data-code-theme="atom-one-dark"] .hljs-regexp,html[data-code-theme="atom-one-dark"] .hljs-string{color:#98c379}html[data-code-theme="atom-one-dark"] .hljs-attr,html[data-code-theme="atom-one-dark"] .hljs-number,html[data-code-theme="atom-one-dark"] .hljs-selector-attr,html[data-code-theme="atom-one-dark"] .hljs-selector-class,html[data-code-theme="atom-one-dark"] .hljs-selector-pseudo,html[data-code-theme="atom-one-dark"] .hljs-template-variable,html[data-code-theme="atom-one-dark"] .hljs-type,html[data-code-theme="atom-one-dark"] .hljs-variable{color:#d19a66}html[data-code-theme="atom-one-dark"] .hljs-bullet,html[data-code-theme="atom-one-dark"] .hljs-link,html[data-code-theme="atom-one-dark"] .hljs-meta,html[data-code-theme="atom-one-dark"] .hljs-selector-id,html[data-code-theme="atom-one-dark"] .hljs-symbol,html[data-code-theme="atom-one-dark"] .hljs-title{color:#61aeee}html[data-code-theme="atom-one-dark"] .hljs-built_in,html[data-code-theme="atom-one-dark"] .hljs-class .hljs-title,html[data-code-theme="atom-one-dark"] .hljs-title.class_{color:#e6c07b}html[data-code-theme="atom-one-dark"] .hljs-emphasis{font-style:italic}html[data-code-theme="atom-one-dark"] .hljs-strong{font-weight:700}html[data-code-theme="atom-one-dark"] .hljs-link{text-decoration:underline}`],
]);

const GITHUB_DARK_OVERRIDE = `html[data-theme="dark"][data-code-theme="github"] .markdown-body pre.hljs,html[data-theme="dark"][data-code-theme="github"] .hljs{color:#c9d1d9;background:#0d1117}html[data-theme="dark"][data-code-theme="github"] .hljs-doctag,html[data-theme="dark"][data-code-theme="github"] .hljs-keyword,html[data-theme="dark"][data-code-theme="github"] .hljs-meta .hljs-keyword,html[data-theme="dark"][data-code-theme="github"] .hljs-template-tag,html[data-theme="dark"][data-code-theme="github"] .hljs-template-variable,html[data-theme="dark"][data-code-theme="github"] .hljs-type,html[data-theme="dark"][data-code-theme="github"] .hljs-variable.language_{color:#ff7b72}html[data-theme="dark"][data-code-theme="github"] .hljs-title,html[data-theme="dark"][data-code-theme="github"] .hljs-title.class_,html[data-theme="dark"][data-code-theme="github"] .hljs-title.class_.inherited__,html[data-theme="dark"][data-code-theme="github"] .hljs-title.function_{color:#d2a8ff}html[data-theme="dark"][data-code-theme="github"] .hljs-attr,html[data-theme="dark"][data-code-theme="github"] .hljs-attribute,html[data-theme="dark"][data-code-theme="github"] .hljs-literal,html[data-theme="dark"][data-code-theme="github"] .hljs-meta,html[data-theme="dark"][data-code-theme="github"] .hljs-number,html[data-theme="dark"][data-code-theme="github"] .hljs-operator,html[data-theme="dark"][data-code-theme="github"] .hljs-selector-attr,html[data-theme="dark"][data-code-theme="github"] .hljs-selector-class,html[data-theme="dark"][data-code-theme="github"] .hljs-selector-id,html[data-theme="dark"][data-code-theme="github"] .hljs-variable{color:#79c0ff}html[data-theme="dark"][data-code-theme="github"] .hljs-meta .hljs-string,html[data-theme="dark"][data-code-theme="github"] .hljs-regexp,html[data-theme="dark"][data-code-theme="github"] .hljs-string{color:#a5d6ff}html[data-theme="dark"][data-code-theme="github"] .hljs-built_in,html[data-theme="dark"][data-code-theme="github"] .hljs-symbol{color:#ffa657}html[data-theme="dark"][data-code-theme="github"] .hljs-code,html[data-theme="dark"][data-code-theme="github"] .hljs-comment,html[data-theme="dark"][data-code-theme="github"] .hljs-formula{color:#8b949e}html[data-theme="dark"][data-code-theme="github"] .hljs-name,html[data-theme="dark"][data-code-theme="github"] .hljs-quote,html[data-theme="dark"][data-code-theme="github"] .hljs-selector-pseudo,html[data-theme="dark"][data-code-theme="github"] .hljs-selector-tag{color:#7ee787}html[data-theme="dark"][data-code-theme="github"] .hljs-subst{color:#c9d1d9}html[data-theme="dark"][data-code-theme="github"] .hljs-section{color:#1f6feb;font-weight:700}html[data-theme="dark"][data-code-theme="github"] .hljs-bullet{color:#f2cc60}html[data-theme="dark"][data-code-theme="github"] .hljs-emphasis{color:#c9d1d9;font-style:italic}html[data-theme="dark"][data-code-theme="github"] .hljs-strong{color:#c9d1d9;font-weight:700}html[data-theme="dark"][data-code-theme="github"] .hljs-addition{color:#aff5b4;background-color:#033a16}html[data-theme="dark"][data-code-theme="github"] .hljs-deletion{color:#ffdcd7;background-color:#67060c}`;

export function applyCodeTheme(theme: string): void {
    const styleId = 'hljs-override-theme';
    // Resolve only a renderer-managed <style> inside document.head so a document heading
    // with a colliding ID can never hijack or discard the theme stylesheet (W9-24).
    let styleEl: HTMLStyleElement | null = null;
    for (const child of Array.from(document.head.children)) {
        if (child instanceof HTMLStyleElement && child.id === styleId) {
            styleEl = child;
            break;
        }
    }
    const css = HLJS_THEMES.get(theme);
    if (css) {
        document.documentElement.setAttribute('data-code-theme', theme);
        if (!styleEl) {
            styleEl = document.createElement('style');
            styleEl.id = styleId;
            document.head.appendChild(styleEl);
        }
        const darkOverride = theme === 'github' ? GITHUB_DARK_OVERRIDE : '';
        styleEl.textContent = css + darkOverride;
    } else {
        document.documentElement.setAttribute('data-code-theme', 'adaptive');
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
    const emittedIds = new WeakSet<Element>();

    function materializeOpenAncestors(requireUnemittedId: boolean): Node | null {
        if (requireUnemittedId && !openStack.some(ancestor => ancestor.hasAttribute('id') && !emittedIds.has(ancestor))) {
            return null;
        }
        const current = lines[lines.length - 1];
        let target: Node = current.fragment;
        for (const ancestor of openStack) {
            const existing = current.clones.get(ancestor);
            if (existing && existing.parentNode === target) {
                target = existing;
            } else {
                const clone = ancestor.cloneNode(false) as Element;
                // Transfer an authored `id` to the first surviving line clone only so multi-line
                // highlighted HTML never emits duplicate IDs (W22-32, W24-20).
                if (clone.hasAttribute('id')) {
                    if (emittedIds.has(ancestor)) {
                        clone.removeAttribute('id');
                    } else {
                        emittedIds.add(ancestor);
                    }
                }
                target.appendChild(clone);
                current.clones.set(ancestor, clone);
                target = clone;
            }
        }
        return target;
    }

    function appendToCurrentLine(node: Node): void {
        const target = materializeOpenAncestors(false);
        target?.appendChild(node);
    }

    function walk(node: Node): void {
        if (node.nodeType === Node.TEXT_NODE) {
            const text = node.textContent || '';
            const parts = text.split('\n');
            for (let i = 0; i < parts.length; i++) {
                if (parts[i].length > 0) {
                    appendToCurrentLine(document.createTextNode(parts[i]));
                } else if (i < parts.length - 1) {
                    // Preserve an ID-bearing ancestor wrapping only a newline (e.g. `<span id="target">\n</span>`)
                    // at its original position before breaking to the next line (W24-20).
                    materializeOpenAncestors(true);
                }
                if (i < parts.length - 1) {
                    lines.push(newLine());
                }
            }
            return;
        }
        if (node instanceof Element) {
            // Move atomic media/embedded elements intact rather than cloning them so attached
            // load/error listeners and WeakMap recovery registrations survive line numbering (W14-07).
            const tag = node.tagName.toUpperCase();
            // R43 F-15: Keep `hidden` / `display:none` subtrees intact inside the current line so
            // hidden `\n` or `<br>` descendants never introduce visible line splits or break Find.
            const inlineDisplay = (node as HTMLElement).style?.display?.trim().toLowerCase() || '';
            const computedDisplay = !inlineDisplay && node.isConnected && typeof getComputedStyle === 'function'
                ? getComputedStyle(node).display.trim().toLowerCase()
                : '';
            if (node.hasAttribute('hidden') || inlineDisplay === 'none' || computedDisplay === 'none') {
                appendToCurrentLine(node);
                return;
            }
            if (tag === 'BR') {
                if (node.hasAttribute('id')) {
                    const anchor = document.createElement('span');
                    anchor.id = node.id;
                    appendToCurrentLine(anchor);
                } else {
                    materializeOpenAncestors(true);
                }
                lines.push(newLine());
                return;
            }
            if (
                tag === 'IMG' || tag === 'PICTURE' || tag === 'SVG' || tag === 'VIDEO' || tag === 'AUDIO' || tag === 'CANVAS' ||
                tag === 'DETAILS' || tag === 'SUMMARY' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'BUTTON' ||
                tag === 'DIALOG' || tag === 'FORM' || tag === 'FIELDSET'
            ) {
                appendToCurrentLine(node);
                return;
            }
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

export function addLineNumbersToCodeBlocks(
    roots: readonly Element[],
    options?: { skipMermaid?: boolean }
): void {
    const skipMermaid = options?.skipMermaid !== false;
    const codeBlocks = queryRoots(roots, 'pre.hljs');
    for (const pre of codeBlocks) {
        // Decorate only `<pre class="hljs">` blocks whose sole meaningful child is a single `<code>`
        // so mixed preformatted HTML like `<pre class="hljs"><code>first\n</code>second</pre>` never
        // drops the newline separating `<code>` from following sibling nodes (W25-10).
        const soleCode = soleCodeChild(pre);
        if (!soleCode) continue;
        if (
            (skipMermaid && soleCode.classList.contains('language-mermaid')) ||
            soleCode.classList.contains('language-vega') ||
            soleCode.classList.contains('language-vega-lite') ||
            soleCode.classList.contains('language-dot') ||
            soleCode.classList.contains('language-graphviz')
        ) {
            continue;
        }

        if (pre.classList.contains('line-numbers')) continue;
        // Preserve raw code text (including trailing LF) before line-number decoration strips it (W5-19).
        recordPreSnapshot(pre);
        pre.classList.add('line-numbers');

        const numbered = buildLineNumberedFragment(soleCode);
        soleCode.replaceChildren(numbered);
    }
}
