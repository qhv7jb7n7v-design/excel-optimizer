import SwiftUI
import XLReport

/// What ⌘O does in the window that has the focus.
struct IntakeOpenAction {
    let run: @MainActor () -> Void
}

private struct IntakeOpenKey: FocusedValueKey {
    typealias Value = IntakeOpenAction
}

extension FocusedValues {
    // written out: the `@Entry` macro is not in the Command Line Tools
    var intakeOpen: IntakeOpenAction? {
        get { self[IntakeOpenKey.self] }
        set { self[IntakeOpenKey.self] = newValue }
    }
}

/// «File → Open…» ⌘O, below «New Window» (design 1.7 §2), and the workbook that is open in Excel.
public struct IntakeCommands: Commands {
    @FocusedValue(\.intakeOpen) private var open
    @FocusedValue(\.takeOpenWorkbook) private var take

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(Localizer.app.t(.menuOpen)) { open?.run() }
                .keyboardShortcut("o")
                .disabled(open == nil)
            Button(Localizer.app.t(.menuTakeOpenWorkbook)) { take?.run() }
                .disabled(take == nil)
        }
    }
}
