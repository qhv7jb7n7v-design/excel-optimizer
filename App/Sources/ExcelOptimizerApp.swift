import SwiftUI
import XLApp

@main
struct ExcelOptimizerApp: App {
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
