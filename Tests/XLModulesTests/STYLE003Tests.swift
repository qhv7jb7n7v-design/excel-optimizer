import Foundation
import Testing
import XLPackage
import XLReport

@testable import XLCore
@testable import XLModules

// STYLE-003 by the whole path (design 5.2, sections 4 and 15): the module, the Planner, the write, L1 and L2, and the
// reference's own check of the copy. What L2 refuses is in `L2StyleTests`.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let operation = NamedStyleOptimizer.opportunityID
private let part = PartName(rawValue: "/xl/styles.xml")

private func propose(
    _ url: URL, declined: Set<WriteConfirmation> = [], limits: ReadLimits = ReadLimits()
) async throws -> OptimizerOutput {
    let gate = await preflight(url, limits: limits, log: SilentLog())
    return try await NamedStyleOptimizer(declined: declined)
        .propose(try #require(gate.package), context: try #require(gate.context))
}

private func fixture(_ name: String) -> URL { Fixtures.url("STYLE-003/\(name)") }

/// `Normal`, then a style of its own sample for every name.
private func book(_ names: [String], head: String = "", extra: [PackagePart] = []) -> [UInt8] {
    let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    var parts = smallWorkbook(sheet: "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>")
        .filter { $0.name != "xl/_rels/workbook.xml.rels" }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
    let styles = names.enumerated().map { "<cellStyle name=\"\($1)\" xfId=\"\($0 + 1)\"/>" }.joined()
    parts.append(
        PackagePart(
            "xl/styles.xml",
            head + "<styleSheet xmlns=\"\(main)\"><cellStyleXfs>" + String(repeating: "<xf/>", count: names.count + 1)
                + "</cellStyleXfs><cellXfs><xf xfId=\"0\"/></cellXfs><cellStyles>"
                + "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>\(styles)</cellStyles></styleSheet>"))
    let types = extra.filter { $0.name.hasSuffix(".bin") }
        .map { "<Override PartName=\"/\($0.name)\" ContentType=\"application/octet-stream\"/>" }.joined()
    parts = parts.map { part in
        guard part.name == "[Content_Types].xml" else { return part }
        let text = String(decoding: part.data, as: UTF8.self)
        return PackagePart(part.name, text.replacing("</Types>", with: types + "</Types>"))
    }
    return zip(parts + extra)
}

/// What `verify_named` of `Tools/fixtures/style_reference.py` finds wrong with each copy, and the names that are gone.
private enum StyleReference {
    struct Answer: Decodable {
        let problems: [String]
        let gone: [String]
    }

    static func answers(_ pairs: [[String]]) throws -> [Answer]? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        let folder = BookReference.tools.appending(path: "fixtures").path
        process.arguments = ["python3", "-I", "-B", "-c", script, folder]
        let source = Pipe()
        let output = Pipe()
        process.standardInput = source
        process.standardOutput = output
        try process.run()
        try source.fileHandleForWriting.write(contentsOf: try JSONEncoder().encode(pairs))
        try source.fileHandleForWriting.close()
        let data = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let data else { return nil }
        return try JSONDecoder().decode([Answer].self, from: data)
    }

    private static let script = """
        import json, sys
        sys.path.insert(0, sys.argv[1])
        import style_reference as R
        names = lambda parts: [s.get("name") for s in R.sheet_styles(parts)[1]["cellStyles"]]
        result = []
        for pair in json.load(sys.stdin):
            old, new = map(R.load, pair)
            left = names(new)
            result.append({"problems": R.verify_named(old, new), "gone": [n for n in names(old) if n not in left]})
        json.dump(result, sys.stdout)
        """
}

@Suite struct STYLE003Tests {
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func everyFixtureIsWritten() async throws {
        try await inTemporaryFolder { folder in
            var pairs: [[String]] = []
            var wanted: [(file: String, removed: [String])] = []
            for (file, expected) in try expectations("STYLE-003").sorted(by: { $0.key < $1.key }) {
                let removed = expected.object?["removed"]?.array?.compactMap(\.string) ?? []
                let source = try await RangeSource(fixture(file), optimizers: [NamedStyleOptimizer()])
                guard !removed.isEmpty else {
                    #expect(source.offered.isEmpty, "\(file)")
                    continue
                }
                let found = try #require(source.opportunities.first, "\(file)")
                let holdsMacros = file.hasSuffix(".xlsm")
                #expect(found.id == operation && found.benefit == .size, "\(file)")
                #expect(found.risk == (holdsMacros ? .medium : .low), "\(file)")
                #expect(found.confirmations == (holdsMacros ? [.macrosMayUseStyleNames] : []), "\(file)")
                #expect(found.selectedByDefault == !holdsMacros, "\(file)")

                let copy = folder.appending(path: file)
                let report = try await source.write([operation], to: copy)
                #expect(report.l1.passed && report.l2?.passed == true, "\(file)")
                #expect(report.savings.map(\.id) == [operation], "\(file)")
                #expect(
                    differingParts(try await partDigests(source.url), try await partDigests(copy)) == [
                        "/xl/styles.xml"
                    ],
                    "\(file)")
                #expect(try await propose(copy).opportunities.isEmpty, "\(file): a second run finds more")
                pairs.append([source.url.path, copy.path])
                wanted.append((file, removed))
            }
            #expect(pairs.count == 28, "\(pairs.count)")
            let answers = try #require(try StyleReference.answers(pairs), "the reference failed")
            #expect(answers.count == wanted.count)
            for (answer, want) in Swift.zip(answers, wanted) {
                #expect(answer.problems == [], "\(want.file)")
                #expect(answer.gone.sorted() == want.removed.sorted(), "\(want.file)")
            }
        }
    }

    /// The order of the modules is that of the offers only.
    @Test func theOrderOfTheModulesChangesNoByte() async throws {
        let selection: Set<OpportunityID> = [operation, OpportunityID(rawValue: "PKG-001")]
        try await inTemporaryFolder { folder in
            var copies: [Data] = []
            for (number, catalog) in [ModuleCatalog.optimizers05, ModuleCatalog.optimizers05.reversed()].enumerated() {
                let source = try await RangeSource(fixture("pos_renumber.xlsx"), optimizers: catalog)
                #expect(selection.isSubset(of: Set(source.opportunities.map(\.id))))
                let copy = folder.appending(path: "\(number).xlsx")
                #expect(try await source.write(selection, to: copy).l2?.passed == true)
                copies.append(try Data(contentsOf: copy))
            }
            #expect(copies[0] == copies[1])
        }
    }

    // MARK: macros

    @Test func withoutTheWordNothingIsWritten() async throws {
        let source = try await RangeSource(fixture("pos_macro_book.xlsm"), optimizers: [NamedStyleOptimizer()])
        let plan = try source.plan([operation])
        #expect(plan.requiredConfirmations == [.macrosMayUseStyleNames])
        try await inTemporaryFolder { folder in
            let copy = folder.appending(path: "copy.xlsm")
            await #expect(throws: ExecutionError.self) {
                try await Executor.execute(
                    ExecutionRequest(
                        plan: plan, granted: [], destination: .sibling(copy, overwrite: false), source: source.url),
                    source: source.gate, progress: NoExecutionProgress())
            }
            #expect(!FileManager.default.fileExists(atPath: copy.path))
        }
    }

    @Test func aRefusedWordLeavesAFinding() async throws {
        let output = try await propose(fixture("pos_macro_book.xlsm"), declined: [.macrosMayUseStyleNames])
        #expect(output.opportunities.isEmpty && output.examples.isEmpty)
        let finding = try #require(output.findings.first)
        #expect(output.findings.count == 1 && finding.code.rawValue == "STYLE-003.unusedNamedStyles")
        #expect(finding.message.arguments == [.integer(2), .integer(3)])
        // without macros the word is not asked for, and there is nothing to refuse
        let plain = try await propose(fixture("pos_basic.xlsx"), declined: [.macrosMayUseStyleNames])
        #expect(plain.opportunities.map(\.id) == [operation] && plain.findings.isEmpty)
    }

    // MARK: what is said

    @Test(arguments: [
        ("neg_all_names_unused.xlsx", "unexpectedMarkup", Severity.warning),
        ("neg_normal_unknown.xlsx", "unexpectedMarkup", .warning),
        ("neg_styles_related_twice.xlsx", "unexpectedMarkup", .warning),
        ("neg_invalid_reference.xlsx", "invalidReference", .warning),
        ("neg_no_style_lists.xlsx", "noStyleSheet", .info),
    ])
    func aRefusalIsAFinding(_ file: String, _ code: String, _ severity: Severity) async throws {
        let output = try await propose(fixture(file))
        #expect(output.opportunities.isEmpty)
        #expect(output.findings.map(\.code.rawValue) == ["STYLE-003.\(code)"])
        #expect(output.findings.map(\.severity) == [severity])
    }

    /// The module and the cutter take a book that L2 cannot judge: its refusal is known before the write.
    @Test func whatL2WouldRefuseIsAFinding() async throws {
        let head = "<!-- " + String(repeating: "long ", count: 20_000) + "-->"
        let output = try await withFile(book(["Foo"], head: head), extension: "xlsx") { try await propose($0) }
        #expect(output.opportunities.isEmpty)
        #expect(output.findings.map(\.code.rawValue) == ["STYLE-003.unexpectedMarkup"])
    }

    /// `APPLY.STYLE` on a macro sheet calls a style by its name, and the extension says nothing of such a sheet.
    @Test func aMacroSheetAsksForTheWord() async throws {
        let sheet = PackagePart("xl/macrosheets/sheet1.xml", "<macrosheet/>")
        let output = try await withFile(book(["Foo"], extra: [sheet]), extension: "xlsx") { try await propose($0) }
        #expect(output.opportunities.map(\.risk) == [.medium])
        #expect(output.opportunities.first?.confirmations == [.macrosMayUseStyleNames])
    }

    /// The user hears whether the macros were searched for the names.
    @Test(arguments: [
        ("pos_macro_says_name.xlsm", "vba", Severity.info), ("pos_macro_unreadable.xlsm", "vbaUnreadable", .warning),
    ])
    func whatTheSearchOfTheMacrosGave(_ file: String, _ code: String, _ severity: Severity) async throws {
        let output = try await propose(fixture(file))
        #expect(output.opportunities.map(\.id) == [operation])
        #expect(output.findings.map(\.code.rawValue) == ["STYLE-003.\(code)"])
        #expect(output.findings.map(\.severity) == [severity])
        for language in [ReportLanguage.ru, .en] {
            let localizer = Localizer(language: language)
            for module in ["STYLE-002", "STYLE-003"] {
                #expect(localizer.hasText(for: "finding.\(module).\(code)"))
            }
        }
    }

    /// An object of another program is a compound file too, and it has no macros to read.
    @Test func whichPartsAreMacros() async throws {
        let compound: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0, 0]
        let sheet = "<macrosheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
        let cases: [(PackagePart, [String])] = [
            (PackagePart("xl/embeddings/oleObject1.bin", bytes: compound), []),
            (PackagePart("xl/vbaProject.bin", bytes: compound), ["STYLE-003.vbaUnreadable"]),
            (PackagePart("xl/macrosheets/sheet1.xml", sheet + "<f>1</f></macrosheet>"), ["STYLE-003.vba"]),
            (PackagePart("xl/macrosheets/sheet1.xml", sheet + "<f>1</macrosheet>"), ["STYLE-003.vbaUnreadable"]),
        ]
        for (part, codes) in cases {
            let output = try await withFile(book(["Foo"], extra: [part]), extension: "xlsx") { try await propose($0) }
            #expect(output.opportunities.count == 1, "\(part.name)")
            #expect(output.findings.map(\.code.rawValue) == codes, "\(part.name)")
        }
    }

    /// Bytes of the marks of the byte order in no order are no markup: such a part does not stand in the way of a copy.
    /// Behind a whole mark, or with nothing to be seen yet, a part is still taken for markup, and the style stays.
    @Test func aPartThatOnlySeemsToBeginAsMarkup() async throws {
        let far = [UInt8](repeating: 0xFF, count: 5_000)
        let binary: [[UInt8]] = [
            [0xFF, 0xFF, 0xFF, 0xFF], [0xFE], [0xBF, 0xBB, 0xEF], [0, 0, 0xFE, 0xFF], [0x20, 0xFF, 0xFE], far,
            [0xFF, 0xFF] + Array("<a b=\"Foo\"/>".utf8), far + Array("<a".utf8), [0xEF, 0xBB, 0x3C, 0x61],
        ]
        for bytes in binary {
            #expect(try await isWritten(with: bytes), "\(bytes.prefix(8))")
        }
        let naming = "<table xmlns=\"urn:a\" dataCellStyle=\"Foo\"/>"
        let wide = naming.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let markup: [[UInt8]] = [
            Array(naming.utf8), [0xEF, 0xBB, 0xBF] + Array(naming.utf8), [0xFF, 0xFE] + wide, Array("\n <a".utf8),
            [0xFF, 0xFE], [0, 0, 0, 0],
            [0, 0, 0xFE, 0xFF] + naming.unicodeScalars.flatMap { [0, 0, 0, UInt8($0.value)] },
        ]
        for bytes in markup {
            #expect(try await !isWritten(with: bytes), "\(bytes.prefix(8))")
        }
    }

    /// Whether the style `Foo` goes from a book with such a binary part. A refusal of L2 is a no.
    private func isWritten(with bytes: [UInt8]) async throws -> Bool {
        let file = book(["Foo"], extra: [PackagePart("xl/other.bin", bytes: bytes)])
        return try await withFile(file, extension: "xlsx") { url in
            let source = try await RangeSource(url, optimizers: [NamedStyleOptimizer()])
            guard source.opportunities.contains(where: { $0.id == operation }) else { return false }
            return try await inTemporaryFolder { folder in
                do {
                    let report = try await source.write([operation], to: folder.appending(path: "copy.xlsx"))
                    return report.l2?.passed == true
                } catch ExecutionError.semanticsChanged {
                    return false
                }
            }
        }
    }

    @Test func nothingUnusedIsNotAFinding() async throws {
        let output = try await propose(fixture("neg_nothing.xlsx"))
        #expect(output.opportunities.isEmpty && output.findings.isEmpty)
    }

    /// Five names, in the order of the file, and only for the card.
    @Test func examplesAreTheFirstNames() async throws {
        let names = (1...7).map { "Style \($0)" }
        let output = try await withFile(book(names), extension: "xlsx") { try await propose($0) }
        #expect(output.examples[operation]?.map(\.name) == Array(names.prefix(5)))
        let opportunity = try #require(output.opportunities.first)
        let json = String(decoding: try JSONEncoder().encode(opportunity.heuristic), as: UTF8.self)
        #expect((opportunity.heuristic?.bytes ?? 0) > 0 && !json.contains("Style"))
    }
}
