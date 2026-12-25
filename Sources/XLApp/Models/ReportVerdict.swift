import XLCore
import XLReport

extension FormatPolicy {
    /// Without what a repair takes away (ADR-0015 §5): a relationship to a part that is not there. nil: something else
    /// forbids a copy, and no repair helps.
    var repairable: FormatPolicy? {
        guard writeBlockers.allSatisfy({ $0 == .brokenRelationship }) else { return nil }
        guard !writeBlockers.isEmpty else { return self }
        // such a blocker is known only of a workbook that was read
        return FormatPolicy(
            verdict: .spreadsheet, canAnalyze: canAnalyze, writeScope: writeScope,
            writeConfirmations: writeConfirmations)
    }
}

/// The one place that says how a verdict looks and reads (design 1.7 §2).
public struct VerdictPresentation: Sendable, Equatable {
    /// Never the only carrier of the meaning: there is a symbol and words as well.
    public enum Tone: Sendable, Equatable { case good, caution, problem }

    public let verdict: DisplayVerdict
    public let title: String
    public let symbol: String  // SF Symbol
    public let tone: Tone
    /// The file is not analyzed: an explanation instead of the sections.
    public let isRefusal: Bool
    public let advice: String?  // what to do with a refused file
    public let blockersTitle: String?
    public let blockers: [String]  // why writing is off
    public let confirmationsTitle: String?
    public let confirmations: [String]

    public init(policy: FormatPolicy, localizer: Localizer) {
        let verdict = policy.displayVerdict
        let look = Self.look(of: verdict)
        self.verdict = verdict
        title = localizer.string(look.title.rawValue)
        symbol = look.symbol
        tone = look.tone
        isRefusal = look.advice != nil
        advice = look.advice.map { localizer.string($0.rawValue) }
        blockers = policy.writeBlockers.map { localizer.string("md.blocker.\($0.rawValue)") }
        blockersTitle = blockers.isEmpty ? nil : localizer.string("md.blockers")
        confirmations = policy.writeConfirmations.map { localizer.string("md.confirmation.\($0.rawValue)") }
        confirmationsTitle = confirmations.isEmpty ? nil : localizer.string("md.confirmations")
    }

    private static func look(of verdict: DisplayVerdict) -> (title: UIKey, symbol: String, tone: Tone, advice: UIKey?) {
        switch verdict {
        case .supported: (.verdictSupported, "checkmark.circle.fill", .good, nil)
        case .packageOnly: (.verdictPackageOnly, "shippingbox.fill", .caution, nil)
        case .analysisOnly: (.verdictAnalysisOnly, "eye.fill", .caution, nil)
        case .encrypted: (.verdictEncrypted, "lock.fill", .problem, .adviceEncrypted)
        case .legacyXls: (.verdictLegacyXls, "clock.arrow.circlepath", .problem, .adviceLegacyXls)
        case .notSpreadsheet: (.verdictNotSpreadsheet, "questionmark.circle.fill", .problem, .adviceNotSpreadsheet)
        case .corrupted: (.verdictCorrupted, "exclamationmark.triangle.fill", .problem, .adviceCorrupted)
        case .unsupported: (.verdictUnsupported, "xmark.octagon.fill", .problem, .adviceUnsupported)
        }
    }
}
