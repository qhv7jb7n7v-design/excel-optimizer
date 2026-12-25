import SwiftUI
import XLReport

/// The checkboxes of the step "Permissions" of the window that has the focus; nil on the other screens.
struct SimpleQuestionsAction {
    struct Item: Identifiable, Equatable {
        let id: String
        let title: String
        let isOn: Bool
    }

    let items: [Item]
    let toggle: @MainActor (_ id: String, _ isOn: Bool) -> Void

    /// ⌥⌘1 and on, in the order of the screen. Tab passes checkboxes by with the default setting of macOS, so every
    /// question gets a key while there are digits: with a signature there may be more than four.
    static func shortcut(_ index: Int) -> KeyboardShortcut? {
        guard index < 9, let digit = "\(index + 1)".first else { return nil }
        return KeyboardShortcut(KeyEquivalent(digit), modifiers: [.command, .option])
    }
}

private struct SimpleQuestionsKey: FocusedValueKey {
    typealias Value = SimpleQuestionsAction
}

extension FocusedValues {
    // written out: the `@Entry` macro is not in the Command Line Tools
    var simpleQuestions: SimpleQuestionsAction? {
        get { self[SimpleQuestionsKey.self] }
        set { self[SimpleQuestionsKey.self] = newValue }
    }
}

/// In the "View" menu of the system: "Simple" ⌘1, "Advanced" ⌘2, and the questions of the step "Permissions".
public struct ViewCommands: Commands {
    @AppStorage(ViewMode.key) private var mode = ViewMode.initial
    @FocusedValue(\.simpleQuestions) private var questions

    public init() {}

    public var body: some Commands {
        CommandGroup(before: .toolbar) {
            item(.simple, "1")
            item(.advanced, "2")
            Divider()
            if let questions {
                ForEach(Array(questions.items.enumerated()), id: \.element.id) { index, item in
                    Toggle(
                        item.title, isOn: Binding(get: { item.isOn }, set: { questions.toggle(item.id, $0) })
                    )
                    .keyboardShortcut(SimpleQuestionsAction.shortcut(index))
                }
                Divider()
            }
        }
    }

    /// A tick at the view that is on; a click on it again changes nothing.
    private func item(_ view: ViewMode, _ key: KeyEquivalent) -> some View {
        Toggle(Localizer.app.t(view.title), isOn: Binding(get: { mode == view }, set: { _ in mode = view }))
            .keyboardShortcut(key)
    }
}
