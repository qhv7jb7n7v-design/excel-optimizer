import XLCore
import XLReport

// What the optimization plan shows (design 2.7 §3.3, §3.4). Plain values: every string is in the language of the
// app and safe to show; raw numbers stay for sorting and tests. `PlanPresenter` builds them. No SwiftUI here.

/// How sure the figures of the selection are (design 2.7 §3.3, "Итог").
public enum PlanEstimateStatus: Sendable, Equatable {
    /// The optimizers' own figures, shown at once: "≈".
    case rough
    /// A dry run for this selection is running.
    case refining
    /// The dry run of this selection answered: to the byte.
    case exact
    /// The dry run failed; saving is still possible, Execution counts for itself.
    case unavailable
}

/// The check of the source before any write (`OptimizationSession.verifySource`).
public enum PlanIntegrity: Sendable, Equatable {
    case checking
    case sound
    /// The parts whose CRC-32 does not match (`crcMismatchInSource`).
    case damaged([PartName])
}

/// The file the plan is made for.
public struct PlanSource: Sendable, Equatable {
    public let name: String
    public let size: Int64?

    public init(name: String, size: Int64?) {
        self.name = name
        self.size = size
    }
}

/// Everything the plan screen is made of: the model gathers it, the presenter turns it into words.
public struct PlanInput: Sendable {
    public let proposal: PlanProposal
    public let source: PlanSource
    public let selection: Set<OpportunityID>
    public let status: PlanEstimateStatus
    /// The dry run of `selection`; used only when `status == .exact` and it is the estimate of this selection.
    public let chosen: SavingsEstimate?
    /// Every operation alone: the figures of unchecked cards, "not offered".
    public let separate: [OpportunityID: PlanSeparate]
    /// The selected ones alone, summed; nil until known.
    public let selected: PlanAmount?
    /// Everything offered alone, summed.
    public let gross: PlanAmount?
    public let counts: [OpportunityID: [OptimizationCount]]
    /// Why the range operations do not reach some sheet or the workbook.
    public let reasons: [Finding]
    /// The names of the sheets, for the cards that name the sheets they change.
    public let sheetNames: [PartName: String]
    /// The rough figure of `selection`.
    public let heuristic: HeuristicEstimate
    public let integrity: PlanIntegrity
    /// The groups ticked inside the card of the names.
    public let nameTicks: Set<NameGroup>
    /// The workbook was corrected first; nil for any other.
    public let repaired: RepairedSizes?

    public init(
        proposal: PlanProposal, source: PlanSource, selection: Set<OpportunityID>, status: PlanEstimateStatus,
        chosen: SavingsEstimate?, separate: [OpportunityID: PlanSeparate] = [:], selected: PlanAmount? = nil,
        gross: PlanAmount? = nil, heuristic: HeuristicEstimate, integrity: PlanIntegrity,
        counts: [OpportunityID: [OptimizationCount]] = [:], reasons: [Finding] = [],
        sheetNames: [PartName: String] = [:], nameTicks: Set<NameGroup> = [],
        repaired: RepairedSizes? = nil
    ) {
        self.proposal = proposal
        self.source = source
        self.selection = selection
        self.status = status
        self.chosen = chosen
        self.separate = separate
        self.selected = selected
        self.gross = gross
        self.counts = counts
        self.sheetNames = sheetNames
        self.reasons = reasons
        self.heuristic = heuristic
        self.integrity = integrity
        self.nameTicks = nameTicks
        self.repaired = repaired
    }
}

/// A corrected workbook may be saved as it is, and its "before" is the workbook the person opened (design 7.2).
public struct RepairedSizes: Sendable, Equatable {
    public let source: Int64
    /// Also the size of a copy with nothing selected.
    public let corrected: Int64

    public init(source: Int64, corrected: Int64) {
        self.source = source
        self.corrected = corrected
    }
}

public struct PlanScreen: Sendable {
    /// Nothing can be written: a banner instead of the cards.
    public enum Availability: Sendable, Equatable {
        case plan
        case unavailable(PlanBanner)
    }

    public let availability: Availability
    /// "Original file: Budget.xlsx · 12.4 MB · not changed"
    public let sourceLine: String
    /// Above the plan: damaged source, incomplete plan. Errors first.
    public let banners: [PlanBanner]
    /// "The workbook is signed: …" (П-4), always over the total when the book is signed.
    public let signedNote: String?
    /// By risk, then by the saving of the full plan, the largest first.
    public let cards: [PlanCard]
    /// "Not offered": the dry run found nothing to gain.
    public let notOffered: [PlanNote]
    /// "What will not be done and why": the findings of the optimizers.
    public let notDone: [PlanNote]
    /// nil: nothing is selected, or the size of the file is unknown.
    public let total: PlanTotal?
    /// The highest risk of the selected operations; nil: nothing selected.
    public let risk: RiskLevel?
    /// "Before saving we ask you to confirm…": only with a MEDIUM operation in the selection.
    public let riskText: String?
    /// The checkboxes and the button are off: the source is damaged or is being checked for the first time.
    public let isLocked: Bool
    public let canSave: Bool
    /// Under the button when it is off: nothing selected, nothing to optimize, the check still runs.
    public let saveHint: String?

    /// The one list under the cards: what will not be done, then what is not offered, numbered anew.
    var kept: [PlanNote] {
        (notDone + notOffered).enumerated().map { index, note in
            PlanNote(id: index + 1, text: note.text, code: note.code, objects: note.objects)
        }
    }
}

public struct PlanBanner: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case error, warning, info }

    public let kind: Kind
    public let text: String
    /// On disclosure: the reasons, the damaged parts.
    public let details: [String]
}

public struct PlanFigure: Sendable, Equatable {
    /// "−2.9 MB", "≈ −8 KB", "—".
    public let text: String
    /// nil when no figure is known.
    public let bytes: Int64?
    /// The optimizer's guess, not a dry run: "≈".
    public let isApproximate: Bool
    /// An unchecked card: what the checkbox would bring. Shown gray.
    public let isIfSelected: Bool
    /// "saving 2.9 MB" for VoiceOver: "approximate" is said in words.
    public let spoken: String
}

public struct PlanCard: Sendable, Equatable, Identifiable {
    public let id: OpportunityID
    public let title: String
    public let summary: String?
    public let risk: RiskLevel
    /// "needs your consent" of a MEDIUM operation; empty for a LOW one, nothing is asked about it.
    public let riskLabel: String
    public let isSelected: Bool
    public let isEnabled: Bool
    public let figure: PlanFigure
    /// Under the figure: the cells of RANGE-001, what a tidy operation does to the size.
    public let detail: String?
    /// For the report after the write: "was N, became M".
    public let counts: [OptimizationCount]
    /// MEDIUM: what will be lost; confirmed in the sheet when saving.
    public let warning: String?
    /// "Sheets: “Form”, “List” and 3 more": the sheets the operation changes, when the card names them.
    public var sheets: String? = nil
    /// Every one of them, when the line above holds only the first.
    public var allSheets: [String] = []
    /// The operation id for the disclosure: "PKG-001".
    public let code: String
    /// One element for VoiceOver: "Pack the file more tightly, saving 2.9 MB".
    public let spoken: String
    /// "selected" / "not selected".
    public let spokenState: String
    /// The groups inside the card of the names; empty for every other card.
    public var groups: [PlanNameGroup] = []
    /// The groups answer: not while the source is being checked or is damaged. They answer with nothing ticked,
    /// when the checkbox of the card does not.
    public var groupsAnswer = false
    /// What stays and why: names held by names that stay, links that wait for names.
    public var notes: [String] = []
    /// The card has a list of names or links to look through.
    public var hasList = false

    /// The name, the consent when it is needed, the figure.
    static func spoken(title: String, consent: String, figure: String, _ localizer: Localizer) -> String {
        consent.isEmpty
            ? localizer.string(UIKey.optimizeCardSpokenPlain.rawValue, [.literal(title), .literal(figure)])
            : localizer.string(
                UIKey.optimizeCardSpoken.rawValue, [.literal(title), .literal(consent), .literal(figure)])
    }
}

/// The card of the names is not an operation: its four groups are.
public enum NameCardID {
    public static let card = OpportunityID(rawValue: "NAME-001")
}

public struct PlanNameGroup: Sendable, Equatable, Identifiable {
    public let id: OpportunityID
    /// "Broken (#REF!): 12"
    public let title: String
    public let isTicked: Bool
}

/// A line of "not offered" or "not done": the words, and the technical details on disclosure.
public struct PlanNote: Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let code: String
    public let objects: [String]
}

public struct PlanTotal: Sendable, Equatable {
    public let status: PlanEstimateStatus
    public let sourceSize: Int64
    public let resultSize: Int64
    public var savedBytes: Int64 { sourceSize - resultSize }
    /// "12.4 MB → 9.1 MB"; "≈" in front of the second figure while it is rough.
    public let sizesText: String
    /// "−3.3 MB (−26 %)"
    public let savedText: String
    /// "approximately" / "refining…" / "✓ exact" / "estimate unavailable"
    public let statusText: String
    /// "of which service: 2 KB": only for an exact figure, on disclosure.
    public let overheadText: String?
    /// "Selected, each alone: 3.4 MB" and "All offered, each alone: 4.1 MB"; nil while unknown.
    public let selectedText: String?
    public let grossText: String?
    /// Why the selected alone are more than they give together; nil when they are not.
    public let sharedNote: String?
    /// "Total of the selection: …" for VoiceOver.
    public let spoken: String
}
