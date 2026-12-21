// Disposable bundle missing double-struck glyphs. Capture the bridge seam only:
// no report is opened/sent and no native recovery is executed by this probe.
const assert = (ok, message) => { if (!ok) throw new Error(message); };
for (let i = 0; i < 150 && typeof window.renderMarkdown !== 'function'; i++) {
    await new Promise(resolve => setTimeout(resolve, 20));
}
const raw = '$\\mathbb{abcdefghijklmnopqrstuvwxyz}$';
const root = document.getElementById('markdown-preview');
const messages = window.__issue64FeedbackMessages = [];
let barrier = null;
messages.push = (...items) => {
    for (const item of items) {
        if (item.action === 'barrier') { const done = barrier; barrier = null; done?.(); }
        else Array.prototype.push.call(messages, item);
    }
    return messages.length;
};
const settle = () => new Promise(resolve => {
    barrier = resolve;
    window.webkit.messageHandlers.errorFeedback.postMessage({action:'barrier',kind:'math',generation:'probe',id:'probe',reason:'moduleUnavailable'});
});
const cases = [];
const inspectLabels = {
    en: 'Feedback',
    'zh-Hans': '反馈',
    de: 'Feedback',
    fr: 'Signaler',
    es: 'Informar',
    ar: 'ملاحظات',
};
const allowedKeys = new Set(['action', 'generation', 'id', 'kind', 'reason', 'lineStart', 'lineEnd']);

for (const context of ['app', 'quicklook', 'finder']) {
    for (const uiLanguage of ['en', 'zh-Hans', 'de', 'fr', 'es', 'ar']) {
        const generation = `resource-fault-${context}-${uiLanguage}`;
        window.webkit.messageHandlers.trace.postMessage(generation);
        window.setFeedbackGeneration(generation);
        await window.renderMarkdown('# Before\n\n' + raw + '\n\n# After', {context, uiLanguage, showCopyButtons:true});
        window.webkit.messageHandlers.trace.postMessage(generation + ':rendered');
        assert(root.querySelectorAll('.math-error').length === 1, 'Missing glyph was not marked as an error');
        assert(root.textContent.includes(raw), 'Original formula source was not preserved');
        assert(root.textContent.includes('After'), 'Following document content lost');
        assert(!document.querySelector('[data-math-measurement]'), 'Measurement root leaked');

        const controls = root.querySelector('.error-feedback-controls');
        assert(controls, 'Contextual feedback missing');
        const inspectButton = controls.querySelector('[data-feedback-action="inspect"]');
        assert(inspectButton && inspectButton.textContent.includes(inspectLabels[uiLanguage]),
            `Wrong localized inspect trigger for ${uiLanguage}: ${inspectButton?.textContent}`);
        assert(inspectButton.getAttribute('aria-haspopup') === 'dialog', 'Inspect trigger missing aria-haspopup=dialog');
        window.webkit.messageHandlers.trace.postMessage(generation + ':controls');

        await settle();
        const beforeInspect = messages.length;
        inspectButton.click();
        await settle();
        assert(messages.length === beforeInspect + 1 && messages[beforeInspect].action === 'inspect',
            'Missing inspect bridge message');
        window.webkit.messageHandlers.trace.postMessage(generation + ':actions');

        const incident = messages.filter(message => message.generation === generation);
        assert(incident.some(message => message.action === 'record'), 'Incident was not captured');
        assert(incident.some(message => message.action === 'inspect'), 'Inspect action was not captured');
        assert(new Set(incident.map(message => message.id)).size === 1, 'Feedback lost incident identity');
        for (const message of incident) {
            for (const key of Object.keys(message)) {
                assert(allowedKeys.has(key), `Unexpected diagnostic data key: ${key}`);
            }
            assert(message.kind === 'math' && message.reason === 'moduleUnavailable', 'Wrong resource incident classification');
            if ('lineStart' in message || 'lineEnd' in message) {
                assert(Number.isInteger(message.lineStart) && message.lineStart > 0, `Invalid lineStart: ${message.lineStart}`);
                assert(Number.isInteger(message.lineEnd) && message.lineEnd >= message.lineStart, `Invalid lineEnd: ${message.lineEnd}`);
            }
        }

        let rejected = false;
        try { await window.waitForExportReady(); } catch { rejected = true; }
        assert(rejected, 'Broken mathematics allowed export');

        window.setFeedbackGeneration(generation + '-recovered');
        await window.renderMarkdown('$x^2+y^2=z^2$', {context, uiLanguage});
        await window.waitForExportReady();
        assert(!root.querySelector('.math-error,.error-feedback-controls') && root.querySelector('mjx-container svg path'), 'Valid document failed to recover');

        await settle();
        const beforeStale = messages.filter(message => message.action === 'inspect').length;
        inspectButton.click();
        await settle();
        assert(messages.filter(message => message.action === 'inspect').length === beforeStale, 'Detached feedback triggered a stale incident');
        cases.push({context, uiLanguage, sourcePreserved:true, exportRejected:true, recovered:true, feedbackSeamValidated:true});
    }
}
return {cases, privateContentExcluded:true, staleFeedbackRejected:true, actualNativeRecoveryOrReporting:false};
