import XLCore
import XLReport

// What the report screen shows (design 1.7 §2, §3). Plain values: every string is in the language of the app
// and safe to show, raw numbers stay for sorting. `ReportPresenter` builds them.

public struct ReportScreen: Sendable {
    public enum Section: String, Sendable, CaseIterable, Identifiable {
        case overview, findings, weightMap, structure, images, styles, optimize

        public var id: String { rawValue }
    }

    public let verdict: VerdictPresentation
    public let file: ReportFileSummary
    /// Empty for a refused file: the explanation screen takes their place.
    public let sections: [Section]
    public let errorCount, warningCount, noteCount: Int
    /// "Errors: 1, warnings: 0, notes: 2"
    public let findingsSummary: String
    /// Of Preflight and of all modules, the worst first; only the groups that have something.
    public let findingGroups: [ReportFindingGroup]
    /// The section "Problems": what of `findingGroups` is a problem, by topic, and the rest.
    public let problems: [ReportProblemTopic]
    public let noteGroups: [ReportFindingGroup]
    /// The three heaviest categories, for the overview.
    public let heaviest: [ReportCategoryRow]
    public let weightMap: ReportModule<ReportWeightMap>?
    public let structure: ReportModule<ReportStructure>?
    public let images: ReportModule<ReportImages>?
    public let styles: ReportModule<StylesDigest>?

    /// The sections of the sidebar. "Optimization", when the file has a plan, comes right after the overview.
    func sections(withOptimization: Bool) -> [Section] {
        guard withOptimization, let first = sections.first else { return sections }
        return [first, .optimize] + sections.dropFirst()
    }

    /// The problems say the workbook may not open in Excel.
    var mayNotOpen: Bool {
        problems.contains { $0.topic == .opening }
    }
}

public struct ReportFileSummary: Sendable, Equatable {
    public let name: String  // for the title of the window
    public let nameLine, sizeLine, sha256Line: String
    public let typeLine: String?  // nil for a file that is not a workbook
    public let strictNote, signedNote: String?
}

public struct ReportFindingRow: Sendable, Equatable, Identifiable {
    public let id: Int
    public let severity: Severity
    public let message: String
    // technical details, shown on disclosure
    public let code: String
    public let module: String
    public let objects: [String]
}

public struct ReportFindingGroup: Sendable, Equatable, Identifiable {
    public let severity: Severity
    public let title: String
    public let rows: [ReportFindingRow]

    public var id: Severity { severity }
}

public struct ReportProblemTopic: Sendable, Equatable, Identifiable {
    public let topic: ProblemTopic
    public let title: String
    public let rows: [ReportProblemRow]

    public var id: ProblemTopic { topic }
}

/// The same problem of several places is one row.
public struct ReportProblemRow: Sendable, Equatable, Identifiable {
    /// The head of the row and its details: code, module and places.
    public let finding: ReportFindingRow
    public let wordings: [String]
    /// A label of its own and the text under it.
    public let why, advice: ReportFact?
    /// A whole line: "Can be fixed by: …".
    public let fix: String?
    /// Of `wordings`: how many more its last line counts.
    public var unlisted = 0
    /// "Repair the Workbook" can take it away.
    public var isRepairable = false

    public var id: Int { finding.id }
}

/// A module section: its status and findings, and the content when it completed.
public struct ReportModule<Content: Sendable>: Sendable {
    public enum Outcome: Sendable, Equatable {
        case completed
        case failed(String)  // the words to show
        case skipped(String)
    }

    public let module: ModuleID
    public let title: String
    public let outcome: Outcome
    public let findings: [ReportFindingRow]
    public let content: Content?  // nil unless completed
}

/// A line "label: value".
public struct ReportFact: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let value: String
}
