import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 7.2, section 9: the screens of the repair for a workbook of Google Sheets, in both languages, both themes and
// both window sizes: real books at every step, then lists longer than those books have.

/// Every kind of a replacement and the places to look at. The names and formulas are made up.
private enum GoogleSamples {
    static func fix(
        _ kind: FixKind, _ row: Int, _ before: String?, _ after: String?, to last: Int? = nil,
        loss: ContentLoss? = nil, consequences: Set<ContentConsequence> = [], values: [ContentValue] = []
    ) -> ContentFix {
        let formula = CellAddress(row: row, column: 3).map {
            ContentEdit(
                part: PartName(rawValue: "xl/worksheets/sheet1.xml"), site: .cell($0, .formula),
                operation: .setText(after ?? ""))
        }
        return ContentFix(
            id: FixID(kind, row), place: RepairSamples.cell(row, 3, to: last),
            before: before.map(RepairSamples.content),
            after: after.map(RepairSamples.content), loss: loss ?? RepairSamples.loss(of: kind), recalculates: true,
            consequences: consequences, values: values, edits: [formula].compactMap(\.self))
    }

    static func note(
        _ kind: ContentNote.Kind, _ reason: ContentNote.Reason, _ row: Int, _ formula: String?
    ) -> ContentNote {
        ContentNote(
            kind: kind, reason: reason, place: RepairSamples.cell(row, 5), formula: formula.map(RepairSamples.content))
    }

    static let fixes = [
        fix(.functionPrefix, 2, "MINIFS(C2:C70,B2:B70,\"A\")", "_xlfn.MINIFS(C2:C70,B2:B70,\"A\")"),
        fix(.missingArgument, 3, "ROUND(C2)", "ROUND(C2,0)", loss: ContentLoss.none),
        fix(.frozenResult, 4, nil, nil, to: 40),
        fix(
            .functionPrefix, 5, "UNIQUE(B2:B70)", "_xlfn.UNIQUE(B2:B70)", loss: .noticeable,
            consequences: [.letterCase]),
        fix(
            .sortOrder, 6, "SORT(A2:C70,2,FALSE)", "_xlfn._xlws.SORT(A2:C70,2,-1)",
            consequences: [.textOrder, .fixedArea]),
        fix(
            .arrayLiteral, 7, "SUM({A2:A9;A20:A29})", "SUM(_xlfn.VSTACK(A2:A9,A20:A29))",
            consequences: [.blankIsZero]),
        fix(
            .unsupportedFormula, 8, "INDEX(C2:C70)", nil, to: 40,
            values: [.number("10.5"), .number("46382"), .boolean(true), .text(RepairSamples.content("Tea"))]),
        fix(
            .frozenFormula, 9,
            "IFERROR(__xludf.DUMMYFUNCTION(\"QUERY(A2:C70,\"\"select A, sum(C) group by A\"\")\"),25.5)", "25.5",
            values: [.number("25.5")]),
        fix(
            .frozenError, 10, "IFERROR(__xludf.DUMMYFUNCTION(\"FILTER(A2:A70,B2:B70>9)\"),\"#N/A\")", "#N/A",
            values: [.error("#N/A")]),
    ]
    static let notes =
        (0..<8).map { note(.textFormat, .dependsOnLanguage, 2 + $0, "TEXT(A\(2 + $0),\"yyyy-mm-dd\")") } + [
            note(.image, .noEquivalent, 20, "IMAGE(\"https://example.com/logo.png\")"),
            note(.googleFunction, .noEquivalent, 21, "GOOGLEFINANCE(\"USDEUR\")"),
            note(.frozenFormula, .inUse, 22, nil),
        ]
    static let all = ContentProposal(fixes: fixes, notes: notes)
    /// The workbook has causes of a repair too.
    static let mixed = ContentProposal(
        fixes: [RepairSamples.fix(.mergeOverlap), RepairSamples.fix(.fontSize, before: "-1", after: "11")] + fixes,
        notes: notes)
}

extension RealRepairTests {
    @MainActor @Suite(.serialized) struct RenderGoogleTests {
        @Test(arguments: ReportLanguage.allCases)
        func theLists(language: ReportLanguage) throws {
            for (name, input) in [
                (
                    "choice",
                    try RepairSamples.input(
                        .choosing(GoogleSamples.all), accepted: [.record, .googleDifference], causes: 2,
                        language: language)
                ),
                (
                    "mixed", try RepairSamples.input(.choosing(GoogleSamples.mixed), causes: 3, language: language)
                ),
                (
                    "opens",
                    try RepairSamples.input(
                        .choosing(GoogleSamples.all), causes: 0, wasCancelled: true, language: language,
                        isOptional: true)
                ),
                (
                    "working",
                    try RepairSamples.input(
                        .working(GoogleSamples.all, RepairProgress(phase: .fixing, fraction: 0.6)), language: language)
                ),
            ] {
                #expect(input.mode == (name == "mixed" ? .repair : .adapt))
                try RepairMoment(input, language).draw("google-\(name)", expanded: name != "opens")
            }
        }

        /// The words of both, each for its own checkbox.
        @Test func oneListForBothTroubles() throws {
            let input = try RepairSamples.input(.choosing(GoogleSamples.mixed), causes: 3)
            let presenter = ContentPresenter(language: .en, mode: input.mode)
            let words = { (key: UIKey) in Localizer(language: .en).t(key) }
            guard case .choice(let choice)? = presenter.screen(input) else {
                Issue.record("no choice")
                return
            }
            #expect(
                choice.title == words(.repairTitle) && presenter.chrome(input)?.primary?.title == words(.repairStart))
            #expect(
                choice.rows.map(\.id)
                    == [.record, .fontSize, .googleDifference, .formulaRewritten, .formulaToValue, .errorValue])
            // the invisible changes of both are one checkbox: what the repair says, and what is true of the formulas
            #expect(choice.rows[0].text.hasPrefix(words(.repairQRecordText)))
            // two or three sentences: what is true of the copy stands over the checkboxes, the rest at the places
            #expect(
                choice.also?.lines
                    == [.repairQAlsoRecalculates, .googleQAlsoNewExcel, .repairQAlsoFormulaMacros].map(words))
            for row in choice.rows where row.id != .record && row.id != .fontSize {
                #expect(row.text.count { ".:".contains($0) } <= 5, "\(row.text)")
                #expect(!(choice.also?.lines ?? []).contains { row.text.contains($0) })
            }
            #expect(choice.rows[0].list.rows.count == 4 && choice.rows[1].text.hasPrefix(words(.repairQFontSizeText)))
            #expect(choice.rows[2].text.hasPrefix(words(.googleQDifferenceText)))
            #expect(choice.about != nil && choice.notes?.groups.map(\.places.count) == [5, 1, 1, 1])
            #expect(choice.notes?.groups[0].more?.contains("3") == true && choice.notes?.save != nil)
            let file = presenter.listFile(input)
            #expect(file.records.count == GoogleSamples.mixed.fixes.count + GoogleSamples.notes.count)
            #expect(file.records.allSatisfy { $0.count == file.header.count })
        }

        /// The answer of a formula is a value of Excel in the language of the reader.
        @Test func aRestoredErrorIsThatOfExcel() throws {
            let input = try RepairSamples.input(.choosing(GoogleSamples.all), causes: 0, isOptional: true)
            guard case .choice(let choice)? = ContentPresenter(language: .ru, mode: input.mode).screen(input) else {
                Issue.record("no choice")
                return
            }
            #expect(choice.rows.last?.list.rows.first?.after == "#Н/Д")
            #expect(choice.formulas?.items.contains { $0.text?.contains("_xlfn.") == true } == true)
        }

        @Test func theRoadOfRealBooks() async throws {
            let words = { (key: UIKey) in Localizer(language: .en).t(key) }
            func draw(_ walk: RepairWalk, _ name: String, expanded: Bool = false) throws {
                for language in ReportLanguage.allCases {
                    for size in simpleSizes {
                        for dark in [false, true] {
                            try drawSimple(
                                try walk.root(language),
                                "google-\(name)-\(language.rawValue)-\(Int(size.width))-\(dark ? "dark" : "light")",
                                size: size, dark: dark, expanded: expanded)
                        }
                    }
                }
            }
            let shown = try await RepairWalk("GSHEET-002/neg_shown_only.xlsx")
            await shown.model?.settle()
            shown.refresh()
            try draw(shown, "found")
            let first = try shown.root().shown
            guard case .found(let found) = first.screen else {
                Issue.record("no findings")
                return
            }
            // nothing to make smaller: the adaptation is what this step is for
            #expect(found.lines.map(\.kind) == [.warning] && found.problemAction == nil)
            #expect(first.chrome.primary == SimpleButton(title: words(.googleStart), action: .adapt))
            #expect(first.chrome.back == SimpleButton(title: words(.simpleAnother), action: .anotherBook))
            if shown.repair == nil { try shown.adapt() }
            shown.tickAll()
            try draw(shown, "chosen", expanded: true)
            try await shown.makeCorrected()
            try draw(shown, "ready")
            _ = try await shown.save()
            try draw(shown, "saved", expanded: true)
            await shown.finish()

            let smaller = try await RepairWalk("GSHEET-002/pos_frozen_values.xlsx", edit: RepairWalk.withLongComment)
            await smaller.model?.settle()
            smaller.refresh()
            try draw(smaller, "found-smaller")
            await smaller.finish()

            let twice =
                #"</sheetData><mergeCells count="2"><mergeCell ref="D1:E1"/><mergeCell ref="D1:E1"/></mergeCells>"#
            let later = try await RepairWalk(
                "GSHEET-002/pos_frozen_errors.xlsx", edit: { $0.replacing("</sheetData>", with: twice) })
            try draw(later, "repair-only")
            await later.finish()

            let blocked = try await RepairWalk("GSHEET-002/neg_sort_computed.xlsx")
            try draw(blocked, "cannot")
            await blocked.finish()

            let both = try await RepairWalk("MIXED-001/pos_two_modules.xlsx")
            try draw(both, "both", expanded: true)
            await both.finish()

            let closed = try await RepairWalk("GSHEET-002/pos_missing_argument.xlsx")
            try draw(closed, "closed")
            await closed.finish()
        }

        /// The entry of the advanced view: under the findings about other programs, and only while there is an offer.
        @Test func theReportOffersTheAdaptation() async throws {
            let walk = try await RepairWalk("GSHEET-002/pos_frozen_values.xlsx", mode: .advanced)
            let result = try #require(walk.session?.result)
            let context = RepairContext(model: try #require(walk.session?.adaptation), open: {}, ordinary: walk.model)
            #expect(RepairOffer.title(context) == .googleStart)
            for language in ReportLanguage.allCases {
                let screen = ReportPresenter(language: language).screen(result)
                let topic = try #require(screen.problems.first { $0.topic == .compatibility })
                // a button by every finding it answers for, and none by "The workbook was downloaded from Google Sheets"
                let view = ProblemsView(
                    topics: [topic], notes: [], text: ReportText(language: language), adaptation: context)
                #expect(topic.rows.map { view.road($0) != nil } == topic.rows.map { $0.finding.severity != .info })
                #expect(topic.rows.contains { view.road($0) != nil } && topic.rows.allSatisfy { !$0.isRepairable })
                let section = ReportSectionContent(
                    screen: screen, section: .findings, text: ReportText(language: language), adaptation: context)
                try drawSimpleEverywhere(ScrollView { section }, "google-report-\(language.rawValue)")
            }
            await walk.finish()
        }
    }
}
