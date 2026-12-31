import type { DefaultCopyFormat } from './selection-content';
import type { ReadingState } from './reading-state';

export interface RenderOptions {
    filename?: string;
    baseUrl?: string;
    isFileBacked?: boolean;
    canChooseImageFolder?: boolean;
    canOpenInHostApp?: boolean;
    theme?: string;
    appearanceMode?: 'system' | 'light' | 'dark';
    imageData?: Record<string, string>;
    imageAssets?: Record<string, string>;
    imageAliases?: Record<string, string>;
    nativeToolbarWidth?: number;
    fontSize?: number;
    codeHighlightTheme?: string;
    documentId?: string;
    readingState?: ReadingState;
    initialZoom?: number;
    enableMermaid?: boolean;
    enableKatex?: boolean;
    enableTypst?: boolean;
    enableEmoji?: boolean;
    context?: 'quicklook' | 'app' | 'finder';
    uiLanguage?: string;
    contentsSide?: string;
    collapseBlockquotes?: boolean;
    prevContent?: string;
    showLineNumbers?: boolean;
    showCopyButtons?: boolean;
    selectionCopy?: boolean;
    defaultCopyFormat?: DefaultCopyFormat;
    followFile?: boolean;
    followAppendBase?: number;
    followAutomaticUpdate?: boolean;
    /** Marks any tail render owned by an active Follow session (including forced Start/Resume) so stopping Follow cancels it before DOM commit (Q28-03). */
    followSessionRender?: boolean;
    sourceLineStart?: number;
    sourceLineStartUnknown?: boolean;
    windowStartsAfterByteZero?: boolean;
    progressive?: boolean;
    deferForSelection?: boolean;
    documentGeneration?: string;
    renderVersion?: number;
    format?: 'markdown' | 'tsv';
    isTruncated?: boolean;
}

export type RenderResult = void | { needsFullRender: true } | { pausedWhileWaiting: true } | { followInactive: true };

export type RenderLifecycleStatus = 'idle' | 'pending' | 'completed' | 'failed' | 'invalidated';

export interface RenderStatusSnapshot {
    status: RenderLifecycleStatus;
    generation: number;
    mode: 'preview' | 'source';
    documentGeneration?: string;
    renderVersion?: number;
    tsvLimited?: boolean;
    tsvTruncated?: boolean;
    frontMatterTruncated?: boolean;
    themePending?: boolean;
    themeError?: boolean;
    readingZoom?: number;
}

export interface ExportImageCandidate {
    url: string;
    descriptor?: string;
    isLocal: boolean;
    fragment?: string;
    selected?: boolean;
}

export interface ExportImageSlot {
    token: string;
    attribute: 'src' | 'srcset' | 'href' | 'xlink:href';
    required: boolean;
    groupId?: string;
    candidates: ExportImageCandidate[];
}

export interface ExportHTMLPackage {
    html: string;
    slots: ExportImageSlot[];
    status: 'ok' | 'failed';
    error?: string;
}
