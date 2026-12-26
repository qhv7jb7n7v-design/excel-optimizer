import SwiftUI

/// Step 4 of the simple view (design 6.1): the write, the saved copy, or why there is none. "Cancel", "Open in
/// Excel" and the other buttons belong to the frame.
struct SimpleCopyView: View {
    let screen: SimpleCopyScreen
    /// "Save the List…" of the result of a repaired workbook (design 7.2).
    var saveList: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SimplePage {
            switch screen {
            case .writing(let writing): progress(writing)
            case .saved(let saved): result(saved)
            case .stopped(let stopped): SimpleStoppedView(stopped: stopped)
            }
        }
    }

    @ViewBuilder private func progress(_ writing: SimpleWriting) -> some View {
        SimpleHeadline(title: writing.title)
            // the heading keeps the focus, so a new stage is to be said
            .onChange(of: writing.stage) { Announcement.post(writing.title) }
        Group {
            if let fraction = writing.fraction {
                ProgressView(value: fraction)
            } else if reduceMotion {
                ProgressView(value: 0)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .animation(reduceMotion ? nil : .default, value: writing.fraction)
        .frame(maxWidth: 280)
        .accessibilityHidden(true)
        note(writing.note)
    }

    @ViewBuilder private func result(_ saved: SimpleSaved) -> some View {
        SimpleHeadline(title: saved.title, isDone: true)
        note(saved.fileName).textSelection(.enabled)
        SimpleSizesView(sizes: saved.sizes)
        if let cleanup = saved.cleanup { SimpleCleanupView(cleanup: cleanup) }
        ForEach(Array(saved.lines.enumerated()), id: \.offset) { _, line in
            SimpleLineView(line: line)
        }
        if let repair = saved.repair {
            RepairListView(list: repair.list, titlesSingle: true, save: saveList)
            RepairNotesDisclosure(notes: repair.notes)
            SimpleDisclosureView(disclosure: repair.advice)
        }
        SimpleDisclosureView(disclosure: saved.details)
    }

    private func note(_ words: String) -> some View {
        Text(words)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What the copy no longer has: words on the left, how many on the right.
struct SimpleCleanupView: View {
    let cleanup: SimpleCleanup
    @Environment(\.colorScheme) private var scheme

    /// The system green is too pale for small letters on a light ground.
    private var green: Color { scheme == .dark ? .green : Color(red: 0.08, green: 0.47, blue: 0.2) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = cleanup.title {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(cleanup.rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(row.title).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    // under each other where a line is too short for both
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { numbers(row) }
                        VStack(alignment: .trailing, spacing: 2) { numbers(row) }
                    }
                    .monospacedDigit().fontWeight(.semibold)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.spoken)
            }
            if let note = cleanup.note {
                Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(cleanup.rows.isEmpty ? 0 : 12)
        .frame(maxWidth: 520, alignment: .leading)
        .background(.quaternary.opacity(cleanup.rows.isEmpty ? 0 : 0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func numbers(_ row: SimpleCleanup.Row) -> some View {
        if let change = row.change { Text(change).fixedSize() }
        Text(row.removed).foregroundStyle(green).fixedSize()
    }
}

/// Why there is no copy; also for a repair that stopped before "Permissions".
struct SimpleStoppedView: View {
    let stopped: SimpleStopped

    var body: some View {
        SimpleHeadline(title: stopped.title)
        SimpleLineView(line: SimpleLine(text: stopped.reason))
        if let assurance = stopped.assurance {
            SimpleLineView(line: SimpleLine(text: assurance))
        }
        if let details = stopped.details { SimpleDisclosureView(disclosure: details) }
    }
}

/// "Now save the copy" (design 7.2): the step "Copy" of a repaired workbook before the panel, when nothing is asked.
struct RepairReadyView: View {
    let screen: RepairReadyScreen

    var body: some View {
        SimplePage {
            SimpleHeadline(title: screen.title)
            SimpleSizesView(sizes: screen.sizes)
            ForEach(Array(screen.lines.enumerated()), id: \.offset) { _, line in
                SimpleLineView(line: line)
            }
        }
    }
}
