import Testing
import XLCore

@testable import XLApp

@Suite struct ContentQuestionsTests {
    /// A new kind without a checkbox or without words does not pass here.
    @Test func everyFixIsInOneCheckboxAndHasSomethingToShow() throws {
        let kinds = FixKind.allCases
        let fixes = kinds.map { RepairSamples.fix($0) }
        let questions = try ContentQuestions.questions(fixes, typed: [:], hasMacros: false)

        let changes = questions.flatMap(\.changes)
        // `.googleDifference` is another loss of the kinds under `.record`
        #expect(changes.count == kinds.count && Set(changes.map(\.id)) == Set(fixes.map(\.id)))
        #expect(questions.map(\.kind) == questions.map(\.kind).sorted())
        #expect(Set(questions.map(\.kind)) == Set(ConsentKind.allCases).subtracting([.googleDifference]))
    }

    /// The workbook has both troubles: one checkbox for all that nobody will notice, with what is true of either.
    @Test func aCheckboxOfBothModesIsARepair() throws {
        let fixes = [RepairSamples.fix(.mergeOverlap), RepairSamples.fix(.frozenResult), RepairSamples.fix(.sortOrder)]
        let questions = try ContentQuestions.questions(fixes, typed: [:], hasMacros: false)
        #expect(questions.map(\.kind) == [.record, .formulaRewritten])
        #expect(questions.map(\.mode) == [.repair, .adapt])
        #expect(questions[0].additions == [.google(.googleQAlsoRest)])
    }

    /// Nothing to show is a bug of the module, not an empty row.
    @Test func aChangeWithoutTextsIsRefused() {
        let fix = ContentFix(
            id: FixID(.fontSize, 0), place: .workbook,
            loss: .noticeable, edits: [])
        #expect(throws: ContentError.proposalFailed(nil)) {
            try ContentQuestions.questions([fix], typed: [:], hasMacros: false)
        }
    }

    @Test func aLongTextIsShownByItsLength() throws {
        let question = try #require(
            try ContentQuestions.questions(RepairSamples.many.fixes, typed: [:], hasMacros: false)
                .first { $0.kind == .longText })
        #expect(question.changes[0].before == .long(RepairSamples.longText))
        #expect(question.changes[0].after == .cut(String(RepairSamples.longText.prefix(32_767))))
    }

    @Test func whatIsTypedIsShownAndChecked() throws {
        func name(_ typed: String?) throws -> (RepairSheetName, RepairChange) {
            let questions = try ContentQuestions.questions(
                [RepairSamples.rename()], typed: typed.map { [RepairSamples.sheet: $0] } ?? [:], hasMacros: false)
            return (try #require(questions.first?.names.first), try #require(questions.first?.changes.first))
        }
        let (first, change) = try name(nil)
        #expect(first.typed == RepairSamples.shortName && first.problem == nil)
        #expect(first.oldName == RepairSamples.longName && change.before == .content(RepairSamples.longName))
        #expect(try name("Sales").1.after == .content("Sales"))
        let wrong: [(String, SheetNameProblem)] = [
            ("  ", .empty), ("a_x0041_b", .forbiddenCharacters), ("Sales'", .edgeApostrophe), ("prices", .taken),
            (RepairSamples.longName, .tooLong(RepairSamples.longName.utf16.count)),
        ]
        for (text, problem) in wrong { #expect(try name(text).0.problem == problem, "\(text)") }
    }

    @Test func twoSheetsCannotGetOneName() throws {
        let fixes = [
            RepairSamples.sheet, RepairSamples.otherSheet,
        ].enumerated().map { index, sheet in
            ContentFix(
                id: FixID(.longSheetName, index), place: .sheet(sheet, name: RepairSamples.name("Old \(index)")),
                before: RepairSamples.name("Old \(index)"), loss: RepairSamples.rename().loss,
                input: .sheetName(sheet: sheet, suggested: "New \(index)", taken: []), edits: [])
        }
        let apart = try ContentQuestions.questions(fixes, typed: [:], hasMacros: false)[0].names
        #expect(apart.allSatisfy { $0.problem == nil })
        let same = try ContentQuestions.questions(fixes, typed: [RepairSamples.sheet: "new 1"], hasMacros: false)[0]
        #expect(same.names.allSatisfy { $0.problem == .taken })
    }

    @Test func theAdditionsAreThereOnlyWhenTheyAreTrue() throws {
        func additions(_ fix: ContentFix, macros: Bool = false) throws -> [RepairAddition] {
            try ContentQuestions.questions([fix], typed: [:], hasMacros: macros)[0].additions
        }
        // Excel writes the properties of the document anew: nothing to say
        #expect(
            try additions(RepairSamples.rename(mentions: [.documentProperties, .query, .macro]))
                == [
                    .mention(.macro, oldName: RepairSamples.longName),
                    .mention(.query, oldName: RepairSamples.longName),
                ])
        #expect(try additions(RepairSamples.fix(.argumentCount), macros: true) == [.formulaMacros])
        #expect(try additions(RepairSamples.fix(.argumentCount, recalculates: true)) == [.recalculates])
        #expect(try additions(RepairSamples.fix(.notNumberFormula, recalculates: true), macros: true).isEmpty)
        #expect(try additions(RepairSamples.fix(.mergeOverlap), macros: true).isEmpty)
    }
}
