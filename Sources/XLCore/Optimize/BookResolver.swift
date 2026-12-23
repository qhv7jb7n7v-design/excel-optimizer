// The selection of NAME-001 and LINK-001 → changes of parts (ADR-0013, design 4.2 §3). Pure: the same basis and the
// same selection give the same changes, whatever order the modules or the clicks came in. Linear in the graph, and
// walked without recursion: a chain of names may be as long as the book has names.

/// What became of the names and links of the book in one plan: positions and counts only, never a text.
public struct BookOutcome: Codable, Sendable, Hashable {
    /// The selected groups, in the order of `NameGroup`.
    public let groups: [NameGroupOutcome]
    /// Who asked for the links; nil when they are not selected. Links that wait or are refused leave no other trace of it.
    public let linkOpportunity: OpportunityID?
    /// `definedName` positions cut, sorted.
    public let removedNames: [UInt32]
    /// Numbers of the links cut, as in the source; sorted.
    public let removedLinks: [UInt32]
    /// Links that stay now but would go if every unused name went. Empty when the links are not selected, and when
    /// their removal would be refused even then.
    public let waitingLinks: [UInt32]
    /// Why the selected links stay, all of them; nil when nothing stands in the way.
    public let linkRefusal: LinkRefusal?

    public init(
        groups: [NameGroupOutcome] = [], linkOpportunity: OpportunityID? = nil, removedNames: [UInt32] = [],
        removedLinks: [UInt32] = [],
        waitingLinks: [UInt32] = [], linkRefusal: LinkRefusal? = nil
    ) {
        self.groups = groups
        self.linkOpportunity = linkOpportunity
        self.removedNames = removedNames
        self.removedLinks = removedLinks
        self.waitingLinks = waitingLinks
        self.linkRefusal = linkRefusal
    }
}

public struct NameGroupOutcome: Codable, Sendable, Hashable {
    public let group: NameGroup
    public let removed: Int
    /// Selected, but a name that stays mentions them, directly or through others.
    public let held: Int

    public init(group: NameGroup, removed: Int, held: Int) {
        self.group = group
        self.removed = removed
        self.held = held
    }
}

public enum LinkRefusal: String, Codable, Sendable, Hashable {
    /// The number of a link that stays would change, and it stands where we do not edit.
    case linkNumberInUnknownPlace
}

struct BookResolver {
    /// One change and the opportunity it belongs to.
    struct Change: Equatable {
        let part: PartName
        let action: PartAction
        let opportunity: OpportunityID
    }

    struct Resolution: Equatable {
        let changes: [Change]
        let outcome: BookOutcome
    }

    private let selection: BookSelection
    private var basis: BookBasis { selection.basis }

    /// nil: the basis contradicts itself, an optimizer error.
    init?(_ selection: BookSelection) {
        guard Self.isConsistent(selection.basis) else { return nil }
        self.selection = selection
    }

    func resolve() -> Resolution {
        let staying = stayingCandidates()
        var changes: [Change] = []
        var groups: [NameGroupOutcome] = []
        var removedNames: [UInt32] = []
        for group in NameGroup.allCases {
            guard let id = selection.names[group] else { continue }
            var cut: [UInt32] = []
            var held = 0
            for (position, candidate) in basis.candidates.enumerated() where candidate.group == group {
                if staying[position] { held += 1 } else { cut.append(candidate.index) }
            }
            groups.append(NameGroupOutcome(group: group, removed: cut.count, held: held))
            guard !cut.isEmpty else { continue }
            removedNames += cut
            let edit = FormulaPartEdit(names: IndexedCut(total: basis.names, indices: cut))
            changes.append(Change(part: basis.workbook, action: .editFormulas(edit), opportunity: id))
        }
        removedNames.sort()

        guard let id = selection.links else {
            return Resolution(changes: changes, outcome: BookOutcome(groups: groups, removedNames: removedNames))
        }
        let held = linksHeldOutsideCandidates()
        var free = held.map { !$0 }
        for (position, candidate) in basis.candidates.enumerated() where staying[position] {
            // a renumbered `[N]` holds its link even if a module forgot to say so
            for number in candidate.holds { hold(number, in: &free) }
            for count in candidate.numbers { hold(count.number, in: &free) }
        }
        let refused = moves(removing: free) == nil
        let removed = refused ? [] : numbers(free)
        let possible = held.map { !$0 }
        let waiting =
            moves(removing: possible) == nil
            ? [] : numbers(possible).filter { refused || !free[Int($0) - 1] }
        if !removed.isEmpty, let moves = moves(removing: free) {
            changes += linkChanges(removed: removed, moves: moves).map {
                Change(part: $0.part, action: $0.action, opportunity: id)
            }
        }
        return Resolution(
            changes: changes,
            outcome: BookOutcome(
                groups: groups, linkOpportunity: id, removedNames: removedNames, removedLinks: removed,
                waitingLinks: waiting,
                linkRefusal: refused ? .linkNumberInUnknownPlace : nil))
    }

    // MARK: - Names

    /// By position in `candidates`: the names of the groups not selected and all they mention, through any chain.
    private func stayingCandidates() -> [Bool] {
        let candidates = basis.candidates
        var staying = candidates.map { selection.names[$0.group] == nil }
        var pending = staying.indices.filter { staying[$0] }
        while let position = pending.popLast() {
            for index in candidates[position].names {
                // a name that is no candidate stays anyway
                guard let mentioned = self.position(of: index), !staying[mentioned] else { continue }
                staying[mentioned] = true
                pending.append(mentioned)
            }
        }
        return staying
    }

    /// `candidates` are sorted by index.
    private func position(of index: UInt32) -> Int? {
        var low = 0
        var high = basis.candidates.count
        while low < high {
            let middle = (low + high) / 2
            if basis.candidates[middle].index < index { low = middle + 1 } else { high = middle }
        }
        return low < basis.candidates.count && basis.candidates[low].index == index ? low : nil
    }

    // MARK: - Links

    /// By position: what no selection of names can free.
    private func linksHeldOutsideCandidates() -> [Bool] {
        var free = basis.links.map { !$0.isHeld }
        for place in basis.places {
            for count in place.counts { hold(count.number, in: &free) }
        }
        // a part of two `externalReference` elements goes with neither
        var uses: [String: Int] = [:]
        for link in basis.links { uses[link.part.asciiLowercased, default: 0] += 1 }
        for (position, link) in basis.links.enumerated() where uses[link.part.asciiLowercased] != 1 {
            free[position] = false
        }
        return free.map { !$0 }
    }

    /// `[0]` is this very book, and a number past the last link leads nowhere: neither holds a link.
    private func hold(_ number: UInt32, in free: inout [Bool]) {
        guard number > 0, Int(number) <= free.count else { return }
        free[Int(number) - 1] = false
    }

    private func numbers(_ marked: [Bool]) -> [UInt32] {
        marked.indices.filter { marked[$0] }.map { UInt32($0 + 1) }
    }

    /// New number = old number − how many links go before it. nil: one that must not move would.
    private func moves(removing free: [Bool]) -> [LinkMove]? {
        var moves: [LinkMove] = []
        var gone: UInt32 = 0
        for (position, link) in basis.links.enumerated() {
            if free[position] {
                gone += 1
            } else if gone > 0 {
                guard link.isMovable else { return nil }
                let old = UInt32(position + 1)
                moves.append(LinkMove(old: old, new: old - gone))
            }
        }
        return moves
    }

    private func linkChanges(removed: [UInt32], moves: [LinkMove]) -> [PartChange] {
        let links = removed.map { basis.links[Int($0) - 1] }
        let moving = Set(moves.map(\.old))
        func count(_ counts: [LinkCount]) -> Int {
            counts.reduce(0) { moving.contains($1.number) ? $0 + $1.count : $0 }
        }
        // By the source, the names this plan cuts included: the count does not depend on the selection of others
        // (design 4.2 §5.2).
        let workbook = basis.workbook.asciiLowercased
        var inWorkbook = basis.candidates.reduce(0) { $0 + count($1.numbers) }
        var changes: [PartChange] = []
        for place in basis.places {
            let expected = count(place.counts)
            if place.part.asciiLowercased == workbook {
                inWorkbook += expected
                continue
            }
            guard expected > 0 else { continue }
            // every move, not only those counted here: a number nobody counted then fails the count
            let numbers = LinkNumbers(moves: moves, expected: expected)
            changes.append(
                PartChange(
                    part: place.part,
                    action: place.isSheet
                        ? .editSheet(SheetEdit(numbers: numbers)) : .editFormulas(FormulaPartEdit(numbers: numbers))))
        }
        let edit = FormulaPartEdit(
            links: IndexedCut(total: basis.links.count, indices: removed.map { $0 - 1 }),
            numbers: moves.isEmpty ? nil : LinkNumbers(moves: moves, expected: inWorkbook))
        changes.append(PartChange(part: basis.workbook, action: .editFormulas(edit)))
        changes.append(
            PartChange(
                part: basis.workbook.relationshipsPart,
                action: .edit(links.map { cut(.relationship(id: $0.relationship)) })))
        changes.append(
            PartChange(part: .contentTypes, action: .edit(links.map { cut(.contentTypeOverride(part: $0.part)) })))
        for link in links {
            changes.append(PartChange(part: link.part, action: .delete))
            if link.hasRelationships {
                changes.append(PartChange(part: link.part.relationshipsPart, action: .delete))
            }
        }
        return changes
    }

    private func cut(_ selector: ElementSelector) -> XMLEdit {
        XMLEdit(selector: selector, removal: .element, expectedMatches: 1)
    }

    // MARK: - The basis

    /// What the resolver relies on. A wrong index here would cut a name nobody chose.
    private static func isConsistent(_ basis: BookBasis) -> Bool {
        guard basis.names >= 0, !basis.workbook.isPackageMetadata, UInt32(exactly: basis.links.count) != nil else {
            return false
        }
        func isName(_ index: UInt32) -> Bool { Int(index) < basis.names }
        // so that no sum of them overflows
        var total = 0
        func add(_ counts: [LinkCount]) -> Bool {
            for count in counts {
                guard count.count > 0 else { return false }
                let (sum, overflow) = total.addingReportingOverflow(count.count)
                if overflow { return false }
                total = sum
            }
            return true
        }
        var last: UInt32?
        for candidate in basis.candidates {
            if let last, candidate.index <= last { return false }
            last = candidate.index
            guard isName(candidate.index), candidate.names.allSatisfy(isName), add(candidate.numbers) else {
                return false
            }
        }
        let workbook = basis.workbook.asciiLowercased
        var linkParts: Set<String> = []
        for link in basis.links {
            let key = link.part.asciiLowercased
            guard !link.relationship.isEmpty, !link.part.rawValue.isEmpty, !link.part.isPackageMetadata,
                key != workbook
            else { return false }
            linkParts.insert(key)
        }
        var places: Set<String> = []
        for place in basis.places {
            let key = place.part.asciiLowercased
            // a link part has no place of the list, and it cannot be both cut and edited
            guard !place.part.isPackageMetadata, !linkParts.contains(key), !(place.isSheet && key == workbook),
                places.insert(key).inserted, add(place.counts)
            else { return false }
        }
        return true
    }
}
