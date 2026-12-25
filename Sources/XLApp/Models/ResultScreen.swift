import XLCore

// What the report "before / after" shows (design 2.7 §3.6). Plain values in the language of the app; raw numbers
// stay for the bars, the sums and tests. `ResultPresenter` builds them. No SwiftUI here.

public struct ResultScreen: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// The copy is written and passed the check.
        case saved
        /// The dry run inside the write found no byte to save: no copy was made.
        case nothingToOptimize
    }

    public let outcome: Outcome
    /// "The optimized copy is saved, the file check passed".
    public let headline: String
    /// Under the headline when there is no copy: why, and that the original is not changed.
    public let explanation: String?
    /// The name of the copy; nil without a copy.
    public let fileName: String?
    /// The whole path, on disclosure only.
    public let path: String?
    /// Before and after; empty without a copy.
    public let bars: [ResultBar]
    /// "−3.3 MB (−26 %)"
    public let savedText: String
    /// `sourceSize − resultSize`.
    public let savedBytes: Int64
    public let operationHeader: String
    public let savedHeader: String
    /// One per selected operation, then "service" when it is not zero. `Σ bytes == savedBytes`.
    public let rows: [ResultRow]
    /// "Result check: passed — parts checked: 37"
    public let verification: String
    public let verificationPassed: Bool
    /// "The look of the sheets is checked: sheets 2", or that no sheet was changed.
    public internal(set) var semantics: String
    /// nil: no sheet was changed by rule, so nothing was to check.
    public internal(set) var semanticsPassed: Bool?
    /// Under the checks: the copy was not opened in Excel, the user is to look at it. nil without a copy.
    public let notExcel: String?
    public let checksTitle: String
    public let checks: [ResultCheck]
    public let notDoneTitle: String
    public let notDone: [ResultNote]
    public let detailsTitle: String
    public let details: ResultDetails
    /// For VoiceOver when the screen appears.
    public let spoken: String
}

public struct ResultBar: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let bytes: Int64
    public let text: String
    /// Of the larger of the two sizes: 0...1.
    public let fraction: Double
}

public struct ResultRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// Positive: the saving; negative: the operation made the file larger.
    public let bytes: Int64
    public let text: String
    /// "was N, became M" of an operation counted in things.
    public let detail: String?
    public let isService: Bool
}

public struct ResultCheck: Sendable, Equatable, Identifiable {
    public let check: L1Check
    public let label: String
    public let passed: Bool

    public var id: L1Check { check }
}

public struct ResultNote: Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    /// The technical code and objects, on disclosure.
    public let details: [String]
}

public struct ResultDetails: Sendable, Equatable {
    public let partHeader: String
    public let actionHeader: String
    public let beforeHeader: String
    public let afterHeader: String
    public let parts: [ResultPart]
    /// "Compression: libdeflate …"
    public let codecs: String
    public let sha256: String
    public let durations: String
    /// Only when the copy needed ZIP64 records.
    public let zip64: String?
}

public struct ResultPart: Sendable, Equatable, Identifiable {
    public let part: String
    public let kind: PartOutcome.Kind
    public let action: String
    /// Compressed sizes, as in the file.
    public let before: String
    public let after: String

    public var id: String { part }
}
