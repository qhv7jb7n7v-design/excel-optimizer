import Foundation
import Testing
import XLPackage
import XLReport

@testable import XLCore
@testable import XLModules

// STYLE-002 by the whole path (design 5.2, sections 5 and 15): the module, the Planner, the write, L1 and L2, and the
// reference's own check of the copy. What L2 refuses is in `L2StyleTests`.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let operation = NamedStyleMergeOptimizer.opportunityID
private let unused = NamedStyleOptimizer.opportunityID

private func propose(_ url: URL, declined: Set<WriteConfirmation> = []) async throws -> OptimizerOutput {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    return try await NamedStyleMergeOptimizer(declined: declined)
        .propose(try #require(gate.package), context: try #require(gate.context))
}

private func fixture(_ name: String) -> URL { Fixtures.url("STYLE-002/\(name)") }

/// `Normal`, then the names, each on a sample of its own with the given font; the cells are on the samples of `used`.
/// `samples`: the sample of each name, when some share one; `fonts`: more of them after the two.
private func book(
    _ names: [(String, font: Int)], used: [Int], fonts: String = "", samples numbers: [Int]? = nil,
    workbook: String? = nil, sheet: String? = nil, extra: [PackagePart] = []
) -> [UInt8] {
    let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    let empty = "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"
    var parts = smallWorkbook(workbook: workbook, sheet: sheet ?? empty)
        .filter { $0.name != "xl/_rels/workbook.xml.rels" }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
    func xf(_ font: Int, _ sample: Int? = nil) -> String {
        "<xf fontId=\"\(font)\"\(sample.map { " xfId=\"\($0)\"" } ?? "")/>"
    }
    let numbers = numbers ?? Array(1...names.count)
    let count = (numbers.max() ?? 0) + 1
    let samples =
        xf(0) + (1..<count).compactMap { numbers.firstIndex(of: $0) }.map { xf(names[$0].font) }.joined()
    let formats = xf(0, 0) + used.map { xf(names[$0 - 1].font, $0) }.joined()
    let styles = names.enumerated().map { "<cellStyle name=\"\($1.0)\" xfId=\"\(numbers[$0])\"/>" }.joined()
    parts.append(
        PackagePart(
            "xl/styles.xml",
            "<styleSheet xmlns=\"\(main)\"><fonts><font><sz val=\"11\"/></font><font><sz val=\"12\"/></font>\(fonts)</fonts>"
                + "<cellStyleXfs count=\"\(count)\">\(samples)</cellStyleXfs>"
                + "<cellXfs count=\"\(used.count + 1)\">\(formats)</cellXfs><cellStyles count=\"\(names.count + 1)\">"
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
private enum MergeReference {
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
            gone = names(old)
            for name in left:
                gone.remove(name)
            result.append({"problems": R.verify_named(old, new, merge=True), "gone": gone})
        json.dump(result, sys.stdout)
        """
}

@Suite struct STYLE002Tests {
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func everyFixtureIsWritten() async throws {
        try await inTemporaryFolder { folder in
            var pairs: [[String]] = []
            var wanted: [(file: String, gone: [String])] = []
            for (file, expected) in try expectations("STYLE-002").sorted(by: { $0.key < $1.key }) {
                let into = expected.object?["into"]?.object ?? [:]
                let source = try await RangeSource(fixture(file), optimizers: [NamedStyleMergeOptimizer()])
                guard !into.isEmpty else {
                    #expect(source.offered.isEmpty, "\(file)")
                    let blockers = expected.object?["blockers"]?.array?.compactMap(\.string) ?? []
                    let findings = try await propose(source.url).findings.map(\.code.rawValue)
                    #expect(findings == blockers.map { "STYLE-002.\($0)" }, "\(file)")
                    continue
                }
                let found = try #require(source.opportunities.first, "\(file)")
                let holdsMacros = file.hasSuffix(".xlsm")
                let mergesIntoNormal = try #require(expected.object?["mergesIntoNormal"]?.bool, "\(file)")
                var confirmations: Set<WriteConfirmation> = [.namedStyleMerge]
                if holdsMacros { confirmations.insert(.macrosMayUseStyleNames) }
                if holdsMacros, mergesIntoNormal { confirmations.insert(.usedRangeChange) }
                #expect(try source.plan([operation]).styles?.mergesIntoNormal == mergesIntoNormal, "\(file)")
                #expect(found.id == operation && found.benefit == .tidy && found.risk == .medium, "\(file)")
                #expect(Set(found.confirmations) == confirmations, "\(file)")
                #expect(!found.selectedByDefault, "\(file)")

                let copy = folder.appending(path: file)
                let report = try await source.write([operation], to: copy)
                #expect(report.l1.passed && report.l2?.passed == true, "\(file)")
                #expect(
                    differingParts(try await partDigests(source.url), try await partDigests(copy)) == [
                        "/xl/styles.xml"
                    ],
                    "\(file)")
                #expect(try await propose(copy).opportunities.isEmpty, "\(file): a second run finds more")
                pairs.append([source.url.path, copy.path])
                wanted.append((file, Array(into.keys)))
            }
            #expect(pairs.count == 18, "\(pairs.count)")
            let answers = try #require(try MergeReference.answers(pairs), "the reference failed")
            for (answer, want) in Swift.zip(answers, wanted) {
                #expect(answer.problems == [], "\(want.file)")
                #expect(answer.gone.sorted() == want.gone.sorted(), "\(want.file)")
            }
        }
    }

    /// `One` and `Twin 2` are used and look alike, `Also` looks the same and nobody uses it, and `Spare` looks like
    /// `Normal`: both operations at once, and the merge alone.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func theUnusedAndTheEqualGoTogether() async throws {
        let bytes = book([("Spare", 0), ("One", 1), ("Twin 2", 1), ("Also", 1)], used: [2, 3])
        try await withFile(bytes, extension: "xlsx") { url in
            let source = try await RangeSource(url, optimizers: [NamedStyleOptimizer(), NamedStyleMergeOptimizer()])
            #expect(Set(source.opportunities.map(\.id)) == [unused, operation])
            try await inTemporaryFolder { folder in
                for (number, selection) in [[operation], [operation, unused]].enumerated() {
                    let copy = folder.appending(path: "\(number).xlsx")
                    let report = try await source.write(Set(selection), to: copy)
                    #expect(report.l1.passed && report.l2?.passed == true, "\(selection)")
                    #expect(Set(report.savings.map(\.id)) == Set(selection))
                    let answers = try #require(try MergeReference.answers([[url.path, copy.path]]))
                    #expect(answers.first?.problems == [], "\(selection)")
                    #expect(answers.first?.gone.sorted() == ["Also", "Spare", "Twin 2"], "\(selection)")
                }
            }
        }
    }

    /// Alone the merge takes the unused twins too; with the unused names gone it has one name left. Its own saving and
    /// its count follow the selection (design 5.2, section 5).
    @Test func theSavingOfTheMergeIsMeasuredWithTheUnusedNamesGone() async throws {
        let names = (1...40).map { ("Spare \($0)", 1) } + [("One", 1), ("Another one", 1)]
        try await withFile(book(names, used: [41, 42]), extension: "xlsx") { url in
            let source = try await RangeSource(url, optimizers: [NamedStyleOptimizer(), NamedStyleMergeOptimizer()])
            let planner = try Planner(policy: source.gate.policy, opportunities: source.opportunities)
            let dryRun = try DryRun(source: source.gate, planner: planner)
            func saved(_ selection: Set<OpportunityID>) async throws -> Int64 {
                try await dryRun.estimate(selection: selection).savings.reduce(0) { $0 + $1.bytes }
            }
            let alone = try await saved([operation])
            let added = try await saved([operation, unused]) - (try await saved([unused]))
            #expect(alone > added, "\(alone) \(added)")

            try await dryRun.measureSeparately(operation)
            try await dryRun.measureSeparately(operation, in: [unused])
            let without = await dryRun.measured(in: [])[operation]?.bytes
            let with = await dryRun.measured(in: [unused])[operation]?.bytes
            #expect(without == alone)
            #expect(with == max(0, added))

            let merge = try #require(planner.opportunities.first { $0.id == operation })
            #expect(OptimizationCounts.removed(by: merge).map(\.number) == [1])
            #expect(OptimizationCounts.removed(by: merge, withUnused: false).map(\.number) == [41])
            // the number of the plan itself
            #expect(try planner.plan(selection: [operation]).styles?.mergedNames == 41)
            #expect(try planner.plan(selection: [operation, unused]).styles?.mergedNames == 1)
            // and so do the counts of a report: of 43 names, one or forty-one go
            for (selection, after) in [([operation], 2), ([operation, unused], 42)] {
                let counts = OptimizationCounts.counts(
                    of: planner.opportunities, sheets: [], selected: Set(selection))
                #expect(counts[operation]?.map(\.after) == [Int64(after)], "\(selection)")
            }
        }
    }

    /// The rough figures follow the selection as the measured ones do: together the two operations promise the unused
    /// names once, and so does the sum over all that is offered.
    @Test func theRoughFigureOfTheMergeLeavesOutTheUnusedNames() async throws {
        let names = (1...400).map { ("Spare \($0)", 1) } + [("One", 1), ("Another one", 1)]
        try await withFile(book(names, used: [401, 402]), extension: "xlsx") { url in
            let source = try await RangeSource(url, optimizers: [NamedStyleOptimizer(), NamedStyleMergeOptimizer()])
            let planner = try Planner(policy: source.gate.policy, opportunities: source.opportunities)
            let dryRun = try DryRun(source: source.gate, planner: planner)
            func guess(_ selection: Set<OpportunityID>) async -> [OpportunityID: Int64] {
                await dryRun.heuristic(selection: selection).perOpportunity.mapValues(\.bytes)
            }
            func fact(_ selection: Set<OpportunityID>) async throws -> [OpportunityID: Int64] {
                let savings = try await dryRun.estimate(selection: selection).savings
                return Dictionary(uniqueKeysWithValues: savings.map { ($0.id, $0.bytes) })
            }
            func isClose(_ guess: Int64, _ fact: Int64) -> Bool { abs(guess - fact) * 4 <= fact }

            let alone = try #require(await guess([operation])[operation])
            #expect(isClose(alone, try #require(try await fact([operation])[operation])), "\(alone)")
            let both = await guess([operation, unused])
            let measured = try await fact([operation, unused])
            #expect(isClose(both.values.reduce(0, +), measured.values.reduce(0, +)), "\(both) \(measured)")
            #expect(try #require(both[operation]) * 50 < alone, "\(both)")
            let fresh = try DryRun(source: source.gate, planner: planner)
            let total = await fresh.heuristic(selection: [operation, unused]).bytes
            #expect(total == both.values.reduce(0, +))

            // the plan screen before any dry run: the card, the sum of the ticks, and the sum of all that is offered
            for selection: Set<OpportunityID> in [[], [operation], [unused], [operation, unused]] {
                let figures = SavingsFigures(
                    selection: selection, opportunities: planner.opportunities, measured: [:], estimate: nil,
                    heuristic: await fresh.heuristic(selection: selection), failure: nil)
                #expect(
                    figures.separate[operation]?.bytes == (selection.contains(unused) ? both[operation] : alone),
                    "\(selection)")
                #expect(figures.selected.bytes == figures.expected.bytes, "\(selection)")
                #expect(figures.gross.bytes == total, "\(selection)")
            }
        }
    }

    @Test func aRefusedWordLeavesAFinding() async throws {
        let output = try await propose(fixture("pos_merge_basic.xlsx"), declined: [.namedStyleMerge])
        #expect(output.opportunities.isEmpty && output.examples.isEmpty)
        #expect(output.findings.map(\.code.rawValue) == ["STYLE-002.duplicateNamedStyles"])
        #expect(output.findings.first?.message.arguments == [.integer(1)])
    }

    /// The module reads the look past the comment and L2 does not: to L2 `Odd` and `Odd 2` went without a twin. Said
    /// before the write, it costs nobody the copy.
    @Test func whatTheNumbersOfL2WouldRefuseIsAFinding() async throws {
        let whole = "<font><sz val=\"13\"/></font>"
        for (font, isOffered) in [(whole, true), ("<font><!-- x --><sz val=\"13\"/></font>", false)] {
            let bytes = book(
                [("Alpha", 1), ("Alpha 2", 1), ("Odd", 2), ("Odd 2", 2)], used: [1, 2], fonts: font,
                samples: [1, 2, 3, 3])
            try await withFile(bytes, extension: "xlsx") { url in
                let output = try await propose(url)
                #expect(output.opportunities.isEmpty != isOffered, "\(font)")
                #expect(output.findings.map(\.code.rawValue) == (isOffered ? [] : ["STYLE-002.unexpectedMarkup"]))
                // alone the cleanup of unused names says nothing of looks
                let source = try await RangeSource(url, optimizers: [NamedStyleOptimizer()])
                #expect(source.opportunities.map(\.id) == [unused], "\(font)")
            }
        }
    }

    /// Tens of thousands of names together are longer than one text may be; the word is found behind them too, written
    /// with a reference, which only the reader sees.
    @Test func manyDefinedNamesDoNotLookLikeAMacro() async throws {
        let main = "http://schemas.openxmlformats.org/"
        let formula = "Sheet1!$A$1:$B$" + String(repeating: "1", count: 200)
        let count = ReadLimits().maxTextAccumulationBytes / formula.utf8.count + 100
        let names = (0..<count).map { "<definedName name=\"n\($0)\">\(formula)</definedName>" }.joined()
        let blanks = String(repeating: " ", count: 3_000)
        for (last, isOffered) in [
            ("S!$A$1", true), ("Get&#46;cell(40,S!$A$1)", false), ("Get&#46;cell\(blanks)(40,S!$A$1)", false),
        ] {
            let workbook =
                "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" "
                + "xmlns:r=\"\(main)officeDocument/2006/relationships\"><sheets><sheet name=\"S\" sheetId=\"1\" "
                + "r:id=\"r1\"/></sheets><definedNames>\(names)<definedName name=\"q\">\(last)</definedName>"
                + "</definedNames></workbook>"
            let bytes = book([("Alpha", 1), ("Alpha 2", 1)], used: [1, 2], workbook: workbook)
            try await withFile(bytes, extension: "xlsx") { url in
                let output = try await propose(url)
                #expect(output.opportunities.isEmpty != isOffered, "\(last)")
                #expect(output.findings.map(\.code.rawValue) == (isOffered ? [] : ["STYLE-002.macroFunction"]))
            }
        }
    }

    /// A formula that may ask for the name of a style, in a name, a cell or a rule: no name changes.
    @Test(arguments: [
        ("GET.CELL(40,S!$A$1)", false), ("EVALUATE(S!$D$1)", false), ("1+evaluate (S!$D$1)", false),
        ("EVALUATE(&quot;1+1&quot;)", false), ("SUM(S!$A$1)", true), ("VALUE(S!$A$1)", true), ("Evaluate+1", true),
        ("GET.CELL~(40,S!$A$1)", false),
    ])
    func aFormulaThatMayAskForAStyle(formula: String, isOffered: Bool) async throws {
        // more blanks than anybody would write
        let formula = formula.replacing("~", with: String(repeating: " ", count: 3_000))
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let sheets = [
            "<sheetData><row r=\"1\"><c r=\"A1\"><f>\(formula)</f></c></row></sheetData>",
            "<sheetData/><conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\">"
                + "<formula>\(formula)</formula></cfRule></conditionalFormatting>",
        ].map { "<worksheet xmlns=\"\(main)\">\($0)</worksheet>" }
        let workbook =
            "<workbook xmlns=\"\(main)\" "
            + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets>"
            + "<sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets><definedNames><definedName name=\"q\">"
            + "\(formula)</definedName></definedNames></workbook>"
        let names = [("Alpha", font: 1), ("Alpha 2", font: 1)]
        let books =
            [book(names, used: [1, 2], workbook: workbook)] + sheets.map { book(names, used: [1, 2], sheet: $0) }
        for (index, bytes) in books.enumerated() {
            try await withFile(bytes, extension: "xlsx") { url in
                let output = try await propose(url)
                #expect(output.opportunities.isEmpty != isOffered, "\(index)")
                #expect(output.findings.map(\.code.rawValue) == (isOffered ? [] : ["STYLE-002.macroFunction"]))
            }
        }
    }

    /// The words are the same, the place tells a formula from a text; what hides a word does not matter.
    @Test(arguments: [
        ("<worksheet><c><f>#</f></c></worksheet>", false), ("<worksheet><c><v>#</v></c></worksheet>", true),
        ("<worksheet><c><is><t>#</t></is></c></worksheet>", true), ("<sst><si><r><t>#</t></r></si></sst>", true),
        ("<sst><si>#<t/></si></sst>", false), ("<sst><si><t/>#</si></sst>", false),
        ("<sst><t>x</t><f>#</f></sst>", false), ("<sst><t>x<a/>#</t></sst>", true),
        ("<a xmlns=\"urn:x\"><t>#</t></a>", false),
        ("<a:p xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"><a:t>#</a:t></a:p>", true),
        ("<c:tx xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:v>#</c:v></c:tx>", true),
        ("<c:tx xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:f>#</c:f></c:tx>", false),
        ("<worksheet><dataValidation><formula1>#</formula1></dataValidation></worksheet>", false),
    ])
    func thePlaceDecides(text: String, isOffered: Bool) async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        for call in [
            "EVALUATE(A1)", "EVALUATE&#40;A1)", "EV&#x0041;LUATE &#10;(A1)", "G<![CDATA[ET.C]]>ELL(40,A1)",
            "EVAL<!-- x -->UATE(A1)", "EVALUATE<?x y?>(A1)",
        ] {
            let end = try #require(text.firstIndex { $0 == ">" || $0 == " " })
            let isNamed = text[end...].hasPrefix(" ")
            let part = String(text[..<end]) + (isNamed ? "" : " xmlns=\"\(main)\"") + String(text[end...])
            let extra = PackagePart("xl/odd.xml", part.replacing("#", with: call))
            let bytes = book([("Alpha", 1), ("Alpha 2", 1)], used: [1, 2], extra: [extra])
            let output = try await withFile(bytes, extension: "xlsx") { try await propose($0) }
            #expect(output.opportunities.isEmpty != isOffered, "\(call)")
        }
    }

    /// Without its end nobody knows what a suspicious part says; one that is not suspicious does not matter.
    @Test func aBrokenPartMayAsk() async throws {
        let start = "<a xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><b>"
        for (text, isOffered) in [("\(start)evaluate(</b>", false), ("\(start)evaluated(</b>", true)] {
            let bytes = book([("Alpha", 1), ("Alpha 2", 1)], used: [1, 2], extra: [PackagePart("xl/odd.xml", text)])
            let output = try await withFile(bytes, extension: "xlsx") { try await propose($0) }
            #expect(output.opportunities.isEmpty != isOffered, "\(text)")
        }
    }

    /// Basic has a function of that name, and it is no formula.
    @Test func aProgramIsNotAFormula() async throws {
        let code = PackagePart("xl/other.bin", "x = Application.Evaluate(\"A1\")")
        let bytes = book([("Alpha", 1), ("Alpha 2", 1)], used: [1, 2], extra: [code])
        let output = try await withFile(bytes, extension: "xlsx") { try await propose($0) }
        #expect(output.opportunities.map(\.id) == [operation])
    }

    /// It is asked only where cells go to `Normal`.
    @Test func aRefusedUsedRangeLeavesAFinding() async throws {
        let output = try await propose(fixture("pos_merge_into_normal_macro.xlsm"), declined: [.usedRangeChange])
        #expect(output.opportunities.isEmpty)
        #expect(output.findings.map(\.code.rawValue) == ["STYLE-002.duplicateNamedStyles"])
        let other = try await propose(fixture("pos_merge_macro_book.xlsm"), declined: [.usedRangeChange])
        #expect(other.opportunities.count == 1)
    }

    @Test func examplesNameWhatGoes() async throws {
        let output = try await propose(fixture("pos_merge_basic.xlsx"))
        #expect(output.examples[operation]?.map(\.name) == ["Alpha 2"])
    }
}
