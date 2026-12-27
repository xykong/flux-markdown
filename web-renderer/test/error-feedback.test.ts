import { installErrorFeedback, setFeedbackGeneration } from '../src/error-feedback';

let testGenSeq = 0;
const nextTestGeneration = (prefix: string) => `${prefix}-${++testGenSeq}`;
const activeStops: Array<() => void> = [];
const trackInstall = (root: HTMLElement) => {
    const stop = installErrorFeedback(root);
    activeStops.push(stop);
    return stop;
};

afterEach(() => {
    while (activeStops.length > 0) {
        activeStops.pop()!();
    }
    document.body.innerHTML = '';
    window.__fluxLang = 'en';
});

describe('contextual error feedback', () => {
    const postMessage = jest.fn();
    let currentGen = '';
    beforeEach(() => {
        document.body.innerHTML = '';
        window.webkit = { messageHandlers: { logger: { postMessage: jest.fn() }, linkClicked: { postMessage: jest.fn() }, errorFeedback: { postMessage } } };
        window.__fluxLang = 'en'; postMessage.mockClear();
        currentGen = nextTestGeneration('generation-a');
        setFeedbackGeneration(currentGen);
    });
    it('records only fixed metadata and reports in one click without source text or compulsory editor', async () => {
        trackInstall(document.body);
        document.body.innerHTML = '<div class="mermaid-error">secret /Users/private diagram</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        const reportBtn = document.querySelector<HTMLButtonElement>('button[data-feedback-action="report"]')!;
        expect(reportBtn).not.toBeNull();
        expect(reportBtn.getAttribute('aria-description')).toContain('GitHub Issues');
        reportBtn.click();
        expect(postMessage.mock.calls.map(call => call[0].action)).toEqual(['record', 'report']);
        expect(JSON.stringify(postMessage.mock.calls)).not.toContain('secret');
        expect(postMessage.mock.calls[1][0].generation).toBe(currentGen);
    });
    it('deduplicates repeated records for the same incident within one generation', async () => {
        trackInstall(document.body);
        document.body.innerHTML = '<div class="mermaid-error">diagram A</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        document.body.innerHTML = '<div class="mermaid-error">diagram B</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        const records = postMessage.mock.calls.map(call => call[0]).filter(ev => ev.action === 'record');
        expect(records).toHaveLength(1);
        expect(records[0].generation).toBe(currentGen);
    });
    it('does not reuse old error controls after a document changes', async () => {
        trackInstall(document.body);
        document.body.innerHTML = '<div class="graphviz-error">invalid</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        const old = document.querySelector<HTMLButtonElement>('button[data-feedback-action="inspect"]')!;
        setFeedbackGeneration(nextTestGeneration('generation-b')); old.click();
        expect(postMessage.mock.calls.filter(call => call[0].action === 'inspect')).toHaveLength(0);
    });
    it('uses native inspection for optional diagnostics and avoids duplicate controls', async () => {
        trackInstall(document.body);
        document.body.innerHTML = '<div class="typst-error">bad source</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        document.querySelector('.typst-error')!.appendChild(document.createTextNode('more'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(document.querySelectorAll('[data-feedback-action="inspect"]')).toHaveLength(1);
        document.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]')!.click();
        expect(postMessage.mock.calls[postMessage.mock.calls.length - 1]?.[0].action).toBe('inspect');
    });
    it('localizes the feedback controls in Arabic', async () => {
        window.__fluxLang = 'ar';
        trackInstall(document.body);
        document.body.innerHTML = '<div class="mermaid-error">خطأ</div>';
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(document.querySelector<HTMLButtonElement>('[data-feedback-action="report"]')?.textContent).toBe('! ملاحظات');
        expect(document.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]')?.textContent).toBe('مراجعة…');
        expect(document.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('فتح في المحرر');
    });
});

describe('error surface coverage', () => {
    const classes = ['render-error', 'source-render-error', 'mermaid-error', 'typst-error', 'graphviz-error', 'vega-error', 'katex-error', 'search-error'];
    it.each(classes)('provides feedback for %s', async className => {
        document.body.innerHTML = `<div class="${className}">fixture</div>`;
        setFeedbackGeneration(nextTestGeneration('coverage'));
        trackInstall(document.body);
        expect(document.querySelector('[data-feedback-action="inspect"]')).not.toBeNull();
    });
    it('restores controls after input validation replaces the error message', async () => {
        document.body.innerHTML = '<div class="search-error">first invalid expression</div>';
        setFeedbackGeneration(nextTestGeneration('search-test'));
        trackInstall(document.body);
        document.querySelector('.search-error')!.textContent = 'second invalid expression';
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(document.querySelectorAll('[data-feedback-action="inspect"]')).toHaveLength(1);
    });
    it('removes image failure controls after the image loads successfully', async () => {
        document.body.innerHTML = '<img class="image-load-failed">';
        setFeedbackGeneration(nextTestGeneration('image-test'));
        trackInstall(document.body);
        expect(document.querySelector('[data-feedback-action="inspect"]')).not.toBeNull();
        document.querySelector('img')!.className = '';
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(document.querySelector('[data-feedback-action="inspect"]')).toBeNull();
    });
    it.each([
        ['en','image resource','Open in Editor'],
        ['zh-Hans','图片资源','在编辑器中打开'],
        ['de','Bildressource','Im Editor öffnen'],
        ['fr','image non prise','Ouvrir dans l’éditeur'],
        ['es','imagen que','Abrir en el editor'],
        ['ar','صورة','فتح في المحرر'],
    ])('explains unsupported mathematical images without diagnostics containing source (%s)', (language, hint, recovery) => {
        const postMessage=jest.fn();
        window.webkit={messageHandlers:{logger:{postMessage:jest.fn()},linkClicked:{postMessage:jest.fn()},errorFeedback:{postMessage}}};
        setFeedbackGeneration(nextTestGeneration('unsupported-image-'+language));
        window.__fluxLang=language;
        document.documentElement.setAttribute('data-context','app');
        document.body.innerHTML='<span class="math-error math-resource-unsupported">SENSITIVE-MATH</span>';
        trackInstall(document.body);
        const controls=document.querySelector('.error-feedback-controls')!;
        expect(controls.querySelector('.error-feedback-hint')?.textContent).toContain(hint);
        expect(controls.querySelector('[data-feedback-action="recover"]')?.textContent).toBe(recovery);
        expect(controls.querySelector('[data-feedback-action="report"]')).not.toBeNull();
        expect(controls.querySelector('[data-feedback-action="inspect"]')).not.toBeNull();
        expect(postMessage).toHaveBeenCalledWith(expect.objectContaining({kind:'math',reason:'resourceUnavailable',action:'record'}));
        expect(JSON.stringify(postMessage.mock.calls)).not.toContain('SENSITIVE-MATH');
    });

});

describe('Issue 73 useful mathematical diagnostics', () => {
    it.each([['syntax','mathSyntax'],['output','mathOutput'],['unresolved-reference','mathReference'],['input-limit','mathLimit']])('reports %s as a fixed code with line bounds, without formula contents', (code, reason) => {
        const postMessage = jest.fn();
        window.webkit = { messageHandlers: { logger: {postMessage: jest.fn()}, linkClicked: {postMessage: jest.fn()}, errorFeedback: { postMessage } } };
        setFeedbackGeneration(nextTestGeneration('issue73-'+code));
        document.body.innerHTML = `<span class="math-error" data-math-failure="${code}" data-math-first="2" data-math-last="4">private formula</span>`;
        trackInstall(document.body);
        expect(postMessage).toHaveBeenCalledWith(expect.objectContaining({action:'record', kind:'math', reason, lineStart:2, lineEnd:4}));
        document.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]')!.click();
        expect(postMessage).toHaveBeenLastCalledWith(expect.objectContaining({action:'inspect'}));
        expect(JSON.stringify(postMessage.mock.calls)).not.toContain('private formula');
    });
    it('does not send arbitrary classifications or oversized line ranges', () => {
        const postMessage = jest.fn();
        window.webkit = { messageHandlers: { logger: {postMessage: jest.fn()}, linkClicked: {postMessage: jest.fn()}, errorFeedback: { postMessage } } };
        setFeedbackGeneration(nextTestGeneration('issue73-invalid'));
        document.body.innerHTML = '<span class="math-error" data-math-failure="private" data-math-first="-1" data-math-last="99999999999">secret</span>';
        trackInstall(document.body);
        expect(postMessage.mock.calls[0][0]).toEqual(expect.objectContaining({reason:'operationFailed'}));
        expect(postMessage.mock.calls[0][0].lineStart).toBeUndefined();
    });
});

test('different failed formulas do not share a source incident', () => {
    const postMessage = jest.fn();
    window.webkit = {messageHandlers:{logger:{postMessage:jest.fn()},linkClicked:{postMessage:jest.fn()},errorFeedback:{postMessage}}};
    setFeedbackGeneration(nextTestGeneration('separate-formulas'));
    document.body.innerHTML = '<span class="math-error" data-math-failure="syntax">A</span><span class="math-error" data-math-failure="syntax">B</span>';
    trackInstall(document.body);
    const records = postMessage.mock.calls.map(call => call[0]).filter(event => event.action === 'record');
    expect(new Set(records.map(event => event.id)).size).toBe(2);
});

test('diagram failures retain independent source ranges without sending diagram text', () => {
    const postMessage = jest.fn();
    window.webkit = {messageHandlers:{logger:{postMessage:jest.fn()},linkClicked:{postMessage:jest.fn()},errorFeedback:{postMessage}}};
    setFeedbackGeneration(nextTestGeneration('diagram-samples'));
    document.body.innerHTML = '<div class="mermaid-error" data-source-line="3" data-source-line-end="7">secret diagram A</div><div class="mermaid-error" data-source-line="10" data-source-line-end="12">secret diagram B</div>';
    trackInstall(document.body);
    const records = postMessage.mock.calls.map(call => call[0]).filter(event => event.action === 'record');
    expect(records.map(event => [event.lineStart,event.lineEnd])).toEqual([[3,7],[10,12]]);
    expect(new Set(records.map(event => event.id)).size).toBe(2);
    expect(JSON.stringify(records)).not.toContain('secret diagram');
});

describe('compact inline recovery, direct report, and optional native review entry', () => {
    it('offers executable recovery, one-click direct report, and optional native review without inline panel', () => {
        const postMessage = jest.fn();
        window.webkit = {messageHandlers:{logger:{postMessage:jest.fn()},linkClicked:{postMessage:jest.fn()},errorFeedback:{postMessage}}};
        window.__fluxLang='zh'; setFeedbackGeneration(nextTestGeneration('compact-dialog'));
        document.documentElement.setAttribute('data-context','app');
        document.body.innerHTML='<div class="math-error">bad formula</div>';
        trackInstall(document.body);
        const recoverBtn=document.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        const reportBtn=document.querySelector<HTMLButtonElement>('[data-feedback-action="report"]')!;
        const inspectBtn=document.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]')!;
        expect(recoverBtn.textContent).toBe('在编辑器中打开');
        expect(reportBtn.textContent).toBe('! 反馈');
        expect(inspectBtn.textContent).toBe('检查…');
        expect(document.querySelector('.error-feedback-panel')).toBeNull();
        reportBtn.click();
        inspectBtn.click();
        recoverBtn.click();
        expect(postMessage.mock.calls.map(call=>call[0].action)).toEqual(['record','report','inspect','recover']);
    });
    it('unwraps recovered images and deduplicates nested mathematics', async () => {
        setFeedbackGeneration(nextTestGeneration('compact-cleanup'));
        document.body.innerHTML='<img class="image-load-failed"><div class="math-error"><span class="katex-error">bad</span></div>';
        trackInstall(document.body);
        expect(document.querySelectorAll('.error-feedback-trigger')).toHaveLength(2);
        document.querySelector('img')!.classList.remove('image-load-failed');
        await new Promise(resolve=>setTimeout(resolve,0));
        expect(document.querySelectorAll('.error-feedback-trigger')).toHaveLength(1);
        expect(document.querySelector('img')!.parentElement).toBe(document.body);
    });
});

test('offers a folder chooser for a failed app absolute image and keeps its path out of feedback', () => {
    const postMessage = jest.fn();
    window.webkit = {messageHandlers:{logger:{postMessage:jest.fn()},linkClicked:{postMessage:jest.fn()},errorFeedback:{postMessage}}};
    setFeedbackGeneration(nextTestGeneration('image-folder'));
    document.body.innerHTML = '<img class="image-load-failed" data-choose-image-folder="true" src="local-md:///private/example.png">';
    trackInstall(document.body);
    const recover = document.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
    expect(recover).not.toBeNull();
    recover!.click();
    expect(postMessage.mock.calls.map(call => call[0].action)).toEqual(['record', 'recover']);
    expect(JSON.stringify(postMessage.mock.calls)).not.toContain('example.png');
});
