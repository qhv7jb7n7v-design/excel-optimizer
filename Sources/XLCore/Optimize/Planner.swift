// Selection → one action per part (design 2.2 §2.2, ADR-0010 §3–4). Every check fails closed.
//
// Merge table: `delete` absorbs `recompressIfSmaller`; `edit` absorbs `recompressIfSmaller` (an edited part is
// always re-deflated, ADR-0002); `edit` + `edit` are joined. `delete` + `edit`, a part deleted twice, a repeated
// selector and selectors that can match the same element are conflicts: an optimizer error, not the user's.
// All edits of 0.2 cut disjoint ranges, so the result does not depend on order; the plan is canonical
// (contributions by opportunity id, edits by selector) whatever order the opportunities came in.

public enum PlanError: Error, Sendable, Hashable {
    /// `policy.writeBlockers`, in policy order: the workbook is analysis-only.
    case blocked([WriteBlocker])
    /// Sorted; selected opportunities' own confirmations ∪ `policy.writeConfirmations`, minus the granted ones.
    case confirmationMissing([WriteConfirmation])
    case unknownOpportunity(OpportunityID)
    /// Two opportunities with one id: an optimizer error.
    case duplicateOpportunity(OpportunityID)
    case invalidOpportunity(OpportunityID, InvalidOpportunityReason)
    /// HIGH is never applied automatically (НФТ-5); 0.2 offers none.
    case riskNotAllowed(OpportunityID)
    case scopeNotAllowed(OpportunityID, needed: WriteScope, allowed: WriteScope)
    case conflict(PlanConflict)
    /// Raised at dry-run and write time, when `XMLSplice` cannot apply the edits of a part exactly.
    case spliceFailed(part: PartName, SpliceFailure)
}

public enum InvalidOpportunityReason: String, Codable, Sendable, Hashable {
    case emptyChangeSet  // nothing to do: not an opportunity
    case duplicatePart  // two changes of one part in one change set (part names compare ASCII case-insensitively)
    case protectedPart  // deleting `[Content_Types].xml` or `/_rels/.rels`
    case emptyEdit  // `.edit([])`
    case nonPositiveMatches  // `expectedMatches` < 1
    case emptySelector  // empty relationship id or empty id list
    case selectorOutsidePart  // a relationship selector outside a `.rels` part, and so on
    /// Only `pageSetup` may lose an attribute: a `Relationship` or `Override` without one is invalid.
    case removalNotAllowed
    case mediumWithoutConfirmation  // MEDIUM only with the user's confirmation (НФТ-5)
}

public enum SpliceFailure: String, Codable, Sendable, Hashable {
    case desync  // the tag lexer and SAX2 disagree
    case matchCount  // a selector matched other than `expectedMatches` times
    case overlappingRanges  // two cuts intersect
    case notUTF8  // only UTF-8 parts are edited (design 2.2 §2.2, item 4)
    case conformanceMismatch  // the part's root is not of the main part's variant
}

public struct PlanConflict: Codable, Sendable, Hashable {
    public let part: PartName
    /// Sorted, distinct.
    public let opportunities: [OpportunityID]
    public let reason: ConflictReason

    public init(part: PartName, opportunities: [OpportunityID], reason: ConflictReason) {
        self.part = part
        self.opportunities = Array(Set(opportunities)).sorted()
        self.reason = reason
    }
}

public enum ConflictReason: String, Codable, Sendable, Hashable {
    case deleteAndEdit, deletedTwice, sameSelector, overlappingSelectors
}

/// What one selected opportunity asked for on one part, kept for attribution (design 2.2 §6.2).
public struct Contribution: Codable, Sendable, Hashable {
    public let opportunity: OpportunityID
    public let action: PartAction
}

/// The single resulting action on a part.
public struct PlannedChange: Codable, Sendable, Hashable {
    public let part: PartName
    /// `.edit` holds the joined edits in canonical order.
    public let action: PartAction
    /// Sorted by opportunity.
    public let contributions: [Contribution]

    /// Who deleted or edited the part (not PKG-001's `recompressIfSmaller`), sorted.
    public var changedBy: [OpportunityID] {
        contributions.filter { $0.action != .recompressIfSmaller }.map(\.opportunity)
    }

    /// Whether a selected opportunity asked to recompress the part (PKG-001), for attribution (Р-2).
    public var recompressionRequested: Bool {
        contributions.contains { $0.action == .recompressIfSmaller }
    }
}

public struct ExecutionPlan: Codable, Sendable, Hashable {
    /// Sorted.
    public let selected: [OpportunityID]
    /// One per part, sorted by part.
    public let changes: [PlannedChange]
    /// The widest scope among the selected.
    public let scope: WriteScope
    /// Sorted: own confirmations of the selected ∪ `policy.writeConfirmations` (`signedPackage` always, П-4).
    public let requiredConfirmations: [WriteConfirmation]

    public var isEmpty: Bool { changes.isEmpty }

    public func missingConfirmations(granted: Set<WriteConfirmation>) -> [WriteConfirmation] {
        requiredConfirmations.filter { !granted.contains($0) }
    }
}

public struct Planner: Sendable {
    public let policy: FormatPolicy
    /// Sorted by id.
    public let opportunities: [OptimizationOpportunity]
    private let byID: [OpportunityID: OptimizationOpportunity]

    /// Validates every opportunity up front: a malformed one is an optimizer error whether selected or not.
    public init(policy: FormatPolicy, opportunities: [OptimizationOpportunity]) throws(PlanError) {
        var byID: [OpportunityID: OptimizationOpportunity] = [:]
        for opportunity in opportunities {
            guard byID[opportunity.id] == nil else { throw .duplicateOpportunity(opportunity.id) }
            try Self.validate(opportunity)
            byID[opportunity.id] = opportunity
        }
        self.policy = policy
        self.byID = byID
        self.opportunities = opportunities.sorted { $0.id < $1.id }
    }

    /// LOW opportunities: what the "Optimize" button and `xlopt optimize` take by default (Р-5).
    public var defaultSelection: Set<OpportunityID> {
        Set(opportunities.filter(\.selectedByDefault).map(\.id))
    }

    /// Merges the selection; confirmations are checked separately by `authorize`, so that a dry-run of the
    /// whole plan can run before the user has confirmed anything.
    public func plan(selection: Set<OpportunityID>) throws(PlanError) -> ExecutionPlan {
        if !policy.writeBlockers.isEmpty { throw .blocked(policy.writeBlockers) }
        var selected: [OptimizationOpportunity] = []
        for id in selection.sorted() {
            guard let opportunity = byID[id] else { throw .unknownOpportunity(id) }
            guard opportunity.risk != .high else { throw .riskNotAllowed(id) }
            let needed = opportunity.changeSet.scope
            guard needed.rank <= policy.writeScope.rank else {
                throw .scopeNotAllowed(id, needed: needed, allowed: policy.writeScope)
            }
            selected.append(opportunity)
        }

        var groups: [String: [(part: PartName, contribution: Contribution)]] = [:]
        for opportunity in selected {
            for change in opportunity.changeSet.changes {
                let contribution = Contribution(opportunity: opportunity.id, action: change.action)
                groups[change.part.asciiLowercased, default: []].append((change.part, contribution))
            }
        }
        var changes: [PlannedChange] = []
        for key in groups.keys.sorted() {
            guard let group = groups[key], let part = group.map(\.part).min() else { continue }
            changes.append(try Self.merge(part: part, group.map(\.contribution)))
        }

        var confirmations = Set(policy.writeConfirmations)
        for opportunity in selected { confirmations.formUnion(opportunity.confirmations) }
        return ExecutionPlan(
            selected: selected.map(\.id),
            changes: changes.sorted { $0.part < $1.part },
            scope: selected.map(\.changeSet.scope).max { $0.rank < $1.rank } ?? .none,
            requiredConfirmations: confirmations.sorted())
    }

    /// The gate before any byte is written (Execution step 1 repeats it).
    public func authorize(_ plan: ExecutionPlan, granted: Set<WriteConfirmation>) throws(PlanError) {
        if !policy.writeBlockers.isEmpty { throw .blocked(policy.writeBlockers) }
        let required = Set(plan.requiredConfirmations).union(policy.writeConfirmations)
        let missing = required.subtracting(granted)
        if !missing.isEmpty { throw .confirmationMissing(missing.sorted()) }
    }

    // MARK: - Merge

    static func merge(part: PartName, _ contributions: [Contribution]) throws(PlanError) -> PlannedChange {
        let sorted = contributions.sorted { $0.opportunity < $1.opportunity }
        let deleters = sorted.filter { $0.action == .delete }.map(\.opportunity)
        var edits: [(edit: XMLEdit, by: OpportunityID)] = []
        for contribution in sorted {
            if case .edit(let list) = contribution.action { edits += list.map { ($0, contribution.opportunity) } }
        }
        if !deleters.isEmpty, !edits.isEmpty {
            throw .conflict(PlanConflict(part: part, opportunities: deleters + edits.map(\.by), reason: .deleteAndEdit))
        }
        if deleters.count > 1 {
            throw .conflict(PlanConflict(part: part, opportunities: deleters, reason: .deletedTwice))
        }

        let action: PartAction
        if !deleters.isEmpty {
            action = .delete
        } else if !edits.isEmpty {
            try checkDisjoint(part: part, edits)
            action = .edit(edits.map(\.edit).sorted { $0.sortKey.lexicographicallyPrecedes($1.sortKey) })
        } else {
            action = .recompressIfSmaller
        }
        return PlannedChange(part: part, action: action, contributions: sorted)
    }

    /// Two edits may not match one element: the cut ranges would intersect or repeat.
    private static func checkDisjoint(part: PartName, _ edits: [(edit: XMLEdit, by: OpportunityID)])
        throws(PlanError)
    {
        var owner: [String: (edit: XMLEdit, by: OpportunityID)] = [:]
        for entry in edits {
            for key in entry.edit.selector.elementKeys {
                guard let previous = owner[key] else {
                    owner[key] = entry
                    continue
                }
                let reason: ConflictReason =
                    previous.edit.selector.canonical == entry.edit.selector.canonical
                    ? .sameSelector : .overlappingSelectors
                throw .conflict(PlanConflict(part: part, opportunities: [previous.by, entry.by], reason: reason))
            }
        }
    }

    // MARK: - Validation

    static func validate(_ opportunity: OptimizationOpportunity) throws(PlanError) {
        let id = opportunity.id
        func invalid(_ reason: InvalidOpportunityReason) -> PlanError { .invalidOpportunity(id, reason) }

        if opportunity.changeSet.isEmpty { throw invalid(.emptyChangeSet) }
        if opportunity.risk == .medium, opportunity.confirmations.isEmpty { throw invalid(.mediumWithoutConfirmation) }
        var parts: Set<String> = []
        for change in opportunity.changeSet.changes {
            let key = change.part.asciiLowercased
            guard parts.insert(key).inserted else { throw invalid(.duplicatePart) }
            switch change.action {
            case .recompressIfSmaller: break
            case .delete:
                let protected = [PartName.contentTypes.asciiLowercased, PartName.rootRelationships.asciiLowercased]
                if protected.contains(key) { throw invalid(.protectedPart) }
            case .edit(let edits):
                if edits.isEmpty { throw invalid(.emptyEdit) }
                for edit in edits {
                    if edit.expectedMatches < 1 { throw invalid(.nonPositiveMatches) }
                    try validate(edit.selector, edit.removal, in: change.part, invalid)
                }
            }
        }
    }

    private static func validate(
        _ selector: ElementSelector, _ removal: Removal, in part: PartName,
        _ invalid: (InvalidOpportunityReason) -> PlanError
    ) throws(PlanError) {
        let isAttribute = if case .attribute = removal { true } else { false }
        switch selector {
        case .relationship(let id):
            if id.isEmpty { throw invalid(.emptySelector) }
            if part.relationshipsSource == nil { throw invalid(.selectorOutsidePart) }
            if isAttribute { throw invalid(.removalNotAllowed) }
        case .contentTypeOverride(let target):
            if target.rawValue.isEmpty { throw invalid(.emptySelector) }
            if part.asciiLowercased != PartName.contentTypes.asciiLowercased { throw invalid(.selectorOutsidePart) }
            if isAttribute { throw invalid(.removalNotAllowed) }
        case .pageSetup(let ids):
            if ids.isEmpty || ids.contains(where: \.isEmpty) { throw invalid(.emptySelector) }
            if part.isPackageMetadata { throw invalid(.selectorOutsidePart) }
        }
    }
}

extension WriteScope {
    /// none < packageOnly < full.
    var rank: Int {
        switch self {
        case .none: 0
        case .packageOnly: 1
        case .full: 2
        }
    }
}

extension ElementSelector {
    /// One key per element the selector can match; two selectors sharing a key can cut the same element.
    var elementKeys: [String] {
        switch self {
        case .relationship(let id): ["relationship\u{0}" + id]
        case .contentTypeOverride(let part): ["override\u{0}" + part.asciiLowercased]
        case .pageSetup(let ids): Set(ids).sorted().map { "pageSetup\u{0}" + $0 }
        }
    }

    /// Equal for selectors that match exactly the same elements.
    var canonical: [String] { elementKeys }
}

extension XMLEdit {
    /// The canonical order of edits within a part.
    var sortKey: [String] {
        let removal =
            switch removal {
            case .element: ""
            case .attribute(let name): (name.namespace?.token ?? "") + "\u{0}" + name.localName
            }
        return selector.elementKeys + ["\u{1}" + removal, String(expectedMatches)]
    }
}
