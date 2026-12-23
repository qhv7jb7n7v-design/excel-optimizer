// PKG-003 — deletion of the calculation chain (techcard PKG-003, design 2.2 §2.1, ADR-0010).
//
// Detection only. The ChangeSet names the part, the one `Relationship` of the main part and the `Override`
// (if there is one); the bytes are cut by `XMLSplice` at dry-run and at write time.

/// Offers to delete `xl/calcChain.xml` / `xl/calcChain.bin`, found by the relationship from the main part
/// (never by the path). LOW; MEDIUM with the `iterativeCalculation` confirmation when iterations are on or unknown.
public struct CalcChainOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "PKG-003")
    public var id: ModuleID { Self.moduleID }

    public init() {}

    private let factory = FindingFactory(module: CalcChainOptimizer.moduleID)

    private enum Verdict {
        case offered(part: PartName, relationship: Relationship)
        case rejected(Finding)
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        // blockers do not hide the findings: the Planner refuses the write, the report still says why
        guard context.policy.writeScope != .none,
            let mainPart = context.format.mainPart
        else { return OptimizerOutput() }

        var findings: [Finding] = []
        var candidates: [(part: PartName, relationship: Relationship)] = []
        var judged: Set<PartName> = []
        for relationship in context.graph.relationships(from: mainPart) where relationship.kind == .calcChain {
            try Task.checkCancellation()
            // thousands of relationships may lead to one part: its verdict is one for all of them
            if let part = relationship.target.partName, !judged.insert(part).inserted { continue }
            switch verdict(relationship, context) {
            case .offered(let part, _) where try !DeletedPartCheck.isCalcChain(part, package, context):
                findings.append(
                    factory.finding("notCalcChain", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            case .offered(let part, let relationship):
                candidates.append((part, relationship))
            case .rejected(let finding): findings.append(finding)
            }
        }
        guard !candidates.isEmpty else { return OptimizerOutput(findings: findings) }

        let ids = candidates.map(\.relationship.id)
        switch try RelationshipUses.contains(
            Set(ids), in: mainPart, binary: context.format.kind == .xlsb, package, context.limits)
        {
        case false?: break
        case true?:
            findings.append(
                factory.finding("relationshipUsed", .warning, arguments: [.part(mainPart)], subjects: [.part(mainPart)])
            )
            return OptimizerOutput(findings: findings)
        case nil:
            findings.append(factory.partUnreadable(mainPart, reason: .malformed))
            return OptimizerOutput(findings: findings)
        }

        let iterative = try CalcSettingsReader.read(
            package, mainPart: mainPart, binary: context.format.kind == .xlsb, limits: context.limits)
        let overrides = try ContentTypeOverrides.read(package, limits: context.limits)
        // `[Content_Types].xml` could not be read: an Override might stay without its part (L1 fails closed),
        // so the operation is not offered
        guard let overrides else {
            findings.append(factory.partUnreadable(.contentTypes, reason: .malformed))
            return OptimizerOutput(findings: findings)
        }

        let rels = mainPart.relationshipsPart
        let relationshipsPart = context.index.entry(for: rels)?.part ?? rels
        // what the write would refuse is not offered: it would take the other operations with it
        if let problem = try PackageEdits.problem(
            cuttingOverridesOf: candidates.map(\.part), overrides, package, context.limits)
        {
            findings.append(factory.partUnreadable(.contentTypes, problem))
            return OptimizerOutput(findings: findings)
        }
        if let problem = try PackageEdits.problem(
            cutting: ids, from: relationshipsPart, package, context.limits)
        {
            findings.append(factory.partUnreadable(relationshipsPart, problem))
            return OptimizerOutput(findings: findings)
        }
        var changes: [PartChange] = []
        var removals: [String] = []
        var overrideParts: [PartName] = []
        var bytes: Int64 = 0
        for (part, relationship) in candidates {
            changes.append(PartChange(part: part, action: .delete))
            removals.append(relationship.id)
            bytes += context.index.entry(for: part)?.footprint ?? 0
            if overrides[part.asciiLowercased] != nil { overrideParts.append(part) }
        }
        changes.append(
            PartChange(
                part: relationshipsPart,
                action: .edit(
                    removals.map {
                        XMLEdit(selector: .relationship(id: $0), removal: .element, expectedMatches: 1)
                    })))
        if !overrideParts.isEmpty {
            changes.append(
                PartChange(
                    part: .contentTypes,
                    action: .edit(
                        overrideParts.map {
                            XMLEdit(selector: .contentTypeOverride(part: $0), removal: .element, expectedMatches: 1)
                        })))
        }

        var risk = RiskLevel.low
        var confirmations: [WriteConfirmation] = []
        switch iterative {
        case .off: break
        case .on, .unknown:
            risk = .medium
            confirmations = [.iterativeCalculation]
            findings.append(
                factory.finding(iterative == .on ? "iterativeCalculation" : "calcSettingsUnknown", .warning))
        }
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: id.rawValue), module: id, risk: risk, confirmations: confirmations,
            // exact: the footprint of the part from the index; the two edited parts shrink by tens of bytes
            heuristic: SizeEstimate(bytes: bytes, confidence: Fixed1(rounding: 1)),
            changeSet: ChangeSet(changes))
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    /// PKG-003 §2.2–2.3: an internal relationship to a part nobody else uses and which has no relationships.
    private func verdict(_ relationship: Relationship, _ context: AnalysisContext) -> Verdict {
        let graph = context.graph
        switch relationship.target {
        case .external, .fragment:
            return .rejected(factory.finding("notAPart", .info, subjects: [subject(relationship)]))
        case .missingPart(let part):
            // also `WriteBlocker.brokenRelationship` (P-1 = A): the book is analysis-only
            return .rejected(factory.finding("targetMissing", .info, arguments: [.part(part)], subjects: [.part(part)]))
        case .part(let part):
            if graph.isSharedTarget(part) {
                return .rejected(
                    factory.finding("sharedTarget", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            }
            if context.index.entry(for: part.relationshipsPart) != nil {
                return .rejected(
                    factory.finding(
                        "targetHasRelationships", .warning, arguments: [.part(part)], subjects: [.part(part)]))
            }
            // the splice would match every element with this id, and one of them is not ours
            if graph.relationship(from: relationship.source, id: relationship.id) == nil {
                return .rejected(
                    factory.finding("relationshipIdRepeated", .warning, subjects: [subject(relationship)]))
            }
            return .offered(part: part, relationship: relationship)
        }
    }

    private func subject(_ relationship: Relationship) -> ObjectRef {
        relationship.source.map { .relationship(source: $0, id: relationship.id) } ?? .part(PartName.rootRelationships)
    }
}

extension RelationshipKind {
    /// Transitional and Strict types of the calculation chain give the same kind.
    static let calcChain = RelationshipKind(rawValue: "calcChain")
}
