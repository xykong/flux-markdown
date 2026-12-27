/** Source is kept out of rendered HTML and diagnostic payloads. */
const sourceByElement = new WeakMap<Element, string>();
const nestedSourceByElement = new WeakMap<Element, string>();
const sourceRangeByElement = new WeakMap<Element, { firstLine: number; lastLine: number }>();
export function rememberMathSource(
    element: Element,
    source: string,
    lineRange?: { firstLine: number; lastLine: number },
    nestedSource?: string
): void {
    sourceByElement.set(element, source);
    if (nestedSource !== undefined) {
        nestedSourceByElement.set(element, nestedSource);
    } else {
        nestedSourceByElement.delete(element);
    }
    if (
        lineRange &&
        Number.isInteger(lineRange.firstLine) &&
        lineRange.firstLine > 0 &&
        Number.isInteger(lineRange.lastLine) &&
        lineRange.lastLine >= lineRange.firstLine
    ) {
        sourceRangeByElement.set(element, { firstLine: lineRange.firstLine, lastLine: lineRange.lastLine });
    }
}
export function originalMathSource(element: Element): string | undefined {
    return sourceByElement.get(element);
}
export function originalNestedMathSource(element: Element): string | undefined {
    return nestedSourceByElement.get(element);
}
export function originalMathSourceRange(element: Element): { firstLine: number; lastLine: number } | undefined {
    return sourceRangeByElement.get(element);
}

/** Index a whole document once; ambiguous IDs must never acquire trusted source. */
export function uniqueMathTargets(root: ParentNode, ids: Iterable<string>): Map<string, Element | null> {
    const requested = new Set(ids);
    const targets = new Map<string, Element | null>();
    if (!requested.size) return targets;
    for (const node of root.querySelectorAll('[data-math-id]')) {
        const id = node.getAttribute('data-math-id')!;
        if (requested.has(id)) targets.set(id, targets.has(id) ? null : node);
    }
    for (const id of requested) if (!targets.has(id)) targets.set(id, null);
    return targets;
}
