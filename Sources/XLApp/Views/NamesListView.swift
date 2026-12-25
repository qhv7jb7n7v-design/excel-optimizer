import AppKit
import SwiftUI
import XLCore
import XLPackage
import XLReport

/// The sheet with the names and links the plan can remove: a search, the group, and the list saved to a file through
/// the same panel as the copy (design 4.2, 8).
struct NamesListView: View {
    let model: NamesListModel
    let text: ReportText
    /// The opened file by name, a link or a hard link: never written over (НФТ-1).
    var isSource: (URL) -> Bool = { _ in false }
    /// Nil: the save panel, on this sheet.
    var panel: (any SavePanel)?
    /// Gets the window of the sheet, for the one that presents it.
    var mark = NamesSheetWindow()
    let close: () -> Void

    @State private var failure: String?
    @State private var saving: Task<Void, Never>?

    private var localizer: Localizer { text.localizer }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text(.optimizeListTitle))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(text(.optimizeListNote))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            controls
            list
            if let failure {
                Label(failure, systemImage: "xmark.octagon").fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(count).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(text(.optimizeListSave)) { saving = Task { await save() } }
                    .disabled(model.nameCount + model.linkCount == 0)
                Button(text(.optimizeListClose), action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: WindowMetrics.minimumHeight - 80)
        .accessibilityElement(children: .contain)
        .background(SheetMark(sheet: mark).accessibilityHidden(true))
        .onDisappear {
            // a panel still open over this sheet goes with it
            saving?.cancel()
            model.close()
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 12) {
            if model.nameCount > 0, model.linkCount > 0 {
                Picker(text(.optimizeListKind), selection: kindBinding) {
                    Text(text(.optimizeListNames)).tag(NamesListModel.Kind.names)
                    Text(text(.optimizeListLinks)).tag(NamesListModel.Kind.links)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if model.kind == .names {
                Picker(text(.optimizeListGroup), selection: groupBinding) {
                    Text(text(.optimizeListAllGroups)).tag(NameGroup?.none)
                    ForEach(NameGroup.allCases, id: \.self) { group in
                        Text(localizer.string("ui.optimize.names.filter.\(Self.key(group))")).tag(
                            NameGroup?.some(group))
                    }
                }
                .fixedSize()
            }
            TextField(text(.optimizeListSearch), text: queryBinding)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(text(.optimizeListSearch))
        }
    }

    private var list: some View {
        List(model.rows) { id in
            let row = model.loaded[id]
            VStack(alignment: .leading, spacing: 1) {
                Text(row?.title ?? "…").textSelection(.enabled)
                Text(row?.detail ?? " ").font(.callout).foregroundStyle(.secondary)
                if id.kind == .names {
                    Text(row?.reference ?? " ").font(.callout.monospaced()).textSelection(.enabled)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityElement(children: .combine)
            .onAppear { model.need(id, language: localizer.language) }
            .onDisappear { model.gone(id) }
        }
        .overlay {
            if model.isSearching {
                ProgressView(text(.optimizeListSearching))
            } else if model.searchFailed {
                Label(text(.optimizeListSearchFailed), systemImage: "xmark.octagon")
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.rows.isEmpty {
                Text(text(.optimizeListEmpty)).foregroundStyle(.secondary)
            }
        }
    }

    private var count: String {
        localizer.string(UIKey.optimizeListCount.rawValue, [.literal(localizer.integer(Int64(model.rows.count)))])
    }

    private var kindBinding: Binding<NamesListModel.Kind> {
        Binding(get: { model.kind }, set: { model.show($0) })
    }

    private var groupBinding: Binding<NameGroup?> {
        Binding(get: { model.group }, set: { model.show(.names, group: $0) })
    }

    private var queryBinding: Binding<String> {
        Binding(get: { model.query }, set: { model.search($0) })
    }

    private static func key(_ group: NameGroup) -> String {
        switch group {
        case .broken: "broken"
        case .external: "external"
        case .ordinary: "ordinary"
        case .hidden: "hidden"
        }
    }

    private func save() async {
        failure = nil
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let request = SavePanelRequest(
            name: text(.optimizeListFileName) + ".txt", directory: folder ?? URL(filePath: "/"),
            fileExtension: "txt", prompt: text(.optimizePanelPrompt), message: text(.optimizeListPanelMessage))
        let panel = panel ?? AppSavePanel(book: BookWindow(mark.window))
        guard let url = await panel.choose(request) else { return }
        do {
            let data = try await model.file(language: localizer.language)
            try await Self.write(data, to: url, isSource: isSource(url), for: model.readers)
        } catch is CancellationError {
            // the sheet or the workbook is gone
        } catch ListWriteError.protected {
            failure = text(.optimizeTargetIsSource)
        } catch {
            failure = localizer.string(UIKey.optimizeListSaveFailed.rawValue, [.literal(error.localizedDescription)])
        }
    }

    enum ListWriteError: Error {
        case protected
    }

    /// Whole or not at all, and only to a text file that is not the opened one, links followed.
    static func write(_ data: Data, to url: URL, isSource: Bool, for readers: FileReaders) async throws {
        guard !isSource, url.resolvingSymlinksInPath().pathExtension.lowercased() == "txt" else {
            throw ListWriteError.protected
        }
        let outcome = await OffMain.run { Result { try ReportWriter.save(data, to: url, for: [readers]) } }
        guard let outcome else { throw CancellationError() }
        try outcome.get()
    }
}

/// The window of the sheet of names. While the list is up, a panel is attached to it and not to the window under
/// it; once it is closing it is a sheet like any other, and a panel waits until it has gone.
@MainActor final class NamesSheetWindow {
    weak var window: NSWindow?

    func closes() {
        window?.identifier = nil
    }
}

private struct SheetMark: NSViewRepresentable {
    final class Mark: NSView {
        var sheet: NamesSheetWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.identifier = AppSavePanel.namesListWindow
            sheet?.window = window
        }
    }

    let sheet: NamesSheetWindow

    func makeNSView(context: Context) -> Mark {
        let mark = Mark()
        mark.sheet = sheet
        return mark
    }

    func updateNSView(_ view: Mark, context: Context) {}
}
