/// Whether iterative calculation is on (PKG-003 §2.5, §10). Three answers: the order of calculation may then
/// matter for cycles, so "unknown" is treated like "on" by the optimizer.
enum IterativeCalculation: Sendable, Equatable {
    case off, on, unknown
}

/// `workbook/calcPr/@iterate` (ECMA-376 Part 1 §18.2.2) or `BrtCalcProp.fIter` of an .xlsb (MS-XLSB, record
/// 157, not verified on a file with iterations: PKG-003 §2.5). Content of the book is never kept.
enum CalcSettingsReader {
    private static let calcPr = XMLName(.spreadsheetML, "calcPr")
    private static let iterate = XMLName(nil, "iterate")
    private static let names = Names([calcPr, iterate])

    private static let calcProp: UInt16 = 157  // BrtCalcProp
    /// recalcID, fAutoRecalc, cCalcCount (4 each), xnumDelta (8), cUserThreads (4), then 2 bytes of flags.
    private static let flagsOffset = 24
    private static let fIter: UInt8 = 0b100  // bit 2 of the first flag byte

    /// Throws only `PartReadError.io` and `CancellationError`: any other failure of the part is "unknown".
    static func read(
        _ package: any ReadOnlyPackage, mainPart: PartName, binary: Bool, limits: ReadLimits
    ) throws -> IterativeCalculation {
        do {
            let stream = try package.stream(mainPart)
            return binary
                ? try binaryFlag(stream, limits: limits) : try xmlFlag(stream, limits: limits)
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return .unknown
        }
    }

    private static func xmlFlag(_ stream: PartStream, limits: ReadLimits) throws -> IterativeCalculation {
        let settings = Settings()
        _ = try readXML(stream, vocabulary: names.vocabulary, limits: limits, handler: settings)
        return settings.found ?? .off
    }

    /// `calcPr` at any depth: which branch of `mc:AlternateContent` counts depends on the reader. Of two, nobody
    /// knows which one is in force.
    private final class Settings: XMLEventHandler {
        private(set) var found: IterativeCalculation?

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard let name = element.name, name == names[calcPr] else { return .proceed }
            guard found == nil else {
                found = .unknown
                return .stop
            }
            found =
                switch names.attribute(iterate, of: element) {
                case nil, "0", "false": .off
                case "1", "true": .on
                default: .unknown
                }
            return .proceed
        }
    }

    private static func binaryFlag(_ stream: PartStream, limits: ReadLimits) throws(PartReadError)
        -> IterativeCalculation
    {
        var reader = XLSBRecordReader(stream, maxRecordBytes: Int(clamping: limits.maxMetadataPartBytes))
        var found: IterativeCalculation?
        while let record = try reader.next() {
            guard record.type == calcProp else { continue }
            guard found == nil else { return .unknown }
            // a shorter record (25 bytes in one public-corpus book) has no flag byte we can trust
            guard record.payload.count >= flagsOffset + 2 else { return .unknown }
            found = record.payload[flagsOffset] & fIter != 0 ? .on : .off
        }
        return found ?? .off
    }
}
