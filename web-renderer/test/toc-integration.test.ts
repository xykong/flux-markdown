import '../src/index';

beforeEach(() => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, value: 700 });
    document.body.innerHTML = '<div id="reading-controls"><div id="reading-toolbar"><div id="toc-button-container" hidden></div><div id="collapse-btn-container" hidden></div></div></div><div id="search-container"></div><div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>';
});
test('global link bridge leaves directory clicks to directory navigation', async () => {
    await window.renderMarkdown('# One\n\n## Two', { context: 'app', theme: 'light' });
    document.querySelector<HTMLButtonElement>('.toc-toggle')!.click();
    document.getElementById('two')!.scrollIntoView = jest.fn();
    document.querySelector<HTMLAnchorElement>('.toc-link[href="#two"]')!.click();
    expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(true);
    expect(document.querySelector('[href="#two"]')!.getAttribute('aria-current')).toBe('location');
});
test('same view reload retains closed docked preference and updates tools', async () => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, value: 1100 });
    await window.renderMarkdown('# One\n\n> Quote', { context: 'app' });
    document.querySelector<HTMLButtonElement>('.toc-toggle')!.click();
    await window.renderMarkdown('# Two', { context: 'app' });
    expect(document.documentElement.dataset.tocDocked).toBe('false');
    expect(document.getElementById('collapse-btn-container')!.hidden).toBe(true);
    expect(document.querySelectorAll('.toc-toggle')).toHaveLength(1);
});
test('HTML export expands collapsed quotes and omits reading controls and state', async () => {
    await window.renderMarkdown('# One\n\n> Important quote', { context: 'app', collapseBlockquotes: true });
    const output = new DOMParser().parseFromString(window.exportHTML(), 'text/html');
    expect(output.querySelector('#reading-controls')).toBeNull();
    expect(output.querySelector('#toc-container')).toBeNull();
    expect(output.documentElement.hasAttribute('data-toc-docked')).toBe(false);
    expect(output.querySelector('.blockquote-placeholder')).toBeNull();
    const exportedQuote = output.querySelector('blockquote');
    expect(exportedQuote).toBeInstanceOf(HTMLElement);
    expect(exportedQuote!.textContent?.trim()).toBe('Important quote');
    expect(exportedQuote!.style.display).not.toBe('none');
    const liveQuote = document.querySelector('blockquote');
    expect(liveQuote).toBeInstanceOf(HTMLElement);
    expect(liveQuote!.style.display).toBe('none');
});

test('W11-01: deleting a paragraph before a collapsed HTML quote preserves visibility in both export and live expand', async () => {
    const before = '# Stable\n\nobsolete\n\n<blockquote>Keep this</blockquote>';
    const after = '# Stable\n\n<blockquote>Keep this</blockquote>';
    await window.renderMarkdown(before, { context: 'app', collapseBlockquotes: true });
    await window.renderMarkdown(after, { context: 'app', collapseBlockquotes: true, prevContent: before });

    const preview = document.getElementById('markdown-preview')!;
    const liveQuote = preview.querySelector('blockquote') as HTMLElement;
    const marker = preview.querySelector('.render-diff-deleted-marker') as HTMLElement;
    const placeholder = preview.querySelector('.blockquote-placeholder') as HTMLButtonElement;
    expect(liveQuote).not.toBeNull();
    expect(marker).not.toBeNull();
    expect(placeholder).not.toBeNull();
    // Deletion marker must appear BEFORE the owned placeholder so placeholder stays paired with quote.
    expect(placeholder.nextElementSibling).toBe(liveQuote);
    expect(marker.nextElementSibling).toBe(placeholder);

    // Exported HTML must restore the collapsed quote's visibility and strip controls/markers.
    const exported = new DOMParser().parseFromString(window.exportHTML(), 'text/html');
    const exportedQuote = exported.querySelector('blockquote') as HTMLElement | null;
    expect(exportedQuote?.textContent).toContain('Keep this');
    expect(exportedQuote?.style.display).not.toBe('none');
    expect(exported.querySelector('.blockquote-placeholder')).toBeNull();
    expect(exported.querySelector('.render-diff-deleted-marker')).toBeNull();

    // Live Expand All must restore the collapsed quote cleanly instead of pruning its button.
    document.querySelector<HTMLButtonElement>('.blockquote-collapse-toggle')!.click();
    expect(liveQuote.style.display).not.toBe('none');
    expect(liveQuote.hasAttribute('data-flux-collapsed')).toBe(false);
    expect(preview.querySelector('.blockquote-placeholder')).toBeNull();
});

test('Escape closes narrow contents before the focused search input', async () => {
    await window.renderMarkdown('# One', { context: 'app' });
    expect(window.showSearch()).toBe(true);
    // Operate the single production SearchUI instance owned by index.ts (W10-27).
    expect(document.querySelectorAll('.search-input')).toHaveLength(1);
    const input = document.querySelector<HTMLInputElement>('.search-input')!;
    input.value = 'One';
    input.dispatchEvent(new Event('input', { bubbles: true }));
    expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');

    document.querySelector<HTMLButtonElement>('.toc-toggle')!.click();
    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
    expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(true);
    expect(document.getElementById('search-container')!.style.display).toBe('flex');
    expect(input.value).toBe('One');
    expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');
});

test('side changes retain a closed directory and current search query', async () => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, value: 1100 });
    await window.renderMarkdown('# One\n\n## Two', { context: 'app', contentsSide: 'right' });
    document.querySelector<HTMLButtonElement>('.toc-toggle')!.click();
    expect(window.showSearch()).toBe(true);
    expect(document.querySelectorAll('.search-input')).toHaveLength(1);
    const input = document.querySelector<HTMLInputElement>('.search-input')!;
    input.value = 'One';
    input.dispatchEvent(new Event('input', { bubbles: true }));
    expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');

    window.setContentsSide('left');
    expect(document.documentElement.dataset.tocSide).toBe('left');
    expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(true);
    expect(document.getElementById('search-container')!.style.display).toBe('flex');
    expect(input.value).toBe('One');
    expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');
    window.setContentsSide('invalid');
    expect(document.documentElement.dataset.tocSide).toBe('right');
});
