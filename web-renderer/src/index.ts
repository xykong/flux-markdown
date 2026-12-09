import { FollowFile, type FollowSnapshot, blockElement, documentSelection, lastBlockLine, lineStart, queryRoots, uniqueHeadingSlug, waitForSafeCommit } from './follow-file';
import { installSelectionCopy } from './selection-copy';
import { copySelectionWithFormat, type DefaultCopyFormat, rememberRenderedSource } from './selection-content';
import { relativeImageSource } from './image-source';
import './styles/selection-copy.css';
import { diagramActionResult } from './diagram-actions';
import { beginReadingRender, finishReadingRender, captureReadingState, restoreReadingState, resyncScrollPosition, navigateReadingHistory, updateNavigation, jumpToReadingTarget, saveReadingState, ReadingState } from './reading-state';
import { closeDiagramFocus, stepFocusedDiagram, scrollReadingSurface } from './diagram-focus';
import { setReadingZoom, requestReadingZoom, applyPinchZoom, requestPinchZoom, resetZoomAt, ZoomPoint } from './reading-zoom';
import './math-compat';
import { installSVGZoom } from './svg-zoom';
import { constrainSVGImage } from './svg-image-layout';
import { installMermaidLayout } from './mermaid-layout';
import './styles/mermaid-layout.css';
import { preserveLetterSequences } from './typography';
import { installBlockCopy, blockCopyResult, CopyController } from './block-copy';
import './styles/block-copy.css';
import { installErrorFeedback, setFeedbackGeneration, feedbackGeneration } from './error-feedback';
import { waitForExportReady, prepareExport, ExportPreparation } from './export-readiness';
import { sanitizeDocumentFragment, sanitizeDiagramHTML } from './safe-html';
import { renderTSVTable } from './tsv';
import { installMathSyntax } from './math-syntax';
import { rememberMathSource, uniqueMathTargets } from './math-source-store';
import { rememberDiagramSource } from './diagram-source-store';
import { prepareMathPrint } from './math-print';
import { separateMathLinks } from './math-reference-links';
import { installMathLayout } from './math-layout';
import './styles/math.css';
let restoreMathPrint: (() => void) | undefined;
let disposeMathLayout: (() => void) | undefined;
let disposeSVGZoom: (() => void) | undefined;
let disposeMermaidLayout: (() => void) | undefined;
window.addEventListener('beforeprint', () => {
    restoreMathPrint?.();
    const root = document.getElementById('markdown-preview');
    restoreMathPrint = root ? prepareMathPrint(root) : undefined;
});
window.addEventListener('afterprint', () => { restoreMathPrint?.(); restoreMathPrint = undefined; });
import './styles/tsv.css';
/**
 * Escapes colons inside Gantt task labels when the metadata delimiter is
 * written as a spaced colon. Mermaid's lexer always splits at the first raw
 * colon, while `#colon;` is decoded back to a visible colon after parsing.
 */
export function preprocessMermaidGanttTaskColons(code: string): string {
    let foundGanttHeader = false;
    const directivePattern = /^(?:%%|---|title\b|dateFormat\b|inclusiveEndDates\b|topAxis\b|axisFormat\b|tickInterval\b|includes\b|excludes\b|todayMarker\b|weekday\b|weekend\b|section\b|click\b|accTitle\b|accDescr(?:iption)?\b)/i;
    const taskTags = new Set(['active', 'done', 'crit', 'milestone', 'vert']);

    return code.replace(/[^\r\n]+/g, (line) => {
        const trimmedLine = line.trim();
        if (/^gantt$/i.test(trimmedLine)) {
            foundGanttHeader = true;
            return line;
        }
        if (!foundGanttHeader || !trimmedLine || directivePattern.test(trimmedLine)) {
            return line;
        }

        const delimiterPattern = /\s+:/g;
        let delimiterIndex = -1;
        let match: RegExpExecArray | null;
        while ((match = delimiterPattern.exec(line)) !== null) {
            const candidateIndex = match.index + match[0].length - 1;
            const fields = line.slice(candidateIndex + 1).split(',').map((field) => field.trim());
            while (fields.length > 0 && taskTags.has(fields[0].toLowerCase())) {
                fields.shift();
            }
            if (fields.length >= 1 && fields.length <= 3 && fields.every(Boolean)) {
                delimiterIndex = candidateIndex;
            }
        }

        const title = delimiterIndex >= 0 ? line.slice(0, delimiterIndex) : '';
        if (!title.includes(':')) {
            return line;
        }

        return title.replace(/:/g, '#colon;') + line.slice(delimiterIndex);
    });
}

/**
 * Pre-processes Mermaid diagram source code before handing it to mermaid.render().
 *
 * Mermaid v11 does NOT convert `\n` to `<br>` for unquoted node labels —
 * the `\n` passes through `marked` as literal text and is never line-broken.
 * Only double-quoted STR labels (`A["text\nline2"]`) get a `<br>` because they
 * go through a different internal path. Everything else needs pre-processing.
 *
 * Cases handled here:
 *   1. `participant/actor X as "label"` — quotes are preserved verbatim by
 *      Mermaid's parser; we strip them and convert any \n inside.
 *   2. Double-quoted labels `A["...\n..."]` — STR path; we convert \n.
 *   3. Unquoted bracket labels `A[...\n...]`, `A{...\n...}`, `A(...\n...)` —
 *      Mermaid passes \n as literal text; we convert to <br/>.
 *
 * The bracket passes use a character-class exclusion pattern so they never
 * touch content that starts with `"` (already handled by pass 2) and never
 * cross bracket boundaries.
 */
export function preprocessMermaidNewlines(code: string): string {
    // 1. Strip quotes from `participant/actor X as "label"` and convert \n.
    let result = code.replace(
        /((?:participant|actor)\s+\S+\s+as\s+)"((?:[^"\\]|\\.)*)"/g,
        (_match, prefix: string, inner: string) => prefix + inner.replace(/\\n/g, '<br/>')
    );

    // 2. Convert \n inside double-quoted node labels.
    result = result.replace(/"((?:[^"\\]|\\.)*)"/g, (_match, inner: string) => {
        return '"' + inner.replace(/\\n/g, '<br/>') + '"';
    });

    // 3a. Unquoted square-bracket labels: A[text\ntext]
    result = result.replace(/\[([^\]"]*?\\n[^\]"]*?)\]/g, (_match, inner: string) => {
        return '[' + inner.replace(/\\n/g, '<br/>') + ']';
    });

    // 3b. Unquoted round-bracket labels: A(text\ntext)
    result = result.replace(/\(([^)"]*?\\n[^)"]*?)\)/g, (_match, inner: string) => {
        return '(' + inner.replace(/\\n/g, '<br/>') + ')';
    });

    // 3c. Unquoted curly-bracket labels (diamond/hexagon nodes): A{text\ntext}
    result = result.replace(/\{([^}"]*?\\n[^}"]*?)\}/g, (_match, inner: string) => {
        return '{' + inner.replace(/\\n/g, '<br/>') + '}';
    });

    return result;
}

function escapeHtml(text: string): string {
    const map: Record<string, string> = {
        '&': '&amp;',
        '<': '&lt;',
        '>': '&gt;',
        '"': '&quot;',
        "'": '&#039;'
    };
    return text.replace(/[&<>"']/g, (char) => map[char]);
}

function logToSwift(message: string) {
    try {
        // @ts-ignore
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.logger) {
            // @ts-ignore
            window.webkit.messageHandlers.logger.postMessage(message);
        } else {
            console.log("Swift logger not found: " + message);
        }
    } catch (e) {
        console.log("Failed to log to Swift:", e);
    }
}

window.onerror = function(message, source, lineno, _colno, _error) {
    logToSwift(`JS Error: ${message} at ${source}:${lineno}`);
};

logToSwift("JS: index.ts loaded, starting execution...");

import 'github-markdown-css/github-markdown.css';
import './styles/highlight-adaptive.css';
import './styles/table-of-contents.css';
import './styles/image-fallback.css';
import './styles/search.css';
import './styles/source-view.css';
import './styles/callouts.css';
import './styles/print.css';
import './styles/help-overlay.css';
import './styles/blockquote-collapse.css';
import './styles/diff-animations.css';
import './styles/line-numbers.css';
import './styles/position-navigation.css';
import './styles/finder-pane.css';
import './styles/typst.css';
import './styles/rtl.css';

import MarkdownIt from 'markdown-it';
import hljs from 'highlight.js/lib/core';
import * as jsyaml from 'js-yaml';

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

const LANG_ALIASES: Record<string, string> = {
    'js': 'javascript',
    'ts': 'typescript',
    'py': 'python',
    'sh': 'bash',
    'rb': 'ruby',
    'kt': 'kotlin',
    'cs': 'csharp',
    'c++': 'cpp',
    'objc': 'objectivec',
    'ps1': 'powershell',
    'proto': 'protobuf',
    'gql': 'graphql',
    'mk': 'makefile',
    'text': 'plaintext',
    'hs': 'haskell',
    'ex': 'elixir',
    'exs': 'elixir',
};

function resolveLanguage(lang: string): string {
    const lower = lang.toLowerCase();
    return LANG_ALIASES[lower] ?? lower;
}

import emoji from 'markdown-it-emoji';
import { largePreviewEmoji } from './emoji';
import { quickLookTokenBatches } from './quicklook-token-batches';
// @ts-ignore
import footnote from 'markdown-it-footnote';
// @ts-ignore
import taskLists from 'markdown-it-task-lists';
// @ts-ignore
import mark from 'markdown-it-mark';
// @ts-ignore
import sub from 'markdown-it-sub';
// @ts-ignore
import sup from 'markdown-it-sup';
// @ts-ignore
import anchor from 'markdown-it-anchor';
import githubAlerts from 'markdown-it-github-alerts';
import definitionLists from 'markdown-it-deflist';
import abbreviations from 'markdown-it-abbr';
import insertions from 'markdown-it-ins';

import { findSourceLineTarget, DocumentPosition } from './position-navigation';
import { extractHeadings, buildHeadingTree, headingSlug, type HeadingNode } from './outline';
import { TableOfContents } from './table-of-contents';
import { ReadingStatus } from './reading-status';
import { ReadingControls, updateReadingControlsLayout, captureReadingAnchor, restoreReadingAnchor } from './reading-controls';
import { SearchEngine } from './search';
import { SearchUI } from './search-ui';
import { HelpOverlay } from './help-overlay';
import { BlockquoteCollapse } from './blockquote-collapse';
import { detectRtlContent } from './rtl';
import { DiffAnimator } from './diff-animator';
import { computeLineDiff } from './diff-engine';
import { rendererLabels } from './renderer-strings';

function extractFrontMatter(text: string): { yaml: string | null; body: string } {
    if (!text.startsWith('---')) {
        return { yaml: null, body: text };
    }
    const endIndex = text.indexOf('\n---', 3);
    if (endIndex === -1) {
        return { yaml: null, body: text };
    }
    const yaml = text.slice(3, endIndex).trim();
    const body = text.slice(endIndex + 4).replace(/^(?:[ \t]*\r?\n)+/, '');
    return { yaml, body };
}

function yamlValueToHtml(value: unknown): string {
    if (value === null || value === undefined) return '';
    if (value instanceof Date) {
        return escapeHtml(value.toISOString().slice(0, 10));
    }
    if (Array.isArray(value)) {
        return '<ul>' + value.map(v => `<li>${yamlValueToHtml(v)}</li>`).join('') + '</ul>';
    }
    if (typeof value === 'object') {
        return yamlObjectToTable(value as Record<string, unknown>);
    }
    return escapeHtml(String(value));
}

function yamlObjectToTable(obj: Record<string, unknown>): string {
    const rows = Object.entries(obj).map(([k, v]) => {
        return `<tr><th>${escapeHtml(k)}</th><td>${yamlValueToHtml(v)}</td></tr>`;
    }).join('');
    return `<table class="yaml-frontmatter"><tbody>${rows}</tbody></table>`;
}

function renderFrontMatterHtml(yamlStr: string): string {
    try {
        const parsed = jsyaml.load(yamlStr);
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
            return `<pre class="hljs"><code class="language-yaml">${escapeHtml(yamlStr)}</code></pre>`;
        }
        return yamlObjectToTable(parsed as Record<string, unknown>);
    } catch {
        return `<pre class="hljs"><code class="language-yaml">${escapeHtml(yamlStr)}</code></pre>`;
    }
}

const sourceWrappedRules = new WeakSet<object>();
function installSourceRuleWrappers(instance: MarkdownIt): void {

    for (const name of Object.keys(instance.renderer.rules)) {
        const original = instance.renderer.rules[name];
        if (!original || sourceWrappedRules.has(original)) continue;
        const wrapped: typeof original = (tokens, index, options, env, renderer) => {
            const html = original(tokens, index, options, env, renderer);
            const token = tokens[index];
            if (!token.block || !token.map || token.nesting < 0 || name === 'inline' || /^<[a-z][\w-]*[^>]*data-source-line=/i.test(html)) return html;
            return html.replace(/^<([a-z][\w-]*)(?=[\s>])/i,
                `<$1 data-source-line="${token.map[0] + 1}" data-source-line-end="${token.map[1]}"`);
        };
        sourceWrappedRules.add(wrapped);
        instance.renderer.rules[name] = wrapped;
    }
}

function copySourceRange(from: HTMLElement, to: HTMLElement): void {
    for (const attribute of ['data-source-line', 'data-source-line-end']) {
        const value = from.getAttribute(attribute);
        if (value !== null) to.setAttribute(attribute, value);
    }
}

function buildMd(enableTypst = true): MarkdownIt {
    const instance = new MarkdownIt({
        html: true,
        breaks: false,
        linkify: true,
        typographer: true,
        highlight: function (str: string, lang: string): string {
            const resolvedLang = resolveLanguage(lang);

            // Typst math blocks — render as placeholder, post-processed async
            if (enableTypst && (lang === 'typst' || lang === 'typst-math')) {
                return '<div class="typst-placeholder" data-typst-source="' +
                    str.replace(/"/g, '&quot;').replace(/\n/g, '&#10;') +
                    '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
            }

            if (resolvedLang && hljs.getLanguage(resolvedLang)) {
                try {
                    return '<pre class="hljs"><code>' +
                        hljs.highlight(str, { language: resolvedLang, ignoreIllegals: true }).value +
                        '</code></pre>';
                } catch (__) { }
            }
            const codeClass = lang ? 'language-' + escapeHtml(lang) : '';
            return '<pre class="hljs"><code class="' + codeClass + '">' + instance.utils.escapeHtml(str) + '</code></pre>';
        }
    });

    const originalValidateLink = instance.validateLink.bind(instance);
    instance.validateLink = function(url: string): boolean {
        if (url.startsWith('data:') || url.startsWith('local-md://')) {
            return true;
        }
        return originalValidateLink(url);
    };

    instance.use(preserveLetterSequences);
    instance.use(footnote);
    instance.use(taskLists);
    instance.use(mark);
    instance.use(sub);
    instance.use(sup);
    instance.use(anchor, {
        permalink: false,
        getTokensText: (tokens: Array<{type:string;content:string}>) => tokens.filter(token => ['text', 'code_inline', 'flux_math_inline'].includes(token.type)).map(token => token.content).join(''),
        // Shares slugs with blocks parsed earlier when Follow parses only a tail.
        slugifyWithState: (text: string, state: { env: { headingSlugs?: Set<string> } }) => uniqueHeadingSlug(headingSlug(text), state.env)
    });
    instance.use(githubAlerts);
    instance.use(definitionLists);
    instance.use(abbreviations);
    instance.use(insertions);

    const defaultImageRender = instance.renderer.rules.image || function(tokens: any, idx: any, options: any, env: any, self: any) {
        return self.renderToken(tokens, idx, options);
    };

    instance.renderer.rules.image = function (tokens: any, idx: any, options: any, env: any, self: any) {
        const token = tokens[idx];
        const srcIndex = token.attrIndex('src');
        if (srcIndex >= 0) {
            const originalSrc = token.attrs[srcIndex][1];
            if (env.canChooseImageFolder && /^\/(?!\/)/.test(originalSrc)) token.attrSet('data-choose-image-folder', 'true');
            if (relativeImageSource(originalSrc)) token.attrSet('data-original-image-source', originalSrc);
            token.attrs[srcIndex][1] = resolveImageSource(originalSrc, env);
        }
        return defaultImageRender(tokens, idx, options, env, self);
    };

    instance.core.ruler.push('original-source-lines', state => {
        const offset = Number(state.env.sourceLineOffset || 0);
        for (const token of state.tokens) {
            if (token.map) token.map = [token.map[0] + offset, token.map[1] + offset];
        }
    });
    const defaultRenderToken = instance.renderer.renderToken.bind(instance.renderer);
    instance.renderer.renderToken = function(tokens: any[], idx: number, options: any): string {
        const token = tokens[idx];
        if (token.map && token.map.length >= 2 && (token.nesting === 1 || token.nesting === 0)) {
            token.attrSet('data-source-line', String(token.map[0] + 1));
            token.attrSet('data-source-line-end', String(token.map[1]));
        }
        return defaultRenderToken(tokens, idx, options);
    };

    return instance;
}

const md: MarkdownIt = buildMd();
let renderGeneration = 0;
let completedRenderGeneration = -1;
let followFile: FollowFile | undefined;
let renderedDocumentIdentity: string | undefined;
let followSnapshot: FollowSnapshot | undefined;
/** Options that change rendered output; per-call values are excluded. */
function followKey(options: RenderOptions): string {
    const config: RenderOptions = {...options};
    delete config.renderVersion; delete config.prevContent; delete config.imageData; delete config.followAppendBase; delete config.readingState;
    // Native dictionaries arrive in no fixed key order; sort so equal options give equal keys.
    return JSON.stringify(config, Object.keys(config).sort());
}
/** The retained snapshot, when appending can re-parse from its last block. */
function reusableSnapshot(text: string, key: string, prefix: string, root: HTMLElement): (FollowSnapshot & { restart: NonNullable<FollowSnapshot['restart']> }) | undefined {
    const snapshot = followSnapshot;
    const restart = snapshot?.restart;
    if (!snapshot || !restart || snapshot.key !== key || snapshot.hasDefinitions || snapshot.prefix !== prefix || !text.startsWith(snapshot.text)) return undefined;
    // Math numbering and references span the whole document.
    if (snapshot.firstMathLine !== undefined && snapshot.firstMathLine <= restart.line) return undefined;
    return blockElement(root, restart.line + 1) ? { ...snapshot, restart } : undefined;
}
function hasDefinitions(environment: { references: Record<string, unknown>; abbreviations?: Record<string, string>; footnotes?: unknown }): boolean {
    return !!environment.footnotes || Object.keys(environment.references).length > 0 ||
        Object.keys(environment.abbreviations ?? {}).length > 0;
}
/**
 * Splits a rendered document into commit slices: a small first slice nearest the
 * reading position (the beginning, or the end while following), then larger ones.
 * Each slice holds whole top-level nodes in document order.
 */
function progressiveSlices(nodes: ChildNode[], fromEnd: boolean, firstChars = 24_000, sliceChars = 96_000): ChildNode[][] {
    const slices: ChildNode[][] = [];
    let current: ChildNode[] = [];
    let size = 0;
    for (const node of fromEnd ? [...nodes].reverse() : nodes) {
        current.push(node);
        size += node.textContent?.length ?? 0;
        if (node instanceof Element && size >= (slices.length ? sliceChars : firstChars)) {
            slices.push(fromEnd ? current.reverse() : current);
            current = []; size = 0;
        }
    }
    if (current.length) slices.push(fromEnd ? current.reverse() : current);
    return slices;
}
/**
 * Yields between commit slices. A visible page yields through a timer so WebKit can
 * paint and handle input in between; a hidden page has nothing to paint and slows
 * timers to about once a second, so it yields through a message task instead.
 */
/** Above this many characters, distant top-level blocks skip layout and paint. */
const LARGE_DOCUMENT_CHARS = 400_000;
const nextTask = () => new Promise<void>(resolve => {
    if (document.visibilityState !== 'hidden' || typeof MessageChannel === 'undefined') { setTimeout(resolve, 0); return; }
    const channel = new MessageChannel();
    channel.port1.onmessage = () => { channel.port1.close(); resolve(); };
    channel.port2.postMessage(null);
});
Object.assign(window, {
    setQuickLookFollow: (enabled: boolean) => { readingStatus?.waiting(false); followFile?.set(enabled); },
    quickLookFollowWaiting: (on: boolean) => readingStatus?.waiting(on),
    quickLookFollowStatus: () => followFile?.status() ?? {active:false,paused:false,selected:false}
});
type RenderResult = void | {needsFullRender: true};
let currentRender: Promise<RenderResult> = Promise.resolve();
window.waitForExportReady = async (timeoutMs = 15000) => {
    const generation = renderGeneration;
    const started = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const checkCurrent = () => {
        if (generation !== renderGeneration) throw new Error('Document changed during export');
    };
    try {
        await Promise.race([
            currentRender,
            new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new Error('Export rendering timed out')), timeoutMs); }),
        ]);
        checkCurrent();
        await waitForExportReady(Math.max(1, timeoutMs - (Date.now() - started)), checkCurrent);
        checkCurrent();
    } finally {
        if (timer !== undefined) clearTimeout(timer);
    }
};
window.prepareExport = () => {closeDiagramFocus();return prepareExport(() => window.waitForExportReady());};
window.waitForRenderComplete = async () => {
    const generation = renderGeneration;
    await currentRender;
    if (generation !== renderGeneration) throw new Error("Document changed during export");
};
window.invalidateRender = () => { disposeBlockCopy(); renderedDocumentIdentity = undefined; ++renderGeneration; };
const diffAnimator = new DiffAnimator();

let toc: TableOfContents | null = null;
let readingControls: ReadingControls | null = null;
let readingStatus: ReadingStatus | null = null;
let searchEngine: SearchEngine | null = null;
let searchUI: SearchUI | null = null;
let helpOverlay: HelpOverlay | null = null;
let blockCopy: CopyController | null = null;
let disposeSelectionCopy: (() => void) | undefined;
function disposeBlockCopy(): void { disposeSelectionCopy?.(); disposeSelectionCopy = undefined; blockCopy?.dispose(); blockCopy = null; }
let blockquoteCollapse: BlockquoteCollapse | null = null;
let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;

let graphvizInstance: { dot: (src: string) => string } | null = null;
let lastShowLineNumbers: boolean = false;

interface RenderOptions {
    filename?: string;
    baseUrl?: string;
    canChooseImageFolder?: boolean;
    theme?: string;
    imageData?: Record<string, string>;
    fontSize?: number;
    codeHighlightTheme?: string;
    documentId?: string;
    readingState?: ReadingState;
    enableMermaid?: boolean;
    enableKatex?: boolean;
    enableTypst?: boolean;
    enableEmoji?: boolean;
    context?: 'quicklook' | 'app' | 'finder';
    uiLanguage?: string;
    contentsSide?: string;
    collapseBlockquotes?: boolean;
    prevContent?: string;
    showLineNumbers?: boolean;
    showCopyButtons?: boolean;
    selectionCopy?: boolean;
    defaultCopyFormat?: DefaultCopyFormat;
    followFile?: boolean;
    /** Follow sends only appended text; this is the length of the source it extends. */
    followAppendBase?: number;
    /** A tail window of a larger file: the 0-based file line its text starts at. */
    sourceLineStart?: number;
    /** Set false to commit a full render in one step (tests compare against it). */
    progressive?: boolean;
    documentGeneration?: string;
    renderVersion?: number;
    format?: 'markdown' | 'tsv';
    isTruncated?: boolean;
}

function imageDataForSource(source: string, imageData?: Record<string, string>): string | undefined {
    const cleanSource = source.startsWith('./') ? source.slice(2) : source;
    return imageData?.[source] || imageData?.[cleanSource] || imageData?.[`./${cleanSource}`];
}

function resolveImageSource(source: string, options: RenderOptions): string {
    const inlinedSource = imageDataForSource(source, options.imageData);
    if (inlinedSource) return inlinedSource;

    const isRemoteOrEmbedded = /^(?:https?:|data:|blob:|local-md:)/i.test(source) || source.startsWith('//');
    const hasUnsupportedScheme = /^[a-z][a-z0-9+.-]*:/i.test(source) && !source.startsWith('file:');
    if (isRemoteOrEmbedded || hasUnsupportedScheme || !options.baseUrl) return source;

    try {
        const baseHref = `file://${options.baseUrl.replace(/\/$/, '')}/`;
        const fileURL = source.startsWith('file:') ? new URL(source) : new URL(source, baseHref);
        const cacheBust = options.renderVersion != null ? `?v=${options.renderVersion}` : '';
        return `local-md://${fileURL.pathname}${cacheBust}`;
    } catch {
        return source;
    }
}

function prepareRenderedImages(roots: readonly Element[], options: RenderOptions): void {
    (queryRoots(roots, 'img[src]') as HTMLImageElement[]).forEach(img => {
        img.addEventListener('error', () => img.classList.add('image-load-failed'));
        img.addEventListener('load', () => img.classList.remove('image-load-failed'));

        const source = img.getAttribute('src');
        if (!source) return;
        if (!options.canChooseImageFolder) delete img.dataset.chooseImageFolder;
        else if (/^\/(?!\/)/.test(source)) img.dataset.chooseImageFolder = 'true';
        // Raw HTML images bypass markdown-it's image rule.
        if (relativeImageSource(source)) img.setAttribute('data-original-image-source', source);
        const resolvedSource = constrainSVGImage(img, resolveImageSource(source, options));
        if (resolvedSource !== source) img.setAttribute('src', resolvedSource);
    });
}

let currentContext: 'quicklook' | 'app' | 'finder' = 'app';

const HLJS_THEMES: Record<string, string> = {
    'github': `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{color:#24292e;background:#fff}.hljs-doctag,.hljs-keyword,.hljs-meta .hljs-keyword,.hljs-template-tag,.hljs-template-variable,.hljs-type,.hljs-variable.language_{color:#d73a49}.hljs-title,.hljs-title.class_,.hljs-title.class_.inherited__,.hljs-title.function_{color:#6f42c1}.hljs-attr,.hljs-attribute,.hljs-literal,.hljs-meta,.hljs-number,.hljs-operator,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-id,.hljs-variable{color:#005cc5}.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:#032f62}.hljs-built_in,.hljs-symbol{color:#e36209}.hljs-code,.hljs-comment,.hljs-formula{color:#6a737d}.hljs-name,.hljs-quote,.hljs-selector-pseudo,.hljs-selector-tag{color:#22863a}.hljs-subst{color:#24292e}.hljs-section{color:#005cc5;font-weight:700}.hljs-bullet{color:#735c0f}.hljs-emphasis{color:#24292e;font-style:italic}.hljs-strong{color:#24292e;font-weight:700}.hljs-addition{color:#22863a;background-color:#f0fff4}.hljs-deletion{color:#b31d28;background-color:#ffeef0}`,
    'monokai': `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{background:#272822;color:#ddd}.hljs-keyword,.hljs-literal,.hljs-name,.hljs-number,.hljs-selector-tag,.hljs-strong,.hljs-tag{color:#f92672}.hljs-code{color:#66d9ef}.hljs-attr,.hljs-attribute,.hljs-link,.hljs-regexp,.hljs-symbol{color:#bf79db}.hljs-addition,.hljs-built_in,.hljs-bullet,.hljs-emphasis,.hljs-section,.hljs-selector-attr,.hljs-selector-pseudo,.hljs-string,.hljs-subst,.hljs-template-tag,.hljs-template-variable,.hljs-title,.hljs-type,.hljs-variable{color:#a6e22e}.hljs-class .hljs-title,.hljs-title.class_{color:#fff}.hljs-comment,.hljs-deletion,.hljs-meta,.hljs-quote{color:#75715e}.hljs-doctag,.hljs-keyword,.hljs-literal,.hljs-section,.hljs-selector-id,.hljs-selector-tag,.hljs-title,.hljs-type{font-weight:700}`,
    'atom-one-dark': `pre code.hljs{display:block;overflow-x:auto;padding:1em}code.hljs{padding:3px 5px}.hljs{color:#abb2bf;background:#282c34}.hljs-comment,.hljs-quote{color:#5c6370;font-style:italic}.hljs-doctag,.hljs-formula,.hljs-keyword{color:#c678dd}.hljs-deletion,.hljs-name,.hljs-section,.hljs-selector-tag,.hljs-subst{color:#e06c75}.hljs-literal{color:#56b6c2}.hljs-addition,.hljs-attribute,.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:#98c379}.hljs-attr,.hljs-number,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-pseudo,.hljs-template-variable,.hljs-type,.hljs-variable{color:#d19a66}.hljs-bullet,.hljs-link,.hljs-meta,.hljs-selector-id,.hljs-symbol,.hljs-title{color:#61aeee}.hljs-built_in,.hljs-class .hljs-title,.hljs-title.class_{color:#e6c07b}.hljs-emphasis{font-style:italic}.hljs-strong{font-weight:700}.hljs-link{text-decoration:underline}`,
};

const GITHUB_DARK_OVERRIDE = `[data-theme="dark"] .hljs{color:#c9d1d9;background:#0d1117}[data-theme="dark"] .hljs-doctag,[data-theme="dark"] .hljs-keyword,[data-theme="dark"] .hljs-meta .hljs-keyword,[data-theme="dark"] .hljs-template-tag,[data-theme="dark"] .hljs-template-variable,[data-theme="dark"] .hljs-type,[data-theme="dark"] .hljs-variable.language_{color:#ff7b72}[data-theme="dark"] .hljs-title,[data-theme="dark"] .hljs-title.class_,[data-theme="dark"] .hljs-title.class_.inherited__,[data-theme="dark"] .hljs-title.function_{color:#d2a8ff}[data-theme="dark"] .hljs-attr,[data-theme="dark"] .hljs-attribute,[data-theme="dark"] .hljs-literal,[data-theme="dark"] .hljs-meta,[data-theme="dark"] .hljs-number,[data-theme="dark"] .hljs-operator,[data-theme="dark"] .hljs-selector-attr,[data-theme="dark"] .hljs-selector-class,[data-theme="dark"] .hljs-selector-id,[data-theme="dark"] .hljs-variable{color:#79c0ff}[data-theme="dark"] .hljs-meta .hljs-string,[data-theme="dark"] .hljs-regexp,[data-theme="dark"] .hljs-string{color:#a5d6ff}[data-theme="dark"] .hljs-built_in,[data-theme="dark"] .hljs-symbol{color:#ffa657}[data-theme="dark"] .hljs-code,[data-theme="dark"] .hljs-comment,[data-theme="dark"] .hljs-formula{color:#8b949e}[data-theme="dark"] .hljs-name,[data-theme="dark"] .hljs-quote,[data-theme="dark"] .hljs-selector-pseudo,[data-theme="dark"] .hljs-selector-tag{color:#7ee787}[data-theme="dark"] .hljs-subst{color:#c9d1d9}[data-theme="dark"] .hljs-section{color:#1f6feb;font-weight:700}[data-theme="dark"] .hljs-bullet{color:#f2cc60}[data-theme="dark"] .hljs-emphasis{color:#c9d1d9;font-style:italic}[data-theme="dark"] .hljs-strong{color:#c9d1d9;font-weight:700}[data-theme="dark"] .hljs-addition{color:#aff5b4;background-color:#033a16}[data-theme="dark"] .hljs-deletion{color:#ffdcd7;background-color:#67060c}`;

function applyCodeTheme(theme: string): void {
    const styleId = 'hljs-override-theme';
    let styleEl = document.getElementById(styleId) as HTMLStyleElement | null;
    const css = HLJS_THEMES[theme];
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

function addLineNumbersToCodeBlocks(container: HTMLElement): void {
    const codeBlocks = container.querySelectorAll('pre.hljs');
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
        pre.classList.add('line-numbers');
        const codeEl = pre.querySelector('code');
        if (!codeEl) continue;

        const rawHtml = codeEl.innerHTML;
        const html = rawHtml.endsWith('\n') ? rawHtml.slice(0, -1) : rawHtml;
        const lines = html.split('\n');

        const wrappedLines = lines.map((lineHtml, i) =>
            `<span class="code-line" data-line="${i + 1}">${lineHtml}</span>`
        ).join('\n');

        codeEl.innerHTML = wrappedLines;
    }
}

declare global {
    interface Window {
        navigateDocumentPosition: (position: DocumentPosition) => boolean;
        waitForRenderComplete: () => Promise<void>;
        waitForExportReady: (timeoutMs?: number) => Promise<void>;
        prepareExport: () => Promise<ExportPreparation>;
        invalidateRender: () => void;
        verifyQuickLookProbe: (heading: string, boldText: string) => boolean;
        renderMarkdown: (text: string, options?: RenderOptions) => Promise<RenderResult>;
        renderSource: (text: string, theme: string, prevContent?: string, options?: RenderOptions) => void;
        clearDiffMarks: () => void;
        setContentsSide: (side: string) => void;
        updateTheme: (theme: string) => void;
        exportHTML: () => string;
        setZoomLevel: (level: number, point?: ZoomPoint) => void;
        resetZoomAt: (point: ZoomPoint) => number | null;
        applyPinchZoom: (base: number, delta: number, point: ZoomPoint) => number | null;
        requestPinchZoom: (base: number, delta: number, point: ZoomPoint) => number | null;
        requestZoomLevel: (level: number, point?: ZoomPoint) => void;
        setFontSize: (px: number) => void;
        setDefaultCopyFormat: (format: string) => void;
        adjustFontSize: (delta: number) => void;
        showSearch: () => void;
        hideSearch: () => void;
        toggleSearch: () => void;
        showHelp: () => void;
        hideHelp: () => void;
        toggleHelp: () => void;
    }
}

async function renderVegaDiagrams(roots: readonly Element[], theme: string, isCurrent: () => boolean): Promise<void> {
    const vegaBlocks = queryRoots(roots, 'pre.hljs code.language-vega, pre.hljs code.language-vega-lite');
    if (vegaBlocks.length === 0) return;

    const needsVegaLite = vegaBlocks.some(block => block.classList.contains('language-vega-lite'));
    let vegaModule: typeof import('vega') | null = null;
    let vegaLiteModule: typeof import('vega-lite') | null = null;
    try {
        if (needsVegaLite) {
            [vegaModule, vegaLiteModule] = await Promise.all([import('vega'), import('vega-lite')]);
        } else {
            vegaModule = await import('vega');
        }
        if (!isCurrent()) return;
    } catch (err) {
        logToSwift('[Vega] Failed to load modules: ' + err);
        if (isCurrent()) vegaBlocks.forEach(block => block.parentElement?.classList.add('vega-error', 'module-load-error'));
        return;
    }

    for (const block of vegaBlocks) {
        const pre = block.parentElement;
        if (!pre) continue;
        const isVegaLite = block.classList.contains('language-vega-lite');
        const src = block.textContent || '';
        try {
            const rawSpec = JSON.parse(src);
            const vegaSpec = isVegaLite ? vegaLiteModule!.compile(rawSpec).spec : rawSpec;
            const isDark = theme === 'dark';
            if (!vegaSpec.config) vegaSpec.config = {};
            vegaSpec.config.background = isDark ? '#0d1117' : '#ffffff';
            const runtime = vegaModule!.parse(vegaSpec);
            const view = new vegaModule!.View(runtime, { renderer: 'svg' });
            let svgStr: string;
            try { svgStr = await view.toSVG(); } finally { view.finalize(); }
            if (!isCurrent()) return;
            const wrapper = document.createElement('div');
            wrapper.className = 'vega-diagram';
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
        } catch (err: unknown) {
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(`[Vega] Render error: ${msg}`);
            const errDiv = document.createElement('div');
            errDiv.className = 'vega-error';
            errDiv.textContent = `Vega error: ${msg}`;
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

async function renderGraphvizDiagrams(roots: readonly Element[], isCurrent: () => boolean): Promise<void> {
    const dotBlocks = queryRoots(roots, 'pre.hljs code.language-dot, pre.hljs code.language-graphviz');
    if (dotBlocks.length === 0) return;

    if (!graphvizInstance) {
        try {
            const { Graphviz } = await import('@hpcc-js/wasm-graphviz');
            if (!isCurrent()) return;
            graphvizInstance = await Graphviz.load() as unknown as { dot: (src: string) => string };
            if (!isCurrent()) return;
        } catch (err) {
            logToSwift('[Graphviz] Failed to load wasm module: ' + err);
            if (isCurrent()) dotBlocks.forEach(block => block.parentElement?.classList.add('graphviz-error', 'module-load-error'));
            return;
        }
    }

    for (const block of dotBlocks) {
        const pre = block.parentElement;
        if (!pre) continue;
        const src = (block.textContent || '').trim();

        if (!src) {
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${rendererLabels().emptyGraphvizSource}`;
            pre.insertAdjacentElement('afterend', errDiv);
            continue;
        }

        try {
            const svgStr = graphvizInstance!.dot(src);
            const wrapper = document.createElement('div');
            wrapper.className = 'graphviz-diagram';
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
        } catch (err: unknown) {
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(`[Graphviz] Render error: ${msg}`);
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${msg}`;
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

let cachedCssText = '';

function collectStylesheetRules(includeWebFonts = true): string {
    let css = '';
    for (const sheet of Array.from(document.styleSheets)) {
        try {
            if (sheet.cssRules) {
                for (const rule of Array.from(sheet.cssRules)) {
                    if (!includeWebFonts && rule.type === CSSRule.FONT_FACE_RULE) continue;
                    if (!css.includes(rule.cssText)) {
                        css += rule.cssText + '\n';
                    }
                }
            }
        } catch (_e) {
        }
    }
    return css;
}

function preloadStylesheets() {
    cachedCssText = collectStylesheetRules();
}

setTimeout(preloadStylesheets, 500);

window.exportHTML = function(): string {
    closeDiagramFocus();
    // SVG mathematics contains its glyph definitions. Unused application font
    // faces otherwise leave broken app-relative requests in standalone HTML.
    let cssText = collectStylesheetRules(!!document.querySelector('#markdown-preview .katex'));

    // Get the core rendered markdown content
    const previewDiv = document.getElementById('markdown-preview');
    // Ensure we clone the content so we don't modify the active DOM
    const clone = previewDiv ? (previewDiv.cloneNode(true) as HTMLElement) : document.createElement('div');
    
    clone.querySelectorAll('.selection-copy-tools, .block-copy-tools, .mermaid-tools, .diagram-tools').forEach(control => control.remove());
    clone.querySelectorAll('.block-copy-host').forEach(host => host.replaceWith(...Array.from(host.childNodes)));
    clone.querySelectorAll('.error-feedback-controls').forEach(control => control.remove());
    clone.querySelectorAll('.error-feedback-region').forEach(region => region.replaceWith(...Array.from(region.childNodes)));
    clone.querySelectorAll('.search-highlight').forEach(mark => mark.replaceWith(document.createTextNode(mark.textContent || '')));
    clone.querySelectorAll('.math-search-highlight, .search-highlight-active').forEach(node => node.classList.remove('math-search-highlight', 'search-highlight-active'));
    clone.querySelectorAll<HTMLElement>('.blockquote-placeholder').forEach(placeholder => {
        const quote = placeholder.nextElementSibling as HTMLElement | null;
        if (quote?.matches('blockquote, .markdown-alert')) quote.style.display = '';
        placeholder.remove();
    });

    // Force all relative image srcs to be absolute file:// or local-md:// URIs
    // so Swift can easily find and replace them with base64 data URIs
    const images = clone.querySelectorAll('img');
    images.forEach(img => {
        if (img.src && !img.src.startsWith('data:')) {
            img.setAttribute('src', img.src);
        }
    });
    // Build the final HTML document
    const finalHtml = `<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Exported Markdown</title>
    <style>
        /* Base document styles */
        body {
            margin: 0;
            padding: 20px;
            background-color: #ffffff;
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji";
        }
        @media (prefers-color-scheme: dark) {
            body {
                background-color: #0d1117;
                color: #c9d1d9;
            }
        }
        .markdown-body {
            box-sizing: border-box;
            min-width: 200px;
            max-width: none;
            margin: 0 auto;
            padding: 45px;
        }
        @media (max-width: 767px) {
            .markdown-body {
                padding: 15px;
            }
        }
        
        /* Extracted application styles */
${cssText}
    </style>
</head>
<body>
    <div class="markdown-body">
${clone.innerHTML}
    </div>
</body>
</html>`;

    return finalHtml;
};

window.setContentsSide = function(side: string) {
    const normalized = side === 'left' ? 'left' : 'right';
    if (document.documentElement.dataset.tocSide === normalized) return;
    const anchor = captureReadingAnchor();
    document.documentElement.dataset.tocSide = normalized;
    if (toc?.isMounted()) toc.updateLayout();
    updateReadingControlsLayout();
    restoreReadingAnchor(anchor);
};

function applyInterfaceDirection(language?: string): boolean {
    const effective = (language || (window as any).__fluxLang || navigator.language || 'en')
        .split('-')[0].toLowerCase();
    const isRtl = effective === 'ar';
    document.documentElement.setAttribute('lang', effective);
    if (isRtl) document.documentElement.setAttribute('dir', 'rtl');
    else document.documentElement.removeAttribute('dir');
    return isRtl;
}

// A resolved JS call alone does not prove that Markdown was rendered.
window.verifyQuickLookProbe = (heading, boldText) => {
    const root = document.getElementById('markdown-preview');
    if (completedRenderGeneration !== renderGeneration || !root?.isConnected ||
        root.classList.contains('source-mode') || root.querySelector('.render-error')) return false;
    const title = root.querySelector('h1');
    const strong = root.querySelector('p strong');
    const visible = (element: Element | null): boolean => {
        if (!element) return false;
        const box = element.getBoundingClientRect();
        if (box.width <= 0 || box.height <= 0) return false;
        for (let node: Element | null = element; node; node = node.parentElement) {
            const style = getComputedStyle(node);
            if (style.display === 'none' || style.visibility === 'hidden' ||
                style.visibility === 'collapse' || style.opacity === '0') return false;
        }
        return true;
    };
    return title?.textContent === heading && strong?.textContent === boldText &&
        visible(root) && visible(title) && visible(strong);
};

window.renderMarkdown = async function (text: string, options: RenderOptions = {}) {
    const followCapable = options.context === 'quicklook' && options.followFile === true && options.format !== 'tsv';
    document.documentElement.dataset.followControl = String(followCapable);
    const documentIdentity = options.documentGeneration || `${options.context || ''}:${options.baseUrl || ''}/${options.filename || ''}`;
    const protectSelection = options.context === 'quicklook' && currentContext === 'quicklook' &&
        renderedDocumentIdentity === documentIdentity && options.format !== 'tsv';
    const outputRoot = document.getElementById('markdown-preview');
    if (!followCapable || (outputRoot && followFile && !followFile.owns(outputRoot))) {
        followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
    }
    if (options.followAppendBase !== undefined) {
        const base = followSnapshot;
        if (!followCapable || followFile?.status().active !== true || !base ||
            base.text.length !== options.followAppendBase || base.key !== followKey(options)) return {needsFullRender: true};
        text = base.text + text;
        options = {...options, prevContent: base.text, followAppendBase: undefined};
    }
    const wasFollowing = followSnapshot !== undefined;
    closeDiagramFocus();
    // While following, the end of the document is the reading position; do not restore another.
    const followingAtStart = followCapable && followFile?.status().active === true;
    const preservedReading = followingAtStart ? undefined : beginReadingRender(options.documentId);
    const callId = ++renderGeneration;
    const isCurrent = () => callId === renderGeneration;
    if (protectSelection && outputRoot && !await waitForSafeCommit(outputRoot,isCurrent)) return;
    if (!protectSelection) {
        disposeBlockCopy();
        disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
        disposeSVGZoom?.(); disposeSVGZoom = undefined;
    }
    logToSwift(`[renderMarkdown:${callId}] START textLen=${text.length}`);
    const outputDiv = document.getElementById('markdown-preview');
    const loadingDiv = document.getElementById('loading-status');

    if (loadingDiv) loadingDiv.style.display = 'none';

    if (!outputDiv) {
        logToSwift("JS Error: markdown-preview element not found");
        return;
    }

    outputDiv.classList.remove('source-mode');
    window.setDefaultCopyFormat(options.defaultCopyFormat ?? 'rich-text');

    document.documentElement.setAttribute('data-document-format', 'markdown');

    if (options.fontSize) {
        outputDiv.style.fontSize = options.fontSize + 'px';
    }

    applyCodeTheme(options.codeHighlightTheme || 'default');

    if (options.baseUrl) {
        document.querySelectorAll<HTMLLinkElement>('link[rel="stylesheet"]').forEach(link => {
            link.setAttribute('href', link.href);
        });

        let existingBase = document.querySelector('base');
        if (!existingBase) {
            existingBase = document.createElement('base');
            document.head.insertBefore(existingBase, document.head.firstChild);
        }
        const baseHref = options.baseUrl.endsWith('/') ? options.baseUrl : options.baseUrl + '/';
        existingBase.setAttribute('href', 'file://' + baseHref);
    }

    if (options.context) {
        currentContext = options.context;
        (window as any).__fluxContext = currentContext;
        document.documentElement.setAttribute('data-context', currentContext);
    }

    if (options.contentsSide !== undefined) window.setContentsSide(options.contentsSide);

    if (options.uiLanguage) {
        (window as any).__fluxLang = options.uiLanguage === 'system' ? undefined : options.uiLanguage;
    }
    const interfaceIsRtl = applyInterfaceDirection();

    let currentTheme = options.theme || 'default';
    if (currentTheme === 'system') {
        currentTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default';
    } else if (currentTheme === 'light') {
        currentTheme = 'default';
    }
    const mermaidTheme = currentTheme === 'dark' ? 'dark' : 'default';
    document.documentElement.setAttribute('data-theme', currentTheme);

    try {
        const controlsElement = document.getElementById('reading-controls');
        if (controlsElement && !readingControls?.isMounted()) {
            readingControls?.dispose();
            readingControls = new ReadingControls(controlsElement);
        }
        const statusElement = document.getElementById('reading-status');
        if (statusElement && !readingStatus?.isMounted()) {
            readingStatus?.dispose();
            readingStatus = new ReadingStatus(statusElement);
        }
        if (!toc || !toc.isMounted()) {
            toc?.dispose();
            try { toc = new TableOfContents('toc-container'); } catch (e) {
                logToSwift("JS Warning: TOC initialization failed: " + e);
            }
        }
        if (!searchEngine || !searchUI) {
            try {
                searchEngine = new SearchEngine();
                searchUI = new SearchUI('search-container', searchEngine);
            } catch (e) {
                logToSwift("JS Warning: Search initialization failed: " + e);
            }
        }
        if (!helpOverlay) {
            try {
                helpOverlay = new HelpOverlay();
            } catch (e) {
                logToSwift("JS Warning: HelpOverlay initialization failed: " + e);
            }
        }
        if (!blockquoteCollapse || !document.getElementById('collapse-btn-container')?.contains(document.querySelector('.blockquote-collapse-toggle'))) {
            blockquoteCollapse = null;
            try {
                blockquoteCollapse = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
            } catch (e) {
                logToSwift("JS Warning: BlockquoteCollapse initialization failed: " + e);
            }
        }
        // See styles/line-numbers.css: large pages skip layout of distant blocks.
        document.documentElement.dataset.largeDocument = String(options.format !== 'tsv' && text.length > LARGE_DOCUMENT_CHARS);
        if (options.format === 'tsv') {
            document.documentElement.setAttribute('data-document-format', 'tsv');
            searchEngine?.clear();
            const rendered = renderTSVTable(text, options.isTruncated === true);
            outputDiv.innerHTML = '';
            outputDiv.appendChild(rendered.element);
            outputDiv.setAttribute('dir', 'ltr');
            blockquoteCollapse?.setInitialState(false);
            searchUI?.refresh();
            readingStatus?.render(text, options.filename);
            updateReadingControlsLayout();
            toc?.render([]);
            finishReadingRender(options.readingState,preservedReading);
            completedRenderGeneration = callId;
            logToSwift(`[renderMarkdown:${callId}] TSV rendered rows=${rendered.result.rows.length} columns=${rendered.result.columns}`);
            return;
        }
        // A tail window starts mid-file: a leading --- there is a rule, not front matter.
        const windowLine = options.sourceLineStart ?? 0;
        const { yaml, body } = windowLine > 0 ? { yaml: null, body: text } : extractFrontMatter(text);
        const sourceLineOffset = windowLine + text.slice(0, text.length - body.length).split('\n').length - 1;
        const frontMatterHtml = yaml ? `<div data-source-line="1" data-source-line-end="${sourceLineOffset}">${renderFrontMatterHtml(yaml)}</div>` : '';

        const parser = buildMd(options.enableTypst !== false);
        const largePreview = options.context === 'quicklook' && body.length > LARGE_DOCUMENT_CHARS;
        if (options.enableEmoji !== false) parser.use(largePreview ? largePreviewEmoji : emoji);
        const enableTypst = options.enableTypst !== false;
        const mathNamespace = `fxeq-${callId}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}`;
        const mathSources = installMathSyntax(parser, mathNamespace);

        const renderBody = body;

        const showLineNumbers = options.showLineNumbers !== false;
        document.documentElement.setAttribute('data-line-numbers', showLineNumbers ? 'true' : 'false');
        lastShowLineNumbers = showLineNumbers;

        installSourceRuleWrappers(parser);
        const prefix = text.slice(0, text.length - body.length);
        const key = followKey(options);
        const parseEnvironment = (lineOffset: number, seed?: FollowSnapshot) => ({
            baseUrl: options.baseUrl, canChooseImageFolder: options.canChooseImageFolder, imageData: options.imageData, renderVersion: options.renderVersion, sourceLineOffset: lineOffset,
            references: {} as Record<string, unknown>,
            abbreviations: undefined as Record<string, string> | undefined,
            headingSlugs: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.id)),
            footnotes: undefined as unknown,
        });
        // While following, an append can only extend the last top-level block:
        // re-parse from there and keep every block above it.
        let previous = followCapable && followFile?.status().active === true ? reusableSnapshot(text, key, prefix, outputDiv) : undefined;
        let tailSource = '';
        let environment = parseEnvironment(sourceLineOffset);
        let tokens: ReturnType<typeof parser.parse> = [];
        if (previous) {
            tailSource = text.slice(previous.restart.offset);
            environment = parseEnvironment(previous.restart.line, previous);
            tokens = parser.parse(tailSource, environment);
            // Definitions can change earlier blocks, including by extending an existing definition.
            if (hasDefinitions(environment)) previous = undefined;
        }
        if (!previous) {
            environment = parseEnvironment(sourceLineOffset);
            tokens = parser.parse(renderBody, environment);
        }
        const headingLines = tokens.filter(token => token.type === 'heading_open').map(token => token.map?.[0] ?? 0);
        const parsedHeadings = extractHeadings(tokens).map((heading, index) => ({ line: headingLines[index], level: heading.level, text: heading.text, id: heading.id }));
        const restartLine = previous?.restart.line;
        const headings = previous ? [...previous.headings.filter(heading => heading.line < restartLine!), ...parsedHeadings] : parsedHeadings;
        const outline = buildHeadingTree(headings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] })));
        const tempDiv = document.createElement('div');
        const following = followCapable && followFile?.status().active === true;
        const canBatch = largePreview &&
            options.progressive !== false && !previous && !(following && wasFollowing) && !mathSources.length && !environment.footnotes;
        const batches = canBatch ? quickLookTokenBatches(tokens, following) : [];
        const renderBatch = (index: number) => {
            const {start, end} = batches[index];
            const html = parser.renderer.render(tokens.slice(start, end), parser.options, environment);
            return sanitizeDocumentFragment((start === 0 ? frontMatterHtml : '') + html);
        };
        // On navigation the old view may already have queued DOM mutations.
        // Commit the first new batch before yielding when a document is on screen.
        if (batches.length && !outputDiv.firstElementChild) {
            await nextTask();
            if (!isCurrent()) return;
        }
        const documentFragment = batches.length ? renderBatch(0) :
            sanitizeDocumentFragment((previous ? '' : frontMatterHtml) + parser.renderer.render(tokens, parser.options, environment));

        if (options.enableKatex !== false) {
            documentFragment.querySelectorAll('math').forEach(math => {
                if (math.closest('pre, code, mjx-assistive-mml') || math.parentElement?.closest('math')) return;
                const raw = math.outerHTML;
                const display = math.getAttribute('display') === 'block';
                const sourceBlock = math.closest('[data-source-line]');
                const firstLine = Number(sourceBlock?.getAttribute('data-source-line') || 1);
                const id = `${mathNamespace}-mml-${mathSources.length}`;
                mathSources.push({ id, kind: 'mathml', raw, payload: raw, display, firstLine, lastLine: firstLine });
                const holder = document.createElement(display ? 'div' : 'span');
                holder.className = 'flux-math-source';
                holder.dataset.mathId = id;
                math.replaceWith(holder);
                holder.textContent = raw;
            });
        }
        tempDiv.appendChild(documentFragment);

        if (options.enableKatex !== false && mathSources.length) {
            const placeholders = uniqueMathTargets(tempDiv, mathSources.map(source => source.id));
            try {
                const { renderMathSources } = await import('./math-engine');
                if (!isCurrent()) return;
                const result = await renderMathSources(mathSources, mathNamespace, outputDiv, isCurrent);
                if (!isCurrent()) return;
                let style = document.getElementById('flux-math-styles');
                if (!style) { style = document.createElement('style'); style.id = 'flux-math-styles'; document.head.appendChild(style); }
                style.textContent = result.css;
                for (const item of result.items) {
                    const target = placeholders.get(item.id);
                    if (!target) continue;
                    target.innerHTML = item.html;
                    target.classList.add('flux-math');
                    separateMathLinks(target);
                    const failure = result.errors.find(error => error.sourceId === item.id);
                    if (failure) {
                        target.classList.add('math-error');
                        target.setAttribute('data-math-failure', failure.code);
                        const failedSource = mathSources.find(source => source.id === item.id);
                        if (failedSource) {
                            target.setAttribute('data-math-first', String(failedSource.firstLine));
                            target.setAttribute('data-math-last', String(failedSource.lastLine));
                        }
                        if (failure.code === 'input-limit') target.classList.add('math-input-limit');
                        if (failure.code === 'unsupported-resource') target.classList.add('math-resource-unsupported');
                    }
                }
            } catch (error) {
                if (!isCurrent()) return;
                logToSwift('Math module/render failed: ' + String(error));
                for (const target of placeholders.values()) target?.classList.add('math-error', 'module-load-error');
            }
        }

        const enableMermaid = options.enableMermaid !== false;
        const mermaidBlocks = enableMermaid
            ? tempDiv.querySelectorAll('pre code.language-mermaid')
            : ([] as unknown as NodeListOf<Element>);

        mermaidBlocks.forEach((block, index) => {
            const pre = block.parentElement;
            if (pre) {
                const div = document.createElement('div');
                div.classList.add('mermaid');
                div.textContent = block.textContent || '';
                rememberDiagramSource(div, 'mermaid', div.textContent);
                div.id = `mermaid-${callId}-${index}`;
                copySourceRange(pre, div);
                pre.replaceWith(div);
            }
        });

        logToSwift(`[renderMarkdown:${callId}] UPDATING DOM innerHTML`);
        if (!isCurrent()) return;
        if (protectSelection && !await waitForSafeCommit(outputDiv,isCurrent)) return;
        // No await between the final selection check and installing controls.
        followFile?.status();
        followFile?.captureAnchor();
        rememberRenderedSource(outputDiv, text, windowLine, Object.keys(environment.references).length > 0);
        // Kept blocks keep their copy controls; re-wrapping every code block
        // would invalidate the layout of the whole document.
        if (previous && blockCopy) { disposeSelectionCopy?.(); disposeSelectionCopy = undefined; }
        else disposeBlockCopy();
        disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
        disposeSVGZoom?.(); disposeSVGZoom = undefined;
        searchEngine?.clear();
        const newRestartLine = lastBlockLine(tokens);
        const restartNode = newRestartLine === undefined ? undefined : blockElement(tempDiv, newRestartLine + 1);
        let restartHtml = restartNode?.outerHTML;
        // Decoration below touches only the blocks this render added.
        let roots: Element[] = [outputDiv];
        let slices: ChildNode[][] = [];
        if (previous) {
            const cut = blockElement(outputDiv, previous.restart.line + 1);
            if (!cut) {
                followSnapshot = undefined;
                return window.renderMarkdown(text, options);
            }
            const first = tempDiv.firstElementChild;
            // A final block the append did not change keeps its DOM and decorations.
            const keep = !!first && first.getAttribute('data-source-line') === String(previous.restart.line + 1) && first.outerHTML === previous.restart.html;
            const added = Array.from(tempDiv.childNodes);
            if (keep) {
                added.splice(0, added.indexOf(first!) + 1);
                if (restartNode === first) restartHtml = previous.restart.html;
            }
            for (let node: ChildNode | null = keep ? cut.nextSibling : cut; node;) {
                const next: ChildNode | null = node.nextSibling;
                node.remove();
                node = next;
            }
            outputDiv.append(...added);
            roots = added.filter((node): node is Element => node instanceof Element);
        } else {
            // Nearest pages first; the rest follows in slices that yield to input.
            // Math numbering and layout span the document, so math keeps one commit.
            // A window that re-forms while followed commits in one step: after many
            // incremental updates, each yield between slices costs far more (task 7.4).
            slices = !batches.length && options.progressive !== false && mathSources.length === 0 && !(following && wasFollowing)
                ? progressiveSlices(Array.from(tempDiv.childNodes), following) : [Array.from(tempDiv.childNodes)];
            outputDiv.replaceChildren(...slices[0]);
        }
        if (following) {
            const restartOffset = newRestartLine === undefined ? -1 : previous
                ? (offset => offset < 0 ? -1 : previous!.restart.offset + offset)(lineStart(tailSource, newRestartLine - previous.restart.line))
                : lineStart(text, newRestartLine - windowLine);
            const firstMathLine = mathSources.reduce<number | undefined>((first, source) => first === undefined || source.firstLine < first ? source.firstLine : first, undefined);
            followSnapshot = {
                text, key, prefix, headings,
                restart: newRestartLine !== undefined && restartHtml !== undefined && restartOffset >= 0 ? { line: newRestartLine, offset: restartOffset, html: restartHtml } : undefined,
                hasDefinitions: hasDefinitions(environment), firstMathLine,
            };
        } else {
            followSnapshot = undefined;
        }
        renderedDocumentIdentity = documentIdentity;
        if (followCapable && !followFile) followFile = new FollowFile(outputDiv);
        disposeMathLayout?.();
        const sourceTargets = uniqueMathTargets(outputDiv, mathSources.map(source => source.id));
        for (const source of mathSources) {
            const target = sourceTargets.get(source.id);
            if (target) rememberMathSource(target, source.raw);
        }
        disposeMathLayout = mathSources.length ? installMathLayout(outputDiv) : undefined;
        const batchCount = Math.max(batches.length, slices.length);
        if (toc && batchCount > 1) {
            // Show the contents column now, so later slices do not reflow the whole page,
            // listing only the headings already committed; the full list follows the last slice.
            const committed = new Set(slices[0].flatMap(node => node instanceof Element
                ? [...(node.matches('h1, h2, h3, h4, h5, h6') ? [node] : []), ...Array.from(node.querySelectorAll('h1, h2, h3, h4, h5, h6'))].map(heading => heading.id) : []));
            let shown = headings.filter(heading => committed.has(heading.id));
            // A slice without headings still keeps the column, with the heading nearest to it.
            if (!shown.length && headings.length) shown = [following ? headings[headings.length - 1] : headings[0]];
            toc.render(buildHeadingTree(shown.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        } else if (toc) toc.render(outline);
        prepareRenderedImages(roots, options);
        disposeSVGZoom = installSVGZoom(outputDiv);
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        logToSwift(`[renderMarkdown:${callId}] DOM UPDATED successfully`);

        if (options.showCopyButtons === true && currentContext !== 'finder') {
            if (previous && blockCopy) blockCopy.extend(roots);
            else blockCopy = installBlockCopy(outputDiv, feedbackGeneration());
        }

        if (showLineNumbers) {
            addLineNumbersToCodeBlocks(outputDiv);
        }

        for (let index = 1; index < batchCount; index++) {
            await nextTask();
            if (!isCurrent()) return;
            const slice = batches.length ? Array.from(renderBatch(index).childNodes) : slices[index];
            if (following) outputDiv.prepend(...slice); else outputDiv.append(...slice);
            const sliceRoots = slice.filter((node): node is Element => node instanceof Element);
            prepareRenderedImages(sliceRoots, options);
            blockCopy?.extend(sliceRoots);
            if (showLineNumbers) addLineNumbersToCodeBlocks(outputDiv);
        }
        if (batchCount > 1) {
            // Whole-document controls, once every slice is in place, in separate tasks.
            // A short timer first lets input and paint run after the last slice's layout.
            await (document.visibilityState === 'hidden' ? nextTask() : new Promise<void>(resolve => setTimeout(resolve, 16)));
            if (!isCurrent()) return;
            if (toc) toc.render(outline);
            await nextTask();
            if (!isCurrent()) return;
            disposeSVGZoom?.(); disposeSVGZoom = installSVGZoom(outputDiv);
            disposeSelectionCopy?.(); disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        }

        if (previous) {
            // A Follow update splits here, so the whole-document passes below
            // (highlights, search, reading status) do not lengthen the commit task.
            await nextTask();
            if (!isCurrent()) return;
        }

        if (options.prevContent && options.prevContent.length > 0) {
            const diffs = computeLineDiff(options.prevContent, text).map(diff => windowLine === 0 ? diff : {
                ...diff,
                oldLineNumber: diff.oldLineNumber === null ? null : diff.oldLineNumber + windowLine,
                newLineNumber: diff.newLineNumber === null ? null : diff.newLineNumber + windowLine,
            });
            diffAnimator.annotateRenderDOM(outputDiv, diffs);
        }

        if (blockquoteCollapse) {
            blockquoteCollapse.setInitialState(options.collapseBlockquotes === true);
        }

        if (detectRtlContent(renderBody)) {
            outputDiv.setAttribute('dir', 'rtl');
        } else if (interfaceIsRtl) {
            // Keep the document left-to-right when only the interface is Arabic.
            outputDiv.setAttribute('dir', 'ltr');
        } else {
            outputDiv.removeAttribute('dir');
        }

        if (mermaidBlocks.length > 0) {
            try {
                if (!mermaidInstance) {
                    const mermaidModule = await import('mermaid');
                    if (!isCurrent()) return;
                    mermaidInstance = mermaidModule.default;
                }
                const mermaid = mermaidInstance;
                if (mermaidCurrentTheme !== mermaidTheme) {
                    mermaid.initialize({ startOnLoad: false, theme: mermaidTheme as any, suppressErrorRendering: true });
                    mermaidCurrentTheme = mermaidTheme;
                }

                const mermaidDivs = queryRoots(roots, '.mermaid');
                if (mermaidDivs.some(div => (div.textContent || '').includes('$$'))) {
                    await import('katex/dist/katex.min.css');
                    if (!isCurrent()) return;
                }
                for (const div of mermaidDivs) {
                    const code = div.textContent || '';
                    const processedCode = preprocessMermaidNewlines(
                        preprocessMermaidGanttTaskColons(code)
                    );
                    const id = div.id || `mermaid-${Date.now()}`;
                    try {
                        const { svg } = await mermaid.render(id + '-svg', processedCode);
                        if (!isCurrent()) return;
                        if (protectSelection && !await waitForSafeCommit(outputDiv,isCurrent)) return;
                        div.innerHTML = sanitizeDiagramHTML(svg);
                    } catch (renderErr: any) {
                        const errorMessage = renderErr?.message || String(renderErr);
                        logToSwift(`JS Mermaid render error for ${id}: ${errorMessage}`);
                        div.innerHTML = `<div class="mermaid-error" style="background-color:#fff5f5;border:1px solid #feb2b2;border-radius:6px;padding:16px;">
                            <div style="color:#c53030;font-weight:600;margin-bottom:8px;">${rendererLabels().mermaidSyntaxError}</div>
                            <pre style="background-color:#fed7d7;color:#742a2a;padding:12px;border-radius:4px;overflow-x:auto;font-size:13px;margin:0 0 12px 0;white-space:pre-wrap;">${escapeHtml(errorMessage)}</pre>
                            <details><summary style="cursor:pointer;color:#718096;font-size:12px;">${rendererLabels().showSourceCode}</summary>
                            <pre style="background-color:#f7fafc;color:#2d3748;padding:12px;border-radius:4px;margin-top:8px;overflow-x:auto;font-size:12px;white-space:pre-wrap;">${escapeHtml(code)}</pre></details>
                        </div>`;
                    }
                }
                disposeMermaidLayout = installMermaidLayout(outputDiv);
            } catch (err) {
                logToSwift("JS Error loading/running mermaid: " + err);
                if (isCurrent()) outputDiv.querySelectorAll(".mermaid").forEach(block => block.classList.add("mermaid-error", "module-load-error"));
            }
        }

        if (!isCurrent()) return;
        await renderVegaDiagrams(roots, currentTheme, isCurrent);
        if (!isCurrent()) return;
        await renderGraphvizDiagrams(roots, isCurrent);
        if (!isCurrent()) return;

        // Render Typst math blocks
        if (enableTypst) {
            const typstPlaceholders = queryRoots(roots, '.typst-placeholder');
            if (typstPlaceholders.length > 0) {
                try {
                    const { renderTypstBlock } = await import('./typst-renderer');
                    if (!isCurrent()) return;
                    const context = options.context || 'quicklook';
                    for (const placeholder of typstPlaceholders) {
                        const source = placeholder.getAttribute('data-typst-source') || '';
                        const decodedSource = source
                            .replace(/&quot;/g, '"')
                            .replace(/&#10;/g, '\n')
                            .replace(/&amp;/g, '&');
                        try {
                            const rendered = await renderTypstBlock(decodedSource, context, outputDiv, isCurrent);
                            if (!isCurrent()) return;
                            const block = document.createElement('div');
                            if (protectSelection && !await waitForSafeCommit(outputDiv,isCurrent)) return;
                            block.innerHTML = rendered;
                            const fence = placeholder.closest('pre');
                            if (fence) {
                                copySourceRange(fence, block);
                                fence.replaceWith(block);
                            } else {
                                placeholder.replaceWith(block);
                            }
                        } catch (err) {
                            logToSwift(`JS Typst render error: ${err}`);
                            placeholder.innerHTML = `<div class="typst-math-block typst-error">
                                <div class="typst-error-title">${rendererLabels().typstRenderError}</div>
                                <pre class="typst-error-source">${escapeHtml(decodedSource)}</pre>
                            </div>`;
                        }
                    }
                } catch (err) {
                    logToSwift('JS Error loading typst-renderer: ' + err);
                    if (isCurrent()) outputDiv.querySelectorAll('.typst-placeholder').forEach(block => block.classList.add('typst-error', 'module-load-error'));
                }
            }
        }

        if (!isCurrent()) return;
        searchUI?.refresh();
        readingStatus?.render(text, options.filename, options.prevContent);
        // Refresh the shared active-heading selection after asynchronous diagrams settle.
        window.dispatchEvent(new Event('scroll'));
        finishReadingRender(followingAtStart ? undefined : options.readingState, preservedReading);
        followFile?.restoreAnchor();
        followFile?.settle();
        completedRenderGeneration = callId;
        logToSwift(`[renderMarkdown:${callId}] COMPLETE`);
    } catch (e) {
        if (!isCurrent()) return;
        logToSwift(`[renderMarkdown:${callId}] ERROR: ` + e);
        if (outputDiv) {
            outputDiv.innerHTML = `<div class="render-error" style="color:red;padding:20px;border:1px solid red;border-radius:5px;"><h3>${rendererLabels().renderingError}</h3><pre>${escapeHtml(String(e))}</pre></div>`;
        }
    }
};

const renderMarkdown = window.renderMarkdown;
window.renderMarkdown = (text, options) => {
    currentRender = renderMarkdown(text, options);
    return currentRender;
};

window.renderSource = function(text: string, theme: string, prevContent?: string, options: RenderOptions = {}) {
    followFile?.dispose(); followFile = undefined; followSnapshot = undefined; renderedDocumentIdentity = undefined;
    closeDiagramFocus();
    const preservedReading=beginReadingRender(options.documentId);
    disposeMathLayout?.(); disposeMathLayout = undefined;
    window.__fluxLang = options.uiLanguage === "system" ? undefined : options.uiLanguage ?? window.__fluxLang;
    applyInterfaceDirection();
    disposeBlockCopy();
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    currentRender = Promise.resolve();
    ++renderGeneration;
    searchEngine?.clear();
    logToSwift(`[renderSource] START textLen=${text.length} theme=${theme}`);
    document.documentElement.setAttribute('data-line-numbers', lastShowLineNumbers ? 'true' : 'false');
    const normalizedTheme = (theme === 'light') ? 'default' : theme;
    document.documentElement.setAttribute('data-theme', normalizedTheme);
    const outputDiv = document.getElementById('markdown-preview');
    const loadingDiv = document.getElementById('loading-status');

    if (loadingDiv) loadingDiv.style.display = 'none';

    if (!outputDiv) {
        logToSwift("JS Error: markdown-preview element not found");
        return;
    }

    document.documentElement.dataset.documentFormat = options.format || 'markdown';
    if (options.format === 'tsv') {
        outputDiv.classList.add('source-mode');
        outputDiv.setAttribute('dir', 'ltr');
        const preview = renderTSVTable(text, options.isTruncated === true);
        outputDiv.replaceChildren();
        const notice = preview.element.querySelector('.tsv-truncated, .tsv-empty');
        if (notice) outputDiv.appendChild(notice);
        const pre = document.createElement('pre');
        // The source remains literal and bounded, including any incomplete final record.
        pre.textContent = text;
        outputDiv.appendChild(pre);
        toc?.render([]);
        searchUI?.refresh();
        readingStatus?.render(text, options.filename);
        finishReadingRender(options.readingState,preservedReading);
        return;
    }
    outputDiv.classList.add('source-mode');
    readingStatus?.render(text);
    toc?.render([]);

    try {
        const oldText = (prevContent && prevContent.length > 0) ? prevContent : '';
        const diffs = computeLineDiff(oldText, text, { sourceView: true });
        outputDiv.innerHTML = diffAnimator.buildSourceHTML(diffs, theme);
        diffAnimator.attachSourceMarkListeners(outputDiv);
        blockquoteCollapse?.setInitialState(false);
        updateReadingControlsLayout();
        const sourceTokens = md.parse(extractFrontMatter(text).body, {});
        const prefix = extractFrontMatter(text);
        const offset = text.slice(0, text.length - prefix.body.length).split('\n').length - 1;
        for (const token of sourceTokens) {
            if (token.type !== 'heading_open' || !token.map) continue;
            const id = token.attrGet('id');
            const row = outputDiv.querySelector<HTMLElement>(`[data-source-line="${token.map[0] + offset + 1}"]`);
            if (row && id) row.id = id;
        }
        searchUI?.refresh();
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        finishReadingRender(options.readingState,preservedReading);
        logToSwift(`[Source View] Rendered ${text.length} characters with theme: ${theme}`);
    } catch (e) {
        logToSwift("JS Error during source rendering: " + e);
        if (outputDiv) {
            outputDiv.innerHTML = `<div class="source-render-error" style="color:red;padding:20px;border:1px solid red;border-radius:5px;"><h3>${rendererLabels().sourceRenderingError}</h3><pre>${escapeHtml(String(e))}</pre></div>`;
        }
    }
};

window.clearDiffMarks = function() {
    const outputDiv = document.getElementById('markdown-preview');
    if (!outputDiv) return;
    outputDiv.querySelectorAll<HTMLElement>('.render-diff-deleted-marker').forEach(el => el.remove());
    const animClasses = ['diff-entering', 'diff-exiting', 'render-diff-block-enter', 'render-diff-block-modified'];
    for (const cls of animClasses) {
        outputDiv.querySelectorAll<HTMLElement>(`.${cls}`).forEach(el => {
            el.classList.remove(cls);
            el.style.backgroundColor = '';
            el.style.animation = '';
        });
    }
    outputDiv.querySelectorAll<HTMLElement>('[style*="background-color"]').forEach(el => {
        el.style.backgroundColor = '';
        if (!el.style.cssText.trim()) el.removeAttribute('style');
    });
};

window.updateTheme = function(theme: string) {
    let normalizedTheme = theme;
    if (theme === 'system') {
        normalizedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches
            ? 'dark' : 'default';
    } else if (theme === 'light') {
        normalizedTheme = 'default';
    }
    document.documentElement.setAttribute('data-theme', normalizedTheme);
};

function compressMultipleHyphens(text: string): string {
    return text.replace(/-+/g, '-');
}

function unifyUnderscoreAndHyphen(text: string): string {
    return text.replace(/[_-]/g, '~');
}

function stripHyphens(text: string): string {
    return text.toLowerCase().replace(/-/g, '');
}

function stripHyphensAndUnderscores(text: string): string {
    return text.toLowerCase().replace(/[-_]/g, '');
}

function findElementByAnchor(anchorId: string): HTMLElement | null {
    const allElementsWithId = document.querySelectorAll('[id]');
    const exactMatch = document.getElementById(anchorId);
    if (exactMatch) return exactMatch;

    const level2Target = compressMultipleHyphens(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && compressMultipleHyphens(id) === level2Target) return element as HTMLElement;
    }

    const level3Target = unifyUnderscoreAndHyphen(compressMultipleHyphens(anchorId));
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && unifyUnderscoreAndHyphen(compressMultipleHyphens(id)) === level3Target) return element as HTMLElement;
    }

    // Level 4: strip all hyphens, then compare (handles AI-generated anchors that omit
    // hyphens at CJK/ASCII boundaries, e.g. '故障-6镜像' vs actual '故障-6-镜像')
    const level4Target = stripHyphens(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && stripHyphens(id) === level4Target) return element as HTMLElement;
    }

    // Level 5: strip all hyphens and underscores (most permissive fallback)
    const level5Target = stripHyphensAndUnderscores(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && stripHyphensAndUnderscores(id) === level5Target) return element as HTMLElement;
    }

    return null;
}

function handleAnchorClick(e: Event) {
    const target = e.target as HTMLElement;
    const anchor = target.closest('a');
    if (!anchor || anchor.closest('#toc-container .toc-nav')) return;
    const href = anchor.getAttribute('href');
    if (!href) return;

    logToSwift(`[Click] href="${href}"`);

    if (href.startsWith('#')) {
        e.preventDefault();
        e.stopPropagation();
        const targetId = decodeURIComponent(href.substring(1));
        const targetElement = findElementByAnchor(targetId);
        if (targetElement) {
            // MathJax labels live inside SVG groups; scroll the complete formula so
            // its source wrapper's reading-toolbar clearance applies to navigation.
            const scrollTarget = anchor.classList.contains('math-reference-link')
                ? targetElement.closest<HTMLElement>('.flux-math-source') || targetElement
                : targetElement;
            jumpToReadingTarget(scrollTarget);
        }
        return;
    }

    e.preventDefault();
    e.stopPropagation();

    try {
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.linkClicked) {
            // @ts-ignore
            saveReadingState();
            window.webkit.messageHandlers.linkClicked.postMessage(href);
        }
    } catch (error) {
        logToSwift(`[Click] ERROR: ${error}`);
    }
}

document.addEventListener('click', handleAnchorClick, { capture: true, passive: false });

function getLinkStatusText(anchor: HTMLAnchorElement): string | null {
    const href = anchor.getAttribute('href');
    if (!href || href === '#') return null;

    let decoded = href;
    try { decoded = decodeURIComponent(href); } catch { /* malformed encoding — keep raw */ }

    const displayText = anchor.textContent?.trim() ?? '';
    if (displayText === decoded || displayText === href) return null;

    try {
        const url = new URL(href);
        if (displayText === url.host || displayText === url.hostname) return null;
    } catch {
        // relative href or anchor — not a valid absolute URL, that's fine
    }

    return decoded;
}

function getStatusIcon(href: string): string {
    if (href.startsWith('#')) return '⚓';
    if (href.startsWith('mailto:')) return '✉️';
    return '🔗';
}

let _statusBarEl: HTMLElement | null = null;
function getStatusBar(): HTMLElement | null {
    if (!_statusBarEl) {
        _statusBarEl = document.getElementById('link-status-bar');
    }
    return _statusBarEl;
}

function handleAnchorMouseOver(e: MouseEvent) {
    const target = e.target as HTMLElement;
    const anchor = target.closest('a') as HTMLAnchorElement | null;
    const bar = getStatusBar();
    if (!bar || !anchor) return;

    const linkTarget = getLinkStatusText(anchor);
    if (linkTarget) {
        const icon = getStatusIcon(linkTarget);
        bar.innerHTML = `<span class="status-icon">${icon}</span>${escapeHtml(linkTarget)}`;
        bar.classList.add('visible');
    }
}

function handleAnchorMouseOut(e: MouseEvent) {
    const bar = getStatusBar();
    if (!bar) return;

    const target = e.target as HTMLElement;
    const anchor = target.closest('a');
    if (!anchor) return;

    const relatedTarget = e.relatedTarget as HTMLElement | null;
    if (relatedTarget && anchor.contains(relatedTarget)) return;

    bar.classList.remove('visible');
}

document.addEventListener('mouseover', handleAnchorMouseOver);
document.addEventListener('mouseout', handleAnchorMouseOut);

let currentZoomLevel = 1.0;

window.setZoomLevel = function(level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    currentZoomLevel = Math.max(0.5, Math.min(3.0, level));
    setReadingZoom(currentZoomLevel, point);
};
window.requestZoomLevel = function(level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    currentZoomLevel = Math.max(0.5, Math.min(3.0, level));
    requestReadingZoom(currentZoomLevel, point);
};

window.resetZoomAt = point => {
    const level = resetZoomAt(point);
    if (level !== null) currentZoomLevel = level;
    return level;
};

window.applyPinchZoom = (base, delta, point) => {
    const level = applyPinchZoom(base, delta, point);
    if (level !== null) currentZoomLevel = level;
    return level;
};
window.requestPinchZoom = (_base, delta, point) => {
    const level = requestPinchZoom(currentZoomLevel, delta, point);
    if (level !== null) currentZoomLevel = level;
    return level;
};

function applyZoomLevel(level: number) {
    currentZoomLevel = Math.max(0.5, Math.min(3.0, level));
    window.setZoomLevel(currentZoomLevel);
}

document.addEventListener('keydown', (e: KeyboardEvent) => {
    if (e.metaKey || e.ctrlKey) {
        if (e.key.toLowerCase() === 'f' && !e.shiftKey && !e.altKey) { e.preventDefault(); window.showSearch(); }
        else if (e.key === '+' || e.key === '=') { e.preventDefault(); applyZoomLevel(currentZoomLevel + 0.1); }
        else if (e.key === '-' || e.key === '_') { e.preventDefault(); applyZoomLevel(currentZoomLevel - 0.1); }
        else if (e.key === '0') { e.preventDefault(); applyZoomLevel(1.0); }
    }
});

let currentDefaultCopyFormat: DefaultCopyFormat = 'rich-text';
window.setDefaultCopyFormat = function(format: string) {
    currentDefaultCopyFormat = format === 'markdown' || format === 'plain-text' ? format : 'rich-text';
};

document.addEventListener('copy', (e: ClipboardEvent) => {
    const { context, documentFormat } = document.documentElement.dataset;
    const usePreference = documentFormat === 'markdown' && (context === 'app' || context === 'quicklook');
    copySelectionWithFormat(e, document.getElementById('markdown-preview'), usePreference ? currentDefaultCopyFormat : 'rich-text');
});

window.setFontSize = function(px: number) {
    const outputDiv = document.getElementById('markdown-preview');
    if (outputDiv) {
        const clamped = Math.max(8, Math.min(48, px));
        outputDiv.style.fontSize = clamped + 'px';
    }
};

window.adjustFontSize = function(delta: number) {
    const outputDiv = document.getElementById('markdown-preview');
    if (outputDiv) {
        const current = parseFloat(getComputedStyle(outputDiv).fontSize) || 16;
        const newSize = Math.max(8, Math.min(48, current + delta));
        outputDiv.style.fontSize = newSize + 'px';
    }
};

window.showSearch = function() {
    // Source mode can be the first render after the handshake.
    if (!searchEngine || !searchUI) {
        searchEngine = new SearchEngine();
        searchUI = new SearchUI('search-container', searchEngine);
    }
    searchUI.show();
};
window.hideSearch = function() { if (searchUI) searchUI.hide(); };
window.toggleSearch = function() { if (searchUI) searchUI.toggle(); };

window.showHelp = function() { if (helpOverlay) helpOverlay.show(); };
window.hideHelp = function() { if (helpOverlay) helpOverlay.hide(); };
window.toggleHelp = function() { if (helpOverlay) helpOverlay.toggle(); };

window.addEventListener('afterprint', () => {
    document.documentElement.style.removeProperty('--print-font-size');
});

logToSwift("rendererReady");


window.navigateDocumentPosition = function(position: DocumentPosition): boolean {
    const root = document.getElementById('markdown-preview');
    if (!root) return false;
    const target = position.line !== undefined ? findSourceLineTarget(root, position.line)
        : position.anchor ? findElementByAnchor(position.anchor) : null;
    if (!target || !root.contains(target)) return false;
    target.scrollIntoView({behavior:'auto',block:'start'});
    return true;
};

Object.assign(window, { stepReadingZoom:(delta:number | null)=>{
    if(stepFocusedDiagram(delta))return null;
    const level=delta===null?1:Math.max(0.5,Math.min(3,currentZoomLevel+delta));
    window.requestZoomLevel(level);return level;
}, closeDiagramFocus, scrollReadingSurface, diagramActionResult, captureReadingState, restoreReadingState, resyncScrollPosition, navigateReadingHistory, updateReadingNavigation:updateNavigation, blockCopyResult, setFeedbackGeneration: (value: string) => { if (value !== feedbackGeneration()) disposeBlockCopy(); setFeedbackGeneration(value); } });
if (document.body) installErrorFeedback(document.body);
else document.addEventListener("DOMContentLoaded", () => installErrorFeedback(document.body), { once: true });
