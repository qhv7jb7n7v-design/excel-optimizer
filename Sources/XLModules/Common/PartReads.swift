/// Runs `body` for every item, at most `width` at a time, and returns the results in the order of `items`,
/// whatever the order of completion (design 1.6 §1.2). A width below one counts as one.
///
/// No task starts once the caller is cancelled, and a cancelled run gives no partial result. The first
/// error cancels the rest; which of several errors comes out depends on timing, so a body turns what it
/// expects (`PartReadError`) into a value and throws only `CancellationError` and broken invariants.
func forEachPart<Item: Sendable, Output: Sendable>(
    _ items: [Item], width: Int, _ body: @escaping @Sendable (Item) async throws -> Output
) async throws -> [Output] {
    try Task.checkCancellation()
    return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
        var results = [Output?](repeating: nil, count: items.count)
        var next = 0
        func startNext() throws {
            guard next < items.count else { return }
            let index = next
            let item = items[index]
            next += 1
            let added = group.addTaskUnlessCancelled {
                try Task.checkCancellation()
                return (index, try await body(item))
            }
            if !added { throw CancellationError() }
        }
        for _ in 0..<max(width, 1) { try startNext() }
        while let (index, output) = try await group.next() {
            results[index] = output
            try startNext()
        }
        try Task.checkCancellation()
        return results.compactMap { $0 }
    }
}
