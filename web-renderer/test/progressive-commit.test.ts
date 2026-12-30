jest.mock('mermaid', () => ({ __esModule: true, default: { initialize: jest.fn(), render: jest.fn(async (id: string) => ({ svg: `<svg data-id="${id}"></svg>` })) } }));
import '../src/index';
import {
    buildProgressiveStream as stream,
    cleanPreviewHtml as clean,
    previewRoot as root,
    progressiveOptions as options,
    resetProgressiveDom,
    waitForFirstCommit as firstCommit,
} from './progressive-commit-helpers';

// Each case renders about 600 KB in jsdom; a loaded machine needs more than 5 s.
jest.setTimeout(30_000);

beforeEach(resetProgressiveDom);

test('the first commit holds only the first pages and the completed preview equals a single commit', async () => {
    const text = stream();
    await window.renderMarkdown(text, {...options, progressive: false});
    const single = clean();
    const total = root().children.length;
    const first = firstCommit();
    await window.renderMarkdown(text, {...options, documentGeneration: 'fresh'});
    const committed = await first;
    expect(committed.length).toBeLessThan(total / 4);
    expect(committed[0]).toContain('Session');
    expect(committed.join('')).not.toContain('FINAL-MARKER');
    expect(clean()).toBe(single);
});

test('while following, the first commit holds the last pages', async () => {
    const text = stream();
    await window.renderMarkdown('start', options);
    window.setQuickLookFollow(true);
    const first = firstCommit();
    await window.renderMarkdown(text, options);
    const committed = await first;
    expect(committed.join('')).toContain('FINAL-MARKER');
    expect(committed.join('')).not.toContain('Session');
    expect(root().firstElementChild?.textContent).toContain('Session');
});

test('export and print wait for the whole window', async () => {
    const pending = window.renderMarkdown(stream(), options);
    await window.waitForExportReady();
    expect(root().textContent).toContain('FINAL-MARKER');
    expect(root().textContent).toContain('Turn 0');
    await pending;
});

test('a newer render cancels the remaining slices', async () => {
    const origSetTimeout = globalThis.setTimeout;
    const heldOldContinuations: Array<() => void> = [];
    let holdOldSlices = true;
    const timeoutSpy = jest.spyOn(globalThis, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
        if (holdOldSlices && (delay ?? 0) === 0 && root().querySelector('[data-source-line]') !== null && typeof fn === 'function') {
            heldOldContinuations.push(() => fn(...args));
            return 0 as unknown as ReturnType<typeof setTimeout>;
        }
        return origSetTimeout(fn, delay, ...args);
    }) as typeof setTimeout);

    try {
        const first = firstCommit();
        const older = window.renderMarkdown(stream(), options);
        const committed = await first;
        expect(committed.join('')).toContain('Session');
        expect(committed.join('')).not.toContain('FINAL-MARKER');
        expect(heldOldContinuations.length).toBeGreaterThan(0);

        holdOldSlices = false;
        await window.renderMarkdown('# Newer\n', {...options, documentGeneration: 'newer'});
        while (heldOldContinuations.length > 0) {
            heldOldContinuations.shift()!();
            await Promise.resolve();
        }
        await older;
        await new Promise(resolve => origSetTimeout(resolve, 20));

        expect(Array.from(root().children).map(el => el.tagName)).toEqual(['H1']);
        expect(root().textContent?.trim()).toBe('Newer');
        expect(root().textContent).not.toContain('FINAL-MARKER');
        expect(root().textContent).not.toContain('Turn 1');
    } finally {
        timeoutSpy.mockRestore();
    }
});

test('contents and copy controls cover the whole window', async () => {
    await window.renderMarkdown(stream(), options);
    expect(document.querySelectorAll('#toc-container a').length).toBeGreaterThan(400);
    expect(root().querySelectorAll('.block-copy-tools').length).toBe(root().querySelectorAll('pre').length + root().querySelectorAll('blockquote').length);
});

test('a document with math renders its whole window in one commit after the provisional page', async () => {
    const commits: number[] = [];
    const observer = new MutationObserver(() => commits.push(root().children.length));
    observer.observe(root(), { childList: true });
    await window.renderMarkdown(stream() + '\n$x^2$\n', options);
    observer.disconnect();
    expect(root().textContent).toContain('FINAL-MARKER');
    expect(root().querySelector('.flux-math-source, .flux-math')).not.toBeNull();
    // At most a provisional page, then the whole window at once.
    expect(commits.filter((count, index) => index === 0 || count !== commits[index - 1]).length).toBeLessThanOrEqual(2);
});

test('only large pages ask WebKit to skip distant blocks', async () => {
    await window.renderMarkdown(stream(), options);
    expect(document.documentElement.dataset.largeDocument).toBe('true');
    await window.renderMarkdown('# Small\n', {...options, documentGeneration: 'small'});
    expect(document.documentElement.dataset.largeDocument).toBe('false');
});
