import AppKit
import Foundation
import Testing
import XLReport

@testable import XLApp

// Small findings of the review of 0.2 (M-16, M-18, M-19, M-20).

@MainActor
@Suite struct OptimizeSmallFixesTests {
    /// M-18: a link `book.xlsx` to a file `book` without an extension: the copy is named `.xlsx` by `CopyTarget`
    /// and the model accepts exactly that, so "choose again" does not lead into the same refusal.
    @Test func theCopyExtensionIsOneRuleForTheTargetAndTheModel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let plain = folder.url.appending(path: "book")
        try FileManager.default.copyItem(at: AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"), to: plain)
        let link = folder.url.appending(path: "book.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: plain)
        let (session, found) = await openedSession(link)
        let model = try #require(found)
        await model.settle()
        let target = try #require(session.copyTarget)

        #expect(target.fileExtension == "xlsx")
        #expect(target.defaultName.hasSuffix(".xlsx"))
        let place = folder.url.appending(path: "copy.xlsx")
        try target.check(place)  // the panel's check accepts it …
        model.requestSave()
        model.save(to: place)  // … and so does the model
        if case .failed(.targetExtension) = model.phase { Issue.record("the model refused the extension") }
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: place.path))
    }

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
