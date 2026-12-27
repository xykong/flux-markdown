import { diffLines, diffChars, Change } from 'diff';

export type DiffType = 'equal' | 'added' | 'removed' | 'modified';

export interface LineDiff {
  type: DiffType;
  oldLineNumber: number | null;  // 1-based, null for pure added
  newLineNumber: number | null;  // 1-based, null for pure removed
  oldContent: string;            // empty string for added lines
  newContent: string;            // empty string for removed lines
}

export interface CharDiff {
  type: 'equal' | 'added' | 'removed';
  value: string;
}

/**
 * Bounded Myers edit-distance limits so large document rewrites or rewritten long lines
 * never monopolize the renderer thread synchronously (W14-13).
 */
const MAX_LINE_DIFF_EDIT_LENGTH = 1500;
const MAX_LINE_DIFF_TIMEOUT_MS = 500;
const MAX_CHAR_DIFF_LINE_LENGTH = 800;
const MAX_CHAR_DIFF_EDIT_LENGTH = 160;
const MAX_CHAR_DIFF_TIMEOUT_MS = 30;

/**
 * Computes an exact O(N) multiset upper bound on LCS(a, b) so high-churn rewrites whose
 * minimum possible Myers edit distance already exceeds `maxEditLength` bail out in < 1 ms
 * before allocating O(D^2) Myers state (W14-13).
 */
function minPossibleEditDistance(a: readonly string[], b: readonly string[]): number {
  const counts = new Map<string, number>();
  for (let i = 0; i < a.length; i++) {
    const line = a[i];
    counts.set(line, (counts.get(line) ?? 0) + 1);
  }
  let commonUpper = 0;
  for (let i = 0; i < b.length; i++) {
    const line = b[i];
    const rem = counts.get(line);
    if (rem && rem > 0) {
      commonUpper++;
      counts.set(line, rem - 1);
    }
  }
  return a.length + b.length - 2 * commonUpper;
}

function allEqualDiffs(newText: string): LineDiff[] {
  return newText.split('\n').map((line, i) => ({
    type: 'equal' as DiffType,
    oldLineNumber: i + 1,
    newLineNumber: i + 1,
    oldContent: line,
    newContent: line,
  }));
}

/**
 * Compute line-level diff between old and new Markdown text.
 * When oldText is empty or edit distance exceeds the bounded work budget, returns all current
 * lines as 'equal' (exact current source & line numbers, no animation stall — W14-13).
 */
export function computeLineDiff(oldText: string, newText: string, { sourceView = false } = {}): LineDiff[] {
  // Normalize CRLF and bare CR to LF for both preview and Source View so line numbers match markdown-it (W5-11).
  oldText = oldText.replace(/\r\n?/g, '\n');
  newText = newText.replace(/\r\n?/g, '\n');
  // First render: no animation
  if (!oldText) {
    return allEqualDiffs(newText);
  }
  if (oldText === newText) {
    return allEqualDiffs(newText);
  }

  // Ensure trailing newlines so diffLines treats each line independently
  const normalizedOld = oldText.endsWith('\n') ? oldText : oldText + '\n';
  const normalizedNew = newText.endsWith('\n') ? newText : newText + '\n';

  // Trim identical leading and trailing lines in O(N) so append-only and localized edits
  // on large documents never pay full Myers overhead (W14-13).
  const oldArr = normalizedOld.slice(0, -1).split('\n');
  const newArr = normalizedNew.slice(0, -1).split('\n');
  let prefix = 0;
  const minTotal = Math.min(oldArr.length, newArr.length);
  while (prefix < minTotal && oldArr[prefix] === newArr[prefix]) prefix++;
  let suffix = 0;
  while (
    suffix < minTotal - prefix &&
    oldArr[oldArr.length - 1 - suffix] === newArr[newArr.length - 1 - suffix]
  ) {
    suffix++;
  }

  const midOld = oldArr.slice(prefix, oldArr.length - suffix);
  const midNew = newArr.slice(prefix, newArr.length - suffix);

  let changes: Change[] | undefined;
  if (midOld.length === 0 && midNew.length === 0) {
    changes = [];
  } else if (midOld.length === 0) {
    changes = [{ added: true, removed: false, count: midNew.length, value: midNew.join('\n') + '\n' }];
  } else if (midNew.length === 0) {
    // Bound pure deletions to the same MAX_LINE_DIFF_EDIT_LENGTH budget as mixed diffs (WR-13).
    if (midOld.length > MAX_LINE_DIFF_EDIT_LENGTH) {
      return allEqualDiffs(newText);
    }
    changes = [{ added: false, removed: true, count: midOld.length, value: midOld.join('\n') + '\n' }];
  } else {
    // Reject high-churn rewrites in O(N) before invoking Myers whenever the multiset lower bound
    // already exceeds MAX_LINE_DIFF_EDIT_LENGTH, and bound Myers by both edit distance and time (W14-13).
    if (minPossibleEditDistance(midOld, midNew) > MAX_LINE_DIFF_EDIT_LENGTH) {
      return allEqualDiffs(newText);
    }
    changes = diffLines(midOld.join('\n') + '\n', midNew.join('\n') + '\n', {
      maxEditLength: MAX_LINE_DIFF_EDIT_LENGTH,
      timeout: MAX_LINE_DIFF_TIMEOUT_MS,
    });
    if (!changes) {
      // Budget exceeded: fall back to exact current text with no diff animation (W14-13).
      return allEqualDiffs(newText);
    }
  }

  const result: LineDiff[] = [];
  let oldLine = 1;
  let newLine = 1;

  for (let p = 0; p < prefix; p++) {
    result.push({
      type: 'equal',
      oldLineNumber: oldLine++,
      newLineNumber: newLine++,
      oldContent: newArr[p],
      newContent: newArr[p],
    });
  }

  for (let i = 0; i < changes.length; i++) {
    const change = changes[i];
    const next = changes[i + 1];

    if (change.removed && next?.added) {
      // Pair removed+added as modified lines
      const oldLines = change.value.replace(/\n$/, '').split('\n');
      const newLines = next.value.replace(/\n$/, '').split('\n');
      const minLen = Math.min(oldLines.length, newLines.length);

      for (let j = 0; j < minLen; j++) {
        result.push({
          type: 'modified',
          oldLineNumber: oldLine++,
          newLineNumber: newLine++,
          oldContent: oldLines[j],
          newContent: newLines[j],
        });
      }
      for (let j = minLen; j < oldLines.length; j++) {
        result.push({
          type: 'removed',
          oldLineNumber: oldLine++,
          newLineNumber: null,
          oldContent: oldLines[j],
          newContent: '',
        });
      }
      for (let j = minLen; j < newLines.length; j++) {
        result.push({
          type: 'added',
          oldLineNumber: null,
          newLineNumber: newLine++,
          oldContent: '',
          newContent: newLines[j],
        });
      }
      i++; // skip next (already consumed)
    } else if (change.removed) {
      const lines = change.value.replace(/\n$/, '').split('\n');
      for (const line of lines) {
        result.push({
          type: 'removed',
          oldLineNumber: oldLine++,
          newLineNumber: null,
          oldContent: line,
          newContent: '',
        });
      }
    } else if (change.added) {
      const lines = change.value.replace(/\n$/, '').split('\n');
      for (const line of lines) {
        result.push({
          type: 'added',
          oldLineNumber: null,
          newLineNumber: newLine++,
          oldContent: '',
          newContent: line,
        });
      }
    } else {
      // equal
      const lines = change.value.replace(/\n$/, '').split('\n');
      for (const line of lines) {
        result.push({
          type: 'equal',
          oldLineNumber: oldLine++,
          newLineNumber: newLine++,
          oldContent: line,
          newContent: line,
        });
      }
    }
  }

  for (let s = newArr.length - suffix; s < newArr.length; s++) {
    result.push({
      type: 'equal',
      oldLineNumber: oldLine++,
      newLineNumber: newLine++,
      oldContent: newArr[s],
      newContent: newArr[s],
    });
  }

  // diffLines treats a final newline as a delimiter. The source view represents
  // the empty row after it, just as its first render does.
  if (sourceView && newText.endsWith('\n')) {
    result.push({
      type: 'equal',
      oldLineNumber: oldText.endsWith('\n') ? oldLine : null,
      newLineNumber: newLine,
      oldContent: '',
      newContent: '',
    });
  }

  return result;
}

/**
 * Character-level diff for a single modified line, bounded by length and Myers edit distance
 * so rewritten long lines degrade cleanly to whole-line highlighting (W14-13).
 * Returns null when character diffing exceeds budget.
 */
export function computeCharDiffBounded(oldText: string, newText: string): CharDiff[] | null {
  if (oldText === newText) {
    return oldText ? [{ type: 'equal', value: oldText }] : [];
  }
  if (oldText.length > MAX_CHAR_DIFF_LINE_LENGTH || newText.length > MAX_CHAR_DIFF_LINE_LENGTH) {
    return null;
  }
  const changes: Change[] | undefined = diffChars(oldText, newText, {
    maxEditLength: MAX_CHAR_DIFF_EDIT_LENGTH,
    timeout: MAX_CHAR_DIFF_TIMEOUT_MS,
  });
  if (!changes) return null;
  return changes.map(c => ({
    type: c.added ? 'added' : c.removed ? 'removed' : 'equal',
    value: c.value,
  }));
}

/**
 * Character-level diff for a single modified line (falls back to removed+added pair when bounded).
 */
export function computeCharDiff(oldText: string, newText: string): CharDiff[] {
  const bounded = computeCharDiffBounded(oldText, newText);
  if (bounded) return bounded;
  const out: CharDiff[] = [];
  if (oldText) out.push({ type: 'removed', value: oldText });
  if (newText) out.push({ type: 'added', value: newText });
  return out;
}
