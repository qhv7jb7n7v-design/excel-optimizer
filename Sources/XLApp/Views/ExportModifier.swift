import SwiftUI
import XLReport

/// The toolbar button, the focused action of the menu and the save panel of one window.
struct ReportExporting: ViewModifier {
    let session: AnalysisSession
    /// The report the panel is open for, made before the panel.
    @State private var pending: ReportFile?
    @State private var failure: String?

    private var localizer: Localizer { Localizer(language: session.language) }

    private var hasReport: Bool {
        if case .report = session.state { true } else { false }
    }

    private var action: ReportExportAction? {
        hasReport ? ReportExportAction { start($0) } : nil
    }

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.reportExport, action)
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
            // on a view of its own: a file panel modifier replaces another one on the same view
            .background {
                Color.clear
                    .fileExporter(
                        isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                        document: pending.map(ExportDocument.init), contentType: pending?.kind.contentType ?? .json,
                        defaultFilename: pending?.defaultName
                    ) { outcome in
                        // a cancelled panel does not come here
                        if case .failure(let error) = outcome { fail(error.localizedDescription) }
                    }
            }
            // another file is on the way: the panel of the old report goes
            .onChange(of: hasReport) { pending = nil }
            .alert(
                failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {}
    }

    private func start(_ kind: ExportKind) {
        do {
            pending = try session.export(kind)
        } catch ExportError.sourceExtension {
            fail(localizer.t(.exportSourceExtension))
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func fail(_ reason: String) {
        failure = localizer.t(.exportFailed, [.literal(reason)])
    }
}

extension View {
    /// Export of the report of this window (U-03).
    func exportingReport(of session: AnalysisSession) -> some View {
        modifier(ReportExporting(session: session))
    }
}
