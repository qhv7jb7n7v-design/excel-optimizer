import Foundation
import Testing
import XLCore
import XLModules
import XLPackage
import XLReport

@testable import XLApp

@Suite struct PlanPresenterTests {
    private static let languages = ReportLanguage.allCases

    // MARK: Before the dry run

    @Test(arguments: languages)
    func calcChainPlanBeforeTheDryRun(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let screen = PlanPresenter(language: language).screen(await book.input())

        #expect(screen.availability == .plan)
        #expect(planRawKeys(in: screen) == [])
        let chain = try #require(screen.cards.first { $0.id == opportunityID("PKG-003") })
        #expect(chain.isSelected && chain.isEnabled)
        #expect(chain.risk == .low && chain.riskLabel.isEmpty && screen.riskText == nil)
        #expect(chain.title == Localizer(language: language).t(.optimizeOpPkg003Title))
        #expect(chain.summary != nil)
        #expect(chain.figure.isApproximate && chain.figure.text.hasPrefix("≈"))
        let total = try #require(screen.total)
        #expect(total.status == .rough)
        #expect(total.sizesText.contains("≈"))
        #expect(total.statusText == (language == .ru ? "примерно" : "approximately"))
        #expect(screen.canSave && screen.saveHint == nil)
        #expect(screen.signedNote == nil)
    }

    @Test func sourceLineHasTheNameAndTheSize() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let ru = PlanPresenter(language: .ru).screen(await book.input())
        let en = PlanPresenter(language: .en).screen(await book.input())

        #expect(ru.sourceLine.hasPrefix("Исходный файл: pos_calcchain.xlsx · "))
        #expect(ru.sourceLine.hasSuffix("не изменяется"))
        #expect(en.sourceLine.hasPrefix("Original file: pos_calcchain.xlsx · "))
        #expect(en.sourceLine.contains("\u{A0}") && !en.sourceLine.contains("%"))
    }

    // MARK: Exact figures

    @Test(arguments: languages)
    func exactFiguresComeFromTheEstimates(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let all = Set(book.proposal.opportunities.map(\.id))
        let full = try await book.session.estimate(all)
        let chosen = try await book.session.estimate(book.proposal.defaultSelection)
        let screen = PlanPresenter(language: language).screen(
            await book.input(status: .exact, chosen: chosen, separate: measured(full)))

        let total = try #require(screen.total)
        #expect(total.status == .exact)
        #expect(total.resultSize == chosen.resultSize && total.sourceSize == chosen.sourceSize)
        #expect(total.savedBytes == chosen.saved)
        #expect(total.statusText == (language == .ru ? "✓ точно" : "✓ exact"))
        #expect(total.savedText.hasPrefix("\u{2212}"))
        for card in screen.cards where card.isSelected {
            let share = try #require(chosen.savings.first { $0.id == card.id })
            #expect(card.figure.bytes == share.bytes && !card.figure.isApproximate && !card.figure.isIfSelected)
            #expect(card.figure.text == "\u{2212}" + Localizer(language: language).byteCount(share.bytes))
        }
        #expect(planRawKeys(in: screen) == [])
    }

    @Test func anUncheckedCardShowsItsShareOfTheFullPlan() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let chain = opportunityID("PKG-003")
        let full = try await book.session.estimate(Set(book.proposal.opportunities.map(\.id)))
        let screen = PlanPresenter(language: .en).screen(
            await book.input(selection: [], separate: measured(full)))

        let card = try #require(screen.cards.first { $0.id == chain })
        #expect(!card.isSelected && card.figure.isIfSelected && !card.figure.isApproximate)
        #expect(card.figure.bytes == full.savings.first { $0.id == chain }?.bytes)
        #expect(card.spoken.contains("if selected"))
        #expect(card.spokenState == "not selected")
        // nothing is selected: no total, the button is off and says why
        #expect(screen.total == nil && !screen.canSave)
        #expect(screen.saveHint == "Select at least one operation.")
    }

    @Test func anEstimateOfAnotherSelectionIsRefining() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let stale = try await book.session.estimate([opportunityID("PKG-003")])
        let others = book.proposal.opportunities.map(\.id).filter { $0 != opportunityID("PKG-003") }
        try #require(!others.isEmpty)
        let screen = PlanPresenter(language: .en).screen(
            await book.input(selection: Set(others), status: .exact, chosen: stale))

        #expect(screen.total?.status == .refining)
        #expect(screen.total?.statusText == "refining…")
        #expect(screen.cards.filter(\.isSelected).allSatisfy { $0.figure.isApproximate || $0.figure.bytes == nil })
    }

    @Test func aFailedDryRunStillAllowsSaving() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let screen = PlanPresenter(language: .ru).screen(await book.input(status: .unavailable))

        #expect(screen.total?.statusText == "оценка недоступна")
        #expect(screen.canSave)
    }

    @Test func nothingToGainOfTheExactEstimateSwitchesTheButtonOff() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let size = try #require(book.size)
        let selection = Set([opportunityID("PKG-003")])
        let flat = try SavingsEstimateSample.noChange(of: selection, sourceSize: size)
        let screen = PlanPresenter(language: .en).screen(
            await book.input(selection: selection, status: .exact, chosen: flat))

        #expect(!screen.canSave)
        #expect(screen.saveHint?.hasPrefix("Nothing to optimize") == true)
    }

    // MARK: Not offered

    @Test(arguments: languages)
    func anOpportunityWithoutGainIsNotOffered(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let size = try #require(book.size)
        let useless = opportunityID("PKG-003")
        let full = try nothingToGainEstimate([useless.rawValue], sourceSize: size)
        let screen = PlanPresenter(language: language).screen(await book.input(separate: measured(full)))

        #expect(PlanPresenter.notOffered(measured(full)) == [useless])
        #expect(!screen.cards.contains { $0.id == useless })
        let note = try #require(screen.notOffered.first)
        #expect(note.code == "PKG-003")
        #expect(note.text.contains(language == .ru ? "выигрыша нет" : "no gain"))
        #expect(planRawKeys(in: screen) == [])
        // the selection does not count it
        #expect(screen.total.map { $0.status } != nil || screen.cards.allSatisfy { !$0.isSelected })
    }

    /// One list under the cards: what will not be done first, every line with a number of its own.
    @Test(arguments: languages)
    func whatStaysIsOneList(language: ReportLanguage) async throws {
        let book = try await PlannedBook("META-001/neg_printer_settings_shared.xlsx")
        let size = try #require(book.size)
        let useless = try #require(book.proposal.opportunities.first).id
        let full = try nothingToGainEstimate([useless.rawValue], sourceSize: size)
        let screen = PlanPresenter(language: language).screen(await book.input(separate: measured(full)))

        try #require(!screen.notDone.isEmpty && !screen.notOffered.isEmpty)
        #expect(screen.kept.map(\.text) == (screen.notDone + screen.notOffered).map(\.text))
        #expect(screen.kept.map(\.code) == (screen.notDone + screen.notOffered).map(\.code))
        #expect(screen.kept.map(\.id) == Array(1...screen.kept.count))
    }

    /// Every operation of the app has a name for its card: other than that of the reports, in both languages,
    /// without the words of the file format.
    @Test(arguments: languages)
    func theCardsAreNamedByWhatTheyDo(language: ReportLanguage) {
        let presenter = PlanPresenter(language: language)
        let ids = [
            "PKG-001", "PKG-003", "META-001.thumbnail", "META-001.printerSettings", "RANGE-001", "RANGE-001.noData",
            "RANGE-002", "RANGE-003", "STYLE-002", "STYLE-003", "LINK-001",
        ]
        let titles = ids.map { presenter.cardTitle(opportunityID($0)) }
        #expect(Set(titles).count == ids.count && planRawKeys(in: titles) == [])
        for (id, title) in zip(ids, titles) {
            #expect(title != presenter.localizer.string("md.optimize.opname.\(id)"), "\(id)")
            for word in [id, "calcChain", "пакет", "package"] { #expect(!title.contains(word), "\(title)") }
        }
        // an operation without a name of its own keeps that of the reports
        #expect(
            presenter.cardTitle(opportunityID("NAME-001.broken"))
                == presenter.localizer.string("md.optimize.opname.NAME-001.broken"))
    }

    // MARK: Risk, confirmations, signature

    @Test(arguments: languages)
    func aMediumCardIsNotSelectedAndWarns(language: ReportLanguage) async throws {
        let book = try await PlannedBook("META-001/pos_printer_settings.xlsx")
        let screen = PlanPresenter(language: language).screen(await book.input())

        let printer = try #require(screen.cards.first { $0.id == opportunityID("META-001.printerSettings") })
        #expect(printer.risk == .medium && !printer.isSelected)
        #expect(printer.riskLabel == Localizer(language: language).t(.optimizeCardNeedsConsent))
        #expect(printer.spoken.contains(printer.riskLabel))
        #expect(screen.riskText == nil)  // it is not selected
        let chosen = PlanPresenter(language: language).screen(await book.input(selection: [printer.id]))
        #expect(chosen.riskText == Localizer(language: language).t(.optimizeSelectionConsent))
        let warning = try #require(printer.warning)
        #expect(warning.contains(language == .ru ? "драйвера принтера" : "Printer driver"))
        #expect(printer.spoken.contains(warning))
        // LOW before MEDIUM
        let risks = screen.cards.map(\.risk)
        #expect(risks == risks.sorted())
        #expect(planRawKeys(in: screen) == [])
    }

    @Test func theSheetCountOfThePrinterWarningIsTheNumberOfDeletedParts() async throws {
        let book = try await PlannedBook("META-001/pos_printer_settings.xlsx")
        let printer = try #require(
            book.proposal.opportunities.first { $0.id == opportunityID("META-001.printerSettings") })
        let deleted = printer.changeSet.changes.count { $0.action == .delete }
        try #require(deleted > 0)

        let sheets = Set([printer.id])
        #expect(book.proposal.printerSheetCount(for: sheets) == deleted)
        let items = ConfirmationPresenter(language: .en).presentation(proposal: book.proposal, selection: sheets).items
        let item = try #require(items.first { $0.confirmation == .printerSettingsReset })
        #expect(item.text.contains("sheets: \(deleted)"))
    }

    @Test func aSignedBookAsksForTheSignatureWhateverIsSelected() async throws {
        let book = try await PlannedBook("PKG-001/pos_signed.xlsx")
        let recompression = Set([opportunityID("PKG-001")])

        #expect(book.proposal.requiredConfirmations(for: recompression) == [.signedPackage])
        for language in Self.languages {
            let screen = PlanPresenter(language: language).screen(await book.input(selection: recompression))
            #expect(screen.signedNote != nil)
            #expect(planRawKeys(in: screen) == [])
        }
    }

    @Test func iterativeCalculationAsksForItsConfirmation() async throws {
        let book = try await PlannedBook("PKG-003/neg_iterate.xlsx")
        let chain = try #require(book.proposal.opportunities.first { $0.confirmations.contains(.iterativeCalculation) })

        #expect(!chain.selectedByDefault || chain.risk == .low)
        #expect(book.proposal.requiredConfirmations(for: [chain.id]).contains(.iterativeCalculation))
        let screen = PlanPresenter(language: .ru).screen(await book.input(selection: [chain.id]))
        let card = try #require(screen.cards.first { $0.id == chain.id })
        #expect(card.warning?.contains("Итеративный расчёт") == true)
    }

    // MARK: Banners

    @Test func aDamagedSourceLocksThePlan() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let parts = [PartName(zipEntryName: "xl/workbook.xml"), PartName(zipEntryName: "xl/styles.xml")].compactMap {
            $0
        }
        let ru = PlanPresenter(language: .ru).screen(await book.input(integrity: .damaged(parts)))
        let en = PlanPresenter(language: .en).screen(await book.input(integrity: .damaged(parts)))

        #expect(ru.isLocked && !ru.canSave)
        #expect(ru.cards.allSatisfy { !$0.isEnabled })
        let banner = try #require(ru.banners.first)
        #expect(banner.kind == .error)
        #expect(banner.text.hasPrefix("Файл повреждён: контрольные суммы 2 частей не совпадают."))
        #expect(banner.details == parts.map { $0.rawValue })
        #expect(en.banners.first?.text.hasPrefix("The file is damaged: the checksums of 2 parts do not match.") == true)
    }

    @Test func theFirstCheckOfTheSourceHoldsTheButton() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let screen = PlanPresenter(language: .ru).screen(await book.input(integrity: .checking))

        #expect(screen.isLocked && !screen.canSave)
        #expect(screen.saveHint == "Проверяем исходный файл…")
        #expect(screen.banners.isEmpty)
    }

    @Test(arguments: languages)
    func anAddInHasNoPlan(language: ReportLanguage) async throws {
        let book = try await PlannedBook("F-01/pos_xlam_addin.xlam")
        let screen = PlanPresenter(language: language).screen(await book.input())

        guard case .unavailable(let banner) = screen.availability else {
            Issue.record("the add-in has a plan")
            return
        }
        #expect(
            banner.text
                == (language == .ru ? "Надстройку можно только анализировать." : "An add-in can only be analyzed."))
        #expect(!banner.details.isEmpty)
        #expect(screen.cards.isEmpty && screen.total == nil && !screen.canSave && screen.isLocked)
        #expect(planRawKeys(in: screen) == [])
    }

    @Test(arguments: languages)
    func anAnalysisOnlyBookSaysSo(language: ReportLanguage) async throws {
        let book = try await PlannedBook("F-01/pos_xlsx_backslash_names.xlsx")
        let screen = PlanPresenter(language: language).screen(await book.input())

        guard case .unavailable(let banner) = screen.availability else {
            Issue.record("a book with backslash names has a plan")
            return
        }
        #expect(banner.text.hasPrefix(language == .ru ? "Только анализ" : "Analysis only"))
        #expect(banner.kind == .info && !banner.details.isEmpty)
    }

    /// The banner of a module that failed names what it would have offered; its code is in the details.
    @Test(arguments: languages)
    func aFailedModuleIsNamedByItsOperations(language: ReportLanguage) async throws {
        let words = Localizer(language: language)
        let modules: [(id: String, titles: [UIKey])] = [
            ("PKG-003", [.optimizeOpPkg003Title]), ("NAME-001", [.optimizeNamesTitle]),
            ("META-001", [.optimizeOpMeta001ThumbnailTitle, .optimizeOpMeta001PrinterSettingsTitle]),
            ("RANGE-001", [.optimizeOpRange001Title, .optimizeOpRange001NoDataTitle]),
        ]
        for module in modules {
            let failing = FailingOptimizer(id: ModuleID(rawValue: module.id))
            let partly = try await PlannedBook(
                "PKG-003/pos_calcchain.xlsx", optimizers: [failing, PackageRecompression()])
            let whole = try await PlannedBook("PKG-003/pos_calcchain.xlsx", optimizers: [failing])
            let plan = PlanPresenter(language: language).screen(await partly.input())
            guard
                case .unavailable(let nothing) = PlanPresenter(language: language).screen(await whole.input())
                    .availability
            else {
                Issue.record("a plan without operations")
                return
            }
            for banner in [try #require(plan.banners.first), nothing] {
                #expect(module.titles.allSatisfy { banner.text.contains(words.t($0)) }, "\(banner.text)")
                #expect(!banner.text.contains(module.id), "\(banner.text)")
                #expect(banner.details == [words.t(.findingsCode) + ": " + module.id])
            }
        }
    }

    // MARK: Findings

    @Test(arguments: languages)
    func findingsOfTheOptimizersAreWhatIsNotDone(language: ReportLanguage) async throws {
        let book = try await PlannedBook("META-001/neg_printer_settings_shared.xlsx")
        let screen = PlanPresenter(language: language).screen(await book.input())

        let note = try #require(screen.notDone.first { $0.code == "META-001.printerSettingsPresent" })
        #expect(!note.text.isEmpty && !note.text.hasPrefix("finding."))
        #expect(!note.objects.isEmpty)
        #expect(planRawKeys(in: screen) == [])
    }

    // MARK: Numbers

    @Test(arguments: [
        (Int64(100), Int64(74), "−26 %"), (Int64(1_000_000), Int64(999_800), "< 1 %"), (Int64(100), Int64(100), "0 %"),
        (Int64(100), Int64(110), "+10 %"),
    ])
    func percentIsWholeAndSigned(source: Int64, result: Int64, expected: String) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let all = Set([opportunityID("PKG-003")])
        let estimate = try SavingsEstimateSample.make(
            selected: all, sourceSize: source, resultSize: result)
        let screen = PlanPresenter(language: .ru).screen(
            await book.input(selection: all, status: .exact, chosen: estimate))

        let text = try #require(screen.total?.savedText)
        #expect(text.hasSuffix("(" + expected.replacingOccurrences(of: " ", with: "\u{A0}") + ")"))
    }
}

/// `SavingsEstimate` has no public initializer: its `Codable` form makes one.
enum SavingsEstimateSample {
    static func make(selected: Set<OpportunityID>, sourceSize: Int64, resultSize: Int64) throws -> SavingsEstimate {
        let ids = selected.sorted().map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let saved = sourceSize - resultSize
        let savings = selected.sorted().map {
            "{\"id\":\"\($0.rawValue)\",\"bytes\":\(saved),\"verdict\":\"\(saved > 0 ? "saves" : "nothingToGain")\"}"
        }.joined(separator: ",")
        let json = """
            {"selected":[\(ids)],"sourceSize":\(sourceSize),"resultSize":\(resultSize),"savings":[\(savings)],\
            "overhead":0,"parts":[],"becameZip64":false}
            """
        return try JSONDecoder().decode(SavingsEstimate.self, from: Data(json.utf8))
    }

    static func noChange(of selected: Set<OpportunityID>, sourceSize: Int64) throws -> SavingsEstimate {
        try make(selected: selected, sourceSize: sourceSize, resultSize: sourceSize)
    }
}

// MARK: Support (shared with the other tests of the plan)

/// A workbook of the fixtures with the proposals of the optimizers of 0.2 (the real ones, not stubs).
struct PlannedBook {
    let url: URL
    let session: OptimizationSession
    let proposal: PlanProposal
    let size: Int64?

    init(_ path: String, optimizers: [any Optimizer] = ModuleCatalog.optimizers02) async throws {
        url = AnalysisFixtures.url(path)
        let result = try await RunnerService().run(url) { _ in }
        guard let preflight = result.preflight else { throw PlannedBookError.noPackage(path) }
        size = result.file.size
        session = OptimizationSession(preflight: preflight, optimizers: optimizers, sourceURL: url)
        proposal = await session.proposals()
    }

    /// The input of the screen; `selection` is the default one unless said otherwise.
    func input(
        selection: Set<OpportunityID>? = nil, status: PlanEstimateStatus = .rough, chosen: SavingsEstimate? = nil,
        separate: [OpportunityID: PlanSeparate] = [:], selected alone: PlanAmount? = nil, gross: PlanAmount? = nil,
        integrity: PlanIntegrity = .sound, counts: [OpportunityID: [OptimizationCount]] = [:]
    ) async -> PlanInput {
        let selected = selection ?? proposal.defaultSelection
        return PlanInput(
            proposal: proposal, source: PlanSource(name: url.lastPathComponent, size: size), selection: selected,
            status: status, chosen: chosen, separate: separate, selected: alone, gross: gross,
            heuristic: await session.heuristic(selection: selected), integrity: integrity, counts: counts)
    }
}

private struct FailingOptimizer: Optimizer {
    let id: ModuleID

    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        throw PlannedBookError.noPackage(id.rawValue)
    }
}

enum PlannedBookError: Error { case noPackage(String) }

/// The shares of a dry run as the measured savings alone.
func measured(_ estimate: SavingsEstimate) -> [OpportunityID: PlanSeparate] {
    Dictionary(
        uniqueKeysWithValues: estimate.savings.map {
            ($0.id, PlanSeparate(bytes: max(0, $0.bytes), isMeasured: true, isApproximate: false))
        })
}

func opportunityID(_ raw: String) -> OpportunityID { OpportunityID(rawValue: raw) }

/// What a refused dry run says for an opportunity that saves nothing (`SavingsEstimate` is `Codable`).
func nothingToGainEstimate(_ ids: [String], sourceSize: Int64) throws -> SavingsEstimate {
    let savings = ids.map { "{\"id\":\"\($0)\",\"bytes\":0,\"verdict\":\"nothingToGain\"}" }.joined(separator: ",")
    let selected = ids.map { "\"\($0)\"" }.joined(separator: ",")
    let json = """
        {"selected":[\(selected)],"sourceSize":\(sourceSize),"resultSize":\(sourceSize),"savings":[\(savings)],\
        "overhead":0,"parts":[],"becameZip64":false}
        """
    return try JSONDecoder().decode(SavingsEstimate.self, from: Data(json.utf8))
}

/// Every string of a value at any depth: a catalog key that leaked to the screen is one of them.
func planStrings(of value: Any) -> [String] {
    if let string = value as? String { return [string] }
    return Mirror(reflecting: value).children.flatMap { child in
        child.label == "id" || child.label == "code" ? [] : planStrings(of: child.value)
    }
}

func planRawKeys(in value: Any) -> [String] {
    planStrings(of: value).filter { text in
        ["ui.", "md.", "finding.", "module."].contains { text.hasPrefix($0) } || text.contains("<hidden>")
    }
}
