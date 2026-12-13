import SwiftUI

/// Content of a window. Empty until the intake screen appears (subtask 1.7 T7).
public struct RootView: View {
    public init() {}

    public var body: some View {
        Color.clear
            .frame(minWidth: WindowMetrics.minimumWidth, minHeight: WindowMetrics.minimumHeight)
    }
}
