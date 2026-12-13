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

/// What is kept of the analyzed file for the export: which file on the disk it is, links followed, and the
/// extension of its real name. No URL (design 1.7, У-11).
public struct SourceMark: Sendable, Equatable {
    let device: dev_t?
    let inode: ino_t?
    let realExtension: String

    /// Taken while the access to `file` is open.
    init(_ file: URL) {
        let status = Self.status(of: file)
        device = status?.st_dev
        inode = status?.st_ino
        realExtension = file.resolvingSymlinksInPath().pathExtension.lowercased()
    }

    /// Whether `target` leads to the analyzed file: by the same name, a link or a hard link.
    func isSameFile(as target: URL) -> Bool {
        guard let status = Self.status(of: target) else { return false }
        return status.st_dev == device && status.st_ino == inode
    }

    private static func status(of file: URL) -> stat? {
        var status = stat()
        return stat(file.path, &status) == 0 ? status : nil
    }
}

/// A report ready to be saved: the bytes are made before the panel opens.
public struct ReportFile: Sendable {
    public let kind: ExportKind
    public let data: Data
    public let defaultName: String
    let source: SourceMark?
}

public enum ExportError: Error, Equatable {
    case noReport
    /// The analyzed file has an extension of the format, so the panel could name it (НФТ-1).
    case sourceExtension
    /// The chosen target leads to the analyzed file, or to a file of another kind behind a link (НФТ-1).
    case protectedTarget
}

/// The only write of the app (design 1.7 §2): whole or not at all, never into the analyzed file.
enum ReportWriter {
    static func write(_ report: ReportFile, to target: URL) throws {
        let realExtension = target.resolvingSymlinksInPath().pathExtension.lowercased()
        guard report.source?.isSameFile(as: target) != true, report.kind.panelExtensions.contains(realExtension)
        else { throw ExportError.protectedTarget }
        try report.data.write(to: target, options: .atomic)
    }

    /// The words of the alert.
    static func failureText(_ error: any Error, localizer: Localizer) -> String {
        let reason =
            switch error as? ExportError {
            case .sourceExtension: localizer.string(UIKey.exportSourceExtension.rawValue)
            case .protectedTarget: localizer.string(UIKey.exportProtectedTarget.rawValue)
            case .noReport, nil: error.localizedDescription
            }
        return localizer.string(UIKey.exportFailed.rawValue, [.literal(reason)])
    }
}

/// The export of U-03 (design 1.7 §2): the same report as `xlopt analyze` writes, the same bytes for the same key.
enum ReportExporter {
    /// The longest file name of APFS and HFS+, in bytes of UTF-8.
    private static let nameLimit = 255

    /// The default `redaction` is a new random key on every call: the hashes of two exports can't be matched.
    static func file(
        _ result: AnalysisResult, as kind: ExportKind, language: ReportLanguage, source mark: SourceMark? = nil,
        redaction: Redaction = .random(profile: .userJSON)
    ) throws -> ReportFile {
        let source = result.file.name.value
        // the panel ends the name with an extension of the format, so such a source could be chosen in it; a
        // source opened through a link counts by the name of the real file too
        let extensions = [(source as NSString).pathExtension.lowercased(), mark?.realExtension]
        guard !extensions.contains(where: { $0.map(kind.panelExtensions.contains) ?? false }) else {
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
        return ReportFile(kind: kind, data: data, defaultName: defaultName(for: source, kind), source: mark)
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
        return try ReportExporter.file(result, as: kind, language: language, source: source)
    }
}
