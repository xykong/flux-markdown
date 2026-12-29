import { escapeHtml } from './frontmatter';
import { readAnchorHref } from './safe-html';

/**
 * Decodes percent-encoded UTF-8 sequences for human-readable non-ASCII display while preserving
 * percent-encoding for ASCII URL delimiters, whitespace, control characters, and `%` itself so
 * `%23` / `%3F` / `%2F` in a path never masquerade as `#` / `?` / `/` (R59 W-F16).
 */
function decodeSafeDisplayHref(href: string): string {
    return href.replace(/(?:%[0-9A-Fa-f]{2})+/g, encodedRun => {
        const bytes: number[] = [];
        for (let i = 0; i < encodedRun.length; i += 3) {
            bytes.push(parseInt(encodedRun.slice(i + 1, i + 3), 16));
        }
        // Only decode multi-byte non-ASCII UTF-8 sequences; keep all ASCII percent-escapes literal
        // so structural delimiters (`%23`, `%3F`, `%2F`, `%25`, `%26`, `%3D`, `%20`, etc.) never change meaning.
        if (bytes.some(b => b < 0x80)) {
            let out = '';
            let i = 0;
            while (i < bytes.length) {
                if (bytes[i] < 0x80) {
                    out += encodedRun.slice(i * 3, (i + 1) * 3);
                    i++;
                    continue;
                }
                const start = i;
                while (i < bytes.length && bytes[i] >= 0x80) i++;
                const slice = encodedRun.slice(start * 3, i * 3);
                try {
                    out += decodeURIComponent(slice);
                } catch {
                    out += slice;
                }
            }
            return out;
        }
        try {
            return decodeURIComponent(encodedRun);
        } catch {
            return encodedRun;
        }
    });
}

function getLinkStatusText(anchor: Element): string | null {
    const href = readAnchorHref(anchor);
    if (!href || href === '#') return null;

    const decoded = decodeSafeDisplayHref(href);

    const displayText = anchor.textContent?.trim() ?? '';
    if (displayText === decoded || displayText === href) return null;

    try {
        const url = new URL(href);
        const isBareOrigin = (!url.pathname || url.pathname === '/')
            && !url.search
            && !url.hash
            && !url.username
            && !url.password;
        if (isBareOrigin) {
            if (displayText === url.host) return null;
            if (!url.port && displayText === url.hostname) return null;
        }
    } catch {
        // relative href or anchor — not an absolute URL
    }

    return decoded;
}

function getStatusIcon(href: string): string {
    if (href.startsWith('#')) return '⚓';
    if (href.startsWith('mailto:')) return '✉️';
    return '🔗';
}

function resolveLinkStatusBar(): HTMLElement | null {
    const direct = document.querySelector<HTMLElement>('body > #link-status-bar');
    if (direct) return direct;
    const preview = document.getElementById('markdown-preview');
    const candidates = Array.from(document.querySelectorAll<HTMLElement>('#link-status-bar'));
    return candidates.find(el => !preview || !preview.contains(el)) ?? null;
}

/** Clears and hides the hover status bar when document content is replaced or reset (W6-25). */
export function hideLinkStatusBar(): void {
    const bar = resolveLinkStatusBar();
    if (!bar) return;
    bar.classList.remove('visible');
    bar.textContent = '';
}

export function installLinkStatusBar(): () => void {
    const onMouseOver = (e: MouseEvent) => {
        const target = e.target as HTMLElement | null;
        const anchor = target?.closest('a') as HTMLAnchorElement | null;
        const bar = resolveLinkStatusBar();
        if (!bar) return;
        if (!anchor) {
            bar.classList.remove('visible');
            return;
        }

        const linkTarget = getLinkStatusText(anchor);
        if (linkTarget) {
            const icon = getStatusIcon(linkTarget);
            bar.innerHTML = `<span class="status-icon">${icon}</span>${escapeHtml(linkTarget)}`;
            bar.classList.add('visible');
        } else {
            bar.classList.remove('visible');
        }
    };

    const onMouseOut = (e: MouseEvent) => {
        const bar = resolveLinkStatusBar();
        if (!bar) return;

        const target = e.target as HTMLElement | null;
        const anchor = target?.closest('a');
        if (!anchor) return;

        const relatedTarget = e.relatedTarget as HTMLElement | null;
        if (relatedTarget && anchor.contains(relatedTarget)) return;

        bar.classList.remove('visible');
    };

    document.addEventListener('mouseover', onMouseOver);
    document.addEventListener('mouseout', onMouseOut);
    return () => {
        document.removeEventListener('mouseover', onMouseOver);
        document.removeEventListener('mouseout', onMouseOut);
    };
}
