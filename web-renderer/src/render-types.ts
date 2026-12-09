import type { DefaultCopyFormat } from './selection-content';
import type { ReadingState } from './reading-state';

export interface RenderOptions {
    filename?: string;
    baseUrl?: string;
    canChooseImageFolder?: boolean;
    theme?: string;
    imageData?: Record<string, string>;
    fontSize?: number;
    codeHighlightTheme?: string;
    documentId?: string;
    readingState?: ReadingState;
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
    sourceLineStart?: number;
    progressive?: boolean;
    documentGeneration?: string;
    renderVersion?: number;
    format?: 'markdown' | 'tsv';
    isTruncated?: boolean;
}

export type RenderResult = void | { needsFullRender: true };
