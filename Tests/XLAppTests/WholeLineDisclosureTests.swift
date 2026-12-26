import AppKit
import SwiftUI
import Testing

@testable import XLApp

@MainActor @Suite(.serialized) struct WholeLineDisclosureTests {
    @MainActor private final class State {
        var isOpen = false
    }

    private struct Sample: View {
        let state: State

        var body: some View {
            DisclosureGroup(isExpanded: Binding(get: { state.isOpen }, set: { state.isOpen = $0 })) {
                Text("Inside")
            } label: {
                Text("Details")
            }
            .textSelection(.enabled)
            .disclosureGroupStyle(WholeLineDisclosureStyle())
            .frame(width: 300, height: 100, alignment: .topLeading)
        }
    }

    private func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    /// On the triangle, on the words and far to the right of them. Only a window on the screen gets the clicks. Nothing
    /// is awaited: other tests of the process would run between the press and the release, and a press of a second is
    /// not a click.
    @Test(arguments: [6.0, 40.0, 250.0])
    func aClickOnTheLineOpensTheList(x: Double) throws {
        let state = State()
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Sample(state: state))
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView?.layoutSubtreeIfNeeded()
        wait(0.1)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 92), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            wait(0.03)
        }
        for _ in 1...50 where !state.isOpen { wait(0.02) }
        #expect(state.isOpen)
    }
}
