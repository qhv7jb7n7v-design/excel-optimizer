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
        var found: IterativeCalculation = .off
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            guard depth == 1 else { return depth == 0 ? .proceed : .skipChildren }
            guard element.name == names[calcPr] else { return .skipChildren }
            let value = names.attribute(iterate, of: element).flatMap(XMLValues.boolean)
            found = value == true ? .on : .off
            return .stop  // the first `calcPr` decides, as in the reference
        }
        _ = try readXML(stream, vocabulary: names.vocabulary, limits: limits, handler: handler)
        return found
    }

    private static func binaryFlag(_ stream: PartStream, limits: ReadLimits) throws(PartReadError)
        -> IterativeCalculation
    {
        var reader = XLSBRecordReader(stream, maxRecordBytes: Int(clamping: limits.maxMetadataPartBytes))
        while let record = try reader.next() {
            guard record.type == calcProp else { continue }
            // a shorter record (25 bytes in one public-corpus book) has no flag byte we can trust
            guard record.payload.count >= flagsOffset + 2 else { return .unknown }
            return record.payload[flagsOffset] & fIter != 0 ? .on : .off
        }
        return .off
    }
}
