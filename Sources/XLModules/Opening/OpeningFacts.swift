/// What one part has against the rules. Counts and addresses, no text of the workbook.
struct OpeningFacts: Sendable, Equatable {
    private(set) var hits: [OpeningRule: OpeningHits] = [:]

    mutating func add(_ rule: OpeningRule, _ place: @autoclosure () -> String? = nil) {
        hits[rule, default: OpeningHits()].add(place())
    }

    mutating func merge(_ other: OpeningFacts) {
        hits.merge(other.hits) { $0 + $1 }
    }
}
