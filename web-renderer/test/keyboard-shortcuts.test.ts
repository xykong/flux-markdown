import { isAltOnly, isCommandOnly, isCommandOrControlOnly, isPlainTab, isUnmodifiedKey } from '../src/keyboard-shortcuts';
import { FollowFile } from '../src/follow-file';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { installSelectionCopy } from '../src/selection-copy';
import '../src/reading-state';
import '../src/index';

describe('keyboard shortcut modifier hygiene', () => {
    beforeEach(() => {
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        HTMLElement.prototype.scrollTo = jest.fn();
        document.elementFromPoint = jest.fn(() => null);
    });

    test('modifier predicates enforce exact modifier sets', () => {
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab' }))).toBe(true);
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true }))).toBe(true);
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true }))).toBe(false);
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true, shiftKey: true }))).toBe(false);
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab', metaKey: true }))).toBe(false);
        expect(isPlainTab(new KeyboardEvent('keydown', { key: 'Tab', altKey: true }))).toBe(false);

        expect(isCommandOnly(new KeyboardEvent('keydown', { key: '[', metaKey: true }))).toBe(true);
        expect(isCommandOnly(new KeyboardEvent('keydown', { key: '[', metaKey: true, shiftKey: true }))).toBe(false);
        expect(isCommandOnly(new KeyboardEvent('keydown', { key: '[', metaKey: true, ctrlKey: true }))).toBe(false);
        expect(isCommandOnly(new KeyboardEvent('keydown', { key: '[', metaKey: true, altKey: true }))).toBe(false);

        expect(isAltOnly(new KeyboardEvent('keydown', { key: 'c', altKey: true }))).toBe(true);
        expect(isAltOnly(new KeyboardEvent('keydown', { key: 'c', altKey: true, metaKey: true }))).toBe(false);
        expect(isAltOnly(new KeyboardEvent('keydown', { key: 'c', altKey: true, ctrlKey: true }))).toBe(false);

        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '0', metaKey: true }))).toBe(true);
        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '0', ctrlKey: true }))).toBe(true);
        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '0', metaKey: true, ctrlKey: true }))).toBe(false);
        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '0', metaKey: true, shiftKey: true }))).toBe(false);
        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '0', metaKey: true, altKey: true }))).toBe(false);
        expect(isCommandOrControlOnly(new KeyboardEvent('keydown', { key: '+', metaKey: true, shiftKey: true }), { allowShift: true })).toBe(true);

        expect(isUnmodifiedKey(new KeyboardEvent('keydown', { key: 'ArrowDown' }), ['ArrowDown'])).toBe(true);
        expect(isUnmodifiedKey(new KeyboardEvent('keydown', { key: 'ArrowDown', ctrlKey: true }), ['ArrowDown'])).toBe(false);
    });

    test('FollowFile ignores Ctrl+Tab and other modified Tab events while plain Tab still pauses', () => {
        window.scrollTo = jest.fn();
        const root = document.createElement('div');
        document.body.innerHTML = '';
        document.body.appendChild(root);
        const follow = new FollowFile(root);
        follow.set(true);

        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true, bubbles: true }));
        expect(follow.status().paused).toBe(false);

        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true, shiftKey: true, bubbles: true }));
        expect(follow.status().paused).toBe(false);

        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', metaKey: true, bubbles: true }));
        expect(follow.status().paused).toBe(false);

        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true }));
        expect(follow.status().paused).toBe(true);

        follow.dispose();
    });

    test('diagram-focus does not trap Ctrl+Tab or Ctrl+Shift+Tab', () => {
        HTMLElement.prototype.scrollTo = jest.fn();
        document.body.innerHTML = '<div id="markdown-preview"></div>';
        document.documentElement.dataset.context = 'app';
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        const drawing = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        viewport.appendChild(drawing);
        host.appendChild(viewport);
        document.getElementById('markdown-preview')!.appendChild(host);

        const controls = createDiagramZoomControls('mermaid-zoom', () => {});
        registerDiagramZoom(host, controls);

        expect(openDiagramFocus(host)).toBe(true);
        const dialog = document.getElementById('diagram-focus')!;
        const buttons = Array.from(dialog.querySelectorAll<HTMLElement>('button,summary,[tabindex="0"]'));
        buttons.forEach(b => { b.getClientRects = () => ([{ width: 20, height: 20 }] as unknown as DOMRectList); });
        buttons[buttons.length - 1].focus();

        const ctrlTab = new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(ctrlTab);
        expect(ctrlTab.defaultPrevented).toBe(false);

        const ctrlShiftTab = new KeyboardEvent('keydown', { key: 'Tab', ctrlKey: true, shiftKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(ctrlShiftTab);
        expect(ctrlShiftTab.defaultPrevented).toBe(false);

        const plainTab = new KeyboardEvent('keydown', { key: 'Tab', cancelable: true, bubbles: true });
        document.dispatchEvent(plainTab);
        expect(plainTab.defaultPrevented).toBe(true);
        expect(document.activeElement).toBe(buttons[0]);

        closeDiagramFocus();
    });

    test('reading-state ignores Cmd+Shift+[ and Cmd+Ctrl+[ while keeping Cmd+[ active', () => {
        document.documentElement.dataset.context = 'app';
        const shifted = new KeyboardEvent('keydown', { key: '[', metaKey: true, shiftKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(shifted);
        expect(shifted.defaultPrevented).toBe(false);

        const ctrlMeta = new KeyboardEvent('keydown', { key: ']', metaKey: true, ctrlKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(ctrlMeta);
        expect(ctrlMeta.defaultPrevented).toBe(false);

        const plainCmd = new KeyboardEvent('keydown', { key: '[', metaKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(plainCmd);
        expect(plainCmd.defaultPrevented).toBe(true);
    });

    test('selection-copy ignores Cmd+Option+C (Copy File Path) while keeping bare Option+C', async () => {
        document.body.innerHTML = '<div id="markdown-preview"><p>Hello world</p></div>';
        const root = document.getElementById('markdown-preview')!;
        const dispose = installSelectionCopy(root, 'gen-1', { context: 'quicklook', selectionCopy: true, showCopyButtons: true });
        const origRects = Object.getOwnPropertyDescriptor(Range.prototype, 'getClientRects');
        Object.defineProperty(Range.prototype, 'getClientRects', {
            configurable: true,
            value: () => [{ left: 10, right: 60, top: 10, bottom: 28, width: 50, height: 18 }]
        });
        try {
            const range = document.createRange();
            range.selectNodeContents(root.querySelector('p')!);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(range);
            document.dispatchEvent(new Event('selectionchange'));
            await new Promise(resolve => requestAnimationFrame(resolve));

            const toolbar = root.querySelector<HTMLElement>('.selection-copy-tools')!;
            toolbar.hidden = true;

            const cmdOptC = new KeyboardEvent('keydown', { key: 'c', altKey: true, metaKey: true, cancelable: true, bubbles: true });
            document.dispatchEvent(cmdOptC);
            expect(cmdOptC.defaultPrevented).toBe(false);
            expect(toolbar.hidden).toBe(true);

            const optC = new KeyboardEvent('keydown', { key: 'c', altKey: true, cancelable: true, bubbles: true });
            document.dispatchEvent(optC);
            expect(optC.defaultPrevented).toBe(true);
            expect(toolbar.hidden).toBe(false);
        } finally {
            dispose();
            if (origRects) Object.defineProperty(Range.prototype, 'getClientRects', origRects);
            else Reflect.deleteProperty(Range.prototype, 'getClientRects');
        }
    });

    test('renderer zoom/find keydown ignores Cmd+Shift+0, Cmd+Opt+=, and Cmd+Ctrl+0', () => {
        document.elementFromPoint = jest.fn(() => null);
        window.setZoomLevel(1.5);
        const cmdShiftZero = new KeyboardEvent('keydown', { key: '0', metaKey: true, shiftKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(cmdShiftZero);
        expect(cmdShiftZero.defaultPrevented).toBe(false);

        const cmdCtrlZero = new KeyboardEvent('keydown', { key: '0', metaKey: true, ctrlKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(cmdCtrlZero);
        expect(cmdCtrlZero.defaultPrevented).toBe(false);

        const cmdOptPlus = new KeyboardEvent('keydown', { key: '=', metaKey: true, altKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(cmdOptPlus);
        expect(cmdOptPlus.defaultPrevented).toBe(false);

        const plainCmdZero = new KeyboardEvent('keydown', { key: '0', metaKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(plainCmdZero);
        expect(plainCmdZero.defaultPrevented).toBe(true);
    });
});
