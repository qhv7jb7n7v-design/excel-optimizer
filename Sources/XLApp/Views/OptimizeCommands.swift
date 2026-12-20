import SwiftUI
import XLReport

/// "Save an optimized copy…" of the window that has the focus; nil when the plan cannot be saved now.
struct OptimizeSaveAction {
    let run: @MainActor () -> Void
}

/// Shows a section of the report of the window that has the focus; nil without a report that has sections.
struct ReportGoToAction {
    let run: @MainActor (ReportScreen.Section) -> Void
}

private struct OptimizeSaveKey: FocusedValueKey {
    typealias Value = OptimizeSaveAction
}

private struct ReportGoToKey: FocusedValueKey {
    typealias Value = ReportGoToAction
}

extension FocusedValues {
    // written out: the `@Entry` macro is not in the Command Line Tools
    var optimizeSave: OptimizeSaveAction? {
        get { self[OptimizeSaveKey.self] }
        set { self[OptimizeSaveKey.self] = newValue }
    }

    var reportGoTo: ReportGoToAction? {
        get { self[ReportGoToKey.self] }
        set { self[ReportGoToKey.self] = newValue }
    }
}

/// «File → Save an optimized copy…» ⌘S and «Go to Optimization» ⇧⌘O (design 2.7 §3.1). ⌘S also shows the
/// section: the sheet and the progress belong to it.
public struct OptimizeCommands: Commands {
    @FocusedValue(\.optimizeSave) private var save
    @FocusedValue(\.reportGoTo) private var goTo

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .saveItem) {
            Button(Localizer.app.t(.optimizeSave)) {
                goTo?.run(.optimize)
                save?.run()
            }
            .keyboardShortcut("s")
            .disabled(save == nil)
            Button(Localizer.app.t(.menuOptimizeGoto)) { goTo?.run(.optimize) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(goTo == nil)
        }
    }
}
