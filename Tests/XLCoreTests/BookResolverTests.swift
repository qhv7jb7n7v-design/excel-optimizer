import Testing

@testable import XLCore

private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let workbookRels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
private let sheet1 = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let chart1 = PartName(rawValue: "/xl/charts/chart1.xml")
private let calcChain = PartName(rawValue: "/xl/calcChain.xml")

private let groupIDs: [NameGroup: OpportunityID] = [
    .broken: OpportunityID(rawValue: "NAME-001.broken"), .external: OpportunityID(rawValue: "NAME-001.external"),
    .ordinary: OpportunityID(rawValue: "NAME-001.ordinary"), .hidden: OpportunityID(rawValue: "NAME-001.hidden"),
]
private let linkID = OpportunityID(rawValue: "LINK-001")

private func linkPart(_ number: Int) -> PartName {
    PartName(rawValue: "/xl/externalLinks/externalLink\(number).xml")
}

private func link(_ number: Int, held: Bool = false, movable: Bool = true, rels: Bool = true) -> BookLink {
    BookLink(
        part: linkPart(number), relationship: "rId\(number + 10)", hasRelationships: rels, isHeld: held,
        isMovable: movable)
}

private func name(
    _ index: UInt32, _ group: NameGroup, names: [UInt32] = [], holds: [UInt32] = [], numbers: [LinkCount]? = nil
) -> NameCandidate {
    NameCandidate(
        index: index, group: group, names: names, holds: holds,
        numbers: numbers ?? holds.map { LinkCount(number: $0, count: 1) })
}

private func basis(
    names: Int = 10, _ candidates: [NameCandidate] = [], links: [BookLink] = [], places: [NumberedPart] = []
) -> BookBasis {
    BookBasis(workbook: workbook, names: names, candidates: candidates, links: links, places: places)
}

private func resolve(_ basis: BookBasis, _ groups: Set<NameGroup> = [], links: Bool = false) throws
    -> BookResolver.Resolution
{
    let selection = BookSelection(
        basis: basis, names: groupIDs.filter { groups.contains($0.key) }, links: links ? linkID : nil)
    return try #require(BookResolver(selection)).resolve()
}

private func action(_ part: PartName, by id: OpportunityID, in resolution: BookResolver.Resolution) -> PartAction? {
    resolution.changes.first { $0.part == part && $0.opportunity == id }?.action
}

/// Every set of groups.
private let allGroupSets: [Set<NameGroup>] = (0..<16).map { mask in
    Set(NameGroup.allCases.filter { mask & (1 << Int($0.rawValue)) != 0 })
}

private let policy = FormatPolicy(
    verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: [], writeConfirmations: [])

private func opportunities(_ basis: BookBasis) -> [OptimizationOpportunity] {
    func one(_ id: OpportunityID, _ part: BookChangePart) -> OptimizationOpportunity {
        OptimizationOpportunity(
            id: id, risk: .medium, confirmations: [.definedNameRemoval],
            changeSet: ChangeSet([], book: BookChange(basis: basis, part: part)))
    }
    return groupIDs.map { one($0.value, .names($0.key)) } + [one(linkID, .links)]
}

@Suite struct BookResolverNameTests {
    @Test func onlyTheSelectedGroupsAreCut() throws {
        let book = basis([name(1, .broken), name(4, .external), name(5, .broken), name(9, .hidden)])
        let result = try resolve(book, [.broken, .hidden])
        #expect(result.outcome.removedNames == [1, 5, 9])
        #expect(
            result.outcome.groups == [
                NameGroupOutcome(group: .broken, removed: 2, held: 0),
                NameGroupOutcome(group: .hidden, removed: 1, held: 0),
            ])
        #expect(
            result.changes == [
                BookResolver.Change(
                    part: workbook,
                    action: .editFormulas(FormulaPartEdit(names: IndexedCut(total: 10, indices: [1, 5]))),
                    opportunity: OpportunityID(rawValue: "NAME-001.broken")),
                BookResolver.Change(
                    part: workbook, action: .editFormulas(FormulaPartEdit(names: IndexedCut(total: 10, indices: [9]))),
                    opportunity: OpportunityID(rawValue: "NAME-001.hidden")),
            ])
    }

    /// 0 (stays) → 1 → 2: both stay though their group is selected; 3 goes; 7 is a live name.
    @Test func aNameThatStaysHoldsTheChainBelowIt() throws {
        let book = basis([
            name(0, .ordinary, names: [1, 7]), name(1, .broken, names: [2]), name(2, .broken),
            name(3, .broken, names: [1]),
        ])
        let result = try resolve(book, [.broken])
        #expect(result.outcome.removedNames == [3])
        #expect(result.outcome.groups == [NameGroupOutcome(group: .broken, removed: 1, held: 2)])
        #expect(try resolve(book, [.broken, .ordinary]).outcome.removedNames == [0, 1, 2, 3])
    }

    @Test func aGroupHeldWholeChangesNothing() throws {
        let result = try resolve(basis([name(0, .hidden, names: [1]), name(1, .broken)]), [.broken])
        #expect(result.changes.isEmpty)
        #expect(result.outcome.groups == [NameGroupOutcome(group: .broken, removed: 0, held: 1)])
    }

    /// Any stack of calls would end here; and what a circle mentions must not be walked twice.
    @Test func aCircleOf200000Names() throws {
        let count: UInt32 = 200_000
        func circle(first: NameGroup) -> BookBasis {
            basis(
                names: Int(count),
                (0..<count).map { name($0, $0 == 0 ? first : .broken, names: [($0 + 1) % count]) })
        }
        #expect(try resolve(circle(first: .broken), [.broken]).outcome.removedNames.count == Int(count))
        let held = try resolve(circle(first: .ordinary), [.broken])
        #expect(held.changes.isEmpty)
        #expect(held.outcome.groups == [NameGroupOutcome(group: .broken, removed: 0, held: Int(count) - 1)])
    }

    @Test func aNameThatMentionsAllOthers() throws {
        let count: UInt32 = 200_000
        let book = basis(
            names: Int(count),
            (0..<count).map { name($0, $0 == 0 ? .ordinary : .broken, names: $0 == 0 ? Array(0..<count) : [0]) })
        #expect(try resolve(book, [.broken]).outcome.removedNames.isEmpty)
        #expect(try resolve(book, [.ordinary]).outcome.removedNames.isEmpty)
        #expect(try resolve(book, [.broken, .ordinary]).outcome.removedNames.count == Int(count))
    }
}

@Suite struct BookResolverLinkTests {
    /// Links 1 and 3 go, 2 → 1 and 4 → 2.
    @Test func partsOfALinkRemoval() throws {
        let book = basis(
            [
                name(0, .external, holds: [1, 2]),
                name(3, .ordinary, holds: [4], numbers: [LinkCount(number: 4, count: 2)]),
            ],
            links: [link(1), link(2, held: true), link(3), link(4, held: true)],
            places: [
                NumberedPart(
                    part: sheet1, isSheet: true,
                    counts: [LinkCount(number: 2, count: 5), LinkCount(number: 4, count: 1)]),
                NumberedPart(part: chart1, isSheet: false, counts: [LinkCount(number: 4, count: 3)]),
                // the names in use
                NumberedPart(part: workbook, isSheet: false, counts: [LinkCount(number: 2, count: 7)]),
            ])
        let result = try resolve(book, [.external], links: true)
        #expect(result.outcome.removedLinks == [1, 3])
        #expect(result.outcome.linkRefusal == nil)
        let moves = [LinkMove(old: 2, new: 1), LinkMove(old: 4, new: 2)]
        func numbers(_ expected: Int) -> LinkNumbers { LinkNumbers(moves: moves, expected: expected) }
        // 7 in names in use, 1 in the name that goes, 2 in the one that stays: all of the source
        #expect(
            action(workbook, by: linkID, in: result)
                == .editFormulas(FormulaPartEdit(links: IndexedCut(total: 4, indices: [0, 2]), numbers: numbers(10))))
        #expect(action(sheet1, by: linkID, in: result) == .editSheet(SheetEdit(numbers: numbers(6))))
        #expect(action(chart1, by: linkID, in: result) == .editFormulas(FormulaPartEdit(numbers: numbers(3))))
        func cut(_ selector: ElementSelector) -> XMLEdit {
            XMLEdit(selector: selector, removal: .element, expectedMatches: 1)
        }
        #expect(
            action(workbookRels, by: linkID, in: result)
                == .edit([cut(.relationship(id: "rId11")), cut(.relationship(id: "rId13"))]))
        #expect(
            action(.contentTypes, by: linkID, in: result)
                == .edit([
                    cut(.contentTypeOverride(part: linkPart(1))), cut(.contentTypeOverride(part: linkPart(3))),
                ]))
        let deleted = result.changes.filter { $0.action == .delete }.map(\.part)
        #expect(Set(deleted) == Set([1, 3].flatMap { [linkPart($0), linkPart($0).relationshipsPart] }))
        #expect(result.changes.filter { $0.opportunity == linkID }.count == 9)
    }

    @Test func theLastLinkMovesNothing() throws {
        let book = basis(
            links: [link(1, held: true, movable: false), link(2)],
            places: [NumberedPart(part: sheet1, isSheet: true, counts: [LinkCount(number: 1, count: 1)])])
        let result = try resolve(book, links: true)
        #expect(result.outcome.removedLinks == [2])
        #expect(
            action(workbook, by: linkID, in: result)
                == .editFormulas(FormulaPartEdit(links: IndexedCut(total: 2, indices: [1]))))
        #expect(action(sheet1, by: linkID, in: result) == nil)
    }

    /// `neg_ole_link_moves`: the names go all the same.
    @Test func aLinkThatCannotMoveKeepsThemAll() throws {
        let book = basis(
            [name(0, .external, holds: [1])],
            links: [link(1), link(2, held: true, movable: false), link(3)])
        let result = try resolve(book, [.external], links: true)
        #expect(result.outcome.removedLinks.isEmpty)
        #expect(result.outcome.linkRefusal == .linkNumberInUnknownPlace)
        #expect(result.outcome.removedNames == [0])
        #expect(result.changes.map(\.opportunity) == [OpportunityID(rawValue: "NAME-001.external")])
        // while the name holds the first link nothing has to move
        let partly = try resolve(book, links: true)
        #expect(partly.outcome.removedLinks == [3])
        #expect(partly.outcome.waitingLinks.isEmpty)
    }

    @Test func linksWaitForTheNamesThatHoldThem() throws {
        let book = basis(
            [name(0, .hidden, names: [1]), name(1, .external, holds: [2])],
            links: [link(1), link(2), link(3, held: true)])
        #expect(try resolve(book, links: true).outcome.waitingLinks == [2])
        let held = try resolve(book, [.external], links: true).outcome
        #expect(held.waitingLinks == [2])
        #expect(held.removedLinks == [1])
        #expect(try resolve(book, [.external, .hidden], links: true).outcome.waitingLinks.isEmpty)
        #expect(try resolve(book, [.external]).outcome.waitingLinks.isEmpty)
        #expect(try resolve(book, [.external]).outcome.linkOpportunity == nil)
    }

    /// `"[2]"` and `Tab1[2]` hold a link and are not counted; `[0]` and a number past the last link hold none.
    @Test func whatHoldsALink() throws {
        let links = [link(1), link(2)]
        let text = basis([name(0, .ordinary, holds: [2], numbers: [])], links: links)
        #expect(try resolve(text, links: true).outcome.removedLinks == [1])
        let nowhere = basis([name(0, .ordinary, holds: [0, 3])], links: links)
        #expect(try resolve(nowhere, links: true).outcome.removedLinks == [1, 2])
        // a module that forgot `holds` or `isHeld` loses no link
        let forgotten = basis([name(0, .ordinary, numbers: [LinkCount(number: 1, count: 1)])], links: links)
        #expect(try resolve(forgotten, links: true).outcome.removedLinks == [2])
        let counted = basis(
            links: links, places: [NumberedPart(part: sheet1, isSheet: true, counts: [LinkCount(number: 1, count: 1)])])
        #expect(try resolve(counted, links: true).outcome.removedLinks == [2])
        // `neg_shared_part`, whatever the letters of the name
        let upper = BookLink(
            part: PartName(rawValue: "/XL/externalLinks/externalLink1.xml"), relationship: "rId9",
            hasRelationships: true, isHeld: false,
            isMovable: true)
        #expect(try resolve(basis(links: [link(1), upper, link(3)]), links: true).outcome.removedLinks == [3])
    }

    /// The writer refuses a plan that deletes a part the package lacks.
    @Test func aLinkWithoutRelationshipsGoesWithoutThem() throws {
        let result = try resolve(basis(links: [link(1, rels: false), link(2)]), links: true)
        #expect(result.outcome.removedLinks == [1, 2])
        let deleted = result.changes.filter { $0.action == .delete }.map(\.part)
        #expect(deleted == [linkPart(1), linkPart(2), linkPart(2).relationshipsPart])
    }

    @Test func noFreeLinkNoChange() throws {
        let result = try resolve(basis(links: [link(1, held: true)]), links: true)
        #expect(result.changes.isEmpty)
        #expect(result.outcome == BookOutcome(linkOpportunity: linkID))
    }
}

/// The same answer found by definition: nothing that stays may mention what goes, and nothing more stays.
@Suite struct BookResolverModelTests {
    @Test(arguments: 0..<200 as Range<UInt64>)
    func everySetOfGroupsAgainstTheDefinition(seed: UInt64) throws {
        var random = SplitMix(state: seed)
        let names = UInt32(12)
        let linkCount = UInt32(6)
        let candidates = (0..<names).filter { _ in random.next(3) > 0 }.map { index in
            name(
                index, NameGroup.allCases[random.next(4)],
                names: (0..<random.next(3)).map { _ in UInt32(random.next(Int(names))) },
                holds: (0..<random.next(2)).map { _ in UInt32(random.next(Int(linkCount) + 2)) })
        }
        let links = (1...Int(linkCount)).map { number in
            let held = random.next(4) == 0
            return link(number, held: held, movable: !held || random.next(4) > 0)
        }
        let book = basis(names: Int(names), candidates, links: links)

        for groups in allGroupSets {
            let result = try resolve(book, groups, links: true)
            var staying = Set(candidates.filter { !groups.contains($0.group) }.map(\.index))
            while true {
                let more = candidates.filter { staying.contains($0.index) }.flatMap(\.names)
                    .filter { index in candidates.contains { $0.index == index } }
                if staying.isSuperset(of: more) { break }
                staying.formUnion(more)
            }
            #expect(result.outcome.removedNames == candidates.map(\.index).filter { !staying.contains($0) })
            #expect(result.outcome.groups.reduce(0) { $0 + $1.removed } == result.outcome.removedNames.count)

            let holding = Set(candidates.filter { staying.contains($0.index) }.flatMap(\.holds))
            let free = (1...linkCount).filter { !links[Int($0) - 1].isHeld && !holding.contains($0) }
            let kept = (1...linkCount).filter { !free.contains($0) }
            let moved = kept.enumerated().filter { UInt32($0.offset + 1) != $0.element }
            if moved.contains(where: { !links[Int($0.element) - 1].isMovable }) {
                #expect(result.outcome.linkRefusal == .linkNumberInUnknownPlace)
                #expect(result.outcome.removedLinks.isEmpty)
                #expect(!result.changes.contains { $0.opportunity == linkID })
            } else {
                #expect(result.outcome.linkRefusal == nil)
                #expect(result.outcome.removedLinks == free)
                guard !free.isEmpty else { continue }
                guard case .editFormulas(let edit)? = action(workbook, by: linkID, in: result) else {
                    Issue.record("no edit of the workbook")
                    continue
                }
                // the position in the shorter list is the new number
                #expect(
                    edit.numbers?.moves ?? [] == moved.map { LinkMove(old: $0.element, new: UInt32($0.offset + 1)) })
            }
        }
    }
}

private struct SplitMix {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(bound))
    }
}

@Suite struct BookPlanTests {
    private let book = basis(
        [
            name(0, .broken, names: [1]), name(1, .external, holds: [1]), name(2, .ordinary, names: [3]),
            name(3, .hidden, holds: [3]),
        ],
        links: [link(1), link(2, held: true), link(3), link(4, held: true)],
        places: [NumberedPart(part: sheet1, isSheet: true, counts: [LinkCount(number: 4, count: 1)])])

    @Test func theOrderOfModulesAndOfTheSelectionDoesNotMatter() throws {
        let all = opportunities(book).sorted { $0.id < $1.id }
        for groups in allGroupSets {
            for links in [false, true] {
                let chosen = groups.compactMap { groupIDs[$0] } + (links ? [linkID] : [])
                let plan = try Planner(policy: policy, opportunities: all).plan(selection: Set(chosen))
                for shift in 1..<all.count {
                    let order = Array(all[shift...] + all[..<shift])
                    for turned in [order, order.reversed()] {
                        let other = try Planner(policy: policy, opportunities: turned)
                            .plan(selection: Set(chosen.reversed()))
                        #expect(other == plan)
                    }
                }
                #expect((plan.book == nil) == chosen.isEmpty)
            }
        }
    }

    /// The contributions of an operation that edits formulas carry its full scope to the gate before the write.
    @Test func theGateSeesTheFullScope() throws {
        let plan = try Planner(policy: policy, opportunities: opportunities(book))
            .plan(selection: Set(groupIDs.values).union([linkID]))
        for id in plan.selected {
            let own = plan.changes.flatMap { change in
                change.contributions.filter { $0.opportunity == id }
                    .map { PartChange(part: change.part, action: $0.action) }
            }
            #expect(ChangeSet.scope(of: own) == .full)
        }
        let narrow = FormatPolicy(
            verdict: .spreadsheet, canAnalyze: true, writeScope: .packageOnly, writeBlockers: [],
            writeConfirmations: [])
        #expect(throws: ExecutionError.self) {
            try Executor.gate(plan, policy: narrow, granted: [.definedNameRemoval])
        }
        try Executor.gate(plan, policy: policy, granted: [.definedNameRemoval])
    }

    @Test func theBookJoinsOtherOperations() throws {
        let pack = OptimizationOpportunity(
            id: OpportunityID(rawValue: "PKG-001"), risk: .low,
            changeSet: ChangeSet(
                [workbook, sheet1, linkPart(1), .contentTypes].map {
                    PartChange(part: $0, action: .recompressIfSmaller)
                }))
        let chain = XMLEdit(selector: .contentTypeOverride(part: calcChain), removal: .element, expectedMatches: 1)
        let drop = OptimizationOpportunity(
            id: OpportunityID(rawValue: "PKG-003"), risk: .low,
            changeSet: ChangeSet([PartChange(part: .contentTypes, action: .edit([chain]))]))
        let plan = try Planner(policy: policy, opportunities: opportunities(book) + [pack, drop])
            .plan(selection: Set(groupIDs.values).union([linkID, pack.id, drop.id]))
        func action(_ part: PartName) -> PartAction? { plan.changes.first { $0.part == part }?.action }
        let moves = [LinkMove(old: 2, new: 1), LinkMove(old: 4, new: 2)]
        #expect(
            action(workbook)
                == .editFormulas(
                    FormulaPartEdit(
                        names: IndexedCut(total: 10, indices: [0, 1, 2, 3]),
                        links: IndexedCut(total: 4, indices: [0, 2]), numbers: LinkNumbers(moves: moves, expected: 0))))
        #expect(action(sheet1) == .editSheet(SheetEdit(numbers: LinkNumbers(moves: moves, expected: 1))))
        #expect(action(linkPart(1)) == .delete)
        guard case .edit(let edits)? = action(.contentTypes) else {
            Issue.record("the content types are not edited")
            return
        }
        #expect(edits.count == 3)
        let packed = try #require(plan.changes.first { $0.part == workbook })
        #expect(packed.recompressionRequested)
    }

    @Test func howFormulaEditsMeetOtherActions() throws {
        let numbers = PartAction.editFormulas(
            FormulaPartEdit(numbers: LinkNumbers(moves: [LinkMove(old: 2, new: 1)], expected: 1)))
        let names = PartAction.editFormulas(FormulaPartEdit(names: IndexedCut(total: 3, indices: [1])))
        let a = OpportunityID(rawValue: "A")
        let b = OpportunityID(rawValue: "B")
        func merge(_ first: PartAction, _ second: PartAction) throws -> PartAction {
            try Planner.merge(
                part: chart1,
                [Contribution(opportunity: a, action: first), Contribution(opportunity: b, action: second)]
            ).action
        }
        func conflict(_ reason: ConflictReason) -> PlanError {
            .conflict(PlanConflict(part: chart1, opportunities: [a, b], reason: reason))
        }
        #expect(try merge(numbers, .recompressIfSmaller) == numbers)
        // a part that goes needs no new numbers
        #expect(try merge(.delete, numbers) == .delete)
        #expect(throws: conflict(.deleteAndEdit)) { try merge(.delete, names) }
        #expect(throws: conflict(.sameSelector)) { try merge(names, names) }
        #expect(throws: conflict(.sameSelector)) { try merge(numbers, numbers) }
        #expect(throws: conflict(.sheetAndFormulas)) { try merge(.editSheet(SheetEdit()), numbers) }
        #expect(throws: conflict(.bookBasisDiffers)) {
            try merge(names, .editFormulas(FormulaPartEdit(names: IndexedCut(total: 4, indices: [2]))))
        }
        let page = XMLEdit(selector: .pageSetup(relationshipIds: ["rId1"]), removal: .element, expectedMatches: 1)
        guard case .editFormulas(let joined) = try merge(numbers, .edit([page])) else {
            Issue.record("not an edit of formulas")
            return
        }
        #expect(joined.elements == [page])
        #expect(joined.numbers?.expected == 1)
    }

    @Test func aBasisThatContradictsItselfIsRefused() throws {
        let one = [LinkCount(number: 1, count: 1)]
        let bad = [
            basis([name(1, .broken), name(1, .hidden)]),
            basis([name(2, .broken), name(1, .broken)]),
            basis([name(10, .broken)]),
            basis([name(1, .broken, names: [10])]),
            basis([name(1, .broken, numbers: [LinkCount(number: 1, count: 0)])]),
            basis([
                name(1, .broken, numbers: [LinkCount(number: 1, count: .max), LinkCount(number: 2, count: 1)])
            ]),
            basis(links: [
                BookLink(
                    part: .contentTypes, relationship: "rId1", hasRelationships: true, isHeld: false, isMovable: true)
            ]),
            basis(links: [
                BookLink(part: workbook, relationship: "rId1", hasRelationships: true, isHeld: false, isMovable: true)
            ]),
            basis(links: [
                BookLink(part: linkPart(1), relationship: "", hasRelationships: true, isHeld: false, isMovable: true)
            ]),
            basis(places: [NumberedPart(part: workbook, isSheet: true, counts: one)]),
            basis(places: [NumberedPart(part: workbookRels, isSheet: false, counts: one)]),
            basis(links: [link(1)], places: [NumberedPart(part: linkPart(1), isSheet: false, counts: one)]),
            basis(places: [sheet1, sheet1].map { NumberedPart(part: $0, isSheet: true, counts: one) }),
        ]
        for book in bad {
            #expect(throws: PlanError.invalidOpportunity(linkID, .malformedBookBasis)) {
                try Planner(policy: policy, opportunities: opportunities(book)).plan(selection: [linkID])
            }
        }
    }
}
