/**
 * Compatibility polyfills for older supported WebKit versions (Safari 14 / macOS 11+):
 * - Object.hasOwn (Safari 15.4+)
 * - structuredClone (Safari 15.4+, required by Vega-Lite and Mermaid pie diagrams at module init)
 * - Array.prototype.at / String.prototype.at / TypedArray.prototype.at (Safari 15.4+, required by Mermaid classDiagram namespaces)
 */
export function fallbackStructuredClone<T>(value: T, seen = new WeakMap<object, unknown>()): T {
    if (value === null || typeof value !== 'object') return value;
    if (seen.has(value as object)) return seen.get(value as object) as T;

    if (value instanceof Date) {
        const cloned = new Date(value.getTime());
        seen.set(value, cloned);
        return cloned as unknown as T;
    }
    if (value instanceof RegExp) {
        // Native structuredClone resets lastIndex to 0 on cloned RegExp instances (W28).
        const cloned = new RegExp(value.source, value.flags);
        seen.set(value, cloned);
        return cloned as unknown as T;
    }
    if (value instanceof ArrayBuffer) {
        const cloned = value.slice(0);
        seen.set(value, cloned);
        return cloned as unknown as T;
    }
    if (ArrayBuffer.isView(value)) {
        const view = value as ArrayBufferView;
        const clonedBuffer = fallbackStructuredClone(view.buffer, seen);
        let clonedView: ArrayBufferView;
        if (view instanceof DataView) {
            clonedView = new DataView(clonedBuffer, view.byteOffset, view.byteLength);
        } else {
            const TypedCtor = value.constructor as new (buf: ArrayBufferLike, byteOffset: number, length: number) => ArrayBufferView;
            const elemBytes = (value as unknown as { BYTES_PER_ELEMENT?: number }).BYTES_PER_ELEMENT || 1;
            clonedView = new TypedCtor(clonedBuffer, view.byteOffset, view.byteLength / elemBytes);
        }
        seen.set(value as object, clonedView);
        return clonedView as unknown as T;
    }
    if (value instanceof Map) {
        const result = new Map<unknown, unknown>();
        seen.set(value, result);
        value.forEach((v, k) => result.set(fallbackStructuredClone(k, seen), fallbackStructuredClone(v, seen)));
        return result as unknown as T;
    }
    if (value instanceof Set) {
        const result = new Set<unknown>();
        seen.set(value, result);
        value.forEach(v => result.add(fallbackStructuredClone(v, seen)));
        return result as unknown as T;
    }
    if (Array.isArray(value)) {
        // Preserve sparse array length, holes, and own enumerable string properties (W28).
        const result: unknown[] = new Array(value.length);
        seen.set(value, result);
        for (const key of Object.keys(value)) {
            (result as unknown as Record<string, unknown>)[key] = fallbackStructuredClone(
                (value as unknown as Record<string, unknown>)[key],
                seen
            );
        }
        return result as unknown as T;
    }
    const result: Record<string, unknown> = {};
    seen.set(value as object, result);
    for (const key of Object.keys(value as Record<string, unknown>)) {
        result[key] = fallbackStructuredClone((value as Record<string, unknown>)[key], seen);
    }
    return result as T;
}

export function ensureMathCompatibility(): void {
    const constructor = Object as ObjectConstructor & { hasOwn?: (object: object, key: PropertyKey) => boolean };
    if (!constructor.hasOwn) {
        Object.defineProperty(constructor, 'hasOwn', {
            configurable: true, writable: true,
            value: (object: object, key: PropertyKey): boolean => Object.prototype.hasOwnProperty.call(object, key),
        });
    }
    const g = globalThis as typeof globalThis & { structuredClone?: <T>(value: T) => T };
    if (typeof g.structuredClone !== 'function') {
        Object.defineProperty(g, 'structuredClone', {
            configurable: true,
            writable: true,
            value: <T>(value: T): T => fallbackStructuredClone(value),
        });
    }
    const atPolyfill = function (this: { length: number; [index: number]: unknown }, n: number): unknown {
        const len = this.length >>> 0;
        const intIndex = Math.trunc(n) || 0;
        const k = intIndex >= 0 ? intIndex : len + intIndex;
        if (k < 0 || k >= len) return undefined;
        return this[k];
    };
    const typedArrayProto = Object.getPrototypeOf(Uint8Array.prototype) as { at?: (index: number) => unknown } | null;
    const targets: Array<{ at?: (index: number) => unknown } | null> = [
        Array.prototype as { at?: (index: number) => unknown },
        String.prototype as unknown as { at?: (index: number) => unknown },
        typedArrayProto,
    ];
    for (const proto of targets) {
        if (proto && typeof proto.at !== 'function') {
            Object.defineProperty(proto, 'at', {
                configurable: true,
                writable: true,
                value: atPolyfill,
            });
        }
    }
}
ensureMathCompatibility();
