import SwiftUI

/// Step 2 of the simple view (design 6.1): can be optimized, already compact, refused. It draws the screen it is
/// given; the buttons of the step, the notice and the line about the original belong to the frame.
struct SimpleFoundView: View {
    let screen: SimpleFoundScreen
    /// Only for `problemAction`.
    let perform: (SimpleAction) -> Void

    var body: some View {
        SimplePage {
            SimpleHeadline(title: screen.title)
            if let sizes = screen.sizes { SimpleSizesView(sizes: sizes) }
            ForEach(Array(screen.lines.enumerated()), id: \.offset) { _, line in
                SimpleLineView(line: line)
            }
            if let button = screen.problemAction {
                Button(button.title) { perform(button.action) }
                    .disabled(!button.isEnabled)
            }
            ForEach(screen.details) { SimpleDisclosureView(disclosure: $0) }
        }
    }
}

// MARK: Pieces shared by the screens of the simple view

/// One column in the middle of the window. Whatever does not fit scrolls: no text is cut.
struct SimplePage<Content: View>: View {
    static var columnWidth: CGFloat { 560 }

    @ScaledMetric private var spacing: CGFloat = 12
    @ScaledMetric private var margin: CGFloat = 24
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                content()
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(margin)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .passesDroppedFiles()
        }
        .passesDroppedFiles()
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// The heading of a screen. VoiceOver starts here, and comes back when the screen says something else.
struct SimpleHeadline: View {
    let title: String
    /// A tick beside the words; hidden from VoiceOver.
    var isDone = false
    /// false when another element of the screen is to take the focus.
    var takesFocus = true

    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isDone {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focused)
        }
        .font(.title2.weight(.semibold))
        .onAppear { focus() }
        .onChange(of: title) { focus() }
    }

    private func focus() {
        guard takesFocus else { return }
        Task { @MainActor in focused = true }
    }
}

struct SimpleSizesView: View {
    let sizes: SimpleSizes

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(sizes.sizes)
                .font(.largeTitle.weight(.semibold))
                .monospacedDigit()
            if let less = sizes.less {
                Text(less)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let status = sizes.status {
                Text(status).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sizes.spoken)
    }
}

struct SimpleLineView: View {
    let line: SimpleLine

    var body: some View {
        switch line.kind {
        case .plain:
            words
        case .passed:
            marked("checkmark", .green)
        case .warning:
            marked("exclamationmark.triangle.fill", .orange)
                .padding(10)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private var words: some View {
        Text(line.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func marked(_ symbol: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            words
        }
    }
}

struct SimpleDisclosureView: View {
    let disclosure: SimpleDisclosure

    @Environment(\.opensSimpleDisclosures) private var opened
    /// nil until the user opens or closes it.
    @State private var isExpanded: Bool?

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(disclosure.items) { item(of: $0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        } label: {
            Text(disclosure.title).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func item(of item: SimpleItem) -> some View {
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
        .accessibilityElement(children: .combine)
    }
}

extension EnvironmentValues {
    /// The render tests draw the disclosures open: they can't click them.
    var opensSimpleDisclosures: Bool {
        get { self[OpensSimpleDisclosuresKey.self] }
        set { self[OpensSimpleDisclosuresKey.self] = newValue }
    }
}

private struct OpensSimpleDisclosuresKey: EnvironmentKey {
    static let defaultValue = false
}
