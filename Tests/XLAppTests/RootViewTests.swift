import SwiftUI
import Testing

@testable import XLApp

@MainActor
@Suite(.serialized) struct RootViewTests {
    @Test(arguments: [ColorScheme.light, ColorScheme.dark])
    func emptyWindowRendersAtItsMinimumSize(scheme: ColorScheme) throws {
        let image = try #require(rendered(RootView(), scheme))

        #expect(image.width == Int(WindowMetrics.minimumWidth))
        #expect(image.height == Int(WindowMetrics.minimumHeight))
    }
}
