import AppKit
import SwiftUI
import XLReport

/// The toolbar button, the focused action of the menu and the save panel of one window.
struct ReportExporting: ViewModifier {
    let session: AnalysisSession
    /// The open save panel.
    @State private var panel: NSSavePanel?
    @State private var failure: String?

    private var localizer: Localizer { Localizer(language: session.language) }

    private var hasReport: Bool {
        if case .report = session.state { true } else { false }
    }

    private var action: ReportExportAction? {
        hasReport ? ReportExportAction { start($0) } : nil
    }

    /// The report of the optimization, while its result is on the screen.
    private var optimizationAction: ReportExportAction? {
        session.hasOptimizationReport ? ReportExportAction { start($0, optimization: true) } : nil
    }

    func body(content: Content) -> some View {
        content
            // the result screen has its own button (design 3.2, section 7)
            .environment(\.optimizationExport, OptimizationExport(localizer: localizer, action: optimizationAction))
            .focusedSceneValue(\.reportExport, action)
            .focusedSceneValue(\.optimizationReportExport, optimizationAction)
            .toolbar {
                if hasReport {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            ExportButtons(localizer: localizer, action: action)
                        } label: {
                            Label(localizer.t(.exportButton), systemImage: "square.and.arrow.up")
                        }
                        .help(localizer.t(.menuExportReport))
                    }
                }
            }
            // another file is on the way: the panel of the old report goes
            .onChange(of: hasReport) { panel?.cancel(nil) }
            .alert(
                failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {}
    }

    private func start(_ kind: ExportKind, optimization: Bool = false) {
        guard panel == nil else { return }
        do {
            save(try optimization ? session.exportOptimization(kind) : session.export(kind))
        } catch {
            fail(error)
        }
    }

    /// The panel only names the target; `ReportWriter` checks it and writes.
    private func save(_ report: ReportFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = report.defaultName
        // the menu leads here from any section, past the warning of the result screen
        if let warning = report.warning { panel.message = localizer.t(warning) }
        panel.allowedContentTypes = [report.kind.contentType]
        self.panel = panel
        let done: (NSApplication.ModalResponse) -> Void = { response in
            self.panel = nil
            guard response == .OK, let target = panel.url else { return }
            _ = QuitGuard.shared.guarded {
                do {
                    try await ReportWriter.writeOffMain(report, to: target)
                } catch is CancellationError {
                    return
                } catch {
                    fail(error)
                }
            }
        }
        // a sheet may still be closing: a panel begun on it, or under it, is never shown
        Task { @MainActor in
            if await AppSavePanel.sheetGone(patience: .seconds(1)), let window = AppSavePanel.parentWindow() {
                panel.beginSheetModal(for: window, completionHandler: done)
            } else {
                panel.begin(completionHandler: done)
            }
        }
    }

    private func fail(_ error: any Error) {
        failure = ReportWriter.failureText(error, localizer: localizer)
    }
}

extension View {
    /// Export of the report of this window (U-03).
    func exportingReport(of session: AnalysisSession) -> some View {
        modifier(ReportExporting(session: session))
    }
}
