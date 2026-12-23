const RENDERABLE_NON_TEXT_SELECTOR = 'img, svg, picture, canvas, video, audio, math, object, embed, iframe, input, button, select, textarea';

function hasMeaningfulLinkContent(part: DocumentFragment): boolean {
    if ((part.textContent || '').trim().length > 0) return true;
    return part.querySelector(RENDERABLE_NON_TEXT_SELECTOR) !== null;
}

/** Split an enclosing document link around a formula with its own destinations. */
export function separateMathLinks(formula: Element): void {
    const outer = formula.parentElement?.closest('a');
    if (!outer || !formula.querySelector('a[href]')) return;
    // Capture nested inline formatting ancestors between `outer` and `formula` so splitting
    // preserves formatting around all three pieces and keeps every split ancestor ID unique (W23-19).
    const formattingAncestors: Element[] = [];
    for (let cur = formula.parentElement; cur && cur !== outer; cur = cur.parentElement) {
        formattingAncestors.push(cur);
    }
    formattingAncestors.reverse();
    const splitAncestorIds = new Set(formattingAncestors.map(el => el.id).filter(Boolean));

    const before = document.createRange();
    before.selectNodeContents(outer); before.setEndBefore(formula);
    const prefix = before.extractContents();
    const after = document.createRange();
    after.selectNodeContents(outer); after.setStartAfter(formula);
    const suffix = after.extractContents();

    let wrappedFormula: Node = formula;
    for (let i = formattingAncestors.length - 1; i >= 0; i--) {
        const wrapper = formattingAncestors[i].cloneNode(false) as Element;
        wrapper.appendChild(wrappedFormula);
        wrappedFormula = wrapper;
    }

    const replacement = document.createDocumentFragment();
    let parts = 0;
    const appendPart = (part: DocumentFragment) => {
        if (!hasMeaningfulLinkContent(part)) {
            // Preserve inter-token whitespace outside an unnamed empty anchor (W22-14)
            // without retaining cloned empty ancestor shells or duplicate IDs (W23-19).
            const rawText = part.textContent || '';
            if (part.childNodes.length > 0 && rawText.length > 0) {
                replacement.appendChild(document.createTextNode(rawText));
            }
            return;
        }
        const link = outer.cloneNode(false) as Element;
        link.removeAttribute('id');
        link.appendChild(part);
        replacement.appendChild(link);
        parts++;
    };
    appendPart(prefix);
    replacement.appendChild(wrappedFormula);
    appendPart(suffix);
    if (!parts) {
        const alternative = outer.cloneNode(false) as Element;
        alternative.removeAttribute('id');
        alternative.textContent = outer.getAttribute('href') || '';
        alternative.classList.add('math-enclosing-link');
        replacement.append(alternative);
    }
    if (splitAncestorIds.size > 0) {
        const claimedIds = new Set<string>();
        for (const el of Array.from(replacement.querySelectorAll('[id]'))) {
            const id = el.getAttribute('id');
            if (!id || !splitAncestorIds.has(id)) continue;
            if (claimedIds.has(id)) {
                el.removeAttribute('id');
            } else {
                claimedIds.add(id);
            }
        }
    }
    // Preserve an explicit anchor identity without duplicating it on split links.
    if (outer.id) { const anchor = document.createElement('span'); anchor.id = outer.id; replacement.prepend(anchor); }
    outer.replaceWith(replacement);
}
