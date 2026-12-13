import SwiftUI

/// A table is an `NSTableView` underneath. `ImageRenderer` can't draw one, and one made outside a running
/// application can be released after its owner and crash the render tests: they leave tables out.
struct AppKitBacked<Content: View>: View {
    @Environment(\.drawsTables) private var drawsTables
    @ViewBuilder let content: () -> Content

    var body: some View {
        if drawsTables { content() }
    }
}

extension EnvironmentValues {
    var drawsTables: Bool {
        get { self[DrawsTablesKey.self] }
        set { self[DrawsTablesKey.self] = newValue }
    }
}

private struct DrawsTablesKey: EnvironmentKey {
    static let defaultValue = true
}
