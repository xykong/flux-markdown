import AppKit

/// Shared native macOS visual primitives for feedback dialogs and in-window error notices.
/// Designed for macOS 11+ with live Light/Dark appearance updates and RTL Auto Layout support.
enum FeedbackPanelStyle {
    static let windowHorizontalPadding: CGFloat = 20
    static let sectionSpacing: CGFloat = 14
    static let cardCornerRadius: CGFloat = 10
    static let editorCornerRadius: CGFloat = 8
    static let bannerCornerRadius: CGFloat = 9

    /// True while running inside XCTest so automated test suites never pop live AppKit panels
    /// or steal keyboard focus on the developer's desktop.
    static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// Loads an SF Symbol safely across macOS 11+, trying fallback names when newer symbols are unavailable.
    static func symbol(
        _ primary: String,
        fallbacks: [String] = [],
        pointSize: CGFloat = 14,
        weight: NSFont.Weight = .medium,
        accessibilityDescription: String? = nil
    ) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        for name in [primary] + fallbacks {
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) {
                return img.withSymbolConfiguration(config) ?? img
            }
        }
        return nil
    }

    /// Picks a contextual SF Symbol and semantic tint for each error category.
    static func badgeStyle(for kind: FailureKind) -> (symbol: String, fallbacks: [String], color: NSColor) {
        switch kind {
        case .renderer, .rendererResources, .fileRead, .fileTooLarge, .reload, .source:
            return ("exclamationmark.triangle.fill", ["exclamationmark.circle.fill"], .systemOrange)
        case .diagram, .mermaid, .typst, .graphviz, .vega, .math:
            return ("function", ["chart.bar.doc.horizontal", "exclamationmark.triangle.fill"], .systemOrange)
        case .images:
            return ("photo.badge.exclamationmark", ["photo.fill", "exclamationmark.triangle.fill"], .systemOrange)
        case .exportPDF, .exportHTML, .diagramExport, .fileSave:
            return ("square.and.arrow.up.trianglebadge.exclamationmark", ["doc.text.fill", "square.and.arrow.up"], .systemOrange)
        case .copy:
            return ("doc.on.clipboard", ["doc.on.doc", "exclamationmark.circle.fill"], .systemOrange)
        case .update, .relaunch:
            return ("arrow.down.circle.fill", ["arrow.clockwise.circle.fill"], .controlAccentColor)
        case .quickLook:
            return ("eye.trianglebadge.exclamationmark", ["eye.fill"], .systemOrange)
        case .previewLimit, .previewLimitBeyondApp:
            return ("doc.badge.ellipsis", ["doc.text.fill"], .controlAccentColor)
        case .link, .browser, .attribution:
            return ("link.badge.plus", ["safari.fill", "exclamationmark.circle.fill"], .systemOrange)
        case .search:
            return ("magnifyingglass.circle.fill", ["magnifyingglass"], .systemOrange)
        case .usageSettings:
            return ("gearshape.fill", ["slider.horizontal.3"], .systemOrange)
        case .general:
            return ("bubble.left.and.exclamationmark.bubble.right.fill", ["exclamationmark.bubble.fill", "ant.fill"], .controlAccentColor)
        }
    }

    static func makeSectionTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    static func makeHairlineSeparator() -> NSView {
        let sep = FeedbackHairlineSeparator()
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return sep
    }

    static func stylePrimaryButton(_ button: NSButton) {
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.bezelColor = .controlAccentColor
    }

    static func layoutDirection(for uiLanguage: String) -> NSUserInterfaceLayoutDirection {
        let code: String
        if uiLanguage.isEmpty || uiLanguage == "system" {
            code = Locale.preferredLanguages.first ?? Locale.current.identifier
        } else {
            code = uiLanguage
        }
        return Locale.characterDirection(forLanguage: code) == .rightToLeft ? .rightToLeft : .leftToRight
    }

    static func styleSecondaryButton(_ button: NSButton, symbolName: String? = nil, fallbacks: [String] = [], destructive: Bool = false) {
        button.bezelStyle = .rounded
        button.controlSize = .regular
        if let symbolName, let img = symbol(symbolName, fallbacks: fallbacks, pointSize: 11.5, weight: .medium) {
            button.image = img
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
        }
        if destructive {
            button.contentTintColor = .systemRed
        }
    }

    fileprivate static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

/// Adaptive full-window backdrop providing subtle canvas contrast behind grouped cards in both Light and Dark modes.
final class FeedbackCanvasView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = FeedbackPanelStyle.isDark(effectiveAppearance)
            let canvas = dark
                ? NSColor(srgbRed: 0.118, green: 0.118, blue: 0.128, alpha: 1.0)
                : NSColor(srgbRed: 0.961, green: 0.963, blue: 0.971, alpha: 1.0)
            layer?.backgroundColor = canvas.cgColor
        }
    }
}

/// Adaptive 1pt hairline separator with delicate Apple-native contrast in Light and Dark modes.
final class FeedbackHairlineSeparator: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = FeedbackPanelStyle.isDark(effectiveAppearance)
            let color = dark
                ? NSColor.white.withAlphaComponent(0.09)
                : NSColor.black.withAlphaComponent(0.075)
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// Adaptive rounded surface container supporting grouped cards, recessed wells, header washes, and semantic callouts.
final class FeedbackSurfaceCard: NSView {
    enum Variant {
        case card
        case headerWash
        case footerBar
        case insetWell
        case statusInfo
        case statusWarning
        case statusError
        case statusSuccess
    }

    var variant: Variant {
        didSet { needsDisplay = true }
    }
    var cornerRadius: CGFloat {
        didSet {
            layer?.cornerRadius = cornerRadius
            needsDisplay = true
        }
    }
    var isFocused: Bool = false {
        didSet {
            if oldValue != isFocused {
                needsDisplay = true
            }
        }
    }

    override var wantsUpdateLayer: Bool { true }

    init(variant: Variant, cornerRadius: CGFloat = FeedbackPanelStyle.cardCornerRadius) {
        self.variant = variant
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = variant != .card
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = FeedbackPanelStyle.isDark(effectiveAppearance)
            layer?.cornerRadius = cornerRadius
            layer?.shadowOpacity = 0

            switch variant {
            case .card:
                let fill = dark
                    ? NSColor(srgbRed: 0.165, green: 0.165, blue: 0.180, alpha: 1.0)
                    : NSColor.white
                let border = dark
                    ? NSColor.white.withAlphaComponent(0.09)
                    : NSColor.black.withAlphaComponent(0.08)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1
                if !dark {
                    layer?.shadowColor = NSColor.black.cgColor
                    layer?.shadowOpacity = 0.045
                    layer?.shadowRadius = 4
                    layer?.shadowOffset = CGSize(width: 0, height: -1)
                }

            case .headerWash:
                let fill = dark
                    ? NSColor(srgbRed: 0.145, green: 0.145, blue: 0.158, alpha: 1.0)
                    : NSColor.white
                layer?.backgroundColor = fill.cgColor
                layer?.borderWidth = 0

            case .footerBar:
                let fill = dark
                    ? NSColor(srgbRed: 0.138, green: 0.138, blue: 0.150, alpha: 1.0)
                    : NSColor(srgbRed: 0.978, green: 0.980, blue: 0.985, alpha: 1.0)
                layer?.backgroundColor = fill.cgColor
                layer?.borderWidth = 0

            case .insetWell:
                let fill = dark
                    ? NSColor(srgbRed: 0.105, green: 0.105, blue: 0.118, alpha: 1.0)
                    : NSColor.white
                let border = isFocused
                    ? NSColor.controlAccentColor.withAlphaComponent(dark ? 0.85 : 0.78)
                    : (dark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.12))
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = isFocused ? 1.5 : 1

            case .statusInfo:
                let fill = dark
                    ? NSColor(srgbRed: 0.125, green: 0.185, blue: 0.275, alpha: 0.72)
                    : NSColor(srgbRed: 0.935, green: 0.965, blue: 1.000, alpha: 1.0)
                let border = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.36 : 0.22)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1

            case .statusWarning:
                let fill = dark
                    ? NSColor(srgbRed: 0.265, green: 0.200, blue: 0.115, alpha: 0.72)
                    : NSColor(srgbRed: 1.000, green: 0.968, blue: 0.922, alpha: 1.0)
                let border = NSColor.systemOrange.withAlphaComponent(dark ? 0.40 : 0.28)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1

            case .statusError:
                let fill = dark
                    ? NSColor(srgbRed: 0.275, green: 0.135, blue: 0.145, alpha: 0.76)
                    : NSColor(srgbRed: 1.000, green: 0.945, blue: 0.945, alpha: 1.0)
                let border = NSColor.systemRed.withAlphaComponent(dark ? 0.42 : 0.25)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1

            case .statusSuccess:
                let fill = dark
                    ? NSColor(srgbRed: 0.130, green: 0.245, blue: 0.165, alpha: 0.72)
                    : NSColor(srgbRed: 0.935, green: 0.988, blue: 0.950, alpha: 1.0)
                let border = NSColor.systemGreen.withAlphaComponent(dark ? 0.38 : 0.25)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1
            }
        }
    }
}

/// Soft tinted rounded-square icon badge for dialog headers.
final class FeedbackIconBadge: NSView {
    private let tintColor: NSColor
    private let imageView = NSImageView()

    override var wantsUpdateLayer: Bool { true }

    init(symbolName: String, fallbacks: [String] = [], tint: NSColor, size: CGFloat = 38) {
        self.tintColor = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = tint
        imageView.image = FeedbackPanelStyle.symbol(symbolName, fallbacks: fallbacks, pointSize: size * 0.46, weight: .semibold)
        addSubview(imageView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = FeedbackPanelStyle.isDark(effectiveAppearance)
            layer?.backgroundColor = tintColor.withAlphaComponent(dark ? 0.22 : 0.11).cgColor
            layer?.borderColor = tintColor.withAlphaComponent(dark ? 0.36 : 0.20).cgColor
            layer?.borderWidth = 1
            imageView.contentTintColor = tintColor
        }
    }
}

/// Rounded, padded NSTextView container with overlay scrollers and live focus-ring highlight.
final class FeedbackTextEditorBox: NSView {
    private let well = FeedbackSurfaceCard(variant: .insetWell, cornerRadius: FeedbackPanelStyle.editorCornerRadius)
    let scrollView = NSScrollView()
    private weak var textView: NSTextView?
    private var observers: [NSObjectProtocol] = []

    init(
        textView: NSTextView,
        minHeight: CGFloat,
        preferredHeight: CGFloat? = nil,
        font: NSFont = .systemFont(ofSize: 12.5, weight: .regular),
        lineSpacing: CGFloat = 2.5,
        editable: Bool = true
    ) {
        self.textView = textView
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        well.translatesAutoresizingMaskIntoConstraints = false
        addSubview(well)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        textView.isRichText = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 11, height: 10)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]

        well.addSubview(scrollView)
        var constraints: [NSLayoutConstraint] = [
            well.leadingAnchor.constraint(equalTo: leadingAnchor),
            well.trailingAnchor.constraint(equalTo: trailingAnchor),
            well.topAnchor.constraint(equalTo: topAnchor),
            well.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 1),
            scrollView.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -1),
            scrollView.topAnchor.constraint(equalTo: well.topAnchor, constant: 1),
            scrollView.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -1),
            well.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
        ]
        if let preferredHeight {
            let pref = well.heightAnchor.constraint(equalToConstant: preferredHeight)
            pref.priority = .defaultLow
            constraints.append(pref)
        }
        NSLayoutConstraint.activate(constraints)

        if editable {
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSText.didBeginEditingNotification, object: textView, queue: .main) { [weak self] _ in
                self?.well.isFocused = true
            })
            observers.append(center.addObserver(forName: NSText.didEndEditingNotification, object: textView, queue: .main) { [weak self] _ in
                self?.well.isFocused = false
            })
        }
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    required init?(coder: NSCoder) { nil }
}

/// Clickable full-width container forwarding mouse clicks to a disclosure button so users can
/// toggle collapsible cards by clicking anywhere along the header bar.
final class FeedbackDisclosureHeaderContainer: NSView {
    weak var targetButton: NSButton?
    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local), let targetButton, targetButton.isEnabled {
            targetButton.performClick(nil)
            return
        }
        super.mouseUp(with: event)
    }
}

/// NSTextField that notifies its host container whenever `stringValue` changes so semantic icons
/// and banners stay synchronized across every state transition without altering text assertions.
final class ObservedStatusLabel: NSTextField {
    var onStringValueChanged: ((String) -> Void)?

    override var stringValue: String {
        didSet {
            onStringValueChanged?(stringValue)
        }
    }
}

/// Semantic tinted status banner combining a crisp leading SF Symbol, selectable status text,
/// and optional embedded fallback action controls (e.g. Copy Report / Save Report…).
final class FeedbackStatusBanner: NSView {
    enum Tone {
        case info
        case warning
        case error
        case success
    }

    private let card = FeedbackSurfaceCard(variant: .statusInfo, cornerRadius: FeedbackPanelStyle.bannerCornerRadius)
    private let iconView = NSImageView()
    private let bodyStack = NSStackView()
    private(set) var currentTone: Tone = .info

    init(statusLabel: NSTextField, actionsView: NSView? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: 12, weight: .regular)
        statusLabel.textColor = .labelColor
        statusLabel.isSelectable = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 10
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        // Optically center the 15pt icon against line 1 of the 12pt status label.
        let iconWrap = NSView()
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: iconWrap.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: iconWrap.trailingAnchor),
            iconView.topAnchor.constraint(equalTo: iconWrap.topAnchor, constant: 1),
            iconView.bottomAnchor.constraint(equalTo: iconWrap.bottomAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
        ])

        let topRow = NSStackView(views: [iconWrap, statusLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .top
        topRow.spacing = 9
        topRow.translatesAutoresizingMaskIntoConstraints = false
        bodyStack.addArrangedSubview(topRow)

        if let actionsView {
            bodyStack.addArrangedSubview(actionsView)
        }
        card.addSubview(bodyStack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            bodyStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            bodyStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            bodyStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            topRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
        ])
        applyTone(.info)
    }

    required init?(coder: NSCoder) { nil }

    func applyTone(_ tone: Tone) {
        currentTone = tone
        switch tone {
        case .info:
            card.variant = .statusInfo
            iconView.image = FeedbackPanelStyle.symbol("info.circle.fill", pointSize: 13.5, weight: .medium)
            iconView.contentTintColor = .controlAccentColor
        case .warning:
            card.variant = .statusWarning
            iconView.image = FeedbackPanelStyle.symbol("exclamationmark.triangle.fill", pointSize: 13.5, weight: .medium)
            iconView.contentTintColor = .systemOrange
        case .error:
            card.variant = .statusError
            iconView.image = FeedbackPanelStyle.symbol("xmark.octagon.fill", fallbacks: ["exclamationmark.circle.fill"], pointSize: 13.5, weight: .medium)
            iconView.contentTintColor = .systemRed
        case .success:
            card.variant = .statusSuccess
            iconView.image = FeedbackPanelStyle.symbol("checkmark.circle.fill", pointSize: 13.5, weight: .medium)
            iconView.contentTintColor = .systemGreen
        }
    }
}
