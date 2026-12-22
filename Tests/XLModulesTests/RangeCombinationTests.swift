import Foundation
import Testing
import XLModules

// T31 (design 3.2, sections 4 and 8.1): META-001.printerSettings, RANGE-001, -002 and -003, each selected or not, on
// sheets where all four meet. The book and the expected bytes come from `RangeReference` (RangeGoldenTests.swift).

private let operations = ["META-001.printerSettings", "RANGE-001", "RANGE-002", "RANGE-003"]

/// The sixteen selections; bit i of the number is `operations[i]`.
private let selections: [[String]] = (0..<16).map { mask in
    operations.indices.filter { mask & (1 << $0) != 0 }.map { operations[$0] }
}

private func permutations<Element>(_ elements: [Element]) -> [[Element]] {
    guard elements.count > 1 else { return [elements] }
    return elements.indices.flatMap { index in
        var rest = elements
        let first = rest.remove(at: index)
        return permutations(rest).map { [first] + $0 }
    }
}

private func ids(_ names: [String]) -> Set<OpportunityID> { Set(names.map(OpportunityID.init(rawValue:))) }

private func withCombinedBook(_ body: (URL, URL) async throws -> Void) async throws {
    try await inTemporaryFolder { folder in
        let book = folder.appending(path: "combined.xlsx")
        try #require(RangeReference.makeCombinedBook(at: book), "the book was not built")
        try await body(book, folder)
    }
}

@Suite struct RangeCombinationTests {
    @Test(.enabled(if: RangeReference.isAvailable, "python3 is not available"))
    func sixteenSelections() async throws {
        try await withCombinedBook { book, folder in
            let source = try await RangeSource(book)
            try #require(Set(operations).isSubset(of: source.offered), "\(source.offered)")
            let before = try await sheetDigests(book)
            let reference = try #require(
                try RangeReference.sheets(
                    selections.enumerated().map {
                        RangeReference.Job(key: "\($0.offset)", path: book.path, operations: $0.element)
                    }), "a reference script failed")
            #expect(reference["0"] == before)
            // each operation changes the sheets, or the sixteen would prove little
            #expect(Set(reference.values.map { $0.sorted { $0.key < $1.key }.map(\.value) }).count == 16)

            let planner = try Planner(policy: source.gate.policy, opportunities: source.opportunities)
            let dryRun = try DryRun(source: source.gate, planner: planner)
            for (number, names) in selections.enumerated() where !names.isEmpty {
                let target = folder.appending(path: "\(number).xlsx")
                let report = try await source.write(ids(names), to: target)
                #expect(report.l1.passed, "\(names)")
                // a selection of META-001 alone changes no sheet by rule
                #expect(report.l2?.passed ?? (names == [operations[0]]), "\(names)")
                #expect(try await sheetDigests(target) == reference["\(number)"], "\(names)")

                let estimate = try await dryRun.estimate(selection: ids(names))
                #expect(estimate.resultSize == report.resultSize, "\(names)")
                #expect(Int64(try Data(contentsOf: target).count) == report.resultSize, "\(names)")
                #expect(estimate.parts == report.parts, "\(names)")
                #expect(estimate.savings == report.savings && estimate.overhead == report.overhead, "\(names)")

                let again = try await RangeSource(target)
                #expect(again.offered.filter(names.contains) == [], "\(names): \(again.offered)")
            }
        }
    }

    /// The order the catalog holds the optimizers in decides the order of the offers only.
    @Test(.enabled(if: RangeReference.isAvailable, "python3 is not available"))
    func theOrderOfTheCatalogChangesNothing() async throws {
        try await withCombinedBook { book, folder in
            let catalog = ModuleCatalog.optimizers03
            let ranges = catalog.indices.filter { catalog[$0].id.rawValue.hasPrefix("RANGE-") }
            let others = catalog.indices.filter { !ranges.contains($0) }
            // every order of the three rules of the sheets, among themselves first and after the others reversed
            let orders =
                permutations(ranges).flatMap { [$0 + others, others.reversed() + $0] } + [catalog.indices.reversed()]
            let first = try await RangeSource(book)
            let all = Set(first.opportunities.map(\.id))
            let expected = try first.plan(all)
            let target = folder.appending(path: "first.xlsx")
            _ = try await first.write(all, to: target)
            let bytes = try Data(contentsOf: target)
            for (number, order) in orders.enumerated() {
                let source = try await RangeSource(book, optimizers: order.map { catalog[$0] })
                #expect(try source.plan(all) == expected, "\(order)")
                // the offers in the reverse order give the plan too
                let reversed = try Planner(policy: source.gate.policy, opportunities: source.opportunities.reversed())
                #expect(try reversed.plan(selection: all) == expected, "\(order)")
                guard number.isMultiple(of: 4) else { continue }
                let copy = folder.appending(path: "order-\(number).xlsx")
                _ = try await source.write(all, to: copy)
                #expect(try Data(contentsOf: copy) == bytes, "\(order)")
            }
        }
    }
}
