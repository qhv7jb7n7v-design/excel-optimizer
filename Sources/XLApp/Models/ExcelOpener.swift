import Foundation
import XLReport

/// "Open in Excel" (V-05, design 5.2 section 10): the copy is handed to Excel through Launch Services. No Apple
/// events and no entitlement of ours: the save panel gave the app the file, the system gives it to Excel.
/// What Excel does with it the app does not learn.
struct ExcelOpener {
    enum Failure: Equatable {
        /// Deleted or moved since it was written.
        case fileMissing
        /// Excel was removed while the result was on screen.
        case excelMissing
        /// What the system said.
        case system(String)
    }

    /// Where Excel is; nil when it is not installed.
    var application: @MainActor () -> URL?
    var exists: @MainActor (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    /// Opens `copy` with the application; returns what the system said when it could not.
    var launch: @MainActor (_ copy: URL, _ application: URL) async -> String?

    @MainActor var isAvailable: Bool { application() != nil }

    @MainActor func open(_ copy: URL) async -> Failure? {
        guard let excel = application() else { return .excelMissing }
        // Asked first: for a missing file the system says that Excel was not found.
        guard exists(copy) else { return .fileMissing }
        return await launch(copy, excel).map(Failure.system)
    }

    /// "Excel could not open the copy: …"
    static func message(_ failure: Failure, localizer: Localizer) -> String {
        let reason: String =
            switch failure {
            case .fileMissing: localizer.string(UIKey.optimizeResultExcelFileMissing.rawValue)
            case .excelMissing: localizer.string(UIKey.optimizeResultExcelNotFound.rawValue)
            case .system(let words): words
            }
        return localizer.string(UIKey.optimizeResultExcelFailed.rawValue, [.literal(TextSafety.line(reason))])
    }

    /// Excel opens a template as a new workbook, not the file itself.
    static func isTemplate(_ copy: URL) -> Bool {
        ["xltx", "xltm"].contains(copy.pathExtension.lowercased())
    }
}
