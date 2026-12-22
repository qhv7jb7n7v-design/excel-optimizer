import AppKit
import XLReport

/// ⌘Q during the write of a copy (review 0.3, M-8): the program asks, stops the write, waits for its cleanup and
/// then quits. Without a write it quits at once.
public final class QuitDelegate: NSObject, NSApplicationDelegate {
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard QuitGuard.shared.isWriting else { return .terminateNow }
            Task { @MainActor in
                let mayQuit = await QuitGuard.shared.prepareToQuit(ask: { Self.ask() })
                sender.reply(toApplicationShouldTerminate: mayQuit)
            }
            return .terminateLater
        }
    }

    /// "A copy is being saved. Quit?": yes cancels the write, no keeps it.
    @MainActor private static func ask() -> Bool {
        let localizer = Localizer.app
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localizer.t(.quitTitle)
        alert.informativeText = localizer.t(.quitMessage)
        alert.addButton(withTitle: localizer.t(.quitKeepWriting))  // the default button: the safe one
        alert.addButton(withTitle: localizer.t(.quitCancelAndQuit))
        return alert.runModal() == .alertSecondButtonReturn
    }
}
