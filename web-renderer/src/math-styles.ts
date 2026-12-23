/**
 * Shared management for the renderer-owned MathJax stylesheet in `document.head` (W18-17).
 * Never queries `document.getElementById('flux-math-styles')` across the full document,
 * so an authored `<div id="flux-math-styles">` inside `#markdown-preview` can never receive
 * stylesheet CSS as visible prose or prevent the real stylesheet from mounting in `<head>`.
 */

let ownedMathStyleEl: HTMLStyleElement | null = null;

function findHeadMathStyle(): HTMLStyleElement | null {
    if (ownedMathStyleEl && ownedMathStyleEl.isConnected && ownedMathStyleEl.parentNode === document.head) {
        return ownedMathStyleEl;
    }
    const head = document.head;
    if (!head) return null;
    for (const child of Array.from(head.children)) {
        if (child instanceof HTMLStyleElement && child.id === 'flux-math-styles') {
            ownedMathStyleEl = child;
            return child;
        }
    }
    return null;
}

export function ensureMathStylesheet(css: string, overwrite = true): void {
    if (!css || typeof document === 'undefined' || !document.head) return;
    let style = findHeadMathStyle();
    if (!style) {
        style = document.createElement('style');
        style.id = 'flux-math-styles';
        document.head.appendChild(style);
        ownedMathStyleEl = style;
    }
    if (overwrite || !style.textContent) {
        style.textContent = css;
    }
}

export function clearMathStylesheet(): void {
    if (typeof document === 'undefined') return;
    const style = findHeadMathStyle();
    if (style) {
        style.remove();
    }
    if (ownedMathStyleEl && !ownedMathStyleEl.isConnected) {
        ownedMathStyleEl = null;
    }
}
