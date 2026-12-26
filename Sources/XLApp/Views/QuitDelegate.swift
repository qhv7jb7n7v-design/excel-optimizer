import AppKit
import XLCore
import XLReport

/// ⌘Q during the write of a copy (review 0.3, M-8): the program asks, stops the write, waits for its cleanup and
/// then quits. Without a write it quits at once. The same for a repair and its corrected file.
public final class QuitDelegate: NSObject, NSApplicationDelegate {
    /// The corrected workbooks of a program that crashed are not left on the disk until the next repair.
    public func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .utility) { RepairSession.removeLeftovers() }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard QuitGuard.shared.mustWait else { return .terminateNow }
            Task { @MainActor in
                let mayQuit = await QuitGuard.shared.prepareToQuit(ask: { Self.ask() })
                sender.reply(toApplicationShouldTerminate: mayQuit)
            }
            return .terminateLater
        }
    }

    /// "A copy is being saved. Quit?": yes cancels the write, no keeps it. Without a write it is a repair.
    @MainActor private static func ask() -> Bool {
        let localizer = Localizer.app
        let isWriting = QuitGuard.shared.isWriting
        let isAdapting = QuitGuard.shared.isAdapting
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localizer.t(isWriting ? .quitTitle : isAdapting ? .googleQuitTitle : .repairQuitTitle)
        alert.informativeText = localizer.t(
            isWriting ? .quitMessage : isAdapting ? .googleQuitMessage : .repairQuitMessage)
        // the default button: the safe one
        alert.addButton(
            withTitle: localizer.t(isWriting ? .quitKeepWriting : isAdapting ? .googleQuitKeep : .repairQuitKeep))
        alert.addButton(withTitle: localizer.t(isWriting ? .quitCancelAndQuit : .repairQuitStop))
        return alert.runModal() == .alertSecondButtonReturn
    }
}
