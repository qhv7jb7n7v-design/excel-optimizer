// The differential formats of a workbook and who points at them (O-06, 2.1–2.3; design 5.2, 6), for the counts and
// findings of A-04. It only reads: what a change needs is added with STYLE-004.

import XLCore
import XLPackage

/// Why the figures do not say that a format is unused. The raw values are the codes of the card.
enum DxfRefusal: String, Sendable {
    case invalidReference, unknownReference, unreadablePart, unsupportedEncoding, unexpectedMarkup, limitExceeded
    case binaryWorkbook
}

struct DxfGraph: Sendable {
    /// The first one found; the counts are still what could be read.
    var refusal: DxfRefusal?
    var total = 0
    /// By `dxfId`: the content; nil: something in it is not known, it equals itself only.
    var contents: [String?] = []
    var uses = DxfUses()

    static let memoKey = MemoKey<DxfGraph>("STYLE.dxfs")

    /// Formats no reference points at, extensions among them.
    var unused: [Int] {
        var used = Set<Int>()
        for numbers in uses.counts.values { used.formUnion(numbers.keys) }
        return (0..<total).filter { !used.contains($0) }
    }

    /// Formats that stay with no reference: they hold an extension or something unknown (O-06, 2.3).
    var extended: [Int] {
        contents.indices.filter { contents[$0].map { $0.contains("<extLst") } ?? true }
    }

    var distinct: Int {
        var seen: Set<String> = []
        var unknown = 0
        for content in contents {
            if let content { seen.insert(content) } else { unknown += 1 }
        }
        return seen.count + unknown
    }

    var duplicates: Int { total - distinct }

    var references: [DxfReferenceKind: Int] {
        uses.counts.mapValues { $0.values.reduce(0, +) }
    }

    /// References that point past the list.
    var outOfRange: Int {
        uses.counts.values.reduce(uses.unreadable) { sum, numbers in
            numbers.reduce(sum) { $1.key < total ? $0 : $0 + $1.value }
        }
    }

    /// The graph of the workbook, built once per `context`. Throws `PartReadError.io` and `CancellationError` only:
    /// anything else is a `refusal`.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> DxfGraph {
        try await context.memo.value(for: memoKey) {
            var graph = DxfGraph()
            if context.format.kind == .xlsb {
                graph.refusal = .binaryWorkbook
                return graph
            }
            try await graph.readFormats(package, context)
            try await graph.readReferences(package, context)
            if graph.uses.unknown > 0 { graph.refuse(.unknownReference) }
            if graph.outOfRange > 0 { graph.refuse(.invalidReference) }
            return graph
        }
    }

    private mutating func refuse(_ reason: DxfRefusal) {
        if refusal == nil { refusal = reason }
    }

    private mutating func readFormats(_ package: any ReadOnlyPackage, _ context: AnalysisContext) async throws {
        do {
            contents = try await RangeStyles.load(from: package, context: context).formats.contents
            total = contents.count
        } catch let error as PartReadError {
            if case .io = error { throw error }
            if case .limitExceeded = error { refuse(.limitExceeded) } else { refuse(.unreadablePart) }
        }
    }

    /// What one part gave.
    private struct PartUse: Sendable {
        var uses = DxfUses()
        var refusal: DxfRefusal?
    }

    private mutating func readReferences(_ package: any ReadOnlyPackage, _ context: AnalysisContext) async throws {
        let limits = context.limits
        let width = limits.maxConcurrentPartReads
        let sheet = try await StyleSheetScan.load(from: package, context: context)
        let styles = sheet.part

        let worksheets = UseScanner.worksheets(context)
        let sheets = try await forEachPart(worksheets, width: width) { part -> PartUse? in
            var use = PartUse()
            do {
                let sheet = try await SheetScanner.scan(part, of: package, context: context)
                // not read to its end: it is searched like any other part
                guard let words = sheet.dxfWords else { return nil }
                // as many words as references found on the way: there is no other one
                if sheet.refusal == nil, words == sheet.dxfUses.total {
                    use.uses = sheet.dxfUses
                } else if words > 0 || sheet.refusal == .encoding {
                    use.uses = try DxfPlaces.read(
                        part, of: package, isStyles: false, words: sheet.refusal == .encoding ? nil : words,
                        limits: limits)
                }
                if sheet.refusal == .encoding, use.uses.total > 0 { use.refusal = .unsupportedEncoding }
                // L2 does not take a sheet whose rules stand out of their place (design 5.2, 6.1)
                if sheet.formats.problem == .unexpectedMarkup { use.refusal = .unexpectedMarkup }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadablePart
            } catch is AnalysisMemoError {
                use.refusal = .limitExceeded
            }
            return use
        }
        var done: Set<PartName> = []
        for (part, use) in zip(worksheets, sheets) {
            guard let use else { continue }
            done.insert(part)
            add(use)
        }

        // what was read for the named styles is not read again
        if let styles, StyleUses.mayCountDxfs(styles, context), let own = sheet.dxfUses {
            done.insert(styles)
            uses.add(own)
        }
        let known = try await StyleGraph.load(from: package, context: context).dxfWords
        let rest = context.index.parts.filter { !done.contains($0) && StyleUses.mayCountDxfs($0, context) }
        let others = try await forEachPart(rest, width: width) { part -> PartUse in
            var use = PartUse()
            do {
                if let words = known[part] {
                    use.uses = try DxfPlaces.read(part, of: package, isStyles: false, words: words, limits: limits)
                    return use
                }
                let source = DxfWordSource(try package.stream(part))
                var head: [UInt8] = []
                var buffer = [UInt8](repeating: 0, count: limits.xmlChunkBytes)
                while true {
                    try Task.checkCancellation()
                    let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
                    if count == 0 { break }
                    if head.count < XMLEncodingSniffer.headBytes {
                        head += buffer[..<min(count, XMLEncodingSniffer.headBytes - head.count)]
                    }
                }
                let isForeign = !XMLEncodingSniffer.isUTF8OrUTF16(head)
                guard source.count > 0 || isForeign else { return use }
                use.uses = try DxfPlaces.read(
                    part, of: package, isStyles: part == styles, words: isForeign ? nil : source.count, limits: limits)
                if Self.isWide(head), use.uses.total > 0 { use.refusal = .unsupportedEncoding }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadablePart
            }
            return use
        }
        for use in others { add(use) }
    }

    /// UTF-16, by the first bytes.
    static func isWide(_ head: [UInt8]) -> Bool {
        head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) || head.contains(0)
    }

    private mutating func add(_ use: PartUse) {
        uses.add(use.uses)
        if let reason = use.refusal { refuse(reason) }
    }
}
