import SwiftUI
import XLReport

/// The frame of the simple view (design 6.1): the steps, the screen of the step, the line about the original and the
/// buttons. The screens scroll by themselves; the frame stays where it is.
struct SimpleChrome<Content: View>: View {
    let model: SimpleChromeModel
    let localizer: Localizer
    let perform: (SimpleAction) -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            SimpleStepsBar(model: model, localizer: localizer)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 8)
                // what is scrolled away does not show through the steps: they lie over the page and are not transparent
                .background(Color(.windowBackgroundColor))
                .zIndex(1)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            Divider()
            footer
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            // right over the button it explains; `OptimizeFlow` and the desk speak the news
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle").labelStyle(QuietIcon())
            }
            Label(model.safeLine, systemImage: "lock")
                .labelStyle(QuietIcon())
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if let back = model.back {
                    button(back).keyboardShortcut(.cancelAction)
                }
                Spacer(minLength: 0)
                // the nearest to the main button is the next in importance
                ForEach(Array(model.extra.reversed().enumerated()), id: \.offset) { _, extra in
                    button(extra)
                }
                if let primary = model.primary {
                    button(primary)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityHint(primary.isEnabled ? "" : model.notice ?? "")
                }
            }
            .controlSize(.large)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func button(_ button: SimpleButton) -> some View {
        Button(button.title) { perform(button.action) }
            .disabled(!button.isEnabled)
    }
}

/// The symbol says nothing that the words do not.
private struct QuietIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.accessibilityHidden(true)
            configuration.title
        }
    }
}

/// "Workbook · Findings · Permissions · Copy": one stop of VoiceOver. The colour repeats the tick and the weight.
struct SimpleStepsBar: View {
    let model: SimpleChromeModel
    let localizer: Localizer

    private enum Place { case done, now, ahead }

    private func place(_ step: SimpleStep) -> Place {
        if model.isDone || step.rawValue < model.current.rawValue { return .done }
        return step == model.current ? .now : .ahead
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(model.steps, id: \.self) { step in
                item(localizer.t(step.title(model.mode)), place(step))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.spokenStep)
    }

    private func item(_ title: String, _ place: Place) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Capsule()
                .fill(place == .done ? Color.green : place == .now ? Color.accentColor : Color.primary.opacity(0.15))
                .frame(height: 3)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if place == .done { Image(systemName: "checkmark") }
                Text(title).fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout.weight(place == .now ? .semibold : .regular))
            .foregroundStyle(place == .now ? .primary : .secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
