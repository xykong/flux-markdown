jest.mock('mermaid', () => ({
  initialize: jest.fn(),
  render: jest.fn().mockResolvedValue({ svg: '<svg>mocked</svg>' }),
}));

import '../src/index';

describe('wheel event handling', () => {
  beforeEach(() => {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
  });

  test('normal wheel event (ctrlKey=false) is NOT intercepted', () => {
    const event = new WheelEvent('wheel', { ctrlKey: false, deltaY: 100, cancelable: true, bubbles: true });
    const preventDefaultSpy = jest.spyOn(event, 'preventDefault');

    document.dispatchEvent(event);

    expect(preventDefaultSpy).not.toHaveBeenCalled();
  });

  test('ctrlKey+wheel is not intercepted by the renderer', () => {
    const scrollBySpy = jest.spyOn(window, 'scrollBy').mockImplementation(() => {});
    const event = new WheelEvent('wheel', {
      ctrlKey: true,
      deltaX: 12,
      deltaY: 100,
      cancelable: true,
      bubbles: true,
    });
    const preventDefaultSpy = jest.spyOn(event, 'preventDefault');

    document.dispatchEvent(event);

    expect(preventDefaultSpy).not.toHaveBeenCalled();
    expect(scrollBySpy).not.toHaveBeenCalled();
    scrollBySpy.mockRestore();
  });

  test('ctrlKey+wheel never enters a synchronous Swift zoom bridge', () => {
    const pinchZoomSpy = jest.fn();
    (window as any).webkit = { messageHandlers: { pinchZoom: { postMessage: pinchZoomSpy } } };

    const event = new WheelEvent('wheel', { ctrlKey: true, deltaY: -100, cancelable: true, bubbles: true });
    document.dispatchEvent(event);

    expect(pinchZoomSpy).not.toHaveBeenCalled();

    delete (window as any).webkit;
  });

  test('Quick Look Follow registers passive wheel listener that pauses active Follow without cancelling wheel/ctrl-wheel and detaches on render replacement (W14-20, WR-09)', async () => {
    const addSpy = jest.spyOn(window, 'addEventListener');
    const removeSpy = jest.spyOn(window, 'removeEventListener');
    const pinchZoomSpy = jest.fn();
    const followPauseSpy = jest.fn();
    (window as any).webkit = {
      messageHandlers: {
        pinchZoom: { postMessage: pinchZoomSpy },
        followPause: { postMessage: followPauseSpy },
      },
    };
    try {
      await window.renderMarkdown('# Log\n\nline 1\n\nline 2', {
        context: 'quicklook',
        followFile: true,
        documentGeneration: 'gen-wheel-follow',
      });
      const wheelAdds = addSpy.mock.calls.filter(c => c[0] === 'wheel');
      expect(wheelAdds.length).toBeGreaterThanOrEqual(1);
      for (const call of wheelAdds) {
        expect(call[2]).toEqual(expect.objectContaining({ passive: true }));
      }
      const registeredListener = wheelAdds[wheelAdds.length - 1][1];

      // Explicitly activate Follow and verify normal wheel transitions paused false -> true without preventDefault.
      window.setQuickLookFollow(true);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: false });
      const normalWheel = new WheelEvent('wheel', { ctrlKey: false, deltaY: -40, cancelable: true, bubbles: true });
      window.dispatchEvent(normalWheel);
      expect(normalWheel.defaultPrevented).toBe(false);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: true });

      // Reactivate Follow and verify Ctrl+wheel transitions paused false -> true without preventDefault or pinchZoom.
      window.setQuickLookFollow(true);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: false });
      const ctrlWheel = new WheelEvent('wheel', { ctrlKey: true, deltaY: -40, cancelable: true, bubbles: true });
      window.dispatchEvent(ctrlWheel);
      expect(ctrlWheel.defaultPrevented).toBe(false);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: true });
      expect(pinchZoomSpy).not.toHaveBeenCalled();

      // Render replacement with followFile: false removes the registered wheel listener.
      const beforeRemoves = removeSpy.mock.calls.filter(c => c[0] === 'wheel' && c[1] === registeredListener).length;
      await window.renderMarkdown('# Normal doc', { context: 'quicklook', followFile: false });
      const afterRemoves = removeSpy.mock.calls.filter(c => c[0] === 'wheel' && c[1] === registeredListener).length;
      expect(afterRemoves).toBeGreaterThan(beforeRemoves);
    } finally {
      addSpy.mockRestore();
      removeSpy.mockRestore();
      delete (window as any).webkit;
    }
  });

  test('resetDocumentSurface detaches active Quick Look Follow wheel listener directly (WR-09)', async () => {
    const addSpy = jest.spyOn(window, 'addEventListener');
    const removeSpy = jest.spyOn(window, 'removeEventListener');
    try {
      await window.renderMarkdown('# Log\n\nline 1', {
        context: 'quicklook',
        followFile: true,
        documentGeneration: 'gen-wheel-reset',
      });
      const wheelAdds = addSpy.mock.calls.filter(c => c[0] === 'wheel');
      expect(wheelAdds.length).toBeGreaterThanOrEqual(1);
      const registeredListener = wheelAdds[wheelAdds.length - 1][1];

      window.setQuickLookFollow(true);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: false });

      window.resetDocumentSurface();
      const matchingRemoves = removeSpy.mock.calls.filter(c => c[0] === 'wheel' && c[1] === registeredListener);
      expect(matchingRemoves.length).toBeGreaterThanOrEqual(1);
      expect(window.quickLookFollowStatus()).toMatchObject({ active: false, paused: false });
    } finally {
      addSpy.mockRestore();
      removeSpy.mockRestore();
    }
  });

});
