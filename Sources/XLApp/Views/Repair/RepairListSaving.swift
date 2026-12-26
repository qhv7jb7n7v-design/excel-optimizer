import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XLReport

/// "Save the List…" (design 7.2 §3.5): the panel only names the place, as for a report.
extension EnvironmentValues {
    var saveRepairList: @MainActor (RepairInput) -> Void {
        get { self[SaveRepairListKey.self] }
        set { self[SaveRepairListKey.self] = newValue }
    }
}

private struct SaveRepairListKey: EnvironmentKey {
    static let defaultValue: @MainActor (RepairInput) -> Void = { _ in }
}

enum RepairListWriter {
    /// Whole or not at all, never into the workbook or its copy.
    static func write(_ list: ContentListFile, to target: URL, sparing books: [SourceMark]) throws {
        guard target.resolvingSymlinksInPath().pathExtension.lowercased() == "csv",
            !books.contains(where: { $0.isSameFile(as: target) })
        else { throw ExportError.protectedTarget }
        try ReportWriter.save(ContentListCSV.data(list), to: target, for: books.map(\.readers))
    }

    static func failureText(_ error: any Error, localizer: Localizer) -> String {
        error as? ExportError == .protectedTarget
            ? ReportWriter.failureText(error, localizer: localizer) : localizer.t(.repairListFailed)
    }
}

struct RepairListSaving: ViewModifier {
    let session: AnalysisSession
    let book: BookWindow
    @State private var saving: Task<Void, Never>?
    @State private var failure: String?

    private var localizer: Localizer { Localizer(language: session.language) }

    func body(content: Content) -> some View {
        content
            .environment(\.saveRepairList) { save($0) }
            // another file: the panel of the old list goes
            .onChange(of: session.repair?.id) { saving?.cancel() }
            .alert(
                failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {}
    }

    private func save(_ input: RepairInput) {
        guard saving == nil else { return }
        let copy: SourceMark? =
            if case .result(let report)? = session.optimization?.phase { SourceMark(report.target) } else { nil }
        let books = [session.source, copy].compactMap(\.self)
        let language = session.language
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ContentListFile([], of: input.fileName, language: language).name + ".csv"
        panel.message = localizer.t(.repairListWarning)
        panel.allowedContentTypes = [.commaSeparatedText]
        saving = Task {
            let response = await book.present(HostedPanel(panel), patience: .seconds(1))
            saving = nil
            guard response == .OK, let target = panel.url else { return }
            // the program may be told to quit right after the panel
            _ = QuitGuard.shared.guarded(cleans: true) {
                let outcome = await OffMain.run {
                    // the list may have half a million lines
                    let list = ContentPresenter(language: language).listFile(input)
                    return Result { try RepairListWriter.write(list, to: target, sparing: books) }
                }
                if case .failure(let error)? = outcome {
                    failure = RepairListWriter.failureText(error, localizer: localizer)
                }
            }
        }
    }
}
