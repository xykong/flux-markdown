import { escapeHtml } from './frontmatter';

function getLinkStatusText(anchor: HTMLAnchorElement): string | null {
    const href = anchor.getAttribute('href');
    if (!href || href === '#') return null;

    let decoded = href;
    try { decoded = decodeURIComponent(href); } catch { /* malformed encoding — keep raw */ }

    const displayText = anchor.textContent?.trim() ?? '';
    if (displayText === decoded || displayText === href) return null;

    try {
        const url = new URL(href);
        if (displayText === url.host || displayText === url.hostname) return null;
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

export function installLinkStatusBar(): void {
    const getStatusBar = (): HTMLElement | null => {
        const direct = document.querySelector<HTMLElement>('body > #link-status-bar');
        if (direct) return direct;
        const preview = document.getElementById('markdown-preview');
        const candidates = Array.from(document.querySelectorAll<HTMLElement>('#link-status-bar'));
        return candidates.find(el => !preview || !preview.contains(el)) ?? null;
    };

    document.addEventListener('mouseover', (e: MouseEvent) => {
        const target = e.target as HTMLElement | null;
        const anchor = target?.closest('a') as HTMLAnchorElement | null;
        const bar = getStatusBar();
        if (!bar || !anchor) return;

        const linkTarget = getLinkStatusText(anchor);
        if (linkTarget) {
            const icon = getStatusIcon(linkTarget);
            bar.innerHTML = `<span class="status-icon">${icon}</span>${escapeHtml(linkTarget)}`;
            bar.classList.add('visible');
        }
    });

    document.addEventListener('mouseout', (e: MouseEvent) => {
        const bar = getStatusBar();
        if (!bar) return;

        const target = e.target as HTMLElement | null;
        const anchor = target?.closest('a');
        if (!anchor) return;

        const relatedTarget = e.relatedTarget as HTMLElement | null;
        if (relatedTarget && anchor.contains(relatedTarget)) return;

        bar.classList.remove('visible');
    });
}
