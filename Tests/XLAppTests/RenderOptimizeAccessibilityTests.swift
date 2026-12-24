import Foundation
import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 2.7 §7, T8: what VoiceOver is told in the optimization. `ImageRenderer` has no accessibility tree, so
// the words that the views hand to VoiceOver are checked here, where they are made; that they are heard in the
// order of the scenario (journal of design 2.7, T8) is checked by hand in T10.

@MainActor @Suite(.serialized) struct RenderOptimizeAccessibilityTests {
    @Test(arguments: ReportLanguage.allCases)
    func theStagesAreTheCasesOfThePhase(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()

        #expect(model.phase.stage == .plan)
        // the plan, the sheet and the panel speak for themselves
        #expect(OptimizeAnnouncement.words(for: model.phase, language: language) == nil)
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func aWriteItsResultAndItsErrorAreSaid(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let gate = Latch()
        let entered = Latch()
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx")) {
            Waiting(inner: $0, entered: entered, gate: gate)
        }
        let model = try #require(found)
        await model.settle()

        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await entered.wait()
        let writing = try #require(OptimizeAnnouncement.words(for: model.phase, language: language))
        #expect(model.phase.stage == .writing)
        #expect(writing == Localizer(language: language).t(.optimizeAnnounceWriting))

        await gate.open()
        await model.writeTask?.value
        let saved = try #require(OptimizeAnnouncement.words(for: model.phase, language: language))
        #expect(model.phase.stage == .result)
        #expect(!saved.contains("ui.") && saved.count > writing.count)

        model.backToPlan()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsm"))
        let failed = try #require(OptimizeAnnouncement.words(for: model.phase, language: language))
        #expect(model.phase.stage == .failed)
        #expect(failed.hasSuffix(".") && !failed.contains("ui."))
        // the error says that the original is whole: the words that matter most are not cut off
        let assurance = ExecutionFailurePresenter(language: language).presentation(.targetExtension).assurance
        #expect(failed.contains(assurance.hasSuffix(".") ? String(assurance.dropLast()) : assurance))
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func theTotalIsSaidOnlyWhenItIsExact(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        let source = PlanSource(name: "pos_calcchain.xlsx", size: 40_000)

        let exact = try #require(
            OptimizeAnnouncement.exactTotal(of: model.planScreen(source: source, language: language)))
        #expect(!exact.contains("ui.") && !exact.isEmpty)

        model.toggle(try #require(model.selection.first))  // the figure is a guess again until the dry run answers
        let rough = model.planScreen(source: source, language: language)
        #expect(rough?.total?.status != .exact)
        #expect(OptimizeAnnouncement.exactTotal(of: rough) == nil)
        #expect(OptimizeAnnouncement.exactTotal(of: nil) == nil)
        await model.settle()
        _ = session
    }

    @Test func clicksDoNotDrownInSpeech() {
        var throttle = AnnouncementThrottle()
        let start = Date(timeIntervalSince1970: 1_000)
        let answers = [0, 0.5, 1.9, 2, 3].map { throttle.allows(at: start.addingTimeInterval($0)) }

        // a refused one does not move the clock: 1.9 s is counted from the first, 3 s from the one at 2 s
        #expect(answers == [true, false, false, true, false])
    }

    /// A card is one element: its label names the operation, the consent it needs and the saving; its value is the state.
    @Test(arguments: ReportLanguage.allCases)
    func aCardIsOneElementWithAStateAndAMediumWarning(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("META-001/pos_printer_settings.xlsx"))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "pos_printer_settings.xlsx", size: 40_000), language: language))

        let consent = ReportText(language: language)(.optimizeCardNeedsConsent)
        for card in screen.cards {
            #expect(card.spoken.contains(card.title))
            #expect(card.spoken.contains(consent) == (card.risk == .medium), "\(card.spoken)")
            #expect(
                card.spokenState
                    == ReportText(language: language)(
                        card.isSelected ? .optimizeCardSelected : .optimizeCardNotSelected))
        }
        let medium = screen.cards.filter { $0.risk == .medium }
        #expect(!medium.isEmpty)
        for card in medium {
            // the warning is said with the card, not only drawn with ⚠
            let warning = try #require(card.warning)
            #expect(
                card.spoken.contains(
                    warning.replacingOccurrences(of: "⚠", with: "").trimmingCharacters(in: .whitespaces)))
        }
        _ = session
    }

    /// A banner is read with its kind: the shape and the colour of the symbol are not heard.
    @Test(arguments: ReportLanguage.allCases)
    func aBannerSaysItsKind(language: ReportLanguage) {
        let text = ReportText(language: language)
        let kinds: [PlanBanner.Kind] = [.error, .warning, .info]
        let words = Set(kinds.map { text($0.spokenKey) })

        #expect(words.count == kinds.count)
        #expect(words.allSatisfy { !$0.isEmpty && !$0.hasPrefix("ui.") })
    }

    @Test(arguments: ReportLanguage.allCases)
    func theWordsOfTheChecksAndTheCardsExist(language: ReportLanguage) {
        let text = ReportText(language: language)

        for key in [
            UIKey.optimizeA11yCards, .optimizeA11yCheckPassed, .optimizeA11yCheckFailed, .optimizeAnnounceWriting,
        ] {
            #expect(!text(key).isEmpty && !text(key).hasPrefix("ui."), "\(key)")
        }
        #expect(text(.optimizeA11yCheckPassed) != text(.optimizeA11yCheckFailed))
    }
}
