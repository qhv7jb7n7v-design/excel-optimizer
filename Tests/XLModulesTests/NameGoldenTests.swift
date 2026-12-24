import Crypto
import Foundation
import Testing
import XLCore
import XLModules
import XLPackage

// T21 (design 4.2, section 14): the copies the whole catalog of 0.4 writes, against the reference scripts.
//
// What is checked elsewhere and not repeated here: every selection of NAME-001 and LINK-001 alone over their fixtures,
// with the estimate (`NAME001Tests`, `LINK001Tests`).

/// The copy `Tools` makes with the operations of 0.4: NAME-001 and LINK-001 first, then the deletions, then the sheets.
enum BookReference {
    struct Job: Encodable {
        let source: String
        /// Where the scripts leave the copy without the unused names and links, and the finished one.
        let named: String
        let finished: String
        /// `NameGroup` by name.
        let groups: [String]
        let links: Bool
        /// Of "PKG-003", "META-001".
        let deletions: [String]
    }

    struct Answer: Decodable {
        /// As the reference spells them: `Name` or `2!Name`.
        let names: [String]
        let links: [Int]
    }

    static let isAvailable = NamesReference.isAvailable

    static var tools: URL {
        Fixtures.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Tools")
    }

    /// The jobs for selections of `source`, the reference copies put next to one another in `folder`.
    static func job(_ source: URL, _ selection: Set<OpportunityID>, _ key: String, in folder: URL) -> Job {
        let modules = Set(selection.map(\.module.rawValue))
        return Job(
            source: source.path, named: folder.appending(path: "\(key).named").path,
            finished: folder.appending(path: "\(key).finished").path,
            groups: NameGroup.allCases.filter { selection.contains(NameOptimizer.opportunityID(of: $0)) }
                .map { "\($0)" },
            links: modules.contains("LINK-001"), deletions: ["PKG-003", "META-001"].filter(modules.contains))
    }

    static func answers(_ jobs: [Job]) throws -> [Answer]? {
        guard let output = run(apply, [], try JSONEncoder().encode(jobs)) else { return nil }
        return try JSONDecoder().decode([Answer].self, from: output)
    }

    /// The parts every selection has to give: those of the finished copy, and the sheets after the RANGE rules.
    static func parts(
        _ jobs: [Job], _ selections: [Set<OpportunityID>]
    ) async throws -> (answers: [Answer], parts: [[String: String]])? {
        guard let answers = try answers(jobs),
            let sheets = try RangeReference.sheets(
                zip(jobs, selections).enumerated().map { number, item in
                    RangeReference.Job(
                        key: "\(number)", path: item.0.named,
                        operations: item.1.map(\.rawValue).filter {
                            $0.hasPrefix("RANGE-") || $0 == "META-001.printerSettings"
                        }.sorted())
                })
        else { return nil }
        var parts: [[String: String]] = []
        for (number, job) in jobs.enumerated() {
            let finished = try await partDigests(URL(filePath: job.finished))
            parts.append(finished.merging(sheets["\(number)"] ?? [:]) { _, sheet in sheet })
        }
        return (answers, parts)
    }

    /// Runs a script of ours with `Tools` as its first argument.
    static func run(_ script: String, _ arguments: [String], _ input: Data = Data()) -> Data? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-B", "-W", "ignore", "-c", script, tools.path] + arguments
        let output = Pipe()
        let source = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = source
        guard (try? process.run()) != nil else { return nil }
        // the scripts read all of it before they write a byte
        try? source.fileHandleForWriting.write(contentsOf: input)
        try? source.fileHandleForWriting.close()
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data ?? Data() : nil
    }

    private static let apply = """
        import json, shutil, sys
        sys.path[:0] = [sys.argv[1], sys.argv[1] + "/fixtures"]
        import name001_measure as N, pkg_reference as P
        result = []
        for job in json.load(sys.stdin):
            plan = {"names": [], "links": []}
            if job["groups"] or job["links"]:
                plan = N.plan(job["source"], tuple(job["groups"]), job["links"])
            if plan["names"] or plan["links"]:
                with open(job["named"], "wb") as file:
                    file.write(N.apply(job["source"], plan))
            else:
                shutil.copyfile(job["source"], job["named"])
            if job["deletions"]:
                with open(job["finished"], "wb") as file:
                    file.write(P.apply(job["named"], P.plan(job["named"], ops=tuple(job["deletions"]))))
            else:
                shutil.copyfile(job["named"], job["finished"])
            label = [n["name"] if n["sheet"] is None else f"{n['sheet']}!{n['name']}" for n in plan["names"]]
            result.append({"names": sorted(label), "links": plan["links"]})
        json.dump(result, sys.stdout)
        """
}

private struct GoldenLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// SHA-256 of every part of a book, by `asciiLowercased` part name.
func partDigests(_ url: URL) async throws -> [String: String] {
    let gate = await preflight(url, limits: ReadLimits(), log: GoldenLog())
    let package = try #require(gate.package)
    var digests: [String: String] = [:]
    for part in try #require(gate.context).index.parts {
        let stream = try package.stream(part)
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
        }
        digests[part.asciiLowercased] = hash.finalize().map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
    return digests
}

/// What two maps of parts disagree about.
func differingParts(_ left: [String: String], _ right: [String: String]) -> [String] {
    Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }.sorted()
}

@Suite struct NameGoldenTests {
    /// A number in a text or in a heading of a table holds its link by caution only, and is not renumbered. When the
    /// links move, the same digits hold the link that has taken the number, and the one held before is free: the
    /// next run removes it, one link a run, until the digits hold none that could go. No formula refers to these links.
    private static let freedLater = ["LINK-001/neg_string_literal.xlsx": 1, "LINK-001/pos_structured_column.xlsx": 2]

    /// Every fixture of both cards through the whole catalog, with the groups its card ticks: L1, L2, the parts of the
    /// reference. Then the copy once more: nothing of that is left, and a second copy says the same.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func everyFixtureThroughTheWholeCatalog() async throws {
        try await inTemporaryFolder { folder in
            var written: [(label: String, copy: URL, expected: JSONValue)] = []
            var jobs: [BookReference.Job] = []
            var selections: [Set<OpportunityID>] = []
            var fixtures = 0
            for card in ["NAME-001", "LINK-001"] {
                for (file, expected) in try expectations(card).sorted(by: { $0.key < $1.key }) {
                    fixtures += 1
                    let label = "\(card)/\(file)"
                    let source = try await RangeSource(Fixtures.url(label), optimizers: ModuleCatalog.optimizers04)
                    let ticked = expected.object?["groups"]?.array?.compactMap(\.string)
                    let left = NameGroup.allCases.filter { ticked?.contains("\($0)") == false }
                        .map(NameOptimizer.opportunityID)
                    let selection = Set(source.opportunities.map(\.id)).subtracting(left)
                    guard !selection.isEmpty else {
                        #expect(source.gate.policy.writeBlockers.isEmpty == false, "\(label) offers nothing")
                        continue
                    }
                    let copy = folder.appending(path: "\(jobs.count)-\(file)")
                    let report = try await source.write(selection, to: copy)
                    #expect(report.l1.passed, "\(label)")
                    #expect(report.l2?.passed != false, "\(label)")
                    let book = try source.plan(selection).book
                    // whatever goes from the workbook is checked by L2
                    #expect(
                        report.l2 != nil || (book?.removedNames ?? []).isEmpty && (book?.removedLinks ?? []).isEmpty,
                        "\(label)")
                    jobs.append(BookReference.job(source.url, selection, "\(jobs.count)", in: folder))
                    selections.append(selection)
                    written.append((label, copy, expected))

                    var last = copy
                    for _ in 0..<(Self.freedLater[label] ?? 0) {
                        last = try #require(try await optimizeAgain(last, selection, label, freed: 1, in: folder))
                    }
                    try await optimizeAgain(last, selection, label, in: folder)
                }
            }
            #expect(fixtures == 74, "\(fixtures)")

            let reference = try #require(try await BookReference.parts(jobs, selections), "a reference script failed")
            for (number, item) in written.enumerated() {
                let differing = differingParts(try await partDigests(item.copy), reference.parts[number])
                #expect(differing == [], "\(item.label)")
                let names = item.expected.object?["removedNames"]?.array?.compactMap(\.string)
                let links = item.expected.object?["removedLinks"]?.array?.count
                #expect(reference.answers[number].names == names?.sorted(), "\(item.label)")
                #expect(reference.answers[number].links.count == links, "\(item.label)")
            }
            print("T21 golden: \(written.count) copies of \(fixtures) fixtures")
        }
    }
}

/// The same operations over the copy: they find nothing more but `freed` links, and a copy of the copy passes L1 and L2,
/// with the same parts when nothing was freed.
/// - Returns: the second copy; nil when nothing is offered.
@discardableResult
func optimizeAgain(
    _ copy: URL, _ selection: Set<OpportunityID>, _ label: String, freed: Int = 0, in folder: URL
) async throws -> URL? {
    let again = try await RangeSource(copy, optimizers: ModuleCatalog.optimizers04)
    let offered = selection.intersection(again.opportunities.map(\.id))
    #expect(offered.filter { $0.rawValue.hasPrefix("RANGE-") } == [], "\(label)")
    guard !offered.isEmpty else {
        #expect(freed == 0, "\(label)")
        return nil
    }
    let plan = try again.plan(offered)
    #expect(plan.book?.removedNames ?? [] == [], "\(label)")
    #expect(plan.book?.removedLinks.count ?? 0 == freed, "\(label)")
    let second = folder.appending(path: "again-\(copy.lastPathComponent)")
    let report = try await again.write(offered, to: second)
    #expect(report.l1.passed && report.l2?.passed != false, "\(label)")
    if freed == 0 {
        #expect(differingParts(try await partDigests(copy), try await partDigests(second)) == [], "\(label)")
    }
    return second
}
