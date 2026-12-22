import { shellElementById } from './reading-controls';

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

function elementAnchorKeys(element: HTMLElement): string[] {
    const keys: string[] = [];
    const id = element.getAttribute('id');
    if (id) keys.push(id);
    const slug = element.getAttribute('data-heading-slug');
    if (slug && slug !== id) keys.push(slug);
    return keys;
}

/**
 * Exact DOM `id` lookup scoped to `#markdown-preview` (never matching another element's
 * `data-heading-slug`). Used for internal reading-state restoration (W5-10).
 */
export function findElementByExactId(elementId: string): HTMLElement | null {
    if (!elementId) return null;
    const previewRoot = shellElementById('markdown-preview');
    const exactMatch = document.getElementById(elementId);
    if (exactMatch && (!previewRoot || (exactMatch !== previewRoot && previewRoot.contains(exactMatch)))) {
        return exactMatch;
    }
    const scope: ParentNode = previewRoot ?? document;
    for (const element of Array.from(scope.querySelectorAll<HTMLElement>('[id]'))) {
        if (element.getAttribute('id') === elementId) return element;
    }
    return null;
}

/**
 * Preview-scoped multi-level anchor matching.
 * Restricts lookups to `#markdown-preview` when present so ordinary document headings
 * (such as "Search Container" or "Reading Controls") never collide with application chrome IDs,
 * and resolves both safe DOM `id` values and original `data-heading-slug` values (e.g. `title`, `body`, `name`).
 */
export function findElementByAnchor(anchorId: string): HTMLElement | null {
    if (!anchorId) return null;
    const previewRoot = shellElementById('markdown-preview');
    const scope: ParentNode = previewRoot ?? document;

    const allElementsWithAnchor = Array.from(scope.querySelectorAll<HTMLElement>('[id], [data-heading-slug]'));

    // Level 1a: exact data-heading-slug match (preserves authored `#title` / `#heading-title` semantics).
    for (const element of allElementsWithAnchor) {
        if (element.getAttribute('data-heading-slug') === anchorId) return element;
    }

    // Level 1b: exact id match inside preview scope.
    const exactMatch = document.getElementById(anchorId);
    if (exactMatch && (!previewRoot || (exactMatch !== previewRoot && previewRoot.contains(exactMatch)))) {
        return exactMatch;
    }
    for (const element of allElementsWithAnchor) {
        if (element.getAttribute('id') === anchorId) return element;
    }

    const level2Target = compressMultipleHyphens(anchorId);
    for (const element of allElementsWithAnchor) {
        if (elementAnchorKeys(element).some(key => compressMultipleHyphens(key) === level2Target)) return element;
    }

    const level3Target = unifyUnderscoreAndHyphen(compressMultipleHyphens(anchorId));
    for (const element of allElementsWithAnchor) {
        if (elementAnchorKeys(element).some(key => unifyUnderscoreAndHyphen(compressMultipleHyphens(key)) === level3Target)) return element;
    }

    // Level 4: strip all hyphens (handles anchors omitting hyphens at CJK/ASCII boundaries)
    const level4Target = stripHyphens(anchorId);
    for (const element of allElementsWithAnchor) {
        if (elementAnchorKeys(element).some(key => stripHyphens(key) === level4Target)) return element;
    }

    // Level 5: strip all hyphens and underscores
    const level5Target = stripHyphensAndUnderscores(anchorId);
    for (const element of allElementsWithAnchor) {
        if (elementAnchorKeys(element).some(key => stripHyphensAndUnderscores(key) === level5Target)) return element;
    }

    return null;
}
