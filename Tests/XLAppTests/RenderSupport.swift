import SwiftUI

@testable import XLApp

/// A render for the tests: without tables, and whatever AppKit made is released before the test ends.
@MainActor func rendered(_ view: some View, _ scheme: ColorScheme = .light) -> CGImage? {
    autoreleasepool {
        let renderer = ImageRenderer(
            content: view.environment(\.drawsTables, false).environment(\.colorScheme, scheme))
        renderer.scale = 1
        return renderer.cgImage
    }
}
