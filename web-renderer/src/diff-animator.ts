import { LineDiff, computeCharDiff } from './diff-engine';
import { rendererLabels } from './renderer-strings';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { collapsedPlaceholderForQuote } from './blockquote-collapse';

interface SavedDiffStyle {
  classes: string[];
  prevBackground: string;
  prevAnimation: string;
  prevAnimationDelay: string;
}

const DIFF_TRACKED_CLASSES = [
  'diff-entering',
  'diff-exiting',
  'diff-modified',
  'diff-added',
  'diff-removed',
  'render-diff-block-enter',
  'render-diff-block-modified',
];

const diffStyledOriginals = new WeakMap<HTMLElement, SavedDiffStyle>();
const diffStyledElements = new Set<HTMLElement>();

function recordDiffStyledElement(el: HTMLElement, classes: string[]): void {
  let saved = diffStyledOriginals.get(el);
  if (!saved) {
    saved = {
      classes: [...classes],
      prevBackground: el.style.backgroundColor,
      prevAnimation: el.style.animation,
      prevAnimationDelay: el.style.animationDelay,
    };
    diffStyledOriginals.set(el, saved);
  } else {
    for (const cls of classes) {
      if (!saved.classes.includes(cls)) saved.classes.push(cls);
    }
  }
  diffStyledElements.add(el);
  markRendererOwned(el, 'diff-styled');
}

export function restoreDiffStyledElement(target: HTMLElement, original: HTMLElement = target): void {
  const saved = diffStyledOriginals.get(original);
  if (!saved) return;
  for (const cls of saved.classes) {
    target.classList.remove(cls);
  }
  target.style.backgroundColor = saved.prevBackground;
  target.style.animation = saved.prevAnimation;
  target.style.animationDelay = saved.prevAnimationDelay;
  if (!target.style.cssText.trim()) target.removeAttribute('style');
}

export function getDiffStyledElementCountForTesting(): number {
  return diffStyledElements.size;
}

export function pruneDisconnectedDiffMarks(container?: HTMLElement): void {
  for (const el of Array.from(diffStyledElements)) {
    if (!el.isConnected || (container && !container.contains(el))) {
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
    }
  }
}

export function clearOwnedDiffMarks(container: HTMLElement): boolean {
  let removedStructuralMarks = false;
  // Remove ONLY renderer-owned diff markers (deleted markers, exiting rows, removed chars, gutter badges).
  container.querySelectorAll<HTMLElement>(
    '.render-diff-deleted-marker, .source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting, .diff-char-removed, .diff-gutter-badge'
  ).forEach(el => {
    if (isRendererOwned(el, 'diff-marker')) {
      removedStructuralMarks = true;
      el.remove();
    }
  });
  // Unwrap ONLY renderer-owned source added-character spans (never authored elements styled by preview block diffs, W10-14)
  // while preserving child nodes (including active search marks) (W5-16).
  container.querySelectorAll<HTMLElement>('.diff-char-added').forEach(el => {
    if (isRendererOwned(el, 'diff-char-added')) {
      removedStructuralMarks = true;
      unmarkRendererOwned(el, 'diff-char-added');
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
      el.replaceWith(...Array.from(el.childNodes));
    }
  });
  // Restore ONLY elements styled by DiffAnimator without touching author inline styles.
  for (const el of Array.from(diffStyledElements)) {
    if (!el.isConnected || container.contains(el)) {
      if (el.isConnected) restoreDiffStyledElement(el, el);
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
    }
  }
  return removedStructuralMarks;
}

function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function renderCharDiffHtml(oldText: string, newText: string): string {
  const parts = computeCharDiff(oldText, newText);
  return parts.map(p => {
    if (p.type === 'equal')   return escapeHtml(p.value);
    if (p.type === 'added')   return `<span class="diff-char-added">${escapeHtml(p.value)}</span>`;
    if (p.type === 'removed') return `<span class="diff-char-removed">${escapeHtml(p.value)}</span>`;
    return escapeHtml(p.value);
  }).join('');
}

function freezeBackgroundOnAnimationEnd(el: HTMLElement, color: string, animationCount: number): void {
  let fired = 0;
  const handler = () => {
    fired++;
    if (fired < animationCount) return;
    el.removeEventListener('animationend', handler);
    if (!diffStyledOriginals.has(el)) return;
    el.style.backgroundColor = color;
    el.style.animation = 'none';
  };
  el.addEventListener('animationend', handler);
}

/** Builds clean static source HTML for exports/printing with row-paired line numbers and zero diff history (W10-16). */
export function buildCleanStaticSourceHTML(text: string, theme: string, lineOffset = 0, relativeLines = false): string {
  const themeClass = theme === 'dark' ? 'source-view-dark' : 'source-view-light';
  // Match computeLineDiff(..., { sourceView: true }) line-ending normalization for CRLF/CR parity.
  const normalized = text.replace(/\r\n?/g, '\n');
  const lines = normalized.split('\n');
  let rowsHtml = '';
  const linePrefix = relativeLines ? '+' : '';
  for (let i = 0; i < lines.length; i++) {
    const lineNum = lineOffset + i + 1;
    const escaped = escapeHtml(lines[i]);
    rowsHtml += `<div class="source-static-row" data-source-line="${lineNum}" data-source-line-end="${lineNum}">` +
      `<span class="source-diff-line-num">${linePrefix}${lineNum}</span>` +
      `<div class="source-diff-line" data-source-line="${lineNum}" data-source-line-end="${lineNum}">${escaped || '\n'}</div>` +
      `</div>`;
  }
  return `<div class="source-diff-wrap source-static-table ${themeClass}">${rowsHtml}</div>`;
}

/**
 * Builds a wrapping row-aligned Source View print layout so long lines wrap cleanly across
 * printed PDF pages without clipping AND each line number stays aligned to its variable-height row.
 */
export function buildPrintableSourceHTML(text: string, theme: string, showGutter = true, lineOffset = 0, relativeLines = false): string {
  const themeClass = theme === 'dark' ? 'source-view-dark' : 'source-view-light';
  const normalized = text.replace(/\r\n?/g, '\n');
  const lines = normalized.split('\n');
  let rowsHtml = '';
  const linePrefix = relativeLines ? '+' : '';
  for (let i = 0; i < lines.length; i++) {
    const lineNum = lineOffset + i + 1;
    const escaped = escapeHtml(lines[i]);
    const gutterCell = showGutter ? `<span class="source-print-num">${linePrefix}${lineNum}</span>` : '';
    rowsHtml += `<div class="source-print-row" data-source-line="${lineNum}" data-source-line-end="${lineNum}">` +
      `${gutterCell}<span class="source-print-code">${escaped || '\u00a0'}</span></div>`;
  }
  return `<div class="source-print-wrap ${themeClass}">${rowsHtml}</div>`;
}

export class DiffAnimator {
  buildSourceHTML(diffs: LineDiff[], theme: string, relativeLines = false): string {
    const themeClass = theme === 'dark' ? 'source-view-dark' : 'source-view-light';
    let gutterHtml = '';
    let contentHtml = '';
    let staggerIdx = 0;
    const linePrefix = relativeLines ? '+' : '';

    for (const diff of diffs) {
      const rawLineNum = diff.newLineNumber ?? diff.oldLineNumber;
      const lineNum = rawLineNum != null ? `${linePrefix}${rawLineNum}` : '';
      let gutterClass = 'source-diff-line-num';
      let contentClass = 'source-diff-line';
      let badge = '';
      let lineContent = '';
      let staggerStyle = '';

      switch (diff.type) {
        case 'added':
          gutterClass += ' diff-added diff-entering';
          contentClass += ' diff-entering';
          badge = `<span class="diff-gutter-badge">+</span>`;
          lineContent = escapeHtml(diff.newContent);
          staggerStyle = `style="animation-delay:${staggerIdx * 25}ms"`;
          staggerIdx++;
          break;

        case 'removed':
          gutterClass += ' diff-removed diff-exiting';
          contentClass += ' diff-exiting';
          badge = `<span class="diff-gutter-badge">\u2212</span>`;
          lineContent = `<span class="diff-char-removed">${escapeHtml(diff.oldContent)}</span>`;
          break;

        case 'modified':
          gutterClass += ' diff-modified diff-entering';
          contentClass += ' diff-modified diff-entering';
          badge = `<span class="diff-gutter-badge">~</span>`;
          lineContent = renderCharDiffHtml(diff.oldContent, diff.newContent);
          staggerStyle = `style="animation-delay:${staggerIdx * 25}ms"`;
          staggerIdx++;
          break;

        case 'equal':
        default:
          lineContent = escapeHtml(diff.newContent ?? diff.oldContent ?? '');
          break;
      }

      gutterHtml  += `<span class="${gutterClass}" ${staggerStyle}>${lineNum}${badge}</span>`;
      contentHtml += `<div class="${contentClass}" ${diff.newLineNumber ? `data-source-line="${diff.newLineNumber}" data-source-line-end="${diff.newLineNumber}"` : ''} ${staggerStyle}>${lineContent || '\n'}</div>`;
    }

    return `<div class="source-diff-wrap ${themeClass}">` +
             `<div class="source-diff-gutter">${gutterHtml}</div>` +
             `<div class="source-diff-content">${contentHtml}</div>` +
           `</div>`;
  }

  attachSourceMarkListeners(container: HTMLElement): void {
    pruneDisconnectedDiffMarks(container);
    const reducedMotion = typeof window.matchMedia === 'function'
      && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    const exiting = Array.from(
      container.querySelectorAll<HTMLElement>('.source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting')
    );
    for (const el of exiting) {
      markRendererOwned(el, 'diff-marker');
      if (reducedMotion) {
        el.remove();
      } else {
        let removed = false;
        const removeNow = () => {
          if (removed) return;
          removed = true;
          el.removeEventListener('animationend', removeNow);
          el.remove();
        };
        el.addEventListener('animationend', removeNow);
        setTimeout(removeNow, 450);
      }
    }

    container.querySelectorAll<HTMLElement>('.diff-char-removed, .diff-gutter-badge').forEach(el => {
      markRendererOwned(el, 'diff-marker');
    });
    container.querySelectorAll<HTMLElement>('.diff-char-added').forEach(el => {
      markRendererOwned(el, 'diff-char-added');
      recordDiffStyledElement(el, ['diff-char-added']);
    });
    container.querySelectorAll<HTMLElement>('.source-diff-line-num.diff-added, .source-diff-line-num.diff-modified, .source-diff-line-num.diff-entering').forEach(el => {
      recordDiffStyledElement(el, DIFF_TRACKED_CLASSES.filter(c => el.classList.contains(c)));
    });

    const addBg  = getComputedStyle(document.documentElement).getPropertyValue('--diff-add-bg').trim();
    const modBg  = getComputedStyle(document.documentElement).getPropertyValue('--diff-mod-bg').trim();
    for (const el of container.querySelectorAll<HTMLElement>('.source-diff-line.diff-entering')) {
      recordDiffStyledElement(el, DIFF_TRACKED_CLASSES.filter(c => el.classList.contains(c)));
      const color = el.classList.contains('diff-modified') ? modBg : addBg;
      if (reducedMotion) {
        el.style.backgroundColor = color;
      } else {
        // diff-entering fires 2 animations: diff-line-enter + diff-add-pulse
        freezeBackgroundOnAnimationEnd(el, color, 2);
      }
    }
  }

  annotateRenderDOM(container: HTMLElement, diffs: LineDiff[]): void {
    pruneDisconnectedDiffMarks(container);
    const changedNewLines = new Map<number, 'added' | 'modified'>();

    const oldToNewLine = new Map<number, number>();
    const removedOldLines = new Set<number>();

    for (const d of diffs) {
      if (d.type === 'equal') {
        if (d.oldLineNumber !== null && d.newLineNumber !== null) {
          oldToNewLine.set(d.oldLineNumber, d.newLineNumber);
        }
        continue;
      }
      if (d.newLineNumber !== null) {
        const prev = changedNewLines.get(d.newLineNumber);
        if (!prev || prev === 'modified') {
          changedNewLines.set(d.newLineNumber, d.type === 'removed' ? 'modified' : d.type);
        }
      }
      if (d.type === 'removed' && d.oldLineNumber !== null) {
        removedOldLines.add(d.oldLineNumber);
      }
    }

    const newLinesWithDeletedAbove = new Set<number>();
    let hasTrailingDeletion = false;
    // Walk diffs in order to group contiguous deletion hunks and map each hunk to either
    // its immediately following surviving new line or a trailing end-of-document marker (W7-20).
    let inRemovedHunk = false;
    for (const d of diffs) {
      if (d.type === 'removed') {
        inRemovedHunk = true;
      } else {
        if (inRemovedHunk && d.newLineNumber !== null) {
          newLinesWithDeletedAbove.add(d.newLineNumber);
        }
        inRemovedHunk = false;
      }
    }
    if (inRemovedHunk) {
      hasTrailingDeletion = true;
    }

    const rootStyle = getComputedStyle(document.documentElement);
    const addBg = rootStyle.getPropertyValue('--diff-add-bg').trim();
    const modBg = rootStyle.getPropertyValue('--diff-mod-bg').trim();

    const elements = Array.from(container.querySelectorAll<HTMLElement>('[data-source-line]'));
    const RESTRICTED_MARKER_PARENTS = new Set(['TABLE', 'THEAD', 'TBODY', 'TFOOT', 'TR', 'UL', 'OL', 'DL']);
    const validMarkerAnchor = (target: HTMLElement): HTMLElement | null => {
      let anchor: HTMLElement | null = target;
      while (anchor && anchor !== container) {
        const parent: HTMLElement | null = anchor.parentElement;
        if (!parent) return null;
        if (RESTRICTED_MARKER_PARENTS.has(parent.tagName)) {
          anchor = parent;
          continue;
        }
        return anchor;
      }
      return null;
    };

    // Place at most one valid block-level marker per deleted-above line at its most specific
    // valid structural boundary (never duplicating across ancestors or inserting divs inside tables/lists).
    // When a removal precedes an unmapped blank line, attach to the next mapped block or fall back
    // to a trailing deletion marker when no mapped block follows (W9-23).
    const placedBeforeAnchors = new Set<HTMLElement>();
    for (const targetNewLn of newLinesWithDeletedAbove) {
      let bestEl: HTMLElement | null = null;
      let bestSpan = Number.POSITIVE_INFINITY;
      let nextEl: HTMLElement | null = null;
      let nextStartLine = Number.POSITIVE_INFINITY;
      let nextSpan = Number.POSITIVE_INFINITY;
      for (const el of elements) {
        const startAttr = el.getAttribute('data-source-line');
        if (!startAttr) continue;
        const startLine = parseInt(startAttr, 10);
        if (isNaN(startLine)) continue;
        const endAttr = el.getAttribute('data-source-line-end');
        const endLine = endAttr ? parseInt(endAttr, 10) : startLine;
        const span = Math.max(startLine, endLine) - startLine;
        if (startLine <= targetNewLn && targetNewLn <= Math.max(startLine, endLine)) {
          if (span < bestSpan || (span === bestSpan && bestEl && bestEl.contains(el))) {
            bestEl = el;
            bestSpan = span;
          }
        } else if (startLine > targetNewLn) {
          if (
            startLine < nextStartLine ||
            (startLine === nextStartLine && (span < nextSpan || (span === nextSpan && nextEl && nextEl.contains(el))))
          ) {
            nextEl = el;
            nextStartLine = startLine;
            nextSpan = span;
          }
        }
      }
      const chosen = bestEl ?? nextEl;
      if (!chosen) {
        hasTrailingDeletion = true;
        continue;
      }
      const anchor = validMarkerAnchor(chosen);
      if (!anchor) continue;
      // When targeting a renderer-collapsed blockquote, place the deletion marker BEFORE
      // its owned placeholder button so the button stays paired with the quote (W11-01).
      const collapsedPlaceholder = collapsedPlaceholderForQuote(anchor);
      const insertTarget = collapsedPlaceholder && collapsedPlaceholder.parentNode === anchor.parentNode
        ? collapsedPlaceholder
        : anchor;
      if (placedBeforeAnchors.has(insertTarget)) continue;
      placedBeforeAnchors.add(insertTarget);
      const marker = document.createElement('div');
      marker.className = 'render-diff-deleted-marker';
      marker.setAttribute('data-deleted-label', rendererLabels().diffDeleted);
      markRendererOwned(marker, 'diff-marker');
      insertTarget.parentNode?.insertBefore(marker, insertTarget);
    }

    if (hasTrailingDeletion) {
      const marker = document.createElement('div');
      marker.className = 'render-diff-deleted-marker';
      marker.setAttribute('data-deleted-label', rendererLabels().diffDeleted);
      markRendererOwned(marker, 'diff-marker');
      container.appendChild(marker);
    }

    let staggerIdx = 0;

    for (const el of elements) {
      const startAttr = el.getAttribute('data-source-line');
      if (!startAttr) continue;
      const startLine = parseInt(startAttr, 10);
      if (isNaN(startLine)) continue;

      const endAttr = el.getAttribute('data-source-line-end');
      // token.map[1] is the exclusive end line in markdown-it, stored as data-source-line-end.
      const endLine = endAttr ? parseInt(endAttr, 10) : startLine;

      let blockType: 'added' | 'modified' | null = null;
      for (let ln = startLine; ln <= endLine; ln++) {
        const t = changedNewLines.get(ln);
        if (t === 'added') { blockType = 'added'; break; }
        if (t === 'modified') blockType = 'modified';
      }

      if (!blockType) continue;

      if (blockType === 'added') {
        recordDiffStyledElement(el, ['render-diff-block-enter']);
        el.classList.add('render-diff-block-enter');
        el.style.animationDelay = `${staggerIdx * 30}ms`;
        staggerIdx++;
        // render-diff-block-enter fires 2 animations: diff-line-enter + diff-add-pulse
        freezeBackgroundOnAnimationEnd(el, addBg, 2);
      } else {
        recordDiffStyledElement(el, ['render-diff-block-modified']);
        el.classList.add('render-diff-block-modified');
        freezeBackgroundOnAnimationEnd(el, modBg, 1);
      }
    }
  }
}
