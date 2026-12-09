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
        var types: [UTType] = [.plainText]
        if let md = UTType(filenameExtension: "md") {
            types.insert(md, at: 0)
        }
        if let tsv = UTType(filenameExtension: "tsv") {
            types.append(tsv)
        }
        return types
    }

    init(configuration: ReadConfiguration) throws {
        let isTSV = configuration.contentType.conforms(to: .tabSeparatedText)
            || (configuration.file.preferredFilename as NSString?)?.pathExtension.lowercased() == "tsv"

        // Reject oversized non-TSV files via fileAttributes BEFORE accessing regularFileContents
        // so opening a multi-gigabyte file never loads gigabytes into RAM before failing.
        if !isTSV,
           let sizeNumber = configuration.file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber,
           sizeNumber.int64Value > Int64(BoundedFileReader.documentLimit) {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge))
        }

        guard let data = configuration.file.regularFileContents else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadCorruptFile))
        }
        if isTSV {
            do {
                let preview = try PreviewFileReader.decode(data)
                text = preview.content
                isTruncated = preview.isTruncated
                originalTSV = data // Never save a bounded preview over the user's complete file.
                return
            } catch { throw DocumentReadFailure(kind: .fileRead, error: error) }
        }
        guard data.count <= BoundedFileReader.documentLimit else {
            throw DocumentReadFailure(kind: .fileTooLarge, error: CocoaError(.fileReadTooLarge))
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadCorruptFile))
        }
        text = string
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let data = originalTSV ?? Data(text.utf8)
        return FileWrapper(regularFileWithContents: data)
    }
}
