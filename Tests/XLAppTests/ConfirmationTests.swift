import AppKit
import Foundation
import SwiftUI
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

    // MARK: "Do not do this"

    @MainActor @Test func aDroppedItemLeavesTheSheet() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await planned("NAME-001/pos_groups_all.xlsx", in: folder)
        model.select([opportunityID("NAME-001.broken"), opportunityID("NAME-001.ordinary")], true)
        model.requestSave()
        #expect(OptimizeFlow.droppable(of: model) == [.definedNameRemoval, .plainNameRemoval])

        model.drop(.plainNameRemoval)
        guard case .confirming(let rest) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let sheet = ConfirmationPresenter(language: .en).presentation(of: rest, sheets: 0)
        #expect(sheet.items.map(\.confirmation) == [.definedNameRemoval])
        #expect(OptimizeFlow.droppable(of: model) == [.definedNameRemoval])
    }

    @MainActor @Test func aSignatureHasNoButton() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await planned("META-001/pos_printer_settings_signed.xlsx", in: folder)
        model.select(try printerOperations(model), true)
        model.requestSave()
        #expect(OptimizeFlow.droppable(of: model) == [.printerSettingsReset])

        model.drop(.printerSettingsReset)
        guard case .confirming([.signedPackage]) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(OptimizeFlow.droppable(of: model).isEmpty)
    }

    /// The panel is asked for by the task of the window, so the window's own modifier is hosted here: after the last
    /// item goes, it asks exactly once (0.4.0: the panel once did not come). The window is never shown, and the
    /// drop follows the request in one turn, so no sheet appears; the panel after a closing sheet is checked live.
    @MainActor @Test(.timeLimit(.minutes(1)))
    func theLastDropAsksForThePanelOnce() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, model) = try await planned("META-001/pos_printer_settings.xlsx", in: folder)
        let panel = StubPanel([folder.url.appending(path: "copy.xlsx")])
        let host = NSHostingView(rootView: Color.clear.modifier(OptimizeFlow(session: session, panel: panel)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        model.select(try printerOperations(model), true)

        model.requestSave()
        #expect(panel.requests.isEmpty)
        model.drop(.printerSettingsReset)
        #expect(!model.selection.isEmpty, "the LOW operations stay, so the copy is still offered")
        while panel.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        await model.writeTask?.value
        try await Task.sleep(for: .milliseconds(300))

        #expect(panel.requests.count == 1)
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        window.contentView = nil
    }

    /// With XLOPT_PLAN_SNAPSHOTS=<folder> the sheet with its buttons is written there, to be looked at.
    @MainActor @Test(arguments: ReportLanguage.allCases)
    func theSheetWithTheButtonsFitsTheSmallestWindow(language: ReportLanguage) throws {
        let asked: [WriteConfirmation] = [.printerSettingsReset, .signedPackage, .usedRangeChange]
        for (name, required) in [("three", asked), ("all", WriteConfirmation.allCases)] {
            let sheet = OptimizeConfirmSheet(
                presentation: ConfirmationPresenter(language: language).presentation(of: required, sheets: 3),
                text: ReportText(language: language), proceed: { _ in }, cancel: {},
                droppable: Set(required).subtracting([.signedPackage]))
            #expect(NSHostingView(rootView: sheet).fittingSize.height <= WindowMetrics.minimumHeight)
            guard let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] else { continue }
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let host = NSHostingView(rootView: sheet.background(Color(.windowBackgroundColor)))
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled],
                    backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
                let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: picture)
                try #require(picture.representation(using: .png, properties: [:]))
                    .write(to: URL(filePath: folder).appending(path: "drop-\(name)-\(language.rawValue)-\(theme).png"))
            }
        }
    }

    @MainActor private func planned(
        _ fixture: String, in folder: Workfolder
    ) async throws -> (AnalysisSession, OptimizationModel) {
        let (session, found) = await openedSession(try folder.copy(fixture))
        let model = try #require(found)
        await model.settle()
        return (session, model)
    }

    @MainActor private func printerOperations(_ model: OptimizationModel) throws -> Set<OpportunityID> {
        let found = try #require(model.proposal).opportunities
            .filter { $0.confirmations.contains(.printerSettingsReset) }.map(\.id)
        try #require(!found.isEmpty)
        return Set(found)
    }
}
