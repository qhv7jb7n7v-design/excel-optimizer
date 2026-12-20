import SwiftUI

/// Why the write ended without a copy (design 2.7 §3.7). The text always says that the original is not changed.
struct OptimizeFailureView: View {
    let presentation: ExecutionFailurePresentation
    let perform: (ExecutionFailurePresentation.Action) -> Void

    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(presentation.title, systemImage: "exclamationmark.triangle")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Text(presentation.body).fixedSize(horizontal: false, vertical: true)
            Text(presentation.assurance).foregroundStyle(.secondary)
            if !presentation.details.isEmpty {
                DisclosureGroup(presentation.detailsTitle) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(presentation.details, id: \.self) {
                            Text($0).font(.callout).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                }
            }
            HStack {
                Spacer()
                Button(presentation.actionLabel) { perform(presentation.action) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .accessibilityElement(children: .contain)
        .onAppear { Task { @MainActor in titleFocused = true } }
    }
}
