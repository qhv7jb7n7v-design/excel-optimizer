import Testing
import XLCore
import XLReport

@testable import XLApp

@Suite struct ConfirmationTests {
    @Test(arguments: ReportLanguage.allCases)
    func everyConfirmationHasATitleAndATextInBothLanguages(language: ReportLanguage) {
        let presentation = ConfirmationPresenter(language: language).presentation(
            of: WriteConfirmation.allCases, sheets: 3)

        #expect(presentation.items.map(\.confirmation) == WriteConfirmation.allCases.sorted())
        #expect(planRawKeys(in: presentation) == [])
        for item in presentation.items {
            #expect(!item.title.isEmpty && !item.text.isEmpty)
        }
    }

    @Test func theTwoLanguagesDiffer() {
        let ru = ConfirmationPresenter(language: .ru).presentation(of: [.signedPackage], sheets: 0)
        let en = ConfirmationPresenter(language: .en).presentation(of: [.signedPackage], sheets: 0)

        #expect(ru.items.first?.title == "Цифровая подпись")
        #expect(en.items.first?.title == "Digital signature")
    }

    @Test func theSheetCountGoesIntoThePrinterText() {
        let presenter = ConfirmationPresenter(language: .ru)
        let item = presenter.presentation(of: [.printerSettingsReset], sheets: 12).items.first

        #expect(item?.text.contains("на листах: 12") == true)
    }

    @Test func continueNeedsEveryCheckbox() {
        let presentation = ConfirmationPresenter(language: .en).presentation(
            of: [.printerSettingsReset, .signedPackage, .signedPackage], sheets: 1)

        #expect(presentation.items.count == 2)
        #expect(!presentation.isComplete(granted: []))
        #expect(!presentation.isComplete(granted: [.signedPackage]))
        #expect(presentation.isComplete(granted: [.signedPackage, .printerSettingsReset]))
        #expect(ConfirmationPresenter(language: .en).presentation(of: [], sheets: 0).isEmpty)
    }

    @Test func nothingIsAskedForALowRiskSelection() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let presentation = ConfirmationPresenter(language: .en).presentation(
            proposal: book.proposal, selection: book.proposal.defaultSelection)

        #expect(presentation.isEmpty)
    }
}
