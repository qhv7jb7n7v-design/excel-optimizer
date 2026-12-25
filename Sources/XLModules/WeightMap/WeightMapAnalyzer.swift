/// A-01. Works from the context alone and reads no part: its time does not depend on the size of the file.
public struct WeightMapAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-01")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<WeightMap> {
        try Task.checkCancellation()
        let index = context.index
        let parts = partWeights(context)

        var headers: Int64 = 0
        var records = index.archiveRecords.reduce(0) { $0 + $1.range.length }
        for entry in index.entries {
            // a directory entry is no part: all of it is the structure of the archive
            if entry.part == nil {
                records += entry.footprint
            } else {
                headers += entry.localHeader.length + entry.dataDescriptorLength + entry.centralRecord.length
            }
        }
        let categories = categoryWeights(
            parts, zipOverhead: records, unaccounted: index.unaccounted.reduce(0) { $0 + $1.length })
        try Self.checkBalance(categories, fileSize: index.fileSize)

        let report = WeightMap(
            fileSize: index.fileSize, categoryTableVersion: CategoryTable.version, categories: categories,
            parts: parts, sheets: sheetWeights(context, parts: parts),
            sharedBetweenSheets: context.ownership.sharedBetweenSheets,
            zipStructureBytes: ZipStructureBytes(perPartHeaders: headers, archiveRecords: records),
            unaccounted: index.unaccounted)
        return AnalyzerOutput(report: report, findings: findings(context, parts: parts))
    }

    /// Every byte is in exactly one place. A difference is a bug of the program, not a property of the file,
    /// so it fails the module instead of becoming a finding (decision D-3).
    static func checkBalance(_ categories: [CategoryWeight], fileSize: Int64) throws {
        let total = categories.reduce(0) { $0 + $1.footprint }
        guard total == fileSize else { throw WeightMapImbalance(fileSize: fileSize, accounted: total) }
    }

    private func partWeights(_ context: AnalysisContext) -> [PartWeight] {
        let graph = context.graph
        let entries = context.index.entries.compactMap { entry in entry.part.map { (name: $0, entry: entry) } }
        return entries.sorted { $0.name < $1.name }.map { name, entry in
            // the graph holds the relationships of reachable sources only, sorted by (source, id)
            let incoming = graph.incoming(to: name)
            let kind =
                incoming.first { CategoryTable.category(of: $0.kind) != nil }?.kind ?? incoming.first?.kind
            let contentType = graph.contentTypes.contentType(of: name)
            let isOrphan = context.ownership.owner(of: name) == .unreachable
            return PartWeight(
                name: name, category: category(name, relationship: kind, contentType: contentType),
                relationship: isOrphan ? nil : kind, contentType: contentType,
                compressedSize: entry.compressedSize, uncompressedSize: entry.uncompressedSize,
                footprint: entry.footprint, compressionMethod: entry.method.rawValue, isOrphan: isOrphan)
        }
    }

    /// The first rule that applies (techcard A-01 §2.5). The relationship goes before the content type:
    /// a thumbnail is `image/jpeg`, but metadata.
    private func category(_ part: PartName, relationship: RelationshipKind?, contentType: String?) -> WeightCategory {
        let name = part.asciiLowercased
        if name == PartName.contentTypes.asciiLowercased || name.hasSuffix(".rels") { return .packageStructure }
        return relationship.flatMap(CategoryTable.category(of:))
            ?? contentType.flatMap(CategoryTable.category(ofContentType:)) ?? .unknown
    }

    private func categoryWeights(_ parts: [PartWeight], zipOverhead: Int64, unaccounted: Int64) -> [CategoryWeight] {
        var sums: [WeightCategory: (footprint: Int64, compressed: Int64, uncompressed: Int64, count: Int)] = [:]
        for part in parts {
            var sum = sums[part.category] ?? (0, 0, 0, 0)
            sum.footprint += part.footprint
            sum.compressed += part.compressedSize
            sum.uncompressed = declaredSum(sum.uncompressed, part.uncompressedSize)
            sum.count += 1
            sums[part.category] = sum
        }
        sums[.zipOverhead] = (zipOverhead, 0, 0, 0)
        if unaccounted > 0 { sums[.unaccounted] = (unaccounted, 0, 0, 0) }
        return sums.sorted { $0.key < $1.key }.map { category, sum in
            CategoryWeight(
                category: category, footprint: sum.footprint, compressedSize: sum.compressed,
                uncompressedSize: sum.uncompressed, partCount: sum.count)
        }
    }

    private func sheetWeights(_ context: AnalysisContext, parts: [PartWeight]) -> [SheetWeight] {
        // one pass over the parts, not one per sheet
        var owned: [PartName: [PartWeight]] = [:]
        for part in parts {
            if case .sheet(let sheet) = context.ownership.owner(of: part.name) {
                owned[sheet, default: []].append(part)
            }
        }
        // two entries of the sheet list can lead to one part: it is weighed once, under the first tab
        var seen: Set<PartName> = []
        return context.sheets.entries.compactMap { entry in
            guard let sheet = entry.part, seen.insert(sheet).inserted else { return nil }
            let own = owned[sheet] ?? []
            return SheetWeight(
                part: sheet, name: entry.name, ownedParts: own.map(\.name),
                footprint: own.reduce(0) { $0 + $1.footprint },
                uncompressedSize: own.reduce(0) { declaredSum($0, $1.uncompressedSize) })
        }
    }

    /// Uncompressed sizes are what the file declares, up to `Int64.max` each: their sum must not trap.
    private func declaredSum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }

    private static let kindsAboutFile: Set<String> = [
        "pkg:metadata/core-properties", "pkg:metadata/thumbnail", "extended-properties", "custom-properties",
    ]

    private func findings(_ context: AnalysisContext, parts: [PartWeight]) -> [Finding] {
        let factory = FindingFactory(module: id)
        func about(_ part: PartName, _ name: String, _ severity: Severity) -> Finding {
            factory.finding(name, severity, arguments: [.part(part)], subjects: [.part(part)])
        }
        var findings = parts.filter(\.isOrphan).map { about($0.name, "orphanPart", .info) }
        let trash = context.graph.trashItems
        findings += context.graph.partsWithoutContentType.filter { !trash.contains($0) }
            .map { about($0, "noContentType", .warning) }
        findings += context.graph.brokenRelationships.map { relationship in
            // the root relationships have no source part; "/" stands for the package, as in the reference.
            // The missing target is not repeated: it is free text of the file, not the name of a part.
            let source = relationship.source ?? PartName(rawValue: "/")
            // whether Excel opens a workbook without the parts about the file was not checked (card A-09, 2.2)
            return factory.finding(
                "brokenRelationship", .warning,
                form: Self.kindsAboutFile.contains(relationship.kind.rawValue) ? "OfProperties" : "",
                arguments: [.part(source)], subjects: [.relationship(source: source, id: relationship.id)])
        }
        findings += context.graph.contentTypes.overridesWithoutPart.map {
            about(PartName(rawValue: $0), "overrideWithoutPart", .info)
        }
        if context.sheets.source == .partNamesOnly {
            findings.append(factory.finding("sheetNamesUnavailable", .info))
        }
        return findings
    }
}

struct WeightMapImbalance: Error, Equatable {
    let fileSize: Int64
    let accounted: Int64
}
