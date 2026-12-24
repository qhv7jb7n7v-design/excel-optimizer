import AppKit

extension ExcelOpener {
    /// The Excel of this Mac, through Launch Services.
    static var system: ExcelOpener {
        ExcelOpener(
            application: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.Excel") },
            launch: { copy, application in
                do {
                    _ = try await NSWorkspace.shared.open(
                        [copy], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
                    return nil
                } catch {
                    return error.localizedDescription
                }
            })
    }
}
