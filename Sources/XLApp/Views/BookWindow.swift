import AppKit
import SwiftUI

/// The window of one workbook, for the panels and alerts that belong to it: the user may be at another window by the
/// time a panel comes, and it must not land there. Known from `BookWindowMark`; the reference is weak.
@MainActor final class BookWindow {
    private(set) weak var window: NSWindow?
    private var wasShown = false
    private var isClosed = false
    private var observers: [any NSObjectProtocol] = []
    /// Ends what the window was for. Nothing waits for SwiftUI to drop the state of the window: it may never do so.
    var onClose: @MainActor () -> Void = {}
    /// What closes the panels that are open for this window.
    private var dismissals: [UUID: @MainActor () -> Void] = [:]

    init(_ window: NSWindow? = nil) {
        if let window { attach(window) }
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// There was a window and it is closed: nobody is there to choose or to read. Nil `window` alone does not say so,
    /// it is nil also before the first layout.
    var isGone: Bool { isClosed || (wasShown && window == nil) }

    func attach(_ window: NSWindow) {
        guard window !== self.window else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        self.window = window
        wasShown = true
        isClosed = false
        observers = [
            observe(NSWindow.willCloseNotification, of: window) { book in
                book.isClosed = true
                for dismiss in book.dismissals.values { dismiss() }
                book.onClose()
            },
            // a closed window may be shown again
            observe(NSWindow.didBecomeKeyNotification, of: window) { $0.isClosed = false },
        ]
    }

    private func observe(
        _ name: Notification.Name, of window: NSWindow, _ act: @escaping @MainActor (BookWindow) -> Void
    ) -> any NSObjectProtocol {
        // no queue: the notifications of windows are posted, and so delivered, on the main thread
        NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { act(self) }
            }
        }
    }

    /// Out of the Dock, before a panel is put on it; the animation is waited for.
    func restore(patience: Duration = .seconds(2)) async {
        guard let window, window.isMiniaturized else { return }
        window.deminiaturize(nil)
        let end = ContinuousClock.now + patience
        while window.isMiniaturized, !Task.isCancelled, ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Panels

    /// Shows `panel` on this window and returns the answer. `.cancel` without showing it when the task is cancelled or
    /// the window is closed, before or meanwhile. A sheet that does not go in `patience` leaves the panel a window of
    /// its own: a panel begun on a window with a sheet is never shown, and the wait for it never ends (review 0.4).
    func present(_ panel: HostedPanel, patience: Duration = .seconds(5)) async -> NSApplication.ModalResponse {
        await restore()
        let clear = await AppSavePanel.sheetGone(patience: patience) {
            !isGone && AppSavePanel.isSheetInTheWay(of: AppSavePanel.parentWindow(owner: window))
        }
        guard !Task.isCancelled, !isGone else { return .cancel }
        let free = clear && window?.isMiniaturized != true
        let parent = free ? AppSavePanel.parentWindow(owner: window) : nil
        let id = UUID()
        dismissals[id] = panel.dismiss
        defer { dismissals[id] = nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.begin(parent) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in panel.dismiss() }
        }
    }
}

/// A panel or an alert, apart from AppKit so that tests can stand in for it.
struct HostedPanel: Sendable {
    /// Shows it on the window, or by itself without one; the handler is called once.
    let begin: @MainActor (NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    /// Closes it as "Cancel" does.
    let dismiss: @MainActor () -> Void
}

extension HostedPanel {
    @MainActor init(_ panel: NSSavePanel) {
        self.init(
            begin: { window, done in
                if let window {
                    panel.beginSheetModal(for: window, completionHandler: done)
                } else {
                    panel.begin(completionHandler: done)
                }
            },
            dismiss: { panel.cancel(nil) })
    }

    @MainActor init(_ alert: NSAlert) {
        self.init(
            begin: { window, done in
                if let window {
                    alert.beginSheetModal(for: window, completionHandler: done)
                } else {
                    done(alert.runModal())
                }
            },
            dismiss: {
                let sheet = alert.window
                sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
            })
    }
}

/// Finds the window the view is in.
struct BookWindowMark: NSViewRepresentable {
    final class Mark: NSView {
        var book: BookWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // taken out of the window, the view keeps the last one: `isGone` tells when it is closed
            if let window { book?.attach(window) }
        }
    }

    let book: BookWindow
    var onClose: @MainActor () -> Void = {}

    func makeNSView(context: Context) -> Mark {
        book.onClose = onClose
        let mark = Mark()
        mark.book = book
        return mark
    }

    func updateNSView(_ view: Mark, context: Context) {}
}
