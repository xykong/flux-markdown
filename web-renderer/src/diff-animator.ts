import { LineDiff, computeCharDiffBounded } from './diff-engine';
import { rendererLabels } from './renderer-strings';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { outermostCollapsedPlaceholderForElement } from './blockquote-collapse';
import { captureRootSelectionRestore } from './selection-preserve';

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

export type DiffStyledElement = HTMLElement | SVGElement;

const diffStyledOriginals = new WeakMap<DiffStyledElement, SavedDiffStyle>();
const diffStyledElements = new Set<DiffStyledElement>();
const diffAnimationCleanups = new WeakMap<DiffStyledElement, () => void>();

function cancelDiffAnimationListener(el: DiffStyledElement): void {
  const cleanup = diffAnimationCleanups.get(el);
  if (cleanup) {
    diffAnimationCleanups.delete(el);
    cleanup();
  }
}

function recordDiffStyledElement(el: DiffStyledElement, classes: string[]): void {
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

export function restoreDiffStyledElement(target: DiffStyledElement, original: DiffStyledElement = target): void {
  if (target === original) cancelDiffAnimationListener(target);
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

/**
 * W32-07: Temporarily restore the pre-diff inline background on tracked `.diff-static-tint`
 * elements during printing so large (>40 block) preview diffs never print with green edit tint,
 * while preserving author-authored inline backgrounds and restoring live tint on afterprint.
 */
export function suspendStaticDiffTintForPrint(container: HTMLElement): () => void {
  const suspended: Array<{ el: DiffStyledElement; liveBg: string }> = [];
  for (const el of Array.from(diffStyledElements)) {
    if (!el.isConnected || !container.contains(el)) continue;
    if (!el.classList.contains('diff-static-tint')) continue;
    const saved = diffStyledOriginals.get(el);
    if (!saved) continue;
    const liveBg = el.style.backgroundColor;
    if (!liveBg || liveBg === saved.prevBackground) continue;
    el.style.backgroundColor = saved.prevBackground;
    if (!el.style.cssText.trim()) el.removeAttribute('style');
    suspended.push({ el, liveBg });
  }
  return () => {
    for (const { el, liveBg } of suspended) {
      if (!el.isConnected || !diffStyledElements.has(el) || !el.classList.contains('diff-static-tint')) continue;
      el.style.backgroundColor = liveBg;
    }
  };
}

export function pruneDisconnectedDiffMarks(container?: HTMLElement): void {
  for (const el of Array.from(diffStyledElements)) {
    if (!el.isConnected || (container && !container.contains(el))) {
      cancelDiffAnimationListener(el);
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
    }
  }
}

export function clearOwnedDiffMarks(container: HTMLElement): boolean {
  // Capture any live directional selection inside `container` before removing/unwrapping diff
  // spans so clearing diff marks preserves selected text and anchor/focus direction (W22-23).
  const hasOwnedDiffSubtree = !!container.querySelector('.diff-char-added, .diff-char-removed, .source-diff-line.diff-exiting');
  const restoreSelection = hasOwnedDiffSubtree ? captureRootSelectionRestore(container) : null;
  let removedStructuralMarks = false;
  // Remove ONLY renderer-owned diff markers (deleted markers, exiting rows, removed chars, gutter badges).
  container.querySelectorAll<HTMLElement>(
    '.render-diff-deleted-marker, .source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting, .diff-char-removed, .diff-gutter-badge'
  ).forEach(el => {
    if (isRendererOwned(el, 'diff-marker')) {
      removedStructuralMarks = true;
      cancelDiffAnimationListener(el);
      el.remove();
    }
  });
  // Unwrap ONLY renderer-owned source added-character spans (never authored elements styled by preview block diffs, W10-14)
  // while preserving child nodes (including active search marks) (W5-16).
  const dirtyParents = new Set<Node>();
  container.querySelectorAll<HTMLElement>('.diff-char-added').forEach(el => {
    if (isRendererOwned(el, 'diff-char-added')) {
      removedStructuralMarks = true;
      cancelDiffAnimationListener(el);
      unmarkRendererOwned(el, 'diff-char-added');
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
      const parent = el.parentNode;
      el.replaceWith(...Array.from(el.childNodes));
      if (parent) dirtyParents.add(parent);
    }
  });
  dirtyParents.forEach(parent => parent.normalize());
  // Restore ONLY elements styled by DiffAnimator without touching author inline styles.
  for (const el of Array.from(diffStyledElements)) {
    if (!el.isConnected || container.contains(el)) {
      cancelDiffAnimationListener(el);
      if (el.isConnected) restoreDiffStyledElement(el, el);
      diffStyledOriginals.delete(el);
      diffStyledElements.delete(el);
      unmarkRendererOwned(el, 'diff-styled');
    }
  }
  if (removedStructuralMarks && restoreSelection) {
    restoreSelection();
  }
  return removedStructuralMarks;
}

function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

const MAX_AGGREGATE_CHAR_DIFF_WORK = 16000;

function renderCharDiffHtml(oldText: string, newText: string, budget: { remaining: number }): string {
  const cost = oldText.length + newText.length;
  if (cost > budget.remaining) {
    return escapeHtml(newText);
  }
  budget.remaining -= cost;
  const parts = computeCharDiffBounded(oldText, newText);
  if (!parts) {
    // Whole-line highlight fallback when character diff exceeds budget (W14-13).
    return escapeHtml(newText);
  }
  return parts.map(p => {
    if (p.type === 'equal')   return escapeHtml(p.value);
    if (p.type === 'added')   return `<span class="diff-char-added">${escapeHtml(p.value)}</span>`;
    if (p.type === 'removed') return `<span class="diff-char-removed">${escapeHtml(p.value)}</span>`;
    return escapeHtml(p.value);
  }).join('');
}

function freezeBackgroundOnAnimationEnd(
  el: DiffStyledElement,
  color: string,
  expectedAnimationNames: readonly string[]
): void {
  cancelDiffAnimationListener(el);
  const remaining = new Set<string>(expectedAnimationNames);
  let unnamedRemaining = expectedAnimationNames.length;
  let active = true;
  const cleanup = () => {
    if (!active) return;
    active = false;
    el.removeEventListener('animationend', handler);
    if (diffAnimationCleanups.get(el) === cleanup) {
      diffAnimationCleanups.delete(el);
    }
  };
  const handler = (event: Event) => {
    // Ignore bubbled animationend events from descendant elements (e.g. `.diff-char-added` /
    // `.diff-char-removed`) and unrelated animation names (W22-39).
    if (!active || event.target !== el) return;
    const animName = (event as AnimationEvent).animationName || '';
    if (animName) {
      if (!remaining.has(animName)) return;
      remaining.delete(animName);
      if (remaining.size > 0) return;
    } else {
      unnamedRemaining--;
      if (unnamedRemaining > 0) return;
    }
    cleanup();
    if (!diffStyledOriginals.has(el)) return;
    el.style.backgroundColor = color;
    el.style.animation = 'none';
  };
  diffAnimationCleanups.set(el, cleanup);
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
    const charDiffBudget = { remaining: MAX_AGGREGATE_CHAR_DIFF_WORK };
    // W31-15: Bound stagger delays to 300ms and use a static tint for large batches (> 40 rows)
    // so big appends never schedule delayed animations minutes after the update.
    const MAX_DIFF_STAGGER_MS = 300;
    const LARGE_DIFF_STATIC_THRESHOLD = 40;
    let enteringRowCount = 0;
    let removedRowCount = 0;
    for (const diff of diffs) {
      if (diff.type === 'added' || diff.type === 'modified') enteringRowCount++;
      else if (diff.type === 'removed') removedRowCount++;
    }
    const useStaticTint = enteringRowCount > LARGE_DIFF_STATIC_THRESHOLD;
    // WR-13: Omit exiting removed rows completely when a large deletion exceeds the animation
    // budget so Source View never creates thousands of transient exiting DOM nodes, listeners, and timers.
    const omitRemovedRows = removedRowCount > LARGE_DIFF_STATIC_THRESHOLD;

    for (const diff of diffs) {
      if (diff.type === 'removed' && omitRemovedRows) continue;
      const rawLineNum = diff.newLineNumber ?? diff.oldLineNumber;
      const lineNum = rawLineNum != null ? `${linePrefix}${rawLineNum}` : '';
      let gutterClass = 'source-diff-line-num';
      let contentClass = 'source-diff-line';
      let badge = '';
      let lineContent = '';
      let staggerStyle = '';

      switch (diff.type) {
        case 'added':
          gutterClass += useStaticTint ? ' diff-added diff-static-tint' : ' diff-added diff-entering';
          contentClass += useStaticTint ? ' diff-static-tint' : ' diff-entering';
          badge = `<span class="diff-gutter-badge">+</span>`;
          lineContent = escapeHtml(diff.newContent);
          if (!useStaticTint) {
            staggerStyle = `style="animation-delay:${Math.min(staggerIdx * 25, MAX_DIFF_STAGGER_MS)}ms"`;
            staggerIdx++;
          }
          break;

        case 'removed':
          gutterClass += ' diff-removed diff-exiting';
          contentClass += ' diff-exiting';
          badge = `<span class="diff-gutter-badge">\u2212</span>`;
          lineContent = `<span class="diff-char-removed">${escapeHtml(diff.oldContent)}</span>`;
          break;

        case 'modified':
          gutterClass += useStaticTint ? ' diff-modified diff-static-tint' : ' diff-modified diff-entering';
          contentClass += useStaticTint ? ' diff-modified diff-static-tint' : ' diff-modified diff-entering';
          badge = `<span class="diff-gutter-badge">~</span>`;
          lineContent = renderCharDiffHtml(diff.oldContent, diff.newContent, charDiffBudget);
          if (!useStaticTint) {
            staggerStyle = `style="animation-delay:${Math.min(staggerIdx * 25, MAX_DIFF_STAGGER_MS)}ms"`;
            staggerIdx++;
          }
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
        const removeNow = (event?: Event) => {
          if (event && event.target !== el) return;
          if (removed) return;
          removed = true;
          clearTimeout(fallbackTimer);
          el.removeEventListener('animationend', removeNow);
          if (diffAnimationCleanups.get(el) === cleanupExit) diffAnimationCleanups.delete(el);
          el.remove();
        };
        const cleanupExit = () => {
          removed = true;
          clearTimeout(fallbackTimer);
          el.removeEventListener('animationend', removeNow);
        };
        const fallbackTimer = setTimeout(() => removeNow(), 450);
        diffAnimationCleanups.set(el, cleanupExit);
        el.addEventListener('animationend', removeNow);
      }
    }

    container.querySelectorAll<HTMLElement>('.source-diff-gutter').forEach(el => {
      markRendererOwned(el, 'ui-control');
    });
    container.querySelectorAll<HTMLElement>('.diff-char-removed, .diff-gutter-badge').forEach(el => {
      markRendererOwned(el, 'diff-marker');
    });
    container.querySelectorAll<HTMLElement>('.diff-char-added').forEach(el => {
      markRendererOwned(el, 'diff-char-added');
      recordDiffStyledElement(el, ['diff-char-added']);
    });
    container.querySelectorAll<HTMLElement>('.source-diff-line-num.diff-added, .source-diff-line-num.diff-modified, .source-diff-line-num.diff-entering, .source-diff-line-num.diff-static-tint').forEach(el => {
      recordDiffStyledElement(el, [...DIFF_TRACKED_CLASSES.filter(c => el.classList.contains(c)), ...(el.classList.contains('diff-static-tint') ? ['diff-static-tint'] : [])]);
    });

    const addBg  = getComputedStyle(document.documentElement).getPropertyValue('--diff-add-bg').trim();
    const modBg  = getComputedStyle(document.documentElement).getPropertyValue('--diff-mod-bg').trim();
    for (const el of container.querySelectorAll<HTMLElement>('.source-diff-line.diff-static-tint')) {
      recordDiffStyledElement(el, [...DIFF_TRACKED_CLASSES.filter(c => el.classList.contains(c)), 'diff-static-tint']);
      const isModified = el.classList.contains('diff-modified');
      el.style.backgroundColor = isModified ? modBg : addBg;
    }
    for (const el of container.querySelectorAll<HTMLElement>('.source-diff-line.diff-entering')) {
      recordDiffStyledElement(el, DIFF_TRACKED_CLASSES.filter(c => el.classList.contains(c)));
      const isModified = el.classList.contains('diff-modified');
      const color = isModified ? modBg : addBg;
      if (reducedMotion) {
        el.style.backgroundColor = color;
      } else {
        // diff-entering fires 2 animations: diff-line-enter + diff-add-pulse / diff-mod-pulse
        freezeBackgroundOnAnimationEnd(el, color, ['diff-line-enter', isModified ? 'diff-mod-pulse' : 'diff-add-pulse']);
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

    const elements = Array.from(container.querySelectorAll<Element>('[data-source-line]'))
      .filter((el): el is DiffStyledElement => el instanceof HTMLElement || el instanceof SVGElement);
    const RESTRICTED_MARKER_PARENTS = new Set(['TABLE', 'THEAD', 'TBODY', 'TFOOT', 'TR', 'UL', 'OL', 'DL']);
    const validMarkerAnchor = (target: DiffStyledElement): Element | null => {
      let anchor: Element | null = target;
      while (anchor && anchor !== container) {
        const parent: Element | null = anchor.parentElement;
        if (!parent) return null;
        if (RESTRICTED_MARKER_PARENTS.has(parent.tagName)) {
          anchor = parent;
          continue;
        }
        return anchor;
      }
      return null;
    };

    // Parse source intervals once for both deletion marker placement and block highlighting (W12-07).
    interface MappedBlock {
      el: DiffStyledElement;
      start: number;
      end: number;
      span: number;
      domOrder: number;
      active: boolean;
    }
    const mappedBlocks: MappedBlock[] = [];
    for (let i = 0; i < elements.length; i++) {
      const el = elements[i];
      const startAttr = el.getAttribute('data-source-line');
      if (!startAttr) continue;
      const start = parseInt(startAttr, 10);
      if (isNaN(start)) continue;
      const endAttr = el.getAttribute('data-source-line-end');
      const rawEnd = endAttr ? parseInt(endAttr, 10) : start;
      if (isNaN(rawEnd)) continue;
      const end = Math.max(start, rawEnd);
      mappedBlocks.push({ el, start, end, span: end - start, domOrder: i, active: false });
    }

    // Place at most one valid block-level marker per deleted-above line at its most specific
    // valid structural boundary using a single sorted sweep over parsed source intervals (O((E + D) log E))
    // instead of rescanning every block per deletion hunk (W9-23, W12-07).
    const sortedTargets = Array.from(newLinesWithDeletedAbove).sort((a, b) => a - b);
    const placedBeforeAnchors = new Set<Element>();
    if (sortedTargets.length > 0) {
      const byStart = [...mappedBlocks].sort((a, b) =>
        a.start - b.start || a.span - b.span || a.domOrder - b.domOrder
      );

      const heapPush = (heap: MappedBlock[], item: MappedBlock, less: (a: MappedBlock, b: MappedBlock) => boolean): void => {
        heap.push(item);
        let idx = heap.length - 1;
        while (idx > 0) {
          const parent = (idx - 1) >> 1;
          if (!less(heap[idx], heap[parent])) break;
          const tmp = heap[parent];
          heap[parent] = heap[idx];
          heap[idx] = tmp;
          idx = parent;
        }
      };
      const heapPop = (heap: MappedBlock[], less: (a: MappedBlock, b: MappedBlock) => boolean): MappedBlock | undefined => {
        if (heap.length === 0) return undefined;
        const top = heap[0];
        const last = heap.pop()!;
        if (heap.length > 0) {
          heap[0] = last;
          let idx = 0;
          const n = heap.length;
          while (true) {
            const left = (idx << 1) + 1;
            const right = left + 1;
            let best = idx;
            if (left < n && less(heap[left], heap[best])) best = left;
            if (right < n && less(heap[right], heap[best])) best = right;
            if (best === idx) break;
            const tmp = heap[best];
            heap[best] = heap[idx];
            heap[idx] = tmp;
            idx = best;
          }
        }
        return top;
      };

      const lessByEnd = (a: MappedBlock, b: MappedBlock): boolean => a.end < b.end;
      const lessBySpan = (a: MappedBlock, b: MappedBlock): boolean =>
        a.span < b.span || (a.span === b.span && a.domOrder < b.domOrder);

      const activeByEnd: MappedBlock[] = [];
      const activeBySpan: MappedBlock[] = [];
      let startPtr = 0;

      for (const targetNewLn of sortedTargets) {
        while (startPtr < byStart.length && byStart[startPtr].start <= targetNewLn) {
          const block = byStart[startPtr++];
          if (block.end >= targetNewLn) {
            block.active = true;
            heapPush(activeByEnd, block, lessByEnd);
            heapPush(activeBySpan, block, lessBySpan);
          }
        }
        while (activeByEnd.length > 0 && activeByEnd[0].end < targetNewLn) {
          const expired = heapPop(activeByEnd, lessByEnd)!;
          expired.active = false;
        }
        while (activeBySpan.length > 0 && !activeBySpan[0].active) {
          heapPop(activeBySpan, lessBySpan);
        }

        let chosen: DiffStyledElement | null = null;
        if (activeBySpan.length > 0) {
          const minSpan = activeBySpan[0].span;
          const ties: MappedBlock[] = [];
          while (activeBySpan.length > 0) {
            if (!activeBySpan[0].active) {
              heapPop(activeBySpan, lessBySpan);
              continue;
            }
            if (activeBySpan[0].span !== minSpan) break;
            ties.push(heapPop(activeBySpan, lessBySpan)!);
          }
          // Preserve exact original DOM pre-order tie-break: descendant (`best.el.contains(cand.el)`) wins.
          let best = ties[0];
          for (let i = 1; i < ties.length; i++) {
            if (best.el.contains(ties[i].el)) {
              best = ties[i];
            }
          }
          chosen = best.el;
          for (const item of ties) {
            heapPush(activeBySpan, item, lessBySpan);
          }
        } else if (startPtr < byStart.length) {
          // Nearest following block: smallest start > target, tie-broken by smallest span, then deepest descendant.
          const minStart = byStart[startPtr].start;
          const minSpan = byStart[startPtr].span;
          let bestNext = byStart[startPtr];
          for (let i = startPtr + 1; i < byStart.length && byStart[i].start === minStart && byStart[i].span === minSpan; i++) {
            if (bestNext.el.contains(byStart[i].el)) {
              bestNext = byStart[i];
            }
          }
          chosen = bestNext.el;
        }

        if (!chosen) {
          hasTrailingDeletion = true;
          continue;
        }
        const anchor = validMarkerAnchor(chosen);
        if (!anchor) continue;
        // When targeting a renderer-collapsed blockquote (or a descendant inside one, including nested quotes),
        // place the deletion marker BEFORE the outermost visible placeholder button (W11-01, W21-10).
        const collapsedPlaceholder = outermostCollapsedPlaceholderForElement(anchor, container);
        const insertTarget = collapsedPlaceholder ?? anchor;
        if (placedBeforeAnchors.has(insertTarget)) continue;
        placedBeforeAnchors.add(insertTarget);
        const marker = document.createElement('div');
        marker.className = 'render-diff-deleted-marker';
        marker.setAttribute('data-deleted-label', rendererLabels().diffDeleted);
        markRendererOwned(marker, 'diff-marker');
        insertTarget.parentNode?.insertBefore(marker, insertTarget);
      }
    }

    if (hasTrailingDeletion) {
      const marker = document.createElement('div');
      marker.className = 'render-diff-deleted-marker';
      marker.setAttribute('data-deleted-label', rendererLabels().diffDeleted);
      markRendererOwned(marker, 'diff-marker');
      container.appendChild(marker);
    }

    const addedLines: number[] = [];
    const modifiedLines: number[] = [];
    for (const [ln, kind] of changedNewLines.entries()) {
      if (kind === 'added') addedLines.push(ln);
      else modifiedLines.push(ln);
    }
    addedLines.sort((a, b) => a - b);
    modifiedLines.sort((a, b) => a - b);
    const hasLineInRange = (sorted: number[], start: number, end: number): boolean => {
      if (sorted.length === 0) return false;
      let lo = 0;
      let hi = sorted.length - 1;
      while (lo <= hi) {
        const mid = (lo + hi) >> 1;
        const val = sorted[mid];
        if (val < start) lo = mid + 1;
        else if (val > end) hi = mid - 1;
        else return true;
      }
      return false;
    };

    const MAX_DIFF_STAGGER_MS = 300;
    const LARGE_DIFF_STATIC_THRESHOLD = 40;
    const blockKinds: Array<{ el: DiffStyledElement; kind: 'added' | 'modified' }> = [];
    let addedBlockCount = 0;

    for (const block of mappedBlocks) {
      const { el, start: startLine, end: endLine } = block;
      const blockType: 'added' | 'modified' | null = hasLineInRange(addedLines, startLine, endLine)
        ? 'added'
        : hasLineInRange(modifiedLines, startLine, endLine)
          ? 'modified'
          : null;

      if (!blockType) continue;
      blockKinds.push({ el, kind: blockType });
      if (blockType === 'added') addedBlockCount++;
    }

    const useStaticTint = addedBlockCount > LARGE_DIFF_STATIC_THRESHOLD;
    let staggerIdx = 0;

    for (const { el, kind: blockType } of blockKinds) {
      if (blockType === 'added') {
        if (useStaticTint) {
          recordDiffStyledElement(el, ['diff-static-tint']);
          el.classList.add('diff-static-tint');
          el.style.backgroundColor = addBg;
        } else {
          recordDiffStyledElement(el, ['render-diff-block-enter']);
          el.classList.add('render-diff-block-enter');
          el.style.animationDelay = `${Math.min(staggerIdx * 30, MAX_DIFF_STAGGER_MS)}ms`;
          staggerIdx++;
          // render-diff-block-enter fires 2 animations: diff-line-enter + diff-add-pulse
          freezeBackgroundOnAnimationEnd(el, addBg, ['diff-line-enter', 'diff-add-pulse']);
        }
      } else {
        recordDiffStyledElement(el, ['render-diff-block-modified']);
        el.classList.add('render-diff-block-modified');
        freezeBackgroundOnAnimationEnd(el, modBg, ['diff-mod-pulse']);
      }
    }
  }
}
