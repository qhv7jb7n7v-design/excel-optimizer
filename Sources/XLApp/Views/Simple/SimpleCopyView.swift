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
