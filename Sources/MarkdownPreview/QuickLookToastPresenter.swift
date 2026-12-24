import AppKit

/// Manages transient accent-styled toast banners overlaid on QuickLook previews.
final class QuickLookToastPresenter {
    private weak var toastView: NSView?
    private var dismissWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0
    internal private(set) var currentMessageForTesting: String?
    internal private(set) var currentHintForTesting: String?

    func dismiss() {
        generation &+= 1
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        toastView?.removeFromSuperview()
        toastView = nil
        currentMessageForTesting = nil
        currentHintForTesting = nil
    }

    func dismiss(token: UInt64) {
        guard generation == token else { return }
        dismiss()
    }

    @discardableResult
    func show(in containerView: NSView, message: String, hint: String?, iconName: String, duration: TimeInterval = 3, isStillValid: (() -> Bool)? = nil) -> UInt64 {
        generation &+= 1
        let capturedGen = generation
        DispatchQueue.main.async { [weak self, weak containerView] in
            guard let self, let containerView, self.generation == capturedGen else { return }
            if let isStillValid, !isStillValid() { return }
            self.dismissWorkItem?.cancel()
            self.dismissWorkItem = nil
            self.toastView?.removeFromSuperview()
            self.toastView = nil

            let toastContainer = NSView()
            toastContainer.wantsLayer = true
            toastContainer.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor
            toastContainer.layer?.cornerRadius = 8
            toastContainer.translatesAutoresizingMaskIntoConstraints = false

            let iconImageView = NSImageView()
            iconImageView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
            iconImageView.contentTintColor = .white
            iconImageView.translatesAutoresizingMaskIntoConstraints = false

            let messageLabel = NSTextField(labelWithString: message)
            messageLabel.textColor = .white
            messageLabel.font = .systemFont(ofSize: 13, weight: .medium)
            messageLabel.translatesAutoresizingMaskIntoConstraints = false

            let hintLabel = hint.map { text -> NSTextField in
                let label = NSTextField(wrappingLabelWithString: text)
                label.textColor = NSColor.white.withAlphaComponent(0.9)
                label.font = .systemFont(ofSize: 11)
                label.translatesAutoresizingMaskIntoConstraints = false
                return label
            }

            toastContainer.addSubview(iconImageView)
            toastContainer.addSubview(messageLabel)
            if let hintLabel {
                toastContainer.addSubview(hintLabel)
            }
            containerView.addSubview(toastContainer)

            var constraints = [
                toastContainer.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 16),
                toastContainer.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
                toastContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 500),
                toastContainer.widthAnchor.constraint(lessThanOrEqualTo: containerView.widthAnchor, constant: -32),

                iconImageView.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: 12),
                iconImageView.centerYAnchor.constraint(equalTo: toastContainer.centerYAnchor),
                iconImageView.widthAnchor.constraint(equalToConstant: 20),
                iconImageView.heightAnchor.constraint(equalToConstant: 20),

                messageLabel.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 8),
                messageLabel.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor, constant: -12),
                messageLabel.topAnchor.constraint(equalTo: toastContainer.topAnchor, constant: 10),
            ]

            if let hintLabel {
                constraints += [
                    hintLabel.leadingAnchor.constraint(equalTo: messageLabel.leadingAnchor),
                    hintLabel.trailingAnchor.constraint(equalTo: messageLabel.trailingAnchor),
                    hintLabel.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 2),
                    hintLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -10),
                ]
            } else {
                constraints.append(messageLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -10))
            }

            NSLayoutConstraint.activate(constraints)
            self.toastView = toastContainer
            self.currentMessageForTesting = message
            self.currentHintForTesting = hint

            toastContainer.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                toastContainer.animator().alphaValue = 1
            }

            let workItem = DispatchWorkItem { [weak self, weak toastContainer] in
                guard let self, let toast = toastContainer else { return }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.3
                    toast.animator().alphaValue = 0
                }, completionHandler: { [weak self, weak toast] in
                    toast?.removeFromSuperview()
                    if self?.toastView === toast {
                        self?.toastView = nil
                        self?.dismissWorkItem = nil
                    }
                })
            }
            self.dismissWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
        }
        return capturedGen
    }
}
