import '../src/index';

describe('Extended Code Highlight', () => {
    beforeEach(() => {
        document.body.innerHTML = `
            <div id="markdown-preview"></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
        `;
    });

    test('Kotlin code block is highlighted', async () => {
        const markdown = '```kotlin\nfun main() {\n    println("Hello")\n}\n```';
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const code = preview.querySelector('pre.hljs code');
        expect(code).toBeTruthy();
        const keywords = Array.from(code!.querySelectorAll('.hljs-keyword')).map(el => el.textContent);
        expect(keywords).toContain('fun');
        expect(code!.querySelector('.hljs-string')?.textContent).toBe('"Hello"');
    });

    test('Rust code block is highlighted', async () => {
        const markdown = '```rust\nfn main() {\n    println!("Hello");\n}\n```';
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const code = preview.querySelector('pre.hljs code');
        expect(code).toBeTruthy();
        const keywords = Array.from(code!.querySelectorAll('.hljs-keyword')).map(el => el.textContent);
        expect(keywords).toContain('fn');
        expect(code!.querySelector('.hljs-string')?.textContent).toBe('"Hello"');
    });

    test('js alias resolves to javascript highlighting', async () => {
        const markdown = '```js\nconst x = 1;\n```';
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const code = preview.querySelector('pre.hljs code');
        expect(code).toBeTruthy();
        const keywords = Array.from(code!.querySelectorAll('.hljs-keyword')).map(el => el.textContent);
        expect(keywords).toContain('const');
        expect(code!.querySelector('.hljs-number')?.textContent).toBe('1');
    });

    test('py alias resolves to python highlighting', async () => {
        const markdown = '```py\ndef hello():\n    pass\n```';
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const code = preview.querySelector('pre.hljs code');
        expect(code).toBeTruthy();
        const keywords = Array.from(code!.querySelectorAll('.hljs-keyword')).map(el => el.textContent);
        expect(keywords).toEqual(expect.arrayContaining(['def', 'pass']));
    });

    test.each([true, false])('unknown language renders without syntax token classes (showLineNumbers=%s)', async showLineNumbers => {
        const markdown = '```unknownlang9999\nconst x = 1;\n```';
        await window.renderMarkdown(markdown, { showLineNumbers });
        const preview = document.getElementById('markdown-preview')!;
        const code = preview.querySelector('pre.hljs code');
        expect(code).toBeTruthy();
        expect(code!.textContent).toContain('const x = 1;');
        expect(code!.querySelector('[class*="hljs-"]')).toBeNull();
    });
});
