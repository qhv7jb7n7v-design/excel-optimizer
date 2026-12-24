import SwiftUI
import XLCore
import XLReport

/// The plan of the optimization (design 2.7 §3.3): cards with checkboxes, notes, the total and the button.
/// It draws a `PlanScreen` and nothing else, so the render tests need no model.
struct OptimizePlanView: View {
    let screen: PlanScreen
    let text: ReportText
    /// False while a sheet, the panel or a write is on: the plan stays in view and does not answer.
    var isActive = true
    /// The plan comes back from a result or an error: VoiceOver continues at its heading.
    var takesFocus = false
    var toggle: (OpportunityID) -> Void = { _ in }
    var save: () -> Void = {}
    /// The model of the list of names and links, made when the list is asked for.
    var namesList: () async -> NamesListModel? = { nil }
    var isSource: (URL) -> Bool = { _ in false }

    @State private var list: ListSheet?

    private struct ListSheet: Identifiable {
        let id = UUID()
        let model: NamesListModel
        let mark = NamesSheetWindow()
    }

    /// Closed by the button or by Esc: ⌘S pressed at once must not give the panel to the sheet on its way out.
    private var listSheet: Binding<ListSheet?> {
        Binding(
            get: { list },
            set: { sheet in
                if sheet == nil { list?.mark.closes() }
                list = sheet
            })
    }

    @AccessibilityFocusState private var headingFocused: Bool
    @AccessibilityFocusState private var saveFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ReportHeading(text(.optimizeSection))
                .accessibilityFocused($headingFocused)
            Text(screen.sourceLine)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(screen.banners.indices, id: \.self) { OptimizeBanner(banner: screen.banners[$0], text: text) }
            switch screen.availability {
            case .unavailable(let banner):
                OptimizeBanner(banner: banner, text: text)
            case .plan:
                plan
            }
        }
        .onAppear {
            guard takesFocus else { return }
            Task { @MainActor in headingFocused = true }
        }
        // after the sheet, the panel or a cancelled write the plan answers again: VoiceOver is back at "Save"
        .onChange(of: isActive) { was, now in
            guard now, !was else { return }
            Task { @MainActor in saveFocused = true }
        }
        .sheet(item: listSheet) { sheet in
            NamesListView(
                model: sheet.model, text: text, isSource: isSource, mark: sheet.mark,
                close: { listSheet.wrappedValue = nil })
        }
    }

    private func open(_ card: OpportunityID) {
        Task { @MainActor in
            guard let model = await namesList() else { return }
            if card != NameCardID.card, model.linkCount > 0 { model.show(.links) }
            list = ListSheet(model: model)
        }
    }

    @ViewBuilder private var plan: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(screen.cards) { card in
                OptimizeCard(
                    card: card, text: text, isEnabled: card.isEnabled && isActive, toggle: { toggle(card.id) },
                    isActive: isActive, toggleGroup: { toggle($0) }, showList: { open(card.id) })
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text(.optimizeA11yCards))
        let kept = screen.kept
        if !kept.isEmpty {
            OptimizeNotes(
                title: text.localizer.string(UIKey.optimizeKeptTitle.rawValue, [.integer(Int64(kept.count))]),
                notes: kept, text: text)
        }
        Divider()
        if let note = screen.signedNote {
            Label(note, systemImage: "signature")
                .fixedSize(horizontal: false, vertical: true)
        }
        if let total = screen.total {
            OptimizeTotal(total: total, text: text)
        }
        VStack(alignment: .leading, spacing: 8) {
            // right over the button, and read just before it
            if let risk = screen.risk, let words = screen.riskText {
                RiskLine(risk: risk, words: words).accessibilityElement(children: .combine)
            }
            Button(text(.optimizeSave), action: save)
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!screen.canSave || !isActive)
                .accessibilityFocused($saveFocused)
                .accessibilityHint(screen.saveHint ?? "")
            if let hint = screen.saveHint {
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension PlanBanner.Kind {
    var spokenKey: UIKey {
        switch self {
        case .error: .a11ySeverityError
        case .warning: .a11ySeverityWarning
        case .info: .a11ySeverityInfo
        }
    }

    var symbol: String {
        switch self {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .info: .secondary
        }
    }
}

/// A line above the plan: the words, the reasons and the damaged parts on disclosure.
struct OptimizeBanner: View {
    let banner: PlanBanner
    let text: ReportText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // a shape and a colour are not read: the word "error" / "warning" / "note" is
            Image(systemName: banner.kind.symbol)
                .foregroundStyle(banner.kind.color)
                .accessibilityLabel(text(banner.kind.spokenKey))
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !banner.details.isEmpty {
                    DisclosureGroup(text(.details)) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(banner.details.indices, id: \.self) { Text(banner.details[$0]) }
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// "What stays as it is, and why": folded, a plain line each, the technical side below it.
struct OptimizeNotes: View {
    let title: String
    let notes: [PlanNote]
    let text: ReportText
    @State private var isExpanded: Bool

    /// `isExpanded`: folded on the screen; the render tests draw what is under the title.
    init(title: String, notes: [PlanNote], text: ReportText, isExpanded: Bool = false) {
        self.title = title
        self.notes = notes
        self.text = text
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        DisclosureGroup(title, isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        DisclosureGroup(text(.details)) {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                Text("\(text(.findingsCode)): \(note.code)")
                                ForEach(note.objects.indices, id: \.self) { index in
                                    Text(note.objects[index]).padding(.leading, 12)
                                }
                            }
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 4)
        }
    }
}

/// What the file becomes with the selection: one large figure, one element for VoiceOver. The other figures (design
/// 3.2, sections 6 and 7: the selected and all the offered operations, each alone) are under "How it is counted".
struct OptimizeTotal: View {
    let total: PlanTotal
    let text: ReportText
    @State private var isExpanded: Bool

    /// `isExpanded`: folded on the screen; the render tests draw what is under the title.
    init(total: PlanTotal, text: ReportText, isExpanded: Bool = false) {
        self.total = total
        self.text = text
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(text(.optimizeTotalTitle)).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                // always there: the line does not change its height when the calculation begins or ends
                ProgressView().controlSize(.small)
                    .opacity(total.status == .refining ? 1 : 0)
                    .accessibilityHidden(true)
                Text(total.statusText).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                SteadyFigure(words: total.sizesText).font(.title3)
                SteadyFigure(words: total.savedText).font(.title3.weight(.semibold))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(OptimizeSpeech.plain(total.spoken))
            // always there, so that nothing moves when the figures come
            DisclosureGroup(text(.optimizeTotalHow), isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    if hasNoFigures { line(total.statusText) }
                    if let words = total.selectedText { alone(words) }
                    if let words = total.grossText { alone(words) }
                    if let note = total.sharedNote { line(note) }
                    if let overhead = total.overheadText { line(overhead) }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
    }

    private var hasNoFigures: Bool {
        [total.selectedText, total.grossText, total.sharedNote, total.overheadText].allSatisfy { $0 == nil }
    }

    private func line(_ words: String) -> some View {
        Text(words).font(.callout.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
    }

    private func alone(_ words: String) -> some View {
        line(words).accessibilityLabel(OptimizeSpeech.alone(words, text: text))
    }
}
