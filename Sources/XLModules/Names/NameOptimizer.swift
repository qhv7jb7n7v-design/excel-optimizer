// NAME-001 — unused and broken defined names (techcard NAME-001, design 4.2, ADR-0013).
//
// Detection only: `BookUse` finds the unused names, each group of them is an operation of its own, and the Planner
// decides which go once it knows what is selected. A selected group may remove nothing, when names left behind mention
// all of it: that is an outcome of the plan, not an error.

import XLCore
import XLPackage

/// Offers to cut the unused names, by group: broken, of other workbooks, ordinary, hidden. MEDIUM, `tidy`: worth
/// writing even when the file gets no smaller.
public struct NameOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "NAME-001")
    public var id: ModuleID { Self.moduleID }

    /// What the user finds ticked inside the card, once it is opened; the operations themselves are never selected
    /// by default (НФТ-5). With a computed `INDIRECT` in the workbook only `broken` has names to offer.
    public static let groupsTickedByDefault: [NameGroup] = [.broken, .external]

    /// Confirmations the user has refused.
    private let declined: Set<WriteConfirmation>
    private let factory = FindingFactory(module: NameOptimizer.moduleID)

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    public static func opportunityID(of group: NameGroup) -> OpportunityID {
        OpportunityID(rawValue: "\(moduleID.rawValue).\(name(of: group))")
    }

    private static func name(of group: NameGroup) -> String {
        switch group {
        case .broken: "broken"
        case .external: "external"
        case .ordinary: "ordinary"
        case .hidden: "hidden"
        }
    }

    /// Ordinary names, hidden or not, may have been made for use from outside: they need a word of their own, or one
    /// confirmation would take all four groups (NAME-001, 10).
    static func confirmations(of group: NameGroup) -> [WriteConfirmation] {
        switch group {
        case .broken, .external: [.definedNameRemoval]
        case .ordinary, .hidden: [.definedNameRemoval, .plainNameRemoval]
        }
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty,
            !declined.contains(.definedNameRemoval),
            let use = try await BookUse.load(from: package, context: context),
            // of a workbook with links only, LINK-001 says what is wrong
            use.table.count > 0 || use.linkCount == 0
        else { return OptimizerOutput() }

        guard let basis = use.basis else { return OptimizerOutput(findings: use.obstacleFindings(factory)) }
        guard !basis.candidates.isEmpty else {
            let count = TextArgument.integer(Int64(use.table.count))
            return OptimizerOutput(
                findings: [factory.finding("nothingUnused", .info, arguments: [count])]
                    + use.warningFindings(factory))
        }

        let edit = FormulaPartEdit(names: IndexedCut(total: basis.names, indices: basis.candidates.map(\.index)))
        let tally: FormulaPartTally
        switch try BookEdits.locate(edit, in: basis.workbook, package, context.limits) {
        case .success(let found): tally = found
        case .failure(let problem):
            return OptimizerOutput(findings: [factory.partUnreadable(basis.workbook, problem)])
        }
        // the names in the order of `candidates`, which is that of the cut
        var bytes: [NameGroup: Int64] = [:]
        for (candidate, cut) in zip(basis.candidates, tally.names) { bytes[candidate.group, default: 0] += cut }

        let opportunities = NameGroup.allCases.compactMap { group -> OptimizationOpportunity? in
            let confirmations = Self.confirmations(of: group)
            guard let cut = bytes[group], declined.isDisjoint(with: confirmations) else { return nil }
            return OptimizationOpportunity(
                id: Self.opportunityID(of: group), module: id, risk: .medium, confirmations: confirmations,
                heuristic: SizeEstimate(
                    bytes: context.compressed(cut, of: basis.workbook), confidence: Fixed1(rounding: 0.5)),
                changeSet: ChangeSet([], book: BookChange(basis: basis, part: .names(group))), benefit: .tidy)
        }
        return OptimizerOutput(
            opportunities: opportunities, findings: opportunities.isEmpty ? [] : use.warningFindings(factory))
    }
}

/// Whether the plan's edit of the workbook can be made: the cutter answers here as it will at the write. What it would
/// refuse is not offered, and the rest of the plan stays possible.
enum BookEdits {
    enum Outcome {
        case success(FormulaPartTally)
        case failure(PackageEdits.Problem)
    }

    /// Throws `PartReadError.io` and `CancellationError` only.
    static func locate(
        _ edit: FormulaPartEdit, in part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Outcome {
        do {
            return .success(try FormulaPartCutter.locate(edit, in: package.stream(part), limits: limits).tally)
        } catch let error as FormulaPartCutError {
            switch error {
            case .splice(.unsupportedEncoding): return .failure(.unsupportedEncoding)
            case .unexpectedMarkup: return .failure(.unexpectedMarkup)
            case .splice(.cancelled): throw CancellationError()
            case .splice(.read(.io(let code))): throw PartReadError.io(errno: code)
            default: return .failure(.malformed)
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return .failure(.malformed)
        }
    }
}

extension AnalysisContext {
    /// `bytes` of the text of a part at the compression of the whole part: a figure to show before the dry-run.
    fileprivate func compressed(_ bytes: Int64, of part: PartName) -> Int64 {
        guard bytes > 0, let entry = index.entry(for: part), entry.uncompressedSize > 0 else { return 0 }
        return Int64(Double(bytes) * Double(entry.compressedSize) / Double(entry.uncompressedSize))
    }
}

extension BookUse {
    /// Longer lists of parts are cut; the count is exact.
    private static let subjectLimit = 100

    /// Why nothing is offered. Arguments: the limit, or the first part that cannot be read and how many there are.
    func obstacleFindings(_ factory: FindingFactory) -> [Finding] {
        obstacles.map { obstacle in
            var arguments: [TextArgument] = []
            var subjects: [ObjectRef] = []
            switch obstacle {
            case .sharedWorkbookHistory, .linkListBroken: break
            case .unreadablePart:
                arguments = unreadable.prefix(1).map { .part($0) } + [.integer(Int64(unreadable.count))]
                subjects = unreadable.prefix(Self.subjectLimit).map { .part($0) }
            case .tooManyNames: arguments = [.integer(Int64(NameUse.limit))]
            case .tooManyLinks: arguments = [.integer(Int64(LinkUse.limit))]
            case .tooManyMentions: arguments = [.integer(Int64(Self.mentionLimit))]
            }
            return factory.finding(obstacle.rawValue, .warning, arguments: arguments, subjects: subjects)
        }
    }

    /// What the search could not see.
    func warningFindings(_ factory: FindingFactory, _ shown: [Warning] = Warning.allCases) -> [Finding] {
        warnings.filter(shown.contains).map { factory.finding($0.rawValue, .warning) }
    }
}
