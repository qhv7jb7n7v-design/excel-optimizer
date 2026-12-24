// Selection → one action per part (design 2.2 §2.2, ADR-0010 §3–4). Every check fails closed.
//
// Merge table: `delete` absorbs `recompressIfSmaller`; `edit` absorbs `recompressIfSmaller` (an edited part is
// always re-deflated, ADR-0002); `edit` + `edit` are joined. `delete` + `edit`, a part deleted twice, a repeated
// selector and selectors that can match the same element are conflicts: an optimizer error, not the user's.
// Sheets (ADR-0012 §3): `editSheet` + `editSheet` unite their fields, `edit` goes into `elements`, `delete`
// absorbs `editSheet`; two different bases or one field from two opportunities are conflicts.
// The book (ADR-0013): `BookResolver` turns the names and links selected into contributions like any other.
// `editFormulas` + `editFormulas` join their cuts, `edit` goes into `elements`, `recompressIfSmaller` is absorbed.
// `delete` absorbs new numbers, as it absorbs a sheet edit, but not a cut of names or links.
// The styles (ADR-0014): `StyleResolver` turns the selection into one `editStyles`, which absorbs `recompressIfSmaller`
// and joins nothing else.
// The order of edits inside a sheet is the order of its bytes, so the result does not depend on order; the plan
// is canonical (contributions by opportunity id, edits by selector, blocks by number) whatever order the
// opportunities came in.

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
    /// A sheet edit without the basis its `cells` or `lines` need, with `elements` of its own (the Planner
    /// fills them) or with one format block twice.
    case malformedSheetEdit
    case mediumWithoutConfirmation  // MEDIUM only with the user's confirmation (НФТ-5)
    case plannerOnly  // `editFormulas`, `editStyles` and the numbers of a sheet edit are not for a module to give
    case malformedBookBasis  // indices out of order or range, a count below 1, a part that cannot be edited
    case malformedStyleBasis  // a number out of range, a count that does not add up, a used style called unused
}

public enum SpliceFailure: String, Codable, Sendable, Hashable {
    case desync  // the tag lexer and SAX2 disagree
    case matchCount  // a selector matched other than `expectedMatches` times
    case overlappingRanges  // two cuts intersect
    case notUTF8  // only UTF-8 parts are edited (design 2.2 §2.2, item 4)
    case conformanceMismatch  // the part's root is not of the main part's variant
    case countsDiffer  // a sheet rule removed other than it expected (ADR-0012 §2)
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
    case basisDiffers  // two sheet edits of one part rely on different bases: a code error
    case sameSheetField  // two opportunities set the same field of a sheet edit
    case bookBasisDiffers  // two changes of the book rely on different bases: a code error
    case styleBasisDiffers  // the same for two changes of the styles
    case sheetAndFormulas  // one part edited in two ways that do not join, as a sheet and as styles: a code error
}

/// What one selected opportunity asked for on one part, kept for attribution (design 2.2 §6.2).
public struct Contribution: Codable, Sendable, Hashable {
    public let opportunity: OpportunityID
    public let action: PartAction
    /// Of the opportunity: `tidy` applies even where it takes no byte off (ADR-0012 §4).
    public let benefit: Benefit

    init(opportunity: OpportunityID, action: PartAction, benefit: Benefit = .size) {
        self.opportunity = opportunity
        self.action = action
        self.benefit = benefit
    }
}

/// The single resulting action on a part.
public struct PlannedChange: Codable, Sendable, Hashable {
    public let part: PartName
    /// `.edit` holds the joined edits in canonical order; `.editSheet` the united sheet edit.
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
    /// What became of the names and links; nil when neither is selected.
    public let book: BookOutcome?
    /// What became of the styles; nil when no operation on them is selected.
    public let styles: StyleOutcome?

    init(
        selected: [OpportunityID], changes: [PlannedChange], scope: WriteScope,
        requiredConfirmations: [WriteConfirmation], book: BookOutcome? = nil, styles: StyleOutcome? = nil
    ) {
        self.selected = selected
        self.changes = changes
        self.scope = scope
        self.requiredConfirmations = requiredConfirmations
        self.book = book
        self.styles = styles
    }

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
                let contribution = Contribution(
                    opportunity: opportunity.id, action: change.action, benefit: opportunity.benefit)
                groups[change.part.asciiLowercased, default: []].append((change.part, contribution))
            }
        }
        var outcome: BookOutcome?
        if let book = try Self.book(of: selected) {
            guard let resolver = BookResolver(book) else {
                throw .invalidOpportunity(book.owners.first ?? OpportunityID(rawValue: ""), .malformedBookBasis)
            }
            let resolution = resolver.resolve()
            outcome = resolution.outcome
            for change in resolution.changes {
                let contribution = Contribution(
                    opportunity: change.opportunity, action: change.action,
                    benefit: byID[change.opportunity]?.benefit ?? .size)
                groups[change.part.asciiLowercased, default: []].append((change.part, contribution))
            }
        }
        var styleOutcome: StyleOutcome?
        if let styles = try Self.styles(of: selected) {
            guard let resolver = StyleResolver(styles) else {
                throw .invalidOpportunity(styles.owners.first ?? OpportunityID(rawValue: ""), .malformedStyleBasis)
            }
            let resolution = resolver.resolve()
            styleOutcome = resolution.outcome
            for change in resolution.changes {
                let contribution = Contribution(
                    opportunity: change.opportunity, action: change.action,
                    benefit: byID[change.opportunity]?.benefit ?? .size)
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
            requiredConfirmations: confirmations.sorted(), book: outcome, styles: styleOutcome)
    }

    /// The gate before any byte is written (Execution step 1 repeats it).
    public func authorize(_ plan: ExecutionPlan, granted: Set<WriteConfirmation>) throws(PlanError) {
        if !policy.writeBlockers.isEmpty { throw .blocked(policy.writeBlockers) }
        let required = Set(plan.requiredConfirmations).union(policy.writeConfirmations)
        let missing = required.subtracting(granted)
        if !missing.isEmpty { throw .confirmationMissing(missing.sorted()) }
    }

    // MARK: - Merge

    /// The changes of the book of the selected, on one basis; nil when there are none. `selected` comes sorted by
    /// id, so the pair a conflict names does not depend on the order of the modules.
    static func book(of selected: [OptimizationOpportunity]) throws(PlanError) -> BookSelection? {
        var first: (basis: BookBasis, by: OpportunityID)?
        var names: [NameGroup: OpportunityID] = [:]
        var links: OpportunityID?
        for opportunity in selected {
            guard let book = opportunity.changeSet.book else { continue }
            let id = opportunity.id
            func conflict(_ other: OpportunityID, _ reason: ConflictReason) -> PlanError {
                .conflict(PlanConflict(part: book.basis.workbook, opportunities: [other, id], reason: reason))
            }
            if let first {
                if first.basis != book.basis { throw conflict(first.by, .bookBasisDiffers) }
            } else {
                first = (book.basis, id)
            }
            // two operations that ask for one cut
            switch book.part {
            case .names(let group):
                if let other = names[group] { throw conflict(other, .sameSelector) }
                names[group] = id
            case .links:
                if let links { throw conflict(links, .sameSelector) }
                links = id
            }
        }
        return first.map { BookSelection(basis: $0.basis, names: names, links: links) }
    }

    /// The changes of the styles of the selected, on one basis; nil when there are none. `selected` comes sorted by id.
    static func styles(of selected: [OptimizationOpportunity]) throws(PlanError) -> StyleSelection? {
        var first: (basis: StyleBasis, by: OpportunityID)?
        var owners: [StyleChangePart: OpportunityID] = [:]
        for opportunity in selected {
            guard let styles = opportunity.changeSet.styles else { continue }
            let id = opportunity.id
            func conflict(_ other: OpportunityID, _ reason: ConflictReason) -> PlanError {
                .conflict(PlanConflict(part: styles.basis.part, opportunities: [other, id], reason: reason))
            }
            if let first {
                if first.basis != styles.basis { throw conflict(first.by, .styleBasisDiffers) }
            } else {
                first = (styles.basis, id)
            }
            if let other = owners[styles.part] { throw conflict(other, .sameSelector) }
            owners[styles.part] = id
        }
        return first.map {
            StyleSelection(basis: $0.basis, unusedNames: owners[.unusedNames], equalNames: owners[.equalNames])
        }
    }

    /// The edits STYLE-003 and STYLE-002 ask of the styles, as one. The resolver gives them nothing in common; two that
    /// cut or renumber the same thing are a conflict.
    private static func unite(
        part: PartName, _ edits: [(edit: StyleSheetEdit, by: OpportunityID)]
    ) throws(PlanError) -> StyleSheetEdit? {
        guard let first = edits.first else { return nil }
        guard edits.count > 1 else { return first.edit }
        let conflict = PlanError.conflict(
            PlanConflict(part: part, opportunities: edits.map(\.by), reason: .sameSelector))
        func cut(_ cuts: [IndexedCut]) throws(PlanError) -> IndexedCut? {
            guard let total = cuts.first?.total else { return nil }
            let indices = cuts.flatMap(\.indices).sorted()
            guard cuts.allSatisfy({ $0.total == total }), Set(indices).count == indices.count else { throw conflict }
            return IndexedCut(total: total, indices: indices)
        }
        let lists = edits.compactMap(\.edit.sampleMoves)
        let moves = lists.flatMap(\.moves)
        guard Set(moves.map(\.old)).count == moves.count else { throw conflict }
        return StyleSheetEdit(
            names: try cut(edits.compactMap(\.edit.names)), samples: try cut(edits.compactMap(\.edit.samples)),
            sampleMoves: moves.isEmpty
                ? nil : NumberMoves(moves: moves, expected: lists.reduce(0) { $0 + $1.expected }))
    }

    static func merge(part: PartName, _ contributions: [Contribution]) throws(PlanError) -> PlannedChange {
        let sorted = contributions.sorted { $0.opportunity < $1.opportunity }
        let deleters = sorted.filter { $0.action == .delete }.map(\.opportunity)
        var edits: [(edit: XMLEdit, by: OpportunityID)] = []
        var sheets: [(sheet: SheetEdit, by: OpportunityID)] = []
        var formulas: [(edit: FormulaPartEdit, by: OpportunityID)] = []
        var styles: [(edit: StyleSheetEdit, by: OpportunityID)] = []
        for contribution in sorted {
            switch contribution.action {
            case .delete, .recompressIfSmaller: break
            case .edit(let list): edits += list.map { ($0, contribution.opportunity) }
            case .editSheet(let sheet):
                sheets.append((sheet, contribution.opportunity))
                edits += sheet.elements.map { ($0, contribution.opportunity) }
            case .editFormulas(let edit):
                formulas.append((edit, contribution.opportunity))
                edits += edit.elements.map { ($0, contribution.opportunity) }
            case .editStyles(let edit): styles.append((edit, contribution.opportunity))
            }
        }
        // checked even when the part is deleted: a disagreement is a code error either way
        let sheet = try unite(part: part, sheets)
        let formula = try unite(part: part, formulas)
        if sheet != nil, formula != nil {
            throw .conflict(
                PlanConflict(
                    part: part, opportunities: sheets.map(\.by) + formulas.map(\.by), reason: .sheetAndFormulas))
        }
        let styleEdit = try unite(part: part, styles)
        // `delete` absorbs a sheet edit (ADR-0012 §3) and new numbers, but not a cut by selector or by position
        let cutters = sorted.filter {
            switch $0.action {
            case .edit: true
            case .editFormulas(let edit): !edit.elements.isEmpty || edit.names != nil || edit.links != nil
            case .editStyles: true
            case .delete, .recompressIfSmaller, .editSheet: false
            }
        }.map(\.opportunity)
        if !deleters.isEmpty, !cutters.isEmpty {
            throw .conflict(PlanConflict(part: part, opportunities: deleters + cutters, reason: .deleteAndEdit))
        }
        if deleters.count > 1 {
            throw .conflict(PlanConflict(part: part, opportunities: deleters, reason: .deletedTwice))
        }

        let others = edits.map(\.by) + sheets.map(\.by) + formulas.map(\.by)
        if let style = styles.first, !others.isEmpty {
            throw .conflict(PlanConflict(part: part, opportunities: [style.by] + others, reason: .sheetAndFormulas))
        }

        let action: PartAction
        if !deleters.isEmpty {
            action = .delete
        } else if let styleEdit {
            action = .editStyles(styleEdit)
        } else if !edits.isEmpty || sheet != nil || formula != nil {
            try checkDisjoint(part: part, edits)
            let joined = edits.map(\.edit).sorted { $0.sortKey.lexicographicallyPrecedes($1.sortKey) }
            if let sheet {
                action = .editSheet(
                    SheetEdit(
                        elements: joined, basis: sheet.basis, cells: sheet.cells, lines: sheet.lines,
                        formats: sheet.formats, numbers: sheet.numbers))
            } else if let formula {
                action = .editFormulas(
                    FormulaPartEdit(
                        elements: joined, names: formula.names, links: formula.links, numbers: formula.numbers))
            } else {
                action = .edit(joined)
            }
        } else {
            action = .recompressIfSmaller
        }
        return PlannedChange(part: part, action: action, contributions: sorted)
    }

    /// The fields of every sheet edit of a part, without `elements`; nil when there is none. Each field comes
    /// from one opportunity at most, and every basis given is the same one.
    private static func unite(part: PartName, _ sheets: [(sheet: SheetEdit, by: OpportunityID)])
        throws(PlanError) -> SheetEdit?
    {
        guard !sheets.isEmpty else { return nil }
        func conflict(_ first: OpportunityID, _ second: OpportunityID, _ reason: ConflictReason) -> PlanError {
            .conflict(PlanConflict(part: part, opportunities: [first, second], reason: reason))
        }
        var basis: (value: SheetBasis, by: OpportunityID)?
        var cells: (value: CellTrim, by: OpportunityID)?
        var lines: (value: LineStyleTrim, by: OpportunityID)?
        var formats: (value: [FormatBlockEdit], by: OpportunityID)?
        var numbers: (value: LinkNumbers, by: OpportunityID)?
        for (sheet, id) in sheets {
            if let value = sheet.basis {
                if let basis, basis.value != value { throw conflict(basis.by, id, .basisDiffers) }
                basis = (value, id)
            }
            if let value = sheet.cells {
                if let cells { throw conflict(cells.by, id, .sameSheetField) }
                cells = (value, id)
            }
            if let value = sheet.lines {
                if let lines { throw conflict(lines.by, id, .sameSheetField) }
                lines = (value, id)
            }
            if !sheet.formats.isEmpty {
                if let formats { throw conflict(formats.by, id, .sameSheetField) }
                formats = (sheet.formats, id)
            }
            if let value = sheet.numbers {
                if let numbers { throw conflict(numbers.by, id, .sameSheetField) }
                numbers = (value, id)
            }
        }
        return SheetEdit(
            basis: basis?.value, cells: cells?.value, lines: lines?.value, formats: formats?.value ?? [],
            numbers: numbers?.value)
    }

    /// The cuts and numbers of every formula edit of a part, without `elements`; nil when there is none. The names
    /// come from up to four groups, no name twice; the links and the numbers from one opportunity.
    private static func unite(part: PartName, _ formulas: [(edit: FormulaPartEdit, by: OpportunityID)])
        throws(PlanError) -> FormulaPartEdit?
    {
        guard !formulas.isEmpty else { return nil }
        func conflict(_ first: OpportunityID, _ second: OpportunityID, _ reason: ConflictReason) -> PlanError {
            .conflict(PlanConflict(part: part, opportunities: [first, second], reason: reason))
        }
        var total: (value: Int, by: OpportunityID)?
        var names: [UInt32: OpportunityID] = [:]
        var links: (value: IndexedCut, by: OpportunityID)?
        var numbers: (value: LinkNumbers, by: OpportunityID)?
        for (edit, id) in formulas {
            if let cut = edit.names {
                if let total, total.value != cut.total { throw conflict(total.by, id, .bookBasisDiffers) }
                total = (cut.total, id)
                for index in cut.indices {
                    if let other = names.updateValue(id, forKey: index) { throw conflict(other, id, .sameSelector) }
                }
            }
            if let value = edit.links {
                if let links { throw conflict(links.by, id, .sameSelector) }
                links = (value, id)
            }
            if let value = edit.numbers {
                if let numbers { throw conflict(numbers.by, id, .sameSelector) }
                numbers = (value, id)
            }
        }
        return FormulaPartEdit(
            names: total.map { IndexedCut(total: $0.value, indices: Array(names.keys)) }, links: links?.value,
            numbers: numbers?.value)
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
            case .editFormulas, .editStyles:
                throw invalid(.plannerOnly)
            case .editSheet(let sheet):
                if sheet.numbers != nil { throw invalid(.plannerOnly) }
                if change.part.isPackageMetadata { throw invalid(.selectorOutsidePart) }
                if !sheet.elements.isEmpty { throw invalid(.malformedSheetEdit) }
                if sheet.cells == nil, sheet.lines == nil, sheet.formats.isEmpty { throw invalid(.emptyEdit) }
                if sheet.cells != nil || sheet.lines != nil, sheet.basis == nil {
                    throw invalid(.malformedSheetEdit)
                }
                if Set(sheet.formats.map(\.block)).count != sheet.formats.count { throw invalid(.malformedSheetEdit) }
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
