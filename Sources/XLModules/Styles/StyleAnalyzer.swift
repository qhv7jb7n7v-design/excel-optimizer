// A-04: how many styles a workbook has, how many nothing uses, how many look the same and what they weigh. It reads
// only. What it reads stays in `context.memo` for STYLE-003 and STYLE-002.

import XLCore
import XLPackage

public struct StyleAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-04")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<StyleReport> {
        var report = StyleReport()
        let part = stylePart(context)
        if let part, let entry = context.index.entry(for: part) {
            let size = max(context.index.fileSize, 1)
            report.part = StylePartWeight(
                name: part, compressedSize: entry.compressedSize, uncompressedSize: entry.uncompressedSize,
                share: Double(entry.compressedSize) / Double(size))
        }
        if context.format.kind == .xlsb {
            report.unavailable = .binaryWorkbook
        } else if let part {
            try await count(part, package, context, into: &report)
        } else {
            report.unavailable = .noStyleSheet
        }
        return AnalyzerOutput(report: report, findings: findings(report))
    }

    private func stylePart(_ context: AnalysisContext) -> PartName? {
        let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
        guard case .part(let workbook) = main?.target else { return nil }
        var parts: Set<PartName> = []
        for relationship in context.graph.relationships(from: workbook) where relationship.kind.rawValue == "styles" {
            if case .part(let part) = relationship.target { parts.insert(part) }
        }
        return parts.count == 1 ? parts.first : nil
    }

    private func count(
        _ part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext, into report: inout StyleReport
    ) async throws {
        let size = report.part?.uncompressedSize ?? 0
        guard size <= StyleSheetScan.maxPartBytes else {
            report.unavailable = .partTooLarge
            return
        }
        let lists: StyleLists
        do {
            lists = try await context.memo.value(for: StyleLists.memoKey) {
                try StyleLists.read(part, of: package, size: size, limits: context.limits)
            }
        } catch let error as PartReadError {
            switch error {
            case .io: throw error
            case .limitExceeded: report.unavailable = .partTooLarge
            default: report.unavailable = .unreadablePart
            }
            return
        } catch is AnalysisMemoError {
            report.unavailable = .partTooLarge
            return
        }
        guard !lists.isForeignEncoding else {
            report.unavailable = .unsupportedEncoding
            return
        }
        guard lists.isStyleSheet else {
            report.unavailable = .unreadablePart
            return
        }
        report.sections = StyleSection.allCases.compactMap { section in
            lists.sections[section].map { StyleSectionWeight(section: section, bytes: $0) }
        }
        report.tableStyles = lists.tableStyles
        report.slicerStyles = lists.slicerStyles

        let looks = StyleLists.Looks(lists)
        let used = try await usedFormats(package, context)
        report.cellFormats = StyleListStats(
            total: lists.formats.count,
            unused: used.map { used in
                lists.formats.indices.count { $0 > 0 && !($0 < StyleNumberSet.limit && used.contains($0)) }
            },
            duplicates: duplicates(
                lists.formats.map { xf in looks.key(xf).map { "\($0)\u{4}\(StyleLists.number(xf, "xfId"))" } }))
        let xfs = lists.formats + lists.samples
        report.fonts = list(lists.fonts, referred: xfs, by: "fontId")
        // the first two fills and the first border are the ones Excel expects to be there
        report.fills = list(lists.fills, referred: xfs, by: "fillId", reserved: 2)
        report.borders = list(lists.borders, referred: xfs, by: "borderId", reserved: 1)
        report.numberFormats = numberFormats(lists, xfs)

        let graph = try await StyleGraph.load(from: package, context: context)
        report.samples = samples(lists, looks, namedBy: graph.scan.styles)
        report.namedStyles = namedStyles(graph, lists, looks)
        report.dxfs = dxfs(try await DxfGraph.load(from: package, context: context))
    }

    /// The `cellXfs` numbers cells, rows and columns use; nil when a sheet was not read to its end.
    private func usedFormats(
        _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws -> StyleNumberSet? {
        let worksheets = UseScanner.worksheets(context)
        let sheets = try await forEachPart(worksheets, width: context.limits.maxConcurrentPartReads) {
            part -> StyleNumberSet? in
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                guard scan.refusal == nil, !scan.isOverLimit, scan.cellProblem != .unexpectedMarkup else { return nil }
                return scan.usedStyles
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return nil
            } catch is AnalysisMemoError {
                return nil
            }
        }
        var all = StyleNumberSet()
        for sheet in sheets {
            guard let sheet else { return nil }
            all.formUnion(sheet)
        }
        return all
    }

    /// Items minus different contents; an item with unknown content is its own.
    private func duplicates(_ keys: [String?]) -> Int {
        let known = keys.compactMap { $0 }
        return known.count - Set(known).count
    }

    private func samples(
        _ lists: StyleLists, _ looks: StyleLists.Looks, namedBy styles: [StyleEntry]
    ) -> StyleListStats {
        var referred: Set<Int> = []
        for xf in lists.formats { referred.insert(StyleLists.number(xf, "xfId")) }
        // an orphan is named by no style and no cell format
        for style in styles { referred.insert(style.sample) }
        return StyleListStats(
            total: lists.samples.count, unused: lists.samples.indices.count { !referred.contains($0) },
            duplicates: duplicates(lists.samples.map { looks.key($0) }))
    }

    private func list(
        _ items: [StyleElement], referred xfs: [StyleElement], by name: String, reserved: Int = 0
    ) -> StyleListStats {
        var referred = Set(0..<reserved)
        for xf in xfs { referred.insert(StyleLists.number(xf, name)) }
        return StyleListStats(
            total: items.count, unused: items.indices.count { !referred.contains($0) },
            duplicates: duplicates(items.map { $0.isOpaque ? nil : $0.canonical }))
    }

    /// The custom formats: numbers under 164 are built in (§18.8.30).
    private func numberFormats(_ lists: StyleLists, _ xfs: [StyleElement]) -> StyleListStats {
        let custom = lists.numberFormats.filter { $0.id >= 164 }
        var referred: Set<Int> = []
        for xf in xfs { referred.insert(StyleLists.number(xf, "numFmtId")) }
        return StyleListStats(
            total: custom.count, unused: custom.count { !referred.contains($0.id) },
            duplicates: duplicates(custom.map { $0.code }))
    }

    private func namedStyles(_ graph: StyleGraph, _ lists: StyleLists, _ looks: StyleLists.Looks) -> NamedStyleStats {
        let styles = graph.scan.styles
        let builtin = styles.count { $0.isBuiltin }
        let keys = styles.map { style in
            lists.samples.indices.contains(style.sample) ? looks.key(lists.samples[style.sample]) : nil
        }
        var groups: [String: Int] = [:]
        for case let key? in keys { groups[key, default: 0] += 1 }

        var named: Set<Int> = []
        for xf in lists.formats { named.insert(StyleLists.number(xf, "xfId")) }

        let isCounted = graph.kept.count == styles.count && !styles.isEmpty
        let isEmpty = graph.refusal == .noStyleSheet && styles.isEmpty
        var unused: [StyleEntry] = []
        var held: Int?
        if isCounted {
            unused = zip(styles, graph.kept).compactMap { style, kept in
                !style.isBuiltin && (kept == nil || kept == .hasExtension) && !named.contains(style.sample)
                    ? style : nil
            }
            held = graph.kept.count { $0 == .referencedByTable }
        }
        return NamedStyleStats(
            total: styles.count, builtin: builtin, custom: styles.count - builtin,
            unused: isCounted || isEmpty ? unused.count : nil, heldByTables: isEmpty ? 0 : held,
            duplicateGroups: groups.values.count { $0 > 1 },
            duplicateExtra: groups.values.reduce(0) { $0 + $1 - 1 },
            mergeable: isCounted ? mergeable(graph, lists, keys) : isEmpty ? 0 : nil,
            sampleNames: unused.prefix(5).map { SensitiveText(value: $0.name, sensitivity: .userName) })
    }

    /// The names STYLE-002 takes once STYLE-003 is done (card O-06, 2.4): of the names that look the same one stays;
    /// a custom one that no table holds goes.
    private func mergeable(_ graph: StyleGraph, _ lists: StyleLists, _ keys: [String?]) -> Int {
        let styles = graph.scan.styles
        var groups: [String: [Int]] = [:]
        for (index, style) in styles.enumerated() {
            guard let kept = graph.kept[index], kept != .hasExtension, !style.hasExtension,
                !graph.scan.extendedSamples.contains(style.sample), let key = keys[index]
            else { continue }
            // RowLevel_n and ColLevel_n are not in the gallery
            if lists.builtinNumbers.indices.contains(index), [1, 2].contains(lists.builtinNumbers[index]) { continue }
            groups[key, default: []].append(index)
        }
        func isHeld(_ index: Int) -> Bool { graph.mentioned.contains(styles[index].name.lowercased()) }
        func rank(_ index: Int) -> (Int, Int, Int, Int, Int) {
            (
                styles[index].isHidden ? 1 : 0, styles[index].isBuiltin ? 0 : 1, isHeld(index) ? 0 : 1,
                styles[index].name.unicodeScalars.count, index
            )
        }
        return groups.values.reduce(0) { sum, members in
            guard members.count > 1, let best = members.min(by: { rank($0) < rank($1) }) else { return sum }
            return sum
                + members.count { index in
                    // the sample of "Normal" stays with its names (K-1)
                    index != best && !styles[index].isBuiltin && !isHeld(index) && styles[index].sample != 0
                }
        }
    }

    private func dxfs(_ graph: DxfGraph) -> DxfStats {
        let isTold =
            switch graph.refusal {
            case .unreadablePart, .unsupportedEncoding, .limitExceeded, .unknownReference, .binaryWorkbook: false
            case .invalidReference, .unexpectedMarkup, nil: true
            }
        return DxfStats(
            total: graph.total, unused: isTold ? graph.unused.count : nil, distinct: graph.distinct,
            duplicates: graph.duplicates,
            references: DxfReferenceKind.allCases.compactMap { kind in
                graph.references[kind].map { DxfReferenceCount(kind: kind.rawValue, count: $0) }
            },
            outOfRange: graph.outOfRange, unknownReferences: graph.uses.unknown)
    }

    // MARK: findings (card A-04, 2.2)

    private func findings(_ report: StyleReport) -> [Finding] {
        let own = FindingFactory(module: id)
        let merge = FindingFactory(module: ModuleID(rawValue: "STYLE-002"))
        var findings: [Finding] = []
        let subjects: [ObjectRef] = report.part.map { [.part($0.name)] } ?? []

        if let named = report.namedStyles, let part = report.part, let unused = named.unused, unused >= 10 {
            let isHeavy = unused >= 1_000 || (unused >= 100 && part.share >= 0.01)
            findings.append(
                own.finding(
                    "unusedNamedStyles", isHeavy ? .warning : .info,
                    arguments: [.integer(Int64(unused)), .integer(Int64(named.total))], subjects: subjects))
            if part.compressedSize >= 1 << 20 || part.share >= 0.05 {
                findings.append(
                    own.finding("heavyStyles", .info, arguments: [.byteCount(part.compressedSize)], subjects: subjects))
            }
        }
        if let mergeable = report.namedStyles?.mergeable, mergeable >= 10 {
            findings.append(
                merge.finding(
                    "duplicateNamedStyles", .info, arguments: [.integer(Int64(mergeable))], subjects: subjects))
        }
        if let dxfs = report.dxfs {
            if dxfs.duplicates >= 100 {
                findings.append(
                    own.finding(
                        "duplicateDxfs", .info, arguments: [.integer(Int64(dxfs.duplicates))], subjects: subjects))
            }
            if dxfs.total >= 10_000 {
                findings.append(
                    own.finding("manyDxfs", .info, arguments: [.integer(Int64(dxfs.total))], subjects: subjects))
            }
        }
        let counted = [report.cellFormats, report.samples, report.fonts, report.fills, report.borders]
        if counted.contains(where: { ($0?.total ?? 0) > 0 }) || (report.namedStyles?.total ?? 0) > 0
            || (report.dxfs?.total ?? 0) > 0
        {
            findings.append(
                own.finding(
                    "styleOverview", .info,
                    arguments: [
                        .integer(Int64(report.cellFormats?.total ?? 0)),
                        .integer(Int64(report.namedStyles?.total ?? 0)), .integer(Int64(report.dxfs?.total ?? 0)),
                    ], subjects: subjects))
        }
        return findings
    }
}
