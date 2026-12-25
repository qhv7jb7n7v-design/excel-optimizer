import Foundation
import Synchronization
import Testing
import XLCore

@testable import XLApp

// A random walk over the real model and the desk of the simple view, always the same (the seed is fixed): the steps,
// the ticks, the other view, the sheet, a cancelled panel, failed writes and retries. Whatever the way, no MEDIUM
// operation reaches the panel of the simple view without the tick at its question (НФТ-5).

/// Ends every write with the error the walk has put here.
private final class NextError: Sendable {
    private let error = Mutex<ExecutionError?>(nil)
    func set(_ next: ExecutionError) { error.withLock { $0 = next } }
    var value: ExecutionError { error.withLock { $0 } ?? .cancelled }
}

private struct WalkService: OptimizationService {
    let inner: any OptimizationService
    let next: NextError

    func proposals() async -> PlanProposal { await inner.proposals() }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport { try await inner.verifySource() }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await inner.heuristic(selection: selection)
    }
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        await inner.figures(for: selection)
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport { throw next.value }
    func cancel() async { await inner.cancel() }
}

/// xorshift64
private struct Dice: RandomNumberGenerator {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func roll(_ sides: Int) -> Int { Int.random(in: 0..<sides, using: &self) }
}

@MainActor private final class Walk {
    let session: AnalysisSession
    let model: OptimizationModel
    let desk = SimpleDesk(threshold: .zero, flow: SimpleFlow(reading: .zero))
    let next: NextError
    let place: URL
    var dice: Dice
    var mode = ViewMode.simple
    /// The questions that were ticked on the step 3 when the simple view last asked for a save.
    var agreed: [SimpleQuestion] = []
    /// What a retry is to give back.
    var chosen: Set<OpportunityID>?
    var panels = 0, withMedium = 0, retries = 0, restored = 0

    init(_ file: URL, in folder: Workfolder, dice: Dice) async throws {
        let next = NextError()
        self.next = next
        let (session, found) = await openedSession(file) { WalkService(inner: $0, next: next) }
        self.session = session
        self.dice = dice
        model = try #require(found)
        place = folder.url.appending(path: "copy." + file.pathExtension)
        await model.settle()
        refresh()
    }

    func refresh() {
        // twice: what the first one changes brings the second one in the window
        for _ in 1...2 { desk.refresh(model: model, mode: mode, sourceSize: session.result?.file.size) }
    }

    private var step: SimpleStep { desk.step(of: model) }

    /// The panel is asked for by the simple view, with no sheet in between.
    private func checkPanel(_ what: String) {
        guard case .choosingTarget = model.phase, let proposal = model.proposal else { return }
        panels += 1
        let asking = proposal.opportunities.filter {
            model.writeSelection.contains($0.id) && ($0.risk != .low || !$0.confirmations.isEmpty)
        }
        if !asking.isEmpty { withMedium += 1 }
        for operation in asking {
            let questions = agreed.filter { $0.opportunities.contains(operation.id) }
            #expect(!questions.isEmpty, "\(what): \(operation.id.rawValue) without a tick")
            #expect(
                Set(operation.confirmations).isSubset(of: questions.flatMap(\.grants)),
                "\(what): \(operation.id.rawValue)")
        }
        if proposal.confirmations.contains(.signedPackage) {
            #expect(agreed.contains { $0.kind == .signature }, "\(what): the signature")
        }
    }

    func go() async {
        switch model.phase {
        case .plan: plan()
        case .confirming(let required):
            if dice.roll(2) == 0 { model.confirm(Set(required)) } else { model.backToPlan() }
        case .choosingTarget:
            if dice.roll(4) == 0 { model.backToPlan() } else { await write() }
        case .failed(let failure): failed(failure)
        default: break
        }
        refresh()
        if let chosen, case .plan = model.phase {
            #expect(model.selection == chosen.subtracting(model.notOffered), "a retry without a copy")
            restored += 1
            self.chosen = nil
        }
        if dice.roll(120) == 0 {
            await model.settle()
            refresh()
        }
    }

    private func plan() {
        let isAsked = mode == .simple && step == .permissions
        switch dice.roll(9) {
        case 0, 1: if mode == .simple { desk.perform(.next, session: session) }
        case 2: if isAsked { desk.perform(.back, session: session) }
        case 3, 4:
            if isAsked, let question = desk.plan(for: model)?.questions.randomElement(using: &dice) {
                desk.toggle(question.id, dice.roll(2) == 0, model: model)
            }
        case 5:
            if mode == .advanced, let operation = model.proposal?.opportunities.randomElement(using: &dice) {
                model.select([operation.id], !model.selection.contains(operation.id))
            }
        case 6: mode = mode == .simple ? .advanced : .simple
        default:
            guard mode == .simple else {
                model.requestSave()
                return
            }
            let ticked = desk.plan(for: model)?.questions.filter { desk.flow.isOn($0, model: model) } ?? []
            desk.perform(.save, session: session)
            guard model.isChoosing else { return }
            agreed = isAsked ? ticked : []
            checkPanel("save")
        }
    }

    private func write() async {
        let suspects = dice.roll(3) == 0 ? [] : Array(model.selection.sorted().shuffled(using: &dice).prefix(1))
        let difference = L2Difference(part: PartName(rawValue: "/xl/workbook.xml"), check: .content, row: 1)
        let errors: [ExecutionError] = [
            .semanticsChanged(L2Report(sheetsChecked: 1, differences: [difference], suspects: suspects)),
            .validationFailed(
                L1Report(
                    failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 1, duration: Fixed1(rounding: 0))),
            .diskFull(needed: 2, available: 1), .cancelled,
        ]
        next.set(errors[dice.roll(errors.count)])
        model.save(to: place)
        refresh()
        await model.writeTask?.value
    }

    private func failed(_ failure: OptimizeFailure) {
        guard mode == .simple else {
            if dice.roll(2) == 0 { mode = .simple } else { model.backToPlan() }
            return
        }
        if let way = desk.flow.retry(suspects: desk.suspects(of: model), model: model) {
            guard dice.roll(3) > 0 else {
                desk.perform(.back, session: session)
                return
            }
            chosen = chosen ?? model.selection
            desk.perform(.retry(way), session: session)
            retries += 1
            checkPanel("retry")
        } else if case .execution(.diskFull) = failure, dice.roll(2) == 0 {
            desk.perform(.chooseTargetAgain, session: session)
            checkPanel("another place")
        } else {
            desk.perform(.back, session: session)
        }
    }
}

@MainActor @Suite struct SimpleWalkTests {
    private static let books = [
        "META-001/pos_printer_settings_signed.xlsx", "A-08/pos_lost_in_names.xlsx", "NAME-001/pos_groups_all.xlsx",
        "LINK-001/pos_after_names.xlsx", "RANGE-002/pos_macro_book.xlsm",
    ]

    @Test func nothingWithoutATick() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        var dice = Dice()
        var panels = 0
        var withMedium = 0
        var retries = 0
        var restored = 0
        for book in Self.books {
            let file = try folder.copy(book)
            for _ in 1...2 {
                let walk = try await Walk(file, in: folder, dice: dice)
                for _ in 1...150 where walk.session.optimization === walk.model { await walk.go() }
                walk.session.close()
                dice = walk.dice
                panels += walk.panels
                withMedium += walk.withMedium
                retries += walk.retries
                restored += walk.restored
            }
        }
        // the walk has been where it should look
        #expect(
            panels > 40 && withMedium > 10 && retries > 5 && restored > 5,
            "\(panels) panels, \(withMedium) with MEDIUM, \(retries) retries, \(restored) restored")
    }
}
