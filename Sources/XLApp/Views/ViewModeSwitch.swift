import SwiftUI
import XLReport

/// "Simple | Advanced" in the toolbar.
struct ViewModeSwitch: View {
    @Binding var mode: ViewMode
    let localizer: Localizer

    var body: some View {
        Picker(localizer.t(.menuView), selection: $mode) {
            ForEach(ViewMode.allCases, id: \.self) { Text(localizer.t($0.title)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help(localizer.t(.menuView))
    }
}
