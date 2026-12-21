import {
    FollowFile,
    type FollowSnapshot,
    blockElement,
    detectUnresolvedPrefixContext,
    lastBlockLine,
    lineStart,
    queryRoots,
    uniqueHeadingSlug,
    waitForSafeCommit,
} from './follow-file';
import { isCommandOrControlOnly } from './keyboard-shortcuts';
import { installSelectionCopy } from './selection-copy';
import { copySelectionWithFormat, type DefaultCopyFormat, rememberRenderedSource } from './selection-content';
import {
    filePathToBaseHref,
    isAbsoluteLocalImageSource,
    isLocalFileURL,
    isRemoteImageSource,
    parseSrcset,
    relativeImageSource,
    resolveImageSource,
    rewriteSrcset,
} from './image-source';
import './styles/selection-copy.css';
import { diagramActionResult, pruneDiagramActions } from './diagram-actions';
import {
    beginReadingRender,
    finishReadingRender,
    abortReadingRender,
    captureReadingState,
    restoreReadingState,
    resyncScrollPosition,
    navigateReadingHistory,
    updateNavigation,
    jumpToReadingTarget,
    saveReadingState,
} from './reading-state';
import { closeDiagramFocus, stepFocusedDiagram, scrollReadingSurface } from './diagram-focus';
import {
    getCurrentReadingZoom,
    setReadingZoom,
    requestReadingZoom,
    applyPinchZoom,
    requestPinchZoom,
    resetZoomAt,
    type ZoomPoint,
} from './reading-zoom';
import './math-compat';
import { installSVGZoom } from './svg-zoom';
import { constrainSVGImage } from './svg-image-layout';
import { installMermaidLayout } from './mermaid-layout';
import './styles/mermaid-layout.css';
import { preserveLetterSequences } from './typography';
import { installBlockCopy, blockCopyResult, type CopyController } from './block-copy';
import './styles/block-copy.css';
import {
    installErrorFeedback,
    beginPendingFeedbackGeneration,
    commitFeedbackGeneration,
    feedbackGeneration,
} from './error-feedback';
import { waitForExportReady, prepareExport } from './export-readiness';
import { sanitizeDocumentFragment } from './safe-html';
import { renderTSVTable } from './tsv';
import { installMathSyntax } from './math-syntax';
import { rememberMathSource, uniqueMathTargets } from './math-source-store';
import { rememberDiagramSource } from './diagram-source-store';
import { prepareMathPrint } from './math-print';
import { separateMathLinks } from './math-reference-links';
import { installMathLayout } from './math-layout';
import { markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import './styles/math.css';
import './styles/tsv.css';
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
import emoji from 'markdown-it-emoji';
import { largePreviewEmoji } from './emoji';
import { quickLookTokenBatches } from './quicklook-token-batches';
import footnote from 'markdown-it-footnote';
import taskLists from 'markdown-it-task-lists';
import mark from 'markdown-it-mark';
import sub from 'markdown-it-sub';
import sup from 'markdown-it-sup';
import anchor from 'markdown-it-anchor';
import githubAlerts from 'markdown-it-github-alerts';
import definitionLists from 'markdown-it-deflist';
import abbreviations from 'markdown-it-abbr';
import insertions from 'markdown-it-ins';

import { findSourceLineTarget, type DocumentPosition } from './position-navigation';
import { extractHeadings, buildHeadingTree, headingSlug, type HeadingNode } from './outline';
import { TableOfContents } from './table-of-contents';
import { ReadingStatus } from './reading-status';
import {
    ReadingControls,
    setNativeToolbarWidth,
    updateReadingControlsLayout,
    captureReadingAnchor,
    restoreReadingAnchor,
} from './reading-controls';
import { SearchEngine } from './search';
import { SearchUI } from './search-ui';
import { HelpOverlay } from './help-overlay';
import { BlockquoteCollapse } from './blockquote-collapse';
import { detectRtlContent } from './rtl';
import { DiffAnimator } from './diff-animator';
import { computeLineDiff } from './diff-engine';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';
import { hljs, resolveLanguage, applyCodeTheme, addLineNumbersToCodeBlocks } from './code-highlight';
import { escapeHtml, extractFrontMatter, renderFrontMatterHtml } from './frontmatter';
import { findElementByAnchor } from './anchor-navigation';
import { installLinkStatusBar } from './link-status-bar';
import { exportDocumentHTML, exportDocumentHTMLPackage, setActiveSourceSnapshot } from './html-export';
import {
    renderMermaidDiagrams,
    renderVegaDiagrams,
    renderGraphvizDiagrams,
    renderTypstDiagrams,
    refreshThemeDependentDiagrams,
    copySourceRange,
} from './diagram-engines';
import type { RenderLifecycleStatus, RenderOptions, RenderResult, RenderStatusSnapshot } from './render-types';

export { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';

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

function logToSwift(message: string): void {
    try {
        if (window.webkit?.messageHandlers.logger) {
            window.webkit.messageHandlers.logger.postMessage(message);
        } else {
            console.log('Swift logger not found: ' + message);
        }
    } catch {
        // Ignore bridge delivery failures in logging.
    }
}

window.onerror = function (_message, _source, lineno) {
    logToSwift(`JS Error at line=${lineno ?? 0}`);
};

logToSwift('JS: index.ts loaded, starting execution...');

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
                    escapeHtml(str).replace(/\n/g, '&#10;') +
                    '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
            }

            if (resolvedLang) {
                try {
                    if (hljs.getLanguage(resolvedLang)) {
                        return '<pre class="hljs"><code>' +
                            hljs.highlight(str, { language: resolvedLang, ignoreIllegals: true }).value +
                            '</code></pre>';
                    }
                } catch {
                    // Fallback to unhighlighted code block if highlight.js lookup or highlight fails.
                }
            }
            const codeClass = lang ? 'language-' + escapeHtml(lang) : '';
            return '<pre class="hljs"><code class="' + codeClass + '">' + instance.utils.escapeHtml(str) + '</code></pre>';
        },
    });

    const originalValidateLink = instance.validateLink.bind(instance);
    instance.validateLink = function (url: string): boolean {
        if (url.startsWith('data:') || url.startsWith('local-md://')) {
            return true;
        }
        if (/^file:/i.test(url)) {
            return isLocalFileURL(url);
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
        getTokensText: (tokens: Array<{ type: string; content: string }>) =>
            tokens.filter(token => ['text', 'code_inline', 'flux_math_inline'].includes(token.type)).map(token => token.content).join(''),
        slugifyWithState: (text: string, state: { env: { headingSlugs?: Set<string> } }) =>
            uniqueHeadingSlug(headingSlug(text), state.env),
    });
    instance.use(githubAlerts);
    instance.use(definitionLists);
    instance.use(abbreviations);
    instance.use(insertions);

    const defaultImageRender = instance.renderer.rules.image || ((tokens, idx, options, _env, self) => {
        return self.renderToken(tokens, idx, options);
    });

    instance.renderer.rules.image = function (tokens, idx, options, env, self) {
        const token = tokens[idx];
        const srcIndex = token.attrIndex('src');
        if (srcIndex >= 0 && token.attrs) {
            const originalSrc = token.attrs[srcIndex][1];
            const renderEnv = env as RenderOptions;
            if (renderEnv.canChooseImageFolder && isAbsoluteLocalImageSource(originalSrc)) token.attrSet('data-choose-image-folder', 'true');
            if (isRemoteImageSource(originalSrc)) token.attrSet('referrerpolicy', 'no-referrer');
            if (relativeImageSource(originalSrc)) token.attrSet('data-original-image-source', originalSrc);
            token.attrs[srcIndex][1] = resolveImageSource(originalSrc, renderEnv);
        }
        return defaultImageRender(tokens, idx, options, env, self);
    };

    instance.core.ruler.push('original-source-lines', state => {
        const offset = Number((state.env as { sourceLineOffset?: number }).sourceLineOffset || 0);
        if (offset === 0) return;
        for (const token of state.tokens) {
            if (token.map) token.map = [token.map[0] + offset, token.map[1] + offset];
        }
    });

    const defaultRenderToken = instance.renderer.renderToken.bind(instance.renderer);
    instance.renderer.renderToken = function (tokens, idx, options): string {
        const token = tokens[idx];
        if (token.map && token.map.length >= 2 && (token.nesting === 1 || token.nesting === 0)) {
            token.attrSet('data-source-line', String(token.map[0] + 1));
            token.attrSet('data-source-line-end', String(token.map[1]));
        }
        return defaultRenderToken(tokens, idx, options);
    };

    return instance;
}

let sourceMd: MarkdownIt | null = null;
function getSourceParser(): MarkdownIt {
    if (!sourceMd) {
        sourceMd = buildMd();
        installMathSyntax(sourceMd, 'source-outline');
    }
    return sourceMd;
}

let renderGeneration = 0;
let completedRenderGeneration = -1;
let renderStatus: RenderLifecycleStatus = 'idle';
let renderMode: 'preview' | 'source' = 'preview';
let followFile: FollowFile | undefined;
let renderedDocumentIdentity: string | undefined;
let followSnapshot: FollowSnapshot | undefined;

function computeImageSignature(options: RenderOptions): string {
    const parts: string[] = [];
    if (options.imageAssets && options.imageAliases) {
        for (const key of Object.keys(options.imageAliases).sort()) {
            const id = options.imageAliases[key];
            const val = id ? options.imageAssets[id] || '' : '';
            parts.push(`${key}=${val.length}:${val.slice(0, 32)}:${val.slice(-16)}`);
        }
    } else if (options.imageData) {
        for (const key of Object.keys(options.imageData).sort()) {
            const val = options.imageData[key] || '';
            parts.push(`${key}=${val.length}:${val.slice(0, 32)}:${val.slice(-16)}`);
        }
    }
    return parts.join('|');
}

function followKey(options: RenderOptions): string {
    const config: RenderOptions = { ...options };
    delete config.renderVersion;
    delete config.prevContent;
    delete config.imageData;
    delete config.imageAssets;
    delete config.imageAliases;
    delete config.followAppendBase;
    delete config.readingState;
    return JSON.stringify(config, Object.keys(config).sort());
}

function reusableSnapshot(
    text: string,
    key: string,
    prefix: string,
    imageSig: string,
    root: HTMLElement
): (FollowSnapshot & { restart: NonNullable<FollowSnapshot['restart']> }) | undefined {
    const snapshot = followSnapshot;
    const restart = snapshot?.restart;
    if (!snapshot || !restart || snapshot.key !== key || snapshot.hasDefinitions || snapshot.hasUnresolvedPrefixContext || snapshot.prefix !== prefix || !text.startsWith(snapshot.text)) return undefined;
    // If image assets/bytes changed (e.g., an SVG was edited or recovered), fall back to a full render.
    if ((snapshot.imageSignature ?? '') !== imageSig) return undefined;
    if (snapshot.firstMathLine !== undefined && snapshot.firstMathLine <= restart.line) return undefined;
    return blockElement(root, restart.line + 1) ? { ...snapshot, restart } : undefined;
}

function hasDefinitions(environment: { references: Record<string, unknown>; abbreviations?: Record<string, string>; footnotes?: unknown }): boolean {
    return !!environment.footnotes || Object.keys(environment.references).length > 0 ||
        Object.keys(environment.abbreviations ?? {}).length > 0;
}

function progressiveSlices(nodes: ChildNode[], fromEnd: boolean, firstChars = 24_000, sliceChars = 96_000): ChildNode[][] {
    if (nodes.length === 0) return [[]];
    const slices: ChildNode[][] = [];
    let current: ChildNode[] = [];
    let size = 0;
    for (const node of fromEnd ? [...nodes].reverse() : nodes) {
        current.push(node);
        size += node.textContent?.length ?? 0;
        if (node instanceof Element && size >= (slices.length ? sliceChars : firstChars)) {
            slices.push(fromEnd ? current.reverse() : current);
            current = [];
            size = 0;
        }
    }
    if (current.length) slices.push(fromEnd ? current.reverse() : current);
    return slices.length ? slices : [[]];
}

const LARGE_DOCUMENT_CHARS = 400_000;
const nextTask = () => new Promise<void>(resolve => {
    if (document.visibilityState !== 'hidden' || typeof MessageChannel === 'undefined') { setTimeout(resolve, 0); return; }
    const channel = new MessageChannel();
    channel.port1.onmessage = () => { channel.port1.close(); resolve(); };
    channel.port2.postMessage(null);
});

let desiredQuickLookFollow: boolean | null = null;
Object.assign(window, {
    setQuickLookFollow: (enabled: boolean) => {
        desiredQuickLookFollow = enabled;
        readingStatus?.waiting(false);
        followFile?.set(enabled);
    },
    quickLookFollowWaiting: (on: boolean) => readingStatus?.waiting(on),
    quickLookFollowStatus: () => followFile?.status() ?? { active: desiredQuickLookFollow === true, paused: false, selected: false },
});

let currentRender: Promise<RenderResult> = Promise.resolve();
window.lastRenderStatus = (): RenderStatusSnapshot => ({
    status: renderStatus,
    generation: renderGeneration,
    mode: renderMode,
});

window.waitForExportReady = async (timeoutMs = 15000) => {
    const generation = renderGeneration;
    const started = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const checkCurrent = () => {
        if (generation !== renderGeneration || renderStatus === 'invalidated') {
            throw new Error('Document changed during export');
        }
    };
    try {
        await Promise.race([
            currentRender,
            new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new Error('Export rendering timed out')), timeoutMs); }),
        ]);
        checkCurrent();
        if (renderStatus === 'failed') {
            throw new Error('Cannot export: document rendering failed');
        }
        if (renderStatus === 'pending') {
            throw new Error('Cannot export: document rendering did not complete');
        }
        const requireOwned = renderStatus === 'completed';
        await waitForExportReady(Math.max(1, timeoutMs - (Date.now() - started)), checkCurrent, requireOwned);
        checkCurrent();
    } finally {
        if (timer !== undefined) clearTimeout(timer);
    }
};
window.prepareExport = () => { closeDiagramFocus(); return prepareExport(() => window.waitForExportReady()); };
window.waitForRenderComplete = async () => {
    const generation = renderGeneration;
    await currentRender;
    if (generation !== renderGeneration || renderStatus === 'invalidated') {
        throw new Error('Document changed during export');
    }
    if (renderStatus === 'failed') {
        throw new Error('Document rendering failed');
    }
};
window.invalidateRender = () => {
    disposeBlockCopy();
    pruneDiagramActions();
    renderedDocumentIdentity = undefined;
    setActiveSourceSnapshot(null);
    beginPendingFeedbackGeneration('');
    renderStatus = 'invalidated';
    ++renderGeneration;
};

const diffAnimator = new DiffAnimator();

let toc: TableOfContents | null = null;
let readingControls: ReadingControls | null = null;
let readingStatus: ReadingStatus | null = null;
let searchEngine: SearchEngine | null = null;
let searchUI: SearchUI | null = null;
let helpOverlay: HelpOverlay | null = null;
let blockCopy: CopyController | null = null;
let disposeSelectionCopy: (() => void) | undefined;
let blockquoteCollapse: BlockquoteCollapse | null = null;
let lastShowLineNumbers = false;
let currentContext: 'quicklook' | 'app' | 'finder' = 'app';

function disposeBlockCopy(): void {
    disposeSelectionCopy?.();
    disposeSelectionCopy = undefined;
    blockCopy?.dispose();
    blockCopy = null;
}

function clearMathStyles(): void {
    document.getElementById('flux-math-styles')?.remove();
}

function setViewModeAttribute(mode: 'preview' | 'source'): void {
    renderMode = mode;
    document.documentElement.setAttribute('data-view-mode', mode);
    document.body?.classList.toggle('source-mode-active', mode === 'source');
}

function prepareRenderedImages(roots: readonly Element[], options: RenderOptions): void {
    // Capture original srcset candidates on <picture> > <source> before rewriting so
    // images without `src` still know whether their preferred candidate is local or remote.
    const pictureOriginalCandidates = new WeakMap<Element, string[]>();

    (queryRoots(roots, 'source[srcset]') as HTMLSourceElement[]).forEach(sourceEl => {
        const srcset = sourceEl.getAttribute('srcset');
        if (!srcset) return;
        const picture = sourceEl.closest('picture');
        if (picture) {
            const list = pictureOriginalCandidates.get(picture) ?? [];
            list.push(...parseSrcset(srcset).map(c => c.url));
            pictureOriginalCandidates.set(picture, list);
        }
        const rewritten = rewriteSrcset(srcset, options);
        if (rewritten !== srcset) sourceEl.setAttribute('srcset', rewritten);
    });

    (queryRoots(roots, 'img[src], img[srcset], picture img') as HTMLImageElement[]).forEach(img => {
        const markFailed = () => {
            img.setAttribute('data-missing-label', rendererLabels().imageNotFound);
            img.classList.add('image-load-failed');
            markRendererOwned(img, 'error-node');
        };
        const markLoaded = () => {
            img.removeAttribute('data-missing-label');
            img.classList.remove('image-load-failed');
            unmarkRendererOwned(img, 'error-node');
        };
        img.addEventListener('error', markFailed);
        img.addEventListener('load', markLoaded);

        const originalSrc = img.getAttribute('src');
        const originalSrcset = img.getAttribute('srcset');
        const originalCandidates: string[] = [];
        if (originalSrc) originalCandidates.push(originalSrc);
        if (originalSrcset) originalCandidates.push(...parseSrcset(originalSrcset).map(c => c.url));
        const picture = img.closest('picture');
        if (picture) {
            const picCands = pictureOriginalCandidates.get(picture);
            if (picCands) originalCandidates.push(...picCands);
        }

        const hasAbsoluteLocal = originalCandidates.some(c => isAbsoluteLocalImageSource(c));
        const hasRemote = originalCandidates.some(c => isRemoteImageSource(c));
        if (!options.canChooseImageFolder) {
            delete img.dataset.chooseImageFolder;
        } else if (hasAbsoluteLocal) {
            img.dataset.chooseImageFolder = 'true';
        }
        if (hasRemote) {
            img.referrerPolicy = 'no-referrer';
        }

        let attributeChanged = false;
        if (originalSrcset) {
            const rewrittenSrcset = rewriteSrcset(originalSrcset, options);
            if (rewrittenSrcset !== originalSrcset) {
                img.setAttribute('srcset', rewrittenSrcset);
                attributeChanged = true;
            }
        }

        if (originalSrc) {
            if (relativeImageSource(originalSrc)) img.setAttribute('data-original-image-source', originalSrc);
            const resolvedSource = constrainSVGImage(img, resolveImageSource(originalSrc, options));
            if (resolvedSource !== originalSrc) {
                img.setAttribute('src', resolvedSource);
                attributeChanged = true;
            }
        }

        // Catch fast-failing loads (including srcset-only and <picture> images) that errored
        // before listeners attached and did not trigger a fresh fetch via attribute rewrite.
        if (!attributeChanged && (originalSrc || originalSrcset || picture) && img.complete && img.naturalWidth === 0) {
            markFailed();
        }
    });
}

window.exportHTML = exportDocumentHTML;
window.exportHTMLPackage = exportDocumentHTMLPackage;
window.setNativeToolbarWidth = setNativeToolbarWidth;

window.setContentsSide = function (side: string) {
    const normalized = side === 'left' ? 'left' : 'right';
    if (document.documentElement.dataset.tocSide === normalized) return;
    const anchor = captureReadingAnchor();
    document.documentElement.dataset.tocSide = normalized;
    if (toc?.isMounted()) toc.updateLayout();
    updateReadingControlsLayout();
    restoreReadingAnchor(anchor);
};

function applyInterfaceDirection(language?: string): boolean {
    const effective = currentRendererLanguage(language);
    const isRtl = effective === 'ar';
    document.documentElement.setAttribute('lang', effective);
    if (isRtl) document.documentElement.setAttribute('dir', 'rtl');
    else document.documentElement.removeAttribute('dir');
    return isRtl;
}

/** Shared shell initialization for both Preview and Source View so direct Source opens stay consistent. */
function initializeShell(options: RenderOptions, outputDiv: HTMLElement): boolean {
    if (options.fontSize) {
        outputDiv.style.fontSize = options.fontSize + 'px';
    }
    if (options.nativeToolbarWidth !== undefined) {
        setNativeToolbarWidth(options.nativeToolbarWidth);
    }

    currentContext = options.context ?? currentContext ?? 'app';
    window.__fluxContext = currentContext;
    document.documentElement.setAttribute('data-context', currentContext);

    if (options.contentsSide !== undefined) window.setContentsSide(options.contentsSide);

    if (options.uiLanguage !== undefined) {
        window.__fluxLang = options.uiLanguage === 'system' ? undefined : options.uiLanguage;
    }
    const interfaceIsRtl = applyInterfaceDirection();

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
        try { toc = new TableOfContents('toc-container'); } catch {
            logToSwift('JS Warning: TOC initialization failed');
        }
    }
    if (!searchEngine || !searchUI) {
        try {
            searchEngine = new SearchEngine();
            searchUI = new SearchUI('search-container', searchEngine);
        } catch {
            logToSwift('JS Warning: Search initialization failed');
        }
    } else {
        searchUI.refreshLabels();
    }
    if (!helpOverlay) {
        try {
            helpOverlay = new HelpOverlay();
        } catch {
            logToSwift('JS Warning: HelpOverlay initialization failed');
        }
    } else {
        helpOverlay.refreshLanguage();
    }
    if (!blockquoteCollapse || !document.getElementById('collapse-btn-container')?.contains(document.querySelector('.blockquote-collapse-toggle'))) {
        blockquoteCollapse = null;
        try {
            blockquoteCollapse = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        } catch {
            logToSwift('JS Warning: BlockquoteCollapse initialization failed');
        }
    }
    return interfaceIsRtl;
}

window.verifyQuickLookProbe = (heading, boldText) => {
    const root = document.getElementById('markdown-preview');
    if (renderStatus !== 'completed' || completedRenderGeneration !== renderGeneration || !root?.isConnected ||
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

async function renderMarkdownImpl(text: string, options: RenderOptions = {}): Promise<RenderResult> {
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
        const imgSig = computeImageSignature(options);
        if (!followCapable || followFile?.status().active !== true || !base ||
            base.text.length !== options.followAppendBase || base.key !== followKey(options) ||
            (base.imageSignature ?? '') !== imgSig || base.hasUnresolvedPrefixContext) {
            return { needsFullRender: true };
        }
        text = base.text + text;
        options = { ...options, prevContent: base.text, followAppendBase: undefined };
    }
    const wasFollowing = followSnapshot !== undefined;
    closeDiagramFocus();
    const followingAtStart = followCapable && followFile?.status().active === true;
    const preservedReading = followingAtStart ? undefined : beginReadingRender(options.documentId);
    const callId = ++renderGeneration;
    renderStatus = 'pending';
    setActiveSourceSnapshot(null);
    const isCurrent = () => callId === renderGeneration;

    // Hold new feedback generation pending until the new DOM commits so old errors cannot
    // be attributed to the next document during async MathJax/module imports.
    const targetFeedbackGen = options.documentGeneration ?? feedbackGeneration();
    if (options.documentGeneration && options.documentGeneration !== feedbackGeneration()) {
        beginPendingFeedbackGeneration(options.documentGeneration);
    }

    pruneDiagramActions(targetFeedbackGen);
    if (protectSelection && outputRoot && !await waitForSafeCommit(outputRoot, isCurrent)) return;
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
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift('JS Error: markdown-preview element not found');
        return;
    }

    outputDiv.classList.remove('source-mode');
    setViewModeAttribute('preview');
    window.setDefaultCopyFormat(options.defaultCopyFormat ?? 'rich-text');
    document.documentElement.setAttribute('data-document-format', 'markdown');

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
        existingBase.setAttribute('href', filePathToBaseHref(options.baseUrl));
    }

    const interfaceIsRtl = initializeShell(options, outputDiv);

    let currentTheme = options.theme || 'default';
    if (currentTheme === 'system') {
        currentTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default';
    } else if (currentTheme === 'light') {
        currentTheme = 'default';
    }
    const mermaidTheme: 'dark' | 'default' = currentTheme === 'dark' ? 'dark' : 'default';
    document.documentElement.setAttribute('data-theme', currentTheme);

    let commitInFlight = false;
    try {
        document.documentElement.dataset.largeDocument = String(options.format !== 'tsv' && text.length > LARGE_DOCUMENT_CHARS);
        if (options.format === 'tsv') {
            disposeMathLayout?.(); disposeMathLayout = undefined;
            clearMathStyles();
            renderedDocumentIdentity = documentIdentity;
            document.documentElement.setAttribute('data-document-format', 'tsv');
            searchEngine?.clear();
            const rendered = renderTSVTable(text, options.isTruncated === true);
            outputDiv.innerHTML = '';
            outputDiv.appendChild(rendered.element);
            outputDiv.setAttribute('dir', 'ltr');
            commitFeedbackGeneration(targetFeedbackGen || undefined);
            blockquoteCollapse?.setInitialState(false);
            searchUI?.refresh();
            readingStatus?.render(text, options.filename);
            updateReadingControlsLayout();
            toc?.render([]);
            finishReadingRender(options.readingState, preservedReading);
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            logToSwift(`[renderMarkdown:${callId}] TSV rendered rows=${rendered.result.rows.length} columns=${rendered.result.columns}`);
            return;
        }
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
        const imageSig = computeImageSignature(options);
        const parseEnvironment = (lineOffset: number, seed?: FollowSnapshot) => ({
            baseUrl: options.baseUrl,
            canChooseImageFolder: options.canChooseImageFolder,
            imageData: options.imageData,
            imageAssets: options.imageAssets,
            imageAliases: options.imageAliases,
            renderVersion: options.renderVersion,
            sourceLineOffset: lineOffset,
            references: {} as Record<string, unknown>,
            abbreviations: undefined as Record<string, string> | undefined,
            headingSlugs: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.id)),
            footnotes: undefined as unknown,
        });
        let previous = followCapable && followFile?.status().active === true
            ? reusableSnapshot(text, key, prefix, imageSig, outputDiv)
            : undefined;
        let tailSource = '';
        let environment = parseEnvironment(sourceLineOffset);
        let tokens: ReturnType<typeof parser.parse> = [];
        if (previous) {
            tailSource = text.slice(previous.restart.offset);
            environment = parseEnvironment(previous.restart.line, previous);
            tokens = parser.parse(tailSource, environment);
            if (hasDefinitions(environment)) previous = undefined;
        }
        if (!previous) {
            environment = parseEnvironment(sourceLineOffset);
            tokens = parser.parse(renderBody, environment);
        }
        const headingLines: number[] = [];
        for (const token of tokens) {
            if (token.type === 'heading_open') headingLines.push(token.map?.[0] ?? 0);
        }
        const parsedHeadings = extractHeadings(tokens).map((heading, index) => ({
            line: headingLines[index], level: heading.level, text: heading.text, id: heading.id,
        }));
        const restartLine = previous?.restart.line;
        const headings = previous
            ? [...previous.headings.filter(heading => heading.line < restartLine!), ...parsedHeadings]
            : parsedHeadings;
        const tempDiv = document.createElement('div');
        const following = followCapable && followFile?.status().active === true;
        const canBatch = largePreview &&
            options.progressive !== false && !previous && !(following && wasFollowing) && !mathSources.length && !environment.footnotes;
        const batches = canBatch ? quickLookTokenBatches(tokens, following) : [];
        const renderBatch = (index: number) => {
            const { start, end } = batches[index];
            const html = parser.renderer.render(tokens.slice(start, end), parser.options, environment);
            return sanitizeDocumentFragment((start === 0 ? frontMatterHtml : '') + html);
        };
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
            const sourceById = new Map(mathSources.map(source => [source.id, source]));
            try {
                const { renderMathSources } = await import('./math-engine');
                if (!isCurrent()) return;
                const result = await renderMathSources(mathSources, mathNamespace, outputDiv, isCurrent);
                if (!isCurrent()) return;
                let style = document.getElementById('flux-math-styles');
                if (!style) { style = document.createElement('style'); style.id = 'flux-math-styles'; document.head.appendChild(style); }
                style.textContent = result.css;
                const errorById = new Map(result.errors.map(error => [error.sourceId, error]));
                for (const item of result.items) {
                    const target = placeholders.get(item.id);
                    if (!target) continue;
                    target.innerHTML = item.html;
                    target.classList.add('flux-math');
                    separateMathLinks(target);
                    const failure = errorById.get(item.id);
                    if (failure) {
                        target.classList.add('math-error');
                        markRendererOwned(target, 'error-node');
                        target.setAttribute('data-math-failure', failure.code);
                        const failedSource = sourceById.get(item.id);
                        if (failedSource) {
                            target.setAttribute('data-math-first', String(failedSource.firstLine));
                            target.setAttribute('data-math-last', String(failedSource.lastLine));
                        }
                        if (failure.code === 'input-limit') target.classList.add('math-input-limit');
                        if (failure.code === 'unsupported-resource') target.classList.add('math-resource-unsupported');
                    }
                }
            } catch {
                if (!isCurrent()) return;
                logToSwift('Math module/render failed');
                for (const target of placeholders.values()) {
                    if (target) {
                        target.classList.add('math-error', 'module-load-error');
                        markRendererOwned(target, 'error-node');
                    }
                }
            }
        } else if (!previous) {
            clearMathStyles();
        }

        const enableMermaid = options.enableMermaid !== false;
        const mermaidBlocks = enableMermaid
            ? Array.from(tempDiv.querySelectorAll('pre code.language-mermaid'))
            : [];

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
        if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;

        // Freeze paused Follow anchor across DOM replacement so synthetic scroll events
        // emitted during commit cannot overwrite the reader's saved anchor.
        followFile?.status();
        followFile?.beginCommit();
        commitInFlight = true;

        rememberRenderedSource(outputDiv, text, windowLine, Object.keys(environment.references).length > 0);
        if (previous && blockCopy) { disposeSelectionCopy?.(); disposeSelectionCopy = undefined; }
        else disposeBlockCopy();
        disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
        disposeSVGZoom?.(); disposeSVGZoom = undefined;
        searchEngine?.clear();
        const newRestartLine = lastBlockLine(tokens);
        const restartNode = newRestartLine === undefined ? undefined : blockElement(tempDiv, newRestartLine + 1);
        let restartHtml = restartNode?.outerHTML;
        let roots: Element[] = [outputDiv];
        let slices: ChildNode[][] = [];
        if (previous) {
            const cut = blockElement(outputDiv, previous.restart.line + 1);
            if (!cut) {
                followFile?.endCommit();
                commitInFlight = false;
                followSnapshot = undefined;
                return window.renderMarkdown(text, options);
            }
            const first = tempDiv.firstElementChild;
            const keep = !!first && first.getAttribute('data-source-line') === String(previous.restart.line + 1) && first.outerHTML === previous.restart.html;
            const added = Array.from(tempDiv.childNodes);
            if (keep && first) {
                added.splice(0, added.indexOf(first) + 1);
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
            slices = !batches.length && options.progressive !== false && mathSources.length === 0 && !(following && wasFollowing)
                ? progressiveSlices(Array.from(tempDiv.childNodes), following) : [Array.from(tempDiv.childNodes)];
            outputDiv.replaceChildren(...(slices[0] ?? []));
        }
        if (following) {
            const restartOffset = newRestartLine === undefined ? -1 : previous
                ? (offset => offset < 0 ? -1 : previous!.restart.offset + offset)(lineStart(tailSource, newRestartLine - previous.restart.line))
                : lineStart(text, newRestartLine - windowLine);
            const firstMathLine = mathSources.reduce<number | undefined>((first, source) => first === undefined || source.firstLine < first ? source.firstLine : first, undefined);
            followSnapshot = {
                text, key, prefix, headings,
                restart: newRestartLine !== undefined && restartHtml !== undefined && restartOffset >= 0 ? { line: newRestartLine, offset: restartOffset, html: restartHtml } : undefined,
                hasDefinitions: hasDefinitions(environment),
                firstMathLine,
                hasUnresolvedPrefixContext: detectUnresolvedPrefixContext(text, newRestartLine !== undefined ? newRestartLine - windowLine : undefined),
                imageSignature: imageSig,
            };
        } else {
            followSnapshot = undefined;
        }
        renderedDocumentIdentity = documentIdentity;
        if (followCapable && !followFile) {
            followFile = new FollowFile(outputDiv);
            // Apply any early Follow toggle requested before FollowFile was created.
            if (desiredQuickLookFollow !== null) {
                followFile.set(desiredQuickLookFollow);
            }
        }
        disposeMathLayout?.();
        const sourceTargets = uniqueMathTargets(outputDiv, mathSources.map(source => source.id));
        for (const source of mathSources) {
            const target = sourceTargets.get(source.id);
            if (target) rememberMathSource(target, source.raw);
        }
        disposeMathLayout = mathSources.length ? installMathLayout(outputDiv) : undefined;

        const batchCount = Math.max(batches.length, slices.length);
        if (toc && batchCount > 1) {
            const committed = new Set((slices[0] ?? []).flatMap(node => node instanceof Element
                ? [...(node.matches('h1, h2, h3, h4, h5, h6') ? [node] : []), ...Array.from(node.querySelectorAll('h1, h2, h3, h4, h5, h6'))].map(heading => heading.id) : []));
            let shown = headings.filter(heading => committed.has(heading.id));
            if (!shown.length && headings.length) shown = [following ? headings[headings.length - 1] : headings[0]];
            toc.render(buildHeadingTree(shown.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        } else if (toc) {
            toc.render(buildHeadingTree(headings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        }
        prepareRenderedImages(roots, options);
        // Commit feedback generation ONLY now that the new DOM is published.
        commitFeedbackGeneration(targetFeedbackGen || undefined);
        disposeSVGZoom = installSVGZoom(outputDiv);
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        logToSwift(`[renderMarkdown:${callId}] DOM UPDATED successfully`);

        if (options.showCopyButtons === true && currentContext !== 'finder') {
            if (previous && blockCopy) blockCopy.extend(roots);
            else blockCopy = installBlockCopy(outputDiv, feedbackGeneration());
        }

        if (showLineNumbers) {
            addLineNumbersToCodeBlocks(roots);
        }

        for (let index = 1; index < batchCount; index++) {
            await nextTask();
            if (!isCurrent()) return;
            const slice = batches.length ? Array.from(renderBatch(index).childNodes) : slices[index];
            if (following) outputDiv.prepend(...slice); else outputDiv.append(...slice);
            const sliceRoots = slice.filter((node): node is Element => node instanceof Element);
            prepareRenderedImages(sliceRoots, options);
            blockCopy?.extend(sliceRoots);
            if (showLineNumbers) addLineNumbersToCodeBlocks(sliceRoots);
        }
        if (batchCount > 1) {
            await (document.visibilityState === 'hidden' ? nextTask() : new Promise<void>(resolve => setTimeout(resolve, 16)));
            if (!isCurrent()) return;
            if (toc) toc.render(buildHeadingTree(headings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
            await nextTask();
            if (!isCurrent()) return;
            disposeSVGZoom?.(); disposeSVGZoom = installSVGZoom(outputDiv);
            disposeSelectionCopy?.(); disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        }

        if (previous) {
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
            outputDiv.setAttribute('dir', 'ltr');
        } else {
            outputDiv.removeAttribute('dir');
        }

        if (mermaidBlocks.length > 0) {
            await renderMermaidDiagrams(roots, outputDiv, mermaidTheme, protectSelection, isCurrent, logToSwift);
            if (!isCurrent()) return;
        }
        if (outputDiv.querySelector('.mermaid')) {
            disposeMermaidLayout = installMermaidLayout(outputDiv);
        }

        if (!isCurrent()) return;
        await renderVegaDiagrams(roots, currentTheme, isCurrent, logToSwift, outputDiv, protectSelection);
        if (!isCurrent()) return;
        await renderGraphvizDiagrams(roots, isCurrent, logToSwift, outputDiv, protectSelection);
        if (!isCurrent()) return;

        if (enableTypst) {
            await renderTypstDiagrams(roots, outputDiv, options.context || 'quicklook', protectSelection, isCurrent, logToSwift);
            if (!isCurrent()) return;
        }

        searchUI?.refresh();
        readingStatus?.render(text, options.filename, options.prevContent);
        followFile?.restoreAnchor();
        followFile?.endCommit();
        commitInFlight = false;
        window.dispatchEvent(new Event('scroll'));
        finishReadingRender(followingAtStart ? undefined : options.readingState, preservedReading);
        followFile?.settle();
        completedRenderGeneration = callId;
        renderStatus = 'completed';
        logToSwift(`[renderMarkdown:${callId}] COMPLETE`);
    } catch (e) {
        if (commitInFlight) {
            followFile?.endCommit();
            commitInFlight = false;
        }
        if (!isCurrent()) return;
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift(`[renderMarkdown:${callId}] ERROR`);
        outputDiv.innerHTML = `<div class="render-error"><h3>${rendererLabels().renderingError}</h3><pre>${escapeHtml(String(e))}</pre></div>`;
        const errNode = outputDiv.querySelector('.render-error');
        if (errNode) markRendererOwned(errNode, 'error-node');
        commitFeedbackGeneration(targetFeedbackGen || undefined);
    } finally {
        if (commitInFlight) {
            followFile?.endCommit();
        }
    }
}

window.renderMarkdown = (text, options) => {
    currentRender = renderMarkdownImpl(text, options);
    return currentRender;
};

window.renderSource = function (text: string, theme: string, prevContent?: string, options: RenderOptions = {}) {
    followFile?.dispose(); followFile = undefined; followSnapshot = undefined; renderedDocumentIdentity = undefined;
    closeDiagramFocus();
    const preservedReading = beginReadingRender(options.documentId);
    disposeMathLayout?.(); disposeMathLayout = undefined;
    clearMathStyles();
    const targetFeedbackGen = options.documentGeneration ?? feedbackGeneration();
    if (options.documentGeneration && options.documentGeneration !== feedbackGeneration()) {
        beginPendingFeedbackGeneration(options.documentGeneration);
    }
    pruneDiagramActions(targetFeedbackGen);
    disposeBlockCopy();
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    currentRender = Promise.resolve();
    const callId = ++renderGeneration;
    renderStatus = 'pending';
    searchEngine?.clear();
    logToSwift(`[renderSource:${callId}] START textLen=${text.length}`);

    const showLineNumbers = options.showLineNumbers !== undefined ? options.showLineNumbers : lastShowLineNumbers;
    lastShowLineNumbers = showLineNumbers;
    document.documentElement.setAttribute('data-line-numbers', showLineNumbers ? 'true' : 'false');

    const normalizedTheme = (theme === 'light') ? 'default' : theme;
    document.documentElement.setAttribute('data-theme', normalizedTheme);
    const outputDiv = document.getElementById('markdown-preview');
    const loadingDiv = document.getElementById('loading-status');

    if (loadingDiv) loadingDiv.style.display = 'none';

    if (!outputDiv) {
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift('JS Error: markdown-preview element not found');
        return;
    }

    initializeShell(options, outputDiv);

    const docFormat = options.format === 'tsv' ? 'tsv' : 'markdown';
    document.documentElement.dataset.documentFormat = docFormat;
    setViewModeAttribute('source');
    setActiveSourceSnapshot({
        text,
        theme: normalizedTheme,
        format: docFormat,
        isTruncated: options.isTruncated === true,
    });

    if (docFormat === 'tsv') {
        outputDiv.classList.add('source-mode');
        outputDiv.setAttribute('dir', 'ltr');
        const preview = renderTSVTable(text, options.isTruncated === true);
        outputDiv.replaceChildren();
        const notice = preview.element.querySelector('.tsv-truncated, .tsv-empty');
        if (notice) outputDiv.appendChild(notice);
        const pre = document.createElement('pre');
        pre.textContent = text;
        outputDiv.appendChild(pre);
        commitFeedbackGeneration(targetFeedbackGen || undefined);
        toc?.render([]);
        searchUI?.refresh();
        readingStatus?.render(text, options.filename);
        finishReadingRender(options.readingState, preservedReading);
        completedRenderGeneration = callId;
        renderStatus = 'completed';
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
        commitFeedbackGeneration(targetFeedbackGen || undefined);
        blockquoteCollapse?.setInitialState(false);
        updateReadingControlsLayout();
        const prefix = extractFrontMatter(text);
        const sourceTokens = getSourceParser().parse(prefix.body, {});
        const offset = text.slice(0, text.length - prefix.body.length).split('\n').length - 1;
        for (const token of sourceTokens) {
            if (token.type !== 'heading_open' || !token.map) continue;
            const id = token.attrGet('id');
            const row = outputDiv.querySelector<HTMLElement>(`[data-source-line="${token.map[0] + offset + 1}"]`);
            if (row && id) row.id = id;
        }
        searchUI?.refresh();
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        finishReadingRender(options.readingState, preservedReading);
        completedRenderGeneration = callId;
        renderStatus = 'completed';
        logToSwift(`[Source View] Rendered ${text.length} characters`);
    } catch (e) {
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift('JS Error during source rendering');
        outputDiv.innerHTML = `<div class="source-render-error"><h3>${rendererLabels().sourceRenderingError}</h3><pre>${escapeHtml(String(e))}</pre></div>`;
        const errNode = outputDiv.querySelector('.source-render-error');
        if (errNode) markRendererOwned(errNode, 'error-node');
        commitFeedbackGeneration(targetFeedbackGen || undefined);
    }
};

window.clearDiffMarks = function () {
    const outputDiv = document.getElementById('markdown-preview');
    if (!outputDiv) return;
    outputDiv.querySelectorAll<HTMLElement>('.render-diff-deleted-marker').forEach(el => el.remove());
    outputDiv.querySelectorAll<HTMLElement>('.source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting').forEach(el => el.remove());
    const animClasses = ['diff-entering', 'diff-exiting', 'diff-modified', 'render-diff-block-enter', 'render-diff-block-modified'];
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

window.updateTheme = function (theme: string) {
    let normalizedTheme = theme;
    if (theme === 'system') {
        normalizedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches
            ? 'dark' : 'default';
    } else if (theme === 'light') {
        normalizedTheme = 'default';
    }
    document.documentElement.setAttribute('data-theme', normalizedTheme);
    const outputDiv = document.getElementById('markdown-preview');
    if (outputDiv) {
        const gen = renderGeneration;
        void refreshThemeDependentDiagrams(outputDiv, normalizedTheme, () => gen === renderGeneration, logToSwift);
    }
};

function classifyClickScheme(href: string): string {
    if (href.startsWith('#')) return 'anchor';
    if (/^https:/i.test(href)) return 'https';
    if (/^http:/i.test(href)) return 'http';
    if (/^mailto:/i.test(href)) return 'mailto';
    if (/^file:/i.test(href)) return 'file';
    if (/^[a-z][a-z0-9+.-]*:/i.test(href)) return 'other-scheme';
    return 'relative';
}

function handleAnchorClick(e: Event): void {
    const target = e.target as HTMLElement | null;
    // Never intercept renderer-owned feedback/recovery controls inside or adjacent to links.
    if (target?.closest('.error-feedback-controls')) return;
    const anchorEl = target?.closest('a');
    if (!anchorEl || anchorEl.closest('#toc-container .toc-nav')) return;
    const href = anchorEl.getAttribute('href');
    if (!href) return;

    logToSwift(`[Click] kind=${classifyClickScheme(href)}`);

    if (href.startsWith('#')) {
        e.preventDefault();
        e.stopPropagation();
        let targetId = href.substring(1);
        try { targetId = decodeURIComponent(targetId); } catch { /* keep literal */ }
        const targetElement = findElementByAnchor(targetId);
        if (targetElement) {
            const scrollTarget = anchorEl.classList.contains('math-reference-link')
                ? targetElement.closest<HTMLElement>('.flux-math-source') || targetElement
                : targetElement;
            jumpToReadingTarget(scrollTarget);
        }
        return;
    }

    e.preventDefault();
    e.stopPropagation();

    try {
        if (window.webkit?.messageHandlers.linkClicked) {
            saveReadingState();
            window.webkit.messageHandlers.linkClicked.postMessage(href);
        }
    } catch {
        logToSwift('[Click] bridge error');
    }
}

document.addEventListener('click', handleAnchorClick, { capture: true, passive: false });
installLinkStatusBar();

window.setZoomLevel = function (level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    setReadingZoom(level, point);
};
window.requestZoomLevel = function (level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    requestReadingZoom(level, point);
};

window.resetZoomAt = point => {
    return resetZoomAt(point);
};

window.applyPinchZoom = (base, delta, point) => {
    return applyPinchZoom(base, delta, point);
};
window.requestPinchZoom = (base, delta, point) => {
    const effectiveBase = Number.isFinite(base) && base > 0 ? base : getCurrentReadingZoom();
    return requestPinchZoom(effectiveBase, delta, point);
};

function applyZoomLevel(level: number): void {
    window.setZoomLevel(Math.max(0.5, Math.min(3.0, level)));
}

document.addEventListener('keydown', (e: KeyboardEvent) => {
    if (isCommandOrControlOnly(e) && e.key.toLowerCase() === 'f') { e.preventDefault(); window.showSearch(); }
    else if (isCommandOrControlOnly(e) && e.key === '0') { e.preventDefault(); applyZoomLevel(1.0); }
    else if (isCommandOrControlOnly(e, { allowShift: true }) && (e.key === '+' || e.key === '=')) { e.preventDefault(); applyZoomLevel(getCurrentReadingZoom() + 0.1); }
    else if (isCommandOrControlOnly(e, { allowShift: true }) && (e.key === '-' || e.key === '_')) { e.preventDefault(); applyZoomLevel(getCurrentReadingZoom() - 0.1); }
});

let currentDefaultCopyFormat: DefaultCopyFormat = 'rich-text';
window.setDefaultCopyFormat = function (format: string) {
    currentDefaultCopyFormat = format === 'markdown' || format === 'plain-text' ? format : 'rich-text';
};

document.addEventListener('copy', (e: ClipboardEvent) => {
    const { context, documentFormat } = document.documentElement.dataset;
    const usePreference = documentFormat === 'markdown' && (context === 'app' || context === 'quicklook');
    copySelectionWithFormat(e, document.getElementById('markdown-preview'), usePreference ? currentDefaultCopyFormat : 'rich-text');
});

window.setFontSize = function (px: number) {
    const outputDiv = document.getElementById('markdown-preview');
    if (outputDiv && Number.isFinite(px)) {
        const clamped = Math.max(8, Math.min(48, px));
        outputDiv.style.fontSize = clamped + 'px';
    }
};

window.adjustFontSize = function (delta: number) {
    const outputDiv = document.getElementById('markdown-preview');
    if (outputDiv && Number.isFinite(delta)) {
        const current = parseFloat(getComputedStyle(outputDiv).fontSize) || 16;
        const newSize = Math.max(8, Math.min(48, current + delta));
        outputDiv.style.fontSize = newSize + 'px';
    }
};

window.showSearch = function () {
    if (!searchEngine || !searchUI) {
        searchEngine = new SearchEngine();
        searchUI = new SearchUI('search-container', searchEngine);
    }
    searchUI.show();
};
window.hideSearch = function () { if (searchUI) searchUI.hide(); };
window.toggleSearch = function () { if (searchUI) searchUI.toggle(); };

window.showHelp = function () {
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return; }
    }
    helpOverlay.show();
};
window.hideHelp = function () { if (helpOverlay) helpOverlay.hide(); };
window.toggleHelp = function () {
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return; }
    }
    helpOverlay.toggle();
};

window.addEventListener('afterprint', () => {
    document.documentElement.style.removeProperty('--print-font-size');
});

logToSwift('rendererReady');

window.navigateDocumentPosition = function (position: DocumentPosition): boolean {
    const root = document.getElementById('markdown-preview');
    if (!root) return false;
    const target = position.line !== undefined ? findSourceLineTarget(root, position.line)
        : position.anchor ? findElementByAnchor(position.anchor) : null;
    if (!target || !root.contains(target)) return false;
    target.scrollIntoView({ behavior: 'auto', block: 'start' });
    return true;
};

Object.assign(window, {
    stepReadingZoom: (delta: number | null) => {
        if (stepFocusedDiagram(delta)) return null;
        const level = delta === null ? 1 : Math.max(0.5, Math.min(3, getCurrentReadingZoom() + delta));
        window.requestZoomLevel(level);
        return level;
    },
    closeDiagramFocus,
    scrollReadingSurface,
    diagramActionResult,
    captureReadingState,
    restoreReadingState,
    resyncScrollPosition,
    navigateReadingHistory,
    updateReadingNavigation: updateNavigation,
    blockCopyResult,
    setFeedbackGeneration: (value: string) => {
        if (value !== feedbackGeneration()) {
            disposeBlockCopy();
            pruneDiagramActions();
            beginPendingFeedbackGeneration(value);
        }
    },
});

if (document.body) installErrorFeedback(document.body);
else document.addEventListener('DOMContentLoaded', () => installErrorFeedback(document.body), { once: true });
