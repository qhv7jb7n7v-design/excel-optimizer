import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// Gross, Selected, Expected (design 3.2, section 6; T18), and the background that finds them: a new selection, a
// write or a cancellation in the middle loses no compression and leaves no wrong figure.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Offer: Optimizer {
    let id = ModuleID(rawValue: "STUB")
    let opportunities: [OptimizationOpportunity]
    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        OptimizerOutput(opportunities: opportunities)
    }
}

/// Holds every dry run until it is opened, or until the dry run is cancelled.
private final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waited: Int)>((false, 0))
    var waited: Int { state.withLock { $0.waited } }
    func open() { state.withLock { $0.isOpen = true } }
    func hold() async {
        state.withLock { $0.waited += 1 }
        while !Task.isCancelled, !state.withLock({ $0.isOpen }) { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

private func until(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<10_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return false
}

private func subsets(_ ids: [OpportunityID]) -> [Set<OpportunityID>] {
    ids.reduce([[]]) { result, id in result + result.map { $0.union([id]) } }
}

private func all(_ stream: AsyncStream<SavingsFigures>) async -> [SavingsFigures] {
    var result: [SavingsFigures] = []
    for await figures in stream { result.append(figures) }
    return result
}

private let range1 = SheetBook.range1
private let range2 = SheetBook.range2
private let range3 = SheetBook.range3
private let meta = SheetBook.meta
private let pkg001 = SheetBook.recompress

/// The five operations with the figures a module would give.
private func operations(ranges: String = SheetBook.ranges) throws -> [OptimizationOpportunity] {
    try SheetBook.operations(ranges: ranges).map {
        OptimizationOpportunity(
            id: $0.id, risk: $0.risk, heuristic: SizeEstimate(bytes: 40, confidence: Fixed1(rounding: 0.5)),
            changeSet: $0.changeSet, benefit: $0.benefit)
    }
}

private func newSession(
    _ result: PreflightResult, _ url: URL, _ opportunities: [OptimizationOpportunity], gate: Gate? = nil
) -> OptimizationSession {
    OptimizationSession(
        preflight: result, optimizers: [Offer(opportunities: opportunities)], sourceURL: url,
        beforeEstimate: { await gate?.hold() })
}

@Suite(.enabled(if: ExecutorReferenceTests.available, "python3 is not available")) struct GrossTests {
    /// The second plan makes the sheet larger: the shares of the others go below zero there.
    @Test(arguments: [SheetBook.ranges, SheetBook.rangesInPieces])
    func everySelectionHasTheFiguresOfTheWrite(ranges: String) async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let offered = try operations(ranges: ranges)
        let planner = try Planner(policy: result.policy, opportunities: offered)
        let session = newSession(result, book.url, offered)

        func saved(_ selection: Set<OpportunityID>) async throws -> Int64 {
            try await book.write(selection, planner, result, requireSaving: false).savings.reduce(0) { $0 + $1.bytes }
        }
        // alone, by a write of each operation; with PKG-001 selected what each adds to it, by two
        let packed = try await book.write([pkg001], planner, result, requireSaving: false)
        let sheet = try #require(packed.parts.first { $0.part == SheetBook.part })
        #expect(sheet.compressedAfter < sheet.compressedBefore)
        let packedGuess = Int64(40 * Double(sheet.compressedAfter) / Double(sheet.compressedBefore))
        var figures: [Bool: [OpportunityID: Int64]] = [:]
        for isPacked in [false, true] {
            for operation in offered {
                let (id, base): (OpportunityID, Set<OpportunityID>) = (operation.id, isPacked ? [pkg001] : [])
                let own =
                    base.isEmpty || id == pkg001
                    ? try await saved([id]) : try await saved(base.union([id])) - saved(base)
                let guess = isPacked ? packedGuess : 40
                figures[isPacked, default: [:]][id] = operation.benefit == .tidy ? guess : max(0, own)
            }
        }
        #expect(figures[true]?[range1] != figures[false]?[range1])

        for selection in subsets(offered.map(\.id)) {
            let alone = try #require(figures[selection.contains(pkg001)])
            let states = await all(await session.figures(for: selection))
            let last = try #require(states.last)
            #expect(last.isComplete && last.failure == nil && last.selection == selection)
            if selection.isEmpty {
                #expect(last.expected.bytes == 0 && last.estimate == nil)
            } else {
                let report = try await book.write(selection, planner, result, requireSaving: false)
                if ranges == SheetBook.rangesInPieces, selection == [range3, pkg001] {
                    #expect(try #require(report.savings.first { $0.id == range3 }).bytes < 0)
                }
                #expect(last.expected.bytes == report.saved, "\(selection.sorted())")
                #expect(last.estimate?.savings == report.savings && last.estimate?.resultSize == report.resultSize)
            }
            #expect(last.separate.mapValues(\.bytes) == alone)
            #expect(last.separate.values.allSatisfy { $0.bytes >= 0 })
            #expect(last.gross.bytes == alone.values.reduce(0, +))
            #expect(last.selected.bytes == selection.reduce(0) { $0 + (alone[$1] ?? 0) })
        }
        let log = await session.compressionLog
        #expect(Set(log).count == log.count, "a part was compressed twice with one action")
    }

    @Test func theFiguresComeInOrderAndSayWhatIsAGuess() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let session = newSession(result, book.url, try operations())
        let states = await all(await session.figures(for: [range1, range2]))
        let first = try #require(states.first)
        #expect(first.estimate == nil && first.expected == SavingsFigure(bytes: 80, isApproximate: true))
        #expect(first.selected.isApproximate && first.gross == SavingsFigure(bytes: 200, isApproximate: true))
        #expect(first.separate[range1]?.basis == .pending && first.separate[range2]?.basis == .heuristic)
        // Expected, then Selected, then Gross; nothing goes back to a guess
        let ready = states.map { [$0.expected, $0.selected, $0.gross].map { !$0.isApproximate } }
        #expect(ready.first == [false, false, false] && ready.last == [true, true, true])
        #expect(ready.contains([true, false, false]) && ready.contains([true, true, false]))
        for state in ready { #expect((!state[2] || state[1]) && (!state[1] || state[0])) }
        // the second time what does not depend on the selection is there at once
        let again = await all(await session.figures(for: [range1]))
        #expect(again.first?.gross == states.last?.gross && again.first?.selected.isApproximate == false)
    }

    /// Opened, one tick off, back on: how often the sheet is compressed. PKG-001 and RANGE-001 are ticked at first.
    @Test func openedTickedOffAndOnAgain() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let sheet = SheetBook.part.asciiLowercased
        func compressions(_ offered: [OptimizationOpportunity]) async -> [Int] {
            let session = newSession(result, book.url, offered)
            var counts: [Int] = []
            for selection: Set<OpportunityID> in [[pkg001, range1], [pkg001], [pkg001, range1]] {
                _ = await all(await session.figures(for: selection))
                counts.append(await session.compressionLog.filter { $0.part == sheet }.count)
            }
            return counts
        }
        // as it is, and without the cells; with printer settings on the sheet once more, for Gross
        #expect(await compressions(try operations().filter { $0.id != meta }) == [2, 2, 2])
        #expect(await compressions(try operations()) == [3, 3, 3])
    }

    /// The operations of a question, over what is taken without asking: no compression and no figure of a module, and
    /// what a new compression of the sheet gives is counted once.
    @Test func theRoughFigureStartsFromWhatIsKnown() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let session = newSession(result, book.url, try operations())
        let last = try #require(await all(await session.figures(for: [pkg001])).last)
        let base = try #require(last.estimate).saved
        let added = try #require(last.separate[meta])
        #expect(added.basis == .measured && added.bytes > 0)
        let log = await session.compressionLog.count
        let rough = await session.heuristic(selection: [pkg001, meta]).bytes
        #expect(rough == base + added.bytes)
        #expect(await session.compressionLog.count == log)
        // no more than a few bytes of the end of the file apart
        let exact = try await session.estimate([pkg001, meta]).saved
        #expect(abs(exact - rough) <= 64, "\(rough) \(exact)")
        #expect(await session.heuristic(selection: [pkg001, meta]).bytes == exact)
        // the figure of a module, at the size its sheet has now
        let guess = try #require(last.separate[range2])
        #expect(guess.guessScale < 1 && guess.bytes == Int64(40 * guess.guessScale))
        #expect(await session.heuristic(selection: [pkg001, meta, range2]).bytes == exact + guess.bytes)
    }

    /// A tidy operation is measured when its figure is large, last, and the figure is still not "nothing to do".
    @Test func aLargeFigureOfATidyOperationIsMeasured() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        for (bytes, isMeasured) in [(Int64(9_999), false), (200_000, true)] {
            let offered = try operations().map { operation in
                guard operation.id == range2 else { return operation }
                return OptimizationOpportunity(
                    id: operation.id, risk: operation.risk,
                    heuristic: SizeEstimate(bytes: bytes, confidence: Fixed1(rounding: 0.5)),
                    changeSet: operation.changeSet, benefit: operation.benefit)
            }
            let session = newSession(result, book.url, offered)
            let states = await all(await session.figures(for: []))
            let own = try await session.estimate([range2]).savings.reduce(0) { $0 + $1.bytes }
            let basis: SeparateSaving.Basis = isMeasured ? .pending : .heuristic
            #expect(states.first?.separate[range2] == SeparateSaving(bytes: bytes, basis: basis))
            let expected = SeparateSaving(bytes: isMeasured ? max(0, own) : bytes, basis: .heuristic)
            #expect(states.last?.separate[range2] == expected && states.last?.isComplete == true)
        }
        #expect(DryRun.tidyWorthMeasuring(sourceSize: 2_000_000) == 20_000)
        #expect(DryRun.tidyWorthMeasuring(sourceSize: 100_000_000) == 100_000)
    }

    // MARK: Interruptions

    @Test func aNewSelectionEndsTheOneBefore() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let gate = Gate()
        let session = newSession(result, book.url, try operations(), gate: gate)
        let first = await session.figures(for: [range1])
        #expect(await until { gate.waited == 1 })
        let second = await session.figures(for: [pkg001, range3])
        gate.open()
        let old = await all(first)
        #expect(old.count == 1 && old.allSatisfy { $0.expected.isApproximate && $0.failure == nil })
        let states = await all(second)
        #expect(states.last?.isComplete == true && states.allSatisfy { $0.selection == [pkg001, range3] })
        #expect(!(await session.isEstimating))
    }

    @Test func manyQuickSelectionsEndInTheRightFigures() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let offered = try operations()
        let session = newSession(result, book.url, offered)
        let choices = subsets(offered.map(\.id))
        var last: AsyncStream<SavingsFigures>?
        for step in 0..<120 {
            last = await session.figures(for: choices[step * 7 % choices.count])
            if step % 3 == 0 { try await Task.sleep(for: .microseconds(step * 40)) }
        }
        let stream = try #require(last)
        let states = await all(stream)
        let selection = choices[119 * 7 % choices.count]
        let fresh = await all(await newSession(result, book.url, offered).figures(for: selection))
        #expect(states.last == fresh.last && states.last?.isComplete == true)
        let log = await session.compressionLog
        #expect(Set(log).count == log.count, "a part was compressed twice with one action")
    }

    @Test func cancelEndsTheStreamAndTheSessionStaysUsable() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let gate = Gate()
        let session = newSession(result, book.url, try operations(), gate: gate)
        let stream = await session.figures(for: [range1])
        #expect(await until { gate.waited == 1 })
        await session.cancel()
        let states = await all(stream)
        #expect(states.last?.isComplete == false && states.last?.failure == nil)
        // a listener that goes away stops the work too
        let listener = Task { await all(await session.figures(for: [range1])) }
        #expect(await until { gate.waited == 2 })
        listener.cancel()
        _ = await listener.value
        #expect(await until { !(await session.isEstimating) })
        gate.open()
        #expect(await all(await session.figures(for: [range1])).last?.isComplete == true)
    }

    /// An `estimate` of the App in the middle: both answers come.
    @Test func anEstimateInTheMiddleHoldsTheFiguresBack() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let offered = try operations()
        let gate = Gate()
        let session = newSession(result, book.url, offered, gate: gate)
        let stream = await session.figures(for: [range1])
        #expect(await until { gate.waited == 1 })
        gate.open()
        let estimate = try await session.estimateAll()
        #expect(estimate.selected.count == offered.count)
        #expect(await all(stream).last?.isComplete == true)
    }

    @Test func aFailureIsShownOnceAndEndsTheStream() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let session = newSession(result, book.url, try operations())
        let unknown = OpportunityID(rawValue: "NOPE")
        let states = await all(await session.figures(for: [unknown]))
        #expect(states.last?.failure == .plan(.unknownOpportunity(unknown)) && states.last?.isComplete == false)
        // two operations with one id: there is no plan at all
        let twice = newSession(result, book.url, try operations() + operations())
        #expect(await all(await twice.figures(for: [range1])).last?.failure == .plan(.duplicateOpportunity(range1)))
    }

    /// Parts compressed before a cancellation are not compressed again.
    @Test func aCancelledEstimateLeavesWhatItCompressed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-gross-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "many.xlsx")
        let script = """
            import random, shutil, sys, zipfile
            shutil.copy(sys.argv[1], sys.argv[2])
            chance = random.Random(1)
            with zipfile.ZipFile(sys.argv[2], "a", zipfile.ZIP_DEFLATED, compresslevel=1) as book:
                words = [b"%d;" % number for number in range(5000)]
                for number in range(16):
                    book.writestr("xl/more%d.xml" % number, b"".join(chance.choices(words, k=400000)))
            """
        let fixture = Fixtures.url("META-001/pos_printer_settings.xlsx")
        let made = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", script, fixture.path, url.path], input: Data())
        try #require(made.status == 0)
        let result = await preflight(url, limits: ReadLimits(), log: SilentLog())
        try #require(result.policy.writeBlockers == [])
        let parts = try #require(result.context?.index).entries.compactMap { $0.method == .deflated ? $0.part : nil }
        let recompression = OptimizationOpportunity(
            id: pkg001, risk: .low,
            changeSet: ChangeSet(parts.map { PartChange(part: $0, action: .recompressIfSmaller) }))
        let session = newSession(result, url, [recompression])
        let stream = await session.figures(for: [pkg001])
        #expect(await until { await session.compressionLog.count >= 3 })
        await session.cancel()
        _ = await all(stream)
        let states = await all(await session.figures(for: [pkg001]))
        #expect(states.last?.isComplete == true, "\(String(describing: states.last?.failure))")
        let log = await session.compressionLog
        #expect(log.count == parts.count && Set(log).count == log.count)
    }
}

/// The links and the names that hold them (design 4.2, section 6; T16).
@Suite(.enabled(if: ExecutorReferenceTests.available, "python3 is not available")) struct LinkFiguresTests {
    @Test(arguments: [Benefit.size, .tidy])
    func theLinksAreMeasuredWithTheNamesSelected(benefit: Benefit) async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let offered = try book.operations(result, nameBenefit: benefit)
        let planner = try Planner(policy: result.policy, opportunities: offered)
        let session = newSession(result, book.url, offered)
        let groups = Set(LinkBook.groups.values)
        func saved(_ selection: Set<OpportunityID>) async throws -> Int64 {
            selection.isEmpty
                ? 0 : try await book.write(selection, planner, result).savings.reduce(0) { $0 + $1.bytes }
        }
        // with PKG-001 selected: what each adds to it
        var figures: [Bool: [OpportunityID: Int64]] = [:]
        for isPacked in [false, true] {
            let base: Set<OpportunityID> = isPacked ? [LinkBook.recompress] : []
            for operation in offered where operation.id != LinkBook.links {
                let own =
                    operation.id == LinkBook.recompress
                    ? try await saved([operation.id]) : try await saved(base.union([operation.id])) - saved(base)
                figures[isPacked, default: [:]][operation.id] = max(0, own)
            }
        }
        for selection in subsets(offered.map(\.id)) {
            let packed = selection.intersection([LinkBook.recompress])
            let alone = try #require(figures[!packed.isEmpty])
            let last = try #require(await all(await session.figures(for: selection)).last)
            #expect(last.isComplete && last.failure == nil)
            let names = selection.intersection(groups)
            // by two writes: with the names and without the links
            let base = names.union(packed)
            let expected = max(0, try await saved(base.union([LinkBook.links])) - saved(base))
            let links = try #require(last.separate[LinkBook.links])
            #expect(links.bytes == expected && links.basis == .measured, "\(selection.sorted())")
            var separate = alone
            separate[LinkBook.links] = expected
            if benefit == .tidy {
                for id in groups {
                    let scale = try #require(last.separate[id]).guessScale
                    #expect(packed.isEmpty ? scale == 1 : scale <= 1)
                    separate[id] = Int64(40 * scale)
                }
            }
            #expect(last.separate.mapValues(\.bytes) == separate)
            #expect(last.gross.bytes == separate.values.reduce(0, +))
            #expect(last.selected.bytes == selection.reduce(0) { $0 + (separate[$1] ?? 0) })
            // ticked or not, the card says how many links wait
            let holding = [NameGroup.external, .ordinary].filter { !names.contains(LinkBook.groups[$0] ?? pkg001) }
            #expect(links.waiting?.count ?? 0 == holding.count)
            if names.count == 1, selection == names.union([LinkBook.links]), benefit == .size {
                // one group and its links: the sum is what the write takes off, no byte twice
                #expect(last.selected.bytes == (try await saved(selection)))
            }
        }
        let log = await session.compressionLog
        #expect(Set(log).count == log.count, "a part was compressed twice with one action")
    }

    /// A tick of the links leaves their figure; one of a name or of PKG-001 makes it a guess again.
    @Test func namesAndPackingMakeTheFigureOfTheLinksNew() async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let session = newSession(result, book.url, try book.operations(result))
        let external = try #require(LinkBook.groups[.external])
        _ = await all(await session.figures(for: [external]))
        func first(_ selection: Set<OpportunityID>) async throws -> SeparateSaving.Basis? {
            try #require(await all(await session.figures(for: selection)).first).separate[LinkBook.links]?.basis
        }
        #expect(try await first([external, LinkBook.links]) == .measured)
        #expect(try await first([external, LinkBook.links, LinkBook.recompress]) == .pending)
        #expect(try await first([]) == .pending)
        #expect(try await first([external]) == .measured)
    }
}
