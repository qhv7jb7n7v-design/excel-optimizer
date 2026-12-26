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
            bytes: 0, percentOfFile: 0, leastBytes: 0, styles: 0, rules: 0, copyBytes: 0, copyPercentOfFile: 0
        )

        func isWorthAsking(saved: Int64, sourceSize: Int64?) -> Bool {
            if saved >= bytes { return true }
            guard let sourceSize else { return false }
            return saved >= leastBytes && saved * 100 >= sourceSize * percentOfFile
        }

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
    ///   - opening: why Excel may not open the workbook; other findings among them do no harm.
    ///   - isOpeningChecked: false when a part of the workbook could not be checked: there may be more reasons.
    ///   - threshold: what is worth a question; it never decides what needs consent.
    public static func plan(
        proposal: PlanProposal, selection: Set<OpportunityID>, separate: [OpportunityID: PlanSeparate],
        sourceSize: Int64?, opening findings: [Finding], isOpeningChecked: Bool = true,
        threshold: Threshold = .standard
    ) -> SimplePlan {
        let opening = OpeningCauses(findings: findings, isComplete: isOpeningChecked)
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
                let (left, right) = ($0.candidate.mayOpen, $1.candidate.mayOpen)
                return left == right ? $0.bytes > $1.bytes : left
            }
        let own = candidates.map { found in
            var question = found.candidate.question(bytes: found.bytes, proposal: proposal)
            question.savesFaster = savesFaster(found.candidate, threshold)
            if let part = part(of: found.candidate, selection, separate, opening: opening) {
                question.parts = [part.candidate.question(bytes: part.bytes, proposal: proposal)]
            }
            return question
        }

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
        let more = bytes(left)
        return SimplePlan(
            automatic: Set(automatic.map(\.id)), questions: questions, advancedOnly: Set(left.map(\.id)),
            advancedOnlyBytes: more,
            hasMoreInAdvanced: more > 0 && threshold.isWorthAsking(saved: more, sourceSize: sourceSize),
            savesFaster: going(.styles, in: automatic) >= threshold.styles)
    }

    /// The question about the operations that are selected now, when they are only some of its own: a choice of the
    /// advanced view. nil also when they would take nothing away.
    private static func part(
        of whole: Candidate, _ selection: Set<OpportunityID>, _ separate: [OpportunityID: PlanSeparate],
        opening: OpeningCauses
    ) -> (candidate: Candidate, bytes: Int64)? {
        let chosen = whole.opportunities.filter { selection.contains($0.id) }
        guard !chosen.isEmpty, chosen.count < whole.opportunities.count else { return nil }
        var part = Candidate(kind: whole.kind, opportunities: chosen)
        if whole.kind == .names || whole.kind == .plainNames {
            guard let names = names(among: chosen, whole.kind, opening: opening) else { return nil }
            part = names
            part.opportunities = chosen
        }
        let ids = Set(chosen.map(\.id))
        return (part, chosen.reduce(0) { $0 + saving($1, separate: separate[$1.id], offered: ids) })
    }

    private static let signature = SimpleQuestion(
        id: "signature", kind: .signature, opportunities: [], grants: [.signedPackage], savedBytes: nil,
        isRequired: true, fixesOpening: false)

    // MARK: Candidates

    private struct Candidate {
        let kind: SimpleQuestion.Kind
        var opportunities: [OptimizationOpportunity]
        var opening = Opening.stays
        var names = 0
        var links = 0

        var mayOpen: Bool { opening != .stays }

        func question(bytes: Int64, proposal: PlanProposal) -> SimpleQuestion {
            let ids = Set(opportunities.map(\.id))
            let modules = Set(opportunities.map(\.module))
            let warnings = proposal.findings.filter {
                PlanPresenter.isBookWarning($0) && PlanPresenter.isOf($0, modules)
            }
            return SimpleQuestion(
                id: id, kind: kind, opportunities: ids, grants: Set(opportunities.flatMap(\.confirmations)),
                savedBytes: bytes > 0 ? bytes : nil, isRequired: false,
                fixesOpening: opening == .fixed, mightFixOpening: opening == .unknown,
                count: kind == .printer ? proposal.printerSheetCount(for: ids) : names, links: links,
                warnings: Set(warnings.map(\.code.rawValue)))
        }

        private var id: String {
            switch kind {
            case .signature: "signature"
            case .names: "names"
            case .plainNames: "plainNames"
            case .futureFormat: "futureFormat"
            case .blankSheets: "blankSheets"
            case .rules: "rules"
            case .styleMerge: "styleMerge"
            case .printer: "printer"
            case .macros: "macros"
            case .fromAdvanced: "adv.\(opportunities.first?.id.rawValue ?? "")"
            }
        }
    }

    /// Everything the simple view knows how to ask about, in the order of equal savings. Whatever is not named here is
    /// for the advanced view, new operations included.
    private static func candidates(
        among opportunities: [OptimizationOpportunity], opening: OpeningCauses
    ) -> [Candidate] {
        func only(_ kind: SimpleQuestion.Kind, _ belongs: (OptimizationOpportunity) -> Bool) -> Candidate? {
            let found = opportunities.filter(belongs)
            return found.isEmpty ? nil : Candidate(kind: kind, opportunities: found)
        }
        let macros: Set<WriteConfirmation> = [.usedRangeChange, .macrosMayUseStyleNames]
        let broken = names(among: opportunities, .names, opening: opening)
        // an operation has one question: the links go with the names that free them, the broken ones first
        let left = opportunities.filter { broken?.opportunities.map(\.id).contains($0.id) != true }
        return [
            broken,
            names(among: left, .plainNames, opening: opening),
            only(.futureFormat) { $0.id.rawValue == LineStyleOptimizer.moduleID.rawValue },
            // a form to fill in is a sheet without data too: the text of the question says when to leave it off
            only(.blankSheets) { $0.id.rawValue == "RANGE-001.noData" },
            only(.rules) { $0.id.rawValue == RuleMergeOptimizer.moduleID.rawValue },
            only(.styleMerge) { $0.id.rawValue == "STYLE-002" },
            only(.printer) { $0.id.rawValue == "META-001.printerSettings" },
            // nothing but the macros makes these ask
            only(.macros) { !$0.confirmations.isEmpty && macros.isSuperset(of: $0.confirmations) },
        ].compactMap(\.self)
    }

    /// `.names`: the broken names and those of other workbooks. `.plainNames`: the unused ones that still work. Both
    /// with the links they free. The numbers are those of the plan the write makes of these operations, so a name that another one holds is not counted, and an operation that would
    /// take nothing away is not in the question.
    private static func names(
        among opportunities: [OptimizationOpportunity], _ kind: SimpleQuestion.Kind, opening: OpeningCauses
    ) -> Candidate? {
        let asked = opportunities.filter {
            switch $0.changeSet.book?.part {
            case .links: true
            case .names(.broken), .names(.external): kind == .names
            case .names(.ordinary), .names(.hidden): kind == .plainNames
            case nil: false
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
            kind: kind, opportunities: useful,
            opening: outcome(opening, basis: basis, removed: removed),
            names: removed.count, links: book.removedLinks.count)
    }

    private struct OpeningCauses {
        let findings: [Finding]
        let isComplete: Bool
    }

    /// What becomes of the reasons why Excel may not open the workbook.
    private enum Opening { case stays, unknown, fixed }

    /// `.fixed` is a promise to the user, so it takes a proof: every name with such a reason is among those that go, and
    /// all of the workbook was checked. When one of the names is known to stay, so does the reason.
    private static func outcome(_ causes: OpeningCauses, basis: BookBasis, removed: Set<UInt32>) -> Opening {
        let findings = causes.findings.filter { ProblemCatalog.topic(of: $0) == .opening }
        guard !findings.isEmpty else { return .stays }
        func isLost(_ counts: [LinkCount]) -> Bool { counts.contains { $0.number > basis.links.count } }
        for cause in findings {
            guard case .integer(let found) = cause.message.arguments.first else { return .stays }
            switch cause.message.key {
            case "finding.A-08.lostLinksInNames":
                let lost = basis.candidates.filter { isLost($0.numbers) }
                // the count also sees a link that has a number and no part
                guard lost.count >= found, lost.allSatisfy({ removed.contains($0.index) }),
                    !basis.places.contains(where: { $0.part == basis.workbook && isLost($0.counts) })
                else { return .stays }
            case "finding.A-08.lostColumnsInNames", "finding.A-09.emptyName", "finding.A-09.nameWithoutSheet",
                "finding.A-09.nameSeparator", "finding.A-09.badAddressInNames", "finding.A-09.argumentCountInNames":
                guard basis.blockingNames.count >= found, basis.blockingNames.allSatisfy(removed.contains) else {
                    return .stays
                }
            default: return .stays
            }
        }
        return causes.isComplete ? .fixed : .unknown
    }

    // MARK: Worth

    private static func isWorthAsking(
        _ candidate: Candidate, bytes: Int64, sourceSize: Int64?, _ threshold: Threshold
    ) -> Bool {
        if candidate.kind == .rules { return going(.rules, in: candidate.opportunities) >= threshold.rules }
        // they weigh next to nothing, and the user sees every one of them in the list of names or links of Excel
        if candidate.names > 0 || candidate.links > 0 { return true }
        if candidate.mayOpen || threshold.isWorthAsking(saved: bytes, sourceSize: sourceSize) { return true }
        return savesFaster(candidate, threshold)
    }

    /// The time Excel takes to save a workbook grows with the number of its styles, used or not.
    private static func savesFaster(_ candidate: Candidate, _ threshold: Threshold) -> Bool {
        let styles = going(.styles, in: candidate.opportunities) + going(.mergedStyles, in: candidate.opportunities)
        return styles > 0 && styles >= threshold.styles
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
        guard let separate else { return max(0, own) }
        return max(0, followsTicks ? Int64(Double(own) * separate.guessScale) : separate.bytes)
    }
}
