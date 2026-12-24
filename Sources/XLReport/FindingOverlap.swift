import XLCore
import XLModules

/// Findings that say the same as another module: the screen and the Markdown report show one of them. JSON keeps
/// every finding.
public enum FindingOverlap {
    /// "Many custom cell styles" of A-02 is left to A-04 when A-04 has counted the styles.
    public static func isCovered(_ code: FindingCode, byStyleCounts counted: Bool) -> Bool {
        counted && code.rawValue == "A-02.manyCustomCellStyles"
    }

    public static func hasStyleCounts(_ reports: [(any AnalyzerReport)?]) -> Bool {
        reports.contains { ($0 as? StyleReport)?.namedStyles != nil }
    }
}
