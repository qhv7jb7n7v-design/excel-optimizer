/// The root of the JSON report (design 1.5 §2.2; ADR-0007 §8 plus `file`, `export` and `summary`).
/// No path, no time and no duration: the same file gives the same bytes.
public struct AnalysisReport: Encodable, Sendable {
    public let reportFormatVersion: Int
    public let xloptVersion: String
    public let file: FileFacts
    public let export: ExportInfo
    public let summary: ReportSummary
    public let format: FormatInfo
    public let policy: FormatPolicy
    public let findings: [Finding]  // of Preflight, in report order
    public let modules: [ModuleEntry]  // sorted by ModuleID

    public init(
        snapshot: WorkbookSnapshot, file: FileFacts, profile: ExportProfile, corpusKeyID: String?,
        xloptVersion: String
    ) {
        reportFormatVersion = ReportExport.reportFormatVersion
        self.xloptVersion = xloptVersion
        self.file = file
        export = ExportInfo(profile: profile.rawValue, keyID: profile == .corpus ? corpusKeyID : nil)
        summary = ReportSummary(snapshot)
        format = snapshot.format
        policy = snapshot.policy
        findings = snapshot.preflightFindings.inReportOrder
        modules = snapshot.modules.map(ModuleEntry.init)
    }
}

public struct ExportInfo: Encodable, Sendable {
    public let profile: String  // "userJSON" | "corpus"
    public let keyID: String?  // corpus only: first 8 hex of SHA-256(key)

    private enum CodingKeys: String, CodingKey { case profile, keyID }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profile, forKey: .profile)
        try container.encode(keyID, forKey: .keyID)  // null, not an absent key
    }
}

public struct ReportSummary: Encodable, Sendable {
    public let verdict: DisplayVerdict  // F-01 §13
    public let findings: SeverityCounts  // of Preflight and of all modules
    public let modules: ModuleCounts

    init(_ snapshot: WorkbookSnapshot) {
        verdict = snapshot.policy.displayVerdict
        let all = snapshot.preflightFindings + snapshot.modules.flatMap(\.findings)
        findings = SeverityCounts(
            info: all.count { $0.severity == .info }, warning: all.count { $0.severity == .warning },
            error: all.count { $0.severity == .error })
        var completed = 0
        var failed = 0
        var skipped = 0
        for module in snapshot.modules {
            switch module.status {
            case .completed: completed += 1
            case .failed: failed += 1
            case .skipped: skipped += 1
            }
        }
        modules = ModuleCounts(completed: completed, failed: failed, skipped: skipped)
    }
}

public struct SeverityCounts: Encodable, Sendable { public let info, warning, error: Int }

public struct ModuleCounts: Encodable, Sendable { public let completed, failed, skipped: Int }

/// The encodable face of `ModuleResult`, whose report is `any AnalyzerReport`.
public struct ModuleEntry: Encodable, Sendable {
    public let module: ModuleID
    public let schemaVersion: Int
    public let status: ModuleStatus
    public let report: (any AnalyzerReport)?
    public let findings: [Finding]  // in report order

    init(_ result: ModuleResult) {
        module = result.module
        schemaVersion = result.schemaVersion
        status = result.status
        report = result.report
        findings = result.findings.inReportOrder
    }

    private enum CodingKeys: String, CodingKey {
        case module, schemaVersion, status, statusMessage, report, findings
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(module, forKey: .module)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        // the synthesized form of the enum would be {"completed":{}}; ADR-0007 shows a string
        let (name, message): (String, LocalizedText?) =
            switch status {
            case .completed: ("completed", nil)
            case .skipped(let text): ("skipped", text)
            case .failed(let text): ("failed", text)
            }
        try container.encode(name, forKey: .status)
        try container.encode(message, forKey: .statusMessage)
        if let report {
            try report.encode(to: container.superEncoder(forKey: .report))
        } else {
            try container.encodeNil(forKey: .report)
        }
        try container.encode(findings, forKey: .findings)
    }
}

extension [Finding] {
    /// The order of findings in a report: (code, subjects, severity, message key), then as they came.
    public var inReportOrder: [Finding] {
        enumerated().sorted { left, right in
            let (a, b) = (left.element, right.element)
            if a.code != b.code { return a.code < b.code }
            if a.subjects != b.subjects { return a.subjects.lexicographicallyPrecedes(b.subjects) }
            if a.severity != b.severity { return a.severity < b.severity }
            if a.message.key != b.message.key { return a.message.key < b.message.key }
            return left.offset < right.offset
        }.map(\.element)
    }
}
