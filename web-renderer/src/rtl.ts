// Match strong RTL letters only (excluding Arabic-Indic digits, marks, and punctuation) (W9-30).
const RTL_LETTER_REGEX = /(?=\p{L})[\u0590-\u05FF\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/gu;
const LETTER_REGEX = /\p{L}/gu;
const RTL_RATIO_THRESHOLD = 0.3;

export function detectRtlContent(text: string): boolean {
    if (!text || !text.trim()) return false;

    const letters = text.match(LETTER_REGEX);
    if (!letters || letters.length === 0) return false;

    const rtlMatches = text.match(RTL_LETTER_REGEX);
    const rtlCount = rtlMatches ? rtlMatches.length : 0;

    return rtlCount / letters.length > RTL_RATIO_THRESHOLD;
}
