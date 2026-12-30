import { ensureMathCompatibility } from './math-compat';
import { mathjax } from '@mathjax/src/js/mathjax.js';
import { browserAdaptor } from '@mathjax/src/js/adaptors/browserAdaptor.js';
import { RegisterHTMLHandler } from '@mathjax/src/js/handlers/html.js';
import { AssistiveMmlHandler } from '@mathjax/src/js/a11y/assistive-mml.js';
import { SVG } from '@mathjax/src/js/output/svg.js';
import { MathML } from '@mathjax/src/js/input/mathml.js';
import { STATE } from '@mathjax/src/js/core/MathItem.js';
import { createMathInput } from './math-identity';
import { installMathFontLoader } from './math-font-loader';
import { sanitizeMathOutput } from './safe-html';
import type { MathSource } from './math-syntax';
import { partitionMathSources, type MathLimitKind } from './math-limits';

const adaptor = browserAdaptor();
AssistiveMmlHandler(RegisterHTMLHandler(adaptor));
installMathFontLoader();

export interface MathEngineResult {
    items: Array<{ id: string; html: string }>;
    errors: Array<{
        sourceId: string;
        code: 'syntax' | 'output' | 'unresolved-reference' | 'input-limit' | 'unsupported-resource';
    }>;
    errorDetails?: Record<string, string>;
    limitKinds?: Record<string, MathLimitKind>;
    css: string;
}

export const DEFAULT_MATH_TIMEOUT_MS = 15000;
let defaultMathTimeoutMs = DEFAULT_MATH_TIMEOUT_MS;

export function getMathRenderTimeoutMs(): number {
    return defaultMathTimeoutMs;
}

export function setMathRenderTimeoutForTesting(ms: number | null): void {
    defaultMathTimeoutMs = (ms !== null && Number.isFinite(ms) && ms > 0) ? ms : DEFAULT_MATH_TIMEOUT_MS;
}

export class MathCancelledError extends Error {
    constructor() {
        super('Mathematical render superseded');
        this.name = 'MathCancelledError';
    }
}

export class MathTimeoutError extends Error {
    constructor(timeoutMs: number) {
        super(`Mathematical rendering timed out after ${Math.round(timeoutMs)}ms`);
        this.name = 'MathTimeoutError';
    }
}

export interface MathRenderOptions {
    signal?: AbortSignal;
    timeoutMs?: number;
    /** Optional test hook replacing the `doc.findMath` + `doc.renderPromise` await step. */
    renderDoc?: (
        doc: { findMath: (opts: { elements: HTMLElement[] }) => void; renderPromise: () => Promise<unknown> },
        stage: HTMLElement
    ) => Promise<unknown>;
}

/** One isolated semantic document; the caller owns publication/generation checks. */
export async function renderMathSources(
    sources: readonly MathSource[],
    namespace: string,
    host?: HTMLElement,
    isCurrent: () => boolean = () => true,
    options?: MathRenderOptions
): Promise<MathEngineResult> {
    const signal = options?.signal;
    const effectiveTimeoutMs = options?.timeoutMs ?? defaultMathTimeoutMs;
    const deadlineAt = Date.now() + Math.max(1, effectiveTimeoutMs);
    const isStillActive = () => isCurrent() && !signal?.aborted;
    const checkCurrent = () => { if (!isStillActive()) throw new MathCancelledError(); };
    checkCurrent();
    ensureMathCompatibility();
    const { accepted, rejected, limitKinds } = partitionMathSources(sources);
    if (rejected.length) {
        const result = accepted.length
            ? await renderMathSources(accepted, namespace, host, isCurrent, {
                ...options,
                timeoutMs: Math.max(1, deadlineAt - Date.now()),
            })
            : { items: [], errors: [], css: '' } satisfies MathEngineResult;
        const rendered = new Map(result.items.map(item => [item.id, item.html]));
        for (const source of rejected) {
            const text = document.createElement('span');
            text.textContent = source.raw;
            rendered.set(source.id, text.innerHTML);
        }
        return { items: sources.map(source => ({ id: source.id, html: rendered.get(source.id)! })),
            errors: [...rejected.map(source => ({
                sourceId: source.id,
                code: 'input-limit' as const,
            })), ...result.errors],
            ...(result.errorDetails ? { errorDetails: result.errorDetails } : {}),
            limitKinds,
            css: result.css };
    }
    const stage = document.createElement('div');
    const style = host ? getComputedStyle(host) : null;
    const padding = style ? (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0) : 0;
    const width = Math.max(1, (host?.clientWidth || document.documentElement.clientWidth || 800) - padding);
    stage.style.cssText = 'position:absolute;left:-100000px;visibility:hidden;pointer-events:none;direction:ltr;';
    stage.dataset.mathMeasurement = namespace;
    stage.style.width = `${width}px`;
    stage.style.fontSize = style?.fontSize || '18px';
    stage.style.fontFamily = style?.fontFamily || 'system-ui';
    stage.style.fontWeight = style?.fontWeight || 'normal';
    stage.setAttribute('aria-hidden', 'true');
    const blockedInputs = new Set<HTMLElement>();
    const nodes = sources.map(source => {
        const node = document.createElement(source.display ? 'div' : 'span');
        if (source.kind === 'mathml') {
            const input = sanitizeMathOutput(source.payload);
            if (input.blockedResources) {
                blockedInputs.add(node);
                return node; // Never connect image-bearing MathML to the stage.
            }
            node.innerHTML = input.html;
        }
        else node.textContent = (source.display ? '\\[' : '\\(') + source.payload + (source.display ? '\\]' : '\\)');
        stage.appendChild(node);
        return node;
    });
    // Direct paths avoid WebKit's additional SVG <use> shadow trees. The
    // resulting standalone SVG is larger; the 1000-item DOM budget is tested.
    const svg = new SVG<HTMLElement, Text, Document>({ fontCache: 'none', linebreaks: { inline: false }, displayOverflow: 'scroll' });
    const doc = mathjax.document(document, { InputJax: [createMathInput(namespace), new MathML()], OutputJax: svg,
        enableAssistiveMml: true,
        renderActions: {
            currentBeforeCompile: [STATE.COMPILED - 1, () => { checkCurrent(); return false; }, '', false],
            currentBeforeTypeset: [STATE.TYPESET - 1, () => { checkCurrent(); return false; }, '', false],
        },
    });
    document.body.appendChild(stage);
    let cleanedUp = false;
    const cleanupStageAndSheet = () => {
        if (cleanedUp) {
            // Even after initial cleanup, remove any late stylesheet inserted if a timed-out
            // MathJax promise settles asynchronously after the race rejected.
            const lateSheet = svg.styleSheet(doc);
            if (lateSheet.parentNode) lateSheet.remove();
            if (stage.parentNode) stage.remove();
            return;
        }
        cleanedUp = true;
        // HTMLDocument installs the output stylesheet in the shared document.
        // The caller publishes the returned CSS only after its generation check.
        // Remove this exact session's sheet, never a newer session's replacement.
        const sheet = svg.styleSheet(doc);
        if (sheet.parentNode) sheet.remove();
        // The returned output consists of sanitized strings, not these staging
        // elements. Break their native descendant graphs before dropping the
        // MathJax list; delayed collection of a wrapper must not retain its SVG.
        for (const item of doc.math) {
            if (item.typesetRoot instanceof Element) item.typesetRoot.replaceChildren();
        }
        for (const node of nodes) node.replaceChildren();
        stage.replaceChildren();
        doc.clear();
        stage.remove();
    };
    try {
        const remainingMs = deadlineAt - Date.now();
        if (remainingMs <= 0) {
            throw new MathTimeoutError(effectiveTimeoutMs);
        }
        const renderOp = options?.renderDoc
            ? Promise.resolve().then(() => options.renderDoc!(doc, stage))
            : Promise.resolve().then(() => {
                doc.findMath({ elements: [stage] });
                return doc.renderPromise();
            });
        // Silence late rejections and scrub any late DOM/stylesheet mutations if timeout/abort wins.
        renderOp.catch(() => {}).finally(() => {
            if (cleanedUp) {
                try { cleanupStageAndSheet(); } catch { /* ignore */ }
            }
        });

        let timer: ReturnType<typeof setTimeout> | undefined;
        let livenessPoll: ReturnType<typeof setInterval> | undefined;
        let onAbort: (() => void) | undefined;
        const clearRaceGuards = () => {
            if (timer !== undefined) { clearTimeout(timer); timer = undefined; }
            if (livenessPoll !== undefined) { clearInterval(livenessPoll); livenessPoll = undefined; }
            if (onAbort && signal) { signal.removeEventListener('abort', onAbort); onAbort = undefined; }
        };
        const raceGuard = new Promise<never>((_, reject) => {
            if (signal) {
                onAbort = () => {
                    clearRaceGuards();
                    reject(new MathCancelledError());
                };
                signal.addEventListener('abort', onAbort, { once: true });
            }
            timer = setTimeout(() => {
                clearRaceGuards();
                reject(new MathTimeoutError(effectiveTimeoutMs));
            }, remainingMs);
            livenessPoll = setInterval(() => {
                if (!isStillActive()) {
                    clearRaceGuards();
                    reject(new MathCancelledError());
                }
            }, 25);
        });

        try {
            await Promise.race([renderOp, raceGuard]);
        } finally {
            clearRaceGuards();
        }
        checkCurrent();
        // Verify MathJax fully consumed each input into a single mjx-container with no stray
        // unconsumed delimiter text (e.g. `$x^{$`, `$$\frac{1}{2$$`, trailing `\`) (W6-02).
        const hasUnconsumedMathOutput = (node: HTMLElement): boolean => {
            if (node.querySelectorAll('mjx-container').length !== 1) return true;
            for (const child of Array.from(node.childNodes)) {
                if (child.nodeType === Node.TEXT_NODE) {
                    if (/\S/.test(child.textContent || '')) return true;
                } else if (!(child instanceof Element) || child.tagName.toLowerCase() !== 'mjx-container') {
                    return true;
                }
            }
            return false;
        };
        const outputFailed = new Set(nodes.filter(node =>
            blockedInputs.has(node) || !!node.querySelector('.mjx-output-error') || hasUnconsumedMathOutput(node)
        ));
        const failed = new Set(nodes.filter(node => outputFailed.has(node) || node.querySelector('[data-mml-node="merror"], merror')));
        const stageTargets = new Map<string, { count: number; failed: boolean }>();
        for (const node of nodes) {
            for (const target of node.querySelectorAll('[id]')) {
                const previous = stageTargets.get(target.id);
                stageTargets.set(target.id, { count: (previous?.count || 0) + 1, failed: failed.has(node) || previous?.failed === true });
            }
        }
        const errors: MathEngineResult['errors'] = [];
        const errorDetails: Record<string, string> = {};
        nodes.forEach((node, index) => {
            if (failed.has(node)) {
                const code = blockedInputs.has(node) ? 'unsupported-resource' : outputFailed.has(node) ? 'output' : 'syntax';
                const merrorEl = node.querySelector('merror[data-mjx-error], [data-mml-node="merror"]');
                const rawDetail = (
                    merrorEl?.getAttribute('data-mjx-error')
                    || merrorEl?.getAttribute('title')
                    || merrorEl?.textContent
                    || node.querySelector('.mjx-output-error')?.textContent
                    || ''
                ).trim();
                errors.push({ sourceId: sources[index].id, code });
                if (rawDetail) errorDetails[sources[index].id] = rawDetail;
            }
            let unresolved = false;
            const references: Array<{href:string;label:string}> = [];
            const referenceLabels = new Map<string, string>();
            node.querySelectorAll('mjx-assistive-mml [href]').forEach(item => {
                const href = item.getAttribute('href')!;
                if (!referenceLabels.has(href)) referenceLabels.set(href, item.textContent?.trim() || sources[index].payload);
            });
            node.querySelectorAll('a').forEach(link => {
                const href = link.getAttribute('href') || link.getAttribute('data-mjx-href') || '';
                let id = '';
                try { if (href.startsWith('#')) id = decodeURIComponent(href.slice(1)); } catch { /* invalid fragment */ }
                const target = stageTargets.get(id);
                if (!id || target?.count !== 1 || target.failed) {
                    link.removeAttribute('href'); link.removeAttribute('data-mjx-href'); unresolved = true;
                } else {
                    const localHref = '#'+encodeURIComponent(id);
                    references.push({href:localHref,label:referenceLabels.get(href) || sources[index].payload});
                    // Visual SVG stays aria-hidden. Navigation is exposed as an
                    // ordinary HTML link outside that hidden subtree below.
                    const group = document.createElementNS('http://www.w3.org/2000/svg','g');
                    for (const attr of Array.from(link.attributes)) {
                        if (!['href','data-mjx-href','tabindex'].includes(attr.name)) group.setAttribute(attr.name,attr.value);
                    }
                    group.append(...Array.from(link.childNodes));link.replaceWith(group);
                }
            });
            if (references.length) {
                const seen = new Set<string>();
                const unique = references.filter(ref => { if (seen.has(ref.href)) return false; seen.add(ref.href); return true; });
                const standalone = unique.length === 1 && /^\\(?:eqref|ref)\{[^{}]+\}$/.test(sources[index].payload.trim());
                if (standalone) {
                    const link = document.createElement('a');link.href=unique[0].href;link.setAttribute('aria-label',unique[0].label);
                    link.className='math-reference-link';link.append(...Array.from(node.childNodes));node.append(link);
                } else {
                    const links = document.createElement('span');links.className='math-reference-links';
                    for (const ref of unique) { const link=document.createElement('a');link.href=ref.href;link.textContent=ref.label;links.append(link); }
                    node.append(links);
                }
            }
            if (unresolved) errors.push({ sourceId: sources[index].id, code: 'unresolved-reference' });
        });
        nodes.forEach((node, index) => {
            if (outputFailed.has(node)) node.textContent = sources[index].raw;
        });
        const cleaned = nodes.map((node, index) => {
            const result = sanitizeMathOutput(node.innerHTML);
            if (!outputFailed.has(node) && (result.blockedResources || result.paths !== node.querySelectorAll('svg path').length || result.formulas !== node.querySelectorAll('mjx-container').length)) {
                errors.push({sourceId:sources[index].id, code:result.blockedResources ? 'unsupported-resource' : 'output'});
            }
            return result;
        });
        const targets = new Map<string, string[]>();
        cleaned.forEach((item,index)=>item.ids.forEach(id=>targets.set(id,[...(targets.get(id)||[]),sources[index].id])));
        const dependants = new Map<string, Set<string>>();
        const invalid = new Set(errors.map(error=>error.sourceId));
        const unresolved = (sourceId: string) => {
            if (invalid.has(sourceId)) return;
            invalid.add(sourceId);errors.push({sourceId,code:'unresolved-reference'});
        };
        cleaned.forEach((item,index)=>item.links.forEach(href=>{
            let id='';try {id=decodeURIComponent(href.slice(1));} catch {unresolved(sources[index].id);return;}
            const owners=targets.get(id);
            if (!owners || owners.length!==1) {unresolved(sources[index].id);return;}
            const refs=dependants.get(owners[0]) || new Set<string>();
            refs.add(sources[index].id);dependants.set(owners[0],refs);
        }));
        const queue=Array.from(invalid);
        for (let index=0; index<queue.length; index++) {
            for (const sourceId of dependants.get(queue[index]) || []) {
                if (!invalid.has(sourceId)) {unresolved(sourceId);queue.push(sourceId);}
            }
        }

        const fallbackSources = new Set(errors.filter(error=>error.code==='output'||error.code==='unresolved-reference'||error.code==='unsupported-resource').map(error=>error.sourceId));
        return {
            items: cleaned.map((item,index)=>{
                if (fallbackSources.has(sources[index].id)) {
                    const text=document.createElement('span');text.textContent=sources[index].raw;
                    return {id:sources[index].id,html:text.innerHTML};
                }
                return {id:sources[index].id,html:item.html};
            }),
            errors,
            ...(Object.keys(errorDetails).length > 0 ? { errorDetails } : {}),
            css: adaptor.textContent(svg.styleSheet(doc)),
        };
    } finally {
        cleanupStageAndSheet();
    }
}
