export type SupportedLanguage = 'en' | 'zh' | 'de' | 'fr' | 'es' | 'ar';

const SUPPORTED_LANGUAGES = new Set<SupportedLanguage>(['en', 'zh', 'de', 'fr', 'es', 'ar']);

export function currentRendererLanguage(override?: string): SupportedLanguage {
    const raw = (override || window.__fluxLang || navigator.language || 'en').split('-')[0].toLowerCase();
    return SUPPORTED_LANGUAGES.has(raw as SupportedLanguage) ? (raw as SupportedLanguage) : 'en';
}

export type RendererLabels = {
    typstLoading: string;
    typstRenderError: string;
    typstErrorGuidance: string;
    typstModuleUnavailable: string;
    mermaidModuleUnavailable: string;
    vegaModuleUnavailable: string;
    graphvizModuleUnavailable: string;
    diagramModuleUnavailableGuidance: string;
    diagramThemeRefreshError: string;
    mermaidSyntaxError: string;
    mermaidErrorGuidance: string;
    mermaidSizeLimitError: string;
    mermaidSizeLimitGuidance: string;
    diagramActionFailed: string;
    diagramExportTooLarge: string;
    exportHtml: string;
    exportedMarkdownTitle: string;
    copyExceedsLimit: string;
    selectionCopyExceedsLimit: string;
    retry: string;
    showSourceCode: string;
    graphvizError: string;
    graphvizErrorGuidance: string;
    vegaError: string;
    vegaErrorGuidance: string;
    emptyGraphvizSource: string;
    renderingError: string;
    renderingErrorGuidance: string;
    sourceRenderingError: string;
    sourceRenderingErrorGuidance: string;
    technicalDetails: string;
    tsvColumn: string;
    tsvRecordTooLarge: string;
    tsvEmpty: string;
    tsvPreviewLimited: string;
    imageNotFound: string;
    mathUnsupportedResource: string;
    mathExpressionLimit: string;
    mathDocumentLimit: string;
    mathUnresolvedReference: string;
    mathSyntaxError: string;
    mathSyntaxGuidance: string;
    mathOutputError: string;
    mathOutputGuidance: string;
    mathModuleUnavailable: string;
    mathModuleUnavailableGuidance: string;
    diffDeleted: string;
    linkOpenFailed: string;
    copyLink: string;
    linkCopied: string;
    linkManualCopyLabel: string;
    linkManualCopyInstruction: string;
    reportProblem: string;
    dismiss: string;
    searchFindAsLiteral: string;
};

const labels: Record<SupportedLanguage, RendererLabels> = {
    en: {
        tsvColumn: 'Column',
        tsvRecordTooLarge: 'The first record exceeds the preview limit.',
        typstLoading: 'Rendering Typst…',
        typstRenderError: '⚠️ Typst Render Error',
        typstErrorGuidance: 'This Typst math block could not be rendered. Check the Typst syntax in the source or open Technical Details.',
        typstModuleUnavailable: '⚠️ Typst renderer unavailable',
        mermaidModuleUnavailable: '⚠️ Mermaid renderer unavailable',
        vegaModuleUnavailable: '⚠️ Vega renderer unavailable',
        graphvizModuleUnavailable: '⚠️ GraphViz renderer unavailable',
        diagramModuleUnavailableGuidance: 'Could not initialize the diagram renderer. Try again or reload the preview; export is unavailable until this diagram renders.',
        diagramThemeRefreshError: '⚠️ Diagram could not refresh for the current theme',
        mermaidSyntaxError: '⚠️ Mermaid Syntax Error',
        mermaidErrorGuidance: 'This Mermaid diagram could not be rendered. Check the diagram syntax in the source or open Technical Details.',
        mermaidSizeLimitError: '⚠️ Mermaid Diagram Exceeds Size Limit',
        mermaidSizeLimitGuidance: 'This diagram exceeds Mermaid’s 50,000-character limit. Split it into smaller diagrams to preview or export it.',
        diagramActionFailed: 'Could not complete the diagram action.',
        diagramExportTooLarge: 'This diagram exceeds the 8 MB standalone export limit. Use Export HTML or Export PDF instead.',
        exportHtml: 'Export HTML…',
        exportedMarkdownTitle: 'Exported Markdown',
        copyExceedsLimit: 'This block exceeds the 4 MB copy limit. Open the source file to copy it.',
        selectionCopyExceedsLimit: 'This selection exceeds the 4 MB copy limit. Open the document to copy it.',
        retry: 'Try Again',
        showSourceCode: 'Show source code',
        graphvizError: 'GraphViz error',
        graphvizErrorGuidance: 'This GraphViz diagram could not be rendered. Check the DOT syntax in the source or open Technical Details.',
        vegaError: 'Vega error',
        vegaErrorGuidance: 'This Vega chart could not be rendered. Check the chart specification in the source or open Technical Details.',
        emptyGraphvizSource: 'empty diagram source',
        renderingError: 'Rendering Error',
        renderingErrorGuidance: 'This preview could not be rendered. Try reloading the document or reporting the problem.',
        sourceRenderingError: 'Source Rendering Error',
        sourceRenderingErrorGuidance: 'Source view could not be rendered. Try reloading the document or reporting the problem.',
        technicalDetails: 'Technical Details',
        tsvEmpty: 'Empty TSV file',
        tsvPreviewLimited: 'Preview limited to the readable TSV range.',
        imageNotFound: '⚠️ Couldn’t load image',
        mathUnsupportedResource: 'This formula references an unsupported image resource.',
        mathExpressionLimit: 'This formula exceeds the 64 KB size limit. Simplify or split it into smaller formulas.',
        mathDocumentLimit: 'This document reached the math rendering limit. Split the document or reduce the number of formulas.',
        mathUnresolvedReference: 'This formula references a label that is not defined in this document. Check the equation label or \\eqref target.',
        mathSyntaxError: '⚠️ Math syntax error',
        mathSyntaxGuidance: 'This formula could not be parsed and blocks export. Check the TeX or MathML syntax in the source.',
        mathOutputError: '⚠️ Formula could not be rendered',
        mathOutputGuidance: 'This formula could not be rendered and blocks export. Check for unclosed delimiters or unsupported markup in the source.',
        mathModuleUnavailable: '⚠️ Math renderer unavailable',
        mathModuleUnavailableGuidance: 'Could not initialize the math renderer. Try again or reload the preview; export is unavailable until this formula renders.',
        diffDeleted: 'deleted',
        linkOpenFailed: 'Could not open this link.',
        copyLink: 'Copy Link',
        linkCopied: 'Link copied.',
        linkManualCopyLabel: 'Link URL to copy manually',
        linkManualCopyInstruction: 'Clipboard unavailable. Press ⌘C to copy the selected link.',
        reportProblem: 'Report This Problem',
        dismiss: 'Dismiss',
        searchFindAsLiteral: 'Find as literal text',
    },
    zh: {
        tsvColumn: '列',
        tsvRecordTooLarge: '首条记录超过预览限制。',
        typstLoading: '正在渲染 Typst…',
        typstRenderError: '⚠️ Typst 渲染错误',
        typstErrorGuidance: '无法渲染此 Typst 数学公式块。请检查源码中的 Typst 语法，或展开“技术详情”查看具体原因。',
        typstModuleUnavailable: '⚠️ Typst 渲染模块不可用',
        mermaidModuleUnavailable: '⚠️ Mermaid 渲染模块不可用',
        vegaModuleUnavailable: '⚠️ Vega 渲染模块不可用',
        graphvizModuleUnavailable: '⚠️ GraphViz 渲染模块不可用',
        diagramModuleUnavailableGuidance: '无法初始化图表渲染模块。请重试或重新加载预览；在该图表成功渲染前暂无法导出。',
        diagramThemeRefreshError: '⚠️ 图表未能随当前主题刷新',
        mermaidSyntaxError: '⚠️ Mermaid 语法错误',
        mermaidErrorGuidance: '无法渲染此 Mermaid 图表。请检查源码中的图表语法，或展开“技术详情”查看具体原因。',
        mermaidSizeLimitError: '⚠️ Mermaid 图表超过大小限制',
        mermaidSizeLimitGuidance: '此图表超过了 Mermaid 的 50,000 字符上限。请将其拆分为更小的图表后再预览或导出。',
        diagramActionFailed: '无法完成图表操作。',
        diagramExportTooLarge: '此图表超过 8 MB 单独导出上限，请改用导出 HTML 或导出 PDF。',
        exportHtml: '导出 HTML…',
        exportedMarkdownTitle: '导出的 Markdown',
        copyExceedsLimit: '此内容超过 4 MB 复制上限，请打开源文件进行复制。',
        selectionCopyExceedsLimit: '所选内容超过 4 MB 复制上限，请打开文档进行复制。',
        retry: '重试',
        showSourceCode: '显示源代码',
        graphvizError: 'GraphViz 错误',
        graphvizErrorGuidance: '无法渲染此 GraphViz 图表。请检查源码中的 DOT 语法，或展开“技术详情”查看具体原因。',
        vegaError: 'Vega 错误',
        vegaErrorGuidance: '无法渲染此 Vega 图表。请检查源码中的图表规范，或展开“技术详情”查看具体原因。',
        emptyGraphvizSource: '图表源为空',
        renderingError: '渲染错误',
        renderingErrorGuidance: '此预览未能完成渲染。请尝试重新加载文档或报告此问题。',
        sourceRenderingError: '源码渲染错误',
        sourceRenderingErrorGuidance: '源码视图未能完成渲染。请尝试重新加载文档或报告此问题。',
        technicalDetails: '技术详情',
        tsvEmpty: 'TSV 文件为空',
        tsvPreviewLimited: '预览仅显示可读取的 TSV 范围。',
        imageNotFound: '⚠️ 无法加载图片',
        mathUnsupportedResource: '此公式包含不受支持的图片资源。',
        mathExpressionLimit: '此公式超过 64 KB 大小限制。请简化或拆分为更小的公式。',
        mathDocumentLimit: '此文档已达到数学公式渲染上限。请拆分文档或减少公式数量。',
        mathUnresolvedReference: '此公式引用了文档中未定义的标签。请检查公式标签或 \\eqref 引用目标。',
        mathSyntaxError: '⚠️ 数学公式语法错误',
        mathSyntaxGuidance: '无法解析此数学公式，且当前会阻止导出。请检查源码中的 TeX 或 MathML 语法。',
        mathOutputError: '⚠️ 无法渲染此数学公式',
        mathOutputGuidance: '无法完成此数学公式的渲染，且当前会阻止导出。请检查源码中是否存在未闭合的分隔符或不受支持的标记。',
        mathModuleUnavailable: '⚠️ 数学公式渲染模块不可用',
        mathModuleUnavailableGuidance: '无法初始化数学公式渲染模块。请重试或重新加载预览；在该公式成功渲染前暂无法导出。',
        diffDeleted: '已删除',
        linkOpenFailed: '无法打开此链接。',
        copyLink: '复制链接',
        linkCopied: '已复制链接。',
        linkManualCopyLabel: '需手动复制的链接地址',
        linkManualCopyInstruction: '剪贴板不可用。请按 ⌘C 复制已选中的链接。',
        reportProblem: '报告此问题',
        dismiss: '关闭',
        searchFindAsLiteral: '按纯文本查找',
    },
    de: {
        tsvColumn: 'Spalte',
        tsvRecordTooLarge: 'Der erste Datensatz überschreitet das Vorschaulimit.',
        typstLoading: 'Typst wird gerendert…',
        typstRenderError: '⚠️ Typst-Renderfehler',
        typstErrorGuidance: 'Dieser Typst-Formelblock konnte nicht gerendert werden. Prüfe die Typst-Syntax in der Quelle oder öffne „Technische Details“.',
        typstModuleUnavailable: '⚠️ Typst-Renderer nicht verfügbar',
        mermaidModuleUnavailable: '⚠️ Mermaid-Renderer nicht verfügbar',
        vegaModuleUnavailable: '⚠️ Vega-Renderer nicht verfügbar',
        graphvizModuleUnavailable: '⚠️ GraphViz-Renderer nicht verfügbar',
        diagramModuleUnavailableGuidance: 'Der Diagramm-Renderer konnte nicht initialisiert werden. Versuche es erneut oder lade die Vorschau neu; der Export ist erst nach dem Rendern verfügbar.',
        diagramThemeRefreshError: '⚠️ Diagramm konnte für das aktuelle Design nicht aktualisiert werden',
        mermaidSyntaxError: '⚠️ Mermaid-Syntaxfehler',
        mermaidErrorGuidance: 'Dieses Mermaid-Diagramm konnte nicht gerendert werden. Prüfe die Diagrammsyntax in der Quelle oder öffne „Technische Details“.',
        mermaidSizeLimitError: '⚠️ Mermaid-Diagramm überschreitet das Größenlimit',
        mermaidSizeLimitGuidance: 'Dieses Diagramm überschreitet das Limit von 50.000 Zeichen in Mermaid. Teile es in kleinere Diagramme auf.',
        diagramActionFailed: 'Die Diagrammaktion konnte nicht abgeschlossen werden.',
        diagramExportTooLarge: 'Dieses Diagramm überschreitet das 8-MB-Limit für den Einzelexport. Verwende stattdessen HTML- oder PDF-Export.',
        exportHtml: 'Als HTML exportieren…',
        exportedMarkdownTitle: 'Exportiertes Markdown',
        copyExceedsLimit: 'Dieser Block überschreitet das 4-MB-Kopierlimit. Öffne die Quelldatei zum Kopieren.',
        selectionCopyExceedsLimit: 'Diese Auswahl überschreitet das 4-MB-Kopierlimit. Öffne das Dokument zum Kopieren.',
        retry: 'Erneut versuchen',
        showSourceCode: 'Quellcode anzeigen',
        graphvizError: 'GraphViz-Fehler',
        graphvizErrorGuidance: 'Dieses GraphViz-Diagramm konnte nicht gerendert werden. Prüfe die DOT-Syntax in der Quelle oder öffne „Technische Details“.',
        vegaError: 'Vega-Fehler',
        vegaErrorGuidance: 'Dieses Vega-Diagramm konnte nicht gerendert werden. Prüfe die Diagrammspezifikation in der Quelle oder öffne „Technische Details“.',
        emptyGraphvizSource: 'leere Diagrammquelle',
        renderingError: 'Renderfehler',
        renderingErrorGuidance: 'Diese Vorschau konnte nicht gerendert werden. Lade das Dokument neu oder melde das Problem.',
        sourceRenderingError: 'Quellcode-Renderfehler',
        sourceRenderingErrorGuidance: 'Die Quellcode-Ansicht konnte nicht gerendert werden. Lade das Dokument neu oder melde das Problem.',
        technicalDetails: 'Technische Details',
        tsvEmpty: 'Leere TSV-Datei',
        tsvPreviewLimited: 'Vorschau auf den lesbaren TSV-Bereich begrenzt.',
        imageNotFound: '⚠️ Bild konnte nicht geladen werden',
        mathUnsupportedResource: 'Diese Formel enthält eine nicht unterstützte Bildressource.',
        mathExpressionLimit: 'Diese Formel überschreitet das Größenlimit von 64 KB. Vereinfache oder teile sie in kleinere Formeln auf.',
        mathDocumentLimit: 'Dieses Dokument hat das Limit für das Rendern von Formeln erreicht. Teile das Dokument auf oder reduziere die Anzahl der Formeln.',
        mathUnresolvedReference: 'Diese Formel verweist auf eine im Dokument nicht definierte Marke. Prüfe das Gleichungslabel oder das \\eqref-Ziel.',
        mathSyntaxError: '⚠️ Formel-Syntaxfehler',
        mathSyntaxGuidance: 'Diese Formel konnte nicht geparst werden und blockiert den Export. Prüfe die TeX- oder MathML-Syntax in der Quelle.',
        mathOutputError: '⚠️ Formel konnte nicht gerendert werden',
        mathOutputGuidance: 'Diese Formel konnte nicht gerendert werden und blockiert den Export. Prüfe die Quelle auf nicht geschlossene Begrenzer oder nicht unterstütztes Markup.',
        mathModuleUnavailable: '⚠️ Formel-Renderer nicht verfügbar',
        mathModuleUnavailableGuidance: 'Der Formel-Renderer konnte nicht initialisiert werden. Versuche es erneut oder lade die Vorschau neu; der Export ist erst nach dem Rendern verfügbar.',
        diffDeleted: 'gelöscht',
        linkOpenFailed: 'Dieser Link konnte nicht geöffnet werden.',
        copyLink: 'Link kopieren',
        linkCopied: 'Link kopiert.',
        linkManualCopyLabel: 'Link-URL zum manuellen Kopieren',
        linkManualCopyInstruction: 'Zwischenablage nicht verfügbar. Drücke ⌘C, um den ausgewählten Link zu kopieren.',
        reportProblem: 'Problem melden',
        dismiss: 'Schließen',
        searchFindAsLiteral: 'Als normalen Text suchen',
    },
    fr: {
        tsvColumn: 'Colonne',
        tsvRecordTooLarge: 'Le premier enregistrement dépasse la limite de prévisualisation.',
        typstLoading: 'Rendu Typst…',
        typstRenderError: '⚠️ Erreur de rendu Typst',
        typstErrorGuidance: 'Impossible d’afficher ce bloc mathématique Typst. Vérifiez la syntaxe Typst dans la source ou ouvrez « Détails techniques ».',
        typstModuleUnavailable: '⚠️ Module de rendu Typst indisponible',
        mermaidModuleUnavailable: '⚠️ Module de rendu Mermaid indisponible',
        vegaModuleUnavailable: '⚠️ Module de rendu Vega indisponible',
        graphvizModuleUnavailable: '⚠️ Module de rendu GraphViz indisponible',
        diagramModuleUnavailableGuidance: 'Impossible d’initialiser le moteur de rendu du diagramme. Réessayez ou rechargez l’aperçu ; l’exportation est indisponible tant que ce diagramme n’est pas affiché.',
        diagramThemeRefreshError: '⚠️ Le diagramme n’a pas pu être actualisé pour le thème actuel',
        mermaidSyntaxError: '⚠️ Erreur de syntaxe Mermaid',
        mermaidErrorGuidance: 'Impossible d’afficher ce diagramme Mermaid. Vérifiez sa syntaxe dans la source ou ouvrez « Détails techniques ».',
        mermaidSizeLimitError: '⚠️ Le diagramme Mermaid dépasse la limite de taille',
        mermaidSizeLimitGuidance: 'Ce diagramme dépasse la limite de 50 000 caractères de Mermaid. Divisez-le en diagrammes plus petits.',
        diagramActionFailed: 'Impossible de terminer l’action sur le diagramme.',
        diagramExportTooLarge: 'Ce diagramme dépasse la limite d’exportation autonome de 8 Mo. Utilisez plutôt l’exportation HTML ou PDF.',
        exportHtml: 'Exporter en HTML…',
        exportedMarkdownTitle: 'Markdown exporté',
        copyExceedsLimit: 'Ce bloc dépasse la limite de copie de 4 Mo. Ouvrez le fichier source pour le copier.',
        selectionCopyExceedsLimit: 'Cette sélection dépasse la limite de copie de 4 Mo. Ouvrez le document pour la copier.',
        retry: 'Réessayer',
        showSourceCode: 'Afficher le code source',
        graphvizError: 'Erreur GraphViz',
        graphvizErrorGuidance: 'Impossible d’afficher ce diagramme GraphViz. Vérifiez la syntaxe DOT dans la source ou ouvrez « Détails techniques ».',
        vegaError: 'Erreur Vega',
        vegaErrorGuidance: 'Impossible d’afficher ce graphique Vega. Vérifiez sa spécification dans la source ou ouvrez « Détails techniques ».',
        emptyGraphvizSource: 'source de diagramme vide',
        renderingError: 'Erreur de rendu',
        renderingErrorGuidance: 'Impossible d’afficher cet aperçu. Essayez de recharger le document ou de signaler le problème.',
        sourceRenderingError: 'Erreur de rendu du code source',
        sourceRenderingErrorGuidance: 'Impossible d’afficher la vue source. Essayez de recharger le document ou de signaler le problème.',
        technicalDetails: 'Détails techniques',
        tsvEmpty: 'Fichier TSV vide',
        tsvPreviewLimited: 'Aperçu limité à la plage TSV lisible.',
        imageNotFound: '⚠️ Impossible de charger l’image',
        mathUnsupportedResource: 'Cette formule contient une image non prise en charge.',
        mathExpressionLimit: 'Cette formule dépasse la limite de 64 Ko. Simplifiez-la ou divisez-la en formules plus courtes.',
        mathDocumentLimit: 'Ce document a atteint la limite de rendu mathématique. Divisez le document ou réduisez le nombre de formules.',
        mathUnresolvedReference: 'Cette formule référence une étiquette introuvable dans ce document. Vérifiez l’étiquette d’équation ou la cible \\eqref.',
        mathSyntaxError: '⚠️ Erreur de syntaxe mathématique',
        mathSyntaxGuidance: 'Impossible d’analyser cette formule ; l’exportation est bloquée. Vérifiez la syntaxe TeX ou MathML dans la source.',
        mathOutputError: '⚠️ Impossible d’afficher cette formule',
        mathOutputGuidance: 'Impossible de rendre cette formule ; l’exportation est bloquée. Vérifiez les délimiteurs non fermés ou le balisage non pris en charge dans la source.',
        mathModuleUnavailable: '⚠️ Module de rendu mathématique indisponible',
        mathModuleUnavailableGuidance: 'Impossible d’initialiser le moteur de rendu mathématique. Réessayez ou rechargez l’aperçu ; l’exportation est indisponible tant que cette formule n’est pas affichée.',
        diffDeleted: 'supprimé',
        linkOpenFailed: 'Impossible d’ouvrir ce lien.',
        copyLink: 'Copier le lien',
        linkCopied: 'Lien copié.',
        linkManualCopyLabel: 'URL du lien à copier manuellement',
        linkManualCopyInstruction: 'Presse-papiers indisponible. Appuyez sur ⌘C pour copier le lien sélectionné.',
        reportProblem: 'Signaler ce problème',
        dismiss: 'Fermer',
        searchFindAsLiteral: 'Rechercher comme texte brut',
    },
    es: {
        tsvColumn: 'Columna',
        tsvRecordTooLarge: 'El primer registro supera el límite de vista previa.',
        typstLoading: 'Renderizando Typst…',
        typstRenderError: '⚠️ Error de renderizado de Typst',
        typstErrorGuidance: 'No se pudo renderizar este bloque matemático de Typst. Revisa la sintaxis de Typst en el origen o abre «Detalles técnicos».',
        typstModuleUnavailable: '⚠️ Renderizador de Typst no disponible',
        mermaidModuleUnavailable: '⚠️ Renderizador de Mermaid no disponible',
        vegaModuleUnavailable: '⚠️ Renderizador de Vega no disponible',
        graphvizModuleUnavailable: '⚠️ Renderizador de GraphViz no disponible',
        diagramModuleUnavailableGuidance: 'No se pudo inicializar el renderizador del diagrama. Inténtalo de nuevo o recarga la vista previa; la exportación no estará disponible hasta que este diagrama se renderice.',
        diagramThemeRefreshError: '⚠️ El diagrama no pudo actualizarse para el tema actual',
        mermaidSyntaxError: '⚠️ Error de sintaxis de Mermaid',
        mermaidErrorGuidance: 'No se pudo renderizar este diagrama de Mermaid. Revisa la sintaxis en el origen o abre «Detalles técnicos».',
        mermaidSizeLimitError: '⚠️ El diagrama de Mermaid supera el límite de tamaño',
        mermaidSizeLimitGuidance: 'Este diagrama supera el límite de 50 000 caracteres de Mermaid. Divídelo en diagramas más pequeños.',
        diagramActionFailed: 'No se pudo completar la acción del diagrama.',
        diagramExportTooLarge: 'Este diagrama supera el límite de 8 MB para exportación individual. Usa Exportar HTML o Exportar PDF.',
        exportHtml: 'Exportar HTML…',
        exportedMarkdownTitle: 'Markdown exportado',
        copyExceedsLimit: 'Este bloque supera el límite de copia de 4 MB. Abre el archivo fuente para copiarlo.',
        selectionCopyExceedsLimit: 'Esta selección supera el límite de copia de 4 MB. Abre el documento para copiarla.',
        retry: 'Reintentar',
        showSourceCode: 'Mostrar código fuente',
        graphvizError: 'Error de GraphViz',
        graphvizErrorGuidance: 'No se pudo renderizar este diagrama de GraphViz. Revisa la sintaxis DOT en el origen o abre «Detalles técnicos».',
        vegaError: 'Error de Vega',
        vegaErrorGuidance: 'No se pudo renderizar este gráfico de Vega. Revisa su especificación en el origen o abre «Detalles técnicos».',
        emptyGraphvizSource: 'fuente de diagrama vacía',
        renderingError: 'Error de renderizado',
        renderingErrorGuidance: 'No se pudo renderizar esta vista previa. Intenta recargar el documento o informar del problema.',
        sourceRenderingError: 'Error de renderizado del código fuente',
        sourceRenderingErrorGuidance: 'No se pudo renderizar la vista de código fuente. Intenta recargar el documento o informar del problema.',
        technicalDetails: 'Detalles técnicos',
        tsvEmpty: 'Archivo TSV vacío',
        tsvPreviewLimited: 'La vista previa está limitada al rango TSV legible.',
        imageNotFound: '⚠️ No se pudo cargar la imagen',
        mathUnsupportedResource: 'Esta fórmula incluye una imagen que no es compatible.',
        mathExpressionLimit: 'Esta fórmula supera el límite de 64 KB. Simplifícala o divídela en fórmulas más pequeñas.',
        mathDocumentLimit: 'Este documento alcanzó el límite de renderizado matemático. Divide el documento o reduce la cantidad de fórmulas.',
        mathUnresolvedReference: 'Esta fórmula hace referencia a una etiqueta que no está definida en este documento. Revisa la etiqueta de la ecuación o el destino de \\eqref.',
        mathSyntaxError: '⚠️ Error de sintaxis matemática',
        mathSyntaxGuidance: 'No se pudo analizar esta fórmula y bloquea la exportación. Revisa la sintaxis TeX o MathML en el origen.',
        mathOutputError: '⚠️ No se pudo renderizar esta fórmula',
        mathOutputGuidance: 'No se pudo renderizar esta fórmula y bloquea la exportación. Revisa si hay delimitadores sin cerrar o marcado no compatible en el origen.',
        mathModuleUnavailable: '⚠️ Renderizador matemático no disponible',
        mathModuleUnavailableGuidance: 'No se pudo inicializar el renderizador matemático. Inténtalo de nuevo o recarga la vista previa; la exportación no estará disponible hasta que esta fórmula se renderice.',
        diffDeleted: 'eliminado',
        linkOpenFailed: 'No se pudo abrir este enlace.',
        copyLink: 'Copiar enlace',
        linkCopied: 'Enlace copiado.',
        linkManualCopyLabel: 'URL del enlace para copiar manualmente',
        linkManualCopyInstruction: 'Portapapeles no disponible. Pulsa ⌘C para copiar el enlace seleccionado.',
        reportProblem: 'Informar del problema',
        dismiss: 'Cerrar',
        searchFindAsLiteral: 'Buscar como texto literal',
    },
    ar: {
        tsvColumn: 'عمود',
        tsvRecordTooLarge: 'يتجاوز السجل الأول حد المعاينة.',
        typstLoading: 'جارٍ عرض Typst…',
        typstRenderError: '⚠️ خطأ في عرض Typst',
        typstErrorGuidance: 'تعذر عرض كتلة Typst الرياضية هذه. راجع صياغة Typst في المصدر أو افتح «التفاصيل التقنية».',
        typstModuleUnavailable: '⚠️ وحدة عرض Typst غير متاحة',
        mermaidModuleUnavailable: '⚠️ وحدة عرض Mermaid غير متاحة',
        vegaModuleUnavailable: '⚠️ وحدة عرض Vega غير متاحة',
        graphvizModuleUnavailable: '⚠️ وحدة عرض GraphViz غير متاحة',
        diagramModuleUnavailableGuidance: 'تعذر تهيئة وحدة عرض المخطط. أعد المحاولة أو أعد تحميل المعاينة؛ التصدير غير متاح حتى يكتمل عرض هذا المخطط.',
        diagramThemeRefreshError: '⚠️ تعذر تحديث المخطط للسمة الحالية',
        mermaidSyntaxError: '⚠️ خطأ في صياغة Mermaid',
        mermaidErrorGuidance: 'تعذر عرض مخطط Mermaid هذا. راجع صياغة المخطط في المصدر أو افتح «التفاصيل التقنية».',
        mermaidSizeLimitError: '⚠️ مخطط Mermaid يتجاوز حد الحجم',
        mermaidSizeLimitGuidance: 'يتجاوز هذا المخطط حد Mermaid البالغ 50,000 حرف. قسّمه إلى مخططات أصغر للمعاينة أو التصدير.',
        diagramActionFailed: 'تعذر إكمال إجراء المخطط.',
        diagramExportTooLarge: 'يتجاوز هذا المخطط حد التصدير المستقل البالغ 8 ميغابايت. استخدم تصدير HTML أو PDF بدلًا من ذلك.',
        exportHtml: 'تصدير HTML…',
        exportedMarkdownTitle: 'مستند Markdown مُصدَّر',
        copyExceedsLimit: 'تتجاوز هذه الكتلة حد النسخ البالغ 4 ميغابايت. افتح الملف المصدري لنسخها.',
        selectionCopyExceedsLimit: 'يتجاوز هذا التحديد حد النسخ البالغ 4 ميغابايت. افتح المستند لنسخه.',
        retry: 'إعادة المحاولة',
        showSourceCode: 'عرض الشيفرة المصدرية',
        graphvizError: 'خطأ GraphViz',
        graphvizErrorGuidance: 'تعذر عرض مخطط GraphViz هذا. راجع صياغة DOT في المصدر أو افتح «التفاصيل التقنية».',
        vegaError: 'خطأ Vega',
        vegaErrorGuidance: 'تعذر عرض رسم Vega البياني هذا. راجع مواصفات الرسم في المصدر أو افتح «التفاصيل التقنية».',
        emptyGraphvizSource: 'مصدر المخطط فارغ',
        renderingError: 'خطأ في العرض',
        renderingErrorGuidance: 'تعذر عرض هذه المعاينة. جرّب إعادة تحميل المستند أو الإبلاغ عن المشكلة.',
        sourceRenderingError: 'خطأ في عرض الشيفرة المصدرية',
        sourceRenderingErrorGuidance: 'تعذر عرض الشيفرة المصدرية. جرّب إعادة تحميل المستند أو الإبلاغ عن المشكلة.',
        technicalDetails: 'التفاصيل التقنية',
        tsvEmpty: 'ملف TSV فارغ',
        tsvPreviewLimited: 'المعاينة محدودة بنطاق TSV القابل للقراءة.',
        imageNotFound: '⚠️ تعذر تحميل الصورة',
        mathUnsupportedResource: 'تحتوي هذه الصيغة على صورة غير مدعومة.',
        mathExpressionLimit: 'تتجاوز هذه الصيغة حد الحجم البالغ 64 كيلوبايت. بسّطها أو قسّمها إلى صيغ أصغر.',
        mathDocumentLimit: 'بلغ هذا المستند الحد الأقصى لعرض الصيغ الرياضية. قسّم المستند أو قلّل عدد الصيغ.',
        mathUnresolvedReference: 'تشير هذه الصيغة إلى تسمية غير معرّفة في هذا المستند. راجع تسمية المعادلة أو هدف \\eqref.',
        mathSyntaxError: '⚠️ خطأ في صياغة المعادلة',
        mathSyntaxGuidance: 'تعذر تحليل هذه الصيغة مما يمنع التصدير. راجع صياغة TeX أو MathML في المصدر.',
        mathOutputError: '⚠️ تعذر عرض هذه الصيغة',
        mathOutputGuidance: 'تعذر عرض هذه الصيغة مما يمنع التصدير. تحقق من عدم وجود محددات غير مغلقة أو ترميز غير مدعوم في المصدر.',
        mathModuleUnavailable: '⚠️ وحدة عرض الصيغ الرياضية غير متاحة',
        mathModuleUnavailableGuidance: 'تعذر تهيئة وحدة عرض الصيغ الرياضية. أعد المحاولة أو أعد تحميل المعاينة؛ التصدير غير متاح حتى يكتمل عرض هذه الصيغة.',
        diffDeleted: 'محذوف',
        linkOpenFailed: 'تعذر فتح هذا الرابط.',
        copyLink: 'نسخ الرابط',
        linkCopied: 'تم نسخ الرابط.',
        linkManualCopyLabel: 'رابط النسخ اليدوي',
        linkManualCopyInstruction: 'الحافظة غير متاحة. اضغط ⌘C لنسخ الرابط المحدد.',
        reportProblem: 'الإبلاغ عن هذه المشكلة',
        dismiss: 'إغلاق',
        searchFindAsLiteral: 'البحث كنص حرفي',
    },
};

export function rendererLabels(): RendererLabels {
    return labels[currentRendererLanguage()];
}

export function rendererLabelsForLanguage(lang?: string): RendererLabels {
    return labels[currentRendererLanguage(lang)];
}
