/// The name of one computation in an `AnalysisMemo`: what is computed and, for a sheet, on which part. The type of
/// the value belongs to the identity, so two keys of different types never meet.
public struct MemoKey<Value: Sendable>: Hashable, Sendable {
    public let name: String
    public let part: PartName?

    public init(_ name: String, part: PartName? = nil) {
        self.name = name
        self.part = part
    }

    fileprivate var slot: MemoSlot { MemoSlot(type: ObjectIdentifier(Value.self), name: name, part: part) }
}

private struct MemoSlot: Hashable, Sendable {
    let type: ObjectIdentifier
    let name: String
    let part: PartName?
}

/// What a remembered value keeps of the workbook, in the units the limits of a book are set in (design 3.2, 3.4).
public struct MemoCost: Sendable, Hashable {
    /// Rules of conditional formatting.
    public var rules: Int
    /// The text of those rules, in bytes.
    public var ruleTextBytes: Int
    /// Rectangles of cells.
    public var areas: Int
    /// Formulas with `CELL`.
    public var formatFormulas: Int

    public init(rules: Int = 0, ruleTextBytes: Int = 0, areas: Int = 0, formatFormulas: Int = 0) {
        self.rules = rules
        self.ruleTextBytes = ruleTextBytes
        self.areas = areas
        self.formatFormulas = formatFormulas
    }

    public static let zero = MemoCost()

    /// The limits of one workbook (design 3.2, 3.4).
    public static let bookLimit = MemoCost(
        rules: 200_000, ruleTextBytes: 64 << 20, areas: 1_000_000, formatFormulas: 1_000_000)

    public static func + (left: MemoCost, right: MemoCost) -> MemoCost {
        MemoCost(
            rules: left.rules + right.rules, ruleTextBytes: left.ruleTextBytes + right.ruleTextBytes,
            areas: left.areas + right.areas, formatFormulas: left.formatFormulas + right.formatFormulas)
    }

    /// Whether no figure is above the one of `limit`.
    public func fits(in limit: MemoCost) -> Bool {
        rules <= limit.rules && ruleTextBytes <= limit.ruleTextBytes && areas <= limit.areas
            && formatFormulas <= limit.formatFormulas
    }
}

/// The figures of `MemoCost`, by the names findings use.
public enum MemoFigure: String, Codable, Sendable, CaseIterable {
    case rules, ruleText, areas, formatFormulas

    fileprivate func value(of cost: MemoCost) -> Int {
        switch self {
        case .rules: cost.rules
        case .ruleText: cost.ruleTextBytes
        case .areas: cost.areas
        case .formatFormulas: cost.formatFormulas
        }
    }
}

public enum AnalysisMemoError: Error, Equatable, Sendable {
    /// The value does not fit into what is left of the limits of the workbook; it is not kept.
    case limitExceeded
}

/// The results shared by the analyzers and the optimizers of one opened workbook (ADR-0012, 7): one key, one
/// computation.
///
/// - Requests that come while a value is being computed wait for that computation.
/// - An error and a cancellation are not remembered: the next request computes again.
/// - A request whose task is cancelled gets `CancellationError` at once. The computation itself is cancelled only
///   when nobody waits for it any more.
/// - What the kept values hold is bounded by `limit`. A value that does not fit is dropped, its key answers
///   `limitExceeded` from then on, and no other value with a cost is taken. Which key is the one that does not fit
///   depends on the order of parallel reads; whether the workbook fits does not. A caller decides by
///   `isLimitExceeded`, after all its reads.
///
/// A computation may ask the memo for another key, but not for its own one: that would wait for itself.
public actor AnalysisMemo {
    private struct Flight {
        let id: Int
        var task: Task<Void, Never>?
        var waiters: [Int: CheckedContinuation<any Sendable, any Error>]
    }

    private enum Entry {
        case running(Flight)
        case kept(any Sendable)
        case rejected
    }

    private let limit: MemoCost
    private var entries: [MemoSlot: Entry] = [:]
    private var used = MemoCost.zero
    /// What all the values would have taken, the refused ones too: the same in whatever order they came.
    private var asked = MemoCost.zero
    private var lastID = 0

    /// Whether some value of this workbook did not fit into the limits.
    public private(set) var isLimitExceeded = false

    /// What there is too much of; nil if everything fitted. Like `isLimitExceeded`, to be asked after all reads.
    public var exceededFigure: MemoFigure? {
        guard isLimitExceeded else { return nil }
        return MemoFigure.allCases.first { $0.value(of: asked) > $0.value(of: limit) }
    }

    public init(limit: MemoCost = .bookLimit) {
        self.limit = limit
    }

    /// The value of `key`: the kept one, the one being computed, or the one `compute` gives now.
    ///
    /// - Parameter cost: what the value keeps; it counts once, when the value is kept.
    /// - Throws: what `compute` throws, `CancellationError`, `AnalysisMemoError.limitExceeded`.
    public func value<Value: Sendable>(
        for key: MemoKey<Value>,
        cost: @escaping @Sendable (Value) -> MemoCost = { _ in .zero },
        compute: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let slot = key.slot
        switch entries[slot] {
        case .kept(let value): return try Self.typed(value)
        case .rejected: throw AnalysisMemoError.limitExceeded
        case .running, nil: break
        }
        let waiter = nextID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<any Sendable, any Error>) in
                join(slot, waiter: waiter, continuation: continuation) {
                    let value = try await compute()
                    return (value, cost(value))
                }
            }
        } onCancel: {
            Task { await self.leave(slot, waiter: waiter) }
        }
        return try Self.typed(value)
    }

    /// How many requests wait for the computation of `key`: for tests.
    func waiterCount<Value>(for key: MemoKey<Value>) -> Int {
        if case .running(let flight) = entries[key.slot] { flight.waiters.count } else { 0 }
    }

    // MARK: - private

    /// A key holds values of its own type only, so this does not fail.
    private static func typed<Value>(_ value: any Sendable) throws -> Value {
        guard let typed = value as? Value else { throw CancellationError() }
        return typed
    }

    private func nextID() -> Int {
        lastID += 1
        return lastID
    }

    private func join(
        _ slot: MemoSlot, waiter: Int, continuation: CheckedContinuation<any Sendable, any Error>,
        compute: @escaping @Sendable () async throws -> (any Sendable, MemoCost)
    ) {
        // cancelled before it got here: `leave` may already have found nothing to remove
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if case .running(var flight) = entries[slot] {
            flight.waiters[waiter] = continuation
            entries[slot] = .running(flight)
            return
        }
        let id = nextID()
        // the task cannot report before this method returns: it has to come back to the actor first
        let task = Task {
            let result: Result<(any Sendable, MemoCost), any Error>
            do {
                result = .success(try await compute())
            } catch {
                result = .failure(error)
            }
            self.finish(slot, flight: id, result: result)
        }
        entries[slot] = .running(Flight(id: id, task: task, waiters: [waiter: continuation]))
    }

    private func finish(_ slot: MemoSlot, flight id: Int, result: Result<(any Sendable, MemoCost), any Error>) {
        // a computation everybody gave up on: its key is free or belongs to a newer one
        guard case .running(let flight) = entries[slot], flight.id == id else { return }
        let answer: Result<any Sendable, any Error>
        switch result {
        case .success(let (value, cost)):
            asked = asked + cost
            let total = used + cost
            if cost == .zero || (!isLimitExceeded && total.fits(in: limit)) {
                used = total
                entries[slot] = .kept(value)
                answer = .success(value)
            } else {
                isLimitExceeded = true
                entries[slot] = .rejected
                answer = .failure(AnalysisMemoError.limitExceeded)
            }
        case .failure(let error):
            entries[slot] = nil
            answer = .failure(error)
        }
        for continuation in flight.waiters.values {
            continuation.resume(with: answer)
        }
    }

    private func leave(_ slot: MemoSlot, waiter: Int) {
        guard case .running(var flight) = entries[slot],
            let continuation = flight.waiters.removeValue(forKey: waiter)
        else { return }
        if flight.waiters.isEmpty {
            flight.task?.cancel()
            entries[slot] = nil
        } else {
            entries[slot] = .running(flight)
        }
        continuation.resume(throwing: CancellationError())
    }
}
