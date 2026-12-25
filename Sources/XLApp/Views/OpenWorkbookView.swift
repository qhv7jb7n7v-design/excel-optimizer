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
        switch workbook.changes {
        case .none: return choose
        case .unsaved: return localizer.t(.takeUnsaved) + "\n" + choose
        case .unknown: return localizer.t(.takeUnknown) + "\n" + choose
        }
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
    /// The command of the window `book`: its panel comes there.
    static func system(in book: BookWindow) -> OpenWorkbookTaker {
        OpenWorkbookTaker(locator: .system) { await choose($0, in: book) }
    }

    /// The open panel in the folder of the workbook. It gives the sandbox the right to read the file.
    private static func choose(_ request: OpenWorkbookRequest, in book: BookWindow) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // any data, as in "Open…": Preflight tells the type, not the extension
        panel.allowedContentTypes = [.data]
        // the address of a file, not of its folder: the panel then opens the folder with the file selected
        panel.directoryURL = request.file
        panel.message = request.message
        return await book.present(HostedPanel(panel), patience: .seconds(1)) == .OK ? panel.url : nil
    }

    /// The refusal on the same window; also over the list of names, where an alert of SwiftUI would wait unseen.
    static func refuse(_ failure: OpenWorkbookLocator.Failure, text: OpenWorkbookText, in book: BookWindow) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title(failure)
        alert.informativeText = text.advice(failure)
        if failure == .denied { alert.addButton(withTitle: text.localizer.t(.takeSettings)) }
        let close = alert.addButton(withTitle: text.localizer.t(.takeClose))
        if failure == .denied { close.keyEquivalent = "\u{1b}" }
        let response = await book.present(HostedPanel(alert), patience: .seconds(1))
        if failure == .denied, response == .alertFirstButtonReturn { openPrivacySettings() }
    }

    /// The list where the user lets the app ask Excel.
    private static func openPrivacySettings() {
        let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// The command of the menu and the wait over the window.
struct OpenWorkbookTaking: ViewModifier {
    let taker: OpenWorkbookTaker
    let localizer: Localizer
    /// Nil while the window is at something else.
    let action: OpenWorkbookAction?

    func body(content: Content) -> some View {
        content
            .overlay {
                if taker.isSeenAsking {
                    IntakeOpeningView(
                        text: localizer.t(.takeAsking), cancelTitle: localizer.t(.analyzeCancel), cancel: taker.cancel)
                }
            }
            .focusedSceneValue(\.takeOpenWorkbook, action)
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
