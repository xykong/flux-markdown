declare module 'markdown-it-emoji/lib/data/full.json' {
    const definitions: Record<string, string>;
    export default definitions;
}

declare module 'markdown-it-emoji/lib/data/shortcuts' {
    const shortcuts: Record<string, string[]>;
    export default shortcuts;
}

declare module 'markdown-it-emoji' {
    import type MarkdownIt from 'markdown-it';
    const plugin: (md: MarkdownIt, options?: Record<string, unknown>) => void;
    export default plugin;
}

declare module 'markdown-it-footnote' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-task-lists' {
    import type { PluginWithOptions } from 'markdown-it';
    const plugin: PluginWithOptions<Record<string, unknown>>;
    export default plugin;
}

declare module 'markdown-it-mark' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-sub' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-sup' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-anchor' {
    import type { PluginWithOptions } from 'markdown-it';
    const plugin: PluginWithOptions<Record<string, unknown>>;
    export default plugin;
}

declare module 'markdown-it-deflist' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-abbr' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'markdown-it-ins' {
    import type { PluginSimple } from 'markdown-it';
    const plugin: PluginSimple;
    export default plugin;
}

declare module 'vega-lite' {
    export function compile(spec: Record<string, unknown>, options?: Record<string, unknown>): { spec: Record<string, unknown> };
}

declare module 'turndown-plugin-gfm' {
    import type TurndownService from 'turndown';
    export const gfm: TurndownService.Plugin;
}

declare module '*?url' {
    const url: string;
    export default url;
}

declare module '*?worker' {
    class ViteWorker extends Worker {
        constructor(options?: { name?: string });
    }
    export default ViteWorker;
}

declare module '*.css';

interface WebkitMessageHandlers {
    selectionCopy?: { postMessage: (request: { id: string; generation: string; text: string }) => void };
    readingJourney?: { postMessage: (request: Record<string, unknown>) => void };
    diagramAction?: { postMessage: (request: Record<string, unknown>) => void };
    blockCopy?: { postMessage: (request: { id: string; generation: string; text: string }) => void };
    errorFeedback?: { postMessage: (event: { action: string; kind: string; generation: string; id: string; reason?: string; lineStart?: number; lineEnd?: number }) => void };
    readingToolsLayout?: { postMessage: (layout: { rightInset: number }) => void };
    domCommitted?: { postMessage: (payload: { generation: string; renderVersion?: number }) => void };
    logger?: { postMessage: (msg: string) => void };
    linkClicked?: { postMessage: (href: string) => void };
}

interface Window {
    __fluxContext?: string;
    __fluxLang?: string;
    webkit?: {
        messageHandlers?: WebkitMessageHandlers;
    };
    navigateDocumentPosition: (position: import('./position-navigation').DocumentPosition) => boolean;
    waitForRenderComplete: () => Promise<void>;
    waitForExportReady: (timeoutMs?: number) => Promise<void>;
    prepareExport: () => Promise<import('./export-readiness').ExportPreparation>;
    cancelPendingRender: (generation?: string) => { cancelled: boolean; committed: boolean };
    invalidateRender: () => void;
    resetDocumentSurface: () => void;
    verifyQuickLookProbe: (heading: string, boldText: string) => boolean;
    renderMarkdown: (text: string, options?: import('./render-types').RenderOptions) => Promise<import('./render-types').RenderResult>;
    renderSource: (text: string, theme: string, prevContent?: string, options?: import('./render-types').RenderOptions) => void | Promise<void>;
    clearDiffMarks: () => void;
    setContentsSide: (side: string) => void;
    updateTheme: (theme: string) => void;
    exportHTML: () => string;
    exportHTMLPackage: () => Promise<import('./render-types').ExportHTMLPackage>;
    lastRenderStatus: () => import('./render-types').RenderStatusSnapshot;
    setNativeToolbarWidth: (width: number | null) => void;
    setZoomLevel: (level: number, point?: import('./reading-zoom').ZoomPoint) => void;
    resetZoomAt: (point: import('./reading-zoom').ZoomPoint) => number | null;
    applyPinchZoom: (base: number, delta: number, point: import('./reading-zoom').ZoomPoint) => number | null;
    requestPinchZoom: (base: number, delta: number, point: import('./reading-zoom').ZoomPoint) => number | null;
    requestZoomLevel: (level: number, point?: import('./reading-zoom').ZoomPoint) => void;
    applyRestoredZoomLevel: (level: number) => void;
    stepReadingZoom: (delta: number | null) => number | null;
    closeDiagramFocus: (options?: { restoreState?: boolean }) => boolean;
    scrollReadingSurface: (deltaX: number, deltaY: number) => void;
    diagramActionResult: (id: string, generation: string, status: string, effectiveAction?: string) => void;
    captureReadingState: () => import('./reading-state').ReadingState;
    restoreReadingState: (state: import('./reading-state').ReadingState, options?: import('./reading-state').RestoreReadingStateOptions) => boolean;
    restoreReadingStateWithResult: (state: import('./reading-state').ReadingState, options?: import('./reading-state').RestoreReadingStateOptions) => import('./reading-state').RestoreReadingStateResult;
    restoreLegacyScrollOffset: (top: number, expectedGeneration?: string, options?: { force?: boolean }) => { applied: boolean; skippedUserInput: boolean };
    bindReadingDocumentIdentity: (documentId: string, expectedGeneration: string, saved?: import('./reading-state').ReadingState) => boolean;
    bindReadingDocumentIdentityWithResult: (documentId: string, expectedGeneration: string, saved?: import('./reading-state').ReadingState) => import('./reading-state').BindReadingDocumentIdentityResult;
    resyncScrollPosition: () => void;
    navigateReadingHistory: (direction: number) => void;
    updateReadingNavigation: (back?: boolean, forward?: boolean) => void;
    blockCopyResult: (id: string, generation: string, success: boolean) => void;
    setFeedbackGeneration: (generation: string, options?: { sameDocument?: boolean }) => void;
    setFontSize: (px: number) => boolean;
    setDefaultCopyFormat: (format: string) => void;
    adjustFontSize: (delta: number) => void;
    showSearch: () => boolean;
    isSearchBlockedByOverlay: () => boolean;
    waitForSearchAvailable: (timeoutMs?: number) => Promise<boolean>;
    hideSearch: () => void;
    toggleSearch: () => boolean;
    toggleSearchWithStatus?: () => 'opened' | 'closed' | 'blocked' | 'unavailable';
    getReadingZoom?: () => number;
    showHelp: () => boolean;
    hideHelp: () => void;
    toggleHelp: () => boolean;
    setQuickLookFollow: (enabled: boolean) => void;
    quickLookFollowStatus: () => { active: boolean; paused: boolean; selected: boolean; copying: boolean };
    copyQuickLookSelection?: (format?: 'plain' | 'markdown') => void;
    quickLookFollowWaiting?: (on: boolean) => void;
}
