import Foundation
import Testing

@testable import XLCore

private let contentTypes = PartName.contentTypes
private let workbookRels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
private let calcChain = PartName(rawValue: "/xl/calcChain.xml")
private let sheet1 = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let sheet1Rels = PartName(rawValue: "/xl/worksheets/_rels/sheet1.xml.rels")
private let printer1 = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
private let thumbnail = PartName(rawValue: "/docProps/thumbnail.jpeg")
private let rId = XMLName(.officeRelationships, "id")

private func policy(
    scope: WriteScope = .full, blockers: [WriteBlocker] = [], confirmations: [WriteConfirmation] = []
) -> FormatPolicy {
    FormatPolicy(
        verdict: .spreadsheet, canAnalyze: true, writeScope: scope, writeBlockers: blockers,
        writeConfirmations: confirmations)
}

private func edit(_ selector: ElementSelector, _ removal: Removal = .element, matches: Int = 1) -> XMLEdit {
    XMLEdit(selector: selector, removal: removal, expectedMatches: matches)
}

private func opportunity(
    _ id: String, risk: RiskLevel = .low, confirmations: [WriteConfirmation] = [], _ changes: [PartChange]
) -> OptimizationOpportunity {
    OptimizationOpportunity(
        id: OpportunityID(rawValue: id), risk: risk, confirmations: confirmations, changeSet: ChangeSet(changes))
}

/// The three tech cards of 0.2 as change sets (design 2.2 §2.1, table).
private let pkg001 = opportunity(
    "PKG-001",
    [sheet1, contentTypes, workbookRels, calcChain, thumbnail].map {
        PartChange(part: $0, action: .recompressIfSmaller)
    })
private let pkg003 = opportunity(
    "PKG-003",
    [
        PartChange(part: calcChain, action: .delete),
        PartChange(part: workbookRels, action: .edit([edit(.relationship(id: "rId7"))])),
        PartChange(part: contentTypes, action: .edit([edit(.contentTypeOverride(part: calcChain))])),
    ])
private let thumbnailOpportunity = opportunity(
    "META-001.thumbnail",
    [
        PartChange(part: thumbnail, action: .delete),
        PartChange(part: .rootRelationships, action: .edit([edit(.relationship(id: "rId4"))])),
    ])
private let printerOpportunity = opportunity(
    "META-001.printerSettings", risk: .medium, confirmations: [.printerSettingsReset],
    [
        PartChange(part: printer1, action: .delete),
        PartChange(part: sheet1Rels, action: .edit([edit(.relationship(id: "rId1"))])),
        PartChange(part: contentTypes, action: .edit([edit(.contentTypeOverride(part: printer1))])),
        PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]), .attribute(rId))])),
    ])
private let all = [pkg001, pkg003, thumbnailOpportunity, printerOpportunity]

/// Range operations of 0.3 on one sheet (ADR-0012).
private let basis = SheetBasis(
    boundary: DataBoundary(maxRow: 10, maxColumn: 3), styleClasses: [0, 1],
    keep: [KeepArea(area: CellArea(firstRow: 12, firstColumn: 1, lastRow: 12, lastColumn: 2), reason: .merge)])
private let otherBasis = SheetBasis(boundary: DataBoundary(maxRow: 11, maxColumn: 3), styleClasses: [0, 1], keep: [])
private let cellTrim = CellTrim(expected: CellTrimCounts(cells: 5, rows: 1))
private let lineTrim = LineStyleTrim(
    input: [],
    expected: LineStyleCounts(rows: 2, columns: 1, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 1))
private func block(_ number: Int) -> FormatBlockEdit {
    FormatBlockEdit(block: number, rules: 2, groups: [FormatGroup(sqref: "A1:B2", rules: [0])])
}

private func sheetOpportunity(
    _ id: String, _ sheet: SheetEdit, part: PartName = sheet1, confirmations: [WriteConfirmation] = [],
    benefit: Benefit = .size
) -> OptimizationOpportunity {
    OptimizationOpportunity(
        id: OpportunityID(rawValue: id), risk: confirmations.isEmpty ? .low : .medium, confirmations: confirmations,
        changeSet: ChangeSet([PartChange(part: part, action: .editSheet(sheet))]), benefit: benefit)
}

private let range001 = sheetOpportunity(
    "RANGE-001", SheetEdit(basis: basis, cells: cellTrim), confirmations: [.usedRangeChange])
private let range002 = sheetOpportunity(
    "RANGE-002", SheetEdit(basis: basis, lines: lineTrim), confirmations: [.futureInputFormat], benefit: .tidy)
private let range003 = sheetOpportunity(
    "RANGE-003", SheetEdit(formats: [block(2), block(0)]), confirmations: [.conditionalFormatMerge], benefit: .tidy)

private func plan(_ opportunities: [OptimizationOpportunity]) throws -> ExecutionPlan {
    try Planner(policy: policy(), opportunities: opportunities).plan(selection: Set(opportunities.map(\.id)))
}

private func ids(_ values: String...) -> Set<OpportunityID> {
    Set(values.map(OpportunityID.init(rawValue:)))
}

private func planned(_ plan: ExecutionPlan, _ part: PartName) -> PlannedChange? {
    plan.changes.first { $0.part == part }
}

@Suite struct PlannerTests {
    // MARK: merge table, row by row (design 2.2 §2.2)

    @Test func deleteAbsorbsRecompression() throws {
        let plan = try Planner(policy: policy(), opportunities: all).plan(selection: ids("PKG-001", "PKG-003"))
        let change = try #require(planned(plan, calcChain))
        #expect(change.action == .delete)
        #expect(change.changedBy == [OpportunityID(rawValue: "PKG-003")])
        #expect(change.recompressionRequested)
    }

    @Test func editAbsorbsRecompression() throws {
        let plan = try Planner(policy: policy(), opportunities: all).plan(selection: ids("PKG-001", "PKG-003"))
        let change = try #require(planned(plan, workbookRels))
        #expect(change.action == .edit([edit(.relationship(id: "rId7"))]))
        #expect(change.recompressionRequested)
        #expect(planned(plan, sheet1)?.action == .recompressIfSmaller)
    }

    @Test func editsOfOnePartAreJoined() throws {
        let plan = try Planner(policy: policy(), opportunities: all)
            .plan(selection: ids("PKG-003", "META-001.printerSettings"))
        let change = try #require(planned(plan, contentTypes))
        #expect(
            change.action
                == .edit([
                    edit(.contentTypeOverride(part: calcChain)), edit(.contentTypeOverride(part: printer1)),
                ]))
        #expect(change.changedBy.map(\.rawValue) == ["META-001.printerSettings", "PKG-003"])
    }

    @Test func deleteAndEditConflict() {
        let editor = opportunity(
            "X-EDIT", [PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]))]))])
        let deleter = opportunity("X-DELETE", [PartChange(part: sheet1, action: .delete)])
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: sheet1, opportunities: [editor.id, deleter.id], reason: .deleteAndEdit))
        ) {
            try Planner(policy: policy(), opportunities: [editor, deleter]).plan(selection: [editor.id, deleter.id])
        }
    }

    @Test func theSameSelectorTwiceConflicts() {
        let first = opportunity(
            "A", [PartChange(part: contentTypes, action: .edit([edit(.contentTypeOverride(part: calcChain))]))])
        // part names in an Override compare ASCII case-insensitively: the same element
        let second = opportunity(
            "B",
            [
                PartChange(
                    part: contentTypes,
                    action: .edit([edit(.contentTypeOverride(part: PartName(rawValue: "/XL/calcChain.xml")))]))
            ])
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: contentTypes, opportunities: [first.id, second.id], reason: .sameSelector))
        ) {
            try Planner(policy: policy(), opportunities: [first, second]).plan(selection: [first.id, second.id])
        }
    }

    @Test func anElementCutAroundACutAttributeConflicts() {
        let attribute = opportunity(
            "A",
            [PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]), .attribute(rId))]))])
        let element = opportunity(
            "B", [PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId2", "rId1"]))]))])
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: sheet1, opportunities: [attribute.id, element.id], reason: .overlappingSelectors))
        ) {
            try Planner(policy: policy(), opportunities: [attribute, element]).plan(selection: [
                attribute.id, element.id,
            ])
        }
    }

    @Test func aPartDeletedTwiceConflicts() {
        let first = opportunity("A", [PartChange(part: thumbnail, action: .delete)])
        let second = opportunity(
            "B", [PartChange(part: PartName(rawValue: "/docProps/THUMBNAIL.jpeg"), action: .delete)])
        #expect(
            throws: PlanError.conflict(
                PlanConflict(
                    part: PartName(rawValue: "/docProps/THUMBNAIL.jpeg"), opportunities: [first.id, second.id],
                    reason: .deletedTwice))
        ) {
            try Planner(policy: policy(), opportunities: [first, second]).plan(selection: [first.id, second.id])
        }
    }

    @Test func differentElementsOfOnePartDoNotConflict() throws {
        let first = opportunity("A", [PartChange(part: workbookRels, action: .edit([edit(.relationship(id: "rId1"))]))])
        let second = opportunity(
            "B", [PartChange(part: workbookRels, action: .edit([edit(.relationship(id: "RID1"))]))])
        let plan = try Planner(policy: policy(), opportunities: [first, second]).plan(selection: [first.id, second.id])
        #expect(
            planned(plan, workbookRels)?.action
                == .edit([edit(.relationship(id: "RID1")), edit(.relationship(id: "rId1"))]))
    }

    // MARK: sheet edits (ADR-0012 §3)

    @Test func theFieldsOfThreeOperationsAreUnited() throws {
        let result = try plan([range003, range001, pkg001, printerOpportunity, range002])
        let change = try #require(planned(result, sheet1))
        #expect(
            change.action
                == .editSheet(
                    SheetEdit(
                        elements: [edit(.pageSetup(relationshipIds: ["rId1"]), .attribute(rId))], basis: basis,
                        cells: cellTrim, lines: lineTrim, formats: [block(0), block(2)])))
        #expect(
            change.changedBy.map(\.rawValue) == ["META-001.printerSettings", "RANGE-001", "RANGE-002", "RANGE-003"])
        #expect(change.recompressionRequested)
        #expect(result.scope == .full)
        #expect(
            result.requiredConfirmations
                == [.conditionalFormatMerge, .futureInputFormat, .printerSettingsReset, .usedRangeChange])
    }

    @Test func aSheetEditAloneStaysAsItIs() throws {
        let change = try #require(planned(try plan([range001]), sheet1))
        #expect(change.action == .editSheet(SheetEdit(basis: basis, cells: cellTrim)))
    }

    @Test func oneSheetPlanWhateverTheOrder() throws {
        let all = [pkg001, printerOpportunity, range001, range002, range003]
        let reference = try plan(all)
        #expect(try plan(all.reversed()) == reference)
        for shift in all.indices {
            #expect(try plan(Array(all[shift...] + all[..<shift])) == reference)
        }
    }

    @Test func differentBasesConflict() {
        let other = sheetOpportunity("X", SheetEdit(basis: otherBasis, lines: lineTrim))
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: sheet1, opportunities: [range001.id, other.id], reason: .basisDiffers))
        ) { try plan([range001, other]) }
    }

    @Test(arguments: [
        SheetEdit(basis: basis, cells: cellTrim), SheetEdit(basis: basis, lines: lineTrim),
        SheetEdit(formats: [block(1)]),
    ])
    func oneFieldFromTwoOperationsConflicts(sheet: SheetEdit) {
        let first = sheetOpportunity("A", sheet)
        let second = sheetOpportunity("B", sheet)
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: sheet1, opportunities: [first.id, second.id], reason: .sameSheetField))
        ) { try plan([first, second]) }
    }

    @Test func theSameCutInASheetEditAndAnEditConflicts() {
        let again = opportunity(
            "X",
            [PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]), .attribute(rId))]))])
        #expect(
            throws: PlanError.conflict(
                PlanConflict(
                    part: sheet1, opportunities: [printerOpportunity.id, again.id], reason: .sameSelector))
        ) { try plan([printerOpportunity, range001, again]) }
    }

    @Test func deleteAbsorbsASheetEdit() throws {
        let deleter = opportunity("X", [PartChange(part: sheet1, action: .delete)])
        let change = try #require(planned(try plan([range001, deleter]), sheet1))
        #expect(change.action == .delete)
        // but not a cut by selector
        #expect(
            throws: PlanError.conflict(
                PlanConflict(
                    part: sheet1, opportunities: [printerOpportunity.id, deleter.id],
                    reason: .deleteAndEdit))
        ) { try plan([printerOpportunity, range001, deleter]) }
    }

    @Test(arguments: [
        (SheetEdit(), InvalidOpportunityReason.emptyEdit),
        (SheetEdit(basis: basis), .emptyEdit),
        (SheetEdit(cells: cellTrim), .malformedSheetEdit),
        (SheetEdit(lines: lineTrim), .malformedSheetEdit),
        (SheetEdit(formats: [block(1), block(1)]), .malformedSheetEdit),
        (
            SheetEdit(elements: [edit(.pageSetup(relationshipIds: ["rId1"]))], basis: basis, cells: cellTrim),
            .malformedSheetEdit
        ),
    ])
    func malformedSheetEditsAreRejected(sheet: SheetEdit, reason: InvalidOpportunityReason) {
        let bad = sheetOpportunity("X", sheet)
        #expect(throws: PlanError.invalidOpportunity(bad.id, reason)) {
            try Planner(policy: policy(), opportunities: [bad])
        }
    }

    @Test func aSheetEditOfPackageMetadataIsRejected() {
        let bad = sheetOpportunity("X", SheetEdit(formats: [block(0)]), part: workbookRels)
        #expect(throws: PlanError.invalidOpportunity(bad.id, .selectorOutsidePart)) {
            try Planner(policy: policy(), opportunities: [bad])
        }
    }

    @Test func aSheetEditNeedsTheFullScope() throws {
        #expect(range001.changeSet.scope == .full)
        let planner = try Planner(policy: policy(scope: .packageOnly), opportunities: [range001])
        #expect(throws: PlanError.scopeNotAllowed(range001.id, needed: .full, allowed: .packageOnly)) {
            try planner.plan(selection: [range001.id])
        }
    }

    @Test func theNewConfirmationsAreAskedFor() throws {
        let planner = try Planner(policy: policy(), opportunities: [range001, range002, range003])
        #expect(planner.defaultSelection.isEmpty)
        let result = try planner.plan(selection: [range001.id, range002.id, range003.id])
        #expect(
            throws: PlanError.confirmationMissing([.conditionalFormatMerge, .futureInputFormat, .usedRangeChange])
        ) { try planner.authorize(result, granted: []) }
        try planner.authorize(result, granted: [.conditionalFormatMerge, .futureInputFormat, .usedRangeChange])
    }

    // MARK: order

    @Test func permutationsGiveOnePlan() throws {
        let selection = Set(all.map(\.id))
        let granted: Set<WriteConfirmation> = [.printerSettingsReset]
        let reference = try Planner(policy: policy(), opportunities: all).plan(selection: selection)
        var permutations = 0
        func permute(_ rest: [OptimizationOpportunity], _ prefix: [OptimizationOpportunity]) throws {
            guard !rest.isEmpty else {
                // edits inside each change set reversed too: the plan is canonical whatever the input order
                let shuffled = prefix.map { opportunity in
                    OptimizationOpportunity(
                        id: opportunity.id, risk: opportunity.risk, confirmations: opportunity.confirmations.reversed(),
                        changeSet: ChangeSet(opportunity.changeSet.changes.reversed()))
                }
                let planner = try Planner(policy: policy(), opportunities: shuffled)
                let plan = try planner.plan(selection: selection)
                #expect(plan == reference)
                try planner.authorize(plan, granted: granted)
                permutations += 1
                return
            }
            for index in rest.indices {
                var remaining = rest
                let next = remaining.remove(at: index)
                try permute(remaining, prefix + [next])
            }
        }
        try permute(all, [])
        #expect(permutations == 24)
        #expect(reference.changes.map(\.part) == reference.changes.map(\.part).sorted())
        #expect(reference.selected == reference.selected.sorted())
    }

    @Test func editOrderInsideAPartIsCanonical() throws {
        let forward = opportunity(
            "A",
            [
                PartChange(
                    part: contentTypes,
                    action: .edit([
                        edit(.contentTypeOverride(part: printer1)), edit(.contentTypeOverride(part: calcChain)),
                    ]))
            ])
        let plan = try Planner(policy: policy(), opportunities: [forward]).plan(selection: [forward.id])
        #expect(
            planned(plan, contentTypes)?.action
                == .edit([edit(.contentTypeOverride(part: calcChain)), edit(.contentTypeOverride(part: printer1))]))
    }

    // MARK: confirmations

    @Test func mediumNeedsItsConfirmation() throws {
        let planner = try Planner(policy: policy(), opportunities: all)
        #expect(planner.defaultSelection == ids("PKG-001", "PKG-003", "META-001.thumbnail"))
        #expect(!printerOpportunity.selectedByDefault)
        let plan = try planner.plan(selection: ids("PKG-001", "META-001.printerSettings"))
        #expect(plan.requiredConfirmations == [.printerSettingsReset])
        #expect(throws: PlanError.confirmationMissing([.printerSettingsReset])) {
            try planner.authorize(plan, granted: [])
        }
        try planner.authorize(plan, granted: [.printerSettingsReset])
    }

    @Test func aConfirmationOfAnUnselectedOpportunityIsIgnored() throws {
        let planner = try Planner(policy: policy(), opportunities: all)
        let plan = try planner.plan(selection: ids("PKG-001"))
        #expect(plan.requiredConfirmations.isEmpty)
        try planner.authorize(plan, granted: [])
        try planner.authorize(plan, granted: [.printerSettingsReset, .iterativeCalculation])
    }

    @Test func aSignedWorkbookAlwaysNeedsConfirmation() throws {
        let planner = try Planner(policy: policy(confirmations: [.signedPackage]), opportunities: all)
        let plan = try planner.plan(selection: ids("PKG-001"))
        #expect(plan.requiredConfirmations == [.signedPackage])
        #expect(throws: PlanError.confirmationMissing([.signedPackage])) { try planner.authorize(plan, granted: []) }
        let both = try planner.plan(selection: ids("PKG-001", "META-001.printerSettings"))
        #expect(throws: PlanError.confirmationMissing([.printerSettingsReset, .signedPackage])) {
            try planner.authorize(both, granted: [])
        }
        try planner.authorize(both, granted: [.signedPackage, .printerSettingsReset])
    }

    @Test func confirmationsAreTheUnionOfSelectedAndPolicy() throws {
        let iterative = opportunity(
            "PKG-003", risk: .medium, confirmations: [.iterativeCalculation], pkg003.changeSet.changes)
        let planner = try Planner(
            policy: policy(confirmations: [.signedPackage]), opportunities: [pkg001, iterative, printerOpportunity])
        let plan = try planner.plan(selection: Set([pkg001, iterative, printerOpportunity].map(\.id)))
        #expect(plan.requiredConfirmations == [.iterativeCalculation, .printerSettingsReset, .signedPackage])
        #expect(plan.missingConfirmations(granted: [.signedPackage]) == [.iterativeCalculation, .printerSettingsReset])
    }

    @Test func mediumWithoutAConfirmationIsInvalid() {
        let medium = opportunity("X", risk: .medium, [PartChange(part: thumbnail, action: .delete)])
        #expect(throws: PlanError.invalidOpportunity(medium.id, .mediumWithoutConfirmation)) {
            try Planner(policy: policy(), opportunities: [medium])
        }
    }

    @Test func highIsNeverPlanned() throws {
        let high = opportunity(
            "X", risk: .high, confirmations: [.printerSettingsReset], [PartChange(part: thumbnail, action: .delete)])
        #expect(!high.selectedByDefault)
        let planner = try Planner(policy: policy(), opportunities: [high])
        #expect(planner.defaultSelection.isEmpty)
        #expect(throws: PlanError.riskNotAllowed(high.id)) { try planner.plan(selection: [high.id]) }
    }

    // MARK: blockers and scope

    @Test func blockersStopThePlan() throws {
        let planner = try Planner(
            policy: policy(blockers: [.crcMismatchInSource, .unaccountedBytes]), opportunities: all)
        #expect(throws: PlanError.blocked([.crcMismatchInSource, .unaccountedBytes])) {
            try planner.plan(selection: ids("PKG-001"))
        }
        #expect(throws: PlanError.blocked([.crcMismatchInSource, .unaccountedBytes])) {
            try planner.plan(selection: [])
        }
        let clean = try Planner(policy: policy(), opportunities: all).plan(selection: ids("PKG-001"))
        #expect(throws: PlanError.blocked([.crcMismatchInSource, .unaccountedBytes])) {
            try planner.authorize(clean, granted: Set(WriteConfirmation.allCases))
        }
    }

    @Test func scopeIsDerivedFromTheChanges() {
        #expect(pkg001.changeSet.scope == .packageOnly)
        #expect(pkg003.changeSet.scope == .packageOnly)
        #expect(thumbnailOpportunity.changeSet.scope == .packageOnly)
        #expect(printerOpportunity.changeSet.scope == .full)
    }

    @Test func packageOnlyPolicyRefusesASheetEdit() throws {
        let planner = try Planner(policy: policy(scope: .packageOnly), opportunities: all)
        #expect(throws: PlanError.scopeNotAllowed(printerOpportunity.id, needed: .full, allowed: .packageOnly)) {
            try planner.plan(selection: ids("META-001.printerSettings"))
        }
        let plan = try planner.plan(selection: ids("PKG-001", "PKG-003", "META-001.thumbnail"))
        #expect(plan.scope == .packageOnly)
        let none = try Planner(policy: policy(scope: .none), opportunities: all)
        #expect(throws: PlanError.scopeNotAllowed(pkg001.id, needed: .packageOnly, allowed: .none)) {
            try none.plan(selection: ids("PKG-001"))
        }
    }

    @Test func emptySelectionIsAnEmptyPlan() throws {
        let plan = try Planner(policy: policy(), opportunities: all).plan(selection: [])
        #expect(plan.isEmpty)
        #expect(plan.scope == .none)
    }

    @Test func unknownAndDuplicateIDs() throws {
        #expect(throws: PlanError.unknownOpportunity(OpportunityID(rawValue: "NOPE"))) {
            try Planner(policy: policy(), opportunities: all).plan(selection: ids("NOPE"))
        }
        #expect(throws: PlanError.duplicateOpportunity(pkg001.id)) {
            try Planner(policy: policy(), opportunities: [pkg001, pkg001])
        }
    }

    // MARK: malformed change sets

    @Test(arguments: [
        ([PartChange](), InvalidOpportunityReason.emptyChangeSet),
        (
            [
                PartChange(part: thumbnail, action: .delete),
                PartChange(part: PartName(rawValue: "/DOCPROPS/thumbnail.jpeg"), action: .recompressIfSmaller),
            ], .duplicatePart
        ),
        ([PartChange(part: contentTypes, action: .delete)], .protectedPart),
        ([PartChange(part: .rootRelationships, action: .delete)], .protectedPart),
        ([PartChange(part: workbookRels, action: .edit([]))], .emptyEdit),
        (
            [PartChange(part: workbookRels, action: .edit([edit(.relationship(id: "rId1"), matches: 0)]))],
            .nonPositiveMatches
        ),
        ([PartChange(part: workbookRels, action: .edit([edit(.relationship(id: ""))]))], .emptySelector),
        ([PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: []))]))], .emptySelector),
        ([PartChange(part: sheet1, action: .edit([edit(.relationship(id: "rId1"))]))], .selectorOutsidePart),
        (
            [PartChange(part: workbookRels, action: .edit([edit(.contentTypeOverride(part: calcChain))]))],
            .selectorOutsidePart
        ),
        (
            [PartChange(part: sheet1Rels, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]))]))],
            .selectorOutsidePart
        ),
        (
            [PartChange(part: workbookRels, action: .edit([edit(.relationship(id: "rId1"), .attribute(rId))]))],
            .removalNotAllowed
        ),
    ])
    func malformedOpportunitiesAreRejected(changes: [PartChange], reason: InvalidOpportunityReason) {
        let bad = opportunity("X", changes)
        #expect(throws: PlanError.invalidOpportunity(bad.id, reason)) {
            try Planner(policy: policy(), opportunities: [pkg001, bad])
        }
    }

    @Test func thePlanCarriesTheBenefit() throws {
        let tidy = OptimizationOpportunity(
            id: OpportunityID(rawValue: "TIDY"), risk: .low,
            changeSet: ChangeSet([
                PartChange(part: sheet1, action: .edit([edit(.pageSetup(relationshipIds: ["rId1"]))]))
            ]),
            benefit: .tidy)
        let plan = try Planner(policy: policy(), opportunities: [pkg001, tidy]).plan(selection: [pkg001.id, tidy.id])
        let sheet = try #require(plan.changes.first { $0.part == sheet1 })
        #expect(sheet.contributions.map(\.benefit) == [.size, .tidy])
    }

    @Test func idsAndDefaults() {
        #expect(OpportunityID(rawValue: "META-001.printerSettings").module == ModuleID(rawValue: "META-001"))
        #expect(printerOpportunity.module == ModuleID(rawValue: "META-001"))
        #expect(pkg001.selectedByDefault)
    }
}

/// Changes of the book (ADR-0013): NAME-001 and LINK-001 give one basis and a part of it each.
private let workbook = PartName(rawValue: "/xl/workbook.xml")

private func bookBasis(names: Int = 3) -> BookBasis {
    BookBasis(
        workbook: workbook, names: names,
        candidates: [NameCandidate(index: 0, group: .broken, names: [1], holds: [], numbers: [])],
        links: [
            BookLink(
                part: PartName(rawValue: "/xl/externalLinks/externalLink1.xml"), relationship: "rId3",
                hasRelationships: true, isHeld: false,
                isMovable: true)
        ],
        places: [])
}

private func bookOpportunity(_ id: String, _ part: BookChangePart, basis: BookBasis = bookBasis())
    -> OptimizationOpportunity
{
    OptimizationOpportunity(
        id: OpportunityID(rawValue: id), risk: .medium, confirmations: [.definedNameRemoval],
        changeSet: ChangeSet([], book: BookChange(basis: basis, part: part)))
}

private let brokenNames = bookOpportunity("NAME-001.broken", .names(.broken))
private let externalNames = bookOpportunity("NAME-001.external", .names(.external))
private let linkRemoval = bookOpportunity("LINK-001", .links)

@Suite struct PlannerBookTests {
    @Test func aBookChangeIsAChangeOfFullScope() throws {
        #expect(!brokenNames.changeSet.isEmpty)
        #expect(brokenNames.changeSet.scope == .full)
        _ = try Planner(policy: policy(), opportunities: [brokenNames])
        let planner = try Planner(policy: policy(scope: .packageOnly), opportunities: [brokenNames])
        #expect(throws: PlanError.scopeNotAllowed(brokenNames.id, needed: .full, allowed: .packageOnly)) {
            try planner.plan(selection: [brokenNames.id])
        }
    }

    @Test func equalBasesAreMerged() throws {
        let book = try #require(try Planner.book(of: [linkRemoval, brokenNames, externalNames, pkg001]))
        #expect(book.basis == bookBasis())
        #expect(book.names == [.broken: brokenNames.id, .external: externalNames.id])
        #expect(book.links == linkRemoval.id)
        #expect(book.owners == [linkRemoval.id, brokenNames.id, externalNames.id])
        #expect(try Planner.book(of: [pkg001]) == nil)
    }

    @Test func aBookChangeBecomesChangesOfParts() throws {
        let planner = try Planner(policy: policy(), opportunities: [brokenNames, externalNames, linkRemoval, pkg001])
        let plan = try planner.plan(
            selection: ids("NAME-001.broken", "NAME-001.external", "LINK-001", "PKG-001"))
        let book = try #require(plan.changes.first { $0.part == workbook })
        #expect(
            book.action
                == .editFormulas(
                    FormulaPartEdit(
                        names: IndexedCut(total: 3, indices: [0]), links: IndexedCut(total: 1, indices: [0]))))
        #expect(book.contributions.map(\.opportunity) == [linkRemoval.id, brokenNames.id])
        #expect(plan.book?.removedLinks == [1])
        // unselected, it is in nobody's way
        let alone = try planner.plan(selection: [pkg001.id])
        #expect(alone.selected == [pkg001.id])
        #expect(alone.book == nil)
    }

    @Test func differentBasesConflict() throws {
        let other = bookOpportunity("NAME-001.external", .names(.external), basis: bookBasis(names: 4))
        for order in [[brokenNames, other], [other, brokenNames]] {
            #expect(
                throws: PlanError.conflict(
                    PlanConflict(
                        part: workbook, opportunities: [brokenNames.id, other.id], reason: .bookBasisDiffers))
            ) {
                try Planner(policy: policy(), opportunities: order).plan(selection: [brokenNames.id, other.id])
            }
        }
    }

    @Test func onePartOfTheBookAskedTwiceConflicts() {
        for part in [BookChangePart.names(.hidden), .links] {
            let pair = [bookOpportunity("A", part), bookOpportunity("B", part)]
            #expect(
                throws: PlanError.conflict(
                    PlanConflict(part: workbook, opportunities: pair.map(\.id), reason: .sameSelector))
            ) {
                try Planner.book(of: pair)
            }
        }
    }

    @Test func formulaEditsAndNumbersAreTheirsAlone() {
        let numbers = LinkNumbers(moves: [LinkMove(old: 2, new: 1)], expected: 1)
        for action in [
            PartAction.editFormulas(FormulaPartEdit(numbers: numbers)),
            .editSheet(SheetEdit(numbers: numbers)),
        ] {
            let bad = opportunity("X", [PartChange(part: sheet1, action: action)])
            #expect(throws: PlanError.invalidOpportunity(bad.id, .plannerOnly)) {
                try Planner(policy: policy(), opportunities: [bad])
            }
        }
    }

    /// The Planner's own numbers join a range edit of the sheet and are not dropped on the way.
    @Test func numbersStayInAMergedSheetEdit() throws {
        let numbers = LinkNumbers(moves: [LinkMove(old: 2, new: 1)], expected: 1)
        let resolved = Contribution(opportunity: linkRemoval.id, action: .editSheet(SheetEdit(numbers: numbers)))
        let trim = Contribution(
            opportunity: range001.id, action: .editSheet(SheetEdit(basis: basis, cells: cellTrim)))
        let merged = try Planner.merge(part: sheet1, [resolved, trim])
        #expect(merged.action == .editSheet(SheetEdit(basis: basis, cells: cellTrim, numbers: numbers)))
        #expect(throws: PlanError.self) {
            try Planner.merge(
                part: sheet1, [resolved, Contribution(opportunity: range001.id, action: resolved.action)])
        }
    }

    @Test func waitingIsNoReasonForACopy() {
        func saving(_ verdict: SavingVerdict) -> OpportunitySaving {
            OpportunitySaving(id: linkRemoval.id, bytes: 0, verdict: verdict)
        }
        #expect(![saving(.waits), saving(.nothingToGain)].isWorthWriting)
        #expect([saving(.waits), saving(.applies)].isWorthWriting)
        #expect([saving(.waits), saving(.saves)].isWorthWriting)
    }
}

private let styleSheet = PartName(rawValue: "/xl/styles.xml")

private func styleBasis(formats: Int = 4) -> StyleBasis {
    StyleBasis(
        part: styleSheet, samples: 3, formats: formats, formatsBySample: [1, 0, 2],
        names: [
            StyleName(sample: 0, isUnused: false), StyleName(sample: 1, isUnused: true),
            StyleName(sample: 2, isUnused: false),
        ])
}

private func styleOpportunity(_ id: String, _ part: StyleChangePart = .unusedNames, basis: StyleBasis = styleBasis())
    -> OptimizationOpportunity
{
    OptimizationOpportunity(
        id: OpportunityID(rawValue: id), risk: .low,
        changeSet: ChangeSet([], styles: StyleChange(basis: basis, part: part)))
}

private let unusedStyles = styleOpportunity("STYLE-003")
private let unusedStylesEdit = StyleSheetEdit(
    names: IndexedCut(total: 3, indices: [1]), samples: IndexedCut(total: 3, indices: [1]),
    sampleMoves: NumberMoves(moves: [NumberMove(old: 2, new: 1)], expected: 3))

@Suite struct PlannerStyleTests {
    @Test func aStyleChangeIsAChangeOfFullScope() throws {
        #expect(!unusedStyles.changeSet.isEmpty)
        #expect(unusedStyles.changeSet.scope == .full)
        let planner = try Planner(policy: policy(scope: .packageOnly), opportunities: [unusedStyles])
        #expect(throws: PlanError.scopeNotAllowed(unusedStyles.id, needed: .full, allowed: .packageOnly)) {
            try planner.plan(selection: [unusedStyles.id])
        }
    }

    @Test func aStyleChangeBecomesAnEditOfTheStyles() throws {
        let compress = opportunity(
            "PKG-001", [sheet1, styleSheet].map { PartChange(part: $0, action: .recompressIfSmaller) })
        var plans: [ExecutionPlan] = []
        for order in [[unusedStyles, compress, brokenNames], [brokenNames, compress, unusedStyles]] {
            plans.append(
                try Planner(policy: policy(), opportunities: order).plan(
                    selection: ids("STYLE-003", "PKG-001", "NAME-001.broken")))
        }
        #expect(plans.first == plans.last)
        let plan = try #require(plans.first)
        let change = try #require(plan.changes.first { $0.part == styleSheet })
        #expect(change.action == .editStyles(unusedStylesEdit))
        #expect(change.changedBy == [unusedStyles.id])
        #expect(change.recompressionRequested)
        #expect(plan.styles == StyleOutcome(unusedNames: 1, mergedNames: 0, removedSamples: 1))
        #expect(plan.scope == .full)
        // unselected, it is in nobody's way
        let alone = try Planner(policy: policy(), opportunities: [unusedStyles, compress]).plan(
            selection: [compress.id])
        #expect(alone.styles == nil)
        #expect(alone.changes.allSatisfy { $0.action == .recompressIfSmaller })
    }

    @Test func differentBasesConflict() {
        let other = styleOpportunity("STYLE-002", .equalNames, basis: styleBasis(formats: 5))
        for order in [[unusedStyles, other], [other, unusedStyles]] {
            #expect(
                throws: PlanError.conflict(
                    PlanConflict(
                        part: styleSheet, opportunities: [unusedStyles.id, other.id], reason: .styleBasisDiffers))
            ) {
                try Planner(policy: policy(), opportunities: order).plan(selection: [unusedStyles.id, other.id])
            }
        }
    }

    @Test(arguments: StyleChangePart.allCases)
    func onePartOfTheStylesAskedTwiceConflicts(part: StyleChangePart) {
        let pair = [styleOpportunity("A", part), styleOpportunity("B", part)]
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: styleSheet, opportunities: pair.map(\.id), reason: .sameSelector))
        ) {
            try Planner(policy: policy(), opportunities: pair).plan(selection: Set(pair.map(\.id)))
        }
    }

    /// `A` and `B` look alike and `Spare` is unused: the sample of `B` goes into that of `A`, and the two operations
    /// make one edit whose numbers are those of the source.
    @Test func theTwoStyleOperationsMakeOneEdit() throws {
        let basis = StyleBasis(
            part: styleSheet, samples: 4, formats: 5, formatsBySample: [1, 0, 2, 2],
            names: [
                StyleName(sample: 0, isUnused: false), StyleName(sample: 1, isUnused: true),
                StyleName(sample: 2, isUnused: false, twin: StyleTwin(look: 5, rank: 0, canGo: true)),
                StyleName(sample: 3, isUnused: false, twin: StyleTwin(look: 5, rank: 1, canGo: true)),
            ])
        let unused = styleOpportunity("STYLE-003", basis: basis)
        let equal = styleOpportunity("STYLE-002", .equalNames, basis: basis)
        var plans: [ExecutionPlan] = []
        for order in [[unused, equal], [equal, unused]] {
            plans.append(
                try Planner(policy: policy(), opportunities: order).plan(selection: ids("STYLE-002", "STYLE-003")))
        }
        #expect(plans.first == plans.last)
        let plan = try #require(plans.first)
        #expect(plan.styles == StyleOutcome(unusedNames: 1, mergedNames: 1, removedSamples: 2))
        #expect(
            plan.changes.map(\.action) == [
                .editStyles(
                    StyleSheetEdit(
                        names: IndexedCut(total: 4, indices: [1, 3]), samples: IndexedCut(total: 4, indices: [1, 3]),
                        sampleMoves: NumberMoves(
                            moves: [NumberMove(old: 2, new: 1), NumberMove(old: 3, new: 1, isMerge: true)], expected: 6)
                    ))
            ])
        let alone = try Planner(policy: policy(), opportunities: [unused, equal]).plan(selection: [equal.id])
        #expect(alone.styles == StyleOutcome(unusedNames: 0, mergedNames: 1, removedSamples: 1))
        #expect(
            alone.changes.map(\.action) == [
                .editStyles(
                    StyleSheetEdit(
                        names: IndexedCut(total: 4, indices: [3]), samples: IndexedCut(total: 4, indices: [3]),
                        sampleMoves: NumberMoves(moves: [NumberMove(old: 3, new: 2, isMerge: true)], expected: 3)))
            ])
    }

    @Test func aWrongBasisIsRefused() throws {
        let wrong = styleOpportunity("STYLE-003", basis: styleBasis(formats: 2))
        let planner = try Planner(policy: policy(), opportunities: [wrong])
        #expect(throws: PlanError.invalidOpportunity(wrong.id, .malformedStyleBasis)) {
            try planner.plan(selection: [wrong.id])
        }
    }

    @Test func styleEditsAreThePlannersAlone() {
        let bad = opportunity("X", [PartChange(part: styleSheet, action: .editStyles(unusedStylesEdit))])
        #expect(throws: PlanError.invalidOpportunity(bad.id, .plannerOnly)) {
            try Planner(policy: policy(), opportunities: [bad])
        }
    }

    @Test(arguments: [
        (PartAction.delete, ConflictReason.deleteAndEdit),
        (.edit([edit(.pageSetup(relationshipIds: ["rId1"]))]), .sheetAndFormulas),
        (.editSheet(SheetEdit(basis: basis, cells: cellTrim)), .sheetAndFormulas),
        (.editFormulas(FormulaPartEdit(names: IndexedCut(total: 1, indices: [0]))), .sheetAndFormulas),
        (.editStyles(unusedStylesEdit), .sameSelector),
    ])
    func anyOtherChangeOfThePartConflicts(action: PartAction, reason: ConflictReason) {
        let other = OpportunityID(rawValue: "A")
        #expect(
            throws: PlanError.conflict(
                PlanConflict(part: styleSheet, opportunities: [other, unusedStyles.id], reason: reason))
        ) {
            try Planner.merge(
                part: styleSheet,
                [
                    Contribution(opportunity: other, action: action),
                    Contribution(opportunity: unusedStyles.id, action: .editStyles(unusedStylesEdit)),
                ])
        }
    }

    @Test func theConfirmationsOfStylesAreAskedFor() throws {
        let macros = OptimizationOpportunity(
            id: unusedStyles.id, risk: .medium, confirmations: [.macrosMayUseStyleNames, .namedStyleMerge],
            changeSet: unusedStyles.changeSet)
        let planner = try Planner(policy: policy(), opportunities: [macros])
        #expect(planner.defaultSelection.isEmpty)
        let plan = try planner.plan(selection: [macros.id])
        #expect(plan.missingConfirmations(granted: [.namedStyleMerge]) == [.macrosMayUseStyleNames])
    }
}
