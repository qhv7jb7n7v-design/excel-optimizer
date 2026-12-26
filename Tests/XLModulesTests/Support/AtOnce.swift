/// Independent work on many small things, a few at once: every one keeps files open, and in a run of all tests each
/// wait of a plain loop stands in the queue behind the other tests. The results have no order.
func atOnce<Item: Sendable, Output: Sendable>(
    _ items: [Item], limit: Int = 6, _ body: @escaping @Sendable (Item) async throws -> Output
) async throws -> [Output] {
    try await withThrowingTaskGroup(of: Output.self) { group in
        var outputs: [Output] = []
        for (index, item) in items.enumerated() {
            if index >= limit, let output = try await group.next() { outputs.append(output) }
            group.addTask { try await body(item) }
        }
        for try await output in group { outputs.append(output) }
        return outputs
    }
}
