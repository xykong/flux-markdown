import SwiftUI
import UniformTypeIdentifiers

struct MarkdownDocument: FileDocument {
    /// Thread-safe per-document revision overlay updated when background/manual disk reloads
    /// read newer bytes so `fileWrapper(configuration:)` serializes the reloaded revision (including
    /// BOM/non-UTF-8 bytes and TSV truncation refusal) without marking a read-only document dirty (H8-04).
    private final class DiskReloadOverlay: @unchecked Sendable {
        struct Revision {
            let text: String
            let isTruncated: Bool
            let originalData: Data?
        }

        private let lock = NSLock()
        private var revision: Revision?

        func update(text: String, isTruncated: Bool, originalData: Data?) {
            lock.lock()
            revision = Revision(text: text, isTruncated: isTruncated, originalData: originalData)
            lock.unlock()
        }

        var current: Revision? {
            lock.lock()
            defer { lock.unlock() }
            return revision
        }
    }

    var text: String {
        didSet { reloadOverlay = DiskReloadOverlay() }
    }
    var isTruncated = false
    private var originalData: Data?
    private var reloadOverlay = DiskReloadOverlay()

    var effectiveText: String {
        reloadOverlay.current?.text ?? text
    }

    var effectiveIsTruncated: Bool {
        reloadOverlay.current?.isTruncated ?? isTruncated
    }

    init(text: String = "") {
        self.text = text
    }

    init(text: String, isTruncated: Bool, originalData: Data?) {
        self.text = text
        self.isTruncated = isTruncated
        self.originalData = originalData
    }

    /// Synchronizes the backing revision after a validated disk reload without mutating SwiftUI's
    /// undo/dirty change count for read-only viewing (H8-04).
    func recordDiskReload(text: String, isTruncated: Bool, originalData: Data?) {
        reloadOverlay.update(text: text, isTruncated: isTruncated, originalData: originalData)
    }

    /// Value-type mutation helper applying a validated disk reload directly to a document struct.
    mutating func applyDiskReload(text: String, isTruncated: Bool, originalData: Data?) {
        self.text = text
        self.isTruncated = isTruncated
        self.originalData = originalData
        self.reloadOverlay = DiskReloadOverlay()
    }

    static var readableContentTypes: [UTType] {
        DocumentContentTypes.readableContentTypes
    }

    static var writableContentTypes: [UTType] {
        DocumentContentTypes.writableContentTypes
    }

    static func load(from file: FileWrapper, contentType: UTType) throws -> (text: String, isTruncated: Bool, originalData: Data?) {
        // Guard isRegularFile BEFORE touching regularFileContents; AppKit raises an uncaught
        // NSInternalInconsistencyException if regularFileContents is called on a directory wrapper.
        guard file.isRegularFile else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadUnsupportedScheme), reason: .invalidInput)
        }

        let isTSV = contentType.conforms(to: .tabSeparatedText)
            || (file.preferredFilename as NSString?)?.pathExtension.lowercased() == "tsv"

        // Reject oversized files (including TSV) via fileAttributes BEFORE accessing regularFileContents
        // so opening a multi-gigabyte file never loads gigabytes into RAM before failing (H7-10).
        if let sizeNumber = file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber,
           sizeNumber.int64Value > Int64(BoundedFileReader.documentLimit) {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge), reason: .invalidInput)
        }

        guard let data = file.regularFileContents else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadCorruptFile), reason: .invalidInput)
        }
        guard data.count <= BoundedFileReader.documentLimit else {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge), reason: .invalidInput)
        }
        if isTSV {
            do {
                let preview = try PreviewFileReader.decode(data)
                // For truncated TSV previews (> 500 KiB), avoid retaining multi-megabyte full data in RAM;
                // `fileWrapper` refuses to overwrite a truncated document without `originalData` (H7-10).
                let preserved: Data? = preview.isTruncated ? nil : data
                return (preview.content, preview.isTruncated, preserved)
            } catch { throw DocumentReadFailure(kind: .fileRead, error: error, reason: .invalidInput) }
        }
        do {
            let decoded = try DocumentTextDecoder.decode(data)
            let preserved = (decoded.encoding != .utf8 || decoded.hasBOM) ? data : nil
            return (decoded.text, false, preserved)
        } catch {
            throw DocumentReadFailure(kind: .fileRead, error: error, reason: .invalidInput)
        }
    }

    init(configuration: ReadConfiguration) throws {
        let loaded = try Self.load(from: configuration.file, contentType: configuration.contentType)
        text = loaded.text
        isTruncated = loaded.isTruncated
        originalData = loaded.originalData
    }

    /// Test hook invoked immediately after capturing the single atomic overlay snapshot in `serializedData()` (H9-01).
    var afterOverlaySnapshotForTesting: (() -> Void)?

    func serializedData() throws -> Data {
        // Read `reloadOverlay.current` ONCE atomically so concurrent disk reloads can never mix
        // `isTruncated` from one revision with `originalData`/`text` from another (H9-01).
        let overlay = reloadOverlay.current
        afterOverlaySnapshotForTesting?()
        let effectiveTruncated: Bool
        let effectiveOriginalData: Data?
        let effectiveSourceText: String
        if let overlay {
            effectiveTruncated = overlay.isTruncated
            effectiveOriginalData = overlay.originalData
            effectiveSourceText = overlay.text
        } else {
            effectiveTruncated = isTruncated
            effectiveOriginalData = originalData
            effectiveSourceText = text
        }
        if effectiveTruncated {
            // Never serialize a truncated preview even if a partial byte prefix was retained.
            throw CocoaError(.fileWriteNoPermission)
        }
        return effectiveOriginalData ?? Data(effectiveSourceText.utf8)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        return FileWrapper(regularFileWithContents: try serializedData())
    }
}
