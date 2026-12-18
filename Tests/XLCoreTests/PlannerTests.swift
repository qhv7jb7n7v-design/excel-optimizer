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

    @Test func idsAndDefaults() {
        #expect(OpportunityID(rawValue: "META-001.printerSettings").module == ModuleID(rawValue: "META-001"))
        #expect(printerOpportunity.module == ModuleID(rawValue: "META-001"))
        #expect(pkg001.selectedByDefault)
    }
}
