import XLCore
import XLModules
import XLReport

/// Turns the report of a write into the screen "before / after" (design 2.7 §3.6). Everything comes from the
/// `ExecutionReport`; the last plan screen only supplies "what was not done and why".
public struct ResultPresenter: Sendable {
    private let localizer: Localizer
    private let wording: ResultWording
    /// An operation is called here as on its card.
    private let titles: PlanPresenter

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        wording = ResultWording(language: language)
        titles = PlanPresenter(language: language)
    }

    /// The checks of the writes of 0.2; the two of the rewriting (anonymizer) belong to another report.
    static let shownChecks: [L1Check] = L1Check.allCases.filter { $0 != .rewrittenLength && $0 != .rewrittenXML }

    /// `repairSaved`: of a repaired workbook, what the repair itself took off; it is in the overhead of `report`.
    public func screen(
        _ report: ExecutionReport, outcome: ResultScreen.Outcome, plan: PlanScreen?, repairSaved: Int64 = 0
    ) -> ResultScreen {
        switch outcome {
        case .saved: saved(report, plan: plan, repairSaved: repairSaved)
        case .nothingToOptimize: nothing(report, plan: plan)
        }
    }

    // MARK: Saved

    private func saved(_ report: ExecutionReport, plan: PlanScreen?, repairSaved: Int64) -> ResultScreen {
        let notDone = notDone(report, plan: plan)
        let verified = report.l1.passed
        let percent = percentUnsigned(report.saved, of: report.sourceSize)
        let spoken: String
        if report.saved != 0 {
            let key: UIKey = report.saved > 0 ? .optimizeResultSpoken : .optimizeResultSpokenLarger
            spoken = localizer.string(
                key.rawValue, [.literal(localizer.byteCount(abs(report.saved)) + " (" + percent + ")")])
        } else {
            spoken = localizer.string(UIKey.optimizeResultSpokenSame.rawValue)
        }
        return ResultScreen(
            outcome: .saved,
            headline: localizer.string(UIKey.optimizeResultTitleSaved.rawValue),
            explanation: nil,
            fileName: TextSafety.line(report.target.lastPathComponent),
            path: TextSafety.line(report.target.path(percentEncoded: false)),
            bars: bars(report),
            savedText: signed(saving: report.saved) + " (" + percentSigned(report.saved, of: report.sourceSize) + ")",
            savedBytes: report.saved,
            operationHeader: localizer.string(UIKey.optimizeResultColumnOperation.rawValue),
            savedHeader: localizer.string(UIKey.optimizeResultColumnSaved.rawValue),
            rows: rows(report, plan: plan, repairSaved: repairSaved),
            verification: verified
                ? localizer.string(
                    UIKey.optimizeResultVerifiedPassed.rawValue, [.integer(Int64(report.l1.partsChecked))])
                : localizer.string(UIKey.optimizeResultVerifiedFailed.rawValue),
            verificationPassed: verified,
            semantics: semantics(report), semanticsPassed: Self.comparedPassed(report.l2),
            notExcel: localizer.string(UIKey.optimizeResultNotExcel.rawValue),
            checksTitle: localizer.string(
                UIKey.optimizeResultSectionChecks.rawValue, [.integer(Int64(Self.shownChecks.count))]),
            checks: Self.shownChecks.map {
                ResultCheck(check: $0, label: wording.label($0), passed: !report.l1.failedChecks.contains($0))
            },
            notDoneTitle: localizer.string(
                UIKey.optimizeResultSectionNotDone.rawValue, [.integer(Int64(notDone.count))]),
            notDone: notDone,
            detailsTitle: localizer.string(UIKey.optimizeResultSectionDetails.rawValue),
            details: details(report),
            spoken: spoken)
    }

    private func bars(_ report: ExecutionReport) -> [ResultBar] {
        let largest = max(report.sourceSize, report.resultSize, 1)
        func bar(_ id: String, _ key: UIKey, _ bytes: Int64) -> ResultBar {
            ResultBar(
                id: id, label: localizer.string(key.rawValue), bytes: bytes, text: localizer.byteCount(bytes),
                fraction: Double(bytes) / Double(largest))
        }
        return [
            bar("before", .optimizeResultBefore, report.sourceSize),
            bar("after", .optimizeResultAfter, report.resultSize),
        ]
    }

    /// One row per selected operation, then the service row. `Σ bytes == saved` (В-2 of review 2.4–2.5).
    private func rows(_ report: ExecutionReport, plan: PlanScreen?, repairSaved: Int64) -> [ResultRow] {
        var rows = report.savings.map { saving in
            let counts = plan?.cards.first { $0.id == saving.id }?.counts ?? []
            let done = counts.map { count in
                localizer.string(
                    "md.optimize.count.\(count.what.rawValue).done",
                    OptimizationCounts.arguments(count, localizer))
            }
            return ResultRow(
                id: saving.id.rawValue, name: titles.cardTitle(saving.id), bytes: saving.bytes,
                text: signed(saving: saving.bytes),
                detail: done.isEmpty
                    ? plan?.cards.first { $0.id == saving.id }?.sheets : done.joined(separator: " "),
                isService: false)
        }
        if repairSaved != 0 {
            rows.insert(
                ResultRow(
                    id: "repair", name: localizer.string(UIKey.optimizeResultRepair.rawValue), bytes: repairSaved,
                    text: signed(saving: repairSaved), detail: nil, isService: false), at: 0)
        }
        let overhead = report.overhead - repairSaved
        if overhead != 0 {
            rows.append(
                ResultRow(
                    id: "service", name: localizer.string(UIKey.optimizeResultService.rawValue),
                    bytes: overhead, text: signed(saving: overhead), detail: nil, isService: true))
        }
        return rows
    }

    /// nil when there was nothing to compare: no sheet and no other part was changed by rule.
    private static func comparedPassed(_ l2: L2Report?) -> Bool? {
        guard let l2, !(l2.passed && l2.sheetsChecked == 0 && l2.partsChecked == 0) else { return nil }
        return l2.passed
    }

    /// Without a sheet changed by rule L2 did not run: that is not "passed".
    private func semantics(_ report: ExecutionReport) -> String {
        guard let l2 = report.l2, Self.comparedPassed(l2) != nil else {
            // without L2 only META-001 edits a sheet: it drops the reference to the settings of a printer
            let key: UIKey =
                report.parts.contains(where: Self.isEditedSheet)
                ? .optimizeResultSemanticsPrinterSettings
                : report.l2 == nil ? .optimizeResultSemanticsNotNeeded : .optimizeResultSemanticsUnchanged
            return localizer.string(key.rawValue)
        }
        guard l2.passed else { return localizer.string(UIKey.optimizeResultSemanticsFailed.rawValue) }
        // "0 sheets" would say that nothing was checked
        let styles = report.selected.contains {
            $0 == NamedStyleOptimizer.opportunityID || $0 == NamedStyleMergeOptimizer.opportunityID
        }
        var lines: [String] = []
        if l2.sheetsChecked > 0 {
            lines.append(
                localizer.string(
                    UIKey.optimizeResultSemanticsPassed.rawValue, [.integer(Int64(l2.sheetsChecked))]))
        }
        // the part of the styles is counted too, and says nothing about names and links
        if l2.partsChecked > (styles ? 1 : 0) {
            lines.append(
                localizer.string(UIKey.optimizeResultSemanticsBook.rawValue, [.integer(Int64(l2.partsChecked))]))
        }
        if styles { lines.append(localizer.string(UIKey.optimizeResultSemanticsStyles.rawValue)) }
        return lines.joined(separator: "\n")
    }

    /// The other edited parts are relationships and content types.
    private static func isEditedSheet(_ outcome: PartOutcome) -> Bool {
        let name = outcome.part.rawValue
        return outcome.kind == .edited && !name.hasSuffix(".rels") && name != "/[Content_Types].xml"
    }

    private func details(_ report: ExecutionReport) -> ResultDetails {
        let t = report.durations
        return ResultDetails(
            partHeader: localizer.string(UIKey.optimizeResultDetailPart.rawValue),
            actionHeader: localizer.string(UIKey.optimizeResultDetailAction.rawValue),
            beforeHeader: localizer.string(UIKey.optimizeResultDetailCompressedBefore.rawValue),
            afterHeader: localizer.string(UIKey.optimizeResultDetailCompressedAfter.rawValue),
            parts: report.parts.map {
                ResultPart(
                    part: TextSafety.line($0.part.rawValue), kind: $0.kind, action: action($0.kind),
                    before: localizer.byteCount($0.compressedBefore),
                    after: $0.kind == .deleted ? "—" : localizer.byteCount($0.compressedAfter))
            },
            codecs: localizer.string(
                UIKey.optimizeResultDetailCodecs.rawValue, [.literal(TextSafety.line(report.codecs))]),
            sha256: localizer.string(UIKey.optimizeResultDetailSha.rawValue, [.literal(report.sourceSHA256)]),
            durations: localizer.string(
                UIKey.optimizeResultDetailTime.rawValue,
                [
                    .literal(seconds(t.verifyingSource)), .literal(seconds(t.writing)),
                    .literal(seconds(t.validating)), .literal(seconds(t.accounting)),
                    .literal(seconds(t.committing)),
                ]),
            zip64: report.becameZip64 ? localizer.string(UIKey.optimizeResultDetailZip64.rawValue) : nil)
    }

    private func action(_ kind: PartOutcome.Kind) -> String {
        let key: UIKey =
            switch kind {
            case .deleted: .optimizeResultActionDeleted
            case .recompressed: .optimizeResultActionRecompressed
            case .notSmaller: .optimizeResultActionNotSmaller
            case .edited: .optimizeResultActionEdited
            }
        return localizer.string(key.rawValue)
    }

    // MARK: Not done

    /// What the plan said it would not do or not offer, and the operations the user did not select.
    private func notDone(_ report: ExecutionReport, plan: PlanScreen?) -> [ResultNote] {
        guard let plan else { return [] }
        var notes: [ResultNote] = []
        // the sheets without data that stay are named one by one: a line for the operation would say it twice
        let namesSheets = plan.notDone.contains { $0.code == "RANGE-001.tailNoData" }
        for card in plan.cards where !(card.id == RangeTrimOptimizer.noDataID && namesSheets) {
            for name in notSelected(card, report) {
                notes.append(
                    ResultNote(
                        id: notes.count + 1,
                        text: localizer.string(UIKey.optimizeResultNotSelected.rawValue, [.literal(name)]),
                        details: []))
            }
        }
        for note in plan.notOffered + plan.notDone {
            notes.append(
                ResultNote(id: notes.count + 1, text: note.text, details: [note.code] + note.objects))
        }
        return notes
    }

    /// The card of the names is not an operation, its groups are: the report knows only them. Without any it is the
    /// card that was not selected, otherwise the groups that were left, by the names of the table.
    private func notSelected(_ card: PlanCard, _ report: ExecutionReport) -> [String] {
        guard !card.groups.isEmpty else { return report.selected.contains(card.id) ? [] : [card.title] }
        let left = card.groups.filter { !report.selected.contains($0.id) }
        return left.count == card.groups.count ? [card.title] : left.map { titles.cardTitle($0.id) }
    }

    // MARK: Nothing to optimize

    private func nothing(_ report: ExecutionReport, plan: PlanScreen?) -> ResultScreen {
        let notDone = notDone(report, plan: plan)
        return ResultScreen(
            outcome: .nothingToOptimize,
            headline: localizer.string(UIKey.optimizeResultTitleNothing.rawValue),
            explanation: localizer.string(UIKey.optimizeResultNothingText.rawValue),
            fileName: nil, path: nil, bars: [], savedText: "", savedBytes: 0,
            operationHeader: "", savedHeader: "", rows: [], verification: "", verificationPassed: false,
            semantics: "", semanticsPassed: nil, notExcel: nil, checksTitle: "", checks: [],
            notDoneTitle: localizer.string(
                UIKey.optimizeResultSectionNotDone.rawValue, [.integer(Int64(notDone.count))]),
            notDone: notDone, detailsTitle: "",
            details: ResultDetails(
                partHeader: "", actionHeader: "", beforeHeader: "", afterHeader: "", parts: [], codecs: "",
                sha256: "", durations: "", zip64: nil),
            spoken: localizer.string(UIKey.optimizeResultSpokenNothing.rawValue))
    }

    // MARK: Words

    /// "−2.9 MB" for a saving, "+1.0 KB" for a result that grew.
    private func signed(saving bytes: Int64) -> String {
        (bytes > 0 ? "\u{2212}" : bytes < 0 ? "+" : "") + localizer.byteCount(abs(bytes))
    }

    private func percentUnsigned(_ saved: Int64, of whole: Int64) -> String {
        let space = localizer.language == .ru ? "\u{A0}%" : "%"
        guard whole > 0, saved != 0 else { return "0" + space }
        var rounded = (abs(saved) * 100 + whole / 2) / whole
        // 100 % is the whole file; a copy is never empty
        if saved > 0, saved < whole { rounded = min(rounded, 99) }
        return rounded < 1 ? "<\u{A0}1" + space : "\(rounded)" + space
    }

    private func percentSigned(_ saved: Int64, of whole: Int64) -> String {
        let text = percentUnsigned(saved, of: whole)
        guard saved != 0, !text.hasPrefix("0"), !text.hasPrefix("<") else { return text }
        return (saved > 0 ? "\u{2212}" : "+") + text
    }

    private func seconds(_ value: Fixed1) -> String {
        let separator = localizer.language == .ru ? "," : "."
        return "\(value.tenths / 10)\(separator)\(abs(value.tenths % 10))"
    }
}
