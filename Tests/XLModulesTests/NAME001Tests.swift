import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// A book with what NAME-001 and LINK-001 say about it, ready to be written with any selection.
struct NamesSource {
    static let links = OpportunityID(rawValue: "LINK-001")

    let url: URL
    let gate: PreflightResult
    let names: OptimizerOutput
    let links: OptimizerOutput

    init(_ url: URL, declined: Set<WriteConfirmation> = []) async throws {
        self.url = url
        gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let package = try #require(gate.package)
        let context = try #require(gate.context)
        names = try await NameOptimizer(declined: declined).propose(package, context: context)
        links = try await LinkOptimizer(declined: declined).propose(package, context: context)
    }

    var opportunities: [OptimizationOpportunity] { names.opportunities + links.opportunities }
    var offered: Set<OpportunityID> { Set(opportunities.map(\.id)) }
    var codes: [String] { (names.findings + links.findings).map(\.code.rawValue).sorted() }

    func planner() throws -> Planner { try Planner(policy: gate.policy, opportunities: opportunities) }

    /// The real path, L1 included. L2 (T14) does not know yet that names and numbers may change: what it says is only
    /// handed to `l2`.
    func write(
        _ selection: Set<OpportunityID>, to target: URL, l2: (L2Report?) -> Void = { _ in }
    ) async throws -> ExecutionReport {
        try await withoutActuallyEscaping(l2) { l2 in
            var hooks = Executor.Hooks()
            hooks.l2 = {
                l2($0)
                return nil
            }
            return try await Executor.execute(
                ExecutionRequest(
                    plan: try planner().plan(selection: selection), granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: url),
                source: gate, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
        }
    }
}

/// `Tools/name001_measure.py`: the copy it makes for the same selection, and its own check of ours.
enum NamesReference {
    struct Job: Encodable {
        let source: String
        let copy: String
        let groups: [String]
        let links: Bool
    }

    struct Answer: Decodable {
        /// As the reference spells them: `Name` or `2!Name`.
        let names: [String]
        let links: [Int]
        let renumber: [String: Int]
        /// Parts whose bytes differ from those the reference gives, and what its check found.
        let errors: [String]
    }

    static let isAvailable = run(["-c", "import zipfile"], input: nil) != nil

    static func answers(_ jobs: [Job]) throws -> [Answer]? {
        let tools = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Tools")
        guard let output = run(["-c", script, tools.path], input: try JSONEncoder().encode(jobs)) else { return nil }
        return try JSONDecoder().decode([Answer].self, from: output)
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
        // the script reads all of it before it writes a byte
        try? source.fileHandleForWriting.write(contentsOf: input ?? Data())
        try? source.fileHandleForWriting.close()
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data ?? Data() : nil
    }

    private static let script = """
        import json, sys
        sys.path.insert(0, sys.argv[1])
        import name001_measure as N, pkg_reference as P
        result = []
        for job in json.load(sys.stdin):
            groups = tuple(job["groups"])
            p = N.plan(job["source"], groups, job["links"])
            errors = []
            if p["names"] or p["links"]:
                with open(job["copy"] + ".reference", "wb") as file:
                    file.write(N.apply(job["source"], p))
                wanted, got = P.Package(job["copy"] + ".reference"), P.Package(job["copy"])
                if wanted.parts != got.parts:
                    errors.append("parts")
                errors += ["bytes:" + x for x in sorted(wanted.parts & got.parts) if wanted.read(x) != got.read(x)]
                errors += N.verify(job["source"], job["copy"], p, groups)
            label = [n["name"] if n["sheet"] is None else f"{n['sheet']}!{n['name']}" for n in p["names"]]
            result.append({"names": sorted(label), "links": p["links"], "errors": errors,
                           "renumber": {str(k): v for k, v in p["renumber"].items()}})
        json.dump(result, sys.stdout)
        """
}

/// Every selection of the operations offered for each fixture of a card, written with the real L1, then compared part
/// by part with the copy of the reference. The estimate must be the size of the file to the byte.
/// - Returns: how many copies were written.
func writeEverySelection(of card: String) async throws -> Int {
    try await inTemporaryFolder { folder in
        var jobs: [NamesReference.Job] = []
        var reports: [(label: String, book: BookOutcome, moves: [String: Int])] = []
        for (file, expected) in try expectations(card).sorted(by: { $0.key < $1.key }) {
            let source = try await NamesSource(Fixtures.url("\(card)/\(file)"))
            let ids = source.offered.sorted()
            guard !ids.isEmpty else {
                let removed = ["removedNames", "removedLinks"].map { expected.object?[$0]?.array?.count }
                #expect(removed == [0, 0], "\(file)")
                continue
            }
            let planner = try source.planner()
            let dryRun = try DryRun(source: source.gate, planner: planner)
            for bits in 1..<(1 << ids.count) {
                let selection = Set(ids.indices.filter { bits & 1 << $0 != 0 }.map { ids[$0] })
                let plan = try planner.plan(selection: selection)
                let label = "\(file) \(selection.map(\.rawValue).sorted())"
                let book = try #require(plan.book, "\(label)")
                let target = folder.appending(path: "\(jobs.count)-\(file)")
                let estimate = try await dryRun.estimate(selection: selection)
                let report = try await source.write(selection, to: target)
                #expect(report.l1.passed, "\(label)")
                #expect(report.resultSize == estimate.resultSize && report.savings == estimate.savings, "\(label)")
                #expect(report.resultSize == Int64(try Data(contentsOf: target).count), "\(label)")
                var moves: [String: Int] = [:]
                for change in plan.changes {
                    let numbers: LinkNumbers? =
                        switch change.action {
                        case .editFormulas(let edit): edit.numbers
                        case .editSheet(let edit): edit.numbers
                        default: nil
                        }
                    for move in numbers?.moves ?? [] { moves["\(move.old)"] = Int(move.new) }
                }
                reports.append((label, book, moves))
                jobs.append(
                    NamesReference.Job(
                        source: source.url.path, copy: target.path,
                        groups: NameGroup.allCases.filter { selection.contains(NameOptimizer.opportunityID(of: $0)) }
                            .map { "\($0)" },
                        links: selection.contains(NamesSource.links)))
            }
        }
        let answers = try #require(try NamesReference.answers(jobs), "the reference script failed")
        try #require(answers.count == reports.count)
        for (answer, report) in zip(answers, reports) {
            #expect(answer.errors == [], "\(report.label)")
            #expect(answer.names.count == report.book.removedNames.count, "\(report.label)")
            #expect(answer.links == report.book.removedLinks.map(Int.init), "\(report.label)")
            // a plan that moves numbers says so only where one stands
            #expect(report.moves.isEmpty || report.moves == answer.renumber, "\(report.label)")
        }
        return jobs.count
    }
}

/// A small workbook with one sheet.
struct NamesBook {
    var names = ""
    var links = 0
    var formula = ""
    var linkType = "application/vnd.openxmlformats-officedocument.spreadsheetml.externalLink+xml"
    var overrides = ""
    var inWorkbook = ""

    private static let schemas = "http://schemas.openxmlformats.org/"

    func open(declined: Set<WriteConfirmation> = []) async throws -> NamesSource {
        let office = Self.schemas + "officeDocument/2006/relationships"
        let main = Self.schemas + "spreadsheetml/2006/main"
        let types = "application/vnd.openxmlformats-"
        func relationship(_ id: String, _ type: String, _ target: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(office)/\(type)\" Target=\"\(target)\"/>"
        }
        func list(_ items: String) -> String {
            "<Relationships xmlns=\"\(Self.schemas)package/2006/relationships\">\(items)</Relationships>"
        }
        let numbers = Array(1...max(1, links)).prefix(links)
        let references = numbers.map { "<externalReference r:id=\"l\($0)\"/>" }.joined()
        let linkOverrides = numbers.map {
            "<Override PartName=\"/xl/externalLinks/externalLink\($0).xml\" ContentType=\"\(linkType)\"/>"
        }
        let parts =
            [
                PackagePart(
                    "[Content_Types].xml",
                    "<Types xmlns=\"\(Self.schemas)package/2006/content-types\">"
                        + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                        + "<Default Extension=\"rels\" ContentType=\"\(types)package.relationships+xml\"/>"
                        + "<Override PartName=\"/xl/workbook.xml\" "
                        + "ContentType=\"\(types)officedocument.spreadsheetml.sheet.main+xml\"/>"
                        + linkOverrides.joined() + overrides + "</Types>"),
                PackagePart("_rels/.rels", list(relationship("r1", "officeDocument", "xl/workbook.xml"))),
                PackagePart(
                    "xl/workbook.xml",
                    "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\">"
                        + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"s1\"/></sheets>"
                        + (links > 0 ? "<externalReferences>\(references)</externalReferences>" : "")
                        + (names.isEmpty ? "" : "<definedNames>\(names)</definedNames>") + inWorkbook + "</workbook>"),
                PackagePart(
                    "xl/_rels/workbook.xml.rels",
                    list(
                        relationship("s1", "worksheet", "worksheets/sheet1.xml")
                            + numbers.map {
                                relationship("l\($0)", "externalLink", "externalLinks/externalLink\($0).xml")
                            }.joined())),
                PackagePart(
                    "xl/worksheets/sheet1.xml",
                    "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\"><c r=\"A1\"><f>\(formula)</f></c></row>"
                        + "</sheetData></worksheet>"),
            ]
            + numbers.map {
                PackagePart(
                    "xl/externalLinks/externalLink\($0).xml",
                    "<externalLink xmlns=\"\(main)\"><externalBook/></externalLink>")
            }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        try Data(zip(parts)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await NamesSource(url, declined: declined)
    }

    static func name(_ name: String, _ body: String, _ attributes: String = "") -> String {
        "<definedName name=\"\(name)\"\(attributes)>\(body)</definedName>"
    }
}

@Suite struct NAME001Tests {
    @Test(.enabled(if: NamesReference.isAvailable, "python3 is not available"))
    func everyFixtureIsWrittenAsTheReferenceDoes() async throws {
        let copies = try await writeEverySelection(of: "NAME-001")
        #expect(copies == 38, "\(copies)")
        print("T11: \(copies) copies")
    }

    private static let four =
        NamesBook.name("Bad", "#REF!") + NamesBook.name("Far", "[1]D!A1") + NamesBook.name("Plain", "1")
        + NamesBook.name("Deep", "2", " hidden=\"1\"") + NamesBook.name("Live", "3")

    @Test func fourOperations() async throws {
        let source = try await NamesBook(names: Self.four, links: 1, formula: "Live").open()
        let found = source.names.opportunities
        #expect(
            found.map(\.id.rawValue) == [
                "NAME-001.broken", "NAME-001.external", "NAME-001.ordinary", "NAME-001.hidden",
            ])
        #expect(
            found.map(\.confirmations) == [
                [.definedNameRemoval], [.definedNameRemoval], [.definedNameRemoval, .plainNameRemoval],
                [.definedNameRemoval, .plainNameRemoval],
            ])
        #expect(
            found.allSatisfy {
                $0.risk == .medium && $0.benefit == .tidy && !$0.selectedByDefault
                    && ($0.heuristic?.bytes ?? 0) > 0
            })
        #expect(NameOptimizer.groupsTickedByDefault == [.broken, .external])
        #expect(source.names.findings == [])
    }

    @Test func refusedConfirmations() async throws {
        let book = NamesBook(names: Self.four, links: 1, formula: "Live")
        #expect(
            try await book.open(declined: [.plainNameRemoval]).names.opportunities.map(\.id.rawValue)
                == ["NAME-001.broken", "NAME-001.external"])
        #expect(try await book.open(declined: [.definedNameRemoval]).names.opportunities == [])
    }

    /// Any name may be called then, and only a broken one gives the same without it.
    @Test func aComputedIndirectLeavesOnlyBrokenNames() async throws {
        let source = try await NamesBook(names: Self.four, links: 1, formula: "INDIRECT(B1)").open()
        #expect(source.names.opportunities.map(\.id.rawValue) == ["NAME-001.broken"])
        #expect(source.names.findings.map(\.code.rawValue) == ["NAME-001.indirect"])
    }

    /// Its only name is needed by a name that stays: nothing to remove, and no error.
    @Test func aGroupThatIsHeld() async throws {
        let names = NamesBook.name("Bad", "#REF!") + NamesBook.name("Plain", "Bad+1")
        let source = try await NamesBook(names: names).open()
        let broken = NameOptimizer.opportunityID(of: .broken)
        let planner = try source.planner()
        let plan = try planner.plan(selection: [broken])
        #expect(plan.changes.isEmpty)
        #expect(plan.book?.groups == [NameGroupOutcome(group: .broken, removed: 0, held: 1)])
        let all = try planner.plan(selection: source.offered)
        #expect(all.book?.removedNames == [0, 1])
        let estimate = try await DryRun(source: source.gate, planner: planner).estimate(selection: [broken])
        #expect(estimate.resultSize == estimate.sourceSize)
    }

    @Test func nothingToOffer() async throws {
        let used = try await NamesBook(names: NamesBook.name("Live", "3"), formula: "Live").open()
        #expect(used.offered.isEmpty && used.codes == ["NAME-001.nothingUnused"])
        #expect(used.names.findings.first?.message.arguments == [.integer(1)])
        let none = try await NamesBook(formula: "1").open()
        #expect(none.offered.isEmpty && none.codes == [])

        let shared = try await NamesSource(Fixtures.url("NAME-001/neg_shared_history.xlsx"))
        #expect(shared.offered.isEmpty && shared.codes.contains("NAME-001.sharedWorkbookHistory"))
        let many = (0...NameUse.limit).map { NamesBook.name("n\($0)", "1") }.joined()
        let limit = try await NamesBook(names: many, formula: "1").open()
        #expect(limit.offered.isEmpty && limit.codes == ["NAME-001.tooManyNames"])
        #expect(limit.names.findings.first?.message.arguments == [.integer(Int64(NameUse.limit))])
    }

    /// Broken links stop both operations: the numbers in the names mean nothing then.
    @Test func bothSayWhy() async throws {
        let extra = "<externalReferences><externalReference r:id=\"no\"/></externalReferences>"
        let source = try await NamesBook(names: Self.four, links: 1, formula: "Live", inWorkbook: extra).open()
        #expect(source.offered.isEmpty)
        #expect(source.codes == ["LINK-001.linkListBroken", "NAME-001.linkListBroken"])
        let linksOnly = try await NamesBook(links: 1, formula: "1", inWorkbook: extra).open()
        #expect(linksOnly.codes == ["LINK-001.linkListBroken"])
    }

    @Test func warningsOfTheCard() async throws {
        let macros = try await NamesSource(Fixtures.url("NAME-001/neg_macro_name.xlsm"))
        #expect(macros.codes.contains("NAME-001.vba"))
        let query = try await NamesSource(Fixtures.url("NAME-001/neg_power_query_list.xlsx"))
        #expect(query.codes.contains("NAME-001.powerQuery"))
    }
}
