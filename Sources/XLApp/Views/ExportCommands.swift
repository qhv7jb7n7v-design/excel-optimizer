import SwiftUI
import XLReport

/// What the export commands do in the window that has the focus; there is none without a report.
struct ReportExportAction {
    let run: @MainActor (ExportKind) -> Void
}

private struct ReportExportKey: FocusedValueKey {
    typealias Value = ReportExportAction
}

private struct OptimizationReportExportKey: FocusedValueKey {
    typealias Value = ReportExportAction
}

/// The export of the report of an optimization for the screen of its result: the words and what to do; no action
/// without a result.
struct OptimizationExport {
    let localizer: Localizer
    let action: ReportExportAction?
    /// What the file will hold, before it is saved.
    var warning: UIKey = .optimizeExportWarning
}

extension EnvironmentValues {
    @Entry var optimizationExport: OptimizationExport? = nil
}

extension FocusedValues {
    var optimizationReportExport: ReportExportAction? {
        get { self[OptimizationReportExportKey.self] }
        set { self[OptimizationReportExportKey.self] = newValue }
    }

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
    @FocusedValue(\.optimizationReportExport) private var optimization

    public init() {}

    public var body: some Commands {
        CommandGroup(replacing: .importExport) {
            Menu(Localizer.app.t(.menuExportReport)) {
                ExportButtons(localizer: .app, action: export, hasShortcut: true)
                Divider()
                Menu(Localizer.app.t(.menuExportOptimizationReport)) {
                    ExportButtons(localizer: .app, action: optimization)
                }
                .disabled(optimization == nil)
            }
            .disabled(export == nil)
        }
    }
}
