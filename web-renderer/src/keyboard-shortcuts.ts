/**
 * Shared keyboard modifier predicates so renderer keydown handlers never
 * intercept host window or OS shortcuts (e.g. Ctrl+Tab, Cmd+Shift+[, Cmd+Opt+C).
 */
export function isPlainTab(event: KeyboardEvent): boolean {
    return event.key === 'Tab' && !event.metaKey && !event.ctrlKey && !event.altKey;
}

export function isUnmodifiedKey(event: KeyboardEvent, keys: readonly string[]): boolean {
    return !event.metaKey && !event.ctrlKey && !event.altKey && keys.includes(event.key);
}

export function isCommandOnly(event: KeyboardEvent): boolean {
    return event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
}

export function isAltOnly(event: KeyboardEvent): boolean {
    return event.altKey && !event.metaKey && !event.ctrlKey && !event.shiftKey;
}

export function isCommandOrControlOnly(
    event: KeyboardEvent,
    options: { allowShift?: boolean } = {}
): boolean {
    const exclusivePrimary = event.metaKey !== event.ctrlKey;
    return exclusivePrimary && !event.altKey && (options.allowShift === true || !event.shiftKey);
}
