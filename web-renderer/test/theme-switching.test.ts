jest.mock('mermaid', () => ({
  initialize: jest.fn(),
  render: jest.fn().mockResolvedValue({ svg: '<svg>mocked</svg>' }),
}));

declare global {
  interface Window {
    updateTheme: (theme: string) => void;
  }
}

import '../src/index';

describe('window.updateTheme', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
    document.documentElement.removeAttribute('data-theme');
  });

  test('sets data-theme="dark" on documentElement when called with "dark"', () => {
    window.updateTheme('dark');
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
  });

  test('sets data-theme="default" on documentElement when called with "light" (normalized)', () => {
    window.updateTheme('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('sets data-theme="default" on documentElement when called with "default"', () => {
    window.updateTheme('default');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('does NOT replace outputDiv innerHTML when theme changes', async () => {
    await window.renderMarkdown('# Hello\n\nsome content');
    const preview = document.getElementById('markdown-preview');
    const domBeforeSwitch = preview?.innerHTML;

    window.updateTheme('dark');

    expect(preview?.innerHTML).toBe(domBeforeSwitch);
  });

  test('W12-02: CSS-only theme change preserves Find highlight span identity and user DOM selection', async () => {
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="search-container"></div>';
    await window.renderMarkdown('# Hello\n\nOrdinary prose with keyword inside it.', { context: 'quicklook' });
    window.showSearch();
    const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container input');
    expect(input).not.toBeNull();
    input!.value = 'keyword';
    input!.dispatchEvent(new Event('input', { bubbles: true }));

    const highlight = document.querySelector<HTMLElement>('#markdown-preview .search-highlight, #markdown-preview mark');
    expect(highlight).not.toBeNull();
    const textNode = highlight!.firstChild!;
    const range = document.createRange();
    range.setStart(textNode, 1);
    range.setEnd(textNode, 5);
    const sel = window.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);

    window.updateTheme('dark');

    expect(highlight!.isConnected).toBe(true);
    expect(sel.rangeCount).toBe(1);
    expect(sel.toString()).toBe('eywo');
    expect(sel.getRangeAt(0).startContainer).toBe(textNode);
    sel.removeAllRanges();
  });

  test('can be called multiple times without resetting DOM content', async () => {
    await window.renderMarkdown('# Persistent Content');
    const preview = document.getElementById('markdown-preview');
    const snapshot = preview?.innerHTML;

    window.updateTheme('dark');
    window.updateTheme('light');
    window.updateTheme('dark');

    expect(preview?.innerHTML).toBe(snapshot);
  });

  test('updates theme from dark to light correctly (normalized)', () => {
    window.updateTheme('dark');
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
    window.updateTheme('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });
});

describe('renderMarkdown initializes data-theme', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
    document.documentElement.removeAttribute('data-theme');
  });

  test('sets data-theme="dark" when options.theme is "dark"', async () => {
    await window.renderMarkdown('# Hello', { theme: 'dark' });
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
  });

  test('sets data-theme="default" when options.theme is "light"', async () => {
    await window.renderMarkdown('# Hello', { theme: 'light' });
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('sets data-theme="default" when no theme option provided', async () => {
    await window.renderMarkdown('# Hello');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('sets data-theme="default" when options.theme is "system" (jsdom is light env)', async () => {
    // jsdom 中 matchMedia 默认返回 false（light），system → default
    await window.renderMarkdown('# Hello', { theme: 'system' });
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });
});

describe('renderSource initializes data-theme', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
    document.documentElement.removeAttribute('data-theme');
  });

  test('sets data-theme="dark" when called with "dark"', () => {
    window.renderSource('const x = 1;', 'dark');
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
  });

  test('sets data-theme="default" when called with "light"', () => {
    window.renderSource('const x = 1;', 'light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('sets data-theme="default" when called with "default"', () => {
    window.renderSource('const x = 1;', 'default');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('source-view-dark class is present when theme is "dark"', () => {
    window.renderSource('const x = 1;', 'dark');
    const sourceView = document.querySelector('.source-diff-wrap');
    expect(sourceView?.classList.contains('source-view-dark')).toBe(true);
    expect(sourceView?.classList.contains('source-view-light')).toBe(false);
  });

  test('source-view-light class is present when theme is "light"', () => {
    window.renderSource('const x = 1;', 'light');
    const sourceView = document.querySelector('.source-diff-wrap');
    expect(sourceView?.classList.contains('source-view-light')).toBe(true);
    expect(sourceView?.classList.contains('source-view-dark')).toBe(false);
  });

  test('does NOT wipe existing markdown preview when updateTheme is called', async () => {
    await window.renderMarkdown('# Document Title');
    const previewBefore = document.getElementById('markdown-preview')?.innerHTML;

    window.updateTheme('dark');

    const previewAfter = document.getElementById('markdown-preview')?.innerHTML;
    expect(previewAfter).toBe(previewBefore);
  });
});

describe('renderSource CSS class assignment', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
  });

  test('source-view-dark class applied when theme is "dark"', () => {
    window.renderSource('# code', 'dark');
    const el = document.querySelector('.source-diff-wrap');
    expect(el?.classList.contains('source-view-dark')).toBe(true);
    expect(el?.classList.contains('source-view-light')).toBe(false);
  });

  test('source-view-light class applied when theme is "light"', () => {
    window.renderSource('# code', 'light');
    const el = document.querySelector('.source-diff-wrap');
    expect(el?.classList.contains('source-view-light')).toBe(true);
    expect(el?.classList.contains('source-view-dark')).toBe(false);
  });

  test('source-view-light class applied when theme is "default"', () => {
    window.renderSource('# code', 'default');
    const el = document.querySelector('.source-diff-wrap');
    expect(el?.classList.contains('source-view-light')).toBe(true);
  });
});

describe('updateTheme edge cases', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
    document.documentElement.removeAttribute('data-theme');
  });

  test('updateTheme("system") resolves to "default" in jsdom (light environment)', () => {
    // jsdom 中 matchMedia 默认返回 false（light），system → default
    window.updateTheme('system');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('updateTheme("light") resolves to "default"', () => {
    window.updateTheme('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });

  test('updateTheme("dark") stays "dark"', () => {
    window.updateTheme('dark');
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
  });

  test('renderMarkdown preserves h1 text content after updateTheme', async () => {
    await window.renderMarkdown('# Persistent Title');
    window.updateTheme('dark');
    const h1 = document.querySelector('h1');
    expect(h1?.textContent).toBe('Persistent Title');
  });

  test('data-theme persists correctly after renderSource then updateTheme', () => {
    window.renderSource('# code', 'dark');
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
    window.updateTheme('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('default');
  });
});
