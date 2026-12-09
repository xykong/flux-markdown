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
 * Multi-level anchor matching with an O(1) getElementById fast path before
 * scanning `[id]` nodes (avoids scanning thousands of MathJax SVG ids on exact hits).
 */
export function findElementByAnchor(anchorId: string): HTMLElement | null {
    const exactMatch = document.getElementById(anchorId);
    if (exactMatch) return exactMatch;

    const allElementsWithId = Array.from(document.querySelectorAll<HTMLElement>('[id]'));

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
