import { escapeHtml } from './frontmatter';
import { readAnchorHref } from './safe-html';

function getLinkStatusText(anchor: Element): string | null {
    const href = readAnchorHref(anchor);
    if (!href || href === '#') return null;

    let decoded = href;
    try { decoded = decodeURIComponent(href); } catch { /* malformed encoding — keep raw */ }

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
