import SwiftUI

/// Files dropped on the window open an analysis. The window sets the action once; a scrolling page of a report
/// (a refused file) takes it again at its own level, because a drop on a bare `ScrollView` does not reach the
/// destination around it.
private struct OpenDroppedFilesKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable ([URL]) -> Void)? = nil
}

extension EnvironmentValues {
    var openDroppedFiles: (@MainActor @Sendable ([URL]) -> Void)? {
        get { self[OpenDroppedFilesKey.self] }
        set { self[OpenDroppedFilesKey.self] = newValue }
    }
}

extension View {
    /// The whole view takes files; `open` gets them and the environment passes the action down.
    func acceptsDroppedFiles(
        isTargeted: Binding<Bool>? = nil, open: @escaping @MainActor @Sendable ([URL]) -> Void
    ) -> some View {
        dropDestination(for: URL.self) { urls, _ in
            open(urls)
            return !urls.isEmpty
        } isTargeted: {
            isTargeted?.wrappedValue = $0
        }
        .environment(\.openDroppedFiles, open)
    }

    /// The same drop on a scrolling page, with the action of the window.
    func passesDroppedFiles() -> some View {
        modifier(PassesDroppedFiles())
    }
}

private struct PassesDroppedFiles: ViewModifier {
    @Environment(\.openDroppedFiles) private var open

    func body(content: Content) -> some View {
        content.dropDestination(for: URL.self) { urls, _ in
            open?(urls)
            return open != nil && !urls.isEmpty
        }
    }
}
