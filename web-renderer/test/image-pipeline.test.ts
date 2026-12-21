import { TextDecoder } from 'util';
Object.assign(globalThis, { TextDecoder });

jest.mock('mermaid', () => ({
  initialize: jest.fn(),
  render: jest.fn().mockResolvedValue({ svg: '<svg>mocked diagram</svg>' }),
}));

import '../src/index';
import {
  filePathToBaseHref,
  imageDataForSource,
  isAbsoluteLocalImageSource,
  resolveImageSource,
  rewriteSrcset,
  splitLocalImageSuffix,
} from '../src/image-source';

describe('Image URL & path canonicalization (first-principles audit)', () => {
  beforeEach(() => {
    document.head.innerHTML = '';
    document.body.innerHTML = '<div id="markdown-preview"></div>';
  });

  test('filePathToBaseHref percent-encodes #, ?, %, and spaces in ancestor folder names', () => {
    expect(filePathToBaseHref('/Users/me/C# 100% notes/q?1')).toBe(
      'file:///Users/me/C%23%20100%25%20notes/q%3F1/',
    );
  });

  test('resolves relative images when document directory contains # and %', async () => {
    await window.renderMarkdown('![inside](inside.png)', {
      baseUrl: '/Users/me/C# 100% notes',
      renderVersion: 3,
    });
    const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
    expect(img.getAttribute('src')).toBe(
      'local-md:///Users/me/C%23%20100%25%20notes/inside.png?v=3',
    );
    expect(document.querySelector('base')?.getAttribute('href')).toBe(
      'file:///Users/me/C%23%20100%25%20notes/',
    );
  });

  test('distinguishes literal # in filenames from URL fragments and query strings', () => {
    expect(splitLocalImageSuffix('icon.svg#gh-dark-mode-only')).toEqual({
      path: 'icon.svg',
      suffix: '#gh-dark-mode-only',
    });
    expect(splitLocalImageSuffix('plain.png?raw=true')).toEqual({
      path: 'plain.png',
      suffix: '?raw=true',
    });
    expect(splitLocalImageSuffix('screenshot%20#1.png')).toEqual({
      path: 'screenshot%20#1.png',
      suffix: '',
    });

    expect(
      resolveImageSource('screenshot%20#1.png', { baseUrl: '/Users/me/docs', renderVersion: 1 }),
    ).toBe('local-md:///Users/me/docs/screenshot%20%231.png?v=1');

    expect(
      resolveImageSource('icon.svg#gh-dark-mode-only', { baseUrl: '/Users/me/docs', renderVersion: 1 }),
    ).toBe('local-md:///Users/me/docs/icon.svg?v=1');

    expect(
      resolveImageSource('plain.png?raw=true', { baseUrl: '/Users/me/docs', renderVersion: 1 }),
    ).toBe('local-md:///Users/me/docs/plain.png?v=1');
  });

  test('imageDataForSource matches percent-encoded Chinese, space, and suffix-bearing references', async () => {
    const svgData = 'data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSI2NCIgaGVpZ2h0PSIzMiIgdmlld0JveD0iMCAwIDY0IDMyIi8+';
    const pngData = 'data:image/png;base64,AAAA';

    expect(imageDataForSource('%E6%9E%B6%E6%9E%84%E5%9B%BE.svg', { '架构图.svg': svgData })).toBe(svgData);
    expect(imageDataForSource('my%20photo.png', { 'my photo.png': pngData })).toBe(pngData);
    expect(imageDataForSource('icon.svg#gh-dark-mode-only', { 'icon.svg': svgData })).toBe(svgData);
    expect(imageDataForSource('plain.png?raw=true', { 'plain.png': pngData })).toBe(pngData);

    await window.renderMarkdown('![图](架构图.svg)\n\n![p](<my photo.png>)', {
      baseUrl: '/Users/me/docs',
      imageData: { '架构图.svg': svgData, 'my photo.png': pngData },
    });

    const imgs = document.querySelectorAll<HTMLImageElement>('#markdown-preview img');
    expect(imgs[0].getAttribute('src')).toContain('data:image/svg+xml');
    expect(imgs[0].style.maxWidth).toContain('64px');
    expect(imgs[1].getAttribute('src')).toBe(pngData);
  });

  test('supports file:// URLs in both Markdown and HTML and marks them eligible for folder chooser', async () => {
    expect(isAbsoluteLocalImageSource('/Users/me/a.png')).toBe(true);
    expect(isAbsoluteLocalImageSource('file:///Users/me/a.png')).toBe(true);
    expect(isAbsoluteLocalImageSource('//cdn.example.com/a.png')).toBe(false);
    expect(isAbsoluteLocalImageSource('assets/a.png')).toBe(false);

    await window.renderMarkdown(
      '![md](file:///Users/me/docs/one.png)\n\n<img src="file:///Users/me/docs/two.png">',
      {
        baseUrl: '/Users/me/docs',
        canChooseImageFolder: true,
        renderVersion: 5,
      },
    );

    const imgs = document.querySelectorAll<HTMLImageElement>('#markdown-preview img');
    expect(imgs).toHaveLength(2);
    expect(imgs[0].getAttribute('src')).toBe('local-md:///Users/me/docs/one.png?v=5');
    expect(imgs[0].dataset.chooseImageFolder).toBe('true');
    expect(imgs[1].getAttribute('src')).toBe('local-md:///Users/me/docs/two.png?v=5');
    expect(imgs[1].dataset.chooseImageFolder).toBe('true');
  });

  test('rewrites protocol-relative // remote images to https:// and sets no-referrer on remote images', async () => {
    await window.renderMarkdown(
      '![proto](//cdn.example.com/a.png)\n\n![https](https://cdn.example.com/b.png)\n\n![local](local.png)',
      { baseUrl: '/Users/me/docs' },
    );

    const imgs = document.querySelectorAll<HTMLImageElement>('#markdown-preview img');
    expect(imgs[0].getAttribute('src')).toBe('https://cdn.example.com/a.png');
    expect(imgs[0].referrerPolicy).toBe('no-referrer');
    expect(imgs[1].getAttribute('src')).toBe('https://cdn.example.com/b.png');
    expect(imgs[1].referrerPolicy).toBe('no-referrer');
    expect(imgs[2].getAttribute('src')).toBe('local-md:///Users/me/docs/local.png');
  });

  test('rewrites <picture><source srcset> and <img srcset> local candidates while preserving descriptors', async () => {
    expect(
      rewriteSrcset('dark.png 1x, assets/dark@2x.png 2x', { baseUrl: '/Users/me/docs', renderVersion: 9 }),
    ).toBe('local-md:///Users/me/docs/dark.png?v=9 1x, local-md:///Users/me/docs/assets/dark@2x.png?v=9 2x');

    await window.renderMarkdown(
      '<picture><source media="(prefers-color-scheme: dark)" srcset="dark.png, dark@2x.png 2x"><img src="light.png" srcset="light@2x.png 2x"></picture>',
      { baseUrl: '/Users/me/docs', renderVersion: 4 },
    );

    const source = document.querySelector<HTMLSourceElement>('#markdown-preview picture source')!;
    const img = document.querySelector<HTMLImageElement>('#markdown-preview picture img')!;
    expect(source.getAttribute('srcset')).toBe(
      'local-md:///Users/me/docs/dark.png?v=4, local-md:///Users/me/docs/dark@2x.png?v=4 2x',
    );
    expect(img.getAttribute('srcset')).toBe('local-md:///Users/me/docs/light@2x.png?v=4 2x');
    expect(img.getAttribute('src')).toBe('local-md:///Users/me/docs/light.png?v=4');
  });

  test('marks images that already failed before listeners attached (complete && naturalWidth === 0)', async () => {
    // Simulate a fast-failing image whose error event fired before prepareRenderedImages ran.
    const originalCreateElement = document.createElement.bind(document);
    const createSpy = jest.spyOn(document, 'createElement').mockImplementation((tagName: string, options?: ElementCreationOptions) => {
      const el = originalCreateElement(tagName, options);
      if (tagName.toLowerCase() === 'div') {
        // Let DOMPurify/HTML parsing create normal elements; we patch img properties below via prototype check.
      }
      return el;
    });
    createSpy.mockRestore();

    const completeDescriptor = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'complete');
    const widthDescriptor = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'naturalWidth');
    Object.defineProperty(HTMLImageElement.prototype, 'complete', { configurable: true, get: () => true });
    Object.defineProperty(HTMLImageElement.prototype, 'naturalWidth', { configurable: true, get: () => 0 });
    try {
      await window.renderMarkdown('![fast-fail](missing.png)', { baseUrl: '/Users/me/docs' });
      const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
      expect(img.classList.contains('image-load-failed')).toBe(true);
      expect(img.getAttribute('data-missing-label')).toBeTruthy();
    } finally {
      if (completeDescriptor) Object.defineProperty(HTMLImageElement.prototype, 'complete', completeDescriptor);
      else delete (HTMLImageElement.prototype as unknown as Record<string, unknown>).complete;
      if (widthDescriptor) Object.defineProperty(HTMLImageElement.prototype, 'naturalWidth', widthDescriptor);
      else delete (HTMLImageElement.prototype as unknown as Record<string, unknown>).naturalWidth;
    }
  });
});
