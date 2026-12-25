import Foundation
import Testing
import XLCore
import XLModules

@testable import XLReport

enum ContentSample {
    static let formula = "=SECRET(A0)"
    static let oldName = "A name of a sheet that is far too long"
    private static let sheet = SheetKey.tabIndex(0)

    private static func name(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .userName) }
    private static func content(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .content) }
    private static func cells(_ row: Int, to last: Int? = nil) -> ContentPlace {
        .cells(
            sheet: sheet, name: name("Цены"),
            range: CellArea(firstRow: row, firstColumn: 2, lastRow: last ?? row, lastColumn: 2),
            count: (last ?? row) - row + 1)
    }

    static let fixes = [
        ContentFix(id: FixID(.mergeOverlap, 0), place: cells(14, to: 20), loss: .none, edits: []),
        ContentFix(
            id: FixID(.badAddress, 0), place: cells(3), before: content(formula), after: content("42"),
            loss: .formula, edits: []),
        ContentFix(
            id: FixID(.longSheetName, 0), place: .sheet(sheet, name: name(oldName)), before: name(oldName),
            after: name("Short"), loss: .noticeable,
            mentions: [ContentMention(kind: .macro, part: .contentTypes, count: 2)], edits: []),
        ContentFix(id: FixID(.nameLostSheet, 0), place: .name(name("*Rate*")), loss: .alreadyLost, edits: []),
    ]

    static func report(
        _ fixes: [ContentFix] = fixes, corrected: Int64 = 1_010_000, isPassed: Bool = true
    ) throws -> ContentRepairReport {
        let l1 = L1Report(failures: [], partsChecked: 9, duration: Fixed1(rounding: 0))
        let failures = isPassed ? [] : [ContentL2Failure(reason: .undeclared)]
        let id = OpportunityID(rawValue: "PKG-001")
        return try ContentRepairReport(
            repair: ContentReport(
                mode: .repair, fixes: fixes, sourceSize: 1_000_000, correctedSize: corrected, sourceSHA256: "aa",
                correctedSHA256: "bb", askedToRecalculate: true, removedCalculationChain: true, l1: l1,
                l2: ContentL2Report(checkedParts: 9, differences: fixes.count, failures: failures)),
            copySize: 800_000,
            optimization: OptimizationReport(
                xloptVersion: "0", outcome: .written, format: FormatInfo(verdict: .spreadsheet),
                policy: OptimizationPolicyEntry(
                    verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                    confirmationsGranted: []),
                selected: [id],
                opportunities: [
                    OptimizationEntry(
                        id: id, risk: .low, confirmations: [], selected: true, heuristic: nil, estimate: nil,
                        actual: 209_000, verdict: .saves)
                ],
                sizes: OptimizationSizes(before: 1_000_000, after: 800_000, overhead: -9_000), sourceSHA256: "aa",
                l1: OptimizationL1(l1), codecs: "zlib", parts: [], findings: []))
    }
}

@Suite struct ContentRepairReportTests {
    private func markdown(_ report: ContentRepairReport, _ language: ReportLanguage = .ru) -> String {
        ContentRepairRenderer(language: language).render(report, redaction: testRedaction(.userJSON))
    }

    @Test func theRepairAndTheOperationsStandApart() throws {
        let report = try ContentSample.report()
        #expect(report.sizes.repairSaved == -10_000 && report.sizes.operationsSaved == 210_000)
        #expect(report.sizes.repairSaved + report.sizes.operationsSaved == report.sizes.saved)
        let words = Localizer(language: .ru)
        let text = markdown(report)
        #expect(text.contains("Починка: +" + words.byteCount(10_000)))
        #expect(text.contains("Операции: \u{2212}" + words.byteCount(209_000)))
        #expect(text.contains("дескрипторы): \u{2212}" + words.byteCount(1_000)))
        #expect(markdown(try ContentSample.report(corrected: 990_000)).contains("Починка: \u{2212}"))
    }

    @Test(arguments: ReportLanguage.allCases)
    func noTextOfTheWorkbookIsInTheReport(language: ReportLanguage) throws {
        let report = try ContentSample.report()
        let json = String(
            decoding: try ReportExport.document(
                report, redaction: testRedaction(.userJSON), topics: ProblemCatalog.topics),
            as: UTF8.self)
        for text in [markdown(report, language), json] {
            #expect(!text.contains("SECRET") && text.contains("B14:B20") && text.contains("Short"))
            #expect(text.contains(ContentSample.oldName))
        }
        // not even as a hash
        #expect(!json.contains("\"content\""))
        // the interface profile, all in clear, never leaves
        #expect(
            !ContentRepairRenderer(language: language)
                .render(report, redaction: Redaction(profile: .interface, key: nil)).contains("SECRET"))
    }

    @Test func aCorpusReportHidesTheNames() throws {
        let text = ContentRepairRenderer(language: .en).render(
            try ContentSample.report(), redaction: testRedaction(.corpus))
        #expect(!text.contains("Цены") && !text.contains("Short") && !text.contains(ContentSample.oldName))
    }

    @Test func thePlacesAreUnderTheirCheckboxes() throws {
        let text = markdown(try ContentSample.report())
        #expect(text.contains("### Ошибки в записи файла: 1") && text.contains("### Места, где что-то уже пропало: 1"))
        #expect(text.contains("что теряется: Прежняя формула") && text.contains("новое имя «Short»"))
        #expect(text.contains("В макросах есть старое имя листа"))
        #expect(text.contains("\\*Rate\\*"))
        #expect(text.contains("Кроме перечисленных мест (4)"))
        // what the check of the operations says about "the source" is not true of the opened workbook
        #expect(!text.contains(Localizer(language: .ru).string("md.optimize.l2.notNeeded")))
        #expect(!markdown(try ContentSample.report(isPassed: false)).contains("Кроме перечисленных мест"))
    }

    @Test func theOtherSheetsOfAFixAreNamed() throws {
        let place = ContentSample.fixes[1].place
        let fix = ContentFix(
            id: FixID(.mergeOverlap, 0), place: place, alsoAt: Array(repeating: place, count: 7), loss: .none,
            edits: [])
        let report = try ContentSample.report([fix])
        #expect(report.groups[0].fixes[0].alsoAt.count == 7)
        let text = markdown(report)
        #expect(text.contains("Лист «Цены», B3; Лист «Цены», B3") && text.contains("; Ещё листов: 2"))
    }

    /// What is lost follows from the loss of the fix, whatever its kind and its cell.
    @Test(arguments: ReportLanguage.allCases)
    func theLossIsTheWordOfTheFix(language: ReportLanguage) throws {
        let words = ContentWording(language: language)
        let all = ContentLoss.allCases.map(words.loss)
        #expect(Set(all).count == all.count)
        // another formula stays as well as a value: the word promises neither
        #expect(words.loss(ContentLoss.formula) == (language == .ru ? "Прежняя формула" : "The original formula"))
        for kind in FixKind.allCases {
            let losses = ContentLoss.allCases.filter { kind.consent(for: $0) != nil }
            #expect(!losses.isEmpty, "\(kind)")
            for loss in losses {
                let fix = ContentFix(id: FixID(kind, 0), place: ContentSample.fixes[1].place, loss: loss, edits: [])
                let line = try #require(
                    markdown(try ContentSample.report([fix]), language).split(separator: "\n")
                        .first { $0.contains("B3") })
                let row = ContentListFile([ContentListRow(fix)], of: "x", language: language).records[0]
                #expect(row[3] == words.loss(loss), "\(kind)")
                for other in ContentLoss.allCases where other != .none {
                    #expect(
                        line.contains(TextSafety.markdown(words.loss(other))) == (other == loss), "\(kind) \(line)")
                }
            }
        }
    }

    @Test func aLongListIsCutInMarkdownOnly() throws {
        let fixes = (0..<60).map { index in
            ContentFix(
                id: FixID(.mergeOverlap, index), place: ContentSample.fixes[0].place, loss: .none, edits: [])
        }
        let report = try ContentSample.report(fixes)
        #expect(report.fixCount == 60 && markdown(report).contains("И ещё мест: 10"))
    }

    @Test(arguments: ReportLanguage.allCases)
    func everyCheckboxHasItsHeading(language: ReportLanguage) {
        for consent in ConsentKind.allCases {
            #expect(
                Localizer(language: language).hasText(for: "md.repair.group." + ContentRepairRenderer.key(consent)),
                "\(consent)")
        }
    }
}
