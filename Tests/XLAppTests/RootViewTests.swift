import SwiftUI
import Testing

@testable import XLApp

@MainActor
@Suite struct RootViewTests {
    @Test(arguments: [ColorScheme.light, ColorScheme.dark])
    func emptyWindowRendersAtItsMinimumSize(scheme: ColorScheme) throws {
        let renderer = ImageRenderer(content: RootView().environment(\.colorScheme, scheme))
        renderer.scale = 1

        let image = try #require(renderer.cgImage)

        #expect(image.width == Int(WindowMetrics.minimumWidth))
        #expect(image.height == Int(WindowMetrics.minimumHeight))
    }
}
