import Foundation
import Testing
import XLCore

@testable import XLApp
@testable import XLReport

@Suite struct ContentPresenterTests {
    private func words(_ key: UIKey, _ language: ReportLanguage, _ arguments: TextArgument...) -> String {
        Localizer(language: language).string(key.rawValue, arguments)
    }

    private func choice(_ input: RepairInput, _ language: ReportLanguage = .ru) throws -> RepairChoiceScreen {
        guard case .choice(let screen)? = ContentPresenter(language: language).screen(input) else {
            throw Missing.screen
        }
        return screen
    }
    private func cannot(_ input: RepairInput, _ language: ReportLanguage = .ru) throws -> RepairCannotScreen {
        guard case .cannot(let screen)? = ContentPresenter(language: language).screen(input) else {
            throw Missing.screen
        }
        return screen
    }
    private func stopped(_ error: ContentError, _ language: ReportLanguage = .ru) throws -> SimpleStopped {
        let input = try RepairSamples.input(.failed(RepairSamples.many, error))
        guard case .stopped(let screen)? = ContentPresenter(language: language).screen(input) else {
            throw Missing.screen
        }
        return screen
    }
    private enum Missing: Error { case screen }

    // MARK: Checkboxes

    @Test func theFirstThreeCausesAndTheRestAsANumber() throws {
        let many = try choice(RepairSamples.input(.choosing(RepairSamples.many), accepted: []))
        #expect(many.title == "Excel может не открыть эту книгу" && many.lead.contains("7"))
        #expect(many.causes.count == 3 && many.moreCauses?.contains("4") == true)
        #expect(many.causes.allSatisfy { $0.text == nil })
        let one = try choice(RepairSamples.input(.choosing(RepairSamples.one), causes: 1))
        #expect(one.lead == words(.repairLeadOne, .ru) && one.moreCauses == nil && one.rows.count == 1)
    }

    /// Every kind of fix comes out in words, in both languages: no key and no number of an argument is left.
    @Test(arguments: ReportLanguage.allCases)
    func everyKindHasItsWords(language: ReportLanguage) throws {
        let list = ContentProposal(
            fixes: FixKind.allCases.filter { $0.mode == .repair }.map {
                RepairSamples.fix(
                    $0, recalculates: true,
                    mentions: ContentMention.Kind.allCases.map {
                        ContentMention(kind: $0, part: PartName(rawValue: "a"), count: 1)
                    })
            })
        let screen = try choice(RepairSamples.input(.choosing(list)), language)
        for row in screen.rows {
            for text in [row.title, row.text, row.spoken, row.list.title] + row.list.rows.map(\.spoken) {
                #expect(!text.isEmpty && !text.contains("ui.") && !text.contains("%"), "\(row.id): \(text)")
            }
        }
    }

    @Test func aRowSaysTheConsequenceAndWhatElseIsTrue() throws {
        let screen = try choice(RepairSamples.input(.choosing(RepairSamples.many), accepted: [.record]))
        let rows = screen.rows
        let record = try #require(rows.first { $0.id == .record })
        #expect(record.isOn && record.title.hasSuffix(": 3") && !rows[1].isOn)
        #expect(record.spoken.hasPrefix("Исправить ошибки в записи файла. ") && record.spoken.hasSuffix(": 3."))
        #expect(record.list.rows.count == 3 && !record.list.isInSight && record.list.save == nil)
        let rounding = try #require(rows.first { $0.id == .rounding })
        // of the whole copy: once, in sight, and not under the checkbox it comes with
        #expect(screen.also?.title == words(.repairAlso, .ru))
        #expect(screen.also?.lines == [words(.repairQAlsoRecalculates, .ru), words(.repairQAlsoFormulaMacros, .ru)])
        #expect(rounding.text == words(.repairQRoundingText, .ru))
        #expect(rounding.list.isInSight && rounding.list.rows[0].before == "=FLOOR(B2)")
        let sheet = try #require(rows.first { $0.id == .sheetName })
        #expect(sheet.text.contains("«\(RepairSamples.longName)»"))
        #expect(sheet.names.map(\.text) == [RepairSamples.shortName] && sheet.names[0].error == nil)
        let address = try #require(rows.first { $0.id == .address })
        #expect(address.list.rows[0].place == "Лист «Prices», E4:E9, ячеек: 6")
    }

    @Test func aLongTextHasItsLengthAndAllOfIt() throws {
        let rows = try choice(RepairSamples.input(.choosing(RepairSamples.many)), .en).rows
        let list = try #require(rows.first { $0.id == .longText }).list
        #expect(list.save != nil && list.rows[0].wholes.first?.text == RepairSamples.longText)
        #expect(list.rows[0].wholes.last?.text == String(RepairSamples.longText.prefix(32_767)))
        #expect(!list.rows[0].before.contains("terms") && list.rows[0].after.contains("…"))
        #expect(list.rows[0].spoken.count < 300)
    }

    /// What the row leaves out can be read before the tick, whatever kind of fix it is.
    @Test func nothingIsCutWithoutAWayToAllOfIt() throws {
        let formula = "=LET(\n" + (1...14).map { "a\($0),\($0)," }.joined(separator: "\n") + "\nFLOOR(a14))"
        let line = String(repeating: "x", count: 1_500)
        func row(_ kind: FixKind, _ before: String, _ after: String) throws -> RepairListRow {
            let list = ContentProposal(fixes: [RepairSamples.fix(kind, before: before, after: after)])
            let rows = try choice(RepairSamples.input(.choosing(list), accepted: []), .en).rows
            return try #require(rows.first?.list.rows.first)
        }
        let long = try row(.argumentCount, formula, formula + "+0")
        #expect(long.after.hasSuffix("\na9,9,\n\u{2026} (16)") && long.wholes.map(\.text) == [formula, formula + "+0"])
        let header = try row(.longHeader, line, "short")
        #expect(header.before.count == 1_001 && header.wholes.map(\.text) == [line] && header.after == "short")
        let small = try row(.argumentCount, "=FLOOR(A1)", "=FLOOR(A1,1)")
        #expect(small.wholes.isEmpty && small.after == "=FLOOR(A1,1)")
        // signs that drive a terminal or turn the text are taken out of the box too
        #expect(try row(.longHeader, line + "\u{202E}", "x").wholes[0].text == line + "\u{FFFD}")
    }

    /// Excel in Russian shows other words than the file has.
    @Test func formulasOfTheFileAreExplainedInRussian() throws {
        func hint(_ kind: FixKind, _ before: String, _ language: ReportLanguage) throws -> String? {
            let list = ContentProposal(fixes: [RepairSamples.fix(kind, before: before, after: "x")])
            return try choice(RepairSamples.input(.choosing(list), accepted: []), language).formulas?.items.compactMap(
                \.text
            ).joined(separator: " ")
        }
        #expect(try hint(.argumentCount, "FLOOR(A1)", .ru) == words(.repairListAsInFile, .ru))
        #expect(try hint(.nameWithoutSheet, "SUM($A$1,$C$1)", .ru) != nil)
        #expect(try hint(.nameWithoutSheet, "$B$2", .ru) == nil && hint(.longText, "=SUM(1)", .ru) == nil)
        #expect(try hint(.argumentCount, "FLOOR(A1)", .en) == nil)
    }

    /// What L2 holds a fix to is on the screen before the tick: at the place; for a place behind a disclosure or past the
    /// limit of the list, the checkbox says that it is there.
    @Test(arguments: ContentConsequence.allCases, ReportLanguage.allCases)
    func everyConsequenceIsOnTheScreen(_ consequence: ContentConsequence, _ language: ReportLanguage) throws {
        let said = Localizer(language: language).string("ui.google.at.\(consequence.rawValue)")
        #expect(!said.hasPrefix("ui."))
        func row(_ count: Int, at place: Int) throws -> RepairRow {
            let fixes = (0..<count).map {
                RepairSamples.fix(.arrayLiteral, $0, consequences: $0 == place ? [consequence] : [])
            }
            let input = try RepairSamples.input(.choosing(ContentProposal(fixes: fixes)), accepted: [])
            return try #require(try choice(input, language).rows.first)
        }
        let places = words(.googleQPlaces, language)
        let single = try row(1, at: 0)
        #expect(single.list.isInSight && single.list.rows[0].consequences == [said] && !single.text.contains(places))
        #expect(single.list.rows[0].spoken.hasSuffix(said))
        let several = try row(2, at: 1)
        #expect(several.list.rows.map(\.consequences) == [[], [said]] && several.text.hasSuffix(places))
        #expect(several.spoken.contains(places) && several.list.moreConsequences.isEmpty)
        let many = try row(RepairList.rowLimit + 2, at: RepairList.rowLimit + 1)
        #expect(many.list.rows.allSatisfy(\.consequences.isEmpty) && many.list.moreConsequences == [said])
        #expect(many.text.hasSuffix(places))
        #expect(try !row(2, at: 9).text.contains(places))
    }

    /// "The values stay the same" and "where the result may differ" do not stand together.
    @Test(arguments: ReportLanguage.allCases)
    func whatStaysTheSameDoesNotDiffer(_ language: ReportLanguage) throws {
        func row(_ consequence: ContentConsequence) throws -> RepairRow {
            let fixes = (0..<2).map {
                ContentFix(
                    id: FixID(.functionPrefix, $0 + 1), place: RepairSamples.cell($0 + 1, 1),
                    before: RepairSamples.content("UNIQUE(A1)"), after: RepairSamples.content("_xlfn.UNIQUE(A1)"),
                    loss: .none, consequences: [consequence], edits: [])
            }
            let input = try RepairSamples.input(.choosing(ContentProposal(fixes: fixes)), accepted: [])
            return try #require(try choice(input, language).rows.first)
        }
        let array = try row(.fixedArea)
        #expect(array.id == .record && array.text == words(.googleQRecordText, language))
        #expect(array.list.rows.allSatisfy { $0.consequences == [words(.googleAtFixedArea, language)] })
        // no fix has it, but if one does, the checkbox does not hide it
        #expect(try row(.blankIsZero).text.hasSuffix(words(.googleQPlaces, language)))
    }

    /// "Will be" is what the cell shows. What a number is, only the format of the cell knows, and the screen says so.
    @Test func aValueLooksAsInTheCell() throws {
        let text = { ContentValue.text(RepairSamples.content($0)) }
        func shown(
            _ values: [ContentValue], to last: Int? = nil, kind: FixKind = .frozenFormula, after: String? = "raw",
            _ language: ReportLanguage = .ru
        ) throws -> (after: String?, hint: String?) {
            let fix = RepairSamples.fix(
                kind, at: RepairSamples.cell(2, 3, to: last), before: "QUERY", after: after, values: values)
            let screen = try choice(
                RepairSamples.input(.choosing(ContentProposal(fixes: [fix])), accepted: []), language)
            return (screen.rows.first?.list.rows.first?.after, screen.rows.first?.list.hint)
        }
        let number = try shown([.number("25.300000000000001")])
        #expect(number.after == "25,3" && number.hint == words(.googleListNumbers, .ru))
        #expect(try shown([.number("25.300000000000001")], .en).after == "25.3")
        #expect(try shown([.number("46382")]).after == "46382")
        #expect(try shown([.number("1e-7")]).after == "1E-07")
        let truth = try shown([.boolean(true)])
        #expect(truth.after == "ИСТИНА" && truth.hint == nil)
        #expect(try shown([.boolean(false)], .en).after == "FALSE")
        #expect(try shown([.error("#N/A")]).after == "#Н/Д" && shown([.error("#N/A")], .en).after == "#N/A")
        #expect(try shown([text("Tea")]).after == "raw")
        let area = try shown([.number("1.5"), text(""), text("Tea"), .boolean(false)], to: 9)
        #expect(area.after == "1,5; \(words(.googleListEmptyText, .ru)); Tea; ЛОЖЬ; \u{2026}")
        #expect(try shown([.boolean(true), .boolean(false)], to: 3).after == "ИСТИНА; ЛОЖЬ")
        #expect(try shown([text(String(repeating: "x", count: 50))], to: 9).after?.count == 41 + 3)
        // the repair gives no kind of the value
        #expect(
            try shown([], kind: .badAddress, after: "46382").hint?.hasSuffix(words(.googleListNumbers, .ru)) == true)
    }

    @Test func aTextOnSeveralSheetsNamesThemAll() throws {
        let input = try RepairSamples.input(.choosing(RepairSamples.spread))
        let rows = try choice(input).rows
        let text = try #require(rows.first { $0.id == .longText }?.list.rows.first)
        #expect(text.place == "Лист «Prices», A1:A3, ячеек: 3")
        #expect(text.others?.title == "Ещё листов: 2")
        #expect(text.others?.places == ["Лист «Archive», B7", "Лист «Notes», B7"])
        let name = try #require(rows.first { $0.id == .localName }?.list.rows.first)
        #expect(name.others == nil && name.after.hasSuffix("\nSheet10!$B$2\n\u{2026} (14)"))
        #expect(name.after.split(separator: "\n").count == 11 && name.spoken.contains(name.after))
        let file = ContentPresenter(language: .ru).listFile(input)
        #expect(file.records.count == 2)
        #expect(name.wholes.map { $0.text.split(separator: "\n").count } == [14])
        // the saved list has every sheet
        #expect(file.records.contains { $0.contains { $0.hasSuffix("\nSheet13!$B$2\nSheet14!$B$2") } })
        #expect(
            file.records.contains {
                $0[0] == "Лист «Prices», A1:A3, ячеек: 3\nЛист «Archive», B7\nЛист «Notes», B7"
            })
    }

    @Test func aLongListIsCutAndCanBeSaved() throws {
        let input = try RepairSamples.input(.choosing(RepairSamples.numerous))
        let list = try choice(input).rows[0].list
        #expect(list.rows.count == 50 && list.more?.contains("70") == true && list.save != nil)
        let file = ContentPresenter(language: .ru).listFile(input)
        #expect(file.records.count == 120 && file.records.allSatisfy { $0.count == file.header.count })
        #expect(file.name == "Prices – список изменений")
    }

    @Test func theFileHasTheTextsWhole() throws {
        let file = ContentPresenter(language: .en).listFile(
            try RepairSamples.input(.repaired(RepairSamples.many, RepairSamples.report(RepairSamples.many))))
        let long = try #require(file.records.first { $0[1] == RepairSamples.longText })
        #expect(long[2].count == 32_767 && long[3] == words(.repairLossData, .en))
    }

    /// The list of the command line has the words of the screens.
    @Test(arguments: ReportLanguage.allCases)
    func theWordsOfTheKindsAreShared(language: ReportLanguage) {
        let content = ContentWording(language: language)
        for kind in FixKind.allCases {
            #expect(content.before(kind) == kind.beforeWords.map { words($0, language) }, "\(kind)")
            #expect(content.after(kind) == kind.afterWords.map { words($0, language) }, "\(kind)")
        }
        for loss in ContentLoss.allCases { #expect(content.loss(loss) == words(loss.words, language)) }
    }

    @Test func theSignatureComesFirst() throws {
        var input = try RepairSamples.input(.choosing(RepairSamples.one), isSigned: true)
        #expect(try choice(input).signature?.isOn == false)
        #expect(ContentPresenter(language: .ru).chrome(input)?.notice == words(.repairLeft, .ru, .integer(1)))
        input = try RepairSamples.input(.choosing(RepairSamples.one))
        #expect(try choice(input).signature == nil)
    }

    // MARK: The frame

    @Test func theButtonIsOffWithAReason() throws {
        let presenter = ContentPresenter(language: .ru)
        func chrome(_ accepted: Set<ConsentKind>?, name: String? = nil, cancelled: Bool = false) throws
            -> SimpleChromeModel
        {
            let input = try RepairSamples.input(
                .choosing(RepairSamples.many), accepted: accepted, sheetName: name, wasCancelled: cancelled)
            return try #require(presenter.chrome(input))
        }
        let none = try chrome([])
        #expect(none.primary?.title == "Починить книгу" && none.primary?.isEnabled == false)
        #expect(none.notice == words(.repairLeft, .ru, .integer(7)) && none.back?.action == .anotherBook)
        #expect(none.steps == SimpleStep.repairCases && none.spokenStep == "Шаг 2 из 4: Починка")
        // the name comes before the ticks
        let named = try chrome([], name: "Prices")
        #expect(named.notice == words(.repairNameTaken, .ru) && named.primary?.isEnabled == false)
        let ready = try chrome(nil)
        #expect(ready.notice == nil && ready.primary == SimpleButton(title: "Починить книгу", action: .next))
        #expect(try chrome(nil, cancelled: true).notice == words(.repairCancelled, .ru))
    }

    @Test func theFrameOfEveryState() throws {
        let presenter = ContentPresenter(language: .en)
        func chrome(_ state: RepairState) throws -> SimpleChromeModel? {
            presenter.chrome(try RepairSamples.input(state))
        }
        let working = RepairState.working(RepairSamples.many, RepairProgress(phase: .checking, fraction: 0.5))
        for state in [.listing, working] {
            let frame = try chrome(state)
            #expect(frame?.primary == nil && frame?.back?.action == .cancelWrite)
        }
        let blocked = try chrome(.blocked(RepairSamples.blocked))
        #expect(blocked?.primary?.action == .anotherBook && blocked?.back == nil)
        let failed = try chrome(.failed(RepairSamples.many, .proposalFailed(nil)))
        #expect(failed?.primary?.action == .back && failed?.back?.action == .anotherBook)
        #expect(try chrome(.failed(nil, .proposalFailed(nil)))?.primary?.action == .anotherBook)
        let changed = try chrome(.failed(RepairSamples.many, .execution(.sourceChanged)))
        #expect(changed?.primary?.action == .reopen && changed?.safeLine == words(.simpleCopyReadOnly, .en))
        let repaired = RepairState.repaired(RepairSamples.many, RepairSamples.report(RepairSamples.many))
        #expect(try chrome(repaired) == nil && presenter.screen(try RepairSamples.input(repaired)) == nil)
    }

    @Test func theWorkIsShown() throws {
        let state = RepairState.working(RepairSamples.many, RepairProgress(phase: .checking, fraction: 0.5))
        let screen = ContentPresenter(language: .ru).screen(try RepairSamples.input(state))
        #expect(
            screen
                == .working(
                    RepairWorking(
                        title: "Исправляем и проверяем…", note: words(.repairWorkingNote, .ru), fraction: 0.5)))
    }

    // MARK: No repair

    @Test func whatStandsInTheWay() throws {
        let screen = try cannot(RepairSamples.input(.blocked(RepairSamples.blocked)))
        #expect(screen.obstacles.count == 2 && screen.ours?.items.count == 1)
        #expect(screen.obstacles[0].title == "Имя таблицы похоже на адрес ячейки: Таблица «T1»")
        #expect(screen.obstacles[1].title.hasSuffix("Лист «Prices», D2:D40, ячеек: 39; Лист «Prices», E2"))
        #expect(screen.next == words(.repairCantNextOurs, .ru))
    }

    @Test func manyPlacesOfOneCause() throws {
        let list = ContentProposal(
            fixes: [],
            leftovers: (1...8).map { RepairSamples.leftover("A-09.tableName", at: RepairSamples.cell($0, 1)) })
        let screen = try cannot(RepairSamples.input(.blocked(list)), .en)
        #expect(screen.obstacles.count == 1 && screen.obstacles[0].title.hasSuffix(". More places: 3"))
        #expect(screen.ours == nil && screen.next == words(.repairCantNext, .en))
    }

    /// A sheet that is not read to the end, and cells of a sheet that is: two troubles with one code.
    @Test(arguments: ReportLanguage.allCases)
    func whatOfGoogleWasNotReadIsNamed(language: ReportLanguage) throws {
        let list = ContentProposal(
            fixes: [],
            leftovers: [
                RepairSamples.leftover(
                    "GSHEET-002.unreadableSheet", .unreadable,
                    at: .sheet(RepairSamples.sheet, name: RepairSamples.name("Prices"))),
                RepairSamples.leftover("GSHEET-002.unreadableSheet", .unreadable, at: RepairSamples.cell(2, 4, to: 9)),
            ])
        let shown = try cannot(RepairSamples.input(.blocked(list)), language).obstacles
        try #require(shown.count == 2)
        #expect(shown[0].title.hasPrefix(words(.googleCantSheetTitle, language) + ": "))
        #expect(shown[0].text == words(.googleCantSheetAdvice, language))
        #expect(shown[1].title.hasPrefix(words(.googleCantCellsTitle, language) + ": "))
        #expect(shown[1].title.contains("D2:D9") && shown[1].text == words(.googleCantCellsAdvice, language))
    }

    /// A cause the screens have no words for: those of "Problems", with our reason before its advice.
    @Test func aCauseWithoutWordsOfItsOwn() throws {
        func screen(_ code: String) throws -> SimpleItem {
            let list = ContentProposal(fixes: [], leftovers: [RepairSamples.leftover(code, .ambiguous)])
            return try cannot(RepairSamples.input(.blocked(list)), .en).obstacles[0]
        }
        let known = try screen("A-09.cause2")
        #expect(known.title == "Cause number 3 on the sheet “Prices”.")
        #expect(
            known.text == words(.repairCantAmbiguousAdvice, .en) + " Correct it in the program that made the workbook.")
        #expect(try screen("A-09.unheard").title == words(.repairTitle, .en))
    }

    @Test func tooManyPlaces() throws {
        let screen = try cannot(RepairSamples.input(.failed(RepairSamples.many, .tooManyEdits(600_000))))
        #expect(screen.obstacles.map(\.title) == [words(.repairCantTooMany, .ru)] && screen.ours == nil)
    }

    // MARK: Errors

    @Test func theCulpritIsNamedWithoutItsNumber() throws {
        func report(_ culprit: FixID?) -> ContentError {
            .contentCheckFailed(
                ContentL2Report(
                    checkedParts: 1, differences: 1,
                    failures: [ContentL2Failure(reason: .undeclared), .init(reason: .otherText, culprit: culprit)]))
        }
        #expect(
            try stopped(report(FixID(.fontSize, 0))).reason
                == words(.repairFailedAfter, .ru, .literal("Заменить неверный размер шрифта")))
        #expect(try stopped(report(nil)).reason == words(.repairFailedUnknown, .ru))
        #expect(try stopped(report(FixID(.cellFont, 9))).reason == words(.repairFailedUnknown, .ru))
    }

    /// Only a part that cannot be read: the file is damaged. With anything else beside it, it is a bug of ours.
    @Test(arguments: ReportLanguage.allCases)
    func anUnreadableFileIsNotABugOfOurs(language: ReportLanguage) throws {
        let unreadable = ContentL2Failure(reason: .unreadable, culprit: FixID(.fontSize, 0))
        for (failures, key) in [
            ([unreadable, .init(reason: .unreadable)], UIKey.repairFailedUnchecked),
            ([.init(reason: .unreadable), .init(reason: .undeclared)], .repairFailedUnknown),
            ([], .repairFailedUnknown),
        ] {
            let report = ContentL2Report(checkedParts: 1, differences: 0, failures: failures)
            #expect(try stopped(.contentCheckFailed(report), language).reason == words(key, language))
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theOtherErrors(language: ReportLanguage) throws {
        let code = FindingCode(rawValue: "A-09.emptyName")
        let expected: [(ContentError, UIKey)] = [
            (.auditFailed([.unreadable(nil), .causeRemains(code, count: 1)]), .repairFailedRemains),
            (.auditFailed([.unreadable(nil)]), .repairFailedUnchecked),
            (.proposalFailed(nil), .repairFailedList), (.consentMissing([.record]), .repairFailedList),
            (.nothingToFix, .repairFailedList), (.execution(.sourceChanged), .optimizeFailureSourceChanged),
        ]
        for (error, key) in expected {
            let screen = try stopped(error, language)
            #expect(screen.reason == words(key, language) && screen.title == words(.simpleCopyFailedTitle, language))
        }
        #expect(try stopped(.proposalFailed(nil), language).assurance == words(.simpleCopyFailedSafe, language))
    }

    // MARK: After the repair

    private func frame(_ notice: String? = nil) -> SimpleChromeModel {
        SimpleChromeModel(
            steps: SimpleStep.allCases, current: .permissions, isDone: false, spokenStep: "", safeLine: "safe",
            notice: notice, primary: SimpleButton(title: "Save", action: .save), back: nil)
    }

    @Test func theLaterStepsBelongToTheRepair() {
        let presenter = ContentPresenter(language: .ru)
        let asked = presenter.chrome(repaired: frame(), step: .permissions, asks: true)
        #expect(asked.steps == SimpleStep.repairCases && asked.spokenStep == "Шаг 3 из 4: Разрешения")
        #expect(asked.notice == words(.repairNotSaved, .ru) && asked.primary?.action == .save)
        #expect(presenter.chrome(repaired: frame("why"), step: .permissions, asks: true).notice == "why")
        let written = presenter.chrome(repaired: frame(), step: .copy, asks: false)
        #expect(written.steps == [.book, .repair, .copy] && written.notice == nil)
    }

    @Test func nothingToAsk() {
        let presenter = ContentPresenter(language: .ru)
        let sizes = SimpleSizes(sizes: "8 → 5", less: nil, spoken: "")
        #expect(
            presenter.ready(sizes: sizes).lines.map(\.text) == [
                words(.repairNotSaved, .ru), words(.repairReadyNothingMore, .ru),
            ])
        // much is left for the advanced view: that instead of "nothing else"
        #expect(
            presenter.ready(sizes: sizes, more: "more").lines.map(\.text) == [words(.repairNotSaved, .ru), "more"])
        let waiting = presenter.readyChrome(fileName: "Prices.xlsx", isChecking: true)
        #expect(waiting.primary?.isEnabled == false && waiting.notice == words(.optimizeHintChecking, .ru))
        let ready = presenter.readyChrome(fileName: "Prices.xlsx", isChecking: false)
        #expect(ready.primary?.isEnabled == true && ready.spokenStep == "Шаг 3 из 3: Копия")
    }

    @Test func theResultSaysWhatWasRepaired() throws {
        let presenter = ContentPresenter(language: .ru)
        func saved(_ lines: [SimpleLine], _ list: ContentProposal) throws -> SimpleSaved {
            presenter.saved(
                SimpleSaved(
                    title: "", fileName: "Prices (fixed).xlsx",
                    sizes: SimpleSizes(sizes: "", less: nil, spoken: ""), lines: lines,
                    details: SimpleDisclosure(title: "", items: [])),
                input: try RepairSamples.input(.repaired(list, RepairSamples.report(list))))
        }
        let values = SimpleLine(kind: .passed, text: words(.simpleCopyDoneValues, .ru))
        let source = SimpleLine(kind: .passed, text: words(.simpleCopyDoneSource, .ru))
        let excel = SimpleLine(text: words(.optimizeResultNotExcel, .ru))
        let macros = SimpleLine(text: words(.simpleCopyDoneMacros, .ru))

        let whole = try saved([values, source, excel, macros], RepairSamples.many)
        #expect(
            whole.lines.map(\.text) == [
                words(.repairDoneFixed, .ru, .integer(7)), words(.repairDoneSame, .ru),
                words(.repairDoneLongText, .ru), source.text, words(.repairDoneTry, .ru), macros.text,
            ])
        #expect(whole.repair?.list.rows.count == 9 && whole.repair?.list.save != nil)
        let warned = try saved([SimpleLine(kind: .warning, text: "differs"), source], RepairSamples.one)
        #expect(!warned.lines.contains { $0.text == words(.repairDoneSame, .ru) })
        #expect(warned.lines.contains { $0.kind == .warning })
    }

    /// Before the panel nothing says that there is a copy.
    @Test(arguments: ReportLanguage.allCases)
    func noCopyIsPromisedBeforeItIsSaved(language: ReportLanguage) throws {
        let presenter = ContentPresenter(language: language)
        let done = [words(.repairDoneTitle, language), words(.simpleCopyDoneSource, language)]
        let sizes = SimpleSizes(sizes: "", less: nil, spoken: "")
        let texts =
            presenter.ready(sizes: sizes).lines.map(\.text) + [presenter.ready(sizes: sizes).title]
            + [presenter.chrome(repaired: frame(), step: .permissions, asks: true).notice ?? ""]
            + (try choice(RepairSamples.input(.choosing(RepairSamples.many)), language).rows.map(\.text))
        for text in texts { #expect(!done.contains { text.contains($0) }, "\(text)") }
    }
}
