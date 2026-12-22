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

  test('Quick Look Follow registers passive wheel listener that pauses Follow without cancelling wheel/ctrl-wheel and detaches on reset (W14-20)', async () => {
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

      const normalWheel = new WheelEvent('wheel', { ctrlKey: false, deltaY: -40, cancelable: true, bubbles: true });
      window.dispatchEvent(normalWheel);
      expect(normalWheel.defaultPrevented).toBe(false);

      const ctrlWheel = new WheelEvent('wheel', { ctrlKey: true, deltaY: -40, cancelable: true, bubbles: true });
      window.dispatchEvent(ctrlWheel);
      expect(ctrlWheel.defaultPrevented).toBe(false);
      expect(pinchZoomSpy).not.toHaveBeenCalled();

      const beforeRemoves = removeSpy.mock.calls.filter(c => c[0] === 'wheel').length;
      await window.renderMarkdown('# Normal doc', { context: 'quicklook', followFile: false });
      const afterRemoves = removeSpy.mock.calls.filter(c => c[0] === 'wheel').length;
      expect(afterRemoves).toBeGreaterThan(beforeRemoves);
    } finally {
      addSpy.mockRestore();
      removeSpy.mockRestore();
      delete (window as any).webkit;
    }
  });

});
