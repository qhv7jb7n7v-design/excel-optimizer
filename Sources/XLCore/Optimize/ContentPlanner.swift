// The list of a module → what is written into each part (ADR-0015, design 7.1 §3 and §5). Every check fails closed and
// refuses the whole list: a repair is done completely or not at all.
//
// The core adds two things of its own. The saved result of a formula goes → `calcPr/@fullCalcOnLoad="1"`. A cell
// loses its formula → `calcChain` goes with its relationships and its declaration, or Excel does not open the copy.
//
// Only the structure is compared here. Whether the source has at the site what the edit says is seen by the cutter,
// and so are two edits that meet although one names a cell and the other a node.

import XLPackage

public struct PlannedContentEdit: Sendable, Hashable {
    public let site: ContentSite
    public let operation: ContentOperation
    /// Whose edit it is; nil: the core's own.
    public let fix: FixID?
}

/// All edits of one part. The part is in the source and stays in the copy.
public struct ContentPartPlan: Sendable, Hashable {
    /// Spelled as the entry of the source.
    public let part: PartName
    /// Never empty. Nodes in document order, a parent before its children; then cells by row and column. Edits of one
    /// node or cell keep the order of the proposal, so two elements inserted at one place come out in this order.
    ///
    /// What the planner guarantees:
    /// - every operation goes with its site, `reorder` holds each number from 0 once;
    /// - an element that is removed or gets a new text has no edit below it; beside a new text there are only
    ///   attributes, beside a removal or a new namespace nothing;
    /// - an element has at most one `reorder`, without an `insert`; its children may have edits of their own;
    /// - one edit for an attribute, one for a field of a cell, and none beside `CellField.content`.
    public let edits: [PlannedContentEdit]
}

public struct ContentPlan: Sendable, Hashable {
    /// In the order of the proposal.
    public let fixes: [FixID]
    /// Sorted by part.
    public let parts: [ContentPartPlan]
    /// Only parts of the calculation chain; sorted. Their relationships and declarations are cut by `parts`.
    public let removedParts: [PartName]
    /// The copy asks Excel to calculate the workbook when it opens it.
    public let asksToRecalculate: Bool
    /// The checkboxes, all of them needed.
    public let consents: [ContentConsent]
    /// A signature and the like; sorted.
    public let requiredConfirmations: [WriteConfirmation]
}

public struct ContentPlanner: Sendable {
    /// What a repair may write in spite of, when it takes the cause away (ADR-0015 §5).
    static let liftedBlocker = WriteBlocker.brokenRelationship

    private let policy: FormatPolicy
    private let context: AnalysisContext
    private let package: ZipPackage
    private let workbook: PartName

    /// Refuses a source that no list could be written for.
    public init(_ source: PreflightResult) throws(ContentError) {
        let blockers = source.policy.writeBlockers.filter { $0 != Self.liftedBlocker }
        guard blockers.isEmpty else { throw .execution(.blocked(blockers)) }
        guard source.policy.writeScope == .full, source.format.conformance != .strict,
            let context = source.context, let package = source.package as? ZipPackage,
            let workbook = source.format.mainPart
        else { throw .execution(.sourceNotWritable) }
        policy = source.policy
        self.context = context
        self.package = package
        self.workbook = workbook
    }

    /// Needs no checkbox yet: a list that cannot be written is known before the person ticks anything. Reads the
    /// source, writes nothing.
    public func plan(_ proposal: ContentProposal, mode: ContentMode) throws(ContentError) -> ContentPlan {
        guard proposal.leftovers.isEmpty else { throw .notRepairable(proposal.leftovers) }
        guard !proposal.fixes.isEmpty else { throw .nothingToFix }
        guard !proposal.hasTooManyEdits else { throw .tooManyEdits(proposal.editCount) }
        let consents = try proposal.consents()
        var byPart: [PartName: [PlannedContentEdit]] = [:]
        for fix in proposal.fixes {
            guard fix.kind.mode == mode else { throw .invalidFix(fix.id, .wrongMode) }
            guard !fix.edits.isEmpty else { throw .invalidFix(fix.id, .unfitOperation) }
            for edit in fix.edits {
                guard edit.isFit else { throw .invalidFix(fix.id, .unfitOperation) }
                // a new part is never made
                guard let part = context.index.entry(for: edit.part)?.part else {
                    throw .invalidFix(fix.id, .sourceDiffers)
                }
                // such a list of relationships is copied as it is, or the workbook is not written
                guard !context.graph.hollowRelationshipParts.contains(part) else {
                    throw .execution(.blocked([.unreadableRelationships]))
                }
                byPart[part, default: []]
                    .append(PlannedContentEdit(site: edit.site, operation: edit.operation, fix: fix.id))
            }
        }

        let asks = proposal.fixes.contains(where: \.recalculates)
        var own: [ContentEdit] = []
        if asks, let request = try recalculationRequest() { own.append(request) }
        let chain = try chainToRemove(byPart)
        for part in chain.parts {
            if let fix = byPart[part]?.first?.fix { throw .invalidFix(fix, .unfitOperation) }
        }
        own += chain.edits
        for edit in own {
            // the module may have asked for the very same
            let known = byPart[edit.part, default: []].contains {
                $0.site == edit.site && $0.operation == edit.operation
            }
            guard !known else { continue }
            byPart[edit.part, default: []]
                .append(PlannedContentEdit(site: edit.site, operation: edit.operation, fix: nil))
        }

        let recalculating = Set(proposal.fixes.filter(\.recalculates).map(\.id))
        var parts: [ContentPartPlan] = []
        for (part, edits) in byPart.sorted(by: { $0.key < $1.key }) {
            let sorted = Self.inOrder(edits)
            try Self.checkSites(sorted, recalculating: recalculating)
            parts.append(ContentPartPlan(part: part, edits: sorted))
        }
        try checkBrokenRelationships(byPart)
        return ContentPlan(
            fixes: proposal.fixes.map(\.id), parts: parts, removedParts: chain.parts, asksToRecalculate: asks,
            consents: consents, requiredConfirmations: policy.writeConfirmations.sorted())
    }

    /// The gate before any byte is written: every checkbox is ticked and every confirmation given.
    public static func authorize(
        _ plan: ContentPlan, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>
    ) throws(ContentError) {
        let open = plan.consents.map(\.kind).filter { !accepted.contains($0) }
        guard open.isEmpty else { throw .consentMissing(open) }
        let missing = plan.requiredConfirmations.filter { !granted.contains($0) }
        guard missing.isEmpty else { throw .confirmationMissing(missing) }
    }

    // MARK: - One place, one edit

    private static func inOrder(_ edits: [PlannedContentEdit]) -> [PlannedContentEdit] {
        edits.enumerated().sorted { lhs, rhs in
            switch (lhs.element.site, rhs.element.site) {
            case (.node, .cell): return true
            case (.cell, .node): return false
            case (.cell(let left, _), .cell(let right, _)):
                return left == right ? lhs.offset < rhs.offset : left < right
            case (.node(let left), .node(let right)):
                for (one, other) in zip(left, right) where one.index != other.index { return one.index < other.index }
                return left.count == right.count ? lhs.offset < rhs.offset : left.count < right.count
            }
        }.map(\.element)
    }

    /// `edits` in order, so all edits of one place stand together and those below an element come right after it.
    private static func checkSites(
        _ edits: [PlannedContentEdit], recalculating: Set<FixID>
    ) throws(ContentError) {
        var start = 0
        /// The last element that takes no edit below it.
        var closed: (path: [NodeStep], fix: FixID?)?
        while start < edits.count {
            var end = start + 1
            while end < edits.count, edits[end].site.isSamePlace(as: edits[start].site) { end += 1 }
            let group = edits[start..<end]
            start = end
            guard let first = group.first else { break }
            switch first.site {
            case .cell: try checkCell(group, recalculating: recalculating)
            case .node(let path):
                if let outer = closed, path.starts(with: outer.path, by: { $0.index == $1.index }) {
                    throw conflict(first.fix, outer.fix)
                }
                if try checkNode(group, path: path) { closed = (path, group.compactMap(\.fix).first) }
            }
        }
    }

    private static func checkCell(
        _ group: ArraySlice<PlannedContentEdit>, recalculating: Set<FixID>
    ) throws(ContentError) {
        var fields: Set<CellField> = []
        var previous: FixID?
        for edit in group {
            guard case .cell(_, let field) = edit.site else { continue }
            let isAlone = field == .content ? fields.isEmpty : !fields.contains(.content)
            guard isAlone, fields.insert(field).inserted else { throw conflict(edit.fix, previous) }
            previous = edit.fix ?? previous
        }
        let losesFormula = group.contains { $0.isRemoval(of: .formula) }
        // a formula without its result is calculated anew, and the checkbox has to say so
        for edit in group where edit.isRemoval(of: .value) && !losesFormula {
            guard let fix = edit.fix, !recalculating.contains(fix) else { continue }
            throw .invalidFix(fix, .lossNotShown)
        }
    }

    /// Whether the element is closed for edits below it.
    private static func checkNode(
        _ group: ArraySlice<PlannedContentEdit>, path: [NodeStep]
    ) throws(ContentError) -> Bool {
        var attributes: Set<XMLName> = []
        var hasInsert = false
        var hasReorder = false
        var hasText = false
        var isWhole = false  // removed, or in another namespace: nothing beside it
        var isRemoved = false
        var previous: FixID?
        for (offset, edit) in group.enumerated() {
            var fits = !isWhole
            if case .node(let other) = edit.site, other != path { fits = false }  // one element under two names
            switch edit.operation {
            case .setAttribute(let name, _): fits = fits && attributes.insert(name).inserted
            case .insert:
                fits = fits && !hasReorder && !hasText
                hasInsert = true
            case .reorder:
                fits = fits && !hasReorder && !hasInsert && !hasText
                hasReorder = true
            case .setText:
                fits = fits && !hasReorder && !hasInsert && !hasText
                hasText = true
            case .remove, .setNamespace:
                fits = fits && offset == 0
                isWhole = true
                isRemoved = edit.operation == .remove
            case .setFormula, .setInlineString: fits = false
            }
            guard fits else { throw conflict(edit.fix, previous) }
            previous = edit.fix ?? previous
        }
        return isRemoved || hasText
    }

    /// The core's own edits never meet each other, so one of the two is a fix.
    private static func conflict(_ fix: FixID?, _ other: FixID?) -> ContentError {
        guard let culprit = fix ?? other else { return .proposalFailed(nil) }
        return .invalidFix(culprit, .sameSite)
    }

    // MARK: - Recalculation

    private static let calculation = XMLName(.spreadsheetML, "calcPr")
    private static let fullCalculation = XMLName(nil, "fullCalcOnLoad")
    /// What follows `calcPr` in `CT_Workbook` (ECMA-376 Part 1, 18.2.27).
    private static let afterCalculation = [
        "oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes", "webPublishing",
        "fileRecoveryPr", "webPublishObjects", "extLst",
    ].map { XMLName(.spreadsheetML, $0) }

    /// nil: the workbook asks for it already.
    private func recalculationRequest() throws(ContentError) -> ContentEdit? {
        let children = try children(
            of: workbook, elements: [Self.calculation] + Self.afterCalculation, attributes: [Self.fullCalculation])
        let found = children.indices.filter { children[$0].name == Self.calculation }
        guard let index = found.first else {
            guard let element = SmallElement(Self.calculation, [.init(Self.fullCalculation, "1")]) else {
                throw .proposalFailed(workbook)
            }
            let place = children.firstIndex { $0.name.map(Self.afterCalculation.contains) ?? false }
            return ContentEdit(
                part: workbook, site: .node([]), operation: .insert(element, before: place ?? children.count))
        }
        guard found.count == 1 else { throw .proposalFailed(workbook) }
        if ["1", "true"].contains(children[index].values[Self.fullCalculation]) { return nil }
        return ContentEdit(
            part: workbook, site: .node([NodeStep(Self.calculation.localName, index)]),
            operation: .setAttribute(Self.fullCalculation, "1"))
    }

    // MARK: - The calculation chain

    private static let chainKind = RelationshipKind(rawValue: "calcChain")
    private static let chainType = "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml"

    /// Empty when no cell loses a formula or the workbook has no trace of a chain. Every part, relationship and
    /// declaration that speaks of a chain goes, also a relationship that leads nowhere.
    private func chainToRemove(
        _ byPart: [PartName: [PlannedContentEdit]]
    ) throws(ContentError) -> (parts: [PartName], edits: [ContentEdit]) {
        let relationships = context.graph.relationships.filter { $0.kind == Self.chainKind }
        var parts: Set<PartName> = []
        for part in context.index.parts
        where context.graph.contentTypes.contentType(of: part)?.lowercased() == Self.chainType { parts.insert(part) }
        for relationship in relationships {
            switch relationship.target {
            case .part(let part): parts.insert(part)
            case .missingPart: break
            case .external, .fragment: continue
            }
        }
        let declarations = try children(
            of: .contentTypes, elements: [Self.override], attributes: [Self.contentType]
        ).enumerated().filter {
            $0.element.name == Self.override && $0.element.values[Self.contentType]?.lowercased() == Self.chainType
        }.map(\.offset)
        guard !parts.isEmpty || !relationships.isEmpty || !declarations.isEmpty else { return ([], []) }
        guard try losesFormula(byPart) else { return ([], []) }

        if !parts.isEmpty {
            // the same closed list that L1 asks: what it does not let go must not be planned
            let witness = PartWitness(package, limits: context.limits)
            for part in parts.sorted() {
                let kind = RemovablePart.kind(
                    of: part, in: context.graph, package: package, witness: witness, limits: context.limits)
                guard kind == .calcChain else { throw .proposalFailed(part) }
            }
        }
        var edits = declarations.map {
            ContentEdit(
                part: context.index.spelling(of: .contentTypes), site: .node([NodeStep("Override", $0)]),
                operation: .remove)
        }
        for (source, own) in Dictionary(grouping: relationships, by: \.source) {
            let part = relationshipsPart(of: source)
            let found = try relationshipElements(of: part).filter { $0.kind == Self.chainKind }
            guard found.count == own.count else { throw .proposalFailed(part) }
            edits += found.map {
                ContentEdit(part: part, site: .node([NodeStep("Relationship", $0.index)]), operation: .remove)
            }
        }
        return (parts.sorted(), edits)
    }

    /// `remove` of a formula says it itself; for a whole cell or a node the sheet is read.
    private func losesFormula(_ byPart: [PartName: [PlannedContentEdit]]) throws(ContentError) -> Bool {
        if byPart.values.contains(where: { $0.contains { $0.isRemoval(of: .formula) } }) { return true }
        for (part, edits) in byPart.sorted(by: { $0.key < $1.key }) {
            let search = FormulaSearch(edits)
            guard !search.isEmpty else { continue }
            try read(part, vocabulary: FormulaSearch.vocabulary, handler: search)
            if search.isFound { return true }
        }
        return false
    }

    // MARK: - Relationships

    private static let relationship = XMLName(.packageRelationships, "Relationship")
    private static let id = XMLName(nil, "Id")
    private static let type = XMLName(nil, "Type")
    private static let target = XMLName(nil, "Target")
    private static let override = XMLName(.contentTypes, "Override")
    private static let contentType = XMLName(nil, "ContentType")

    /// The blocker is lifted only for a list that removes or redirects every broken relationship.
    private func checkBrokenRelationships(_ byPart: [PartName: [PlannedContentEdit]]) throws(ContentError) {
        for (source, broken) in Dictionary(grouping: context.graph.brokenRelationships, by: \.source) {
            let part = relationshipsPart(of: source)
            var mended: Set<Int> = []
            for edit in byPart[part, default: []] {
                guard case .node(let path) = edit.site, path.count == 1, let step = path.first else { continue }
                switch edit.operation {
                case .remove, .setAttribute(Self.target, .some): mended.insert(step.index)
                default: continue
                }
            }
            let ids = Set(broken.map { Array($0.id.utf8) })
            let elements = try relationshipElements(of: part).filter { ids.contains($0.id) }
            guard elements.count >= broken.count, elements.allSatisfy({ mended.contains($0.index) }) else {
                throw .execution(.blocked([Self.liftedBlocker]))
            }
        }
    }

    private func relationshipsPart(of source: PartName?) -> PartName {
        context.index.spelling(of: source?.relationshipsPart ?? .rootRelationships)
    }

    private func relationshipElements(
        of part: PartName
    ) throws(ContentError) -> [(index: Int, id: [UInt8], kind: RelationshipKind)] {
        try children(of: part, elements: [Self.relationship], attributes: [Self.id, Self.type])
            .enumerated().compactMap { index, child in
                guard child.name == Self.relationship else { return nil }
                let kind = RelationshipKind(typeURI: child.values[Self.type] ?? "")
                return (index, Array((child.values[Self.id] ?? "").utf8), kind)
            }
    }

    // MARK: - Reading

    private func children(
        of part: PartName, elements: [XMLName], attributes: [XMLName]
    ) throws(ContentError) -> [RootChildren.Child] {
        let handler = RootChildren(elements: elements, attributes: attributes)
        try read(part, vocabulary: handler.vocabulary, handler: handler)
        return handler.children
    }

    private func read(
        _ part: PartName, vocabulary: XMLVocabulary, handler: some XMLEventHandler
    ) throws(ContentError) {
        let isCancelled: Bool
        do throws(PartReadError) {
            let reader = XMLReader(vocabulary: vocabulary, limits: context.limits)
            isCancelled = try reader.parse(try package.stream(part), handler: handler).cancelled
        } catch {
            if case .io(let code) = error { throw .execution(.io(errno: code)) }
            throw .execution(.sourcePartUnreadable(part))
        }
        // half a part answers nothing
        guard !isCancelled else { throw .cancelled }
    }
}

// MARK: - Sites and operations

extension ContentEdit {
    /// The table at `ContentOperation`.
    fileprivate var isFit: Bool {
        switch (site, operation) {
        case (.cell(_, .formula), .setFormula(let text)), (.cell(_, .formula), .setText(let text)): !text.isEmpty
        case (.cell(_, .value), .setText), (.cell(_, .type), .setText), (.cell(_, .content), .setInlineString): true
        case (.cell, .remove): true
        case (.cell, _): false
        case (.node(let path), let operation):
            path.allSatisfy { $0.index >= 0 && !$0.name.isEmpty } && operation.fitsNode(isRoot: path.isEmpty)
        }
    }
}

extension ContentOperation {
    fileprivate func fitsNode(isRoot: Bool) -> Bool {
        switch self {
        case .setText: true
        case .setAttribute(let name, _): name.canBeWritten
        case .remove: !isRoot
        case .reorder(let order): !order.isEmpty && Set(order) == Set(order.indices)
        case .insert(let element, let index): index >= 0 && element.canBeWritten
        case .setNamespace(let uri): !uri.isEmpty
        case .setFormula, .setInlineString: false
        }
    }
}

extension SmallElement {
    fileprivate var canBeWritten: Bool {
        name.namespace != nil && name.canBeWritten && attributes.allSatisfy(\.name.canBeWritten)
            && children.allSatisfy(\.canBeWritten)
    }
}

extension XMLName {
    /// The number of an unknown namespace means nothing outside the parse it comes from.
    fileprivate var canBeWritten: Bool {
        if case .other = namespace { return false }
        return !localName.isEmpty
    }
}

extension ContentSite {
    fileprivate func isSamePlace(as other: ContentSite) -> Bool {
        switch (self, other) {
        case (.cell(let left, _), .cell(let right, _)): left == right
        case (.node(let left), .node(let right)): left.elementsEqual(right) { $0.index == $1.index }
        default: false
        }
    }
}

extension PlannedContentEdit {
    fileprivate func isRemoval(of field: CellField) -> Bool {
        guard case .cell(_, field) = site else { return false }
        return operation == .remove
    }
}

extension PackageIndex {
    fileprivate func spelling(of part: PartName) -> PartName { entry(for: part)?.part ?? part }
}

// MARK: - Handlers

/// The children of the root with the numbers `NodeStep` counts them by.
private final class RootChildren: XMLEventHandler {
    struct Child {
        /// nil: not among the names asked for.
        var name: XMLName?
        var values: [XMLName: String] = [:]
    }

    let vocabulary: XMLVocabulary
    private let elements, attributes: [XMLName]
    private(set) var children: [Child] = []

    init(elements: [XMLName], attributes: [XMLName]) {
        self.elements = elements
        self.attributes = attributes
        vocabulary = XMLVocabulary(elements + attributes)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.depth > 0 else { return .proceed }
        var child = Child()
        if let id = element.name {
            child.name = elements.first { vocabulary.id(of: $0) == id }
            for name in attributes {
                if let id = vocabulary.id(of: name), let value = element.attribute(id) { child.values[name] = value }
            }
        }
        children.append(child)
        return .skipChildren
    }
}

/// Whether a cell that is emptied, or something that a removed node holds, has a formula.
private final class FormulaSearch: XMLEventHandler {
    private static let row = XMLName(.spreadsheetML, "row")
    private static let cell = XMLName(.spreadsheetML, "c")
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let reference = XMLName(nil, "r")
    static let vocabulary = XMLVocabulary([row, cell, formula, reference])

    private let rowID = vocabulary.id(of: row)
    private let cellID = vocabulary.id(of: cell)
    private let formulaID = vocabulary.id(of: formula)
    private let referenceID = vocabulary.id(of: reference)

    private var cells: Set<CellAddress> = []
    private var nodes: Set<[Int]> = []
    private(set) var isFound = false

    /// The number of each open element among the children of its parent; the root has none.
    private var path: [Int] = []
    /// How many children each open element has had, the root first.
    private var counts: [Int] = []
    private var rowNumber = 0
    private var columnNumber = 0
    private var cellDepth: Int?

    init(_ edits: [PlannedContentEdit]) {
        for edit in edits {
            switch (edit.site, edit.operation) {
            case (.cell(let address, .content), _): cells.insert(address)
            // a new text takes the place of all children; the cells are nowhere but in `sheetData`
            case (.node(let path), .remove), (.node(let path), .setText):
                if path.isEmpty || path.first?.name == "sheetData" { nodes.insert(path.map(\.index)) }
            default: continue
            }
        }
    }

    var isEmpty: Bool { cells.isEmpty && nodes.isEmpty }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        path.removeSubrange(max(depth - 1, 0)...)
        counts.removeSubrange(depth...)
        if depth > 0 {
            path.append(counts[depth - 1])
            counts[depth - 1] += 1
        }
        counts.append(0)
        if let open = cellDepth, depth <= open { cellDepth = nil }
        guard let name = element.name else { return .proceed }
        if name == rowID {
            // a row or a cell without an address follows the one before it
            rowNumber = referenceID.flatMap { element.integer($0).value } ?? rowNumber + 1
            columnNumber = 0
        } else if name == cellID {
            let address = referenceID.flatMap { element.cellAddress($0).value }
            columnNumber = address?.column ?? columnNumber + 1
            rowNumber = address?.row ?? rowNumber
            cellDepth = depth
        } else if name == formulaID, let open = cellDepth, depth == open + 1, isLost() {
            isFound = true
            return .stop
        }
        return .proceed
    }

    /// Of the formula at `path`.
    private func isLost() -> Bool {
        if let address = CellAddress(row: rowNumber, column: columnNumber), cells.contains(address) { return true }
        return !nodes.isEmpty && path.indices.contains { nodes.contains(Array(path[...$0])) }
    }
}
