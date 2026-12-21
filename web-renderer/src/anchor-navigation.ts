function compressMultipleHyphens(text: string): string {
    return text.replace(/-+/g, '-');
}

function unifyUnderscoreAndHyphen(text: string): string {
    return text.replace(/[_-]/g, '~');
}

function stripHyphens(text: string): string {
    return text.toLowerCase().replace(/-/g, '');
}

function stripHyphensAndUnderscores(text: string): string {
    return text.toLowerCase().replace(/[-_]/g, '');
}

/**
 * Preview-scoped multi-level anchor matching.
 * Restricts lookups to `#markdown-preview` when present so ordinary document headings
 * (such as "Search Container" or "Reading Controls") never collide with application chrome IDs.
 */
export function findElementByAnchor(anchorId: string): HTMLElement | null {
    if (!anchorId) return null;
    const previewRoot = document.getElementById('markdown-preview');
    const scope: ParentNode = previewRoot ?? document;

    // Fast path: check exact ID inside preview scope first (excluding previewRoot itself).
    const exactMatch = document.getElementById(anchorId);
    if (exactMatch && (!previewRoot || (exactMatch !== previewRoot && previewRoot.contains(exactMatch)))) {
        return exactMatch;
    }

    const allElementsWithId = Array.from(scope.querySelectorAll<HTMLElement>('[id]'));

    // Exact match within preview (handles duplicate IDs where an earlier chrome node stole getElementById).
    for (const element of allElementsWithId) {
        if (element.getAttribute('id') === anchorId) return element;
    }

    const level2Target = compressMultipleHyphens(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && compressMultipleHyphens(id) === level2Target) return element;
    }

    const level3Target = unifyUnderscoreAndHyphen(compressMultipleHyphens(anchorId));
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && unifyUnderscoreAndHyphen(compressMultipleHyphens(id)) === level3Target) return element;
    }

    // Level 4: strip all hyphens (handles anchors omitting hyphens at CJK/ASCII boundaries)
    const level4Target = stripHyphens(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && stripHyphens(id) === level4Target) return element;
    }

    // Level 5: strip all hyphens and underscores
    const level5Target = stripHyphensAndUnderscores(anchorId);
    for (const element of allElementsWithId) {
        const id = element.getAttribute('id');
        if (id && stripHyphensAndUnderscores(id) === level5Target) return element;
    }

    return null;
}
