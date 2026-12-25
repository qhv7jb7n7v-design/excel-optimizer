import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
import XLReport

@testable import XLApp

private typealias Locator = OpenWorkbookLocator

/// An Excel that answers what the test says and remembers the questions.
private final class FakeExcel: Sendable {
    let questions = Mutex<[Locator.Property]>([])

    @MainActor func locator(
        running: Bool = true, permission: Int = 0, name: Locator.Answer = .text("/Users/a/Книга.xlsx"),
        saved: Locator.Answer = .flag(true)
    ) -> OpenWorkbookLocator {
        Locator(
            isInstalled: { true }, process: { running ? 42 : nil }, permission: { _ in permission },
            ask: { process, property in
                #expect(process == 42 && !Thread.isMainThread)
                self.questions.withLock { $0.append(property) }
                return property == .fullName ? name : saved
            }, startupVolume: { "Macintosh HD" })
    }
}

@MainActor @Suite struct OpenWorkbookLocatorTests {
    private let book = URL(filePath: "/Users/a/Книга.xlsx")

    @Test func thePathAndTheUnsavedChanges() async {
        #expect(
            await FakeExcel().locator().find() == .success(OpenWorkbook(file: book, changes: .none)))
        #expect(
            await FakeExcel().locator(saved: .flag(false)).find()
                == .success(OpenWorkbook(file: book, changes: .unsaved)))
        // not worth a refusal, but it is said
        #expect(
            await FakeExcel().locator(saved: .error(-1712)).find()
                == .success(OpenWorkbook(file: book, changes: .unknown)))
    }

    @Test func nothingIsAskedWithoutExcelOrPermission() async {
        let excel = FakeExcel()
        #expect(await excel.locator(running: false).find() == .failure(.notRunning))
        #expect(await excel.locator(permission: -1743).find() == .failure(.denied))
        #expect(excel.questions.withLock { $0.isEmpty })
    }

    @Test func everyFailureIsTold() async {
        func fails(_ name: Locator.Answer) async -> Locator.Failure? {
            guard case .failure(let failure) = await FakeExcel().locator(name: name).find() else { return nil }
            return failure
        }
        #expect(await fails(.nothing) == .noWorkbook)
        #expect(await fails(.error(-1728)) == .noWorkbook)
        #expect(await fails(.error(-1712)) == .noAnswer)
        #expect(await fails(.error(-1743)) == .denied)
        #expect(await fails(.text("Книга1")) == .neverSaved)
        #expect(await fails(.text("https://d.docs.live.net/1/a.xlsx")) == .online)
        #expect(await fails(.error(-50)) == .failed(code: -50))
        // Excel runs, and the system says there is no such process: the sandbox hides it
        #expect(await fails(.error(-600)) == .failed(code: -600))
    }

    /// What Excel 16.118.1 answered on 25.12.2026 in the four states.
    @Test func theAnswersOfARealExcel() async {
        // no workbook: "missing value" for both, and no error
        #expect(await FakeExcel().locator(name: .nothing, saved: .nothing).find() == .failure(.noWorkbook))
        // never saved: a bare name, and "saved" is true, so only the missing path tells
        #expect(await FakeExcel().locator(name: .text("Книга1"), saved: .flag(true)).find() == .failure(.neverSaved))
        for saved in [true, false] {
            #expect(
                await FakeExcel().locator(saved: .flag(saved)).find()
                    == .success(OpenWorkbook(file: book, changes: saved ? .none : .unsaved)))
        }
    }

    @Test func anExcelThatQuitInBetweenIsNotRunning() async {
        var alive = [pid_t?.some(42), nil]
        var locator = FakeExcel().locator(name: .error(-609))
        locator.process = { alive.removeFirst() }
        #expect(await locator.find() == .failure(.notRunning))
    }

    @Test(arguments: [
        ("/Users/a/б: в.xlsx", "/Users/a/б: в.xlsx"),
        ("Macintosh HD:Users:a:б/в.xlsx", "/Users/a/б:в.xlsx"),
        ("USB 1:книги:a.xlsx", "/Volumes/USB 1/книги/a.xlsx"),
        ("file:///Users/a/b%20c.xlsx", "/Users/a/b c.xlsx"),
    ])
    func everySpellingOfAPathIsRead(name: String, path: String) throws {
        let file = try Locator.place(name, startupVolume: "Macintosh HD").get()
        #expect(file.path(percentEncoded: false) == path)
    }

    // MARK: The event

    /// "Get data" of one property of the active workbook, by the codes of Excel.sdef.
    @Test func theOnlyEventIsAQuestion() throws {
        for (property, code) in [(Locator.Property.fullName, "1773"), (.saved, "1842")] {
            let event = Locator.question(property, to: 42)
            #expect(event.eventClass == Locator.code("core") && event.eventID == Locator.code("getd"))
            let what = try #require(event.paramDescriptor(forKeyword: Locator.code("----")))
            #expect(what.descriptorType == Locator.code("obj "))
            #expect(what.forKeyword(Locator.code("seld"))?.typeCodeValue == Locator.code(code))
            let workbook = try #require(what.forKeyword(Locator.code("from")))
            #expect(workbook.descriptorType == Locator.code("obj "))
            #expect(workbook.forKeyword(Locator.code("seld"))?.typeCodeValue == Locator.code("1172"))
            #expect(workbook.forKeyword(Locator.code("from"))?.descriptorType == Locator.code("null"))
        }
    }

    @Test func theRepliesAreRead() {
        func answer(_ value: NSAppleEventDescriptor?, _ key: String = "----") -> Locator.Answer {
            let reply = NSAppleEventDescriptor(
                eventClass: Locator.code("aevt"), eventID: Locator.code("ansr"), targetDescriptor: nil, returnID: 1,
                transactionID: 0)
            if let value { reply.setParam(value, forKeyword: Locator.code(key)) }
            return Locator.answer(reply)
        }
        #expect(answer(.init(string: "/a/б.xlsx")) == .text("/a/б.xlsx"))
        #expect(answer(.init(boolean: true)) == .flag(true))
        #expect(answer(.init(boolean: false)) == .flag(false))
        #expect(answer(.init(typeCode: Locator.code("msng"))) == .nothing)
        #expect(answer(.null()) == .nothing)
        #expect(answer(nil) == .nothing)
        #expect(answer(.init(int32: -1728), "errn") == .error(-1728))
    }

    /// The real call, to a process that cannot exist: an error, no launch and no question to the user.
    @Test func aProcessThatIsGoneIsAnError() {
        let locator = Locator.system
        #expect(locator.permission(pid_t.max) == Locator.Code.processNotFound)
        #expect(locator.ask(pid_t.max, .fullName) == .error(Locator.Code.processNotFound))
    }
}

@MainActor @Suite struct OpenWorkbookTakerTests {
    private let chosen = URL(filePath: "/Users/a/Другая.xlsx")

    private func take(
        _ taker: OpenWorkbookTaker, refused: @escaping @MainActor (Locator.Failure) -> Void = { Issue.record("\($0)") },
        opened: @escaping @MainActor (URL) -> Void = { _ in Issue.record("opened") }
    ) {
        taker.take(message: { $0.file.lastPathComponent }, refuse: { refused($0) }, open: opened)
    }

    @Test func whatTheUserChoseIsOpened() async {
        var asked: [OpenWorkbookRequest] = []
        var opened: [URL] = []
        let taker = OpenWorkbookTaker(locator: FakeExcel().locator()) {
            asked.append($0)
            return chosen
        }
        take(taker, opened: { opened.append($0) })
        #expect(taker.isBusy)
        await taker.task?.value
        #expect(asked == [OpenWorkbookRequest(file: URL(filePath: "/Users/a/Книга.xlsx"), message: "Книга.xlsx")])
        #expect(opened == [chosen] && !taker.isBusy)
    }

    @Test func aClosedPanelOrAFailureOpensNothing() async {
        let closed = OpenWorkbookTaker(locator: FakeExcel().locator()) { _ in nil }
        take(closed)
        await closed.task?.value
        #expect(!closed.isBusy)

        let failing = OpenWorkbookTaker(locator: FakeExcel().locator(running: false)) { _ in
            Issue.record("a panel")
            return nil
        }
        var said: [Locator.Failure] = []
        take(failing, refused: { said.append($0) })
        await failing.task?.value
        #expect(!failing.isBusy && said == [.notRunning])
    }

    /// Excel, or the user at the question of macOS, is slow: the window lives, says so and can be left.
    @Test func theWaitIsSeenAndCancelled() async throws {
        let gate = DispatchSemaphore(value: 0)
        var locator = FakeExcel().locator()
        locator.permission = { _ in
            gate.wait()
            return 0
        }
        let taker = OpenWorkbookTaker(locator: locator, patience: .milliseconds(20)) { _ in
            Issue.record("a panel")
            return nil
        }
        take(taker)
        #expect(try await until { taker.isSeenAsking })
        let task = taker.task
        taker.cancel()
        #expect(!taker.isBusy && !taker.isSeenAsking)
        gate.signal()
        await task?.value
        #expect(!taker.isBusy && !taker.isSeenAsking)
    }

    @Test func withoutExcelThereIsNoCommand() {
        var locator = FakeExcel().locator()
        locator.isInstalled = { false }
        let taker = OpenWorkbookTaker(locator: locator) { _ in nil }
        take(taker)
        #expect(!taker.isAvailable && !taker.isBusy)
    }
}

@MainActor @Suite struct OpenWorkbookTextTests {
    @Test(arguments: ReportLanguage.allCases)
    func everyFailureHasItsOwnWords(language: ReportLanguage) {
        let text = OpenWorkbookText(localizer: Localizer(language: language))
        let titles = Locator.Failure.allCases.map(text.title)
        #expect(Set(titles).count == titles.count)
        #expect((titles + Locator.Failure.allCases.map(text.advice)).allSatisfy { !$0.contains("ui.") })
        #expect(text.advice(.failed(code: -600)).contains("-600"))
    }

    @Test func thePanelNamesTheFileAndWarnsFirst() {
        let text = OpenWorkbookText(localizer: Localizer(language: .ru))
        let file = URL(filePath: "/a/Отчёт.xlsx")
        let calm = text.message(OpenWorkbook(file: file, changes: .none))
        #expect(calm.contains("«Отчёт.xlsx»") && !calm.contains("несохранённые"))
        #expect(
            text.message(OpenWorkbook(file: file, changes: .unsaved))
                .hasPrefix("В Excel есть несохранённые изменения."))
        #expect(
            text.message(OpenWorkbook(file: file, changes: .unknown))
                .hasPrefix("Не удалось узнать, сохранены ли изменения."))
    }

    /// The smallest window holds the second button with every notice.
    @Test(arguments: ReportLanguage.allCases)
    func theEmptyWindowFitsWithTheSecondButton(language: ReportLanguage) throws {
        for notice in [nil, IntakeNotice.folder, .notAFile, .analysisFailed] {
            let view = IntakeEmptyView(
                localizer: Localizer(language: language), notice: notice, choose: {}, take: {}, dismiss: {})
            let image = try #require(
                rendered(view.frame(width: WindowMetrics.minimumWidth).fixedSize(horizontal: false, vertical: true)))
            #expect(Double(image.height) <= WindowMetrics.minimumHeight)
        }
    }

    /// Pictures for a review: SHEETSLIM_SHOTS=<folder>.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHEETSLIM_SHOTS"] != nil))
    func pictures() throws {
        let folder = URL(filePath: ProcessInfo.processInfo.environment["SHEETSLIM_SHOTS"] ?? "")
        for language in ReportLanguage.allCases {
            for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
                let view = IntakeEmptyView(
                    localizer: Localizer(language: language), notice: nil, choose: {}, take: {}, dismiss: {}
                )
                .frame(width: WindowMetrics.minimumWidth, height: WindowMetrics.minimumHeight)
                .background(Color(nsColor: .windowBackgroundColor))
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 720, height: 480), styleMask: [.titled], backing: .buffered,
                    defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: view)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: folder.appending(path: "empty-\(language)-\(name).png"))
            }
        }
    }
}

/// What the app may do outside its sandbox, as written in the project; Tools/check-app.sh checks the built app.
@Suite struct OpenWorkbookRightsTests {
    private func plist(_ name: String) throws -> [String: Any] {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "App/Support/\(name)")
        return try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    @Test func eventsGoToExcelOnlyAndTheReasonIsGiven() throws {
        let rights = try plist("SheetSlim.entitlements")
        #expect(rights["com.apple.security.automation.apple-events"] as? Bool == true)
        #expect(
            rights["com.apple.security.temporary-exception.apple-events"] as? [String] == ["com.microsoft.Excel"])
        #expect(rights.count == 4)
        #expect(try plist("Info.plist")["NSAppleEventsUsageDescription"] is String)
    }
}
