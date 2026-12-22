import Crypto
import Foundation
import Testing
import XLModules

// T31 (design 3.2, section 8.1): the sheets the write gives, against the references applied one after another.
//
// What is checked elsewhere and not repeated here:
// - every RANGE fixture through the write with all operations, L1, L2, nothing left: `RangeCorpusTests.fixtures`;
// - the bytes of one operation over its own fixtures: `RANGE001WriteTests`, `RANGE002WriteTests` (alone and with
//   RANGE-001), `RANGE003WriteTests`.
// Left to here: every fixture that offers anything but the rule of its own folder alone - several operations at once,
// or the rule of another card - against what the reference scripts do to the same sheets.

private struct HushedLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// The reference scripts of `Tools`, and a book for the combinations made with the builders of `Tools/fixtures`.
enum RangeReference {
    /// One workbook with the operations to apply to it: "META-001.printerSettings", "RANGE-001", …
    struct Job: Encodable {
        let key: String
        let path: String
        let operations: [String]
    }

    static let isAvailable = run(["-c", "import zipfile"], input: nil) != nil

    /// By job key, then by part name (`asciiLowercased`): SHA-256 of every worksheet. nil: a script failed.
    static func sheets(_ jobs: [Job]) throws -> [String: [String: String]]? {
        guard let output = run(["-c", apply, tools.path], input: try JSONEncoder().encode(jobs)) else { return nil }
        let found = try JSONDecoder().decode([String: [String: String]].self, from: output)
        return found.mapValues { sheets in
            Dictionary(uniqueKeysWithValues: sheets.map { (PartName(rawValue: "/" + $0).asciiLowercased, $1) })
        }
    }

    /// Writes the book where all four operations meet on a sheet.
    static func makeCombinedBook(at url: URL) -> Bool { run(["-c", build, tools.path, url.path], input: nil) != nil }

    private static var tools: URL {
        Fixtures.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Tools")
    }

    private static func run(_ arguments: [String], input: Data?) -> Data? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-B"] + arguments
        let output = Pipe()
        let source = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = source
        guard (try? process.run()) != nil else { return nil }
        try? source.fileHandleForWriting.write(contentsOf: input ?? Data())
        try? source.fileHandleForWriting.close()
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data ?? Data() : nil
    }

    /// RANGE-001 and -002 in one pass over the source sheet, RANGE-003 on what they give, then `pageSetup/@r:id`.
    private static let apply = """
        import hashlib, json, sys
        sys.path.insert(0, sys.argv[1])
        sys.path.insert(0, sys.argv[1] + "/fixtures")
        import pkg_reference as P, range001_measure as R, range002_measure as S, range003_measure as C
        result = {}
        for job in json.load(sys.stdin):
            path, ops = job["path"], job["operations"]
            pkg = P.Package(path)
            names = C.sheet_parts(pkg)
            scans, reads = {}, {}
            if any(op.startswith(("RANGE-001", "RANGE-002")) for op in ops):
                scans = {name: R.scan_sheet(pkg, name) for name in names}
                reads = R.protected_by_formulas(pkg, R.workbook_flags(pkg), scans) or {}
                styles = R.styles_of(pkg)
            cut = {}
            if "META-001.printerSettings" in ops:
                cut = P.plan(path, ops=("META-001",))["edits"]["pageSetup"]
            sheets = {}
            for name in names:
                data = pkg.read(name)
                if scans:
                    extra = reads.get(name, ())
                    blank = not scans[name]["maxR"]
                    cells = ("RANGE-001.noData" if blank else "RANGE-001") in ops
                    if "RANGE-002" in ops:
                        found = S.decide(pkg, name, styles, scans[name], extra, cells, blank)["_decision"]
                    else:
                        found = R.decide_sheet(pkg, name, styles, scans[name], True, extra, cells_too=cells, no_data=blank)
                    data = R.trimmed_sheet(pkg, name, found, scans[name])
                if "RANGE-003" in ops:
                    sheet = C.Sheet(data, C.dxfs_of(pkg))
                    if sheet.rules:
                        C.decide(sheet, C.pivot_priorities(pkg, name))
                        if not all(rule.alive and not rule.changed for rule in sheet.rules):
                            data = C.edited_sheet(sheet)
                if name in cut:
                    data = P.cut_page_setup_rid(data, set(cut[name]))
                sheets[name] = hashlib.sha256(data).hexdigest()
            result[job["key"]] = sheets
        json.dump(result, sys.stdout)
        """

    /// Two sheets with a tail of cells, styled rows and columns past the data, copies of a rule and printer settings.
    private static let build = """
        import os, sys
        sys.path.insert(0, sys.argv[1] + "/fixtures")
        import make_range001_fixtures as F
        import make_range003_fixtures as G
        cell, row, rule, cf = F.cell, F.row, G.rule, G.cf
        styled = lambda r, s, *cells: row(r, list(cells), f' s="{s}" customFormat="1"')
        printer = lambda n: [("rId1", F.NSR_T + "/printerSettings", f"../printerSettings/printerSettings{n}.bin")]
        rules = (cf("B1:B5", rule(1, "B1&gt;2")) + cf("C1:C5", rule(2, "C1&gt;2"))
                 + cf("A1:A5", rule(3, "A1&gt;2", dxf=1)) + cf("A1:A5", rule(4, "A1&gt;2", dxf=1)))
        setup = '<pageSetup paperSize="9" r:id="rId1"/>'
        validation = '<dataValidations count="1"><dataValidation type="whole" sqref="B12"/></dataValidations>'
        first = F.sheet_xml(
            F.DATA_3x5 + [row(6, [cell("A6", s=1), cell("D6", s=2), cell("E6", s=3)]),
                          styled(7, 2, cell("A7", s=2), cell("B7", s=1)), styled(8, 1), row(9, [cell("A9", s=2)]),
                          styled(10, 3), styled(12, 2)],
            dimension="A1:E12", cols=[(6, 8, 1), (10, 10, 3)], after=rules + validation + setup)
        second = F.sheet_xml(
            F.DATA_3x5 + [styled(6, 1, cell("A6", s=1)), row(20, [cell("C20", s=2)])],
            dimension="A1:C20", cols=[(4, 4, 2)],
            after=cf("A1:A5", rule(1, "A1=1")) + cf("B1:B5", rule(2, "B1=1")) + setup)
        kind = F.CT + "printerSettings"
        parts = F.book([first, second], sheet_rels={0: printer(1), 1: printer(2)},
                       extra_parts={f"xl/printerSettings/printerSettings{n}.bin": (kind, "settings" * 40)
                                    for n in (1, 2)})
        parts["xl/styles.xml"] = parts["xl/styles.xml"].replace("</styleSheet>", G.DXFS + "</styleSheet>")
        F.write(os.path.dirname(sys.argv[2]), os.path.basename(sys.argv[2]), parts)
        """
}

/// A book with its offers, ready to be written with any selection of them.
struct RangeSource {
    let url: URL
    let gate: PreflightResult
    let opportunities: [OptimizationOpportunity]

    var offered: [String] { opportunities.map(\.id.rawValue) }

    init(_ url: URL, optimizers: [any Optimizer] = ModuleCatalog.optimizers03) async throws {
        self.url = url
        gate = await preflight(url, limits: ReadLimits(), log: HushedLog())
        var found: [OptimizationOpportunity] = []
        if let package = gate.package, let context = gate.context, gate.policy.writeScope != .none {
            for optimizer in optimizers {
                found += try await optimizer.propose(package, context: context).opportunities
            }
        }
        opportunities = found
    }

    func plan(_ selection: Set<OpportunityID>) throws -> ExecutionPlan {
        try Planner(policy: gate.policy, opportunities: opportunities).plan(selection: selection)
    }

    func write(_ selection: Set<OpportunityID>, to target: URL) async throws -> ExecutionReport {
        try await Executor.execute(
            ExecutionRequest(
                plan: try plan(selection), granted: Set(WriteConfirmation.allCases),
                destination: .sibling(target, overwrite: false), source: url),
            source: gate, progress: NoExecutionProgress())
    }
}

/// SHA-256 of every worksheet of a book, by `asciiLowercased` part name.
func sheetDigests(_ url: URL) async throws -> [String: String] {
    let gate = await preflight(url, limits: ReadLimits(), log: HushedLog())
    let package = try #require(gate.package)
    var digests: [String: String] = [:]
    for entry in try #require(gate.context).sheets.entries {
        guard let part = entry.part else { continue }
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

func inTemporaryFolder<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-t31-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await body(folder)
}

@Suite struct RangeGoldenTests {
    @Test(.enabled(if: RangeReference.isAvailable, "python3 is not available"))
    func severalOperationsAtOnce() async throws {
        try await inTemporaryFolder { folder in
            var jobs: [RangeReference.Job] = []
            var written: [String: [String: String]] = [:]
            for card in ["RANGE-001", "RANGE-002", "RANGE-003"] {
                for fixture in try expectations(card).keys.sorted() {
                    let source = try await RangeSource(Fixtures.url("\(card)/\(fixture)"))
                    let offered = source.offered.filter { $0.hasPrefix("RANGE-") }
                    guard !offered.isEmpty, offered != [card] else { continue }
                    let key = "\(card)/\(fixture)"
                    let target = folder.appending(path: "\(card)-\(fixture)")
                    let report = try await source.write(Set(offered.map(OpportunityID.init(rawValue:))), to: target)
                    #expect(report.l1.passed && report.l2?.passed == true, "\(key)")
                    written[key] = try await sheetDigests(target)
                    jobs.append(RangeReference.Job(key: key, path: source.url.path, operations: offered))
                }
            }
            let reference = try #require(try RangeReference.sheets(jobs), "a reference script failed")
            for job in jobs {
                #expect(written[job.key] == reference[job.key], "\(job.key) \(job.operations)")
            }
            // few fixtures are built for one card and hold something for another
            #expect(jobs.count >= 2, "\(jobs.count)")
            print("T31 golden: \(jobs.map { "\($0.key) \($0.operations)" })")
        }
    }
}
