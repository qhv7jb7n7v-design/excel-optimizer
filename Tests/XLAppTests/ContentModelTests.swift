import Foundation
import Testing
import XLCore

@testable import XLApp

/// Does not look at a cancel once the corrected file is made.
private struct LateRepair: ContentRepairing {
    let stub: StubRepair
    /// Opened when the file is made; the answer then waits for `gate`.
    let isMade: Latch
    let gate: Latch

    func proposal(_ answers: ContentAnswers) async throws(ContentError) -> ContentProposal {
        try await stub.proposal(answers)
    }

    func repair(
        _ answers: ContentAnswers, accepted: Set<ConsentKind>, granted: Set<WriteConfirmation>,
        progress: any RepairProgressReceiver
    ) async throws(ContentError) -> RepairedBook {
        let made = try await stub.repair(answers, accepted: accepted, granted: granted, progress: progress)
        await isMade.open()
        await gate.wait()
        return made
    }

    func discard() async { await stub.discard() }
}

@MainActor @Suite struct ContentModelTests {
    private let everything: Set<ConsentKind> = [
        .record, .lost, .fontSize, .sheetName, .longText, .rounding, .address,
    ]

    private func opened(_ stub: StubRepair, isSigned: Bool = false) async -> ContentModel {
        let model = ContentModel(repairing: stub, hasMacros: false, isSigned: isSigned)
        await model.task?.value
        return model
    }

    private func tickAll(_ model: ContentModel) {
        for question in model.questions { model.perform(.accept(question.kind, true)) }
    }

    private func isChoosing(_ model: ContentModel) -> Bool {
        if case .choosing = model.state { true } else { false }
    }

    private func isRepaired(_ model: ContentModel) -> Bool {
        if case .repaired = model.state { true } else { false }
    }

    @Test func nothingIsTickedAndOneMissingTickStopsTheRepair() async throws {
        let stub = StubRepair()
        let model = await opened(stub)
        #expect(isChoosing(model) && model.answers == RepairAnswers())
        #expect(Set(model.questions.map(\.kind)) == everything)

        for question in model.questions {
            tickAll(model)
            #expect(model.canRepair)
            model.perform(.accept(question.kind, false))
            #expect(!model.canRepair, "\(question.kind)")
            model.repair()
            #expect(isChoosing(model))
        }
        #expect(stub.repairs.isEmpty)
    }

    @Test func allTheConsentsGoToTheCore() async throws {
        let stub = StubRepair()
        let model = await opened(stub, isSigned: true)
        tickAll(model)
        #expect(!model.canRepair)
        model.perform(.acceptSignature(true))
        model.repair()
        #expect(model.isWorking)
        await model.task?.value

        #expect(isRepaired(model) && model.book != nil)
        #expect(
            stub.repairs == [.init(answers: ContentAnswers(), accepted: everything, granted: [.signedPackage])])
        #expect(stub.proposals.count == 1)
    }

    /// A tick for a checkbox that is not on the screen is no consent.
    @Test func anUnknownTickIsNotTaken() async {
        let model = await opened(StubRepair { _ in RepairSamples.one })
        model.perform(.accept(.longText, true))
        model.perform(.acceptSignature(true))
        #expect(model.answers == RepairAnswers())
    }

    @Test func aCancelledRepairKeepsTheTicks() async throws {
        let gate = Latch()
        let stub = StubRepair(gate: gate)
        let model = await opened(stub)
        tickAll(model)
        model.repair()
        #expect(try await until { stub.repairs.count == 1 })
        model.cancel()
        #expect(isChoosing(model) && model.wasCancelled && model.answers.accepted == everything)

        // at once again: the session is not asked before the first one has ended
        model.repair()
        #expect(!model.wasCancelled)
        await gate.open()
        await model.task?.value
        #expect(isRepaired(model) && stub.repairs.count == 2 && !stub.overlapped)
    }

    /// Cancelled when the corrected file lay ready: the answer is dropped, so the file goes at once, and the end of the
    /// program waits for that. The next repair makes its own.
    @Test func aFileThatComesAfterTheCancelIsRemoved() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "late-\(UUID().uuidString).xlsx")
        let (stub, isMade, gate) = (StubRepair(temporary: temporary), Latch(), Latch())
        let model = ContentModel(
            repairing: LateRepair(stub: stub, isMade: isMade, gate: gate), hasMacros: false, isSigned: false)
        await model.task?.value
        tickAll(model)
        model.repair()
        // a file on the disk is not enough: a repair cancelled before its end removes it itself
        await isMade.wait()
        model.cancel()
        #expect(QuitGuard.shared.mustWait)
        await gate.open()
        model.repair()
        await model.task?.value
        #expect(stub.discards == 1 && !stub.overlapped)
        #expect(isRepaired(model) && FileManager.default.fileExists(atPath: temporary.path))
        await model.shutDownAndWait()
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
    }

    @Test func anErrorKeepsTheTicks() async throws {
        let error = ContentError.auditFailed([.unreadable(nil)])
        let model = await opened(StubRepair(errors: [error]))
        tickAll(model)
        model.repair()
        await model.task?.value
        guard case .failed(_?, error) = model.state else {
            Issue.record("\(model.state)")
            return
        }
        #expect(model.book == nil)
        model.back()
        #expect(isChoosing(model) && model.answers.accepted == everything && !model.wasCancelled)
        model.repair()
        await model.task?.value
        #expect(isRepaired(model))
    }

    @Test func backWithoutChangesDoesNotRepairAgain() async throws {
        let stub = StubRepair()
        let model = await opened(stub)
        tickAll(model)
        model.repair()
        await model.task?.value
        model.back()
        #expect(isChoosing(model) && model.book != nil)
        model.perform(.accept(.record, false))
        model.repair()
        #expect(isChoosing(model))
        model.perform(.accept(.record, true))
        model.repair()
        #expect(isRepaired(model) && stub.repairs.count == 1)
    }

    @Test func anotherNameIsRepairedAgain() async throws {
        let stub = StubRepair { RepairSamples.many($0) }
        let model = await opened(stub)
        tickAll(model)
        model.repair()
        await model.task?.value
        model.back()
        model.perform(.rename(RepairSamples.sheet, "Sales"))
        #expect(model.canRepair)
        model.repair()
        await model.task?.value

        let wanted = ContentAnswers(sheetNames: [RepairSamples.sheet: "Sales"])
        #expect(isRepaired(model) && stub.repairs.map(\.answers) == [ContentAnswers(), wanted])
        #expect(stub.proposals == [ContentAnswers(), wanted])
        // the suggestion typed again is no answer
        model.back()
        model.perform(.rename(RepairSamples.sheet, RepairSamples.shortName))
        #expect(model.answers.sheetNames.isEmpty)
    }

    @Test func aWrongNameStopsTheRepair() async throws {
        let model = await opened(StubRepair())
        tickAll(model)
        model.perform(.rename(RepairSamples.sheet, "Prices"))
        #expect(!model.canRepair && model.answers.sheetNames == [RepairSamples.sheet: "Prices"])
        model.perform(.rename(RepairSamples.otherSheet, "Other"))
        #expect(model.answers.sheetNames.count == 1)
        model.perform(.rename(RepairSamples.sheet, "Sales"))
        #expect(model.canRepair)
    }

    /// The consent was to what the list said.
    @Test func aConsequenceThatChangedWithTheNameLosesItsTick() async throws {
        let stub = StubRepair { answers in
            let list = RepairSamples.many(answers)
            guard !answers.sheetNames.isEmpty else { return list }
            return ContentProposal(
                fixes: list.fixes.filter { $0.kind != .longSheetName }
                    + [RepairSamples.rename(answers, mentions: [.macro, .query])])
        }
        let model = await opened(stub)
        tickAll(model)
        model.perform(.rename(RepairSamples.sheet, "Sales"))
        model.repair()
        await model.task?.value
        #expect(isChoosing(model) && stub.repairs.isEmpty)
        #expect(model.answers.accepted == everything.subtracting([.sheetName]))
        // and the screen says which one and why
        #expect(model.revised == [.sheetName] && model.attention == .question(.sheetName))
        let presenter = ContentPresenter(language: .en)
        let input = model.input(fileName: "Prices.xlsx", causes: [])
        guard case .choice(let choice)? = presenter.screen(input) else {
            Issue.record("no choice")
            return
        }
        #expect(choice.rows.filter { $0.notice != nil }.map(\.id) == [.sheetName])
        #expect(choice.attention == .question(.sheetName))
        #expect(presenter.attentionWords(input)?.hasPrefix("Shorten sheet names to 31 characters. The new") == true)
        model.perform(.accept(.sheetName, true))
        model.repair()
        await model.task?.value
        #expect(isRepaired(model) && stub.repairs.count == 1)
        #expect(model.revised.isEmpty && model.attention == nil)
    }

    /// A name the core does not take leads back to its field, and another one goes through.
    @Test func aNameTheCoreRefusesIsShownAtItsField() async throws {
        let model = await opened(StubRepair(errors: [.invalidSheetName(RepairSamples.sheet, .taken)]))
        tickAll(model)
        model.repair()
        await model.task?.value
        #expect(isChoosing(model) && !model.canRepair)
        #expect(model.questions.flatMap(\.names).map(\.problem) == [.taken])
        #expect(model.attention == .name(RepairSamples.sheet))
        let said = ContentPresenter(language: .en).attentionWords(model.input(fileName: "x.xlsx", causes: []))
        #expect(said?.hasSuffix("The workbook already has a sheet with this name.") == true)
        model.perform(.rename(RepairSamples.sheet, "Sales"))
        #expect(model.canRepair)
    }

    /// A cause that stays only with the typed name: the list with the old one is still there.
    @Test func aNameThatCannotBeRepairedLeadsBack() async throws {
        let stub = StubRepair { answers in
            answers.sheetNames.isEmpty ? RepairSamples.many : RepairSamples.blocked
        }
        let model = await opened(stub)
        tickAll(model)
        model.perform(.rename(RepairSamples.sheet, "Sales"))
        model.repair()
        await model.task?.value
        guard case .failed(_?, .notRepairable) = model.state else {
            Issue.record("\(model.state)")
            return
        }
        model.back()
        #expect(isChoosing(model) && Set(model.questions.map(\.kind)) == everything)
    }

    @Test func aCauseThatStaysClosesTheRepair() async throws {
        let lists: [ContentProposal] = [RepairSamples.blocked, ContentProposal(fixes: [])]
        let blocked = await opened(StubRepair { _ in lists[0] })
        guard case .blocked = blocked.state else {
            Issue.record("\(blocked.state)")
            return
        }
        tickAll(blocked)
        blocked.repair()
        #expect(!blocked.isWorking && blocked.answers.accepted.isEmpty)

        let empty = await opened(StubRepair { _ in lists[1] })
        guard case .failed(nil, .nothingToFix) = empty.state else {
            Issue.record("\(empty.state)")
            return
        }
        let thrown = await opened(
            StubRepair { _ throws(ContentError) in throw .notRepairable(RepairSamples.blocked.leftovers) })
        guard case .blocked = thrown.state else {
            Issue.record("\(thrown.state)")
            return
        }
    }

    @Test func theProgressIsShown() async throws {
        let gate = Latch()
        let model = await opened(StubRepair(gate: gate))
        tickAll(model)
        model.repair()
        let isShown = try await until {
            if case .working(_, let progress) = model.state { progress.fraction == 0.4 } else { false }
        }
        #expect(isShown)
        await gate.open()
        await model.task?.value
        #expect(isRepaired(model))
    }

    /// The temporary file goes after the work that makes it, whichever way the workbook leaves the window.
    @Test func theTemporaryFileIsGivenBack() async throws {
        let gate = Latch()
        let stub = StubRepair(gate: gate)
        let model = await opened(stub)
        tickAll(model)
        model.repair()
        #expect(try await until { stub.repairs.count == 1 })
        model.shutDown()
        #expect(stub.discards == 0)
        await gate.open()
        await model.shutDownAndWait()
        #expect(stub.discards == 1 && !stub.overlapped && model.book == nil && !isRepaired(model))
        model.repair()
        #expect(stub.repairs.count == 1)

        let dropped = StubRepair()
        var gone: ContentModel? = await opened(dropped)
        #expect(gone != nil)
        gone = nil
        #expect(try await until { dropped.discards == 1 })
    }

    @Test func aSavedCopyGivesTheFileBackAndKeepsTheList() async throws {
        let stub = StubRepair()
        let model = await opened(stub)
        tickAll(model)
        model.repair()
        await model.task?.value
        model.releaseFile()
        await model.task?.value
        #expect(stub.discards == 1 && model.book == nil && isRepaired(model) && !model.questions.isEmpty)
        // the file is gone: from here it has to be made again
        model.back()
        model.repair()
        #expect(model.isWorking)
        await model.task?.value
        #expect(stub.repairs.count == 2)
    }
}
