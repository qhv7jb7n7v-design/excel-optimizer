import Foundation
import Testing
import XLModules

@testable import XLCore

// T19 (design 3.2, section 6): the estimate shown before the dry run has answered, against what the dry run then says
// to the byte (Q-04). The rules of the sheets take `h1` (decision Р-9): the bytes they cut, at the compression their
// sheet has in the source.
//
// The corpora (never in the repository, absent in CI) are run by `python3 -I Tools/corpus.py accuracy`:
// XLOPT_ACCURACY_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_ACCURACY_OUT: a JSON Lines file, one row per book with offers: opportunity ids and numbers, never content.

private let environment = ProcessInfo.processInfo.environment

private struct NoLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// What the modules guess and what the dry run of everything offered measures. nil: nothing may be written.
private func estimates(
    _ url: URL
) async throws -> (guess: HeuristicEstimate, measured: SavingsEstimate, context: AnalysisContext)? {
    let gate = await preflight(url, limits: ReadLimits(), log: NoLog())
    guard let context = gate.context, let package = gate.package, gate.policy.writeScope != .none,
        gate.policy.writeBlockers.isEmpty
    else { return nil }
    var opportunities: [OptimizationOpportunity] = []
    for optimizer in ModuleCatalog.optimizers03 {
        opportunities += try await optimizer.propose(package, context: context).opportunities
    }
    guard !opportunities.isEmpty else { return nil }
    let dryRun = try DryRun(source: gate, planner: Planner(policy: gate.policy, opportunities: opportunities))
    let all = Set(opportunities.map(\.id))
    let guess = await dryRun.heuristic(selection: all)
    return (guess, try await dryRun.estimate(selection: all), context)
}

@Suite("Heuristics of the range operations", .serialized)
struct RangeHeuristicTests {
    /// Every offer has its figure before anything is compressed, and it is no larger than the sheets it cuts.
    @Test(arguments: ["RANGE-001", "RANGE-002", "RANGE-003"])
    func everyOfferHasItsFigure(_ card: String) async throws {
        var offers = 0
        for (fixture, expected) in try expectations(card) where expected["offered"]?.bool == true {
            let found = try await estimates(Fixtures.url("\(card)/\(fixture)"))
            guard let found, let figure = found.guess.perOpportunity[OpportunityID(rawValue: card)] else { continue }
            offers += 1
            let sheets = found.context.sheets.entries.compactMap(\.part)
                .compactMap { found.context.index.entry(for: $0)?.compressedSize }
                .reduce(Int64(0)) { $0 + Int64($1) }
            #expect(figure.bytes >= 0 && figure.bytes <= sheets, "\(card)/\(fixture): \(figure.bytes) of \(sheets)")
        }
        #expect(offers >= 2, "\(card)")
    }

    /// A tail long enough for compression to tell, in a sheet the source stores deflated, as Excel does: the guess is
    /// within a factor of two of the dry run, either way.
    @Test func aLongTail() async throws {
        let rows = (2...4000).map { row in
            "<row r=\"\(row)\">" + ["A", "B", "C", "D"].map { "<c r=\"\($0)\(row)\"/>" }.joined() + "</row>"
        }
        let sheet =
            "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
            + "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>" + rows.joined() + "</sheetData></worksheet>"
        let text = Array(sheet.utf8)
        // raw deflate, as method 8 of ZIP wants it
        let deflated = [UInt8](try (Data(text) as NSData).compressed(using: .zlib) as Data)
        // the builder of the tests computes the CRC of what it is given: take it from a header of the text itself
        let crc = zip([PackagePart("c", bytes: text)])[14..<18].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var parts = smallWorkbook(sheet: sheet)
        for index in parts.indices where parts[index].name == "xl/worksheets/sheet1.xml" {
            parts[index].data = deflated
            parts[index].method = 8
            parts[index].declaredSize = text.count
            parts[index].crc = crc
        }
        try await withFile(zip(parts), extension: "xlsx") { url in
            let found = try #require(try await estimates(url))
            let id = OpportunityID(rawValue: "RANGE-001")
            let guess = try #require(found.guess.perOpportunity[id]).bytes
            let measured = try #require(found.measured.savings.first { $0.id == id }).bytes
            print("aLongTail: guess \(guess), dry run \(measured), sheet \(deflated.count) of \(text.count)")
            #expect(guess > 0 && measured > 0)
            #expect(guess <= 2 * measured && measured <= 2 * guess, "\(guess) against \(measured)")
        }
    }

    @Test func everyBookOfTheList() async throws {
        guard let list = environment["XLOPT_ACCURACY_LIST"], let out = environment["XLOPT_ACCURACY_OUT"] else {
            return
        }
        let books = String(decoding: try Data(contentsOf: URL(filePath: list)), as: UTF8.self)
            .split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        FileManager.default.createFile(atPath: out, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(filePath: out))
        defer { try? handle.close() }
        for fields in books where fields.count == 3 {
            var row: [String: Any] = ["corpus": fields[0], "file": fields[2]]
            do {
                if let found = try await estimates(URL(filePath: fields[1])) {
                    let guesses = found.guess.perOpportunity.map { ($0.key.rawValue, $0.value.bytes) }
                    row["guess"] = Dictionary(uniqueKeysWithValues: guesses)
                    row["guessTotal"] = found.guess.bytes
                    let measured = found.measured.savings.map { ($0.id.rawValue, $0.bytes) }
                    row["measured"] = Dictionary(uniqueKeysWithValues: measured)
                    row["measuredTotal"] = found.measured.saved
                    row["sourceSize"] = found.measured.sourceSize
                }
            } catch {
                row["error"] = String("\(error)".prefix { $0 != "(" })
                Issue.record("\(fields[0])/\(fields[2]): \(row["error"] ?? "")")
            }
            try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            try handle.write(contentsOf: Data("\n".utf8))
        }
    }
}
