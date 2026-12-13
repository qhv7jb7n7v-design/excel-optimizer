import SwiftUI
import XLReport

/// What the export commands do in the window that has the focus; there is none without a report.
struct ReportExportAction {
    let run: @MainActor (ExportKind) -> Void
}

private struct ReportExportKey: FocusedValueKey {
    typealias Value = ReportExportAction
}

extension FocusedValues {
    var reportExport: ReportExportAction? {
        get { self[ReportExportKey.self] }
        set { self[ReportExportKey.self] = newValue }
    }
}

/// The two items of the menu and of the toolbar button.
struct ExportButtons: View {
    let localizer: Localizer
    let action: ReportExportAction?
    /// Only the menu bar has the shortcut: two places with one shortcut would fire it twice.
    var hasShortcut = false

    var body: some View {
        Button(localizer.t(.menuExportMarkdown)) { action?.run(.markdown) }
            .keyboardShortcut(hasShortcut ? KeyboardShortcut("e", modifiers: [.command, .shift]) : nil)
            .disabled(action == nil)
        Button(localizer.t(.menuExportJSON)) { action?.run(.json) }
            .disabled(action == nil)
    }
}

/// «File → Export Report → Markdown… ⇧⌘E / JSON…» (design 1.7 §2).
public struct ExportCommands: Commands {
    @FocusedValue(\.reportExport) private var export

    public init() {}

    public var body: some Commands {
        CommandGroup(replacing: .importExport) {
            Menu(Localizer.app.t(.menuExportReport)) {
                ExportButtons(localizer: .app, action: export, hasShortcut: true)
            }
            .disabled(export == nil)
        }
    }
}
