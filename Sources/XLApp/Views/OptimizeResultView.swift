import SwiftUI

/// The button "Open in Excel" of a saved copy.
struct OpenInExcel {
    let label: String
    /// For a template: Excel makes a new workbook of it.
    let hint: String?
    /// The message of a failure; nil when the copy was handed over.
    let open: @MainActor () async -> String?
}

/// The report "before / after" (design 2.7 §3.6): what was saved, by which operation, and what the check said.
/// The bars repeat the figures as text; colour is not the only carrier of meaning.
struct OptimizeResultView: View {
    @AccessibilityFocusState private var headlineFocused: Bool
    @Environment(\.optimizationExport) private var export
    let screen: ResultScreen
    /// nil when the sandbox does not let the app reveal the file (design 2.7 §3.6): the button is not shown.
    var showInFinder: (() -> Void)?
    /// nil without a copy and without Excel on this Mac: the button is not shown.
    var openInExcel: OpenInExcel?
    /// Why the last click did not open the copy.
    @State private var excelFailure: String?
    let toPlan: () -> Void
    let toPlanLabel: String
    let finderLabel: String
    /// "passed" / "failed" for the check list: a tick and a cross are not read.
    var checkWords: (passed: String, failed: String) = ("", "")
    /// "What was changed" of a repaired workbook.
    var repair: RepairSavedPart?
    var saveList: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if screen.outcome == .saved {
                bars
                verification
                if let repair {
                    RepairListView(list: repair.list, titlesSingle: true, save: saveList)
                    RepairNotesDisclosure(notes: repair.notes)
                    SimpleDisclosureView(disclosure: repair.advice)
                }
                rows
            }
            notDone
            if screen.outcome == .saved { details }
            if let export, export.action != nil { exportWarning(export) }
            HStack {
                if let export, let action = export.action { exportMenu(export, action) }
                Spacer()
                Button(toPlanLabel, action: toPlan)
                    .keyboardShortcut(defaultButton == .toPlan ? .defaultAction : .cancelAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .accessibilityElement(children: .contain)
        .onAppear { Task { @MainActor in headlineFocused = true } }
    }

    enum DefaultButton { case excel, finder, toPlan }

    /// What Enter does: the next step with the copy, or the way back when there is none. The first two buttons are
    /// drawn beside the name of the copy.
    var defaultButton: DefaultButton {
        guard screen.fileName != nil else { return .toPlan }
        return openInExcel != nil ? .excel : showInFinder != nil ? .finder : .toPlan
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(screen.headline, systemImage: screen.outcome == .saved ? "checkmark.seal" : "equal.circle")
                .font(.title2.weight(.semibold))
                // the whole headline, on two lines if it takes them
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headlineFocused)
            if let explanation = screen.explanation {
                Text(explanation).fixedSize(horizontal: false, vertical: true)
            }
            if let name = screen.fileName {
                HStack {
                    Text(name).font(.headline).textSelection(.enabled)
                    Spacer()
                    if let openInExcel {
                        Button(openInExcel.label) { open(openInExcel) }
                            .keyboardShortcut(defaultButton == .excel ? .defaultAction : nil)
                            .help(openInExcel.hint ?? "")
                    }
                    if let showInFinder {
                        Button(finderLabel, action: showInFinder)
                            .keyboardShortcut(defaultButton == .finder ? .defaultAction : nil)
                    }
                }
                if let hint = openInExcel?.hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let excelFailure {
                    Label(excelFailure, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func open(_ button: OpenInExcel) {
        Task { @MainActor in
            excelFailure = await button.open()
            if let excelFailure { Announcement.post(excelFailure) }
        }
    }

    private var bars: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(screen.bars) { bar in
                HStack(spacing: 10) {
                    Text(bar.label).frame(width: 64, alignment: .leading)
                    GeometryReader { proxy in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(bar.id == "before" ? Color.secondary : Color.accentColor)
                            .frame(width: max(2, proxy.size.width * bar.fraction))
                    }
                    .frame(height: 14)
                    .accessibilityHidden(true)
                    Text(bar.text).monospacedDigit().frame(width: 90, alignment: .trailing)
                }
            }
            Text(screen.savedText).font(.headline).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var rows: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            GridRow {
                Text(screen.operationHeader).font(.caption).foregroundStyle(.secondary)
                Text(screen.savedHeader).font(.caption).foregroundStyle(.secondary)
                    .gridColumnAlignment(.trailing)
            }
            ForEach(screen.rows) { row in
                GridRow {
                    // one stop for a row: "Recompression of parts, −2.9 MB"
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).foregroundStyle(row.isService ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = row.detail {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityHidden(true)
                    Text(row.text).monospacedDigit()
                        .accessibilityLabel([row.name, row.text, row.detail].compactMap { $0 }.joined(separator: ", "))
                }
            }
        }
    }

    /// First what the sheets show (L2), then the check of the package (L1). Without a sheet changed by rule there
    /// was nothing to compare: no tick.
    var checkLines: [(words: String, symbol: String)] {
        [
            (screen.semantics, Self.symbol(of: screen.semanticsPassed)),
            (screen.verification, Self.symbol(of: screen.verificationPassed)),
        ]
    }

    /// The first line is the large one; under both, what was not checked at all.
    private var verification: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(checkLines.enumerated()), id: \.offset) { index, line in
                Label(line.words, systemImage: line.symbol)
                    .font(index == 0 ? .headline : .body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notExcel = screen.notExcel {
                Text(notExcel).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func symbol(of semanticsPassed: Bool?) -> String {
        switch semanticsPassed {
        case true?: "checkmark.circle"
        case false?: "exclamationmark.triangle"
        case nil: "minus.circle"
        }
    }

    /// The file holds names of the workbook: said before it is saved, not after.
    private func exportWarning(_ export: OptimizationExport) -> some View {
        Text(export.localizer.t(export.warning))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func exportMenu(_ export: OptimizationExport, _ action: ReportExportAction) -> some View {
        Menu(export.localizer.t(.optimizeExportButton)) {
            Button(export.localizer.t(.optimizeExportMarkdown)) { action.run(.markdown) }
            Button(export.localizer.t(.optimizeExportJson)) { action.run(.json) }
        }
        .fixedSize()
    }

    @ViewBuilder private var notDone: some View {
        if !screen.notDone.isEmpty {
            DisclosureGroup(screen.notDoneTitle) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(screen.notDone) { note in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(note.text).fixedSize(horizontal: false, vertical: true)
                            ForEach(note.details, id: \.self) {
                                Text($0).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(screen.checksTitle) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(screen.checks) { check in
                        Label(check.label, systemImage: check.passed ? "checkmark" : "xmark")
                            .accessibilityValue(check.passed ? checkWords.passed : checkWords.failed)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            DisclosureGroup(screen.detailsTitle) {
                VStack(alignment: .leading, spacing: 6) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                        GridRow {
                            Text(screen.details.partHeader)
                            Text(screen.details.actionHeader)
                            Text(screen.details.beforeHeader).gridColumnAlignment(.trailing)
                            Text(screen.details.afterHeader).gridColumnAlignment(.trailing)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        ForEach(screen.details.parts) { part in
                            GridRow {
                                Text(part.part).lineLimit(1).truncationMode(.middle)
                                Text(part.action)
                                Text(part.before).monospacedDigit()
                                Text(part.after).monospacedDigit()
                            }
                            .font(.callout)
                        }
                    }
                    Text(screen.details.codecs)
                    Text(screen.details.sha256).textSelection(.enabled)
                    Text(screen.details.durations)
                    if let zip64 = screen.details.zip64 { Text(zip64) }
                    if let path = screen.path { Text(path).textSelection(.enabled) }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
        }
    }
}
