import AppKit
import SwiftUI
import XLReport

/// The toolbar button, the focused action of the menu and the save panel of one window.
struct ReportExporting: ViewModifier {
    let session: AnalysisSession
    let book: BookWindow
    /// The open save panel, until it is closed.
    @State private var saving: Task<Void, Never>?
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
            .environment(
                \.optimizationExport,
                OptimizationExport(
                    localizer: localizer, action: optimizationAction, warning: session.optimizationReportWarning)
            )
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
            .onChange(of: hasReport) { saving?.cancel() }
            .alert(
                failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {}
    }

    private func start(_ kind: ExportKind, optimization: Bool = false) {
        guard saving == nil else { return }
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
        saving = Task {
            let response = await book.present(HostedPanel(panel), patience: .seconds(1))
            saving = nil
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
    }

    private func fail(_ error: any Error) {
        failure = ReportWriter.failureText(error, localizer: localizer)
    }
}

extension View {
    /// Export of the report of this window (U-03).
    func exportingReport(of session: AnalysisSession, in book: BookWindow) -> some View {
        modifier(ReportExporting(session: session, book: book))
    }
}
