// The named styles of a workbook and what may happen to each (STYLE-003, 2 and 14; design 5.2, 4.1). It holds names
// of the workbook: never print it, never put it into a report as it is.

import XLCore
import XLPackage

struct StyleGraph: Sendable {
    /// Why a named style stays; the raw values are the codes of the card.
    enum Kept: String, Sendable {
        case builtin, normal, referencedByCellXf, referencedByTable
        case hasExtension = "extension"
    }

    /// STYLE-003 is not offered. The counts below are still what could be read.
    var refusal: StyleRefusal?
    var scan: StyleSheetScan
    /// By `cellStyles` entry: nil, the style is unused and may go. Empty when `refusal` is set.
    var kept: [Kept?] = []
    /// By sample: how many `cellXfs` entries name it.
    var formatsBySample: [UInt32] = []

    /// What a plan is made of (design 5.2, 3): numbers only. nil when STYLE-003 is not offered. The twins of the
    /// merge are added by STYLE-002.
    var basis: StyleBasis? {
        guard refusal == nil, let part = scan.part else { return nil }
        var written = formatsBySample
        // not written is sample 0, which the list counted them on
        if let first = written.indices.first { written[first] -= UInt32(clamping: scan.formatsWithoutSample) }
        return StyleBasis(
            part: part, samples: scan.sampleCount, formats: scan.formatSamples.count, formatsBySample: written,
            names: zip(scan.styles, kept).map { style, kept in
                StyleName(sample: UInt32(clamping: style.sample), isUnused: kept == nil)
            })
    }

    static let memoKey = MemoKey<StyleGraph>("STYLE.graph")

    /// Names of unused styles, in the order of `cellStyles`.
    var removed: [StyleEntry] {
        zip(scan.styles, kept).compactMap { style, kept in kept == nil ? style : nil }
    }

    /// The samples that lose their last name and that no cell format points at.
    var removedSamples: Set<Int> {
        var gone = Set(removed.map(\.sample))
        for (style, kept) in zip(scan.styles, kept) where kept != nil { gone.remove(style.sample) }
        return gone
    }

    /// An attribute whose local name ends in `CellStyle`, in either case, holds the name of a style.
    static func namesStyle(_ localName: String) -> Bool {
        localName.utf8.count >= 9 && localName.lowercased().hasSuffix("cellstyle")
    }

    /// The graph of the workbook, built once per `context`.
    ///
    /// Throws `PartReadError.io` and `CancellationError` only: anything else is a `refusal`.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> StyleGraph {
        try await context.memo.value(for: memoKey) {
            let scan = try await StyleSheetScan.load(from: package, context: context)
            var graph = StyleGraph(refusal: scan.refusal, scan: scan)
            var samples = [UInt32](repeating: 0, count: scan.sampleCount)
            for sample in scan.formatSamples where Int(sample) < samples.count { samples[Int(sample)] += 1 }
            graph.formatsBySample = samples
            guard scan.refusal == nil else { return graph }

            var mentions = StyleUses(names: scan.mentioned)
            if let search = scan.search {
                mentions = try await StyleUses.gather(search, scan: scan, package: package, context: context)
            }
            if let refusal = mentions.refusal {
                graph.refusal = refusal
                return graph
            }
            graph.kept = scan.styles.map { style in
                if style.isBuiltin { return .builtin }
                if style.sample == 0 { return .normal }
                if samples[style.sample] > 0 { return .referencedByCellXf }
                if mentions.names.contains(style.name.lowercased()) { return .referencedByTable }
                if style.hasExtension || scan.extendedSamples.contains(style.sample) { return .hasExtension }
                if let guid = style.guid, mentions.guids.contains(guid) { return .hasExtension }
                return nil
            }
            // what Excel makes of an empty list of names is not known
            if graph.kept.allSatisfy({ $0 == nil }) {
                graph.refusal = .unexpectedMarkup
                graph.kept = []
            }
            return graph
        }
    }
}

/// What the parts of the package say about the styles.
struct StyleUses: Sendable {
    /// Lower case.
    var names: Set<String>
    /// GUIDs that stand somewhere besides their own style.
    var guids: Set<String> = []
    var refusal: StyleRefusal?

    /// What one part gave.
    private struct PartUse: Sendable {
        var names: Set<String> = []
        var hits = StyleMentionHits()
        var refusal: StyleRefusal?
    }

    static func gather(
        _ search: StyleSearch, scan: StyleSheetScan, package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> StyleUses {
        let limits = context.limits
        let width = limits.maxConcurrentPartReads
        var uses = StyleUses(names: scan.mentioned)
        var hits = StyleMentionHits()

        let worksheets = UseScanner.worksheets(context)
        let sheets = try await forEachPart(worksheets, width: width) { part -> PartUse? in
            var use = PartUse()
            do {
                let sheet = try await SheetScanner.scan(part, of: package, context: context)
                // not read to its end: it is searched like any other part
                guard let found = sheet.styleMentions else { return nil }
                use.hits = found
                if found.mayNameStyle || sheet.refusal == .encoding {
                    try parse(part, package, limits: limits, into: &use)
                }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadableTable
            } catch is AnalysisMemoError {
                use.refusal = .limitExceeded
            }
            return use
        }
        var done: Set<PartName> = []
        for (part, use) in zip(worksheets, sheets) {
            guard let use else { continue }
            done.insert(part)
            uses.add(use, &hits)
        }

        let rest = context.index.parts.filter { !done.contains($0) }
        let others = try await forEachPart(rest, width: width) { part -> PartUse in
            var use = PartUse()
            let isXML = holdsStyleNames(part, context)
            guard isXML || (!search.guids.isEmpty && !isImage(part, context)) else { return use }
            do {
                let source = StyleMentionSource(try package.stream(part), search)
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
                use.hits = source.hits
                // a table is read in any case: one that cannot be read may hold a name
                let mustRead =
                    use.hits.mayNameStyle || isTable(part, context) || !XMLEncodingSniffer.isUTF8OrUTF16(head)
                if isXML, mustRead, part != scan.part { try parse(part, package, limits: limits, into: &use) }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                use.refusal = .unreadableTable
            }
            return use
        }
        var own = StyleMentionHits()
        for (part, use) in zip(rest, others) {
            if part == scan.part { own = use.hits }
            var none = StyleMentionHits()
            uses.add(use, &none)
            if part != scan.part { hits.add(use.hits) }
        }
        // in its own part a GUID stands once, in its style
        for (guid, number) in search.guids
        where hits.guids[number] != nil || own.guids[number, default: 0] > 1 {
            uses.guids.insert(String(decoding: guid, as: UTF8.self))
        }
        return uses
    }

    private mutating func add(_ use: PartUse, _ hits: inout StyleMentionHits) {
        names.formUnion(use.names)
        hits.add(use.hits)
        if refusal == nil { refusal = use.refusal }
    }

    private static func parse(
        _ part: PartName, _ package: any ReadOnlyPackage, limits: ReadLimits, into use: inout PartUse
    ) throws {
        var names: Set<String> = []
        let vocabulary = XMLVocabulary([])
        let handler = ElementStream(vocabulary: vocabulary) { _, element in
            element.forEachNamedAttribute { local, _, value in
                if StyleGraph.namesStyle(local) { names.insert(value.lowercased()) }
            }
            return .proceed
        }
        _ = try readXML(package.stream(part), vocabulary: vocabulary, limits: limits, handler: handler)
        use.names.formUnion(names)
    }

    /// XML and VML by the extension or the content type, without the parts that are not about the styles of the
    /// book: relationships, content types, document properties and `customXml`.
    private static func holdsStyleNames(_ part: PartName, _ context: AnalysisContext) -> Bool {
        let name = part.asciiLowercased
        guard part.relationshipsSource == nil, name != PartName.contentTypes.asciiLowercased,
            !name.hasPrefix("/docprops/"), !name.hasPrefix("/customxml/")
        else { return false }
        if ["xml", "vml"].contains(part.opcExtension) { return true }
        let type = (context.graph.contentTypes.contentType(of: part) ?? "").lowercased()
        return (type.hasSuffix("xml") && !type.hasPrefix("image/")) || type.hasSuffix("vmldrawing")
    }

    private static func isImage(_ part: PartName, _ context: AnalysisContext) -> Bool {
        guard !["xml", "vml"].contains(part.opcExtension) else { return false }
        return (context.graph.contentTypes.contentType(of: part) ?? "").lowercased().hasPrefix("image/")
    }

    private static func isTable(_ part: PartName, _ context: AnalysisContext) -> Bool {
        part.asciiLowercased.hasPrefix("/xl/tables/")
            || (context.graph.contentTypes.contentType(of: part) ?? "").lowercased().hasSuffix(
                "spreadsheetml.table+xml")
    }
}
