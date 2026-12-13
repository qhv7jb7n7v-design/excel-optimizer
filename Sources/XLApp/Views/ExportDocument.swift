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
