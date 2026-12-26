// META-001 — the thumbnail (techcard META-001 §2.1, §10: LOW).

extension RelationshipKind {
    /// `…/package/2006/relationships/metadata/thumbnail`; package-level relationships are the same in Strict.
    static let thumbnail = RelationshipKind(rawValue: "pkg:metadata/thumbnail")
}

enum ThumbnailProposal {
    /// Only the relationships of the package root count; thumbnails of parts are not looked at (§2.1, item 3).
    static func make(
        _ package: any ReadOnlyPackage, context: AnalysisContext, overrides: [String: Int], factory: FindingFactory
    ) async throws -> OptimizerOutput {
        var findings: [Finding] = []
        var collector = MetadataDeletion.Collector()
        var ids: [String] = []
        var judged: Set<PartName> = []
        for relationship in context.graph.relationships(from: nil) where relationship.kind == .thumbnail {
            try Task.checkCancellation()
            if let part = relationship.target.partName, !judged.insert(part).inserted { continue }
            guard let verdict = MetadataDeletion.verdict(for: relationship, in: context) else { continue }
            switch verdict {
            case .deletable(let part, _) where try !DeletedPartCheck.isThumbnail(part, package, context):
                findings.append(
                    factory.finding("notThumbnail", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            case .deletable(let part, let relationship):
                collector.delete(part, relationship: relationship, overrides: overrides, in: context)
                ids.append(relationship.id)
            case .targetMissing(let part):
                // also `WriteBlocker.brokenRelationship` (P-1 = A): the book is analysis-only
                findings.append(
                    factory.finding("targetMissing", .info, arguments: [.part(part)], subjects: [.part(part)]))
            case .sharedTarget(let part):
                findings.append(
                    factory.finding("sharedTarget", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            case .relationshipIdRepeated(let part):
                findings.append(
                    factory.finding(
                        "relationshipIdRepeated", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            case .targetHasRelationships(let part):
                findings.append(
                    factory.finding(
                        "targetHasRelationships", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            }
        }
        guard !collector.isEmpty else { return OptimizerOutput(findings: findings) }
        // a drawing whose relationship is gone, or leads out of the file to a picture of the same name
        if try await LostLinks.areThere(in: package, context: context) || isWantedOutside(collector.parts, context) {
            return OptimizerOutput(
                findings: findings
                    + collector.parts.map {
                        factory.finding("lostReference", .warning, arguments: [.part($0)], subjects: [.part($0)])
                    })
        }
        // what the write would refuse is not offered: it would take the other operations with it
        if let problem = try PackageEdits.problem(
            cuttingOverridesOf: collector.parts, overrides, package, context.limits)
        {
            return OptimizerOutput(findings: findings + [factory.partUnreadable(.contentTypes, problem)])
        }
        let rels = MetadataDeletion.relationshipsPart(of: nil, in: context)
        if let problem = try PackageEdits.problem(cutting: ids, from: rels, package, context.limits) {
            return OptimizerOutput(findings: findings + [factory.partUnreadable(rels, problem)])
        }
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: "META-001.thumbnail"), module: MetadataOptimizer.moduleID, risk: .low,
            // exact: the footprint of the parts from the index; the edited `.rels` and `[Content_Types].xml` shrink by tens of bytes
            heuristic: SizeEstimate(bytes: collector.footprint, confidence: Fixed1(rounding: 1)),
            changeSet: collector.changeSet())
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    private static func isWantedOutside(_ parts: [PartName], _ context: AnalysisContext) -> Bool {
        func file(_ path: String) -> Substring? { path.lowercased().split { $0 == "/" || $0 == "\\" }.last }
        let names = Set(parts.compactMap { file($0.rawValue) })
        return context.graph.relationships.contains { relationship in
            guard relationship.kind.rawValue == "image", case .external(let address) = relationship.target else {
                return false
            }
            return file(address).map(names.contains) ?? false
        }
    }
}
