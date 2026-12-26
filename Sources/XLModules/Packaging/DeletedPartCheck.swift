import XLCore
import XLPackage

/// Whether a part is what the relationship to it says (PKG-003 §2.3, META-001 §2.1–2.2). In a damaged workbook a
/// relationship of the type "calculation chain" may lead to the styles or to a sheet: deleting its target would
/// lose data. The content type must agree, and so must the content (review of 0.3, Д-12).
enum DeletedPartCheck {
    /// `BrtBeginCalcChain$` (MS-XLSB), the first record of the chain in every .xlsb of the corpora.
    private static let beginCalcChain: UInt16 = 528

    private static func type(of part: PartName, _ context: AnalysisContext) -> String {
        (context.graph.contentTypes.contentType(of: part) ?? "").lowercased()
    }

    /// The content type and the first bytes of a picture. Throws `PartReadError.io` only, as the next.
    static func isThumbnail(
        _ part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        guard type(of: part, context).hasPrefix("image/"), let start = try start(of: part, package),
            start.count >= 4
        else {
            return false
        }
        // two letters are too little to throw a part away: the header of a BMP has to follow
        return isPicture(start) && (!start.starts(with: "BM".utf8) || KnownBytes.isPicture(start))
    }

    private static func isPicture(_ start: [UInt8]) -> Bool {
        pictures.contains { start.starts(with: $0) }
            || start.starts(with: [1, 0, 0, 0]) && start.dropFirst(40).starts(with: " EMF".utf8)
    }

    /// The content type; the content is a driver's own, but no part of a workbook in XML, no picture, and no OLE
    /// object or package. A property list may be printer settings of a Mac (not checked against a file: there is
    /// none in the corpora).
    static func isPrinterSettings(
        _ part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        guard type(of: part, context) == "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings",
            let start = try start(of: part, package)
        else { return false }
        if isPicture(start) || embedded.contains(where: { start.starts(with: $0) }) { return false }
        let text = start.drop { [0, 0x09, 0x0A, 0x0D, 0x20, 0xEF, 0xBB, 0xBF, 0xFE, 0xFF].contains($0) }
        return text.first != UInt8(ascii: "<") || String(decoding: text, as: UTF8.self).contains("<plist")
    }

    /// PNG, JPEG, GIF, BMP, TIFF, WMF with the placeable header and without it (type 1 or 2, header of 9 words).
    private static let pictures: [[UInt8]] = [
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], [0xFF, 0xD8, 0xFF], Array("GIF8".utf8), Array("BM".utf8),
        [0x49, 0x49, 0x2A, 0], [0x4D, 0x4D, 0, 0x2A], [0xD7, 0xCD, 0xC6, 0x9A], [1, 0, 9, 0], [2, 0, 9, 0],
    ]

    /// What else stands in a part of its own: a compound file (an OLE object, macros), a ZIP package (its first
    /// entry, or the end of an empty one), pictures that no thumbnail is: HD Photo, and EMF or WMF in gzip.
    private static let embedded: [[UInt8]] = [
        [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1], [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6],
        [0x49, 0x49, 0xBC, 1], [0x1F, 0x8B, 8],
    ]

    /// Up to 1 KiB; nil: the part cannot be read.
    private static func start(of part: PartName, _ package: any ReadOnlyPackage) throws -> [UInt8]? {
        do {
            let stream = try package.stream(part)
            var bytes = [UInt8](repeating: 0, count: 1 << 10)
            var filled = 0
            while filled < bytes.count {
                let count = try bytes.withUnsafeMutableBytes {
                    try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...]))
                }
                if count == 0 { break }
                filled += count
            }
            return Array(bytes[..<filled])
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }

    private static let externalLink = Names([XMLName(.spreadsheetML, "externalLink")])

    /// LINK-001 (design 4.2, К-4): the content type, the only relationship to the part, which is the workbook's, and
    /// the root all say external link. False also for a part that cannot be read. Throws as `isCalcChain`.
    static func isExternalLink(
        _ part: PartName, of workbook: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        let incoming = context.graph.incoming(to: part)
        guard type(of: part, context) == "application/vnd.openxmlformats-officedocument.spreadsheetml.externallink+xml",
            incoming.count == 1, incoming[0].kind.rawValue == "externalLink",
            incoming[0].source?.asciiLowercased == workbook.asciiLowercased
        else { return false }
        var isLink = false
        let handler = ElementStream(vocabulary: externalLink.vocabulary) { _, element in
            isLink = element.name != nil
            return .stop
        }
        do {
            _ = try readXML(
                package.stream(part), vocabulary: externalLink.vocabulary, limits: context.limits, handler: handler)
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return false
        }
        return isLink
    }

    /// In lower case.
    static let calcChainType = "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml"

    /// False also for a part that cannot be read. Throws `PartReadError.io` and `CancellationError` only.
    static func isCalcChain(
        _ part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        do {
            switch type(of: part, context) {
            case "application/vnd.ms-excel.calcchain":
                var reader = XLSBRecordReader(try package.stream(part), maxRecordBytes: 64 << 10)
                return try reader.next()?.type == beginCalcChain
            case calcChainType:
                return try PartRoot.read(part, package, limits: context.limits) == .calcChain
            default: return false
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return false
        }
    }
}
