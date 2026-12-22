import SwiftUI
import UniformTypeIdentifiers

struct MarkdownDocument: FileDocument {
    var text: String
    var isTruncated = false
    private var originalData: Data?

    init(text: String = "") {
        self.text = text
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

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if isTruncated && originalData == nil {
            throw CocoaError(.fileWriteNoPermission)
        }
        let data = originalData ?? Data(text.utf8)
        return FileWrapper(regularFileWithContents: data)
    }
}
