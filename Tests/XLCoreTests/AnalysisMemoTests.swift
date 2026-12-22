import Testing

@testable import XLCore

private struct Boom: Error {}

/// How many computations started; each one may be held until the test lets it go.
private actor Probe {
    private(set) var started = 0
    private(set) var cancelled = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func start() { started += 1 }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { held.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in held { continuation.resume() }
        held = []
    }

    func noteCancelled() { cancelled += 1 }
}

private func until(_ condition: () async -> Bool) async {
    while !(await condition()) { await Task.yield() }
}

@Suite("AnalysisMemo")
struct AnalysisMemoTests {
    private let key = MemoKey<Int>("scan", part: PartName(rawValue: "/xl/worksheets/sheet1.xml"))

    private func held(_ memo: AnalysisMemo, _ probe: Probe, value: Int = 7) -> Task<Int, any Error> {
        let key = key
        return Task {
            try await memo.value(for: key) {
                await probe.start()
                await probe.wait()
                if Task.isCancelled { await probe.noteCancelled() }
                return value
            }
        }
    }

    @Test("requests that come together wait for one computation, later ones get the kept value")
    func once() async throws {
        let memo = AnalysisMemo()
        let probe = Probe()
        let tasks = (0..<8).map { _ in held(memo, probe) }
        await until { await memo.waiterCount(for: key) == 8 }
        await probe.open()
        for task in tasks { #expect(try await task.value == 7) }
        #expect(try await held(memo, probe, value: 9).value == 7)
        #expect(await probe.started == 1)
    }

    @Test("name, part and type of the value tell keys apart")
    func keys() async throws {
        let memo = AnalysisMemo()
        let other = PartName(rawValue: "/xl/worksheets/sheet2.xml")
        #expect(try await memo.value(for: key) { 1 } == 1)
        #expect(try await memo.value(for: MemoKey<Int>("scan", part: other)) { 2 } == 2)
        #expect(try await memo.value(for: MemoKey<Int>("tally", part: key.part)) { 3 } == 3)
        #expect(try await memo.value(for: MemoKey<String>("scan", part: key.part)) { "4" } == "4")
        #expect(try await memo.value(for: key) { 5 } == 1)
    }

    @Test("an error reaches every waiter and is not remembered")
    func errors() async throws {
        let memo = AnalysisMemo()
        let probe = Probe()
        let key = key
        let tasks = (0..<3).map { _ in
            Task {
                try await memo.value(for: key) {
                    await probe.wait()
                    throw Boom()
                }
            }
        }
        await until { await memo.waiterCount(for: key) == 3 }
        await probe.open()
        for task in tasks {
            await #expect(throws: Boom.self) { try await task.value }
        }
        #expect(try await memo.value(for: key) { 2 } == 2)
    }

    @Test("a cancelled request leaves at once, the others still get the value")
    func oneCancels() async throws {
        let memo = AnalysisMemo()
        let probe = Probe()
        let first = held(memo, probe)
        await until { await memo.waiterCount(for: key) == 1 }
        let second = held(memo, probe)
        await until { await memo.waiterCount(for: key) == 2 }
        first.cancel()
        // the computation is still held: the answer can only come from the cancellation
        await #expect(throws: CancellationError.self) { try await first.value }
        await probe.open()
        #expect(try await second.value == 7)
        #expect(await probe.started == 1)
        #expect(await probe.cancelled == 0)
    }

    @Test("when nobody waits the computation is cancelled and not remembered")
    func allCancel() async throws {
        let memo = AnalysisMemo()
        let probe = Probe()
        let task = held(memo, probe)
        await until { await probe.started == 1 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await memo.waiterCount(for: key) == 0)
        // a new request computes again, even while the abandoned computation is still running
        let next = held(memo, probe, value: 8)
        await until { await probe.started == 2 }
        await probe.open()
        #expect(try await next.value == 8)
        await until { await probe.cancelled == 1 }
        #expect(try await memo.value(for: key) { 0 } == 8)
    }

    @Test("a request of a cancelled task computes nothing")
    func cancelledBefore() async {
        let memo = AnalysisMemo()
        let probe = Probe()
        let key = key
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await memo.value(for: key) {
                await probe.start()
                return 1
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await probe.started == 0)
    }

    @Test("the limits of a workbook of the design")
    func bookLimit() {
        let limit = MemoCost.bookLimit
        #expect(limit.rules == 200_000)
        #expect(limit.ruleTextBytes == 64 << 20)
        #expect(limit.areas == 1_000_000)
        #expect(limit.formatFormulas == 1_000_000)
        #expect(limit.fits(in: limit))
        for more in [MemoCost(rules: 1), MemoCost(ruleTextBytes: 1), MemoCost(areas: 1), MemoCost(formatFormulas: 1)] {
            #expect(!(limit + more).fits(in: limit))
        }
    }

    @Test("a value over the limit is not kept, nothing with a cost is taken after it")
    func overLimit() async throws {
        let memo = AnalysisMemo(limit: MemoCost(areas: 10))
        let probe = Probe()
        func ask(_ name: String, areas: Int) async throws -> Int {
            let compute: @Sendable () async throws -> Int = {
                await probe.start()
                return areas
            }
            return try await memo.value(for: MemoKey<Int>(name), cost: { MemoCost(areas: $0) }, compute: compute)
        }
        #expect(try await ask("a", areas: 6) == 6)
        // kept: counted once however often it is asked
        #expect(try await ask("a", areas: 6) == 6)
        #expect(try await ask("b", areas: 4) == 4)
        #expect(await !memo.isLimitExceeded)
        await #expect(throws: AnalysisMemoError.limitExceeded) { try await ask("c", areas: 1) }
        await #expect(throws: AnalysisMemoError.limitExceeded) { try await ask("c", areas: 1) }
        #expect(await probe.started == 3)
        await #expect(throws: AnalysisMemoError.limitExceeded) { try await ask("d", areas: 1) }
        #expect(await memo.isLimitExceeded)
        // what was kept stays, and a value without a cost is still kept
        #expect(try await ask("a", areas: 6) == 6)
        #expect(try await ask("e", areas: 0) == 0)
        #expect(try await ask("e", areas: 0) == 0)
        #expect(await probe.started == 5)
    }

    /// The figure does not depend on the order in which the values came, also when more than one is over.
    @Test func whatThereIsTooMuchOf() async throws {
        let costs = [
            MemoCost(rules: 5, areas: 4), MemoCost(rules: 6), MemoCost(ruleTextBytes: 9, areas: 7),
            MemoCost(formatFormulas: 1),
        ]
        for order in [[0, 1, 2, 3], [3, 2, 1, 0], [2, 0, 3, 1], [1, 3, 0, 2]] {
            let memo = AnalysisMemo(limit: MemoCost(rules: 100, ruleTextBytes: 100, areas: 10, formatFormulas: 0))
            #expect(await memo.exceededFigure == nil)
            for index in order {
                _ = try? await memo.value(
                    for: MemoKey<Int>("\(index)"), cost: { _ in costs[index] }, compute: { index })
            }
            #expect(await memo.isLimitExceeded)
            #expect(await memo.exceededFigure == .areas, "\(order)")
        }
    }
}
