/// The sheet list: relationship findings and what each sheet holds.
extension StructureRun {
    /// `context.sheets` says which entry got a part; why one did not is found here again, as the reference
    /// does. An empty `r:id` is a missing relationship (design 1.6, D-4).
    mutating func matchSheetRelationships() throws {
        guard let main else { return }
        var used: Set<[UInt8]> = []
        for (position, entry) in context.sheets.entries.enumerated() {
            try Task.checkCancellation()
            let id = entry.relationshipId
            // a module sheet of VBA has no relationship and no part ([MS-XLSB] §2.4.316)
            if binary, id == nil, entry.state == .value(.veryHidden) { continue }
            let relationship = id.flatMap { context.graph.relationship(from: main, id: $0) }
            guard let id, let relationship else {
                sheetNotes.append(("sheetPartMissing", position))
                continue
            }
            let key = Array(id.utf8)
            if !relationship.kind.isSheet || used.contains(key) {
                sheetNotes.append(("sheetRelationshipUnexpected", position))
                continue
            }
            used.insert(key)
            if entry.part == nil { sheetNotes.append(("sheetPartMissing", position)) }
        }
        // without a list of sheets every relationship would be "unlisted"
        guard context.sheets.source != .partNamesOnly, workbookFailure == nil else { return }
        unlisted = context.graph.relationships(from: main).filter {
            $0.kind.isSheet && !used.contains(Array($0.id.utf8))
        }
    }

    mutating func sheets() async throws -> [SheetInfo] {
        let entries = context.sheets.entries
        // Several entries can lead to one part (two relationships, one target). Its objects are listed once, under
        // the first of them: otherwise the report grows as entries times objects.
        var listed: Set<PartName> = []
        var tables: [[PartName]] = []
        var pivots: [[PartName]] = []
        var slicers: [[PartName]] = []
        var timelines: [[PartName]] = []
        var legacy: [[PartName]] = []
        var threaded: [[PartName]] = []
        var charts: [Int] = []
        for entry in entries {
            try Task.checkCancellation()
            let part = entry.part.flatMap { listed.insert($0).inserted ? $0 : nil }
            func targets(_ kinds: String...) -> [PartName] {
                guard let part else { return [] }
                return Set(kinds.flatMap { reads.targets(of: part, $0) }).sorted()
            }
            tables.append(targets("table"))
            pivots.append(targets("pivotTable"))
            slicers.append(targets("ms:slicer"))
            timelines.append(targets("ms:timeline", "ms:Timeline"))
            legacy.append(targets("comments"))
            threaded.append(targets("ms:threadedComment"))
            let drawn = targets("drawing").flatMap {
                reads.targets(of: $0, "chart") + reads.targets(of: $0, "ms:chartEx")
            }
            charts.append(Set(drawn).count)
        }

        let heads = try await readHeads(entries)
        let tableReads = try await reads.read(binary ? [] : tables.flatMap { $0 }) {
            try PartRootReaders.table($0, limits: $1)
        }
        let pivotReads = try await reads.read(binary ? [] : pivots.flatMap { $0 }) {
            try PartRootReaders.pivotTable($0, limits: $1)
        }
        let itemParts = (slicers + timelines).flatMap { $0 }.filter { !Self.isBinary($0) }
        let itemReads = try await reads.read(itemParts) { try ElementCounters.slicersAndTimelines($0, limits: $1) }
        let threadReads = try await reads.read(
            threaded.flatMap { $0 },
            ceiling: StructureReads.Ceiling(limit: KeptLimits.allCellRefs) { threads in
                Kept(items: threads.rootRefs.count, bytes: threads.rootRefs.reduce(0) { $0 + $1.utf8.count })
            }
        ) { try ElementCounters.threads($0, limits: $1) }
        let commentReads = try await reads.read(
            legacy.flatMap { $0 }.filter { !Self.isBinary($0) },
            ceiling: StructureReads.Ceiling(limit: KeptLimits.allCellRefs) { refs in
                Kept(items: refs.count, bytes: refs.reduce(0) { $0 + $1.utf8.count })
            }
        ) { try ElementCounters.comments($0, limits: $1) }

        return try entries.enumerated().map { position, entry in
            try Task.checkCancellation()
            let head = entry.part.flatMap { heads[$0] }
            let codeName: Observed<SensitiveText>
            let dimension: Observed<String>
            if binary {
                codeName = .unavailable(.binaryPart)
                dimension = .unavailable(.binaryPart)
            } else {
                codeName = head?.observed { $0.codeName.map(Self.userName) } ?? .absent
                dimension = head?.observed(\.dimension) ?? .absent
            }
            return SheetInfo(
                index: entry.index, sheetId: entry.sheetId, name: entry.name, kind: entry.kind,
                state: entry.state, part: entry.part, codeName: codeName, dimension: dimension,
                tables: tables[position].map { table($0, tableReads[$0]) },
                pivotTables: pivots[position].map { pivotTable($0, pivotReads[$0]) },
                slicerCount: itemCount(slicers[position], itemReads),
                timelineCount: itemCount(timelines[position], itemReads),
                chartCount: charts[position],
                comments: comments(
                    legacy: legacy[position], threaded: threaded[position], commentReads, threadReads))
        }
    }

    private mutating func readHeads(
        _ entries: [SheetEntry]
    ) async throws -> [PartName: PartOutcome<SheetHeadScanner.Head>] {
        guard !binary else { return [:] }
        let parts = entries.compactMap { entry -> PartName? in
            switch entry.kind {
            case .worksheet, .macrosheet, .intlMacrosheet: entry.part
            case .chartsheet, .dialogsheet, nil: nil
            }
        }
        return try await reads.read(parts, prefix: limits.defaultPrefixBytes) {
            try SheetHeadScanner.scan($0, limits: $1)
        }
    }

    private func table(_ part: PartName, _ outcome: PartOutcome<PartRootReaders.Table>?) -> TableInfo {
        let outcome = outcome ?? .failed(.binaryPart)
        return TableInfo(
            part: part, name: outcome.observed { $0.name.map(Self.userName) },
            displayName: outcome.observed { $0.displayName.map(Self.userName) },
            ref: outcome.observed(\.ref), tableType: outcome.observed(\.tableType))
    }

    private func pivotTable(
        _ part: PartName, _ outcome: PartOutcome<PartRootReaders.PivotTable>?
    ) -> PivotTableInfo {
        let outcome = outcome ?? .failed(.binaryPart)
        return PivotTableInfo(
            part: part, name: outcome.observed { $0.name.map(Self.userName) },
            cacheId: outcome.observed { $0.cacheId.flatMap(XMLValues.uint32) })
    }

    /// Slicers and timelines are counted one by one (owner decision 12.12.2026). A binary part is not read.
    private func itemCount(_ parts: [PartName], _ outcomes: [PartName: PartOutcome<Int>]) -> Observed<Int> {
        var total = 0
        for part in parts {
            switch outcomes[part] ?? .failed(.binaryPart) {
            case .read(let count): total += count
            case .failed(let reason): return .unavailable(reason)
            }
        }
        return .value(total)
    }

    private func comments(
        legacy: [PartName], threaded: [PartName], _ commentReads: [PartName: PartOutcome<[String]>],
        _ threadReads: [PartName: PartOutcome<ElementCounters.Threads>]
    ) -> CommentCounts? {
        guard !legacy.isEmpty || !threaded.isEmpty else { return nil }
        let threads = threaded.compactMap { threadReads[$0]?.value }
        let threadFailure = threaded.lazy.compactMap { threadReads[$0]?.failure }.first
        let outcomes = legacy.map { commentReads[$0] ?? .failed(.binaryPart) }
        let legacyFailure = outcomes.lazy.compactMap(\.failure).first
        let refs = outcomes.flatMap { $0.value ?? [] }
        // Excel repeats a threaded comment as a plain one on the same cell
        let roots = Set(threads.flatMap(\.rootRefs))

        func counted(_ count: Int, unless failure: UnavailableReason?) -> Observed<Int> {
            failure.map { .unavailable($0) } ?? .value(count)
        }
        return CommentCounts(
            legacyComments: counted(refs.count, unless: legacyFailure),
            notes: counted(refs.count { !roots.contains($0) }, unless: legacyFailure ?? threadFailure),
            threads: counted(threads.reduce(0) { $0 + $1.threads }, unless: threadFailure),
            replies: counted(threads.reduce(0) { $0 + $1.replies }, unless: threadFailure))
    }

    static func userName(_ value: String) -> SensitiveText {
        SensitiveText(value: value, sensitivity: .userName)
    }

    /// .xlsb keeps these objects in BIFF12 parts.
    static func isBinary(_ part: PartName) -> Bool {
        part.asciiLowercased.hasSuffix(".bin")
    }
}
