import XLCore
import XLModules
import XLReport

/// What the simple view takes by itself, what it asks about and what it leaves to the advanced view (design 6.1,
/// section 4). A pure function of the proposal: no words, no model, no reading of the file.
public enum SimpleQuestions {
    /// When an operation is worth a question, and a copy without questions worth making. Bytes alone would leave out
    /// what is done for the speed of Excel.
    public struct Threshold: Sendable, Equatable {
        /// That much is worth a question in a file of any size.
        var bytes: Int64 = 100_000
        var percentOfFile: Int64 = 1
        /// The least for `percentOfFile`: a percent of a small file is nothing.
        var leastBytes: Int64 = 10_000
        var styles = Int64(NamedStyleOptimizer.manyStyles)
        /// Of conditional formatting, how many go. The only measure of that operation: it is for the order and the
        /// speed, not for the size.
        var rules: Int64 = 100
        /// With nothing to ask, a gain below both of these is no reason for a copy: the workbook is already compact.
        var copyBytes: Int64 = 10_000
        var copyPercentOfFile: Int64 = 1

        public static let standard = Threshold()
        /// Everything is worth a question and a copy: for the tests, whose workbooks are of a few kilobytes.
        static let zero = Threshold(
            bytes: 0, percentOfFile: 0, leastBytes: 0, styles: 0, rules: 0, copyBytes: 0, copyPercentOfFile: 0)

        func isWorthCopying(saved: Int64, sourceSize: Int64) -> Bool {
            saved >= copyBytes || saved * 100 >= sourceSize * copyPercentOfFile
        }
    }

    /// The questions about what the program offers do not depend on `selection`, so a tick moves nothing on the
    /// screen; those of `.fromAdvanced` do.
    ///
    /// Linear in the unused names of the workbook, of which there may be 200 000: make the plan when `proposal` or
    /// `separate` changes and when the simple view opens, and keep it; not on every pass of a view.
    ///
    /// - Parameters:
    ///   - selection: what was selected when the step "Permissions" opened. With the selection of the moment a
    ///     question `.fromAdvanced` would disappear under the pointer as soon as its tick is taken off.
    ///   - separate: `OptimizationModel.separate`; empty until the figures come, those of the modules serve then.
    ///   - sourceSize: nil when it is not known; then only the threshold in bytes counts.
    ///   - opening: the findings that say the workbook may not open in Excel; others among them do no harm.
    ///   - threshold: what is worth a question; it never decides what needs consent.
    public static func plan(
        proposal: PlanProposal, selection: Set<OpportunityID>, separate: [OpportunityID: PlanSeparate],
        sourceSize: Int64?, opening: [Finding], threshold: Threshold = .standard
    ) -> SimplePlan {
        guard proposal.canWrite else {
            return SimplePlan(automatic: [], questions: [], advancedOnly: [], advancedOnlyBytes: 0)
        }
        let useless = PlanPresenter.notOffered(separate)
        let offered = proposal.opportunities.filter { $0.risk != .high && !useless.contains($0.id) }
        let ids = Set(offered.map(\.id))
        func bytes(_ opportunities: [OptimizationOpportunity]) -> Int64 {
            opportunities.reduce(0) { $0 + saving($1, separate: separate[$1.id], offered: ids) }
        }

        // the risk and not `selectedByDefault`: a module that sets the flag wrongly must not get past the user
        let automatic = offered.filter { $0.risk == .low && $0.confirmations.isEmpty }
        let consented = offered.filter { $0.risk != .low || !$0.confirmations.isEmpty }
        let candidates = candidates(among: consented, opening: opening)
            .map { (candidate: $0, bytes: bytes($0.opportunities)) }
            .filter { isWorthAsking($0.candidate, bytes: $0.bytes, sourceSize: sourceSize, threshold) }
            // stable: equal ones stay in the order of `candidates`
            .sorted {
                let (left, right) = ($0.candidate.fixesOpening, $1.candidate.fixesOpening)
                return left == right ? $0.bytes > $1.bytes : left
            }
            .prefix(SimplePlan.ownQuestionLimit)
        let own = candidates.map { $0.candidate.question(bytes: $0.bytes, proposal: proposal) }

        let asked = own.reduce(into: Set<OpportunityID>()) { $0.formUnion($1.opportunities) }
        let rest = consented.filter { !asked.contains($0.id) }
        let chosen = rest.filter { selection.contains($0.id) }.map { opportunity in
            Candidate(kind: .fromAdvanced, opportunities: [opportunity])
                .question(bytes: bytes([opportunity]), proposal: proposal)
        }
        let left = rest.filter { !selection.contains($0.id) }

        var questions = own + chosen
        // with nothing to put into a copy there is no copy to ask about
        if proposal.confirmations.contains(.signedPackage), !(automatic.isEmpty && questions.isEmpty) {
            questions.insert(signature, at: 0)
        }
        return SimplePlan(
            automatic: Set(automatic.map(\.id)), questions: questions, advancedOnly: Set(left.map(\.id)),
            advancedOnlyBytes: bytes(left), savesFaster: going(.styles, in: automatic) >= threshold.styles)
    }

    private static let signature = SimpleQuestion(
        id: "signature", kind: .signature, opportunities: [], grants: [.signedPackage], savedBytes: nil,
        isRequired: true, fixesOpening: false)

    // MARK: Candidates

    private struct Candidate {
        let kind: SimpleQuestion.Kind
        let opportunities: [OptimizationOpportunity]
        var fixesOpening = false
        var names = 0
        var links = 0

        func question(bytes: Int64, proposal: PlanProposal) -> SimpleQuestion {
            let ids = Set(opportunities.map(\.id))
            return SimpleQuestion(
                id: id, kind: kind, opportunities: ids, grants: Set(opportunities.flatMap(\.confirmations)),
                savedBytes: bytes > 0 ? bytes : nil, isRequired: false, fixesOpening: fixesOpening,
                count: kind == .printer ? proposal.printerSheetCount(for: ids) : names, links: links)
        }

        private var id: String {
            switch kind {
            case .signature: "signature"
            case .names: "names"
            case .futureFormat: "futureFormat"
            case .rules: "rules"
            case .printer: "printer"
            case .macros: "macros"
            case .fromAdvanced: "adv.\(opportunities.first?.id.rawValue ?? "")"
            }
        }
    }

    /// Everything the simple view knows how to ask about, in the order of equal savings. Whatever is not named here is
    /// for the advanced view, new operations included.
    private static func candidates(
        among opportunities: [OptimizationOpportunity], opening: [Finding]
    ) -> [Candidate] {
        func only(_ kind: SimpleQuestion.Kind, _ belongs: (OptimizationOpportunity) -> Bool) -> Candidate? {
            let found = opportunities.filter(belongs)
            return found.isEmpty ? nil : Candidate(kind: kind, opportunities: found)
        }
        let macros: Set<WriteConfirmation> = [.usedRangeChange, .macrosMayUseStyleNames]
        return [
            names(among: opportunities, opening: opening),
            only(.futureFormat) { $0.id.rawValue == LineStyleOptimizer.moduleID.rawValue },
            only(.rules) { $0.id.rawValue == RuleMergeOptimizer.moduleID.rawValue },
            only(.printer) { $0.id.rawValue == "META-001.printerSettings" },
            // nothing but the macros makes these ask
            only(.macros) { !$0.confirmations.isEmpty && macros.isSuperset(of: $0.confirmations) },
        ].compactMap(\.self)
    }

    /// The broken names and those of other workbooks, with the links they free. The numbers are those of the plan the
    /// write makes of these operations, so a name that another one holds is not counted, and an operation that would
    /// take nothing away is not in the question.
    private static func names(among opportunities: [OptimizationOpportunity], opening: [Finding]) -> Candidate? {
        let asked = opportunities.filter {
            switch $0.changeSet.book?.part {
            case .names(.broken), .names(.external), .links: true
            case .names(.ordinary), .names(.hidden), nil: false
            }
        }
        guard let basis = asked.first?.changeSet.book?.basis else { return nil }
        // the modules have offered them, so the real policy let the workbook be edited
        let policy = FormatPolicy(verdict: .spreadsheet, canAnalyze: true, writeScope: .full)
        guard
            let planner = try? Planner(policy: policy, opportunities: asked),
            let book = try? planner.plan(selection: Set(asked.map(\.id))).book
        else { return nil }

        let going = Set(book.groups.filter { $0.removed > 0 }.map(\.group))
        let useful = asked.filter {
            switch $0.changeSet.book?.part {
            case .names(let group): going.contains(group)
            case .links: !book.removedLinks.isEmpty
            case nil: false
            }
        }
        guard !useful.isEmpty else { return nil }
        let removed = Set(book.removedNames)
        return Candidate(
            kind: .names, opportunities: useful,
            fixesOpening: opens(
                opening, without: basis.candidates.filter { removed.contains($0.index) }, links: basis.links.count),
            names: removed.count, links: book.removedLinks.count)
    }

    /// Whether all that may keep Excel from opening the workbook stands in the names that go. A name with a lost link
    /// is told by its number. One with a lost column is only known to be broken: with fewer broken names going than
    /// were found lost, some stay.
    private static func opens(_ opening: [Finding], without removed: [NameCandidate], links: Int) -> Bool {
        let causes = opening.filter { ProblemCatalog.topic(of: $0) == .opening }
        return !causes.isEmpty
            && causes.allSatisfy { cause in
                guard case .integer(let found) = cause.message.arguments.first else { return false }
                switch cause.message.key {
                case "finding.A-08.lostLinksInNames":
                    return removed.count { $0.holds.contains { Int($0) > links } } >= found
                case "finding.A-08.lostColumnsInNames": return removed.count { $0.group == .broken } >= found
                default: return false
                }
            }
    }

    // MARK: Worth

    private static func isWorthAsking(
        _ candidate: Candidate, bytes: Int64, sourceSize: Int64?, _ threshold: Threshold
    ) -> Bool {
        if candidate.kind == .rules { return going(.rules, in: candidate.opportunities) >= threshold.rules }
        if candidate.fixesOpening || bytes >= threshold.bytes { return true }
        if let sourceSize, bytes >= threshold.leastBytes, bytes * 100 >= sourceSize * threshold.percentOfFile {
            return true
        }
        return candidate.kind == .macros && going(.styles, in: candidate.opportunities) >= threshold.styles
    }

    /// How many of `what` the operations take away.
    private static func going(
        _ what: OptimizationCount.What, in opportunities: [OptimizationOpportunity]
    ) -> Int64 {
        opportunities.flatMap { OptimizationCounts.removed(by: $0) }
            .reduce(0) { $1.what == what ? $0 + $1.number : $0 }
    }

    /// What the operation saves, whatever is ticked now. Of the links that is the figure of their module, made with the
    /// names of the question: the measured one follows the ticks.
    private static func saving(
        _ opportunity: OptimizationOpportunity, separate: PlanSeparate?, offered: Set<OpportunityID>
    ) -> Int64 {
        let own = opportunity.heuristic(with: offered)?.bytes ?? 0
        let followsTicks = opportunity.changeSet.book?.part == .links || opportunity.heuristicAfter != nil
        return max(0, followsTicks ? own : separate?.bytes ?? own)
    }
}
