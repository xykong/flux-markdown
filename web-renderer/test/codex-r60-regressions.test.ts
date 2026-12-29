/**
 * Regression suite for all 10 web-renderer findings (W-F01..W-F10) plus reading-state
 * debounced save origin propagation (Q-F01 renderer side).
 */
import { execFileSync } from 'child_process';
import { resolve } from 'path';
import { TextEncoder, TextDecoder } from 'util';

if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
}
if (typeof globalThis.TextDecoder === 'undefined') {
    (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
}

jest.mock('@hpcc-js/wasm-graphviz', () => {
    const fs = jest.requireActual('fs') as typeof import('fs');
    const nodePath = jest.requireActual('path') as typeof import('path');
    const bundlePath = nodePath.resolve(__dirname, '../node_modules/@hpcc-js/wasm-graphviz/dist/index.js');
    const raw = fs.readFileSync(bundlePath, 'utf8');
    const body = raw.replace(
        /export\s*\{([^}]+)\}\s*;?\s*(?:\/\/#[^\n]*)?\s*$/,
        (_match, exportsList: string) => {
            const entries = exportsList.split(',').map(part => {
                const m = part.trim().match(/^(\S+)\s+as\s+(\S+)$/);
                return m ? `${JSON.stringify(m[2])}: ${m[1]}` : `${JSON.stringify(part.trim())}: ${part.trim()}`;
            });
            return `return { ${entries.join(', ')} };`;
        }
    );
    const mod = (new Function(body) as () => { Graphviz: { load: () => Promise<unknown> } })();
    return { Graphviz: mod.Graphviz };
});

import '../src/index';
import {
    extractGraphvizImageRefs,
    prepareAndApplyVegaThemeForTesting,
    resetGraphvizWorkerForTesting,
} from '../src/diagram-engines';
import {
    setGraphvizWorkerImporterForTesting,
    resetGraphvizWorkerFactoryForTesting,
    type GraphvizWorkerLike,
} from '../src/graphviz-worker-factory';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { SearchEngine } from '../src/search';
import {
    canExportDiagramHost,
    diagramSVG,
    diagramExportUnavailableReason,
    requestDiagramAction,
} from '../src/diagram-actions';
import { setReadingZoom } from '../src/reading-zoom';
import {
    beginReadingRender,
    commitReadingSurface,
    finishReadingRender,
    resetReadingHistory,
} from '../src/reading-state';
import { commitFeedbackGeneration } from '../src/error-feedback';

const VALID_PNG_1X1 =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="link-status-bar"></div>';
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-file-backed');
    window.__fluxLang = 'en';
    return document.getElementById('markdown-preview')!;
}

describe('Round 60 web-renderer regressions (W-F01..W-F10 + Q-F01 origin)', () => {
    let errorFeedbackPost: jest.Mock;
    let diagramActionPost: jest.Mock;
    let readingJourneyPost: jest.Mock;

    beforeEach(() => {
        jest.useRealTimers();
        jest.clearAllMocks();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetReadingHistory();
        setupShellDOM();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        errorFeedbackPost = jest.fn();
        diagramActionPost = jest.fn();
        readingJourneyPost = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: errorFeedbackPost },
                diagramAction: { postMessage: diagramActionPost },
                readingJourney: { postMessage: readingJourneyPost },
            },
        };
    });

    afterEach(() => {
        jest.useRealTimers();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetReadingHistory();
        window.resetDocumentSurface?.();
    });

    // W-F01 (P1): Balanced non-paren groups in Typst fractions and scripts stay intact in Quick Look
    test('W-F01: Quick Look Typst transpilation preserves [x+y]/2, a/{x+y}, x^[a+b], and x_{i j} operands', async () => {
        expect(transpileTypstToLatex('[x+y]/2')).toBe('\\frac{[x + y]}{2}');
        expect(transpileTypstToLatex('a/{x+y}')).toBe('\\frac{a}{\\{x + y\\}}');
        expect(transpileTypstToLatex('x^[a+b]')).toBe('x^{[a + b]}');
        expect(transpileTypstToLatex('x_{i j}')).toBe('x_{\\{i j\\}}');
        expect(transpileTypstToLatex('|x+y|/2')).toBe('\\frac{|x + y |}{2}');
        expect(transpileTypstToLatex('a/[b+c]')).toBe('\\frac{a}{[b + c]}');
        expect(transpileTypstToLatex('[x+y]^2')).toBe('[x + y]^2');

        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '```typst',
            '[x+y]/2',
            '```',
            '',
            '```typst',
            'a/{x+y}',
            '```',
            '',
            '```typst',
            'x^[a+b]',
            '```',
            '',
            '```typst',
            'x_{i j}',
            '```',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'quicklook', documentId: 'r60-wf01', documentGeneration: 'g1' });
        expect(preview.querySelector('.typst-error')).toBeNull();
        const mmls = Array.from(preview.querySelectorAll('mjx-assistive-mml math'));
        expect(mmls).toHaveLength(4);

        // 1. [x+y]/2 -> mfrac numerator has `[`, `x`, `+`, `y`, `]` (NOT just `]`)
        const mfrac1 = mmls[0].querySelector('mfrac');
        expect(mfrac1).not.toBeNull();
        expect(mfrac1!.children[0].textContent?.replace(/\s+/g, '')).toBe('[x+y]');
        expect(mfrac1!.children[1].textContent?.replace(/\s+/g, '')).toBe('2');

        // 2. a/{x+y} -> mfrac denominator has `{`, `x`, `+`, `y`, `}`
        const mfrac2 = mmls[1].querySelector('mfrac');
        expect(mfrac2).not.toBeNull();
        expect(mfrac2!.children[0].textContent?.replace(/\s+/g, '')).toBe('a');
        expect(mfrac2!.children[1].textContent?.replace(/\s+/g, '')).toBe('{x+y}');

        // 3. x^[a+b] -> msup exponent has `[x+b]` -> `[a+b]`
        const msup = mmls[2].querySelector('msup');
        expect(msup).not.toBeNull();
        expect(msup!.children[0].textContent?.replace(/\s+/g, '')).toBe('x');
        expect(msup!.children[1].textContent?.replace(/\s+/g, '')).toBe('[a+b]');

        // 4. x_{i j} -> msub subscript has `{ij}`
        const msub = mmls[3].querySelector('msub');
        expect(msub).not.toBeNull();
        expect(msub!.children[0].textContent?.replace(/\s+/g, '')).toBe('x');
        expect(msub!.children[1].textContent?.replace(/\s+/g, '')).toBe('{ij}');
    });

    // W-F02 (P2): Reconstructed footnote blocks enter ownedSourceClones so top footnotes stay in source order
    test('W-F02: Copy as Markdown preserves top-of-document footnote order before horizontal rules', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '[^a]: Important detail',
            '',
            '---',
            '',
            'Read [docs](manual.md)[^a].',
            '',
            '---',
            '',
            'More',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', documentId: 'r60-wf02', documentGeneration: 'g1' });
        const range = document.createRange();
        range.selectNodeContents(preview);
        const copied = selectedContent(preview, range, 'markdown');
        expect(copied).toBe(md);

        // Re-rendering the copied Markdown must keep the link, horizontal rules, and footnote (NOT YAML frontmatter).
        await window.renderMarkdown(copied!, { context: 'app', documentId: 'r60-wf02-rerender', documentGeneration: 'g2' });
        expect(preview.querySelector('code.language-yaml')).toBeNull();
        expect(preview.querySelectorAll('hr:not(.footnotes-sep)').length).toBe(2);
        expect(preview.querySelector('a[href="manual.md"]')?.textContent).toBe('docs');
        expect(preview.querySelectorAll('li.footnote-item')).toHaveLength(1);
    });

    // W-F03 (P2): SVG local IDs matching DOM-clobbering names (e.g. id="title") survive both export and inline render
    test('W-F03: Embedded data-URI SVG and inline SVG preserve visible <use href="#title"/> artwork', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const svgTitle = `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="24"><defs><g id="title"><text y="16">Budget</text></g></defs><use href="#title"/></svg>`;
        const svgXlink = `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="120" height="24"><defs><g id="body"><text y="16">Summary</text></g></defs><use xlink:href="#body"/></svg>`;
        const svgBroken = `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="24"><use href="#missing"/></svg>`;
        const b64Title = Buffer.from(svgTitle, 'utf8').toString('base64');
        const b64Xlink = Buffer.from(svgXlink, 'utf8').toString('base64');
        const b64Broken = Buffer.from(svgBroken, 'utf8').toString('base64');

        // 1. Inline raw SVG preserves its target and resolved <use>
        await window.renderMarkdown(
            `${svgTitle}\n\n${svgXlink}`,
            { context: 'app', documentId: 'r60-wf03-inline', documentGeneration: 'g1' }
        );
        const inlineSvgs = Array.from(preview.querySelectorAll('svg'));
        expect(inlineSvgs).toHaveLength(2);
        for (const [idx, expectedText] of [[0, 'Budget'], [1, 'Summary']] as const) {
            const useEl = inlineSvgs[idx].querySelector('use');
            expect(useEl).not.toBeNull();
            const href = useEl!.getAttribute('href') || '';
            expect(href.startsWith('#')).toBe(true);
            const target = inlineSvgs[idx].querySelector(`[id="${href.slice(1)}"]`);
            expect(target).not.toBeNull();
            expect(target!.textContent).toBe(expectedText);
        }

        // 2. Embedded data:image/svg+xml export rewrites clobbering IDs cleanly and rejects broken <use> targets
        await window.renderMarkdown(
            `![Budget](data:image/svg+xml;base64,${b64Title})\n\n![Summary](data:image/svg+xml;base64,${b64Xlink})\n\n![Broken](data:image/svg+xml;base64,${b64Broken})`,
            { context: 'app', documentId: 'r60-wf03-img', documentGeneration: 'g2' }
        );
        const imgs = Array.from(preview.querySelectorAll('img'));
        expect(imgs).toHaveLength(3);
        for (const img of imgs) {
            Object.defineProperty(img, 'complete', { value: true, configurable: true });
            Object.defineProperty(img, 'naturalWidth', { value: 120, configurable: true });
            Object.defineProperty(img, 'naturalHeight', { value: 24, configurable: true });
            img.dispatchEvent(new Event('load'));
        }
        const hosts = Array.from(preview.querySelectorAll('.svg-image-diagram'));
        expect(hosts).toHaveLength(3);
        const [hostTitle, hostXlink, hostBroken] = hosts;

        expect(canExportDiagramHost(hostTitle)).toBe(true);
        expect(canExportDiagramHost(hostXlink)).toBe(true);
        expect(diagramExportUnavailableReason(hostBroken)).not.toBeNull();

        const exportedTitle = diagramSVG(hostTitle);
        const parsedTitle = new DOMParser().parseFromString(exportedTitle, 'image/svg+xml');
        const exportedUse = parsedTitle.querySelector('use');
        expect(exportedUse).not.toBeNull();
        const exportedTargetId = (exportedUse!.getAttribute('href') || '').slice(1);
        expect(exportedTargetId).not.toBe('');
        expect(parsedTitle.querySelector(`[id="${exportedTargetId}"]`)?.textContent).toBe('Budget');

        requestDiagramAction(hostTitle, 'svg');
        expect(diagramActionPost).toHaveBeenCalledTimes(1);
        const postedDoc = new DOMParser().parseFromString(diagramActionPost.mock.calls[0][0].svg, 'image/svg+xml');
        const postedUse = postedDoc.querySelector('use');
        expect(postedUse).not.toBeNull();
        const postedTargetId = (postedUse!.getAttribute('href') || '').slice(1);
        expect(postedTargetId).not.toBe('');
        expect(postedDoc.querySelector(`[id="${postedTargetId}"]`)?.textContent).toBe('Budget');
    });

    // W-F04 & W-F05 (P2): DOT HTML-like label apostrophes/comments/entities + quoted string concatenation spaces
    test('W-F04 & W-F05: Graphviz DOT extractor handles HTML apostrophes, comments, entities, and spaced concatenation', async () => {
        expect(extractGraphvizImageRefs(
            'digraph { a [label=<<B>Don\'t</B>>]; b [image="bird.png"]; a->b }'
        )).toEqual(['bird.png']);

        expect(extractGraphvizImageRefs(
            'digraph { a [label=<<TABLE><TR><TD><!-- <IMG SRC="ignored.png"/> -->Hello</TD></TR></TABLE>>]; }'
        )).toEqual([]);

        expect(extractGraphvizImageRefs(
            'digraph { a [label=<<TABLE><TR><TD><IMG SRC="bird&amp;bee.png"/></TD></TR></TABLE>>]; }'
        )).toEqual(['bird&bee.png']);

        expect(extractGraphvizImageRefs(
            'digraph { a [image="foo " + "bar.png"]; b [image="left" + " right.png"]; c [image="keep.png"]; }'
        )).toEqual(['foo bar.png', 'left right.png', 'keep.png']);

        // End-to-end real Graphviz render with apostrophe + spaced concatenated filename + second image
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            [
                '```dot',
                'digraph {',
                '  a [label=<<B>Don\'t</B>>];',
                '  b [image="foo " + "bar.png", label="", shape=none];',
                '  c [image="keep.png", label="", shape=none];',
                '  a -> b -> c',
                '}',
                '```',
            ].join('\n'),
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: {
                    'foo bar.png': VALID_PNG_1X1,
                    'keep.png': VALID_PNG_1X1,
                },
                documentId: 'r60-wf04-05',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const svgImages = preview.querySelectorAll('.graphviz-diagram svg image');
        expect(svgImages).toHaveLength(2);
    });

    // W-F06 (P2): Worker-module import rejection surfaces module-unavailable retry recovery and recovers cleanly
    test('W-F06: Failed Graphviz worker dynamic import exposes Try Again moduleUnavailable recovery and succeeds on retry', async () => {
        let attempts = 0;
        class FakeSuccessWorker implements GraphvizWorkerLike {
            private listeners = new Map<string, Set<EventListener>>();
            postMessage(msg: { id: number }): void {
                setTimeout(() => {
                    const evt = {
                        data: {
                            id: msg.id,
                            ok: true,
                            svg: '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><text y="12">OK</text></svg>',
                        },
                    } as MessageEvent;
                    this.listeners.get('message')?.forEach(fn => fn(evt));
                }, 0);
            }
            terminate(): void {}
            addEventListener(type: 'message' | 'error', listener: EventListener): void {
                let set = this.listeners.get(type);
                if (!set) { set = new Set(); this.listeners.set(type, set); }
                set.add(listener);
            }
            removeEventListener(type: 'message' | 'error', listener: EventListener): void {
                this.listeners.get(type)?.delete(listener);
            }
        }

        setGraphvizWorkerImporterForTesting(async () => {
            attempts += 1;
            if (attempts === 1) throw new Error('chunk fetch failed');
            return { default: FakeSuccessWorker };
        });

        const preview = document.getElementById('markdown-preview')!;
        const doc = '```dot\ndigraph { A -> B }\n```';
        await window.renderMarkdown(doc, {
            context: 'app',
            isFileBacked: true,
            documentId: 'r60-wf06',
            documentGeneration: 'g1',
        });

        expect(attempts).toBe(1);
        const errPre = preview.querySelector('pre.graphviz-error.module-load-error');
        expect(errPre).not.toBeNull();
        const recoverBtn = preview.querySelector<HTMLButtonElement>('button[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        recoverBtn!.click();
        const recoverCall = errorFeedbackPost.mock.calls
            .map(c => c[0])
            .find(p => p.action === 'recover');
        expect(recoverCall).toBeDefined();
        expect(recoverCall.reason).toBe('moduleUnavailable');
        expect(recoverCall.recoveryAction).toBe('retry');

        // Re-rendering without manual factory reset recovers using the retried worker import.
        await window.renderMarkdown(doc, {
            context: 'app',
            isFileBacked: true,
            documentId: 'r60-wf06',
            documentGeneration: 'g2',
        });
        expect(attempts).toBe(2);
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        expect(preview.querySelector('.graphviz-diagram svg')?.textContent).toContain('OK');
    });

    // W-F07 (P2): Repeated headings in Source view stay O(N) without quadratic markdown-it-anchor collision scans
    test('W-F07: renderSource passes fresh headingSlugs so repeated headings avoid quadratic lookups and match Preview IDs', async () => {
        const count = 200;
        const md = '## AuditNote\n\n'.repeat(count) + '## AuditNote-2\n\n## AuditNote\n';

        const origHasOwn = Object.prototype.hasOwnProperty;
        let sourceProbes = 0;
        const spy = jest.spyOn(Object.prototype, 'hasOwnProperty').mockImplementation(function (this: unknown, key: PropertyKey) {
            if (typeof key === 'string' && /^auditnote(?:-\d+)?$/.test(key)) {
                sourceProbes++;
            }
            return origHasOwn.call(this, key);
        });
        try {
            await window.renderSource(md, 'default', undefined, { context: 'app', documentId: 'r60-wf07', documentGeneration: 'g1' });
        } finally {
            spy.mockRestore();
        }
        // Quadratic collision probes for 202 duplicates would be >20,000; O(N) must stay linear (<1,000).
        expect(sourceProbes).toBeLessThan(1000);

        const preview = document.getElementById('markdown-preview')!;
        const sourceIds = Array.from(preview.querySelectorAll<HTMLElement>('[data-source-line][id]'))
            .map(el => el.id)
            .filter(Boolean);

        await window.renderMarkdown(md, { context: 'app', documentId: 'r60-wf07', documentGeneration: 'g2' });
        const previewIds = Array.from(preview.querySelectorAll<HTMLElement>('h2[id]')).map(el => el.id);
        expect(sourceIds).toEqual(previewIds);
    });

    // W-F08 (P2): Standalone MathML keeps line navigation target and clean Markdown copy when enableKatex is false
    test('W-F08: navigateDocumentPosition targets standalone MathML when enableKatex is false without leaking renderer attrs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = '<math>\n<mi>x</mi>\n</math>\n\nNext';
        await window.renderMarkdown(md, {
            context: 'app',
            enableKatex: false,
            documentId: 'r60-wf08',
            documentGeneration: 'g1',
        });

        expect(preview.querySelector('[data-flux-mathml-idx]')).toBeNull();
        const mathEl = preview.querySelector('math')!;
        expect(mathEl).not.toBeNull();
        expect(mathEl.hasAttribute('data-source-line')).toBe(false);

        const scrolled: Element[] = [];
        const origScrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = function (this: Element) {
            scrolled.push(this);
        };
        try {
            const ok = window.navigateDocumentPosition({ line: 2 });
            expect(ok).toBe(true);
            expect(scrolled).toHaveLength(1);
            expect(scrolled[0].contains(mathEl) || scrolled[0] === mathEl).toBe(true);
            expect(scrolled[0].textContent).not.toContain('Next');
        } finally {
            Element.prototype.scrollIntoView = origScrollIntoView;
        }

        // Copy as Markdown still reproduces the exact original Markdown verbatim.
        const range = document.createRange();
        range.selectNodeContents(preview);
        expect(selectedContent(preview, range, 'markdown')).toBe(md);
    });

    // W-F09 (P3): Dark mode does not overwrite an explicit author config.text.fill via synthetic config.style.text.fill
    test('W-F09: Vega dark mode preserves explicit config.text.fill on marks with style: "text"', () => {
        const rawSpec = {
            width: 160,
            height: 50,
            config: { text: { fill: 'orange' } },
            marks: [{
                type: 'text',
                style: 'text',
                encode: {
                    enter: {
                        text: { value: 'Loss' },
                        x: { value: 10 },
                        y: { value: 20 },
                    },
                },
            }],
        };
        const themed = prepareAndApplyVegaThemeForTesting(rawSpec, false, true);
        const rootDir = resolve(__dirname, '..');
        const svg = execFileSync(process.execPath, [
            '--input-type=module',
            '-e',
            `
            import * as vega from './node_modules/vega/build/vega.module.js';
            const spec = JSON.parse(process.argv[1]);
            const view = new vega.View(vega.parse(spec), { renderer: 'svg' });
            const out = await view.toSVG();
            view.finalize();
            process.stdout.write(out);
            `,
            JSON.stringify(themed),
        ], { cwd: rootDir, encoding: 'utf8', timeout: 20_000 });
        expect(svg).toMatch(/fill="orange"[^>]*>Loss<\/text>/i);
        expect(svg).not.toMatch(/fill="#e6edf3"[^>]*>Loss<\/text>/i);
    });

    // W-F10 (P3): SearchEngine finds visible SVG <use> text nested inside >8 ordinary <g> wrappers while keeping cycle bounds
    test('W-F10: Find matches visible SVG <use> text nested inside 8+ ordinary <g> groups and still stops on cycles', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `
            <svg width="200" height="40">
                <defs>
                    <g id="deep-sym">
                        <g><g><g><g><g><g><g><g><g>
                            <text x="5" y="18">Vienna</text>
                        </g></g></g></g></g></g></g></g></g>
                    </g>
                    <g id="hidden-sym" style="display:none"><text>Vienna</text></g>
                    <g id="cyc-a"><use href="#cyc-b"/></g>
                    <g id="cyc-b"><use href="#cyc-a"/></g>
                </defs>
                <use href="#deep-sym"/>
                <use href="#deep-sym"/>
                <use href="#hidden-sym"/>
                <use href="#cyc-a"/>
            </svg>
        `;
        const engine = new SearchEngine();
        expect(engine.search('Vienna', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(2);
    });

    // Q-F01 (renderer half): Programmatic render scroll + restore zoom keep automatic: true on debounced saves, while user scroll/zoom clear it
    test('Q-F01 renderer contract: programmatic render scroll and restore zoom preserve automatic: true on debounced save', () => {
        jest.useFakeTimers();
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<p data-source-line="1">Paragraph</p>';
        commitFeedbackGeneration('gen-q01');
        beginReadingRender('doc-q01');
        commitReadingSurface();
        window.dispatchEvent(new Event('scroll'));
        finishReadingRender(undefined, undefined, 1.25);

        jest.advanceTimersByTime(300);
        const saves = readingJourneyPost.mock.calls
            .map(c => c[0])
            .filter(p => p.action === 'save');
        expect(saves.length).toBeGreaterThanOrEqual(1);
        for (const payload of saves) {
            expect(payload.automatic).toBe(true);
        }

        // Now a genuine user zoom emits a non-automatic save.
        readingJourneyPost.mockClear();
        setReadingZoom(1.5, undefined, { silent: true, skipScrollAnchor: true });
        jest.advanceTimersByTime(250);
        const userSaves = readingJourneyPost.mock.calls
            .map(c => c[0])
            .filter(p => p.action === 'save');
        expect(userSaves).toHaveLength(1);
        expect(userSaves[0].automatic).toBeUndefined();
    });
});
