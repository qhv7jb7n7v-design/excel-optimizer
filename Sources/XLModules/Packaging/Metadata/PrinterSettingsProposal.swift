// META-001 — printer settings (techcard META-001 §2.2, §10: MEDIUM, `printerSettingsReset`; decision P-2).

extension RelationshipKind {
    /// `…/officeDocument/2006/relationships/printerSettings`; the Strict type gives the same kind.
    static let printerSettings = RelationshipKind(rawValue: "printerSettings")
}

/// Why a printer-settings part stays in the package: the argument of `META-001.printerSettingsPresent`.
enum PrinterSettingsKeptReason: String, Sendable {
    case declined, binarySheet, sharedTarget, relationshipIdRepeated, targetHasRelationships,
        referencedOutsidePageSetup, unreadableSheet
    case notPrinterSettings
    /// The sheet that names the part is not in UTF-8, so its `pageSetup` cannot be edited.
    case unsupportedEncoding
    /// Some part names a relationship that is gone: it may have led here.
    case lostReference
    /// `[Content_Types].xml` has several `Override` elements for the part.
    case repeatedOverride
    /// The relationships of the sheet, or `[Content_Types].xml`, cannot be edited.
    case packagePart
}

enum PrinterSettingsProposal {
    private struct Candidate {
        let part: PartName
        let relationship: Relationship
    }

    /// `declined` holds the confirmations the user refused: the parts that could go stay as the finding `declined`.
    static func make(
        _ package: any ReadOnlyPackage, context: AnalysisContext, overrides: [String: Int],
        declined: Set<WriteConfirmation>, factory: FindingFactory
    ) async throws -> OptimizerOutput {
        var findings: [Finding] = []
        var kept: [PartName: PrinterSettingsKeptReason] = [:]
        var perSheet: [PartName: [Candidate]] = [:]
        var missing: Set<PartName> = []
        for relationship in context.graph.relationships where relationship.kind == .printerSettings {
            try Task.checkCancellation()
            guard let source = relationship.source,
                let verdict = MetadataDeletion.verdict(for: relationship, in: context)
            else { continue }
            if case .targetMissing(let part) = verdict {
                guard missing.insert(part).inserted else { continue }
                // also `WriteBlocker.brokenRelationship` (P-1 = A): the book is analysis-only
                findings.append(
                    factory.finding("targetMissing", .info, arguments: [.part(part)], subjects: [.part(part)]))
                continue
            }
            if isBinary(source, context) {
                if let part = verdict.part { kept[part] = .binarySheet }
                continue
            }
            switch verdict {
            case .sharedTarget(let part): kept[part] = .sharedTarget
            case .relationshipIdRepeated(let part): kept[part] = .relationshipIdRepeated
            case .targetHasRelationships(let part): kept[part] = .targetHasRelationships
            case .targetMissing: break
            case .deletable(let part, _) where try !DeletedPartCheck.isPrinterSettings(part, package, context):
                kept[part] = .notPrinterSettings
            case .deletable(let part, let relationship):
                perSheet[source, default: []].append(Candidate(part: part, relationship: relationship))
            }
        }

        var collector = MetadataDeletion.Collector()
        let mayBeWanted = perSheet.isEmpty ? false : try await LostLinks.areThere(in: package, context: context)
        let refused = declined.contains(.printerSettingsReset)
        // each part is reached by one relationship: no part stands here twice
        let unique = perSheet.values.joined().map(\.part).filter { overrides[$0.asciiLowercased] == 1 }
        let typesAreEditable =
            try PackageEdits.problem(cuttingOverridesOf: unique.sorted(), overrides, package, context.limits) == nil
        for sheet in perSheet.keys.sorted() {
            try Task.checkCancellation()
            let candidates = perSheet[sheet] ?? []
            guard let references = try scan(sheet, ids: Set(candidates.map(\.relationship.id)), package, context) else {
                for candidate in candidates { kept[candidate.part] = .unreadableSheet }
                continue
            }
            let relationshipsAreEditable =
                try PackageEdits.problem(
                    cutting: candidates.map(\.relationship.id),
                    from: MetadataDeletion.relationshipsPart(of: sheet, in: context), package, context.limits) == nil
            var cut: [String] = []
            var matches = 0
            for candidate in candidates {
                let id = candidate.relationship.id
                if references.usedElsewhere.contains(id) {
                    kept[candidate.part] = .referencedOutsidePageSetup
                } else if mayBeWanted {
                    kept[candidate.part] = .lostReference
                } else if refused {
                    kept[candidate.part] = .declined
                } else if let obstacle = references.obstacle, references.pageSetupMatches[id] != nil {
                    kept[candidate.part] = obstacle
                } else if overrides[candidate.part.asciiLowercased, default: 1] > 1 {
                    kept[candidate.part] = .repeatedOverride
                } else if !relationshipsAreEditable
                    || (overrides[candidate.part.asciiLowercased] != nil && !typesAreEditable)
                {
                    kept[candidate.part] = .packagePart
                } else {
                    collector.delete(
                        candidate.part, relationship: candidate.relationship, overrides: overrides, in: context)
                    cut.append(id)
                    matches += references.pageSetupMatches[id] ?? 0
                }
            }
            collector.cutPageSetup(of: sheet, ids: cut, matches: matches)
        }

        for (part, reason) in kept.sorted(by: { $0.key < $1.key }) {
            findings.append(
                factory.finding(
                    "printerSettingsPresent", .info, arguments: [.part(part), .literal(reason.rawValue)],
                    subjects: [.part(part)]))
        }
        guard !collector.isEmpty else { return OptimizerOutput(findings: findings) }
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: "META-001.printerSettings"), module: MetadataOptimizer.moduleID,
            risk: .medium, confirmations: [.printerSettingsReset],
            // exact for the parts (their footprint in the index); the edited sheets and `.rels` shrink by tens of bytes
            heuristic: SizeEstimate(bytes: collector.footprint, confidence: Fixed1(rounding: 1)),
            changeSet: collector.changeSet())
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    /// `BrtPageSetup` and `BrtCsPageSetup` keep the relationship id in the binary sheet: level B, report only (§2.4).
    private static func isBinary(_ source: PartName, _ context: AnalysisContext) -> Bool {
        if context.format.kind == .xlsb { return true }
        return !(context.graph.contentTypes.contentType(of: source) ?? "").hasSuffix("+xml")
    }

    private struct References {
        let usedElsewhere: Set<String>
        let pageSetupMatches: [String: Int]
        /// Why no `pageSetup` of the sheet can be edited; a sheet that names none of the parts needs no edit.
        var obstacle: PrinterSettingsKeptReason?
    }

    /// nil if the sheet cannot be read (damaged: the book is blocked anyway by `crcMismatchInSource`).
    private static func scan(
        _ sheet: PartName, ids: Set<String>, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> References? {
        func references(_ found: PrinterSettingsReferences, _ obstacle: PrinterSettingsKeptReason?) -> References {
            References(
                usedElsewhere: found.usedElsewhere, pageSetupMatches: found.pageSetupMatches, obstacle: obstacle)
        }
        do {
            let obstacle: PrinterSettingsKeptReason
            do {
                // one reading for both questions: who names the parts, and can the write find these bytes
                let handler = PrinterSettingsReferences(wanted: ids)
                _ = try XMLTagWalk.run(
                    PrinterSettingsWalk(handler), over: package.stream(sheet),
                    vocabulary: PrinterSettingsReferences.vocabulary,
                    tracked: PrinterSettingsReferences.elements, detailed: PrinterSettingsReferences.detailed,
                    limits: context.limits)
                return references(handler, nil)
            } catch let error as SpliceError {
                switch error {
                case .cancelled: throw CancellationError()
                case .read(let reason): throw reason
                case .unsupportedEncoding: obstacle = .unsupportedEncoding
                case .desync, .matchCount, .overlap: obstacle = .unreadableSheet
                }
            }
            let handler = PrinterSettingsReferences(wanted: ids)
            _ = try readXML(
                package.stream(sheet), vocabulary: PrinterSettingsReferences.vocabulary, limits: context.limits,
                handler: handler)
            return references(handler, obstacle)
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }
}

extension MetadataVerdict {
    fileprivate var part: PartName? {
        switch self {
        case .deletable(let part, _), .targetMissing(let part), .sharedTarget(let part),
            .relationshipIdRepeated(let part), .targetHasRelationships(let part):
            part
        }
    }
}
