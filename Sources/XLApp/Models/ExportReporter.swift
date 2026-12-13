import Foundation
import XLCore
import XLModules
import XLReport

/// The two formats of U-03.
public enum ExportKind: Sendable, CaseIterable {
    case markdown, json

    public var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .json: "json"
        }
    }

    /// Every extension a save panel of this format lets a file name end with, lower case.
    var panelExtensions: Set<String> {
        switch self {
        case .markdown: ["md", "markdown", "mdown", "markdn", "mdwn", "mkd", "mkdn", "mdtext", "mdtxt"]
        case .json: ["json"]
        }
    }
}

/// A report ready to be saved: the bytes are made before the panel opens.
public struct ReportFile: Sendable {
    public let kind: ExportKind
    public let data: Data
    public let defaultName: String
}

public enum ExportError: Error, Equatable {
    case noReport
    /// The panel could name the file that was analyzed, and it writes by itself (НФТ-1).
    case sourceExtension
}

/// The export of U-03 (design 1.7 §2): the same report as `xlopt analyze` writes, the same bytes for the same key.
enum ReportExporter {
    /// The longest file name of APFS and HFS+, in bytes of UTF-8.
    private static let nameLimit = 255

    /// The default `redaction` is a new random key on every call: the hashes of two exports can't be matched.
    static func file(
        _ result: AnalysisResult, as kind: ExportKind, language: ReportLanguage,
        redaction: Redaction = .random(profile: .userJSON)
    ) throws -> ReportFile {
        let source = result.file.name.value
        // the panel ends the name with an extension of the format, so only such a source can be chosen in it
        guard !kind.panelExtensions.contains((source as NSString).pathExtension.lowercased()) else {
            throw ExportError.sourceExtension
        }
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
            xloptVersion: xloptVersion)
        let data: Data
        switch kind {
        case .markdown:
            let renderer = MarkdownRenderer(language: language, sections: ReportSections.release01)
            data = Data(renderer.render(report, redaction: redaction).utf8)
        case .json:
            data = try ReportExport.encode(report, redaction: redaction)
        }
        return ReportFile(kind: kind, data: data, defaultName: defaultName(for: source, kind))
    }

    /// `<name without extension>.report.md|json`, not hidden and not too long for the disk.
    static func defaultName(for source: String, _ kind: ExportKind) -> String {
        let suffix = ".report." + kind.fileExtension
        var stem = String((source as NSString).deletingPathExtension.drop { $0 == "." })
        while stem.utf8.count > nameLimit - suffix.utf8.count { stem.removeLast() }
        return stem.isEmpty ? "report." + kind.fileExtension : stem + suffix
    }
}

extension AnalysisSession {
    /// The report on the screen as a file, with a new key each call.
    public func export(_ kind: ExportKind) throws -> ReportFile {
        guard case .report(let result) = state else { throw ExportError.noReport }
        return try ReportExporter.file(result, as: kind, language: language)
    }
}
