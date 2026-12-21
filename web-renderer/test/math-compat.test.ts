import { ensureMathCompatibility, fallbackStructuredClone } from '../src/math-compat';

test('provides own-property semantics with Safari 14 API availability', () => {
    const descriptor = Object.getOwnPropertyDescriptor(Object, 'hasOwn');
    try {
        Reflect.deleteProperty(Object, 'hasOwn');
        ensureMathCompatibility();
        const hasOwn = (Object as ObjectConstructor & { hasOwn: (object: object, key: PropertyKey) => boolean }).hasOwn;
        const object = Object.create({ inherited: true });
        object.own = true;
        expect(hasOwn(object, 'own')).toBe(true);
        expect(hasOwn(object, 'inherited')).toBe(false);
        expect(hasOwn(Object.create(null), 'constructor')).toBe(false);
        const symbol = Symbol();
        object[symbol] = true;
        expect(hasOwn(object, symbol)).toBe(true);
        expect(Object.keys(Object)).not.toContain('hasOwn');
        ensureMathCompatibility();
        expect((Object as typeof Object & { hasOwn: unknown }).hasOwn).toBe(hasOwn);
    } finally {
        if (descriptor) Object.defineProperty(Object, 'hasOwn', descriptor);
        else Reflect.deleteProperty(Object, 'hasOwn');
    }
});

test('R25: fallbackStructuredClone preserves sparse array length, shared special object identity, and shared ArrayBuffer views', () => {
    const sparse = new Array<number>(4);
    sparse[0] = 42;
    const clonedSparse = fallbackStructuredClone(sparse);
    expect(clonedSparse).toHaveLength(4);
    expect(clonedSparse[0]).toBe(42);
    expect(1 in clonedSparse).toBe(false);
    expect(3 in clonedSparse).toBe(false);

    const sharedDate = new Date('2026-12-22T00:00:00Z');
    const sharedRegex = /flux-[0-9]+/gi;
    const pair = { a: sharedDate, b: sharedDate, r1: sharedRegex, r2: sharedRegex };
    const clonedPair = fallbackStructuredClone(pair);
    expect(clonedPair.a).not.toBe(sharedDate);
    expect(clonedPair.a).toBe(clonedPair.b);
    expect(clonedPair.a.getTime()).toBe(sharedDate.getTime());
    expect(clonedPair.r1).not.toBe(sharedRegex);
    expect(clonedPair.r1).toBe(clonedPair.r2);
    expect(clonedPair.r1.source).toBe(sharedRegex.source);
    expect(clonedPair.r1.flags).toBe(sharedRegex.flags);

    const sharedBuffer = new ArrayBuffer(8);
    const viewA = new Uint8Array(sharedBuffer, 0, 4);
    const viewB = new Uint8Array(sharedBuffer, 4, 4);
    viewA.set([1, 2, 3, 4]);
    viewB.set([5, 6, 7, 8]);
    const clonedViews = fallbackStructuredClone({ viewA, viewB, sameA: viewA });
    expect(clonedViews.viewA).toBe(clonedViews.sameA);
    expect(clonedViews.viewA.buffer).toBe(clonedViews.viewB.buffer);
    expect(clonedViews.viewA.buffer).not.toBe(sharedBuffer);
    expect(Array.from(clonedViews.viewA)).toEqual([1, 2, 3, 4]);
    expect(Array.from(clonedViews.viewB)).toEqual([5, 6, 7, 8]);
});
