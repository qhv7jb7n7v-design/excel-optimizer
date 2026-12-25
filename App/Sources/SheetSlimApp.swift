import AppKit
import SwiftUI
import XLApp

@main
struct SheetSlimApp: App {
    @NSApplicationDelegateAdaptor(QuitDelegate.self) private var quitDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .commands {
            VersionCommands()
            IntakeCommands()
            ExportCommands()
            OptimizeCommands()
            ViewCommands()
        }
    }
}
