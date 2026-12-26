import AppKit
import SwiftUI
import Testing

@testable import XLApp
@testable import XLCore

// The end of the step "Repair" must follow from the models, whatever the window has drawn and whenever: the plan, the
// check of the file and the figures come in this order, but at any pace.

/// Has all the answers beforehand and gives each when its door is open. Without doors, all at once.
private struct Ready: OptimizationService {
    static let doors = 5
    let offered: PlanProposal
    let report: SourceIntegrityReport
    let guess: HeuristicEstimate
    let answers: [PlanFigures]
    let gates: [Latch]

    init(_ book: RepairedBook, gates: [Latch], isDamaged: Bool) async throws {
        let real = SessionService(repaired: book)
        offered = await real.proposals()
        report =
            isDamaged
            ? SourceIntegrityReport(
                sha256: "", partsChecked: 1, damaged: [PartName(rawValue: "xl/workbook.xml")], unverified: [],
                findings: [])
            : try await real.verifySource()
        guess = await real.heuristic(selection: offered.defaultSelection)
        var answers: [PlanFigures] = []
        for await figures in await real.figures(for: offered.defaultSelection) { answers.append(figures) }
        self.answers = answers
        self.gates = gates
    }

    private func pass(_ door: Int) async { if door < gates.count { await gates[door].wait() } }

    func proposals() async -> PlanProposal {
        await pass(0)
        return offered
    }
    func verifySource() async throws(ExecutionError) -> SourceIntegrityReport {
        await pass(1)
        return report
    }
    func heuristic(selection: Set<OpportunityID>) async -> HeuristicEstimate {
        await pass(2)
        return guess
    }
    func figures(for selection: Set<OpportunityID>) async -> AsyncStream<PlanFigures> {
        let (stream, continuation) = AsyncStream.makeStream(of: PlanFigures.self)
        Task {
            await pass(3)
            for early in answers.dropLast() { continuation.yield(early) }
            await pass(4)
            if let last = answers.last { continuation.yield(last) }
            continuation.finish()
        }
        return stream
    }
    func execute(
        _ selection: Set<OpportunityID>, granted: Set<WriteConfirmation>, to target: URL,
        progress: @escaping @Sendable (ExecutionPhase, Int64, Int64) -> Void
    ) async throws(ExecutionError) -> ExecutionReport { throw .cancelled }
    func cancel() async {}
}

@MainActor private final class Stand {
    let session: AnalysisSession
    let desk = SimpleDesk(threshold: .zero, flow: SimpleFlow(reading: .zero))
    let gates: [Latch]

    init(_ book: String, isGated: Bool = false, isDamaged: Bool = false) async throws {
        let gates = isGated ? (0..<Ready.doors).map { _ in Latch() } : []
        self.gates = gates
        let file = AnalysisFixtures.url(book)
        let made = try await RepairSamples.optimization(file)
        let ready = try await Ready(
            RepairedBook(
                report: RepairSamples.report(RepairSamples.one, sizes: (1_000, 1_000)), optimization: made.optimization,
                preflight: made.preflight),
            gates: gates, isDamaged: isDamaged)
        session = AnalysisSession(
            service: RunnerService(), language: .en, access: Recorder().access,
            repair: { _, _, _ in StubRepair(file: file, list: { _ in RepairSamples.one }) },
            corrected: { _, _ in ready })
        session.open([AnalysisFixtures.url("A-09/pos_anchor_empty.xlsx")])
        await session.task?.value
        await session.repair?.task?.value
    }

    var step: SimpleStep { desk.step(of: session.optimization) }

    func start() async {
        session.repair?.perform(.accept(.record, true))
        session.repair?.repair()
        await session.repair?.task?.value
    }

    /// Lets everything that can run run.
    func rest() async throws { try await Task.sleep(for: .milliseconds(3)) }
}

@MainActor @Suite(.serialized) struct SimpleDeskTests {
    /// One with questions, one without.
    private nonisolated static let books = [
        ("META-001/pos_printer_settings.xlsx", SimpleStep.permissions), ("PKG-003/pos_calcchain.xlsx", .copy),
    ]

    /// No window at all: nothing is ever drawn. The view is switched before every event in turn, and never.
    @Test(arguments: books, [ViewMode.simple, .advanced]) func theStepEndsWithoutAWindow(
        book: (file: String, last: SimpleStep), first: ViewMode
    ) async throws {
        for moment in 0...Ready.doors + 1 {
            let stand = try await Stand(book.file, isGated: true)
            stand.desk.attend(stand.session, mode: first)
            await stand.start()
            for (door, gate) in stand.gates.enumerated() {
                if door == moment { stand.desk.attend(stand.session, mode: first == .simple ? .advanced : .simple) }
                if stand.session.optimization?.isFigured != true {
                    #expect(stand.step == .repair, "\(moment) \(door)")
                }
                await gate.open()
                try await stand.rest()
            }
            #expect(try await until { stand.session.optimization?.isFigured == true })
            stand.desk.attend(stand.session, mode: .simple)
            #expect(
                try await until { stand.step == book.last },
                "\(moment) \(String(describing: stand.desk.plan(for: stand.session.optimization)))")
            stand.session.close()
        }
    }

    /// All the answers at once, in a window. A window that is on the screen may get them in one frame, where `onChange`
    /// gives up at the fourth; one that is not, as here, has no frames, so the test above is the stricter one.
    @Test(arguments: books, [ViewMode.simple, .advanced]) func theStepEndsInAWindow(
        book: (file: String, last: SimpleStep), first: ViewMode
    ) async throws {
        let name = "SimpleDeskTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(first.rawValue, forKey: ViewMode.key)
        let stand = try await Stand(book.file)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: IntakeScreen(session: stand.session, desk: stand.desk, defaults: defaults))
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        defaults.set(ViewMode.simple.rawValue, forKey: ViewMode.key)
        try await Task.sleep(for: .milliseconds(50))
        window.contentView?.layoutSubtreeIfNeeded()
        await stand.start()
        #expect(try await until { stand.session.optimization?.isFigured == true })
        #expect(try await until { stand.step == book.last })
        window.close()
    }

    /// The corrected file does not read back: no figures are asked for, and the step ends all the same.
    @Test func aDamagedFileEndsTheStepToo() async throws {
        let stand = try await Stand("PKG-003/pos_calcchain.xlsx", isDamaged: true)
        stand.desk.attend(stand.session, mode: .simple)
        await stand.start()
        #expect(try await until { stand.step == .copy })
        stand.session.close()
    }

    /// A refusal, and what follows it, reach the steps with nothing drawn.
    @Test func aSavedChoiceIsFollowedWithoutAWindow() async throws {
        let stand = try await Stand("META-001/pos_printer_settings.xlsx")
        stand.desk.attend(stand.session, mode: .simple)
        await stand.start()
        #expect(try await until { stand.step == .permissions })
        stand.desk.perform(.save, session: stand.session)
        let model = try #require(stand.session.optimization)
        model.save(to: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".xlsx"))
        #expect(stand.step == .copy)
        await model.writeTask?.value
        #expect(try await until { stand.step == .permissions })
        stand.session.close()
    }
}
