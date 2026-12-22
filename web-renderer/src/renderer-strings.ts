export type SupportedLanguage = 'en' | 'zh' | 'de' | 'fr' | 'es' | 'ar';

const SUPPORTED_LANGUAGES = new Set<SupportedLanguage>(['en', 'zh', 'de', 'fr', 'es', 'ar']);

export function currentRendererLanguage(override?: string): SupportedLanguage {
    const raw = (override || window.__fluxLang || navigator.language || 'en').split('-')[0].toLowerCase();
    return SUPPORTED_LANGUAGES.has(raw as SupportedLanguage) ? (raw as SupportedLanguage) : 'en';
}

export type RendererLabels = {
    typstLoading: string;
    typstRenderError: string;
    typstModuleUnavailable: string;
    diagramThemeRefreshError: string;
    mermaidSyntaxError: string;
    mermaidSizeLimitError: string;
    mermaidSizeLimitGuidance: string;
    diagramActionFailed: string;
    retry: string;
    showSourceCode: string;
    graphvizError: string;
    vegaError: string;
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
    diffDeleted: string;
    linkOpenFailed: string;
    copyLink: string;
    linkCopied: string;
    reportProblem: string;
    dismiss: string;
};

const labels: Record<SupportedLanguage, RendererLabels> = {
    en: {
        tsvColumn: 'Column',
        tsvRecordTooLarge: 'The first record exceeds the preview limit.',
        typstLoading: 'Rendering Typst…',
        typstRenderError: '⚠️ Typst Render Error',
        typstModuleUnavailable: '⚠️ Typst renderer unavailable',
        diagramThemeRefreshError: '⚠️ Diagram could not refresh for the current theme',
        mermaidSyntaxError: '⚠️ Mermaid Syntax Error',
        mermaidSizeLimitError: '⚠️ Mermaid Diagram Exceeds Size Limit',
        mermaidSizeLimitGuidance: 'This diagram exceeds Mermaid’s 50,000-character limit. Split it into smaller diagrams to preview or export it.',
        diagramActionFailed: 'Could not complete the diagram action.',
        retry: 'Try Again',
        showSourceCode: 'Show source code',
        graphvizError: 'GraphViz error',
        vegaError: 'Vega error',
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
        diffDeleted: 'deleted',
        linkOpenFailed: 'Could not open this link.',
        copyLink: 'Copy Link',
        linkCopied: 'Link copied.',
        reportProblem: 'Report This Problem',
        dismiss: 'Dismiss',
    },
    zh: {
        tsvColumn: '列',
        tsvRecordTooLarge: '首条记录超过预览限制。',
        typstLoading: '正在渲染 Typst…',
        typstRenderError: '⚠️ Typst 渲染错误',
        typstModuleUnavailable: '⚠️ Typst 渲染模块不可用',
        diagramThemeRefreshError: '⚠️ 图表未能随当前主题刷新',
        mermaidSyntaxError: '⚠️ Mermaid 语法错误',
        mermaidSizeLimitError: '⚠️ Mermaid 图表超过大小限制',
        mermaidSizeLimitGuidance: '此图表超过了 Mermaid 的 50,000 字符上限。请将其拆分为更小的图表后再预览或导出。',
        diagramActionFailed: '无法完成图表操作。',
        retry: '重试',
        showSourceCode: '显示源代码',
        graphvizError: 'GraphViz 错误',
        vegaError: 'Vega 错误',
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
        diffDeleted: '已删除',
        linkOpenFailed: '无法打开此链接。',
        copyLink: '复制链接',
        linkCopied: '已复制链接。',
        reportProblem: '报告此问题',
        dismiss: '关闭',
    },
    de: {
        tsvColumn: 'Spalte',
        tsvRecordTooLarge: 'Der erste Datensatz überschreitet das Vorschaulimit.',
        typstLoading: 'Typst wird gerendert…',
        typstRenderError: '⚠️ Typst-Renderfehler',
        typstModuleUnavailable: '⚠️ Typst-Renderer nicht verfügbar',
        diagramThemeRefreshError: '⚠️ Diagramm konnte für das aktuelle Design nicht aktualisiert werden',
        mermaidSyntaxError: '⚠️ Mermaid-Syntaxfehler',
        mermaidSizeLimitError: '⚠️ Mermaid-Diagramm überschreitet das Größenlimit',
        mermaidSizeLimitGuidance: 'Dieses Diagramm überschreitet das Limit von 50.000 Zeichen in Mermaid. Teile es in kleinere Diagramme auf.',
        diagramActionFailed: 'Die Diagrammaktion konnte nicht abgeschlossen werden.',
        retry: 'Erneut versuchen',
        showSourceCode: 'Quellcode anzeigen',
        graphvizError: 'GraphViz-Fehler',
        vegaError: 'Vega-Fehler',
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
        diffDeleted: 'gelöscht',
        linkOpenFailed: 'Dieser Link konnte nicht geöffnet werden.',
        copyLink: 'Link kopieren',
        linkCopied: 'Link kopiert.',
        reportProblem: 'Problem melden',
        dismiss: 'Schließen',
    },
    fr: {
        tsvColumn: 'Colonne',
        tsvRecordTooLarge: 'Le premier enregistrement dépasse la limite de prévisualisation.',
        typstLoading: 'Rendu Typst…',
        typstRenderError: '⚠️ Erreur de rendu Typst',
        typstModuleUnavailable: '⚠️ Module de rendu Typst indisponible',
        diagramThemeRefreshError: '⚠️ Le diagramme n’a pas pu être actualisé pour le thème actuel',
        mermaidSyntaxError: '⚠️ Erreur de syntaxe Mermaid',
        mermaidSizeLimitError: '⚠️ Le diagramme Mermaid dépasse la limite de taille',
        mermaidSizeLimitGuidance: 'Ce diagramme dépasse la limite de 50 000 caractères de Mermaid. Divisez-le en diagrammes plus petits.',
        diagramActionFailed: 'Impossible de terminer l’action sur le diagramme.',
        retry: 'Réessayer',
        showSourceCode: 'Afficher le code source',
        graphvizError: 'Erreur GraphViz',
        vegaError: 'Erreur Vega',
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
        diffDeleted: 'supprimé',
        linkOpenFailed: 'Impossible d’ouvrir ce lien.',
        copyLink: 'Copier le lien',
        linkCopied: 'Lien copié.',
        reportProblem: 'Signaler ce problème',
        dismiss: 'Fermer',
    },
    es: {
        tsvColumn: 'Columna',
        tsvRecordTooLarge: 'El primer registro supera el límite de vista previa.',
        typstLoading: 'Renderizando Typst…',
        typstRenderError: '⚠️ Error de renderizado de Typst',
        typstModuleUnavailable: '⚠️ Renderizador de Typst no disponible',
        diagramThemeRefreshError: '⚠️ El diagrama no pudo actualizarse para el tema actual',
        mermaidSyntaxError: '⚠️ Error de sintaxis de Mermaid',
        mermaidSizeLimitError: '⚠️ El diagrama de Mermaid supera el límite de tamaño',
        mermaidSizeLimitGuidance: 'Este diagrama supera el límite de 50 000 caracteres de Mermaid. Divídelo en diagramas más pequeños.',
        diagramActionFailed: 'No se pudo completar la acción del diagrama.',
        retry: 'Reintentar',
        showSourceCode: 'Mostrar código fuente',
        graphvizError: 'Error de GraphViz',
        vegaError: 'Error de Vega',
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
        diffDeleted: 'eliminado',
        linkOpenFailed: 'No se pudo abrir este enlace.',
        copyLink: 'Copiar enlace',
        linkCopied: 'Enlace copiado.',
        reportProblem: 'Informar del problema',
        dismiss: 'Cerrar',
    },
    ar: {
        tsvColumn: 'عمود',
        tsvRecordTooLarge: 'يتجاوز السجل الأول حد المعاينة.',
        typstLoading: 'جارٍ عرض Typst…',
        typstRenderError: '⚠️ خطأ في عرض Typst',
        typstModuleUnavailable: '⚠️ وحدة عرض Typst غير متاحة',
        diagramThemeRefreshError: '⚠️ تعذر تحديث المخطط للسمة الحالية',
        mermaidSyntaxError: '⚠️ خطأ في صياغة Mermaid',
        mermaidSizeLimitError: '⚠️ مخطط Mermaid يتجاوز حد الحجم',
        mermaidSizeLimitGuidance: 'يتجاوز هذا المخطط حد Mermaid البالغ 50,000 حرف. قسّمه إلى مخططات أصغر للمعاينة أو التصدير.',
        diagramActionFailed: 'تعذر إكمال إجراء المخطط.',
        retry: 'إعادة المحاولة',
        showSourceCode: 'عرض الشيفرة المصدرية',
        graphvizError: 'خطأ GraphViz',
        vegaError: 'خطأ Vega',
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
        diffDeleted: 'محذوف',
        linkOpenFailed: 'تعذر فتح هذا الرابط.',
        copyLink: 'نسخ الرابط',
        linkCopied: 'تم نسخ الرابط.',
        reportProblem: 'الإبلاغ عن هذه المشكلة',
        dismiss: 'إغلاق',
    },
};

export function rendererLabels(): RendererLabels {
    return labels[currentRendererLanguage()];
}
