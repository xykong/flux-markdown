import { findElementByAnchor, createUnambiguousAnchorResolver } from '../src/anchor-navigation';
import { exportDocumentHTMLPackage } from '../src/html-export';
import { renderGraphvizDiagrams, validateGraphvizDotBudget, GRAPHVIZ_BUDGET } from '../src/diagram-engines';

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="reading-controls">
            <div id="blockquote-collapse-container"></div>
        </div>
        <div id="markdown-preview"></div>
        <div id="toc-container"></div>
    `;
    return document.getElementById('markdown-preview')!;
}

describe('Round 52 web_renderer regressions', () => {
    beforeEach(() => {
        jest.resetModules();
        setupShellDOM();
    });

    test('F-01 (P1): lastRenderStatus emits documentGeneration and renderVersion across Source render, defer, supersede, and restore', async () => {
        await import('../src/index');

        // 1. Initial immediate Source render A0 emits its exact documentGeneration & renderVersion.
        await Promise.resolve(window.renderSource('# Initial A0\n', 'light', undefined, {
            context: 'quicklook',
            documentId: 'doc-r52-f01',
            documentGeneration: 'gen-A0',
            renderVersion: 10,
        }));
        const stA0 = window.lastRenderStatus();
        expect(stA0.status).toBe('completed');
        expect(stA0.mode).toBe('source');
        expect(stA0.documentGeneration).toBe('gen-A0');
        expect(stA0.renderVersion).toBe(10);

        // 2. Hold an active text selection so same-document Source A1 defers!
        const preview = document.getElementById('markdown-preview')!;
        const textNode = document.createTextNode('selected-text');
        preview.appendChild(textNode);
        const range = document.createRange();
        range.selectNodeContents(textNode);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const deferredA1 = Promise.resolve(window.renderSource('# Deferred A1\n', 'light', '# Initial A0\n', {
            context: 'quicklook',
            documentId: 'doc-r52-f01',
            documentGeneration: 'gen-A1',
            renderVersion: 11,
            deferForSelection: true,
        }));
        const stPending = window.lastRenderStatus();
        expect(stPending.status).toBe('pending');
        expect(stPending.documentGeneration).toBe('gen-A1');
        expect(stPending.renderVersion).toBe(11);

        // 3. Supersede deferred A1 with B (different document/generation) while selection is cleared!
        sel.removeAllRanges();
        await Promise.resolve(window.renderSource('# Superseding B\n', 'light', undefined, {
            context: 'quicklook',
            documentId: 'doc-r52-other',
            documentGeneration: 'gen-B',
            renderVersion: 12,
        }));
        await deferredA1;

        const stAfterB = window.lastRenderStatus();
        expect(stAfterB.status).toBe('completed');
        expect(stAfterB.documentGeneration).toBe('gen-B');
        expect(stAfterB.renderVersion).toBe(12);
        // Stale A1 identity (gen-A1 / 11) MUST NOT match global status owned by B (gen-B / 12)!
        expect(stAfterB.documentGeneration).not.toBe('gen-A1');
        expect(stAfterB.renderVersion).not.toBe(11);

        // 4. Switching document invalidation clears stale documentGeneration & renderVersion.
        window.setFeedbackGeneration('gen-C', { sameDocument: false });
        const stInv = window.lastRenderStatus();
        expect(stInv.status).toBe('invalidated');
        expect(stInv.documentGeneration).toBeUndefined();
        expect(stInv.renderVersion).toBeUndefined();
    });

    test('F-02 (P2): explicit id beats authored data-heading-slug in live navigation, rendered DOM, and HTML export', async () => {
        await import('../src/index');
        const preview = document.getElementById('markdown-preview')!;

        // 1. Rendered Markdown with authored HTML trying to spoof `data-heading-slug="explicit-target"`:
        await window.renderMarkdown(
            '<div id="other" data-heading-slug="explicit-target">Wrong target</div>\n\n<h2 id="explicit-target">Explicit target</h2>\n\n[Go](#explicit-target)\n',
            { context: 'app' }
        );
        const other = preview.querySelector<HTMLElement>('#other')!;
        const target = preview.querySelector<HTMLElement>('#explicit-target')!;
        expect(other).not.toBeNull();
        expect(target).not.toBeNull();
        expect(other.hasAttribute('data-heading-slug')).toBe(false);
        expect(findElementByAnchor('explicit-target')).toBe(target);

        const exported = await exportDocumentHTMLPackage();
        expect(exported.status).toBe('ok');
        expect(exported.html).toContain('href="#explicit-target"');
        expect(exported.html).not.toContain('href="#other"');

        // 2. Direct DOM fixture where `<div id="other" data-heading-slug="target">` already exists:
        preview.innerHTML = '<div id="other" data-heading-slug="target">Wrong</div><h2 id="target">Right</h2><a href="#target">Go</a>';
        expect(findElementByAnchor('target')?.id).toBe('target');
        const resolveUnambiguous = createUnambiguousAnchorResolver(preview);
        expect(resolveUnambiguous('target')).toBe('target');

        const exportedDirect = await exportDocumentHTMLPackage();
        expect(exportedDirect.status).toBe('ok');
        expect(exportedDirect.html).toContain('href="#target"');
        expect(exportedDirect.html).not.toContain('href="#other"');
    });

    test('F-03 (P2): Graphviz rejects excessive DOT complexity up front and honors timeout/abort without committing stale SVG', async () => {
        // 1. Pre-flight DOT budget rejects dense edge graphs, deep subgraphs, deep record labels, and oversized inputs.
        const denseEdges = 'digraph G {\n' + Array.from({ length: GRAPHVIZ_BUDGET.maxEdgeOps + 5 }, (_, i) => `  n${i} -> n${i + 1};`).join('\n') + '\n}';
        expect(validateGraphvizDotBudget(denseEdges)).toContain('edges layout budget');

        const deepRecord = `digraph G { a [shape=record, label="${'{'.repeat(GRAPHVIZ_BUDGET.maxRecordNesting + 2)}x${'}'.repeat(GRAPHVIZ_BUDGET.maxRecordNesting + 2)}"]; }`;
        expect(validateGraphvizDotBudget(deepRecord)).toContain('record label nesting');

        const validSimple = 'digraph G { a -> b; }';
        expect(validateGraphvizDotBudget(validSimple)).toBeNull();

        // 2. Over-budget block renders owned `.graphviz-error` WITHOUT ever invoking dotExecutor!
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = `<pre class="hljs"><code class="language-dot">${denseEdges}</code></pre>`;
        const dotExecutor = jest.fn(async () => '<svg><g/></svg>');
        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, { dotExecutor });
        expect(dotExecutor).not.toHaveBeenCalled();
        expect(root.querySelector('.graphviz-error')).not.toBeNull();

        // 3. Hung Graphviz layout beyond deadline times out cleanly with owned `.graphviz-error`,
        //    and a cancelled/superseded render never commits stale SVG when late output arrives.
        root.innerHTML = `<pre class="hljs"><code class="language-dot">digraph G { a -> b; }</code></pre>`;
        let releaseLate: ((val: string) => void) | undefined;
        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            timeoutMs: 40,
            dotExecutor: () => new Promise<string>(resolve => { releaseLate = resolve; }),
        });
        expect(root.querySelector('.graphviz-error')).not.toBeNull();
        expect(root.querySelector('.graphviz-diagram')).toBeNull();
        releaseLate?.('<svg><g id="stale"/></svg>');
        await new Promise(r => setTimeout(r, 20));
        expect(root.querySelector('.graphviz-diagram')).toBeNull();

        // 4. Aborting via AbortSignal stops immediately and never mounts error or stale SVG on superseded doc!
        root.innerHTML = `<pre class="hljs"><code class="language-dot">digraph G { a -> b; }</code></pre>`;
        const ac = new AbortController();
        let current = true;
        const p = renderGraphvizDiagrams([root], () => current, () => {}, root, false, undefined, {
            signal: ac.signal,
            timeoutMs: 5000,
            dotExecutor: () => new Promise<string>(() => { /* hung */ }),
        });
        current = false;
        ac.abort();
        await p;
        expect(root.querySelector('.graphviz-diagram')).toBeNull();
        expect(root.querySelector('.graphviz-error')).toBeNull();
    });
});
