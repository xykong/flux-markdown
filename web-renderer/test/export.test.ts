import fs from 'fs';
import path from 'path';
import '../src/index';

describe('Export HTML (W35)', () => {
    beforeEach(() => {
        document.body.innerHTML = `
            <div id="reading-controls">
                <div id="reading-toolbar">
                    <div id="reading-status">Status</div>
                    <div id="toc-button-container"><button class="toc-toggle">Contents</button></div>
                    <div id="collapse-btn-container"></div>
                </div>
            </div>
            <div id="search-container" style="display:flex"><input class="search-input" value="find"></div>
            <div id="reading-layout">
                <div id="markdown-preview" class="markdown-body">
                    <h1 id="sentinel-heading">Sentinel Heading</h1>
                    <p>Retained preview body content.</p>
                </div>
                <div id="toc-container"><nav id="toc-navigation">TOC content</nav></div>
            </div>
        `;
    });

    test('exportHTML returns a complete HTML document retaining preview content', () => {
        const result = window.exportHTML();
        expect(typeof result).toBe('string');
        expect(result).toContain('<!DOCTYPE html>');
        expect(result).toContain('<html');

        const doc = new DOMParser().parseFromString(result, 'text/html');
        expect(doc.getElementById('sentinel-heading')?.textContent).toBe('Sentinel Heading');
        expect(doc.getElementById('markdown-preview')?.textContent).toContain('Retained preview body content.');
    });

    test('SVG math export omits unused webfont rules but retains document styles', () => {
        const style = document.createElement('style');
        style.textContent = '@font-face { font-family: KaTeX_Test; src: url("flux-renderer://bundle/test.woff2"); } .export-test { color: red; }';
        document.head.append(style);
        try {
            const html = window.exportHTML();
            expect(html).not.toContain('flux-renderer://bundle/test.woff2');
            expect(html).toContain('.export-test');
        } finally {
            style.remove();
        }
    });

    test('exportHTML excludes real shell TOC, reading controls, and search UI unconditionally', () => {
        const result = window.exportHTML();
        const doc = new DOMParser().parseFromString(result, 'text/html');

        expect(doc.getElementById('sentinel-heading')?.textContent).toBe('Sentinel Heading');
        expect(doc.getElementById('reading-controls')).toBeNull();
        expect(doc.getElementById('toc-container')).toBeNull();
        expect(doc.getElementById('toc-navigation')).toBeNull();
        expect(doc.getElementById('search-container')).toBeNull();
        expect(doc.body.textContent).not.toContain('TOC content');
    });
});

describe('Export PDF print styles (W35)', () => {
    test('print stylesheet hides shell controls under @media print without hiding preview content', () => {
        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).toMatch(/@media\s+print/);
        expect(printCss).toContain('body > #reading-controls');
        expect(printCss).toContain('#reading-layout > #toc-container');
        expect(printCss).toContain('body > #search-container');
        expect(printCss).toContain('display: none !important');
        expect(printCss).toContain('#markdown-preview { zoom: 1 !important; }');
        expect(printCss).not.toMatch(/#markdown-preview\s*\{[^}]*display:\s*none/);
    });
});
