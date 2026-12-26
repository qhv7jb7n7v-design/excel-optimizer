@testable import XLCore

/// The list with places and texts as a module would say them, but for the texts the test gives itself: for tests of
/// other rules. That a line which says something else is refused is the matter of `ContentL2LieTests`.
func withTrueLines(_ fixes: [ContentFix], in books: PairedBooks) async throws -> [ContentFix] {
    let lines = try await ContentL2.trueLines(fixes, in: books)
    return zip(fixes, lines).map { fix, line in
        ContentFix(
            id: fix.id, place: line.place, alsoAt: line.alsoAt, before: fix.before ?? line.before,
            after: fix.after ?? line.after, loss: fix.loss, input: fix.input, recalculates: fix.recalculates,
            mentions: fix.mentions, consequences: fix.consequences, values: fix.values, edits: fix.edits)
    }
}
