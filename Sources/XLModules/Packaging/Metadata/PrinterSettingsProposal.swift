// META-001 — printer settings (techcard META-001 §2.2, §10: MEDIUM, `printerSettingsReset`; decision P-2).

extension RelationshipKind {
    /// `…/officeDocument/2006/relationships/printerSettings`; the Strict type gives the same kind.
    static let printerSettings = RelationshipKind(rawValue: "printerSettings")
}

/// Why a printer-settings part stays in the package: the argument of `META-001.printerSettingsPresent`.
enum PrinterSettingsKeptReason: String, Sendable {
    case declined, binarySheet, sharedTarget, targetHasRelationships, referencedOutsidePageSetup, unreadableSheet
    case notPrinterSettings
}

enum PrinterSettingsProposal {
    private struct Candidate {
        let part: PartName
        let relationship: Relationship
    }

    /// `declined` holds the confirmations the user refused: the parts that could go stay as the finding `declined`.
    static func make(
        _ package: any ReadOnlyPackage, context: AnalysisContext, overrides: Set<String>,
        declined: Set<WriteConfirmation>, factory: FindingFactory
    ) throws -> OptimizerOutput {
        var findings: [Finding] = []
        var kept: [PartName: PrinterSettingsKeptReason] = [:]
        var perSheet: [PartName: [Candidate]] = [:]
        for relationship in context.graph.relationships where relationship.kind == .printerSettings {
            guard let source = relationship.source,
                let verdict = MetadataDeletion.verdict(for: relationship, in: context)
            else { continue }
            if case .targetMissing(let part) = verdict {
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
            case .targetHasRelationships(let part): kept[part] = .targetHasRelationships
            case .targetMissing: break
            case .deletable(let part, _) where !DeletedPartCheck.isPrinterSettings(part, context):
                kept[part] = .notPrinterSettings
            case .deletable(let part, let relationship):
                perSheet[source, default: []].append(Candidate(part: part, relationship: relationship))
            }
        }

        var collector = MetadataDeletion.Collector()
        let refused = declined.contains(.printerSettingsReset)
        for sheet in perSheet.keys.sorted() {
            try Task.checkCancellation()
            let candidates = perSheet[sheet] ?? []
            guard let references = try scan(sheet, ids: Set(candidates.map(\.relationship.id)), package, context) else {
                for candidate in candidates { kept[candidate.part] = .unreadableSheet }
                continue
            }
            var cut: [String] = []
            var matches = 0
            for candidate in candidates {
                let id = candidate.relationship.id
                if references.usedElsewhere.contains(id) {
                    kept[candidate.part] = .referencedOutsidePageSetup
                } else if refused {
                    kept[candidate.part] = .declined
                } else if !collector.parts.contains(candidate.part) {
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

    /// nil if the sheet cannot be read (damaged: the book is blocked anyway by `crcMismatchInSource`).
    private static func scan(
        _ sheet: PartName, ids: Set<String>, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> PrinterSettingsReferences? {
        let handler = PrinterSettingsReferences(wanted: ids)
        do {
            let stream = try package.stream(sheet)
            _ = try readXML(
                stream, vocabulary: PrinterSettingsReferences.vocabulary, limits: context.limits, handler: handler)
            return handler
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
            .targetHasRelationships(let part):
            part
        }
    }
}
