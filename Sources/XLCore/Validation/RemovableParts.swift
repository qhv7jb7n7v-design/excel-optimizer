import XLPackage

/// The parts a copy may lack: a closed list. A relationship says what its target is meant to be, and in a damaged
/// workbook it can lie, so the content type must say the same, and so must every relationship to the part. The
/// checks of the copy (L1) and of two workbooks (`BookComparison`) ask here; the modules have their own check.
enum RemovablePart {
    private static let calcChainTypes = [
        "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml",
        "application/vnd.ms-excel.calcchain",  // .xlsb
    ]
    private static let printerSettingsType =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings"

    /// nil: the part is none of these, or it is not certain.
    static func kind(
        of part: PartName, in graph: PackageGraph, package: ZipPackage, limits: ReadLimits
    ) -> BookExpectedAbsence.Kind? {
        guard let type = graph.contentTypes.contentType(of: part)?.lowercased() else { return nil }
        let incoming = graph.incoming(to: part)
        guard !incoming.isEmpty else { return nil }
        func all(_ kind: String) -> Bool { incoming.allSatisfy { $0.kind.rawValue == kind } }
        if calcChainTypes.contains(type), all("calcChain") {
            return isCalcChain(part, binary: type == calcChainTypes[1], package, limits) ? .calcChain : nil
        }
        if type == printerSettingsType, all("printerSettings") { return .printerSettings }
        // the thumbnail of the package, not of a part
        if type.hasPrefix("image/"), all("pkg:metadata/thumbnail"), incoming.allSatisfy({ $0.source == nil }) {
            return .thumbnail
        }
        return nil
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
            let handler = RootHandler()
            _ = try XMLReader(vocabulary: RootHandler.vocabulary, limits: limits)
                .parse(try package.stream(part), handler: handler)
            return handler.isCalcChain
        } catch {
            return false
        }
    }
}

private final class RootHandler: XMLEventHandler {
    private static let calcChain = XMLName(.spreadsheetML, "calcChain")
    static let vocabulary = XMLVocabulary([calcChain])
    private(set) var isCalcChain = false

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        isCalcChain = element.name != nil && element.name == Self.vocabulary.id(of: Self.calcChain)
        return .stop
    }
}

extension L1Run {
    /// L1-3: whatever the plan says, only a part of the closed list may be gone.
    func checkDeletions(
        source: PackageIndex, result: PackageIndex, graph: PackageGraph, reader: ZipPackage, limits: ReadLimits
    ) {
        let lost = source.parts.filter { part in
            result.entry(for: part)?.part == nil
                && RemovablePart.kind(of: part, in: graph, package: reader, limits: limits) == nil
        }
        // a part the plan does not delete is `missingEntry` already
        let deleted = lost.filter { isDeleted($0) }
        if !deleted.isEmpty { fail(.entrySet, .partNotRemovable, deleted.map { .part($0) }) }
    }
}
