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

  test('Issue #89: OS prefers-color-scheme change updates data-theme and Source View classes in system mode only', async () => {
    const listeners = new Set<() => void>();
    let darkMatches = false;
    const prevMatchMedia = window.matchMedia;
    Object.defineProperty(window, 'matchMedia', {
      configurable: true,
      writable: true,
      value: jest.fn((query: string) => ({
        get matches() { return query.includes('dark') ? darkMatches : !darkMatches; },
        media: query,
        onchange: null,
        addEventListener: (_event: string, fn: () => void) => { listeners.add(fn); },
        removeEventListener: (_event: string, fn: () => void) => { listeners.delete(fn); },
        addListener: (fn: () => void) => { listeners.add(fn); },
        removeListener: (fn: () => void) => { listeners.delete(fn); },
        dispatchEvent: () => true,
      })),
    });
    try {
      // Initial render in system mode while OS is light (Swift passes resolved theme 'light' + appearanceMode 'system').
      await window.renderMarkdown('# Example document', { theme: 'light', appearanceMode: 'system' });
      expect(document.documentElement.getAttribute('data-theme')).toBe('default');
      expect(listeners.size).toBeGreaterThan(0);

      // OS switches to dark mode -> matchMedia change listener must switch data-theme to "dark" automatically.
      darkMatches = true;
      for (const fn of listeners) fn();
      expect(document.documentElement.getAttribute('data-theme')).toBe('dark');

      // Source View rendered in system mode also updates wrapper classes when OS toggles light/dark via matchMedia.
      window.renderSource('# Example source', 'dark', undefined, { appearanceMode: 'system' });
      const wrap = document.querySelector('.source-diff-wrap');
      expect(wrap?.classList.contains('source-view-dark')).toBe(true);
      darkMatches = false;
      for (const fn of listeners) fn();
      expect(document.documentElement.getAttribute('data-theme')).toBe('default');
      expect(wrap?.classList.contains('source-view-light')).toBe(true);
      expect(wrap?.classList.contains('source-view-dark')).toBe(false);

      // Explicit dark mode ignores OS light mode when matchMedia fires.
      window.updateTheme('dark');
      darkMatches = false;
      for (const fn of listeners) fn();
      expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
    } finally {
      Object.defineProperty(window, 'matchMedia', {
        configurable: true,
        writable: true,
        value: prevMatchMedia,
      });
    }
  });
});

describe('Issue #89 & #90 stylesheet contracts', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const rendererRoot = path.resolve(__dirname, '..');

  test('Issue #89: help-overlay.css styles .help-gesture-guide in both light and dark themes', () => {
    const css = fs.readFileSync(path.join(rendererRoot, 'src/styles/help-overlay.css'), 'utf8');
    expect(css).toContain('.help-gesture-guide');
    expect(css).toContain('[data-theme="dark"] .help-gesture-guide');
    expect(css).toContain(':root:not([data-theme="default"]):not([data-theme="light"]) .help-gesture-guide');
  });

  test('Issue #89: all prefers-color-scheme dark selectors excluding default also exclude light', () => {
    const files = [
      'index.html',
      'src/html-export.ts',
      'src/styles/help-overlay.css',
      'src/styles/table-of-contents.css',
      'src/styles/source-view.css',
      'src/styles/diff-animations.css',
      'src/styles/callouts.css',
      'src/styles/image-fallback.css',
      'src/styles/typst.css',
      'src/styles/error-feedback.css',
      'src/styles/line-numbers.css',
    ];
    for (const rel of files) {
      const content = fs.readFileSync(path.join(rendererRoot, rel), 'utf8');
      const matches = content.match(/:not\(\[data-theme="default"\]\)(?!:not\(\[data-theme="light"\]\))/g);
      expect(matches).toBeNull();
    }
  });

  test('Issue #90: outer html/body viewport disables horizontal overflow and elastic overscroll while keeping print open', () => {
    const html = fs.readFileSync(path.join(rendererRoot, 'index.html'), 'utf8');
    expect(html).toMatch(/html\s*\{[^}]*overflow-x:\s*clip;[^}]*overscroll-behavior:\s*none;/s);
    expect(html).toMatch(/body\s*\{[^}]*overflow-x:\s*clip;[^}]*overscroll-behavior:\s*none;/s);
    const tocCss = fs.readFileSync(path.join(rendererRoot, 'src/styles/table-of-contents.css'), 'utf8');
    expect(tocCss).toContain('overscroll-behavior-x: contain;');
    expect(tocCss).toContain('overflow-x: visible !important;');
  });
});
