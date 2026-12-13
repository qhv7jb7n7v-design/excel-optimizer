import SwiftUI
import UniformTypeIdentifiers

extension ExportKind {
    /// The type of the save panel: it ends the file name with the extension of the type.
    var contentType: UTType {
        switch self {
        case .markdown:
            // never plain text: the panel would end the name with .txt
            UTType(filenameExtension: "md", conformingTo: .plainText)
                ?? UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
        case .json: .json
        }
    }
}

/// The bytes of a `ReportFile` for `fileExporter`, which does the writing: the app has no other write path.
struct ExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { ExportKind.allCases.map(\.contentType) }

    let data: Data

    init(_ file: ReportFile) {
        data = file.data
    }

    init(configuration: ReadConfiguration) throws {
        // a report is only written
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
