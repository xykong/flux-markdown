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
    const unicodeSlug = element.getAttribute('data-heading-unicode-slug');
    if (unicodeSlug && unicodeSlug !== id && unicodeSlug !== slug) keys.push(unicodeSlug);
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
 * Root-scoped multi-level anchor matching shared by live navigation and standalone HTML export (W8-16).
 * When `unambiguousOnly` is true, fuzzy levels (2–5) only return a match when every matching element
 * at the winning level points to a single canonical surviving `id`.
 */
export function findElementByAnchorInRoot(
    anchorId: string,
    scope: ParentNode,
    options?: { unambiguousOnly?: boolean; exactOnly?: boolean }
): HTMLElement | null {
    if (!anchorId) return null;
    const unambiguousOnly = options?.unambiguousOnly === true;
    const exactOnly = options?.exactOnly === true;
    const allElementsWithAnchor = Array.from(scope.querySelectorAll<HTMLElement>('[id], [data-heading-slug]'));

    // Level 1a (R52 W-02): exact unaliased/explicit `id` match takes precedence over any
    // `data-heading-slug` alias so an authored `data-heading-slug` can never shadow an explicit
    // `id`, while renderer-remapped safe heading IDs (where `data-heading-slug !== id`, e.g.
    // `<h1 id="heading-title" data-heading-slug="title">`) still yield to a heading whose own
    // `data-heading-slug` equals `anchorId` (W5-10).
    const isUnaliasedExplicitId = (el: HTMLElement): boolean => {
        const slug = el.getAttribute('data-heading-slug');
        return slug === null || slug === anchorId;
    };
    if (scope === document || scope === shellElementById('markdown-preview')) {
        const exactMatch = document.getElementById(anchorId);
        if (
            exactMatch
            && (scope === document || (exactMatch !== scope && scope.contains(exactMatch)))
            && isUnaliasedExplicitId(exactMatch)
        ) {
            return exactMatch;
        }
    }
    const explicitIdMatches = allElementsWithAnchor.filter(
        el => el.getAttribute('id') === anchorId && isUnaliasedExplicitId(el)
    );
    if (explicitIdMatches.length > 0) {
        return explicitIdMatches[0];
    }

    // Level 1b: exact data-heading-slug match (preserves authored `#title` / `#heading-title` semantics).
    const slugMatches = allElementsWithAnchor.filter(el => el.getAttribute('data-heading-slug') === anchorId);
    if (slugMatches.length > 0) {
        if (!unambiguousOnly) return slugMatches[0];
        const ids = new Set(slugMatches.map(el => el.getAttribute('id')).filter((id): id is string => !!id));
        return ids.size === 1 ? slugMatches[0] : null;
    }

    // Level 1c: fallback exact `id` match on renderer-remapped headings when no slug matched.
    if (scope === document || scope === shellElementById('markdown-preview')) {
        const exactMatch = document.getElementById(anchorId);
        if (exactMatch && (scope === document || (exactMatch !== scope && scope.contains(exactMatch)))) {
            return exactMatch;
        }
    }
    const idMatches = allElementsWithAnchor.filter(el => el.getAttribute('id') === anchorId);
    if (idMatches.length > 0) {
        return idMatches[0];
    }

    // Level 1d (R45 F-09, R46 F-12, R59 W-F10): canonical-equivalent Unicode NFC match across
    // heading Unicode aliases, generated heading slugs, and element IDs (e.g. `#e%CC%81` -> `# é`
    // even when no separate `data-heading-unicode-slug` attribute was emitted because the NFC slug
    // already equaled `id`). Exact explicit/raw IDs above always take priority.
    const normalizedAnchorId = anchorId.normalize('NFC');
    const unicodeMatches = allElementsWithAnchor.filter(el => {
        const u = el.getAttribute('data-heading-unicode-slug');
        if (u !== null && (u === anchorId || u.normalize('NFC') === normalizedAnchorId)) return true;
        const slug = el.getAttribute('data-heading-slug');
        if (slug !== null && slug.normalize('NFC') === normalizedAnchorId) return true;
        const id = el.getAttribute('id');
        if (id !== null && id.normalize('NFC') === normalizedAnchorId) return true;
        return false;
    });
    if (unicodeMatches.length > 0) {
        if (!unambiguousOnly) return unicodeMatches[0];
        const ids = new Set(unicodeMatches.map(el => el.getAttribute('id')).filter((id): id is string => !!id));
        return ids.size === 1 ? unicodeMatches[0] : null;
    }

    // During partial progressive publication, refuse fuzzy hyphen/underscore matching so a
    // partially mounted heading (`# A_B`) never steals navigation intended for a later exact
    // heading (`# A-B`) that has not yet mounted (W26-05).
    if (exactOnly) return null;

    const resolveLevel = (predicate: (key: string) => boolean): HTMLElement | null | 'ambiguous' => {
        const matches = allElementsWithAnchor.filter(el => elementAnchorKeys(el).some(predicate));
        if (matches.length === 0) return null;
        if (!unambiguousOnly) return matches[0];
        const ids = new Set(matches.map(el => el.getAttribute('id')).filter((id): id is string => !!id));
        if (ids.size === 1) return matches.find(el => !!el.getAttribute('id')) ?? null;
        return 'ambiguous';
    };

    const level2Target = compressMultipleHyphens(anchorId);
    const l2 = resolveLevel(key => compressMultipleHyphens(key) === level2Target);
    if (l2 === 'ambiguous') return null;
    if (l2) return l2;

    const level3Target = unifyUnderscoreAndHyphen(compressMultipleHyphens(anchorId));
    const l3 = resolveLevel(key => unifyUnderscoreAndHyphen(compressMultipleHyphens(key)) === level3Target);
    if (l3 === 'ambiguous') return null;
    if (l3) return l3;

    // Level 4: strip all hyphens (handles anchors omitting hyphens at CJK/ASCII boundaries)
    const level4Target = stripHyphens(anchorId);
    const l4 = resolveLevel(key => stripHyphens(key) === level4Target);
    if (l4 === 'ambiguous') return null;
    if (l4) return l4;

    // Level 5: strip all hyphens and underscores
    const level5Target = stripHyphensAndUnderscores(anchorId);
    const l5 = resolveLevel(key => stripHyphensAndUnderscores(key) === level5Target);
    if (l5 === 'ambiguous') return null;
    if (l5) return l5;

    return null;
}

const AMBIGUOUS_ANCHOR = Symbol('ambiguous-anchor');

/**
 * Pre-indexed O(H + L) root-scoped unambiguous anchor resolver for batch HTML export link repair,
 * avoiding repeated full-tree DOM scans and key normalizations on misses (W22-22).
 */
export function createUnambiguousAnchorResolver(scope: ParentNode): (anchorId: string) => string | null {
    const exactExplicitId = new Map<string, string>();
    const exactSlug = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();
    const exactId = new Map<string, string>();
    const exactUnicodeSlug = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();
    const level2 = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();
    const level3 = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();
    const level4 = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();
    const level5 = new Map<string, string | typeof AMBIGUOUS_ANCHOR>();

    const record = (map: Map<string, string | typeof AMBIGUOUS_ANCHOR>, key: string, id: string | null) => {
        if (!key) return;
        const effective: string | typeof AMBIGUOUS_ANCHOR = id || AMBIGUOUS_ANCHOR;
        const existing = map.get(key);
        if (existing === undefined) {
            map.set(key, effective);
        } else if (existing !== effective) {
            map.set(key, AMBIGUOUS_ANCHOR);
        }
    };

    const allElementsWithAnchor = Array.from(scope.querySelectorAll<HTMLElement>('[id], [data-heading-slug]'));
    for (const el of allElementsWithAnchor) {
        const id = el.getAttribute('id') || null;
        const slug = el.getAttribute('data-heading-slug');
        if (id && (slug === null || slug === id) && !exactExplicitId.has(id)) {
            exactExplicitId.set(id, id);
        }
        if (slug) {
            record(exactSlug, slug, id);
            record(exactUnicodeSlug, slug.normalize('NFC'), id);
        }
        if (id) {
            if (!exactId.has(id)) exactId.set(id, id);
            record(exactUnicodeSlug, id.normalize('NFC'), id);
        }
        const unicodeSlug = el.getAttribute('data-heading-unicode-slug');
        if (unicodeSlug) record(exactUnicodeSlug, unicodeSlug.normalize('NFC'), id);
        const keys = elementAnchorKeys(el);
        for (const key of keys) {
            const c = compressMultipleHyphens(key);
            record(level2, c, id);
            record(level3, unifyUnderscoreAndHyphen(c), id);
            record(level4, stripHyphens(key), id);
            record(level5, stripHyphensAndUnderscores(key), id);
        }
    }

    const cache = new Map<string, string | null>();
    return (anchorId: string): string | null => {
        if (!anchorId) return null;
        const cached = cache.get(anchorId);
        if (cached !== undefined) return cached;

        let result: string | null = null;
        if (exactExplicitId.has(anchorId)) {
            result = exactExplicitId.get(anchorId)!;
        } else if (exactSlug.has(anchorId)) {
            const slugHit = exactSlug.get(anchorId);
            result = slugHit === AMBIGUOUS_ANCHOR ? null : (slugHit ?? null);
        } else if (exactId.has(anchorId)) {
            result = exactId.get(anchorId)!;
        } else if (exactUnicodeSlug.has(anchorId.normalize('NFC'))) {
            const uHit = exactUnicodeSlug.get(anchorId.normalize('NFC'));
            result = uHit === AMBIGUOUS_ANCHOR ? null : (uHit ?? null);
        } else {
            const c = compressMultipleHyphens(anchorId);
            const h2 = level2.get(c);
            if (h2 !== undefined) {
                result = h2 === AMBIGUOUS_ANCHOR ? null : h2;
            } else {
                const h3 = level3.get(unifyUnderscoreAndHyphen(c));
                if (h3 !== undefined) {
                    result = h3 === AMBIGUOUS_ANCHOR ? null : h3;
                } else {
                    const h4 = level4.get(stripHyphens(anchorId));
                    if (h4 !== undefined) {
                        result = h4 === AMBIGUOUS_ANCHOR ? null : h4;
                    } else {
                        const h5 = level5.get(stripHyphensAndUnderscores(anchorId));
                        if (h5 !== undefined) {
                            result = h5 === AMBIGUOUS_ANCHOR ? null : h5;
                        }
                    }
                }
            }
        }
        cache.set(anchorId, result);
        return result;
    };
}

/**
 * Preview-scoped multi-level anchor matching.
 * Restricts lookups to `#markdown-preview` when present so ordinary document headings
 * (such as "Search Container" or "Reading Controls") never collide with application chrome IDs,
 * and resolves both safe DOM `id` values and original `data-heading-slug` values (e.g. `title`, `body`, `name`).
 */
export function findElementByAnchor(anchorId: string, options?: { exactOnly?: boolean }): HTMLElement | null {
    if (!anchorId) return null;
    const previewRoot = shellElementById('markdown-preview');
    return findElementByAnchorInRoot(anchorId, previewRoot ?? document, options);
}
