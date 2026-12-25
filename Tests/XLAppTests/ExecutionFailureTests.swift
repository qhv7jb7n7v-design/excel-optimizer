import Foundation
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

@Suite struct ExecutionFailureTests {
    private static let languages = ReportLanguage.allCases
    private static let part = PartName(rawValue: "xl/worksheets/sheet1.xml")

    /// One value for every case of `ExecutionError`. The presenter's `switch` has no `default`, so a new case
    /// does not compile until it has words; the count below says this list followed.
    private static func samples() async throws -> [ExecutionError] {
        let report = try await ReportSample.report()
        let failed = L1Report(
            failures: [
                L1Failure(.opcIntegrity, .brokenRelationship, subjects: [.part(part)]),
                L1Failure(.partCRC, .crcMismatch),
            ], partsChecked: 3, duration: Fixed1(rounding: 0))
        return [
            .blocked([.addIn, .crcMismatchInSource]),
            .confirmationMissing([.signedPackage]),
            .plan(.unknownOpportunity(OpportunityID(rawValue: "PKG-001"))),
            .targetIsSource, .targetExists, .targetNotRegularFile,
            .diskFull(needed: 52_000_000, available: 3_000_000),
            .io(errno: 5),
            .sourceChanged,
            .validationFailed(failed),
            .semanticsChanged(
                L2Report(sheetsChecked: 1, differences: [L2Difference(part: part, check: .content, row: 5)])),
            .cancelled,
            .sourceNotWritable,
            .partNotInSource(part),
            .sourcePartUnreadable(part),
            .replacementDirectoryUnavailable,
            .unwritable(reason: "a part of 4 GiB"),
            .nothingToGain(report),
            .rewriteLengthChanged(part),
            .rewriteFailed(part, .unparseable),
            .auditFailed([RewriteAuditFailure(code: "residue", part: part, count: 2)]),
        ]
    }

    @Test func theListCoversEveryCaseOfExecutionError() async throws {
        #expect(try await Self.samples().count == 21)
    }

    @Test(arguments: languages)
    func everyErrorHasWordsAndSaysThatTheOriginalIsNotChanged(language: ReportLanguage) async throws {
        let presenter = ExecutionFailurePresenter(language: language)
        let original = language == .ru ? "Исходный файл не изменён." : "The original file is not changed."
        let notSaved = language == .ru ? "Копия не сохранена." : "The copy is not saved."
        for error in try await Self.samples() {
            let shown = presenter.presentation(OptimizeFailure.execution(error))
            #expect(!shown.title.isEmpty && !shown.body.isEmpty && !shown.actionLabel.isEmpty, "\(error)")
            #expect(planRawKeys(in: shown) == [], "\(error)")
            #expect(shown.assurance.hasPrefix(original), "\(error)")
            if case .nothingToGain = error {
                #expect(!shown.assurance.contains(notSaved))  // there is nothing to save
            } else {
                #expect(shown.assurance.hasSuffix(notSaved), "\(error)")
            }
            #expect(shown.spoken.contains(shown.body))
            #expect(shown.title == presenter.presentation(error: error).title)
        }
    }

    @Test func theTwoLanguagesDiffer() async throws {
        for error in try await Self.samples() {
            let ru = ExecutionFailurePresenter(language: .ru).presentation(error: error)
            let en = ExecutionFailurePresenter(language: .en).presentation(error: error)
            #expect(ru.body != en.body && ru.title != en.title, "\(error)")
        }
    }

    @Test(arguments: languages)
    func theActionLeadsWhereTheDesignSays(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        #expect(presenter.presentation(error: .targetIsSource).action == .chooseTargetAgain)
        #expect(presenter.presentation(error: .targetExists).action == .chooseTargetAgain)
        #expect(presenter.presentation(error: .targetNotRegularFile).action == .chooseTargetAgain)
        #expect(presenter.presentation(error: .replacementDirectoryUnavailable).action == .chooseTargetAgain)
        #expect(presenter.presentation(error: .sourceChanged).action == .reopenSource)
        #expect(presenter.presentation(error: .confirmationMissing([.signedPackage])).action == .confirmAgain)
        #expect(presenter.presentation(error: .diskFull(needed: 2, available: 1)).action == .chooseTargetAgain)
        #expect(presenter.presentation(error: .io(errno: 5)).action == .backToPlan)
        #expect(presenter.presentation(error: .cancelled).action == .backToPlan)
        #expect(presenter.presentation(error: .blocked([.addIn])).action == .backToPlan)
    }

    @Test(arguments: languages)
    func theTargetErrorsOfTheModelHaveWords(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        let extensionError = presenter.presentation(.targetExtension)
        let source = presenter.presentation(.targetIsSource)
        #expect(extensionError.action == .chooseTargetAgain && source.action == .chooseTargetAgain)
        #expect(extensionError.body != source.body)
        #expect(extensionError.body.contains(language == .ru ? "расширение" : "extension"))
        #expect(planRawKeys(in: extensionError) == [] && planRawKeys(in: source) == [])
        #expect(source.assurance.hasSuffix(language == .ru ? "Копия не сохранена." : "The copy is not saved."))
    }

    @Test(arguments: languages)
    func figuresAndCodesAreInTheirPlaces(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        let localizer = Localizer(language: language)
        let full = presenter.presentation(error: .diskFull(needed: 52_000_000, available: 3_000_000))
        #expect(
            full.body.contains(localizer.byteCount(52_000_000)) && full.body.contains(localizer.byteCount(3_000_000)))

        let disk = presenter.presentation(error: .io(errno: 5))
        #expect(
            disk.details.count == 1 && disk.details[0].contains("5") && disk.details[0].contains("Input/output error"))

        let blocked = presenter.presentation(error: .blocked([.addIn, .crcMismatchInSource]))
        #expect(blocked.details.count == 2 && planRawKeys(in: blocked) == [])
    }

    @Test(arguments: languages)
    func aDifferenceIsListedBySheetAndRow(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        func details(_ differences: [L2Difference]) -> [String] {
            presenter.presentation(
                error: .semanticsChanged(L2Report(sheetsChecked: 1, differences: differences))
            ).details
        }
        for check in L2Check.allCases {
            let whole = details([L2Difference(part: Self.part, check: check)])
            let row = details([L2Difference(part: Self.part, check: check, row: 1_234)])
            #expect(whole.count == 1 && row.count == 1 && whole != row)
            #expect(whole[0].contains(Self.part.rawValue) && !whole[0].contains("ui.optimize"))
            #expect(row[0].contains(language == .ru ? "строка 1" : "row 1") && !row[0].contains("ui.optimize"))
        }
        let many = details((1...150).map { L2Difference(part: Self.part, check: .content, row: $0) })
        #expect(many.count == 21 && many.last?.contains("130") == true)
    }

    @Test(arguments: languages)
    func aFailedCheckIsListedByNameAndReason(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        let report = L1Report(
            failures: [L1Failure(.opcIntegrity, .brokenRelationship, subjects: [.part(Self.part)])], partsChecked: 3,
            duration: Fixed1(rounding: 0))
        let shown = presenter.presentation(error: .validationFailed(report))
        #expect(shown.details.count == 1)
        let line = shown.details[0]
        #expect(line.contains(ResultWording(language: language).label(.opcIntegrity)))
        #expect(line.contains(Self.part.rawValue))
        #expect(!line.contains("brokenRelationship") && !line.contains("opcIntegrity"))
        #expect(shown.body.contains(language == .ru ? "ошибка SheetSlim" : "error of SheetSlim"))
    }

    @Test(arguments: languages)
    func aSourceRewrittenInPlaceIsSaidToBeChangedNotAnErrorOfTheProgram(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        let source = L1Report(
            failures: [L1Failure(.sourceUnchanged, .digestDiffers)], partsChecked: 3, duration: Fixed1(rounding: 0))
        let shown = presenter.presentation(error: .validationFailed(source))
        let changed = presenter.presentation(error: .sourceChanged)
        #expect(shown.action == .reopenSource)
        #expect(shown.title == changed.title && shown.body == changed.body)
        #expect(!shown.body.contains(language == .ru ? "ошибка SheetSlim" : "error of SheetSlim"))

        // a failure of the result next to it is still the program's
        let mixed = L1Report(
            failures: [
                L1Failure(.opcIntegrity, .brokenRelationship, subjects: [.part(Self.part)]),
                L1Failure(.sourceUnchanged, .digestDiffers),
            ], partsChecked: 3, duration: Fixed1(rounding: 0))
        #expect(presenter.presentation(error: .validationFailed(mixed)).action == .backToPlan)
    }

    // MARK: another copy after a refusal (О-5)

    private static func refused(_ suspects: [String]) -> ExecutionError {
        .semanticsChanged(
            L2Report(
                sheetsChecked: 1, differences: [L2Difference(part: part, check: .content)],
                suspects: suspects.map { OpportunityID(rawValue: $0) }))
    }

    private static func ids(_ names: String...) -> Set<OpportunityID> {
        Set(names.map { OpportunityID(rawValue: $0) })
    }

    @Test(arguments: languages)
    func oneSuspectIsNamedAndCanBeLeftOut(language: ReportLanguage) {
        let presenter = ExecutionFailurePresenter(language: language)
        let one = presenter.presentation(error: Self.refused(["RANGE-002"]))
        #expect(
            one.suspectTitles == [PlanPresenter(language: language).cardTitle(OpportunityID(rawValue: "RANGE-002"))])
        #expect(one.retry == .without([OpportunityID(rawValue: "RANGE-002")]))
        #expect(one.retry?.selection(from: Self.ids("PKG-001", "RANGE-002")) == Self.ids("PKG-001"))
        #expect(one.action == .backToPlan, "the way back stays")

        // the groups of names are one card, and go together
        let names = presenter.presentation(error: Self.refused(["NAME-001.broken", "NAME-001.external"]))
        #expect(names.suspectTitles == [language == .ru ? "Неиспользуемые имена" : "Unused defined names"])
        #expect(
            names.retry?.selection(from: Self.ids("LINK-001", "NAME-001.broken", "NAME-001.external"))
                == Self.ids("LINK-001"))
    }

    @Test func severalSuspectsOrNoneLeaveTheCompression() {
        let presenter = ExecutionFailurePresenter(language: .en)
        let several = presenter.presentation(error: Self.refused(["RANGE-001", "RANGE-003"]))
        #expect(several.suspectTitles.count == 2 && several.retry == .compressionOnly)
        let none = presenter.presentation(error: Self.refused([]))
        #expect(none.suspectTitles.isEmpty && none.retry == .compressionOnly)
        #expect(none.retry?.selection(from: Self.ids("RANGE-001")) == Self.ids("PKG-001"))
    }

    @Test func aRetryIsNotFollowedByAnotherGuess() {
        let presenter = ExecutionFailurePresenter(language: .en)
        let error = Self.refused(["RANGE-001"])
        let failure = OptimizeFailure.execution(error)
        #expect(presenter.presentation(failure, isRetry: true).retry == .compressionOnly)
        // nothing would be left without the one suspect
        #expect(presenter.presentation(failure, selected: Self.ids("RANGE-001")).retry == .compressionOnly)
        #expect(
            presenter.presentation(failure, selected: Self.ids("PKG-001", "RANGE-001")).retry
                == .without([OpportunityID(rawValue: "RANGE-001")]))
        // the compression alone was refused: there is nothing smaller to offer
        #expect(presenter.presentation(failure, selected: Self.ids("PKG-001"), isRetry: true).retry == nil)
    }

    @Test func aFailureOfThePackageNamesNobody() {
        let presenter = ExecutionFailurePresenter(language: .en)
        let report = L1Report(
            failures: [L1Failure(.opcIntegrity, .brokenRelationship, subjects: [.part(Self.part)])], partsChecked: 3,
            duration: Fixed1(rounding: 0))
        let shown = presenter.presentation(error: .validationFailed(report))
        #expect(shown.suspectTitles.isEmpty && shown.retry == .compressionOnly)
        #expect(
            presenter.presentation(error: .validationFailed(report), selected: Self.ids("PKG-001")).retry == nil)
    }

    @Test func onlyAFailedCheckOffersAnotherCopy() async throws {
        let presenter = ExecutionFailurePresenter(language: .en)
        for error in try await Self.samples() {
            let isCheck =
                switch error {
                case .validationFailed, .semanticsChanged: true
                default: false
                }
            let shown = presenter.presentation(error: error)
            #expect((shown.retry != nil) == isCheck && shown.suspectTitles.isEmpty, "\(error)")
        }
        let source = L1Report(
            failures: [L1Failure(.sourceUnchanged, .digestDiffers)], partsChecked: 3, duration: Fixed1(rounding: 0))
        #expect(presenter.presentation(error: .validationFailed(source)).retry == nil)
    }
}

enum ReportSample {
    /// A real report: the cheapest book that has something to write.
    static func report() async throws -> ExecutionReport {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let selection = book.proposal.defaultSelection
        return try await book.session.execute(
            selection, granted: Set(book.proposal.requiredConfirmations(for: selection)),
            to: .replacementDirectory(folder.appending(path: "copy.xlsx")), progress: NoExecutionProgress())
    }
}
