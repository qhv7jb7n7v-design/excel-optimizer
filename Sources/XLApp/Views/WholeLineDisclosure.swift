import SwiftUI

/// The system style opens a list only by its triangle, a target of a few points. Here the words do it too, over the
/// whole width of the line. The triangle, the keyboard and VoiceOver stay those of the system.
struct WholeLineDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        DisclosureGroup(isExpanded: configuration.$isExpanded) {
            // the plain style below is for this group alone, not for those inside it
            configuration.content.disclosureGroupStyle(self)
        } label: {
            configuration.label
                // text that can be selected keeps the click to itself
                .textSelection(.disabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { configuration.isExpanded.toggle() } }
        }
        .disclosureGroupStyle(.automatic)
    }
}
