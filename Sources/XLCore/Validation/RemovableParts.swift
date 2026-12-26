import XLPackage

/// The parts a copy may lack: a closed list. A relationship says what its target is meant to be, and in a damaged
/// workbook it can lie, so the content type and the content must say the same, and so must every relationship. The
/// checks of the copy (L1) and of two workbooks (`BookComparison`) ask here; the modules have their own check. Which part a
/// relationship means is asked twice, of the graph and of a `PartWitness`.
enum RemovablePart {
    private static let calcChainTypes = [
        "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml",
        "application/vnd.ms-excel.calcchain",  // .xlsb
    ]
    private static let printerSettingsType =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings"

    /// nil: the part is none of these, or it is not certain.
    static func kind(
        of part: PartName, in graph: PackageGraph, package: ZipPackage, witness: PartWitness, limits: ReadLimits
    ) -> BookExpectedAbsence.Kind? {
        guard let type = graph.contentTypes.contentType(of: part)?.lowercased() else { return nil }
        let incoming = graph.incoming(to: part)
        guard !incoming.isEmpty else { return nil }
        func all(_ kind: String) -> Bool {
            incoming.allSatisfy { $0.kind.rawValue == kind } && witness.agrees(part, is: kind, contentType: type)
        }
        if calcChainTypes.contains(type), all("calcChain") {
            return isCalcChain(part, binary: type == calcChainTypes[1], package, limits) ? .calcChain : nil
        }
        if type == printerSettingsType, all("printerSettings") {
            let isData =
                startsAsWorkbookXML(part, package) || startsAsPicture(part, package) || startsAsObject(part, package)
            guard !isData else { return nil }
            // the sheet itself may name it by a relationship that is gone
            let isWanted = incoming.compactMap(\.source).contains { namesLostRelationship($0, graph, package, limits) }
            return isWanted ? nil : .printerSettings
        }
        // the thumbnail of the package, not of a part
        if type.hasPrefix("image/"),
            incoming.allSatisfy({ $0.kind.rawValue == "pkg:metadata/thumbnail" && $0.source == nil }),
            witness.agrees(part, is: "metadata/thumbnail", contentType: type, ofPackage: true)
        {
            guard startsAsPicture(part, package), !isFalseBitmap(part, package) else { return nil }
            // a picture of a drawing may be the same part, and only its relationship is gone
            let isWanted =
                graph.relationships.contains { isPicture($0, called: part) }
                || package.index.parts.contains { namesLostRelationship($0, graph, package, limits) }
            return isWanted ? nil : .thumbnail
        }
        return nil
    }

    private static let externalLinkType =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.externallink+xml"

    /// LINK-001 (design 4.2, К-1): the type, the only relationship to it, which is the workbook's own, and the root
    /// all say external link. Not a `kind`: `BookComparison` still calls a lost link a difference, since nobody has
    /// told it that no formula used the link. BIFF12 links are not removed.
    static func isExternalLink(
        _ part: PartName, in graph: PackageGraph, package: ZipPackage, witness: PartWitness, limits: ReadLimits
    ) -> Bool {
        let workbooks = graph.relationships(from: nil).filter { $0.kind.rawValue == "officeDocument" }.map {
            if case .part(let workbook) = $0.target { workbook.asciiLowercased } else { "" }
        }
        let incoming = graph.incoming(to: part)
        guard graph.contentTypes.contentType(of: part)?.lowercased() == externalLinkType,
            incoming.count == 1, let only = incoming.first, only.kind.rawValue == "externalLink",
            let owner = only.source, workbooks == [owner.asciiLowercased],
            witness.agrees(part, is: "externalLink", contentType: externalLinkType)
        else { return false }
        // a link nothing leads to may have lost its place in the list, and the numbers in formulas say another thing
        let hasLost = package.index.parts.contains {
            graph.incoming(to: $0).isEmpty
                && graph.contentTypes.contentType(of: $0)?.lowercased() == externalLinkType
        }
        return !hasLost && root(of: part, package, limits) == RootHandler.externalLink
    }

    // MARK: relationships that are gone

    private static func isPicture(_ relationship: Relationship, called part: PartName) -> Bool {
        guard relationship.kind.rawValue == "image", case .external(let address) = relationship.target else {
            return false
        }
        let name = part.asciiLowercased.split(separator: "/").last.map { "/" + $0 } ?? ""
        return ("/" + address.lowercased().replacing("\\", with: "/")).hasSuffix(name)
    }

    /// Whether the part names a relationship its `.rels` does not have. True also for XML that cannot be read.
    private static func namesLostRelationship(
        _ part: PartName, _ graph: PackageGraph, _ package: ZipPackage, _ limits: ReadLimits
    ) -> Bool {
        guard part.relationshipsSource == nil, part.asciiLowercased != PartName.contentTypes.asciiLowercased,
            startsAsTag(part, package)
        else { return false }
        let handler = LostRelationshipHandler(Set(graph.relationships(from: part).map(\.id)))
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: LostRelationshipHandler.vocabulary, limits: limits)
                .parse(try package.stream(part), handler: handler)
        } catch {
            return !isDrawingWithDTD(part, package)
        }
        return handler.isFound
    }

    private static func startsAsTag(_ part: PartName, _ package: ZipPackage) -> Bool {
        guard let head = head(part, package) else { return true }
        let blank: Set<UInt8> = [0x00, 0x09, 0x0A, 0x0D, 0x20, 0xEF, 0xBB, 0xBF, 0xFE, 0xFF]
        return head.first { !blank.contains($0) } == 0x3C
    }

    /// An SVG of another program: a picture, and no part of a workbook has a DTD.
    private static func isDrawingWithDTD(_ part: PartName, _ package: ZipPackage) -> Bool {
        let text = String(decoding: (head(part, package) ?? []).filter { $0 != 0 }, as: UTF8.self)
        return text.contains("<!DOCTYPE svg")
    }

    // MARK: the first bytes

    /// nil: not readable, which is the same as "not what it says".
    private static func head(_ part: PartName, _ package: ZipPackage) -> [UInt8]? {
        guard let stream = try? package.stream(part) else { return nil }
        var head: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 512)
        while head.count < 1024 {
            guard let count = try? chunk.withUnsafeMutableBytes({ try stream.read(into: $0) }) else { return nil }
            if count == 0 { break }
            head += chunk[..<count]
        }
        return head
    }

    private static func startsAsPicture(_ part: PartName, _ package: ZipPackage) -> Bool {
        guard let head = head(part, package), head.count >= 4 else { return false }
        switch (head[0], head[1], head[2], head[3]) {
        case (0x89, 0x50, 0x4E, 0x47): return true  // PNG
        case (0xFF, 0xD8, 0xFF, _): return true  // JPEG
        case (0x47, 0x49, 0x46, 0x38): return true  // GIF
        case (0x42, 0x4D, _, _): return true  // BMP
        case (0x49, 0x49, 0x2A, 0x00), (0x4D, 0x4D, 0x00, 0x2A): return true  // TIFF
        case (0xD7, 0xCD, 0xC6, 0x9A), (0x01, 0x00, 0x09, 0x00), (0x02, 0x00, 0x09, 0x00): return true  // WMF
        case (0x01, 0x00, 0x00, 0x00): return head.count >= 44 && Array(head[40..<44]) == Array(" EMF".utf8)
        default: return false
        }
    }

    /// `BM` without the header of a BMP behind it: no picture, and names are looked for in it. What may be a picture is
    /// still no printer settings, so `startsAsPicture` keeps its two letters.
    private static func isFalseBitmap(_ part: PartName, _ package: ZipPackage) -> Bool {
        guard let head = head(part, package) else { return true }
        return head.starts(with: [0x42, 0x4D]) && L2KnownBytes(head).kind != .picture
    }

    /// An embedded object or package, or a picture `startsAsPicture` leaves out because it is no thumbnail.
    private static func startsAsObject(_ part: PartName, _ package: ZipPackage) -> Bool {
        guard let head = head(part, package), head.count >= 4 else { return false }
        return switch (head[0], head[1], head[2], head[3]) {
        case (0xD0, 0xCF, 0x11, 0xE0): true  // compound file: OLE, macros
        case (0x50, 0x4B, 0x03, 0x04), (0x50, 0x4B, 0x05, 0x06): true  // ZIP, and an empty one
        case (0x49, 0x49, 0xBC, 0x01): true  // HD Photo
        case (0x1F, 0x8B, 0x08, _): true  // gzip: EMZ, WMZ
        default: false
        }
    }

    /// Settings are whatever the driver wrote; what is certainly something else is told apart: here XML that is no
    /// property list, in UTF-8 or UTF-16.
    private static func startsAsWorkbookXML(_ part: PartName, _ package: ZipPackage) -> Bool {
        guard let head = head(part, package) else { return true }
        let blank: Set<UInt8> = [0x00, 0x09, 0x0A, 0x0D, 0x20, 0xEF, 0xBB, 0xBF, 0xFE, 0xFF]
        guard let first = head.firstIndex(where: { !blank.contains($0) }), head[first] == 0x3C else { return false }
        return !String(decoding: head[first...], as: UTF8.self).contains("<plist")
    }

    /// `BrtBeginCalcChain$` (MS-XLSB). The number is what every .xlsb of the corpora starts its chain with (18
    /// books); not compared with the table of the specification.
    private static let beginCalcChain: UInt16 = 528

    private static func isCalcChain(
        _ part: PartName, binary: Bool, _ package: ZipPackage, _ limits: ReadLimits
    ) -> Bool {
        do throws(PartReadError) {
            if binary {
                var reader = XLSBRecordReader(try package.stream(part), maxRecordBytes: 64 << 10)
                return try reader.next()?.type == beginCalcChain
            }
            return root(of: part, package, limits) == RootHandler.calcChain
        } catch {
            return false
        }
    }

    /// nil: not readable, or no root this file knows.
    private static func root(of part: PartName, _ package: ZipPackage, _ limits: ReadLimits) -> XMLName? {
        do throws(PartReadError) {
            let handler = RootHandler()
            _ = try XMLReader(vocabulary: RootHandler.vocabulary, limits: limits)
                .parse(try package.stream(part), handler: handler)
            return handler.root
        } catch {
            return nil
        }
    }
}

/// An id in the namespace of relationships, or `o:relid`, that is not among the known ones. Hyperlinks lead to no part.
private final class LostRelationshipHandler: XMLEventHandler {
    private static let hyperlink = XMLName(.spreadsheetML, "hyperlink")
    static let vocabulary = XMLVocabulary([hyperlink])
    private let hyperlinkID = vocabulary.id(of: hyperlink)
    private let known: Set<String>
    private(set) var isFound = false

    init(_ known: Set<String>) { self.known = known }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if let name = element.name, name == hyperlinkID { return .proceed }
        let ids =
            element.attributes(in: .officeRelationships).map(\.value)
            + element.attributes(in: .vmlOffice).filter { $0.localName == "relid" }.map(\.value)
        if ids.contains(where: { !$0.isEmpty && !known.contains($0) }) { isFound = true }
        return isFound ? .stop : .proceed
    }
}

private final class RootHandler: XMLEventHandler {
    static let calcChain = XMLName(.spreadsheetML, "calcChain")
    static let externalLink = XMLName(.spreadsheetML, "externalLink")
    private static let known = [calcChain, externalLink]
    static let vocabulary = XMLVocabulary(known)
    private(set) var root: XMLName?

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        root = Self.known.first { element.name != nil && element.name == Self.vocabulary.id(of: $0) }
        return .stop
    }
}

extension L1Run {
    /// L1-3: whatever the plan says, only a part of the closed list may be gone.
    func checkDeletions(
        source: PackageIndex, result: PackageIndex, graph: PackageGraph, reader: ZipPackage, limits: ReadLimits
    ) {
        func isGone(_ part: PartName) -> Bool { result.entry(for: part)?.part == nil }
        let gone = source.parts.filter(isGone)
        guard !gone.isEmpty else { return }
        let witness = PartWitness(reader, limits: limits)
        func isLink(_ part: PartName) -> Bool {
            RemovablePart.isExternalLink(part, in: graph, package: reader, witness: witness, limits: limits)
        }
        let lost = gone.filter { part in
            // the `.rels` of a link goes with the link, and no other goes at all
            if let owner = part.relationshipsSource {
                guard case .part(let link) = owner else { return true }
                return !(isGone(link) && isLink(link))
            }
            return RemovablePart.kind(of: part, in: graph, package: reader, witness: witness, limits: limits) == nil
                && !isLink(part)
        }
        // a part the plan does not delete is `missingEntry` already
        let deleted = lost.filter { isDeleted($0) }
        if !deleted.isEmpty { fail(.entrySet, .partNotRemovable, deleted.map { .part($0) }) }
    }
}
