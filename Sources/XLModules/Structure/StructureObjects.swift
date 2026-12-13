/// Objects of the workbook level: styles, caches, links, macros and the small parts.
extension StructureRun {
    mutating func styles() async throws -> Observed<StyleCounts> {
        guard !binary else { return .unavailable(.binaryPart) }
        guard let part = mainTargets("styles").first else { return .absent }
        let outcome = try await reads.read([part]) { try StylesCounter.scan($0, limits: $1) }[part]
        return outcome?.observed { $0 } ?? .absent
    }

    mutating func pivotCaches(_ sheets: [SheetInfo]) async throws -> [PivotCacheInfo] {
        let pivotTables = Set(sheets.flatMap { $0.pivotTables.map(\.part) }).sorted()
        var users: [PartName: Int] = [:]
        for table in pivotTables {
            try Task.checkCancellation()
            for cache in reads.targets(of: table, "pivotCacheDefinition") { users[cache, default: 0] += 1 }
        }
        // declared by the main part, then any cache only a pivot table reaches
        let parts = Set(mainTargets("pivotCacheDefinition") + users.keys).sorted()
        var cacheIds: [PartName: UInt32] = [:]
        for entry in workbook.pivotCaches {
            try Task.checkCancellation()
            guard let part = entry.relationshipId.flatMap(mainPart(of:)) else { continue }
            cacheIds[part] = entry.cacheId
        }
        let outcomes = try await reads.read(binary ? [] : parts) {
            try PartRootReaders.pivotCache($0, limits: $1)
        }
        if !binary {
            unusedCaches = try await unfiltered(parts.filter { users[$0] == nil })
        }
        return parts.map { part in
            let outcome = outcomes[part] ?? .failed(.binaryPart)
            let cacheId: Observed<UInt32> =
                unreadableWorkbook.map { .unavailable($0) } ?? cacheIds[part].map { .value($0) } ?? .absent
            return PivotCacheInfo(
                part: part, cacheId: cacheId,
                recordsPart: reads.targets(of: part, "pivotCacheRecords").first,
                recordCount: outcome.observed { $0.recordCount.flatMap(XMLValues.int) },
                refreshOnLoad: outcome.observed { $0.refreshOnLoad.flatMap(XMLValues.boolean) },
                saveData: outcome.observed { $0.saveData.flatMap(XMLValues.boolean) },
                sourceType: outcome.observed(\.sourceType), usedByPivotTables: users[part] ?? 0)
        }
    }

    /// Caches without a pivot table that no slicer or timeline cache filters either. Those point at a cache
    /// by the `pivotCacheId` of its `extLst`, so their parts are read only now (design 1.6, D-9). A part that
    /// cannot be read leaves the question open, and the cache is not called unused.
    private mutating func unfiltered(_ caches: [PartName]) async throws -> [PartName] {
        let filters = mainTargets("ms:slicerCache", "ms:timelineCache", "ms:TimelineCache")
        guard !caches.isEmpty, !filters.isEmpty else { return caches }
        let outcomes = try await reads.read(
            caches + filters,
            ceiling: StructureReads.Ceiling(limit: KeptLimits.allPivotCacheIds) { ids in
                Kept(items: ids.count, bytes: ids.reduce(0) { $0 + $1.utf8.count })
            }
        ) { try ElementCounters.pivotCacheIds($0, limits: $1) }
        if filters.contains(where: { outcomes[$0]?.value == nil }) { return [] }
        let filtered = Set(filters.flatMap { outcomes[$0]?.value ?? [] })
        return caches.filter { cache in
            guard let own = outcomes[cache]?.value else { return false }
            return filtered.isDisjoint(with: own)
        }
    }

    mutating func externalLinks() async throws -> [ExternalLinkInfo] {
        let parts = mainTargets("externalLink")
        let outcomes = try await reads.read(binary ? [] : parts) {
            try PartRootReaders.externalLink($0, limits: $1)
        }
        let listed = Set(
            try workbook.externalReferences.compactMap { id in
                try Task.checkCancellation()
                return mainPart(of: id)
            })
        return parts.map { part in
            let outcome = outcomes[part] ?? .failed(.binaryPart)
            return ExternalLinkInfo(
                part: part, kind: outcome.observed(\.kind),
                target: target(of: part, namedBy: outcome.value?.relationshipId),
                listedInWorkbook: unreadableWorkbook.map { .unavailable($0) } ?? .value(listed.contains(part)))
        }
    }

    /// The address named by `externalBook/@r:id`. Excel writes a second, alternate one, often listed first;
    /// without the id (.xlsb) the `externalLinkPath` relationship with the lowest number is taken, which held
    /// on the corpus (the exact answer is in `BrtBeginSupBook`, [MS-XLSB] §2.4.235, not read here).
    private func target(of part: PartName, namedBy id: String?) -> Observed<SensitiveText> {
        let external = context.graph.relationships(from: part).compactMap { relationship -> (Relationship, String)? in
            guard case .external(let address) = relationship.target else { return nil }
            return (relationship, address)
        }
        let standard = external.filter { $0.0.kind.rawValue == "externalLinkPath" }
            .min { lhs, rhs in
                let (left, right) = (Array(lhs.0.id.utf8), Array(rhs.0.id.utf8))
                return left.count != right.count ? left.count < right.count : left.lexicographicallyPrecedes(right)
            }
        let named = id.flatMap { id in external.first { $0.0.id.utf8.elementsEqual(id.utf8) } }
        let chosen = named ?? standard ?? external.first
        return chosen.map { .value(SensitiveText(value: $0.1, sensitivity: .address)) } ?? .absent
    }

    mutating func macros() async throws -> MacroSummary {
        let kinds = context.sheets.entries.map(\.kind)
        let macroSheets = kinds.count { $0 == .macrosheet || $0 == .intlMacrosheet }
        let dialogSheets = kinds.count { $0 == .dialogsheet }
        var vba: VbaInfo?
        if let part = mainTargets("ms:vbaProject").first, let entry = context.index.entry(for: part) {
            let outcome = try await reads.read([part], prefix: VBASignature.length) { stream, _ in
                Scanned(value: try VBASignature.isCompoundFile(stream), conformance: nil)
            }[part]
            let signatures =
                reads.targets(of: part, "ms:vbaProjectSignature")
                + reads.targets(of: part, "ms:vbaProjectSignatureAgile")
                + reads.targets(of: part, "ms:vbaProjectSignatureV3")
            vba = VbaInfo(
                part: part, compressedSize: entry.compressedSize, uncompressedSize: entry.uncompressedSize,
                hasCfbSignature: outcome?.value ?? false, isSigned: !signatures.isEmpty)
        }
        return MacroSummary(
            vba: vba, macroSheetCount: macroSheets, dialogSheetCount: dialogSheets,
            hasMacros: vba != nil || macroSheets + dialogSheets > 0)
    }

    mutating func connectionCount() async throws -> Observed<Int> {
        guard let part = mainTargets("connections").first else { return .value(0) }
        if binary, Self.isBinary(part) { return .unavailable(.binaryPart) }
        let outcome = try await reads.read([part]) { try ElementCounters.connections($0, limits: $1) }[part]
        return outcome?.observed { $0 } ?? .absent
    }

    mutating func sharedStrings() async throws -> Observed<SharedStringsHeader> {
        guard let part = mainTargets("sharedStrings").first else { return .absent }
        guard !binary else { return .unavailable(.binaryPart) }
        let outcome = try await reads.read([part]) { try PartRootReaders.sharedStrings($0, limits: $1) }[part]
        return outcome?.observed { header in
            SharedStringsHeader(
                count: header.count.flatMap(XMLValues.int).map { .value($0) } ?? .absent,
                uniqueCount: header.uniqueCount.flatMap(XMLValues.int).map { .value($0) } ?? .absent)
        } ?? .absent
    }

    mutating func personCount() async throws -> Observed<Int> {
        guard let part = mainTargets("ms:person").first else { return .value(0) }
        let outcome = try await reads.read([part]) { try ElementCounters.persons($0, limits: $1) }[part]
        return outcome?.observed { $0 } ?? .absent
    }
}
