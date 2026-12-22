import AppKit
import Foundation
import Testing
import XLReport

@testable import XLApp

// Small findings of the review of 0.2 (M-16, M-19, M-20).

@MainActor
@Suite struct OptimizeSmallFixesTests {
    /// M-19: no target to name the copy by → back to the plan, not a wait for a panel that never comes.
    @Test func withoutATargetTheModelGoesBackToThePlan() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let panel = StubPanel([])

        await OptimizeFlow.chooseTarget(model: model, target: nil, panel: panel, language: .en)

        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(panel.requests.isEmpty)
    }

    /// M-16: the panel belongs to the main window, not to the key window, which may be the closing sheet.
    @Test func thePanelIsAttachedToTheMainWindowNotToTheClosingSheet() {
        func window() -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let main = window()
        let sheet = window()
        let other = window()

        #expect(AppSavePanel.parentWindow(main: main, key: sheet) === main)
        #expect(AppSavePanel.parentWindow(main: nil, key: other) === other)
        #expect(AppSavePanel.parentWindow(main: nil, key: nil) == nil)
    }

    /// M-20: the way out of "not enough space" is another place, not the plan.
    @Test func aFullDiskOffersAnotherPlace() {
        for language in ReportLanguage.allCases {
            let shown = ExecutionFailurePresenter(language: language).presentation(
                error: .diskFull(needed: 10, available: 1))
            #expect(shown.action == .chooseTargetAgain)
        }
    }
}
