/**
 * Compatibility polyfills for older supported WebKit versions (Safari 14 / macOS 11+):
 * - Object.hasOwn (Safari 15.4+)
 * - structuredClone (Safari 15.4+, required by Vega-Lite and Mermaid pie diagrams at module init)
 */
function fallbackStructuredClone<T>(value: T, seen = new WeakMap<object, unknown>()): T {
    if (value === null || typeof value !== 'object') return value;
    if (seen.has(value as object)) return seen.get(value as object) as T;

    if (value instanceof Date) return new Date(value.getTime()) as unknown as T;
    if (value instanceof RegExp) return new RegExp(value.source, value.flags) as unknown as T;
    if (value instanceof ArrayBuffer) return value.slice(0) as unknown as T;
    if (ArrayBuffer.isView(value)) {
        const view = value as ArrayBufferView;
        const copyBuffer = new Uint8Array(view.buffer, view.byteOffset, view.byteLength).slice().buffer;
        const Ctor = value.constructor as new (buf: ArrayBuffer) => T;
        return new Ctor(copyBuffer);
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
        const result: unknown[] = [];
        seen.set(value, result);
        for (let i = 0; i < value.length; i++) {
            if (i in value) result[i] = fallbackStructuredClone(value[i], seen);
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
}
ensureMathCompatibility();
