/// What one part gave, or why it gave nothing.
enum PartOutcome<Value: Sendable>: Sendable {
    case read(Value)
    case failed(UnavailableReason)

    var failure: UnavailableReason? {
        if case .failed(let reason) = self { reason } else { nil }
    }

    var value: Value? {
        if case .read(let value) = self { value } else { nil }
    }

    func observed<Field>(_ field: (Value) -> Field?) -> Observed<Field> {
        switch self {
        case .read(let value): field(value).map { .value($0) } ?? .absent
        case .failed(let reason): .unavailable(reason)
        }
    }
}

/// The package, the graph and what went wrong while reading, for one run of A-02.
struct StructureReads {
    let package: any ReadOnlyPackage
    let context: AnalysisContext
    private(set) var unreadable: [PartName: UnavailableReason] = [:]
    private(set) var mixedParts: Set<PartName> = []

    init(package: any ReadOnlyPackage, context: AnalysisContext) {
        self.package = package
        self.context = context
        for relationship in context.graph.relationships {
            guard case .part(let target) = relationship.target else { continue }
            note(relationship.conformance, of: relationship.source ?? target)
        }
    }

    /// Existing parts that `source` points at with one of the kinds, unique, ordered by name.
    func targets(of source: PartName, _ kinds: String...) -> [PartName] {
        let wanted = Set(kinds)
        let found = context.graph.relationships(from: source).compactMap { relationship -> PartName? in
            guard wanted.contains(relationship.kind.rawValue), case .part(let part) = relationship.target else {
                return nil
            }
            return part
        }
        return Set(found).sorted()
    }

    /// What the values of one call to `read` may hold together.
    struct Ceiling<Value>: Sendable {
        let limit: Kept
        let cost: @Sendable (Value) -> Kept
    }

    /// Reads parts side by side (design 1.6 §1.2). A part that cannot be read gives the reason, not an error:
    /// only cancellation and broken invariants are thrown. With a `ceiling`, the first part by name that goes
    /// over it and every later one are `limitExceeded`, whatever the number of parts read at once.
    mutating func read<Value: Sendable>(
        _ parts: [PartName], prefix: Int64? = nil, ceiling: Ceiling<Value>? = nil,
        with scan: @escaping @Sendable (PartStream, ReadLimits) throws -> Scanned<Value>
    ) async throws -> [PartName: PartOutcome<Value>] {
        let ordered = Set(parts).sorted()
        let package = package
        let limits = context.limits
        var outcomes: [PartName: PartOutcome<Value>] = [:]
        var held = Kept()
        var isFull = false
        // in batches when there is a ceiling: what is over it is dropped before more is read
        let step = ceiling == nil ? max(ordered.count, 1) : max(limits.maxConcurrentPartReads, 1)
        for start in stride(from: 0, to: ordered.count, by: step) {
            let batch = Array(ordered[start..<min(start + step, ordered.count)])
            let wasFull = isFull
            let results = try await forEachPart(batch, width: limits.maxConcurrentPartReads) { part in
                if wasFull { return (PartOutcome<Value>.failed(.limitExceeded), Conformance?.none) }
                do {
                    let stream = try prefix.map { try package.prefix(part, upTo: $0) } ?? package.stream(part)
                    let scanned = try scan(stream, limits)
                    return (PartOutcome.read(scanned.value), scanned.conformance)
                } catch let error as PartReadError {
                    return (PartOutcome<Value>.failed(error.unavailableReason), Conformance?.none)
                }
            }
            for (part, result) in zip(batch, results) {
                var (outcome, conformance) = result
                if let ceiling {
                    if let value = outcome.value {
                        held.add(ceiling.cost(value))
                        isFull = isFull || held.exceeds(ceiling.limit)
                    }
                    if isFull { (outcome, conformance) = (.failed(.limitExceeded), nil) }
                }
                if let reason = outcome.failure { unreadable[part] = reason }
                note(conformance, of: part)
                outcomes[part] = outcome
            }
        }
        return outcomes
    }

    private mutating func note(_ conformance: Conformance?, of part: PartName) {
        if let conformance, let expected = context.format.conformance, conformance != expected {
            mixedParts.insert(part)
        }
    }
}
