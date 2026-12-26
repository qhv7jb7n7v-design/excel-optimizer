import Foundation
import Synchronization
import XLCore
import XLModules
import XLReport

@testable import XLApp

// A stand-in for `RepairSession` and ready moments of a repair, for the tests of the model, the words and the views of
// design 7.2. The names of sheets and the texts are made up.

/// Plays a repair by a script. Without one: the list is `list`, and the repair succeeds.
final class StubRepair: ContentRepairing {
    struct Call: Sendable, Equatable {
        let answers: ContentAnswers
        let accepted: Set<ConsentKind>
        let granted: Set<WriteConfirmation>
    }

    private struct Log {
        var proposals: [ContentAnswers] = []
        var repairs: [Call] = []
        var discards = 0
        var isBusy = false
        var overlapped = false
        var errors: [ContentError?]
    }

    private let log: Mutex<Log>
    private let list: @Sendable (ContentAnswers) throws(ContentError) -> ContentProposal
    /// Holds a repair after its first progress until it is opened, or its task is cancelled.
    private let gate: Latch?
    private let listGate: Latch?
    /// What the corrected workbook is.
    private let file: URL
    /// Where the corrected file lies from the repair to `discard`; nil: `file` itself is used.
    private let temporary: URL?
    private let sizes: (source: Int64, corrected: Int64)

    /// `errors`: how the repairs end, in turn; nil and after the last one: with a workbook.
    init(
        errors: [ContentError?] = [], gate: Latch? = nil, listGate: Latch? = nil,
        file: URL = AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"),
        temporary: URL? = nil, sizes: (source: Int64, corrected: Int64) = (8_400_000, 8_410_000),
        list: @escaping @Sendable (ContentAnswers) throws(ContentError) -> ContentProposal = { _ in RepairSamples.many }
    ) {
        log = Mutex(Log(errors: errors))
        self.gate = gate
        self.listGate = listGate
        self.file = file
        self.temporary = temporary
        self.sizes = sizes
        self.list = list
    }

    var proposals: [ContentAnswers] { log.withLock { $0.proposals } }
    var repairs: [Call] { log.withLock { $0.repairs } }
    var discards: Int { log.withLock { $0.discards } }
    /// Two things were asked of the session at once.
    var overlapped: Bool { log.withLock { $0.overlapped } }

    private func enter() {
        log.withLock {
            if $0.isBusy { $0.overlapped = true }
            $0.isBusy = true
        }
    }

    private func leave() { log.withLock { $0.isBusy = false } }

    func proposal(_ answers: ContentAnswers) async throws(ContentError) -> ContentProposal {
        enter()
        defer { leave() }
        log.withLock { $0.proposals.append(answers) }
        await listGate?.wait()
        if Task.isCancelled { throw .cancelled }
        return try list(answers)
    }

    func repair(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress: any RepairProgressReceiver
    ) async throws(ContentError) -> RepairedBook {
        enter()
        defer { leave() }
        let error = log.withLock { log -> ContentError? in
            log.repairs.append(Call(answers: answers, accepted: accepted, granted: granted))
            return log.errors.isEmpty ? nil : log.errors.removeFirst()
        }
        progress.report(RepairProgress(phase: .fixing, fraction: 0.4))
        await gate?.wait()
        if Task.isCancelled { throw .cancelled }
        if let error { throw error }
        let proposal = try list(answers)
        if let temporary {
            guard (try? FileManager.default.copyItem(at: file, to: temporary)) != nil else {
                throw .execution(.io(errno: EIO))
            }
        }
        let made: (optimization: OptimizationSession, preflight: PreflightResult)
        do throws(ContentError) {
            made = try await RepairSamples.optimization(temporary ?? file)
        } catch {
            // as the protocol says: what has failed or was cancelled leaves no file
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            throw Task.isCancelled ? .cancelled : error
        }
        return RepairedBook(
            report: RepairSamples.report(proposal, sizes: sizes), optimization: made.optimization,
            preflight: made.preflight)
    }

    func discard() async {
        enter()
        defer { leave() }
        log.withLock { $0.discards += 1 }
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
}

enum RepairSamples {
    static let sheet = SheetKey.part(PartName(rawValue: "xl/worksheets/sheet1.xml"))
    static let otherSheet = SheetKey.part(PartName(rawValue: "xl/worksheets/sheet2.xml"))
    static let longName = "Sales by region and month, 2026 (draft)"
    static let shortName = "Sales by region and month, 2026"

    static func name(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .userName) }
    static func content(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .content) }

    static func cell(_ row: Int, _ column: Int, to lastRow: Int? = nil) -> ContentPlace {
        .cells(
            sheet: sheet, name: name("Prices"),
            range: CellArea(firstRow: row, firstColumn: column, lastRow: lastRow ?? row, lastColumn: column),
            count: (lastRow ?? row) - row + 1)
    }

    /// The heaviest that the checkbox of the kind owns up to; for the kinds of `.record` and `.lost`, that of the card.
    static func loss(of kind: FixKind) -> ContentLoss {
        switch kind {
        case .missingRuleFormat, .emptyName, .nameLostSheet, .validationLostSheet, .nameLostLink, .missingString:
            .alreadyLost
        case _ where kind.consent(for: .none) == .record: .none
        default: ContentLoss.allCases.last { kind.consent(for: $0) != nil } ?? .none
        }
    }

    /// A fix as a module gives it: with a text wherever the kind has no words, and a loss its checkbox owns up to.
    static func fix(
        _ kind: FixKind, _ ordinal: Int = 0, at place: ContentPlace? = nil, alsoAt: [ContentPlace] = [],
        before: String? = nil, after: String? = nil, recalculates: Bool = false, mentions: [ContentMention] = [],
        values: [ContentValue] = [], consequences: Set<ContentConsequence> = []
    ) -> ContentFix {
        let loss = loss(of: kind)
        return ContentFix(
            id: FixID(kind, ordinal), place: place ?? cell(ordinal + 2, 3), alsoAt: alsoAt,
            before: before.map(content) ?? (kind.beforeWords == nil ? content("=OLD(\(ordinal))") : nil),
            after: after.map(content) ?? (kind.afterWords == nil ? content("=NEW(\(ordinal))") : nil), loss: loss,
            recalculates: recalculates, mentions: mentions, consequences: consequences,
            values: values, edits: [])
    }

    /// The name of a sheet is too long; `answers` as the module takes them.
    static func rename(
        _ answers: ContentAnswers = ContentAnswers(), mentions: [ContentMention.Kind] = [.macro, .documentProperties]
    ) -> ContentFix {
        let suggested = answers.sheetNames[sheet] ?? shortName
        return ContentFix(
            id: FixID(.longSheetName, 0), place: .sheet(sheet, name: name(longName)), before: name(longName),
            after: name(suggested),
            loss: loss(of: .longSheetName),
            input: .sheetName(sheet: sheet, suggested: suggested, taken: ["Prices", "Notes"]),
            mentions: mentions.map {
                ContentMention(kind: $0, part: PartName(rawValue: "xl/vbaProject.bin"), count: 1)
            }, edits: [])
    }

    static let longText = String(repeating: "All the terms of the delivery are listed here. ", count: 900)

    /// One invisible fix.
    static let one = ContentProposal(fixes: [fix(.mergeOverlap)])
    /// Seven checkboxes: with a field for a name, a long text and three changes behind "Show the changes".
    static let many = many(ContentAnswers())

    static func many(_ answers: ContentAnswers) -> ContentProposal {
        ContentProposal(fixes: [
            fix(.mergeOverlap), fix(.emptyRun), fix(.filterOrder), fix(.missingString),
            fix(.fontSize, before: "-1", after: "11"), rename(answers),
            fix(.longText, before: longText, after: String(longText.prefix(32_767))),
            fix(.argumentCount, before: "=FLOOR(B2)", after: "=FLOOR.MATH(B2)", recalculates: true),
            fix(.badAddress, at: cell(4, 5, to: 9), before: "=SUM(A0:B2)", after: "42"),
        ])
    }

    /// One text on three sheets, and a name that becomes one on every sheet.
    static let spread = ContentProposal(fixes: [
        fix(
            .longText, at: cell(1, 1, to: 3),
            alsoAt: ["Archive", "Notes"].map {
                .cells(
                    sheet: otherSheet, name: name($0),
                    range: CellArea(firstRow: 7, firstColumn: 2, lastRow: 7, lastColumn: 2), count: 1)
            }, before: longText, after: String(longText.prefix(32_767))),
        fix(
            .nameWithoutSheet, at: .name(name("Rate")), before: "$B$2",
            after: (1...14).map { "Sheet\($0)!$B$2" }.joined(separator: "\n")),
    ])

    /// More changes than are shown in place.
    static let numerous = ContentProposal(
        fixes: (0..<120).map { fix(.notNumber, $0, before: "NaN", after: "#NUM!") })

    static func leftover(
        _ cause: String, _ reason: ContentLeftover.Reason = .notSupported, at place: ContentPlace = .workbook
    ) -> ContentLeftover {
        ContentLeftover(cause: FindingCode(rawValue: cause), reason: reason, place: place)
    }

    static let blocked = ContentProposal(
        fixes: one.fixes,
        leftovers: [
            leftover("A-09.tableName", at: .table(name("T1"))),
            leftover("A-09.sharedFormula", at: cell(2, 4, to: 40)), leftover("A-09.sharedFormula", at: cell(2, 5)),
        ])

    /// What is missing is in the file, but the workbook does not refer to it.
    static let notLinked = ContentProposal(
        fixes: [], leftovers: [leftover("A-09.lostString", .notLinked), leftover("A-02.sheetPartMissing", .notLinked)])

    static func causes(_ count: Int, _ language: ReportLanguage = .en) -> [RepairCause] {
        (0..<count).map {
            RepairCause(
                code: FindingCode(rawValue: "A-09.cause\($0)"),
                text: language == .ru
                    ? "Причина номер \($0 + 1) на листе «Prices»." : "Cause number \($0 + 1) on the sheet “Prices”.",
                advice: language == .ru
                    ? "Исправьте это в программе, где создана книга."
                    : "Correct it in the program that made the workbook.")
        }
    }

    /// One moment as the model gives it. `accepted` nil: every checkbox is ticked.
    static func input(
        _ state: RepairState, accepted: Set<ConsentKind>? = nil, sheetName: String? = nil, causes: Int = 7,
        isSigned: Bool = false, wasCancelled: Bool = false, hasMacros: Bool = true,
        revised: Set<ConsentKind> = [], language: ReportLanguage = .en, isOptional: Bool = false
    ) throws -> RepairInput {
        let proposal: ContentProposal? =
            switch state {
            case .listing: nil
            case .choosing(let list), .blocked(let list), .working(let list, _), .repaired(let list, _): list
            case .failed(let list, _): list
            }
        var answers = RepairAnswers()
        if let sheetName { answers.sheetNames[sheet] = sheetName }
        let questions = try ContentQuestions.questions(
            proposal?.fixes ?? [], typed: answers.sheetNames, hasMacros: hasMacros)
        answers.accepted = accepted ?? Set(questions.map(\.kind))
        return RepairInput(
            fileName: "Prices.xlsx", state: state, answers: answers, causes: Self.causes(causes, language),
            questions: questions,
            isSigned: isSigned, wasCancelled: wasCancelled, revised: revised,
            attention: questions.first { revised.contains($0.kind) }.map { .question($0.kind) },
            isOptional: isOptional)
    }

    static func report(
        _ proposal: ContentProposal, sizes: (source: Int64, corrected: Int64) = (8_400_000, 8_410_000)
    ) -> ContentReport {
        ContentReport(
            mode: .repair, fixes: proposal.fixes, sourceSize: sizes.source, correctedSize: sizes.corrected,
            sourceSHA256: "00", correctedSHA256: "11", askedToRecalculate: false, removedCalculationChain: false,
            l1: L1Report(failures: [], partsChecked: 9, duration: Fixed1(rounding: 0)),
            l2: ContentL2Report(checkedParts: 9, differences: proposal.fixes.count, failures: []))
    }

    /// Of a small workbook of the fixtures: what follows a repair is an ordinary optimization.
    static func optimization(
        _ file: URL
    ) async throws(ContentError) -> (optimization: OptimizationSession, preflight: PreflightResult) {
        guard let preflight = try? await RunnerService().run(file, progress: { _ in }).preflight else {
            throw .proposalFailed(nil)
        }
        let session = OptimizationSession(
            preflight: preflight, optimizers: ModuleCatalog.optimizers05, sourceURL: file)
        return (session, preflight)
    }
}
