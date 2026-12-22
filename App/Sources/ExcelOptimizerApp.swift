import AppKit
import SwiftUI
import XLApp

@main
struct ExcelOptimizerApp: App {
    @NSApplicationDelegateAdaptor(QuitDelegate.self) private var quitDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .commands {
            IntakeCommands()
            ExportCommands()
            OptimizeCommands()
        }
    }
}
