import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XLReport

/// The words of "Use the workbook open in Excel…".
struct OpenWorkbookText {
    let localizer: Localizer

    func message(_ workbook: OpenWorkbook) -> String {
        let name = TextArgument.literal(TextSafety.line(workbook.file.lastPathComponent))
        let choose = localizer.t(.takePanel, [name])
        return workbook.hasUnsavedChanges ? localizer.t(.takeUnsaved) + "\n" + choose : choose
    }

    func title(_ failure: OpenWorkbookLocator.Failure) -> String {
        switch failure {
        case .notRunning: localizer.t(.takeNotRunningTitle)
        case .noWorkbook: localizer.t(.takeNoWorkbookTitle)
        case .neverSaved: localizer.t(.takeNeverSavedTitle)
        case .online: localizer.t(.takeOnlineTitle)
        case .denied: localizer.t(.takeDeniedTitle)
        case .noAnswer: localizer.t(.takeNoAnswerTitle)
        case .failed: localizer.t(.takeFailedTitle)
        }
    }

    func advice(_ failure: OpenWorkbookLocator.Failure) -> String {
        switch failure {
        case .notRunning: localizer.t(.takeNotRunningText)
        case .noWorkbook: localizer.t(.takeNoWorkbookText)
        case .neverSaved: localizer.t(.takeNeverSavedText)
        case .online: localizer.t(.takeOnlineText)
        case .denied: localizer.t(.takeDeniedText)
        case .noAnswer: localizer.t(.takeNoAnswerText)
        case .failed(let code): localizer.t(.takeFailedText, [.literal(String(code))])
        }
    }
}

extension OpenWorkbookTaker {
    static var system: OpenWorkbookTaker {
        OpenWorkbookTaker(locator: .system, choose: choose)
    }

    /// The open panel in the folder of the workbook. It gives the sandbox the right to read the file.
    private static func choose(_ request: OpenWorkbookRequest) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // any data, as in "Open…": Preflight tells the type, not the extension
        panel.allowedContentTypes = [.data]
        // the address of a file, not of its folder: the panel then opens the folder with the file selected
        panel.directoryURL = request.file
        panel.message = request.message
        // a sheet may still be closing: a panel begun on it, or under it, is never shown
        let clear = await AppSavePanel.sheetGone(patience: .seconds(1))
        guard !Task.isCancelled else { return nil }
        let response: NSApplication.ModalResponse
        if clear, let window = AppSavePanel.parentWindow() {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        return response == .OK ? panel.url : nil
    }

    /// The list where the user lets the app ask Excel.
    fileprivate static func openPrivacySettings() {
        let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// The command of the menu, the wait and the refusals over the window.
struct OpenWorkbookTaking: ViewModifier {
    let taker: OpenWorkbookTaker
    let localizer: Localizer
    /// Nil while the window is at something else.
    let action: OpenWorkbookAction?

    func body(content: Content) -> some View {
        let text = OpenWorkbookText(localizer: localizer)
        content
            .overlay {
                if taker.isSeenAsking {
                    IntakeOpeningView(
                        text: localizer.t(.takeAsking), cancelTitle: localizer.t(.analyzeCancel), cancel: taker.cancel)
                }
            }
            .focusedSceneValue(\.takeOpenWorkbook, action)
            .alert(
                taker.failure.map(text.title) ?? "",
                isPresented: Binding(get: { taker.failure != nil }, set: { if !$0 { taker.failure = nil } }),
                presenting: taker.failure
            ) { failure in
                if failure == .denied {
                    Button(localizer.t(.takeSettings)) { OpenWorkbookTaker.openPrivacySettings() }
                    Button(localizer.t(.takeClose), role: .cancel) {}
                } else {
                    Button(localizer.t(.takeClose)) {}
                        .keyboardShortcut(.defaultAction)
                }
            } message: { failure in
                Text(text.advice(failure))
            }
    }
}

/// What «File → Use the Workbook Open in Excel…» does in the window that has the focus.
struct OpenWorkbookAction {
    let run: @MainActor () -> Void
}

private struct OpenWorkbookKey: FocusedValueKey {
    typealias Value = OpenWorkbookAction
}

extension FocusedValues {
    var takeOpenWorkbook: OpenWorkbookAction? {
        get { self[OpenWorkbookKey.self] }
        set { self[OpenWorkbookKey.self] = newValue }
    }
}
