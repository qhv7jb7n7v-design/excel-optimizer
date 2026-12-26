// Which parts besides the sheets are read for names and links (NAME-001, 2.2; LINK-001, 2.2). The name and the content
// type of a part may only add it: what they do not call XML is judged by its first bytes, and what those do not tell is
// searched as binary.

import XLCore
import XLPackage

struct MentionParts {
    enum Reading: Sendable {
        /// Every word of it counts.
        case document
        /// Data of the user: with a root of its own, only formulas and what stands on elements of Office count.
        case data
        /// Not text, and its bytes do not say what: any name in them counts.
        case binary
    }

    /// What such a relationship leads to is no part of the workbook for Excel: data, properties of data, pictures.
    private static let dataKinds: Set<String> = [
        "customXml", "customXmlProps", "customProperty", "image", "pkg:metadata/thumbnail",
    ]
    private static let printerType = "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings"
    private static let headBytes = 4 << 10

    private let context: AnalysisContext
    private let package: any ReadOnlyPackage
    /// Parts with a relationship of any other kind.
    private let ofWorkbook: Set<PartName>
    /// Settings of a printer by every relationship and by the type. If the bytes agree, nobody looks for names there.
    private let printerSettings: Set<PartName>

    init(_ package: any ReadOnlyPackage, _ context: AnalysisContext) {
        self.package = package
        self.context = context
        ofWorkbook = Set(
            context.graph.relationships.compactMap { relationship in
                guard !Self.dataKinds.contains(relationship.kind.rawValue), case .part(let part) = relationship.target
                else { return nil }
                return part
            })
        var printers: Set<PartName> = []
        var others: Set<PartName> = []
        for relationship in context.graph.relationships {
            guard case .part(let part) = relationship.target else { continue }
            if relationship.kind.rawValue == "printerSettings" { printers.insert(part) } else { others.insert(part) }
        }
        printerSettings = printers.subtracting(others).filter {
            context.graph.contentTypes.contentType(of: $0)?.lowercased() == Self.printerType
        }
    }

    /// nil: the part has no text to read. Throws `PartReadError.io` only.
    func reading(of part: PartName) throws -> Reading? {
        guard part.relationshipsSource == nil, part.asciiLowercased != PartName.contentTypes.asciiLowercased else {
            return nil
        }
        let isCalledXML = isCalledXML(part)
        let isDocument = isCalledXML && !Self.isCustomXML(part) || ofWorkbook.contains(part)
        // of a part nothing leads to nobody knows whose data it is
        let reading: Reading = isDocument || OrphanParts.isOrphan(part, context) ? .document : .data
        let isCalledPrinter = printerSettings.contains(part)
        if isCalledXML, isDocument, !isCalledPrinter { return reading }
        // what cannot be read has to be found unreadable by whoever reads all of it
        guard let head = try head(of: part) else { return reading }
        // an item of data without a byte mentions nothing; one with broken markup may
        if head.isEmpty { return nil }
        if isCalledPrinter, Self.isForPrinter(head) { return nil }
        if isCalledXML { return reading }
        guard Self.mayBeXML(head) else {
            return KnownBytes.isPicture(head) || KnownBytes.isPacked(head) ? nil : .binary
        }
        // drawings of other programs come with a DTD, which no part of a workbook may have
        return !isDocument && Self.isPictureWithDTD(head) ? nil : reading
    }

    static func isCustomXML(_ part: PartName) -> Bool { part.asciiLowercased.hasPrefix("/customxml/") }

    private func isCalledXML(_ part: PartName) -> Bool {
        if ["xml", "vml"].contains(part.opcExtension) { return true }
        let type = (context.graph.contentTypes.contentType(of: part) ?? "").lowercased()
        return (type.hasSuffix("xml") && !type.hasPrefix("image/")) || type.contains("vmldrawing")
    }

    /// nil: it cannot be read.
    func head(of part: PartName) throws -> [UInt8]? {
        var head = [UInt8](repeating: 0, count: Self.headBytes)
        var count = 0
        do {
            let stream = try package.prefix(part, upTo: Int64(head.count))
            while count < head.count {
                let more = try head.withUnsafeMutableBytes { bytes in
                    try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[count...]))
                }
                if more == 0 { break }
                count += more
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
        return Array(head[..<count])
    }

    /// Whether a tag, a declaration or a comment comes first, after a byte order mark and blanks, in UTF-8, UTF-16 or
    /// UTF-32. Blanks to the end of the head leave it open.
    static func mayBeXML(_ head: [UInt8]) -> Bool {
        let layouts: [(width: Int, low: Int, mark: [UInt8])] = [
            (1, 0, [0xEF, 0xBB, 0xBF]), (2, 0, [0xFF, 0xFE]), (2, 1, [0xFE, 0xFF]), (4, 0, [0xFF, 0xFE, 0, 0]),
            (4, 3, [0, 0, 0xFE, 0xFF]),
        ]
        return layouts.contains { width, low, mark in
            let all = characters(head.starts(with: mark) ? head.dropFirst(mark.count) : head[...], width, low)
            let text = all.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
            guard let open = text.first else { return !all.isEmpty && head.count == headBytes }
            guard open == UInt8(ascii: "<") else { return false }
            // a letter past ASCII is nil in the wider ones
            guard let second = text.dropFirst().first, let next = second else { return true }
            return next >= 0x80 || next == UInt8(ascii: "?") || next == UInt8(ascii: "!")
                || next == UInt8(ascii: "_") || next == UInt8(ascii: ":") || (next | 0x20) &- UInt8(ascii: "a") < 26
        }
    }

    /// One byte a character; nil: the character is past ASCII.
    private static func characters(_ bytes: ArraySlice<UInt8>, _ width: Int, _ low: Int) -> [UInt8?] {
        guard width > 1 else { return bytes.map { $0 } }
        return stride(from: bytes.startIndex, through: bytes.endIndex - width, by: width).map { start in
            (0..<width).allSatisfy { $0 == low || bytes[start + $0] == 0 } ? bytes[start + low] : nil
        }
    }

    /// A Mac may write a property list, whose DTD no reader here takes.
    private static func isForPrinter(_ head: [UInt8]) -> Bool {
        KnownBytes.isDevmode(head)
            || mayBeXML(head) && String(decoding: head.filter { $0 != 0 }, as: UTF8.self).contains("<plist")
    }

    private static func isPictureWithDTD(_ head: [UInt8]) -> Bool {
        let text = String(decoding: head.filter { $0 != 0 }, as: UTF8.self)
        guard let start = text.range(of: "<!DOCTYPE") else { return false }
        return text[start.upperBound...].drop(while: \.isWhitespace).hasPrefix("svg")
    }
}
