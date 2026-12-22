import Foundation

/// File watching can receive new bytes before SwiftUI updates its FileDocument.
/// Keep those bytes for presentation-only updates until the model actually changes.
struct DocumentContentState {
    private var fileURL: URL?
    private var modelText: String?
    private var diskText: String?

    mutating func resolve(modelText: String, fileURL: URL?) -> String {
        // Compare exact UTF-8 bytes rather than Swift canonical String equality so NFC/NFD
        // model edits invalidate any stale disk override (Q7-12).
        let modelChanged: Bool
        if let existingModel = self.modelText {
            modelChanged = !existingModel.utf8.elementsEqual(modelText.utf8)
        } else {
            modelChanged = true
        }
        if self.fileURL != fileURL || modelChanged {
            diskText = nil
        }
        self.fileURL = fileURL
        self.modelText = modelText
        return diskText ?? modelText
    }

    mutating func receivedDiskText(_ text: String, for fileURL: URL) {
        guard self.fileURL == fileURL else { return }
        diskText = text
    }
}
