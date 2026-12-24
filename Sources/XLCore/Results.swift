import Foundation

public enum ModuleStatus: Codable, Sendable, Hashable {
    case completed
    case skipped(LocalizedText)  // reserved: module disabled by settings (not used in 0.1)
    case failed(LocalizedText)
}

public struct ModuleResult: Sendable {
    public let module: ModuleID
    public let schemaVersion: Int
    public let status: ModuleStatus
    public let report: (any AnalyzerReport)?  // nil unless completed
    public let findings: [Finding]

    public init(
        module: ModuleID, schemaVersion: Int, status: ModuleStatus, report: (any AnalyzerReport)?,
        findings: [Finding]
    ) {
        self.module = module
        self.schemaVersion = schemaVersion
        self.status = status
        self.report = report
        self.findings = findings
    }
}

public struct WorkbookSnapshot: Sendable {
    public let format: FormatInfo
    public let policy: FormatPolicy
    public let preflightFindings: [Finding]
    public let modules: [ModuleResult]  // sorted by ModuleID

    public init(format: FormatInfo, policy: FormatPolicy, preflightFindings: [Finding], modules: [ModuleResult]) {
        self.format = format
        self.policy = policy
        self.preflightFindings = preflightFindings
        self.modules = modules.sorted { $0.module < $1.module }
    }
}

public enum ReportExport {
    public static let reportFormatVersion = 1

    /// Reports are written by `document`; this alone leaves some characters as they are.
    static func makeEncoder(_ redaction: Redaction, topics: FindingTopics? = nil) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.userInfo[.redaction] = redaction
        if let topics { encoder.userInfo[.findingTopics] = topics }
        return encoder
    }

    /// The bytes of a JSON report, ending with a newline. The redaction must be of the profile the report
    /// names in `export`: a report cannot say "corpus" and carry names in clear.
    public static func encode(
        _ report: AnalysisReport, redaction: Redaction, topics: FindingTopics? = nil
    ) throws -> Data {
        guard report.export.profile == redaction.profile.rawValue else {
            throw EncodingError.invalidValue(
                report.export.profile,
                EncodingError.Context(codingPath: [], debugDescription: "Redaction of another export profile"))
        }
        return try document(report, redaction: redaction, topics: topics)
    }

    /// Any report as the bytes of a JSON file, ending with a newline and safe to print in a terminal.
    public static func document(
        _ report: some Encodable, redaction: Redaction, topics: FindingTopics? = nil
    ) throws -> Data {
        var data = JSONSafety.escaped(try makeEncoder(redaction, topics: topics).encode(report))
        data.append(0x0A)
        return data
    }
}
