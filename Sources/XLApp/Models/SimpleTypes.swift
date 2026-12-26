import XLCore

// The contract of the simple view (design 6.1): types only. The rules make a `SimplePlan`, the presenter turns it into
// screens of ready words, the views draw them, the frame draws `SimpleChromeModel`. No logic and no SwiftUI here.

/// "Workbook · Findings · Permissions · Copy", or "Workbook · Repair · Permissions · Copy". The raw values are the
/// order: a step with a lower one is behind.
public enum SimpleStep: Int, Sendable, CaseIterable {
    case book, repair, found, permissions, copy

    /// Of a workbook that needs no repair; `repair` is not among them.
    public static let allCases: [SimpleStep] = [.book, .found, .permissions, .copy]
    /// Of a workbook that is repaired (design 7.2); without `.permissions` when nothing is asked.
    public static let repairCases: [SimpleStep] = [.book, .repair, .permissions, .copy]

    public var title: UIKey {
        switch self {
        case .book: .simpleStepBook
        case .repair: .repairStep
        case .found: .simpleStepFound
        case .permissions: .simpleStepPermissions
        case .copy: .simpleStepCopy
        }
    }

    /// "Replacements" instead of "Repair".
    public func title(_ mode: ContentMode) -> UIKey { self == .repair && mode == .adapt ? .googleStep : title }
}

// MARK: Rules

/// One checkbox of the step "Permissions": the operations it selects and the consent it gives.
public struct SimpleQuestion: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case signature, names, plainNames, futureFormat, blankSheets, rules, styleMerge, printer, macros, fromAdvanced
    }

    /// Stable: "signature", "names", "plainNames", "futureFormat", "blankSheets", "rules", "styleMerge", "printer", "macros",
    /// "adv.<OpportunityID>".
    public let id: String
    public let kind: Kind
    /// What the tick selects; empty for the signature.
    public let opportunities: Set<OpportunityID>
    /// What the tick consents to: all the confirmations of `opportunities`, whichever of them end up selected.
    public let grants: Set<WriteConfirmation>
    /// nil: not known, or not worth a figure.
    public let savedBytes: Int64?
    /// Without it nothing can be saved: the signature.
    public let isRequired: Bool
    /// It removes every reason why Excel may not open the workbook. Only when that is certain.
    public let fixesOpening: Bool
    /// All the reasons are in names, but whether those that go are the ones is not known: no promise.
    public var mightFixOpening = false
    /// `.names`, `.plainNames`: the names that go (0: only links are offered). `.printer`: the sheets. 0 for the others.
    public var count = 0
    /// `.names`, `.plainNames`: the links that go with the names; 0 for the others.
    public var links = 0
    /// What the modules of `opportunities` could not see in the workbook, by the codes of their findings.
    public var warnings: Set<String> = []
    /// So many styles go that Excel saves the copy faster.
    public var savesFaster = false
    /// The same question for the operations that were selected when the plan was made; empty unless they were only
    /// some of `opportunities`.
    public var parts: [SimpleQuestion] = []

    /// What the row has to say with this selection: about the selected operations when only some of them are, about
    /// all that the tick gives otherwise.
    func shown(for selection: Set<OpportunityID>) -> SimpleQuestion {
        let chosen = opportunities.intersection(selection)
        if chosen.isEmpty || chosen == opportunities { return self }
        if let part = parts.first(where: { $0.opportunities == chosen }) { return part }
        // not counted (an operation was left out after an error): no number and no promise rather than a wrong one
        return SimpleQuestion(
            id: id, kind: kind, opportunities: chosen, grants: grants, savedBytes: nil, isRequired: isRequired,
            fixesOpening: false, warnings: warnings)
    }
}

/// What the app takes by itself, what it asks about and what it leaves to the advanced view.
public struct SimplePlan: Sendable, Equatable {
    /// LOW only (НФТ-5).
    public let automatic: Set<OpportunityID>
    /// The signature first, then its own, then those of `.fromAdvanced`.
    public let questions: [SimpleQuestion]
    /// What the simple view does not ask about and nobody has selected.
    public let advancedOnly: Set<OpportunityID>
    public let advancedOnlyBytes: Int64
    /// `advancedOnlyBytes` are as many as would be worth a question.
    public var hasMoreInAdvanced = false
    /// The automatic ones take away so many styles that Excel saves the copy faster: a reason for it of its own.
    public var savesFaster = false

    /// The one condition of the step "Permissions": macros alone do not make it.
    public var needsPermissions: Bool { !questions.isEmpty }
}

/// Why the workbook cannot be optimized: `DisplayVerdict` alone does not tell an add-in from faults in the file.
public enum SimpleRefusal: Sendable, Equatable, CaseIterable {
    case legacyXls, encrypted, corrupted, analysisOnly, wrongExtension, addIn, notSpreadsheet, unsupported
}

public enum SimpleFinding: Sendable, Equatable {
    /// The plan is still being made.
    case loading
    case optimizable
    case compact
    case refused(SimpleRefusal)
    /// The file is fine, but there is no plan (modules failed): the words of the banner of the plan. Not `compact`.
    case noPlan(String)
}

/// What the main button of an error offers after a failed check.
public enum SimpleRetry: Sendable, Equatable {
    /// The check named exactly one operation.
    case without(OpportunityID)
    /// It named none or several, or this is the second refusal in a row.
    case packOnly
}

// MARK: Frame

public enum SimpleAction: Sendable, Equatable {
    case next, back, save, cancelWrite
    case retry(SimpleRetry)
    case chooseTargetAgain, reopen, openInExcel, showInFinder, anotherBook
    /// "Adapt for Excel" of a workbook that opens as it is.
    case adapt
}

public struct SimpleButton: Sendable, Equatable {
    public let title: String
    public let action: SimpleAction
    /// Off only with `SimpleChromeModel.notice` that says why, and for a write that is being committed.
    public var isEnabled = true
}

/// What the frame draws: the steps, the line about the original, the buttons. Not for the empty window and the
/// analysis, which both views share.
public struct SimpleChromeModel: Sendable, Equatable {
    /// Without `.permissions` when nothing is asked.
    public let steps: [SimpleStep]
    public let current: SimpleStep
    /// The copy is saved: every step is behind.
    public let isDone: Bool
    /// "Step 2 of 4: Findings"
    public let spokenStep: String
    /// "The original file “…” is not changed.", with "It will be 5.1 MB." on the step "Permissions".
    public let safeLine: String
    /// Over the buttons: the write was cancelled, the original is being checked, nothing to save yet, Excel did
    /// not open the copy.
    public var notice: String?
    public let primary: SimpleButton?
    public let back: SimpleButton?
    public var extra: [SimpleButton] = []
    /// Whose name the step `.repair` has.
    public var mode = ContentMode.repair
}

// MARK: Screens

/// "8.4 MB → 5.1 MB", "smaller by 3.3 MB (39%)".
public struct SimpleSizes: Sendable, Equatable {
    public let sizes: String
    /// nil when the copy is not smaller.
    public let less: String?
    /// "refining…"; nil when the figure is exact.
    public var status: String?
    public let spoken: String
}

public struct SimpleLine: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case plain, warning, passed }

    /// The symbol of `.warning` and `.passed` is hidden from VoiceOver: the words say it.
    public var kind = Kind.plain
    public let text: String
}

public struct SimpleItem: Sendable, Equatable, Identifiable {
    public let id: Int
    /// Empty: a plain paragraph, `text` is all there is.
    public let title: String
    public var text: String?
    /// "−2.9 MB"
    public var figure: String?
}

/// "What exactly we remove", "What is wrong with the workbook (2)", "Details".
public struct SimpleDisclosure: Sendable, Equatable, Identifiable {
    /// The title is unique on its screen.
    public var id: String { title }
    public let title: String
    public let items: [SimpleItem]
}

/// Why Excel may not open the workbook and what the copy changes about it: the first thing on the step "Findings".
public struct SimpleOpening: Sendable, Equatable {
    /// At most `reasonLimit`: what is wrong, with the sheet and the cells, and the advice.
    public let reasons: [SimpleItem]
    /// "More reasons: N"
    public var more: SimpleDisclosure?
    /// Whether the copy is any better; nil when there is no copy to speak of.
    public var outcome: String?

    public static let reasonLimit = 2
}

/// Step 2 in all its states: can be optimized, already compact, refused.
public struct SimpleFoundScreen: Sendable, Equatable {
    public var title: String
    /// Excel may not open the workbook: `title` says so, and `sizeTitle` is the heading of all that is below.
    public var opening: SimpleOpening?
    public var sizeTitle: String?
    /// nil without a plan.
    public var sizes: SimpleSizes?
    /// At most `lineLimit`, a `.warning` last; one more over `problemAction`.
    public var lines: [SimpleLine]
    public var details: [SimpleDisclosure] = []
    /// The place for an action about a problem, under what `opening` says and above the size, else under the last
    /// line. "Repair the Workbook" has a step of its own.
    public var problemAction: SimpleButton?
    /// There is nothing to make smaller, and `lines` say that a copy is not needed.
    public var isCompact = false

    public static let lineLimit = 4
}

public struct SimpleQuestionRow: Sendable, Equatable, Identifiable {
    /// Of the `SimpleQuestion`.
    public let id: String
    public let title: String
    /// The consequence, whole: the tick is the consent to it.
    public let text: String
    /// "−0.9 MB"
    public var figure: String?
    public let isOn: Bool
    public let isRequired: Bool
    /// Off: the exact figures have shown that it takes nothing away, and `text` says so.
    public var isEnabled = true
    /// "title, consequence, saving"; the state is the value of the checkbox.
    public let spoken: String
}

/// Step 3.
public struct SimplePermissionsScreen: Sendable, Equatable {
    public let title: String
    /// "Tick what you agree with…"; nil when only the signature is asked about.
    public let hint: String?
    /// The signature first.
    public let questions: [SimpleQuestionRow]
    /// Over `advanced`; nil when it is empty.
    public var advancedTitle: String?
    public var advanced: [SimpleQuestionRow] = []
    /// After "Save the Copy…" without the tick at the signature: announced, and the focus goes to that checkbox.
    public var signatureHint: String?
    /// "Up to 0.4 MB more can be removed in the advanced view."
    public var rest: SimpleDisclosure?
}

/// Step 4 in all its states.
public enum SimpleCopyScreen: Sendable, Equatable {
    case writing(SimpleWriting)
    case saved(SimpleSaved)
    /// Also for "there is nothing to optimize": no copy, and it is not an error.
    case stopped(SimpleStopped)
}

public struct SimpleWriting: Sendable, Equatable {
    public enum Stage: Sendable, Equatable { case writing, comparing }

    public let stage: Stage
    /// "Writing the copy…"
    public let title: String
    /// "The original file is open for reading only."
    public let note: String
    /// 0...1; nil while the total is not known.
    public let fraction: Double?
}

public struct SimpleSaved: Sendable, Equatable {
    public let title: String
    public let fileName: String
    public let sizes: SimpleSizes
    /// The checks (`.passed`), then the words about Excel, the macros and a template.
    public let lines: [SimpleLine]
    /// "What we removed from the workbook": a smaller file alone does not tell that it is cleaner.
    public var cleanup: SimpleCleanup?
    /// "What was removed and what was checked"
    public let details: SimpleDisclosure
    /// What the repair changed; nil for a workbook that needed none.
    public var repair: RepairSavedPart?
}

public struct SimpleCleanup: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        /// "Names"
        public let title: String
        /// "28,231 → 69"; nil when it is not known how many there were.
        public let change: String?
        /// "(−28,162)"
        public let removed: String
        public let spoken: String
    }

    /// nil without rows.
    public let title: String?
    public let rows: [Row]
    /// What the denser packing gave, or that nothing else was done.
    public let note: String?
}

public struct SimpleStopped: Sendable, Equatable {
    public let title: String
    /// Why; one or two sentences.
    public let reason: String
    /// "The original file is intact…"; nil when `reason` says it.
    public let assurance: String?
    public var details: SimpleDisclosure?
}
