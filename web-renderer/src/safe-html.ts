import DOMPurify from 'dompurify';
import { isLocalFileURL, parseSrcset } from './image-source';

export function sanitizeMathHTML(html: string): string {
    return sanitizeMathOutput(html).html;
}

export function sanitizeMathOutput(html: string): { html: string; ids: string[]; links: string[]; paths: number; formulas: number; blockedResources: boolean } {
    const fragment = DOMPurify.sanitize(html, {
        USE_PROFILES: { html: true, svg: true, mathMl: true },
        ADD_TAGS: ['mjx-container', 'mjx-assistive-mml', 'use'],
        ADD_ATTR: ['jax', 'display', 'overflow'],
        FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'input', 'button', 'textarea', 'select', 'base', 'link', 'meta', 'foreignObject', 'img', 'image', 'mglyph', 'audio', 'video', 'source'],
        FORBID_ATTR: ['srcdoc', 'name', 'autofocus'],
        RETURN_DOM_FRAGMENT: true,
    }) ?? document.createDocumentFragment();
    // FORBID_TAGS enforces the boundary. Removal metadata only tells callers
    // that a formula lost visible resource content and must not appear complete.
    const blockedResources = DOMPurify.removed.some(item => 'element' in item && item.element instanceof Element && /^(?:.*:)?(?:image|mglyph|img)$/i.test(item.element.localName));
    const identities = new Map<string, Element[]>();
    fragment.querySelectorAll('[id]').forEach(node => {
        const id = node.getAttribute('id')!;
        identities.set(id, [...(identities.get(id) || []), node]);
    });
    fragment.querySelectorAll('use').forEach(node => {
        const refs = Array.from(node.attributes).filter(attr => attr.localName === 'href').map(attr => attr.value);
        const valid = refs.length > 0 && refs.every(ref => {
            if (!/^#[^\s]+$/.test(ref)) return false;
            const targets = identities.get(ref.slice(1));
            return targets?.length === 1 && targets[0].matches('path, g') && !!targets[0].closest('defs');
        });
        if (!valid || new Set(refs).size !== 1) node.remove();
    });
    // Math links are internal references. Their actual targets are validated by
    // the document session after all mathematical items have been collected.
    fragment.querySelectorAll('a').forEach(node => {
        for (const attribute of Array.from(node.attributes)) {
            if (attribute.localName === 'href' && !/^#[^\s]+$/.test(attribute.value)) node.removeAttributeNode(attribute);
        }
    });
    fragment.querySelectorAll('[style]').forEach(node => {
        if (/url\s*\(|@import|expression\s*\(/i.test(node.getAttribute('style') || '')) node.removeAttribute('style');
    });
    const ids = Array.from(fragment.querySelectorAll('[id]')).map(node => node.id);
    const links = Array.from(fragment.querySelectorAll('a[href]')).map(node => node.getAttribute('href')!);
    const paths = fragment.querySelectorAll('svg path').length;
    const formulas = fragment.querySelectorAll('mjx-container').length;
    const container = document.createElement('div');
    container.appendChild(fragment);
    return { html: container.innerHTML, ids, links, paths, formulas, blockedResources };
}

const ALLOWED_DOCUMENT_URI_RE = /^(?:(?:https?|mailto|local-md|file):|[^a-z]|[a-z+.\-]+(?:[^a-z+.\-:]|$)|(?!javascript:|vbscript:|data:)[a-z0-9+.\-_/\\.]+:\d{1,7}(?::\d{1,7})?$)/i;
const SAFE_DATA_IMAGE_URI_RE = /^data:image\/(?:png|apng|jpe?g|jfif|gif|webp|avif|bmp|x-icon|vnd\.microsoft\.icon|svg\+xml)(?:;[a-z0-9=+-]+)*,/i;
const VALID_SRCSET_DESCRIPTOR_RE = /^(?:[1-9]\d*w|(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?x)$/i;

function isSafeSrcsetCandidateURL(url: string): boolean {
    if (!url || /[\u0000-\u001F\u007F]/.test(url)) return false;
    if (/^data:/i.test(url)) return SAFE_DATA_IMAGE_URI_RE.test(url);
    if (/^file:/i.test(url)) return isLocalFileURL(url);
    if (/^(?:javascript|vbscript|mailto):/i.test(url)) return false;
    return ALLOWED_DOCUMENT_URI_RE.test(url);
}

function isValidSrcsetDescriptor(descriptor: string): boolean {
    if (!descriptor) return true;
    const tokens = descriptor.split(/[ \t\n\r\f]+/).filter(Boolean);
    return tokens.length === 1 && VALID_SRCSET_DESCRIPTOR_RE.test(tokens[0]);
}

export function sanitizeSrcsetValue(raw: string): string | null {
    const accepted: string[] = [];
    for (const { url, descriptor } of parseSrcset(raw)) {
        if (!isSafeSrcsetCandidateURL(url)) continue;
        if (!isValidSrcsetDescriptor(descriptor)) continue;
        accepted.push(descriptor ? `${url} ${descriptor}` : url);
    }
    return accepted.length > 0 ? accepted.join(', ') : null;
}

const documentPolicy = {
    USE_PROFILES: { html: true, svg: true, mathMl: true },
    FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'button', 'textarea', 'select', 'base', 'link', 'meta', 'foreignObject'],
    FORBID_ATTR: ['srcdoc', 'name', 'autofocus'],
    ADD_ATTR: ['data-heading-slug'],
    ADD_URI_SAFE_ATTR: ['data-source-line', 'data-source-line-end', 'data-heading-slug'],
    // `notes.md:12` is an editor-style line reference, not a scheme. Keep relative
    // references clickable while still rejecting script-capable schemes.
    ALLOWED_URI_REGEXP: ALLOWED_DOCUMENT_URI_RE,
};

let documentSrcsetHookDepth = 0;
let documentSrcsetHookInstalled = false;

function ensureDocumentSrcsetHook(): void {
    if (documentSrcsetHookInstalled) return;
    documentSrcsetHookInstalled = true;
    DOMPurify.addHook('uponSanitizeAttribute', (node, data) => {
        if (documentSrcsetHookDepth <= 0) return;
        if (data.attrName !== 'srcset') return;
        const tag = node.tagName?.toLowerCase();
        if (tag !== 'img' && tag !== 'source') return;
        const sanitized = sanitizeSrcsetValue(data.attrValue || '');
        if (sanitized !== null) {
            data.attrValue = sanitized;
            data.forceKeepAttr = true;
        } else {
            data.keepAttr = false;
        }
    });
}

function enforceSanitizedSrcsets(fragment: DocumentFragment): void {
    fragment.querySelectorAll('img[srcset], source[srcset]').forEach(el => {
        const sanitized = sanitizeSrcsetValue(el.getAttribute('srcset') || '');
        if (sanitized !== null) {
            el.setAttribute('srcset', sanitized);
        } else {
            el.removeAttribute('srcset');
        }
    });
}

/** Documents may contain presentation HTML, never executable page content. */
export function sanitizeDocumentHTML(html: string): string {
    const fragment = sanitizeDocumentFragment(html);
    const container = document.createElement('div');
    container.appendChild(fragment);
    return container.innerHTML;
}

/** Keep nodes inert until mathematical inputs have been extracted. */
export function sanitizeDocumentFragment(html: string): DocumentFragment {
    ensureDocumentSrcsetHook();
    documentSrcsetHookDepth++;
    let fragment: DocumentFragment;
    try {
        fragment = DOMPurify.sanitize(html, { ...documentPolicy, RETURN_DOM_FRAGMENT: true }) ?? document.createDocumentFragment();
    } finally {
        documentSrcsetHookDepth--;
    }
    // DOMPurify's `forceKeepAttr` branch skips re-writing a mutated `data.attrValue`,
    // so apply the validated candidate list explicitly on the inert fragment.
    enforceSanitizedSrcsets(fragment);
    return fragment;
}

/** Diagram engines also embed user-provided links; sanitize their SVG output. */
export function sanitizeDiagramHTML(html: string): string {
    const fragment = DOMPurify.sanitize(html, {
        USE_PROFILES: { html: true, svg: true, svgFilters: true, mathMl: true },
        ADD_TAGS: ['foreignobject', 'use'],
        HTML_INTEGRATION_POINTS: { foreignobject: true, 'annotation-xml': true },
        FORBID_TAGS: ['script', 'iframe', 'object', 'embed', 'form', 'input', 'button', 'base', 'link', 'meta'],
        FORBID_ATTR: ['srcdoc', 'autofocus'],
        RETURN_DOM_FRAGMENT: true,
    }) ?? document.createDocumentFragment();
    // Typst represents glyphs with local SVG use references. Never permit use
    // to load external SVG content even when other diagram links use https.
    fragment.querySelectorAll('use').forEach(node => {
        const references = Array.from(node.attributes).filter(attr => attr.localName === 'href').map(attr => attr.value);
        if (references.length === 0 || references.some(href => !/^#[^\s]+$/.test(href))) node.remove();
    });
    const container = document.createElement('div');
    container.appendChild(fragment);
    return container.innerHTML;
}
