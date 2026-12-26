import SwiftUI

/// Content of a window: the intake and analysis screens, then the report.
public struct RootView: View {
    public init() {}

    public var body: some View {
        IntakeScreen()
            .disclosureGroupStyle(WholeLineDisclosureStyle())
    }
}
