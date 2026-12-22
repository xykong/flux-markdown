jest.mock('mermaid', () => ({initialize: jest.fn(), render: jest.fn()}));
import '../src/index';
test('export readiness waits for pending images', async () => {
 document.body.innerHTML = '<div id="markdown-preview"><img src="test.png"></div>';
 const img = document.querySelector('img')!;
 let isComplete = false;
 let natWidth = 0;
 Object.defineProperty(img, 'complete', {get: () => isComplete, configurable: true});
 Object.defineProperty(img, 'naturalWidth', {get: () => natWidth, configurable: true});
 let done = false;
 const wait = (window as any).waitForExportReady(1000).then(() => {done = true;});
 await new Promise(resolve => setTimeout(resolve, 0));
 expect(done).toBe(false);
 isComplete = true;
 natWidth = 24;
 img.dispatchEvent(new Event('load'));
 await wait;
 expect(done).toBe(true);
});

test('resource timeout rejects and removes pending listeners', async () => {
 document.body.innerHTML = '<div id="markdown-preview"><img src="never.png"></div>';
 const img = document.querySelector('img')!;
 Object.defineProperty(img, 'complete', {value: false, configurable: true});

 const added = new Map<string, EventListenerOrEventListenerObject[]>();
 const removed = new Map<string, EventListenerOrEventListenerObject[]>();
 const addSpy = jest.spyOn(img, 'addEventListener').mockImplementation(function (this: HTMLImageElement, type: string, listener: EventListenerOrEventListenerObject | null, opts?: boolean | AddEventListenerOptions) {
  if (listener) {
   const arr = added.get(type) ?? [];
   arr.push(listener);
   added.set(type, arr);
  }
  return EventTarget.prototype.addEventListener.call(this, type, listener, opts);
 });
 const removeSpy = jest.spyOn(img, 'removeEventListener').mockImplementation(function (this: HTMLImageElement, type: string, listener: EventListenerOrEventListenerObject | null, opts?: boolean | EventListenerOptions) {
  if (listener) {
   const arr = removed.get(type) ?? [];
   arr.push(listener);
   removed.set(type, arr);
  }
  return EventTarget.prototype.removeEventListener.call(this, type, listener, opts);
 });
 try {
  await expect(window.waitForExportReady(5)).rejects.toThrow('timed out');
  // W13-20: Verify exact load and error callback identities were unregistered on timeout.
  expect((added.get('load') ?? []).length).toBeGreaterThan(0);
  expect((added.get('error') ?? []).length).toBeGreaterThan(0);
  for (const fn of added.get('load') ?? []) {
   expect(removed.get('load') ?? []).toContain(fn);
  }
  for (const fn of added.get('error') ?? []) {
   expect(removed.get('error') ?? []).toContain(fn);
  }
 } finally {
  addSpy.mockRestore();
  removeSpy.mockRestore();
 }

 // Subsequent export settles independently once the image completes.
 Object.defineProperty(img, 'complete', {value: true, configurable: true});
 Object.defineProperty(img, 'naturalWidth', {value: 16, configurable: true});
 await expect(window.waitForExportReady(100)).resolves.toBeUndefined();
});

test('failed images reject export', async () => {
 document.body.innerHTML = '<div id="markdown-preview"><img src="missing.png"></div>';
 const img = document.querySelector('img')!;
 Object.defineProperty(img, 'complete', { value: true, configurable: true });
 Object.defineProperty(img, 'naturalWidth', { value: 0, configurable: true });
 await expect(window.waitForExportReady()).rejects.toThrow('failed to load');
});
