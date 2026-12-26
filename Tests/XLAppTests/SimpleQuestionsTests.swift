import Foundation
import Testing
import XLModules
import XLPackage
import XLReport

@testable import XLApp
@testable import XLCore

// What the simple view takes by itself and what it asks about (design 6.1, section 4): on proposals made by hand for
// the rules, on real sessions of the fixtures for the consent.

private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let workbook = PartName(rawValue: "/xl/workbook.xml")

private func operation(
    _ id: String, _ risk: RiskLevel = .medium, _ confirmations: [WriteConfirmation] = [], bytes: Int64? = 0,
    benefit: Benefit = .size, changes: ChangeSet = ChangeSet([PartChange(part: sheet, action: .recompressIfSmaller)])
) -> OptimizationOpportunity {
    OptimizationOpportunity(
        id: opportunityID(id), risk: risk, confirmations: confirmations,
        heuristic: bytes.map { SizeEstimate(bytes: $0, confidence: Fixed1(rounding: 0.5)) }, changeSet: changes,
        benefit: benefit)
}

private let pack = operation("PKG-001", .low, bytes: 900_000)

private func emptyCells(macros: Bool, bytes: Int64 = 300_000) -> OptimizationOpportunity {
    operation("RANGE-001", macros ? .medium : .low, macros ? [.usedRangeChange] : [], bytes: bytes)
}

private func futureFormat(macros: Bool = false, bytes: Int64 = 400_000) -> OptimizationOpportunity {
    operation(
        "RANGE-002", .medium, [.futureInputFormat] + (macros ? [.usedRangeChange] : []), bytes: bytes, benefit: .tidy)
}

/// `going` rules of conditional formatting go.
private func rules(_ going: Int, bytes: Int64 = 0) -> OptimizationOpportunity {
    let block = FormatBlockEdit(block: 0, rules: going + 1, groups: [FormatGroup(sqref: "A1", rules: [0])])
    return operation(
        "RANGE-003", .medium, [.conditionalFormatMerge], bytes: bytes, benefit: .tidy,
        changes: ChangeSet([PartChange(part: sheet, action: .editSheet(SheetEdit(formats: [block])))]))
}

private func printer(sheets: Int = 1, bytes: Int64 = 200_000) -> OptimizationOpportunity {
    let parts = (1...sheets).map { PartName(rawValue: "/xl/printerSettings/printerSettings\($0).bin") }
    return operation(
        "META-001.printerSettings", .medium, [.printerSettingsReset], bytes: bytes,
        changes: ChangeSet(parts.map { PartChange(part: $0, action: .delete) }))
}

private func styles(_ unused: Int, macros: Bool, bytes: Int64 = 0) -> OptimizationOpportunity {
    let basis = StyleBasis(
        part: PartName(rawValue: "/xl/styles.xml"), samples: unused + 1, formats: 1,
        formatsBySample: [1] + Array(repeating: 0, count: unused),
        names: (0...unused).map { StyleName(sample: UInt32($0), isUnused: $0 > 0) })
    return operation(
        "STYLE-003", macros ? .medium : .low, macros ? [.macrosMayUseStyleNames] : [], bytes: bytes,
        changes: ChangeSet([], styles: StyleChange(basis: basis, part: .unusedNames)))
}

/// `going` styles become one with another of the same look.
private func equalStyles(_ going: Int, bytes: Int64 = 0) -> OptimizationOpportunity {
    let twins = (0...going).map {
        StyleName(
            sample: UInt32($0 + 1), isUnused: false, twin: StyleTwin(look: 0, rank: UInt32($0), canGo: $0 > 0))
    }
    let basis = StyleBasis(
        part: PartName(rawValue: "/xl/styles.xml"), samples: going + 2, formats: going + 2,
        formatsBySample: Array(repeating: 1, count: going + 2),
        names: [StyleName(sample: 0, isUnused: false, isNormal: true)] + twins)
    return operation(
        "STYLE-002", .medium, [.namedStyleMerge], bytes: bytes, benefit: .tidy,
        changes: ChangeSet([], styles: StyleChange(basis: basis, part: .equalNames)))
}

private func name(
    _ index: UInt32, _ group: NameGroup, mentions: [UInt32] = [], links: [UInt32] = []
) -> NameCandidate {
    NameCandidate(
        index: index, group: group, names: mentions, holds: links,
        numbers: links.map { LinkCount(number: $0, count: 1) })
}

/// The operations NAME-001 and LINK-001 give for these names; `links`: how many the workbook has, all free.
private func names(
    _ candidates: [NameCandidate], links: Int = 0, bytes: Int64 = 50_000, linkBytes: Int64 = 150_000,
    used: Int = 0, places: [NumberedPart] = [], blocking: [UInt32] = []
) -> [OptimizationOpportunity] {
    let basis = BookBasis(
        workbook: workbook, names: candidates.count + used, candidates: candidates,
        links: (0..<links).map {
            BookLink(
                part: PartName(rawValue: "/xl/externalLinks/externalLink\($0 + 1).xml"), relationship: "rId\($0 + 1)",
                hasRelationships: true, isHeld: false, isMovable: true)
        }, places: places, blockingNames: blocking)
    let groups = NameGroup.allCases.filter { group in candidates.contains { $0.group == group } }
    return groups.map { group in
        operation(
            NameOptimizer.opportunityID(of: group).rawValue, .medium,
            [.definedNameRemoval] + (group == .ordinary || group == .hidden ? [.plainNameRemoval] : []), bytes: bytes,
            benefit: .tidy, changes: ChangeSet([], book: BookChange(basis: basis, part: .names(group))))
    }
        + (links == 0
            ? []
            : [
                operation(
                    "LINK-001", .medium, [.externalLinkRemoval], bytes: linkBytes,
                    changes: ChangeSet([], book: BookChange(basis: basis, part: .links)))
            ])
}

private func proposal(_ operations: [OptimizationOpportunity], signed: Bool = false) -> PlanProposal {
    PlanProposal(
        opportunities: operations.sorted { $0.id < $1.id }, findings: [], examples: [:], blockers: [],
        confirmations: signed ? [.signedPackage] : [],
        defaultSelection: Set(operations.filter(\.selectedByDefault).map(\.id)),
        heuristic: HeuristicEstimate(perOpportunity: [:], bytes: 0, confidence: Fixed1(rounding: 1)),
        failedModules: [], problem: nil)
}

private func opening(_ key: String, _ count: Int64) -> Finding {
    Finding(
        code: FindingCode(rawValue: key.contains("Columns") ? "A-08.lostColumns" : "A-08.lostLinks"),
        severity: .warning, message: LocalizedText(key: "finding.A-08.\(key)", arguments: [.integer(count)]),
        subjects: [])
}

private func ids(_ raw: String...) -> Set<OpportunityID> { Set(raw.map(opportunityID)) }

/// The plan, checked for what holds whatever the workbook is.
private func checked(
    _ proposal: PlanProposal, selection: Set<OpportunityID>? = nil, separate: [OpportunityID: PlanSeparate] = [:],
    size: Int64? = 50_000_000, opening: [Finding] = [], threshold: SimpleQuestions.Threshold = .standard,
    sourceLocation: SourceLocation = #_sourceLocation
) -> SimplePlan {
    let selection = selection ?? proposal.defaultSelection
    let plan = SimpleQuestions.plan(
        proposal: proposal, selection: selection, separate: separate, sourceSize: size, opening: opening,
        threshold: threshold)
    func confirm(_ holds: Bool, _ what: Comment) { #expect(holds, what, sourceLocation: sourceLocation) }

    let offered = Dictionary(uniqueKeysWithValues: proposal.opportunities.map { ($0.id, $0) })
    let useless = PlanPresenter.notOffered(separate)
    confirm(plan.automatic.allSatisfy { offered[$0]?.risk == .low }, "MEDIUM without a question")
    confirm(
        Set(proposal.requiredConfirmations(for: plan.automatic)).subtracting(proposal.confirmations).isEmpty,
        "the automatic ones need consent")

    // every operation in one place, and only once
    let places = plan.questions.map(\.opportunities) + [plan.automatic, plan.advancedOnly]
    confirm(places.reduce(0) { $0 + $1.count } == places.reduce(Set()) { $0.union($1) }.count, "asked about twice")
    confirm(
        places.reduce(Set()) { $0.union($1) }
            == Set(proposal.opportunities.filter { $0.risk != .high }.map(\.id)).subtracting(useless), "lost")
    confirm(plan.advancedOnly.isDisjoint(with: selection), "selected and not asked about")
    confirm(plan.advancedOnlyBytes >= 0, "below zero")

    // the consent of a tick is what the write asks for its operations: no less and no more
    for question in plan.questions {
        let required =
            question.kind == .signature
            ? Set(proposal.confirmations)
            : Set(proposal.requiredConfirmations(for: question.opportunities)).subtracting(proposal.confirmations)
        confirm(question.grants == required, "\(question.id): \(question.grants)")
        confirm(question.opportunities.isEmpty == (question.kind == .signature), "\(question.id): no operation")
        confirm(question.isRequired == (question.kind == .signature), "\(question.id): required")
        confirm(question.savedBytes.map { $0 > 0 } ?? true, "\(question.id): \(question.savedBytes ?? 0)")
    }
    confirm(Set(plan.questions.map(\.id)).count == plan.questions.count, "one id for two questions")
    func rank(_ kind: SimpleQuestion.Kind) -> Int {
        switch kind {
        case .signature: 0
        case .names, .plainNames, .futureFormat, .blankSheets, .rules, .styleMerge, .printer, .macros: 1
        case .fromAdvanced: 2
        }
    }
    let ranks = plan.questions.map { rank($0.kind) }
    confirm(ranks == ranks.sorted(), "\(plan.questions.map(\.id))")
    return plan
}

@Suite struct SimpleQuestionsTests {
    // MARK: What is asked

    @Test func anUsualWorkbook() throws {
        let offered = [
            pack, emptyCells(macros: false), futureFormat(), printer(sheets: 3), operation("PKG-003", .low, bytes: 500),
            operation("RANGE-001.noData", .medium, [.blankSheetFormats], bytes: 5_000_000),
            operation("STYLE-002", .medium, [.namedStyleMerge], bytes: 7_000, benefit: .tidy),
        ]
        let plan = checked(proposal(offered))

        #expect(plan.automatic == ids("PKG-001", "PKG-003", "RANGE-001"))
        #expect(plan.questions.map(\.id) == ["blankSheets", "futureFormat", "printer"])
        #expect(plan.questions.map(\.savedBytes) == [5_000_000, 400_000, 200_000])
        #expect(plan.questions.map(\.count) == [0, 0, 3])
        #expect(plan.questions[0].grants == [.blankSheetFormats])
        #expect(plan.questions[1].grants == [.futureInputFormat])
        #expect(plan.advancedOnly == ids("STYLE-002"))
        #expect(plan.advancedOnlyBytes == 7_000)
        #expect(plan.needsPermissions)
    }

    @Test func nothingToAskAbout() {
        let plan = checked(proposal([pack, emptyCells(macros: false), styles(5_000, macros: false)]))
        #expect(plan.questions.isEmpty && !plan.needsPermissions && plan.advancedOnly.isEmpty)
        #expect(plan.automatic == ids("PKG-001", "RANGE-001", "STYLE-003"))
    }

    @Test func aWorkbookWithMacros() throws {
        let plan = checked(
            proposal([
                pack, emptyCells(macros: true), styles(20, macros: true, bytes: 1_000), futureFormat(macros: true),
                operation("RANGE-001.noData", .medium, [.blankSheetFormats, .usedRangeChange], bytes: 900_000),
                operation("STYLE-002", .medium, [.namedStyleMerge, .macrosMayUseStyleNames], bytes: 900_000),
            ]))
        #expect(plan.automatic == ids("PKG-001"))
        #expect(plan.questions.map(\.id) == ["blankSheets", "styleMerge", "futureFormat", "macros"])
        #expect(plan.questions[0].grants == [.blankSheetFormats, .usedRangeChange])
        #expect(plan.questions[1].grants == [.namedStyleMerge, .macrosMayUseStyleNames])
        #expect(plan.questions[2].grants == [.futureInputFormat, .usedRangeChange])
        #expect(plan.questions[3].opportunities == ids("RANGE-001", "STYLE-003"))
        #expect(plan.questions[3].grants == [.usedRangeChange, .macrosMayUseStyleNames])
        #expect(plan.questions[3].savedBytes == 301_000)
        #expect(plan.advancedOnly.isEmpty)
    }

    @Test func aSignatureAlone() {
        let plan = checked(proposal([pack], signed: true))
        #expect(plan.questions.map(\.id) == ["signature"])
        #expect(plan.questions[0].isRequired && plan.questions[0].grants == [.signedPackage])
        #expect(plan.needsPermissions)
        #expect(!checked(proposal([pack])).needsPermissions)
    }

    /// Nothing is going to be written: a compact workbook with a signature asks about nothing.
    @Test func aSignatureAndNothingToDo() {
        let useless = [pack.id: PlanSeparate(bytes: 0, isMeasured: true, isApproximate: false)]
        let plan = checked(proposal([pack], signed: true), selection: [], separate: useless)
        #expect(plan.questions.isEmpty && plan.automatic.isEmpty)
    }

    @Test func aSignatureStandsBeforeTheNamesThatKeepItFromOpening() {
        let plan = checked(
            proposal([pack, printer()] + names([name(0, .external, links: [7])]), signed: true),
            opening: [opening("lostLinksInNames", 1)])
        #expect(plan.questions.map(\.id) == ["signature", "names", "printer"])
    }

    @Test func iterativeCalculationIsForTheAdvancedView() {
        let chain = operation("PKG-003", .medium, [.iterativeCalculation], bytes: 3_000_000)
        #expect(checked(proposal([pack, chain])).advancedOnly == ids("PKG-003"))
    }

    /// An operation this version does not know has no words here.
    @Test func anUnknownOperationIsForTheAdvancedView() {
        let plan = checked(proposal([pack, operation("NEW-001", .medium, [.namedStyleMerge], bytes: 9_000_000)]))
        #expect(plan.questions.isEmpty && plan.advancedOnly == ids("NEW-001"))
    }

    /// The time Excel takes to save depends on the number of styles and not on their bytes.
    @Test(arguments: [(999, false), (1_000, true)])
    func aMergeOfManyStylesIsAskedForTheSpeed(going: Int, isAsked: Bool) {
        let merge = OptimizationCounts.removed(by: equalStyles(going)).map(\.number)
        #expect(merge == [Int64(going)])
        let plan = checked(proposal([pack, equalStyles(going)]))
        #expect(plan.questions.map(\.id) == (isAsked ? ["styleMerge"] : []))
        #expect(plan.questions.allSatisfy { $0.savesFaster && $0.savedBytes == nil })
        #expect(plan.advancedOnly == (isAsked ? [] : ids("STYLE-002")))
    }

    // MARK: Order and number

    /// What is done for the speed saves the fewest bytes: a limit on the number would drop it first.
    @Test func everythingWorthItIsAsked() {
        let offered =
            [
                pack, futureFormat(macros: true, bytes: 400_000), rules(5_000, bytes: 0), printer(bytes: 150_000),
                emptyCells(macros: true, bytes: 900_000),
            ] + names([name(0, .broken)], bytes: 250_000)
        let plan = checked(proposal(offered, signed: true))
        #expect(plan.questions.map(\.id) == ["signature", "macros", "futureFormat", "names", "printer", "rules"])
        #expect(plan.advancedOnly.isEmpty)
    }

    @Test func theNamesThatOpenTheWorkbookAreFirstAndNeedNoSaving() {
        let offered = [pack, futureFormat(bytes: 9_000_000)] + names([name(0, .external, links: [1])], bytes: 0)
        let without = checked(proposal(offered))
        #expect(without.questions.map(\.id) == ["futureFormat", "names"])

        let plan = checked(proposal(offered), opening: [opening("lostLinksInNames", 1)])
        #expect(plan.questions.map(\.id) == ["names", "futureFormat"])
        #expect(plan.questions[0].fixesOpening && plan.questions[0].savedBytes == nil)
        #expect(!plan.questions[1].fixesOpening)
    }

    /// "This removes the reason" is said only when all of it goes.
    @Test(arguments: [
        ([opening("lostLinksInNames", 1)], true),
        ([opening("lostLinksInNames", 2)], false),
        ([opening("lostColumnsInNames", 1)], true),
        ([opening("lostColumnsInNames", 4)], false),
        ([opening("lostLinksInNames", 1), opening("lostColumnsInNames", 1)], true),
        ([opening("lostLinksInNames", 1), opening("lostLinks", 1)], false),
        ([opening("lostLinks", 1)], false),
        ([], false),
    ])
    func whatKeepsItFromOpening(findings: [Finding], fixes: Bool) {
        let other = Finding(
            code: FindingCode(rawValue: "A-06.unusedNames"), severity: .info,
            message: LocalizedText(key: "finding.A-06.unusedNames", arguments: [.integer(9)]), subjects: [])
        let offered = names(
            [name(0, .broken), name(1, .external, links: [2]), name(2, .external, links: [1])], links: 1,
            blocking: [0])
        let plan = checked(proposal([pack] + offered), opening: findings + [other])
        #expect(plan.questions.map(\.fixesOpening) == [fixes])
        #expect(plan.questions.allSatisfy { !$0.mightFixOpening })
    }

    /// A promise takes every name with a reason, and a workbook that was checked whole.
    @Test(arguments: [
        "finding.A-08.lostColumnsInNames", "finding.A-09.emptyName", "finding.A-09.nameWithoutSheet",
        "finding.A-09.nameSeparator", "finding.A-09.badAddressInNames", "finding.A-09.argumentCountInNames",
    ])
    func namesThatKeepItFromOpening(key: String) throws {
        let found = Finding(
            code: FindingCode(rawValue: String(key.dropFirst(8)).replacing("InNames", with: "")), severity: .warning,
            message: LocalizedText(key: key, arguments: [.integer(1), .literal("x")]), subjects: [])
        func question(
            _ offered: [OptimizationOpportunity], among others: [Finding] = [], isChecked: Bool = true
        ) throws -> SimpleQuestion {
            let given = proposal([pack, printer(bytes: 9_000_000)] + offered)
            let plan = SimpleQuestions.plan(
                proposal: given, selection: given.defaultSelection, separate: [:], sourceSize: 50_000_000,
                opening: [found] + others, isOpeningChecked: isChecked, threshold: .zero)
            return try #require(plan.questions.first { $0.kind == .names })
        }
        let one = [name(0, .broken)]
        #expect(try question(names(one, blocking: [0])).fixesOpening)
        let unchecked = try question(names(one, blocking: [0]), isChecked: false)
        #expect(!unchecked.fixesOpening && unchecked.mightFixOpening)
        // another name with a reason stays: a used one, or one the question is not about
        for offered in [
            names(one, used: 1, blocking: [0, 1]), names(one + [name(1, .ordinary)], blocking: [0, 1]),
            names(one, used: 1, blocking: [1]), names(one),
        ] {
            let asked = try question(offered)
            #expect(!asked.fixesOpening && !asked.mightFixOpening)
        }
        // and so does a reason in a sheet
        let other = try question(names(one, blocking: [0]), among: [opening("lostLinks", 1)])
        #expect(!other.fixesOpening && !other.mightFixOpening)
    }

    /// The lost link of a name that stays is seen by its number, however many other names go.
    @Test func aLostLinkThatStays() throws {
        let going = [name(0, .external, links: [7]), name(1, .external, links: [8])]
        let used = [NumberedPart(part: workbook, isSheet: false, counts: [LinkCount(number: 9, count: 1)])]
        let inSheet = [NumberedPart(part: sheet, isSheet: true, counts: [LinkCount(number: 9, count: 1)])]
        func question(_ offered: [OptimizationOpportunity]) -> SimpleQuestion? {
            checked(proposal([pack] + offered), opening: [opening("lostLinksInNames", 2)], threshold: .zero)
                .questions.first
        }
        #expect(question(names(going))?.fixesOpening == true)
        #expect(question(names(going, places: inSheet))?.fixesOpening == true)
        #expect(question(names(going, used: 1, places: used))?.fixesOpening == false)
        #expect(question(names(going + [name(2, .hidden, links: [9])]))?.fixesOpening == false)
        // only the text of a constant looks like a link
        let text = NameCandidate(index: 1, group: .broken, names: [], holds: [8], numbers: [])
        #expect(question(names([going[0], text]))?.fixesOpening == false)
    }

    // MARK: A part of a question

    /// Some of the operations were ticked in the advanced view: the numbers are of what goes, not of what is offered.
    @Test func aPartOfTheNames() throws {
        let offered = names(
            [name(0, .broken), name(1, .broken), name(2, .external, links: [1]), name(3, .external, links: [2])],
            links: 1)
        let found = [opening("lostLinksInNames", 1)]
        let broken = ids("PKG-001", "NAME-001.broken")
        let whole = try #require(checked(proposal([pack] + offered), opening: found).questions.first)
        #expect(whole.parts.isEmpty && whole.fixesOpening && whole.count == 4 && whole.links == 1)
        #expect(whole.shown(for: ids("PKG-001")) == whole && whole.shown(for: whole.opportunities) == whole)

        let plan = checked(proposal([pack] + offered), selection: broken, opening: found)
        let asked = try #require(plan.questions.first)
        #expect(asked.count == 4 && asked.fixesOpening && asked.opportunities == whole.opportunities)
        let shown = asked.shown(for: broken)
        #expect(shown.count == 2 && shown.links == 0 && !shown.fixesOpening && !shown.mightFixOpening)
        #expect(shown.id == asked.id && shown.savedBytes == 50_000 && shown.grants == [.definedNameRemoval])
        // unticked, it is again about all that the tick gives
        #expect(asked.shown(for: ids("PKG-001")).count == 4)
        // another part than the one that was counted: no number and no promise
        let other = asked.shown(for: ids("NAME-001.external"))
        #expect(other.count == 0 && other.links == 0 && !other.fixesOpening && other.savedBytes == nil)

        let fixing = checked(
            proposal([pack] + offered), selection: ids("PKG-001", "NAME-001.external", "LINK-001"), opening: found)
        let part = try #require(fixing.questions.first?.shown(for: ids("NAME-001.external", "LINK-001")))
        #expect(part.count == 2 && part.links == 1 && part.fixesOpening)
    }

    @Test func aPartOfTheQuestionAboutMacros() throws {
        let plan = checked(
            proposal([pack, emptyCells(macros: true), styles(5, macros: true, bytes: 7)]),
            selection: ids("PKG-001", "STYLE-003"))
        let asked = try #require(plan.questions.first)
        #expect(asked.savedBytes == 300_007)
        let shown = asked.shown(for: ids("STYLE-003"))
        #expect(shown.savedBytes == 7 && shown.grants == [.macrosMayUseStyleNames])
    }

    /// As much as would be worth a question, and only then.
    @Test(arguments: [(99_999, false), (100_000, true), (0, false)] as [(Int64, Bool)])
    func whatIsLeftForTheAdvancedView(bytes: Int64, isMore: Bool) {
        let chain = operation("PKG-003", .medium, [.iterativeCalculation], bytes: bytes)
        #expect(checked(proposal([pack, chain])).hasMoreInAdvanced == isMore)
        #expect(checked(proposal([pack, chain]), threshold: .zero).hasMoreInAdvanced == (bytes > 0))
        #expect(!checked(proposal([pack, chain]), selection: ids("PKG-003")).hasMoreInAdvanced)
    }

    // MARK: Threshold

    @Test(
        arguments: [
            (99_999, 9_999_900, true), (99_999, 9_999_901, false), (100_000, 5_000_000_000, true),
            // a percent of the file, but not of any file
            (10_000, 1_000_000, true), (10_000, 1_000_001, false), (9_999, 20_000, false), (10_000, 20_000, true),
            (267, 2_500, false), (0, 0, false), (99_999, nil, false), (100_000, nil, true),
        ] as [(Int64, Int64?, Bool)])
    func whatIsWorthAQuestion(bytes: Int64, size: Int64?, asked: Bool) {
        let plan = checked(proposal([pack, printer(bytes: bytes)]), size: size)
        #expect(plan.questions.map(\.id) == (asked ? ["printer"] : []))
        #expect(plan.advancedOnlyBytes == (asked ? 0 : bytes))
    }

    /// So many styles make Excel slower: a copy without them is worth it, however little it saves.
    @Test(arguments: [(999, false), (1_000, true)])
    func aGreatManyStylesWithoutAQuestion(count: Int, isFaster: Bool) {
        #expect(checked(proposal([pack, styles(count, macros: false)])).savesFaster == isFaster)
    }

    @Test(arguments: [(999, false), (1_000, true)])
    func aGreatManyStyles(count: Int, asked: Bool) {
        let plan = checked(proposal([pack, styles(count, macros: true, bytes: 10)]))
        #expect(plan.questions.map(\.id) == (asked ? ["macros"] : []))
        #expect(plan.advancedOnly == (asked ? [] : ids("STYLE-003")))
    }

    @Test(arguments: [(99, 0, false), (100, 0, true), (99, 9_000_000, false)] as [(Int, Int64, Bool)])
    func aGreatManyRules(count: Int, bytes: Int64, asked: Bool) {
        let plan = checked(proposal([pack, rules(count, bytes: bytes)]))
        #expect(plan.questions.map(\.id) == (asked ? ["rules"] : []))
    }

    /// The tidiness alone is worth writing, not asking.
    @Test func rowsAndColumnsWithoutASaving() {
        #expect(checked(proposal([pack, futureFormat(bytes: 0)])).advancedOnly == ids("RANGE-002"))
    }

    /// A dry run replaces the guess of the module; what it finds useless is nowhere.
    @Test func measuredFigures() {
        let offered = proposal([pack, printer(bytes: 500_000)])
        func measured(_ bytes: Int64) -> [OpportunityID: PlanSeparate] {
            [printer().id: PlanSeparate(bytes: bytes, isMeasured: true, isApproximate: false)]
        }
        #expect(checked(offered, separate: measured(300_000)).questions.map(\.savedBytes) == [300_000])
        #expect(checked(offered, separate: measured(9)).advancedOnlyBytes == 9)
        let useless = checked(offered, separate: measured(0))
        #expect(useless.questions.isEmpty && useless.advancedOnly.isEmpty)
    }

    // MARK: Names and links

    @Test func theNamesAndTheLinksTheyFree() throws {
        let offered = names(
            [name(0, .broken), name(1, .external, links: [1]), name(2, .ordinary, links: [2]), name(3, .hidden)],
            links: 3)
        let plan = checked(proposal([pack] + offered))
        let question = try #require(plan.questions.first)
        #expect(
            question.id == "names" && question.opportunities == ids("NAME-001.broken", "NAME-001.external", "LINK-001"))
        #expect(question.grants == [.definedNameRemoval, .externalLinkRemoval])
        // the second link is held by an ordinary name, which the question leaves alone
        #expect(question.count == 2 && question.links == 2)
        #expect(question.savedBytes == 250_000)
        let plain = try #require(plan.questions.last)
        #expect(plain.id == "plainNames" && plain.opportunities == ids("NAME-001.ordinary", "NAME-001.hidden"))
        #expect(plain.grants == [.definedNameRemoval, .plainNameRemoval])
        #expect(plain.count == 2 && plain.links == 0 && plan.questions.count == 2)
        #expect(plan.advancedOnly.isEmpty)
    }

    /// They weigh next to nothing, and the user sees them all in the list of names of Excel.
    @Test(arguments: [NameGroup.broken, .external, .ordinary, .hidden])
    func namesAreAskedAboutWhateverTheyWeigh(group: NameGroup) {
        func asked(_ count: UInt32) -> [String] {
            checked(proposal([pack] + names((0..<count).map { name($0, group) }, bytes: 10))).questions.map(\.id)
        }
        #expect(asked(1) == [group == .broken || group == .external ? "names" : "plainNames"])
    }

    /// Names that a staying one mentions do not go: they are not counted, and a group of them alone is not asked about.
    @Test func namesHeldByOthers() throws {
        let held = [name(0, .broken), name(1, .external), name(2, .external), name(3, .ordinary, mentions: [0, 1])]
        let plan = checked(proposal([pack] + names(held, bytes: 200_000)))
        let question = try #require(plan.questions.first)
        #expect(question.opportunities == ids("NAME-001.external") && question.count == 1)
        #expect(question.savedBytes == 200_000)
        #expect(plan.questions.map(\.id) == ["names", "plainNames"])
        #expect(plan.advancedOnly == ids("NAME-001.broken"))
    }

    @Test func linksThatWaitForOrdinaryNames() throws {
        let waiting = names([name(0, .ordinary, links: [1])], links: 1)
        let plan = checked(proposal([pack] + waiting))
        let question = try #require(plan.questions.first)
        #expect(question.id == "plainNames" && question.opportunities == ids("NAME-001.ordinary", "LINK-001"))
        #expect(question.count == 1 && question.links == 1)
        #expect(question.grants == [.definedNameRemoval, .plainNameRemoval, .externalLinkRemoval])
        #expect(plan.questions.count == 1 && plan.advancedOnly.isEmpty)
    }

    @Test func linksAlone() throws {
        let plan = checked(proposal([pack] + names([], links: 2)))
        let question = try #require(plan.questions.first)
        #expect(question.opportunities == ids("LINK-001") && question.count == 0 && question.links == 2)
        #expect(question.grants == [.externalLinkRemoval])
    }

    /// The measured figure of the links follows the ticks; the place and the figure of the question do not.
    @Test func theFigureOfTheLinksDoesNotFollowTheTicks() {
        let offered = proposal([pack] + names([name(0, .external, links: [1])], links: 1))
        let link = opportunityID("LINK-001")
        let alone = PlanSeparate(
            bytes: 0, isMeasured: true, isApproximate: false, waiting: WaitingLinks(count: 1, bytes: 150_000))
        let whole = PlanSeparate(bytes: 149_000, isMeasured: true, isApproximate: false)
        let before = checked(offered, separate: [link: alone])
        let after = checked(offered, selection: ids("NAME-001.external", "LINK-001"), separate: [link: whole])
        #expect(before == after)
        #expect(before.questions.map(\.savedBytes) == [200_000])
    }

    /// The figure of a module knows the parts as they are in the source; packed again they are smaller.
    @Test func theFigureOfTheLinksIsWhatTheyAddToThePacking() {
        let offered = proposal([pack] + names([name(0, .external, links: [1])], links: 1))
        let half = PlanSeparate(bytes: 7, isMeasured: true, isApproximate: false, guessScale: 0.5)
        let plan = checked(offered, separate: [opportunityID("LINK-001"): half])
        #expect(plan.questions.map(\.savedBytes) == [125_000])
    }

    // MARK: From the advanced view

    @Test func whatWasTickedInTheAdvancedView() {
        let offered =
            [
                pack, printer(bytes: 100), futureFormat(),
                operation("RANGE-001.noData", .medium, [.blankSheetFormats], bytes: 700_000),
                operation("STYLE-002", .medium, [.namedStyleMerge], bytes: 5_000, benefit: .tidy),
            ] + names([name(0, .ordinary)], bytes: 0)
        let chosen = ids(
            "PKG-001", "RANGE-002", "META-001.printerSettings", "RANGE-001.noData", "NAME-001.ordinary")
        let plan = checked(proposal(offered, signed: true), selection: chosen)
        // its own question is not asked twice; the one below the threshold is asked because the user wants it
        #expect(
            plan.questions.map(\.id) == [
                "signature", "blankSheets", "futureFormat", "plainNames", "adv.META-001.printerSettings",
            ])
        #expect(plan.questions.map(\.savedBytes) == [nil, 700_000, 400_000, nil, 100])
        #expect(plan.questions[3].grants == [.definedNameRemoval, .plainNameRemoval])
        #expect(plan.advancedOnly == ids("STYLE-002") && plan.advancedOnlyBytes == 5_000)
    }

    /// A selection changes nothing in the questions of the simple view itself.
    @Test func theChoicesComeAfterItsOwnQuestions() {
        let offered =
            [
                pack, futureFormat(macros: true), rules(5_000), printer(), emptyCells(macros: true),
                operation("PKG-003", .medium, [.iterativeCalculation], bytes: 10),
            ] + names([name(0, .broken), name(1, .hidden)], bytes: 250_000)
        let all = Set(offered.map(\.id))
        let before = checked(proposal(offered))
        let after = checked(proposal(offered), selection: all)
        #expect(before.questions.count == 6)
        #expect(Array(after.questions.prefix(6)) == before.questions)
        #expect(after.questions.dropFirst(6).map(\.id) == ["adv.PKG-003"])
        #expect(after.advancedOnly.isEmpty && after.advancedOnlyBytes == 0)
    }

    // MARK: Safety

    /// The risk decides and not the flag of the module (НФТ-5).
    @Test func aMediumOperationMarkedAsDefault() throws {
        let wrong = try [printer(), operation("PKG-003", .medium, [.iterativeCalculation])].map { operation in
            var json = try #require(
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(operation)) as? [String: Any])
            json["selectedByDefault"] = true
            let data = try JSONSerialization.data(withJSONObject: json)
            return try JSONDecoder().decode(OptimizationOpportunity.self, from: data)
        }
        let offered = proposal([pack] + wrong)
        #expect(offered.defaultSelection == ids("PKG-001", "PKG-003", "META-001.printerSettings"))
        let plan = checked(offered)
        #expect(plan.automatic == ids("PKG-001"))
        // the model has selected both, so both are asked about
        #expect(plan.questions.map(\.id) == ["printer", "adv.PKG-003"])
    }

    @Test func aHighOperationIsNowhere() {
        let high = operation("NEW-001", .high, [.usedRangeChange], bytes: 9_000_000)
        let plan = checked(proposal([pack, high]), selection: ids("PKG-001", "NEW-001"))
        #expect(plan.automatic == ids("PKG-001") && plan.questions.isEmpty && plan.advancedOnly.isEmpty)
    }

    /// LOW that asks for consent, which no module gives today, is not done in silence.
    @Test func aLowOperationWithAConfirmation() {
        let plan = checked(proposal([pack, operation("NEW-001", .low, [.namedStyleMerge])]), selection: [])
        #expect(plan.automatic == ids("PKG-001") && plan.advancedOnly == ids("NEW-001"))
    }

    @Test func nothingCanBeWritten() {
        let blocked = PlanProposal(
            opportunities: [pack, printer()], findings: [], examples: [:], blockers: [.addIn],
            confirmations: [.signedPackage], defaultSelection: [pack.id],
            heuristic: HeuristicEstimate(perOpportunity: [:], bytes: 0, confidence: Fixed1(rounding: 1)),
            failedModules: [], problem: nil)
        let plan = SimpleQuestions.plan(
            proposal: blocked, selection: [pack.id], separate: [:], sourceSize: 1_000, opening: [])
        #expect(plan.automatic.isEmpty && plan.questions.isEmpty && plan.advancedOnly.isEmpty)
    }
}

// MARK: - Real workbooks

private struct RealBook {
    let session: OptimizationSession
    let proposal: PlanProposal
    let size: Int64?
    let opening: [Finding]

    /// nil: not a workbook that can be read.
    init?(_ url: URL) async throws {
        let result = try await RunnerService().run(url) { _ in }
        guard let preflight = result.preflight else { return nil }
        session = OptimizationSession(preflight: preflight, optimizers: ModuleCatalog.optimizers05, sourceURL: url)
        proposal = await session.proposals()
        size = result.file.size
        opening = result.snapshot.modules.flatMap(\.findings)
    }
}

@Suite struct SimpleQuestionsRealBookTests {
    /// Every fixture of the optimizers: the rules of `checked`, as they are, with everything worth a question
    /// (no threshold) and with everything ticked in the advanced view.
    @Test(arguments: [
        "META-001", "PKG-001", "PKG-003", "NAME-001", "LINK-001", "RANGE-001", "RANGE-002", "RANGE-003", "STYLE-002",
        "STYLE-003",
    ])
    func everyFixture(folder: String) async throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: AnalysisFixtures.url(folder), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension.hasPrefix("xl") }
        #expect(!files.isEmpty)
        var asked = 0
        for file in files {
            guard let book = try await RealBook(file), book.proposal.canWrite else { continue }
            let all = Set(book.proposal.opportunities.filter { $0.risk != .high }.map(\.id))
            let ordinary = checked(book.proposal, size: book.size, opening: book.opening)
            let eager = checked(book.proposal, size: book.size, opening: book.opening, threshold: .zero)
            let ticked = checked(book.proposal, selection: all, size: book.size, opening: book.opening)
            #expect(ticked.advancedOnly.isEmpty, "\(file.lastPathComponent)")
            #expect(ordinary.automatic == book.proposal.defaultSelection, "\(file.lastPathComponent)")
            asked += eager.questions.count + ticked.questions.count
            for question in eager.questions where question.kind == .names {
                let book = try await book.session.estimate(question.opportunities).book
                #expect(question.count == book?.removedNames.count, "\(file.lastPathComponent)")
                #expect(question.links == book?.removedLinks.count, "\(file.lastPathComponent)")
            }
        }
        #expect(asked > 0)
    }

    /// The copy is written with the consent of the ticks and nothing more; without it the write refuses.
    @Test(arguments: [
        ("LINK-001/pos_after_names.xlsx", ["names"]), ("RANGE-002/pos_macro_book.xlsm", ["futureFormat"]),
        ("META-001/pos_printer_settings_signed.xlsx", ["signature", "printer"]),
        ("RANGE-003/pos_exact_copy.xlsx", ["rules"]), ("STYLE-003/pos_macro_book.xlsm", ["macros"]),
        ("RANGE-001/pos_macro_book.xlsm", ["macros"]), ("PKG-003/neg_iterate.xlsx", ["adv.PKG-003"]),
        ("RANGE-001/pos_form_macros.xlsm", ["blankSheets"]),
        ("NAME-001/pos_groups_left_holds.xlsx", ["names", "plainNames"]),
    ])
    func theWriteTakesTheConsentOfTheQuestions(path: String, expected: [String]) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let book = try #require(try await RealBook(try folder.copy(path)))
        let all = Set(book.proposal.opportunities.map(\.id))
        let plan = checked(book.proposal, selection: all, threshold: .zero)
        #expect(Set(plan.questions.map(\.id)).isSuperset(of: expected), "\(plan.questions.map(\.id))")

        let format = plan.questions.filter { $0.kind == .signature }.flatMap(\.grants)
        for question in plan.questions {
            let selection = plan.automatic.union(question.opportunities)
            let granted = question.grants.union(format)
            let copy = folder.url.appending(path: "\(question.id).\(URL(filePath: path).pathExtension)")
            _ = try await book.session.execute(
                selection, granted: granted, to: .sibling(copy, overwrite: false), progress: NoExecutionProgress())
            #expect(FileManager.default.fileExists(atPath: copy.path))

            for confirmation in question.grants {
                let target = folder.url.appending(path: "refused-" + copy.lastPathComponent)
                await #expect(throws: ExecutionError.confirmationMissing([confirmation])) {
                    try await book.session.execute(
                        selection, granted: granted.subtracting([confirmation]),
                        to: .sibling(target, overwrite: false), progress: NoExecutionProgress())
                }
                #expect(!FileManager.default.fileExists(atPath: target.path))
            }
        }
    }

    /// A formula uses the name with the lost column, so it stays, and the copy does not open either.
    @Test func theNamesThatKeepTheWorkbookFromOpening() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let book = try #require(try await RealBook(try folder.copy("A-08/pos_lost_in_names.xlsx")))
        let plan = checked(book.proposal, opening: book.opening, threshold: .zero)
        let asked = try #require(plan.questions.first { $0.kind == .names })
        // some of the names are used and stay
        #expect(!asked.fixesOpening && !asked.mightFixOpening)
        let copy = folder.url.appending(path: "copy.xlsx")
        _ = try await book.session.execute(
            asked.opportunities, granted: asked.grants, to: .sibling(copy, overwrite: false),
            progress: NoExecutionProgress())
        let after = try #require(try await RealBook(copy)).opening.map(\.message.key)
        #expect(after.contains("finding.A-08.lostColumnsInNames"))
        #expect(!after.contains("finding.A-08.lostLinksInNames"))
        for path in ["A-08/pos_lost_column.xlsx", "GSHEET-001/pos_wont_open.xlsx"] {
            let book = try #require(try await RealBook(AnalysisFixtures.url(path)))
            let plan = checked(book.proposal, opening: book.opening, threshold: .zero)
            #expect(plan.questions.allSatisfy { !$0.fixesOpening && !$0.mightFixOpening }, "\(path)")
        }
    }

    /// Whatever is promised about a cause of A-09 comes true.
    @Test func whatIsPromisedAboutA09IsKept() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let files = try FileManager.default.contentsOfDirectory(
            at: AnalysisFixtures.url("A-09"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension.hasPrefix("xl") }
        var told = 0
        for file in files {
            guard let book = try await RealBook(file), book.proposal.canWrite,
                book.opening.contains(where: { ProblemCatalog.topic(of: $0) == .opening })
            else { continue }
            told += 1
            let all = Set(book.proposal.opportunities.map(\.id))
            for selection in [book.proposal.defaultSelection, all] {
                let plan = checked(
                    book.proposal, selection: selection, size: book.size, opening: book.opening, threshold: .zero)
                for asked in plan.questions where asked.fixesOpening {
                    let copy = folder.url.appending(path: "\(UUID()).xlsx")
                    _ = try await book.session.execute(
                        asked.opportunities, granted: asked.grants, to: .sibling(copy, overwrite: false),
                        progress: NoExecutionProgress())
                    let after = try #require(try await RealBook(copy)).opening
                    #expect(
                        after.allSatisfy { ProblemCatalog.topic(of: $0) != .opening }, "\(file.lastPathComponent)")
                }
            }
        }
        #expect(told > 20)
    }

    /// The advice about empty names, that the removal of unused names may help, is true.
    @Test func theRemovalOfOrdinaryNamesTakesAnEmptyOne() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let book = try #require(try await RealBook(AnalysisFixtures.url("A-09/pos_name_empty.xlsx")))
        #expect(book.opening.contains { ProblemCatalog.topic(of: $0) == .opening })
        let ordinary = ids("NAME-001.ordinary")
        let copy = folder.url.appending(path: "copy.xlsx")
        _ = try await book.session.execute(
            ordinary, granted: Set(book.proposal.requiredConfirmations(for: ordinary)),
            to: .sibling(copy, overwrite: false), progress: NoExecutionProgress())
        let after = try #require(try await RealBook(copy)).opening
        #expect(after.allSatisfy { ProblemCatalog.topic(of: $0) != .opening })
    }

    /// What is said to be fixed is: the copy is written and analysed again. The fixture, once without the lost column
    /// and once with nothing but it, in a name that no formula uses.
    @Test(arguments: [
        #"s|Table1\[#REF!\]|Sheet1!$A$1|"#,
        #"s|<definedNames>.*</definedNames>|<definedNames><definedName name="Gone">Table1[#REF!]</definedName></definedNames>|"#,
    ])
    func whatIsPromisedIsKept(edit: String) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        func run(_ tool: String, _ arguments: String..., at place: URL) throws {
            let process = Process()
            process.executableURL = URL(filePath: tool)
            process.arguments = arguments
            process.currentDirectoryURL = place
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "\(tool)")
        }
        let source = try folder.copy("A-08/pos_lost_in_names.xlsx")
        let parts = folder.url.appending(path: "parts")
        try run("/usr/bin/unzip", "-q", source.path, "-d", parts.path, at: folder.url)
        try run("/usr/bin/sed", "-i", "", edit, "xl/workbook.xml", at: parts)
        try run("/usr/bin/zip", "-q", "-X", "-D", "-r", "../edited.xlsx", ".", at: parts)

        let book = try #require(try await RealBook(folder.url.appending(path: "edited.xlsx")))
        let asked = try #require(checked(book.proposal, opening: book.opening).questions.first)
        try #require(asked.fixesOpening)
        let copy = folder.url.appending(path: "copy.xlsx")
        _ = try await book.session.execute(
            asked.opportunities, granted: asked.grants, to: .sibling(copy, overwrite: false),
            progress: NoExecutionProgress())
        let after = try #require(try await RealBook(copy)).opening
        #expect(after.allSatisfy { ProblemCatalog.topic(of: $0) != .opening })
    }
}
