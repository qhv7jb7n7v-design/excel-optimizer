import AppKit
import SwiftUI
import Testing

@testable import XLApp

/// A panel that is never drawn: it remembers where it was put and is closed by the test or by the app.
@MainActor private final class FakePanel {
    private(set) var parents: [NSWindow?] = []
    private(set) var dismissed = 0
    private var done: ((NSApplication.ModalResponse) -> Void)?

    var hosted: HostedPanel {
        HostedPanel(
            begin: { window, done in
                self.parents.append(window)
                self.done = done
            },
            dismiss: {
                self.dismissed += 1
                self.answer(.cancel)
            })
    }

    func answer(_ response: NSApplication.ModalResponse) {
        done?(response)
        done = nil
    }
}

private final class DockedWindow: NSWindow {
    var isDocked = false
    override var isMiniaturized: Bool { isDocked }
    override func deminiaturize(_ sender: Any?) { isDocked = false }
}

/// Another sheet than the list of names hangs on it.
private final class BusyWindow: NSWindow {
    var hung: NSWindow?
    override var attachedSheet: NSWindow? { hung }
}

@MainActor private func window<Window: NSWindow>(_ type: Window.Type = NSWindow.self) -> Window {
    let window = Window(
        contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered,
        defer: false)
    window.isReleasedWhenClosed = false
    return window
}

/// Review 1.1, В-1: a panel comes on the window that asked for it, whichever is in front by then.
@MainActor @Suite struct BookWindowTests {
    @Test func theOwnerWinsOverTheWindowInFront() async throws {
        let mine = window()
        let other = window()
        #expect(AppSavePanel.parentWindow(owner: mine, main: other, key: other, windows: [other, mine]) === mine)
        // the list of names of another window does not take it either; the one of the owner does
        let list = window()
        list.identifier = AppSavePanel.namesListWindow
        #expect(AppSavePanel.parentWindow(owner: mine, main: other, key: list, windows: [other]) === mine)
        #expect(AppSavePanel.parentWindow(owner: list, main: other, key: other, windows: [other]) === list)
        let busy = window(BusyWindow.self)
        busy.hung = list
        #expect(AppSavePanel.parentWindow(owner: busy, main: other, key: other, windows: [other]) === list)
    }

    /// Two windows with a mark each: every panel is put on its own.
    @Test func twoWindowsKeepTheirPanels() async throws {
        let windows = [window(), window()]
        let books = [BookWindow(), BookWindow()]
        for (window, book) in zip(windows, books) {
            #expect(book.window == nil && !book.isGone)
            window.contentView = NSHostingView(rootView: Color.clear.background { BookWindowMark(book: book) })
            window.contentView?.layoutSubtreeIfNeeded()
        }
        for (window, book) in zip(windows, books) {
            #expect(try await until { book.window === window })
            let panel = FakePanel()
            let answer = Task { await book.present(panel.hosted) }
            #expect(try await until { !panel.parents.isEmpty })
            panel.answer(.OK)
            #expect(await answer.value == .OK)
            #expect(panel.parents.count == 1 && panel.parents.first == .some(window))
        }
    }

    @Test func cancellingTheTaskClosesThePanel() async throws {
        let mine = window()
        let panel = FakePanel()
        let answer = Task { await BookWindow(mine).present(panel.hosted) }
        #expect(try await until { !panel.parents.isEmpty })
        answer.cancel()
        #expect(await answer.value == .cancel)
        #expect(panel.dismissed == 1)
    }

    @Test func closingTheWindowClosesThePanelAndLetsNoOtherCome() async throws {
        let mine = window()
        let other = window()
        let book = BookWindow(mine)
        let panel = FakePanel()
        let answer = Task { await book.present(panel.hosted) }
        #expect(try await until { !panel.parents.isEmpty })
        other.close()
        #expect(panel.dismissed == 0)
        mine.close()
        #expect(await answer.value == .cancel)
        #expect(panel.dismissed == 1 && book.isGone)

        // a late panel of a closed window goes nowhere, not to the window that is left
        let late = FakePanel()
        #expect(await book.present(late.hosted) == .cancel)
        #expect(late.parents.isEmpty)
    }

    @Test func aWindowInTheDockComesOutFirst() async throws {
        let mine = window(DockedWindow.self)
        mine.isDocked = true
        let panel = FakePanel()
        let answer = Task { await BookWindow(mine).present(panel.hosted) }
        #expect(try await until { !panel.parents.isEmpty })
        #expect(!mine.isDocked && panel.parents.first == .some(mine))
        panel.answer(.cancel)
        _ = await answer.value
    }

    /// The blocker of 0.4: a sheet that stays must not hold the panel for ever.
    @Test func aSheetThatStaysLeavesThePanelAWindowOfItsOwn() async throws {
        let mine = window(BusyWindow.self)
        mine.hung = window()
        let panel = FakePanel()
        let answer = Task { await BookWindow(mine).present(panel.hosted, patience: .milliseconds(60)) }
        #expect(try await until { !panel.parents.isEmpty })
        #expect(panel.parents.count == 1 && panel.parents.first == .some(nil))
        panel.answer(.OK)
        #expect(await answer.value == .OK)
    }
}
