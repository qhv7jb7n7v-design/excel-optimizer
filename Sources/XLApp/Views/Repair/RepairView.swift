import SwiftUI

/// The step "Repair" of the simple view in all its states (design 7.2). It draws the screen it is given; "Repair the
/// Workbook", "Cancel" and "Back" belong to the frame, and so does the line that says why the main button is off.
struct RepairView: View {
    let screen: RepairScreen
    let perform: (RepairAction) -> Void

    @FocusState private var keyboardFocus: RepairAttention?
    @AccessibilityFocusState private var voiceOverFocus: RepairAttention?

    private var attention: RepairAttention? {
        if case .choice(let choice) = screen { choice.attention } else { nil }
    }

    var body: some View {
        ScrollViewReader { proxy in
            page
                .onAppear { lead(proxy) }
                .onChange(of: attention) { lead(proxy) }
        }
    }

    /// The screen came back by itself: what has changed is in sight and has the focus.
    private func lead(_ proxy: ScrollViewProxy) {
        guard let attention else { return }
        Task { @MainActor in
            proxy.scrollTo(attention, anchor: .top)
            keyboardFocus = attention
            voiceOverFocus = attention
        }
    }

    private var page: some View {
        SimplePage {
            switch screen {
            case .working(let working): RepairWorkingView(working: working)
            case .choice(let choice): self.choice(choice)
            case .cannot(let cannot): self.cannot(cannot)
            case .stopped(let stopped):
                SimpleStoppedView(stopped: stopped)
                    // the heading alone says nothing about why
                    .onAppear { Announcement.post(stopped.reason) }
            }
        }
    }

    @ViewBuilder private func choice(_ choice: RepairChoiceScreen) -> some View {
        SimpleHeadline(title: choice.title, isWarning: choice.isWarning, takesFocus: choice.attention == nil)
        words(choice.lead)
        if !choice.causes.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(choice.causes) { RepairItemView(item: $0) }
            }
            .padding(10)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
        }
        if let more = choice.moreCauses { words(more).foregroundStyle(.secondary) }
        Divider()
        words(choice.section)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
        words(choice.hint).foregroundStyle(.secondary)
        if let also = choice.also { RepairAlsoView(also: also) }
        VStack(alignment: .leading, spacing: 9) {
            if let signature = choice.signature {
                RepairCheckbox(
                    title: signature.title, text: signature.text, spoken: signature.spoken, isOn: signature.isOn,
                    toggle: { perform(.acceptSignature($0)) }
                )
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            }
            ForEach(choice.rows) {
                RepairRowView(row: $0, keyboard: $keyboardFocus, voiceOver: $voiceOverFocus, perform: perform)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(choice.section)
        if let formulas = choice.formulas { SimpleDisclosureView(disclosure: formulas) }
        if let about = choice.about { SimpleDisclosureView(disclosure: about) }
        words(choice.footer).foregroundStyle(.secondary)
        if let notes = choice.notes {
            Divider()
            words(notes.title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            RepairNotesView(notes: notes, save: { perform(.saveList) })
        }
    }

    @ViewBuilder private func cannot(_ cannot: RepairCannotScreen) -> some View {
        SimpleHeadline(title: cannot.title, isWarning: true)
        words(cannot.lead)
        ForEach(cannot.obstacles) { obstacle in
            RepairItemView(item: obstacle)
                .padding(10)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
        }
        words(cannot.next)
        if let ours = cannot.ours { SimpleDisclosureView(disclosure: ours) }
    }

    private func words(_ text: String) -> some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A cause in the words of "Problems", or one that stays with its advice.
private struct RepairItemView: View {
    let item: SimpleItem

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title).fontWeight(.medium)
            if let figure = item.figure {
                Text(figure).monospacedDigit().foregroundStyle(.secondary)
            }
            if let text = item.text {
                Text(text).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Not a checkbox: true of the copy whatever is ticked, so it stands in sight before them.
private struct RepairAlsoView: View {
    let also: RepairAlso

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(also.title)
                .fontWeight(.medium)
                .accessibilityAddTraits(.isHeader)
            ForEach(also.lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\u{2022}").accessibilityHidden(true)
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RepairWorkingView: View {
    let working: RepairWorking

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SimpleHeadline(title: working.title)
            // the start is said once; the heading keeps the focus
            .onAppear { Announcement.post(working.title) }
        Group {
            if let fraction = working.fraction {
                ProgressView(value: fraction)
            } else if reduceMotion {
                ProgressView(value: 0)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .animation(reduceMotion ? nil : .default, value: working.fraction)
        .frame(maxWidth: 280)
        .accessibilityHidden(true)
        if let note = working.note {
            Text(note)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
