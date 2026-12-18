import SwiftUI
import UniformTypeIdentifiers

struct MarkdownDocument: FileDocument {
    var text: String
    var isTruncated = false
    private var originalTSV: Data?

    init(text: String = "") {
        self.text = text
    }

    static var readableContentTypes: [UTType] {
        DocumentContentTypes.readableContentTypes
    }

    static var writableContentTypes: [UTType] {
        DocumentContentTypes.writableContentTypes
    }

    static func load(from file: FileWrapper, contentType: UTType) throws -> (text: String, isTruncated: Bool, originalTSV: Data?) {
        // Guard isRegularFile BEFORE touching regularFileContents; AppKit raises an uncaught
        // NSInternalInconsistencyException if regularFileContents is called on a directory wrapper.
        guard file.isRegularFile else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadUnsupportedScheme), reason: .invalidInput)
        }

        let isTSV = contentType.conforms(to: .tabSeparatedText)
            || (file.preferredFilename as NSString?)?.pathExtension.lowercased() == "tsv"

        // Reject oversized non-TSV files via fileAttributes BEFORE accessing regularFileContents
        // so opening a multi-gigabyte file never loads gigabytes into RAM before failing.
        if !isTSV,
           let sizeNumber = file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber,
           sizeNumber.int64Value > Int64(BoundedFileReader.documentLimit) {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge), reason: .invalidInput)
        }

        guard let data = file.regularFileContents else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadCorruptFile), reason: .invalidInput)
        }
        if isTSV {
            do {
                let preview = try PreviewFileReader.decode(data)
                return (preview.content, preview.isTruncated, data) // Never save a bounded preview over the user's complete file.
            } catch { throw DocumentReadFailure(kind: .fileRead, error: error, reason: .invalidInput) }
        }
        guard data.count <= BoundedFileReader.documentLimit else {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge), reason: .invalidInput)
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadInapplicableStringEncoding), reason: .invalidInput)
        }
        return (string, false, nil)
    }

    init(configuration: ReadConfiguration) throws {
        let loaded = try Self.load(from: configuration.file, contentType: configuration.contentType)
        text = loaded.text
        isTruncated = loaded.isTruncated
        originalTSV = loaded.originalTSV
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let data = originalTSV ?? Data(text.utf8)
        return FileWrapper(regularFileWithContents: data)
    }
}
