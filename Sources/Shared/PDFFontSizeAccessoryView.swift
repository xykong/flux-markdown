import AppKit
import Foundation

/// Auto-sizing PDF export font-size accessory view supporting all 6 localizations,
/// RTL layout direction, unified integer display/print precision (H5-28),
/// and accessible slider labeling (H5-27, H5-29).
final class PDFFontSizeAccessoryView {
    let view: NSView
    private let titleLabel: NSTextField
    private let slider: NSSlider
    private let valueLabel: NSTextField

    /// Always returns the exact rounded integer pixel value displayed in the panel (H5-28).
    var fontSize: Double { slider.doubleValue.rounded() }
    var displayedTextForTesting: String { valueLabel.stringValue }
    var titleLabelForTesting: NSTextField { titleLabel }
    var sliderForTesting: NSSlider { slider }

    init(initialFontSize: Double) {
        let clamped = max(8, min(72, initialFontSize)).rounded()

        let title = NSTextField(labelWithString: NSLocalizedString("Font Size:", comment: ""))
        title.alignment = .natural
        title.lineBreakMode = .byClipping
        title.setContentHuggingPriority(.required, for: .horizontal)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)

        let sl = NSSlider(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        sl.minValue = 8
        sl.maxValue = 72
        sl.doubleValue = clamped
        sl.numberOfTickMarks = 0
        sl.allowsTickMarkValuesOnly = false
        sl.isContinuous = true
        sl.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        sl.setAccessibilityLabel(NSLocalizedString("PDF Font Size", comment: "PDF font size slider accessibility label"))
        sl.setAccessibilityTitleUIElement(title)
        sl.setAccessibilityValue("\(Int(clamped)) px")

        let valLabel = NSTextField(labelWithString: "\(Int(clamped)) px")
        valLabel.alignment = .natural
        valLabel.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        valLabel.setContentHuggingPriority(.required, for: .horizontal)
        valLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true

        // Auto-sizing horizontal NSStackView accommodates longer localized labels (de/es/fr) and RTL cleanly (H5-27).
        let stack = NSStackView(views: [title, sl, valLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let fitting = stack.fittingSize
        let container = NSView(frame: NSRect(x: 0, y: 0, width: max(380, ceil(fitting.width)), height: max(40, ceil(fitting.height))))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        self.titleLabel = title
        self.slider     = sl
        self.valueLabel = valLabel
        self.view       = container

        sl.target = self
        sl.action = #selector(sliderChanged(_:))
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let rounded = sender.doubleValue.rounded()
        sender.doubleValue = rounded
        let text = "\(Int(rounded)) px"
        valueLabel.stringValue = text
        sender.setAccessibilityValue(text)
    }
}
