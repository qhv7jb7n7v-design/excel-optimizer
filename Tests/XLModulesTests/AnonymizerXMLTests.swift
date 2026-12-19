import Crypto
import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

// Design 2.6 T5: the rules of F-07 for XML parts, the policy of unknown XML, `Anonymizer.plan`. End to end over
// `Tests/Fixtures/F-07`: plan → `Executor.rewrite` (L1, L1-R1, L1-R2) → no marker of an XML part in any XML part of
// the result, `analyze` sees the same structure.

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let key = SymmetricKey(data: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) }))

/// Markers that stay by АН-1 = Б (owner, 19.12.2026): defined names, table names, the name of a pivot source and a
/// name in a hyperlink location are not replaced. `expected.json` (T8) lists them as data (АН-1 = А).
private let keptByNames: Set<String> = [
    "Zqsecretlatindnname", "Zqsecretlatinextname", "Zqsecretlatintbl", "Zqsecretlatintbldisp",
    "Zqsecretlatinwsname", "Zqsecretlatinhlloc",
]

/// `keep` strings of `expected.json` with words in them (`a`, `line`, `break`): the words are text and are replaced;
/// what these entries test — `&amp;` and `_x000D_` survive — is checked by `entitiesAndEscapesStay`.
private let wordsInKeep: Set<String> = ["a &amp; ", "line_x000D_break"]

private let binaryExtensions = [".bin", ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tif", ".tiff"]

private struct Marker {
    let part: String
    let marker: String
    let encoding: String?
}

private struct Fixture {
    let name: String
    let kind: String
    let markers: [Marker]
    let keep: [(part: String, text: String)]
    let refusal: String?
}

private func fixtures() throws -> [Fixture] {
    let data = try Data(contentsOf: Fixtures.url("F-07/expected.json"))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let all = try #require(root["fixtures"] as? [String: [String: Any]])
    return all.keys.sorted().compactMap { name in
        guard let entry = all[name] else { return nil }
        let markers = (entry["markers"] as? [[String: Any]] ?? []).compactMap { item -> Marker? in
            guard let part = item["part"] as? String, let marker = item["marker"] as? String else { return nil }
            return Marker(part: part, marker: marker, encoding: item["encoding"] as? String)
        }
        let keep = (entry["keep"] as? [[String: Any]] ?? []).compactMap { item -> (String, String)? in
            guard let part = item["part"] as? String, let text = item["text"] as? String else { return nil }
            return (part, text)
        }
        let expect = entry["expect"] as? [String: Any]
        return Fixture(
            name: name, kind: entry["kind"] as? String ?? "", markers: markers, keep: keep,
            refusal: expect?["refusal"] as? String)
    }
}

private final class Workspace {
    let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-anon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }
}

/// Reads all of a part.
private func read(_ part: PartName, in package: any ReadOnlyPackage) throws -> [UInt8] {
    let stream = try package.stream(part)
    var all: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { return all }
        all += buffer[0..<count]
    }
}

private func parts(of url: URL) async throws -> [String: [UInt8]] {
    let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
    let package = try #require(gate.package)
    let context = try #require(gate.context)
    var result: [String: [UInt8]] = [:]
    for part in context.index.parts {
        result[String(part.rawValue.dropFirst())] = try read(part, in: package)
    }
    return result
}

/// Runs the plan and Execution; nil and the refusal's code when the plan refuses.
private func anonymize(_ fixture: String, into workspace: Workspace, options: AnonymizeOptions = .init()) async throws
    -> (url: URL?, refusal: String?, plan: AnonymizationPlan?)
{
    let source = Fixtures.url("F-07/\(fixture)")
    let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
    let plan: AnonymizationPlan
    do throws(AnonymizeRefusal) {
        plan = try await Anonymizer.plan(gate, key: key, options: options)
    } catch {
        return (nil, error.code, nil)
    }
    let target = workspace.folder.appending(path: fixture)
    let request = RewriteRequest(
        plan: plan.rewrite, granted: [.signedPackage], destination: .sibling(target, overwrite: false), source: source)
    _ = try await Executor.rewrite(request, source: gate, progress: NoExecutionProgress())
    return (target, nil, plan)
}

/// The spellings a marker may hide under in XML: raw, as `&#…;`, inside CDATA, `_xHHHH_`, `%HH`.
private func decodedForms(_ bytes: [UInt8]) -> [String] {
    let raw = String(decoding: bytes, as: UTF8.self)
    var text = raw.replacing("<![CDATA[", with: "").replacing("]]>", with: "")
    for (entity, value) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'")] {
        text = text.replacing(entity, with: value)
    }
    let references = /&#(x?)([0-9A-Fa-f]+);/
    text = text.replacing(references) { match in
        let value = UInt32(match.2, radix: match.1.isEmpty ? 10 : 16).flatMap(Unicode.Scalar.init)
        return value.map { String($0) } ?? ""
    }
    let escapes = /_x([0-9A-Fa-f]{4})_/
    let unescaped = text.replacing(escapes) { match in
        UInt32(match.1, radix: 16).flatMap(Unicode.Scalar.init).map { String($0) } ?? ""
    }
    return [raw, text, unescaped, unescaped.removingPercentEncoding ?? unescaped]
}

private func isXML(_ part: String) -> Bool {
    !binaryExtensions.contains { part.lowercased().hasSuffix($0) }
}

@Suite struct AnonymizerXMLTests {
    // MARK: end to end over the fixtures

    @Test func noMarkerOfAnXMLPartSurvives() async throws {
        let workspace = try Workspace()
        for fixture in try fixtures() where fixture.kind == "pos" {
            let run: (url: URL?, refusal: String?, plan: AnonymizationPlan?)
            do {
                run = try await anonymize(fixture.name, into: workspace)
            } catch {
                Issue.record("\(fixture.name): \(error)")
                continue
            }
            let url = try #require(run.url, "\(fixture.name): \(run.refusal ?? "")")
            let result = try await parts(of: url)
            let forms = result.filter { isXML($0.key) }.mapValues(decodedForms)
            for marker in fixture.markers where isXML(marker.part) && !keptByNames.contains(marker.marker) {
                for (part, texts) in forms {
                    #expect(
                        !texts.contains { $0.contains(marker.marker) },
                        "\(fixture.name): \(marker.marker) of \(marker.part) is still in \(part)")
                }
            }
            let audit = try #require(run.plan?.audit.result, "\(fixture.name): the audit did not run")
            #expect(audit.failures.isEmpty, "\(fixture.name)")
            for keep in fixture.keep where isXML(keep.part) && !wordsInKeep.contains(keep.text) {
                let text = String(decoding: result[keep.part] ?? [], as: UTF8.self)
                #expect(text.contains(keep.text), "\(fixture.name): \(keep.part) lost \(keep.text)")
            }
        }
    }

    @Test func entitiesAndEscapesStay() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_entities.xlsx", into: workspace)
        let result = try await parts(of: try #require(run.url))
        let sst = String(decoding: result["xl/sharedStrings.xml"] ?? [], as: UTF8.self)
        #expect(sst.contains(" &amp; ") && sst.contains("_x000D_") && sst.contains("&lt;") && sst.contains("&quot;"))
        #expect(sst.contains("<![CDATA["))
    }

    @Test func namesKeptByTheOwnersDecisionStayWhereTheyAre() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_formulas.xlsx", into: workspace)
        let result = try await parts(of: try #require(run.url))
        let workbook = String(decoding: result["xl/workbook.xml"] ?? [], as: UTF8.self)
        #expect(workbook.contains("name=\"Zqsecretlatindnname\""))
        #expect(!workbook.contains("Zqsecretlatindnformula"))
    }

    @Test func sameKeyGivesTheSameBytes() async throws {
        let first = try Workspace()
        let second = try Workspace()
        for name in ["pos_formulas.xlsx", "pos_pivot_table.xlsx", "pos_sheet_names.xlsx"] {
            let a = try #require(try await anonymize(name, into: first).url)
            let b = try #require(try await anonymize(name, into: second).url)
            #expect(try Data(contentsOf: a) == Data(contentsOf: b), "\(name)")
        }
    }

    @Test func replacedSheetNamesAgreeEverywhere() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_sheet_names.xlsx", into: workspace)
        let result = try await parts(of: try #require(run.url))
        let workbook = String(decoding: result["xl/workbook.xml"] ?? [], as: UTF8.self)
        let sheet = String(decoding: result["xl/worksheets/sheet1.xml"] ?? [], as: UTF8.self)
        let app = String(decoding: result["docProps/app.xml"] ?? [], as: UTF8.self)
        let names = try #require(try? /<sheet name="([^"]*)"/.firstMatch(in: workbook)).output.1
        let first = String(names)
        #expect(first != "Zqsecretlatinsn1")
        #expect(sheet.contains("'\(first)'!A1"))
        #expect(app.contains("<vt:lpstr>\(first)</vt:lpstr>"))
    }

    @Test func tableColumnsAndHeadersAgree() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_pivot_table.xlsx", into: workspace)
        let result = try await parts(of: try #require(run.url))
        let sst = String(decoding: result["xl/sharedStrings.xml"] ?? [], as: UTF8.self)
        let table = String(decoding: result["xl/tables/table1.xml"] ?? [], as: UTF8.self)
        let cache = String(decoding: result["xl/pivotCache/pivotCacheDefinition1.xml"] ?? [], as: UTF8.self)
        let slicer = String(decoding: result["xl/slicerCaches/slicerCache1.xml"] ?? [], as: UTF8.self)
        let header = String(try #require(try? /<si><t>([^<]*)<\/t><\/si>/.firstMatch(in: sst)).output.1)
        #expect(table.contains("tableColumn id=\"1\" name=\"\(header)\""))
        #expect(cache.contains("cacheField name=\"\(header)\""))
        #expect(slicer.contains("sourceName=\"\(header)\""))
        let records = String(decoding: result["xl/pivotCache/pivotCacheRecords1.xml"] ?? [], as: UTF8.self)
        let date = try #require(try? /<d v="([^"]*)"/.firstMatch(in: records)).output.1
        #expect(date.count == "2026-12-19T10:00:00".count && date != "2026-12-19T10:00:00")
    }

    @Test func analyzeSeesTheSameStructure() async throws {
        let workspace = try Workspace()
        for fixture in try fixtures() where fixture.kind == "pos" {
            let run = try await anonymize(fixture.name, into: workspace)
            let before = try await summary(Fixtures.url("F-07/\(fixture.name)"))
            let after = try await summary(try #require(run.url))
            #expect(before == after, "\(fixture.name)")
        }
    }

    // MARK: refusals

    @Test func refusalsOfThePlanHaveTheNamesOfTheReference() async throws {
        let workspace = try Workspace()
        let byPlan = ["neg_utf16.xlsx", "neg_vba.xlsm", "neg_vml_unparseable.xlsx", "neg_xlsb.xlsb"]
        for fixture in try fixtures() where byPlan.contains(fixture.name) {
            let run = try await anonymize(fixture.name, into: workspace)
            #expect(run.url == nil, "\(fixture.name)")
            #expect(run.refusal == fixture.refusal, "\(fixture.name)")
        }
        // with the signature confirmed, its parts are opaque
        let signed = try await anonymize("neg_signed_unconfirmed.xlsx", into: workspace)
        #expect(signed.refusal == "opaqueContent")
    }

    @Test func scrubbingOpaqueContentPlansFillers() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("neg_vml_unparseable.xlsx", into: workspace, options: .init(scrubOpaque: true))
        let plan = try #require(run.plan)
        #expect(plan.parts[PartName(rawValue: "/xl/drawings/vmlDrawing1.vml")] == .filler)
    }

    @Test func untouchedPartsAreNotInThePlan() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_links.xlsx", into: workspace)
        let plan = try #require(run.plan)
        #expect(plan.parts[PartName.contentTypes] == nil)
        #expect(plan.parts[PartName(rawValue: "/xl/_rels/workbook.xml.rels")] == nil)
        #expect(plan.parts[PartName(rawValue: "/xl/worksheets/_rels/sheet1.xml.rels")] == .xml)
        #expect(plan.families[PartName(rawValue: "/xl/connections.xml")] == PartFamily.spreadsheet.rawValue)
    }

    // MARK: rules, without a package

    private func rewrite(_ xml: String, family: PartFamily, sheets names: [String] = ["Sheet1"]) throws -> String {
        let pseudonymizer = Pseudonymizer(key: key)
        let table = try SheetNameTable(pseudonymizer, names: names)
        var scanner = TagScan.Scanner()
        scanner.feed(Array(xml.utf8)[...])
        let elements = Anonymizer.attributeElements(family, scanner.finish())
        let plan = XMLPartPlan(family: family, attributeElements: elements)
        let rewriter = XMLPartRewriter(
            pseudonymizer: pseudonymizer, sheets: table, sheetNames: Set(names.map { $0.lowercased() }),
            limits: ReadLimits(), observer: nil)
        let sink = MemorySink()
        try rewriter.rewrite(
            PartName(rawValue: "/x.xml"), plan: plan, from: MemoryByteSource(Array(xml.utf8)), to: sink)
        #expect(sink.bytes.count == xml.utf8.count)
        return String(decoding: sink.bytes, as: UTF8.self)
    }

    private let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""

    @Test func userNamesOfPivotCachesAndSharedWorkbooks() throws {
        let xml =
            "<pivotCacheDefinition \(main) refreshedBy=\"Ivan Secretov\" r:id=\"rId1\" "
            + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"/>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(!out.contains("Secretov") && out.contains("r:id=\"rId1\""))
    }

    @Test func cellsByType() throws {
        let xml =
            "<worksheet \(main)><sheetData><row r=\"1\"><c r=\"A1\" t=\"s\"><v>12</v></c><c r=\"B1\"><v>4815</v></c>"
            + "<c r=\"C1\" t=\"b\"><v>1</v></c><c r=\"D1\" t=\"e\"><v>#N/A</v></c><c r=\"E1\" t=\"str\"><f>A1</f>"
            + "<v>Secret</v></c></row></sheetData></worksheet>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(out.contains("t=\"s\"><v>12</v>"))
        #expect(!out.contains("<v>4815</v>"))
        #expect(out.contains("t=\"b\"><v>1</v>"))
        #expect(out.contains("<v>#N/A</v>"))
        #expect(out.contains("<f>A1</f>"))
        #expect(!out.contains("Secret"))
    }

    @Test func headerCodesStay() throws {
        let xml =
            "<worksheet \(main)><headerFooter><oddHeader>&amp;LSecret&amp;C&amp;\"Arial,Bold\""
            + "&amp;12&amp;P</oddHeader></headerFooter></worksheet>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(out.contains("&amp;\"Arial,Bold\"&amp;12&amp;P"))
        #expect(out.contains("&amp;L"))
        #expect(!out.contains("Secret"))
    }

    @Test func unknownXMLKeepsStructuralValues() throws {
        let xml =
            "<root xmlns=\"urn:x\" id=\"{AAAAAAAA-0000-4000-8000-000000000002}\" version=\"3\" kind=\"x:Type\">"
            + "<item name=\"Secret\" link=\"rId4\">Hidden</item><n>1, 15, 0</n><r>$A$1:$B$2 C3</r>"
            + "<d>2026-01-02T03:04:05Z</d><p>+7 912 345-67-89</p></root>"
        let out = try rewrite(xml, family: .unknown)
        #expect(out.contains("id=\"{AAAAAAAA-0000-4000-8000-000000000002}\" version=\"3\" kind=\"x:Type\""))
        #expect(out.contains("link=\"rId4\""))
        #expect(out.contains("<n>1, 15, 0</n><r>$A$1:$B$2 C3</r><d>2026-01-02T03:04:05Z</d>"))
        #expect(!out.contains("Secret") && !out.contains("Hidden") && !out.contains("912 345"))
    }

    @Test func customXMLReplacesEverything() throws {
        let xml = "<data xmlns=\"urn:d\" id=\"{AAAAAAAA-0000-4000-8000-000000000002}\"><n>4815</n><t>Secret</t></data>"
        let out = try rewrite(xml, family: .customXML)
        #expect(!out.contains("AAAAAAAA-0000-4000-8000-000000000002"))
        #expect(!out.contains("4815") && !out.contains("Secret"))
        #expect(out.contains("xmlns=\"urn:d\""))
    }

    @Test func externalTargetsOnly() throws {
        let xml =
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + "<Relationship Id=\"rId1\" Type=\"t\" Target=\"../secret/x.xml\"/>"
            + "<Relationship Id=\"rId2\" Type=\"t\" Target=\"https://secret.example/a.xlsx\" TargetMode=\"External\"/>"
            + "</Relationships>"
        let out = try rewrite(xml, family: .relationships)
        #expect(out.contains("Target=\"../secret/x.xml\""))
        #expect(out.contains("Target=\"https://"))
        #expect(out.contains(".xlsx\" TargetMode"))
        #expect(!out.contains("secret.example"))
    }

    @Test func sheetNamesWithoutRoomAreARefusal() async throws {
        // 26 one-letter sheets: no unique one-letter replacement is left (T3, `SheetNameTable.Exhausted`)
        let sheets = (0..<26).map { index -> String in
            let letter = String(UnicodeScalar(UInt8(65 + index)))
            return "<sheet name=\"\(letter)\" sheetId=\"\(index + 1)\" r:id=\"r1\"/>"
        }.joined()
        let workbook =
            "<workbook \(main) xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">"
            + "<sheets>\(sheets)</sheets></workbook>"
        let refusal = try await withFile(zip(smallWorkbook(workbook: workbook)), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
            do throws(AnonymizeRefusal) {
                _ = try await Anonymizer.plan(gate, key: key)
                return nil as AnonymizeRefusal?
            } catch {
                return error
            }
        }
        #expect(refusal == .sheetNamesExhausted)
    }

    @Test func sheetNameThatCannotBeWrittenBackRefusesThePart() throws {
        // "&#65;" leaves two digits: a replacement letter written as a reference must fit them
        let xml = "<workbook \(main)><sheets><sheet name=\"&#65;&#66;&#67;&#68;\" sheetId=\"1\"/></sheets></workbook>"
        do {
            let out = try rewrite(xml, family: .spreadsheet, sheets: ["ABCD"])
            #expect(!out.contains("&#65;&#66;&#67;&#68;"))
        } catch {
            #expect(error as? RewriteError == .unparseable)
        }
    }

    @Test func sinkFailureIsCancelled() {
        #expect(XMLPartRewriter.map(.sink(CancellationError())) == .cancelled)
        #expect(XMLPartRewriter.map(.unsupportedEncoding) == .unsupportedEncoding)
    }

    @Test func scannerSeesForeignPrefixesAndTheDeclaration() {
        var scanner = TagScan.Scanner()
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let xml =
            "<?xml version=\"1.0\" encoding=\"windows-1251\"?><a:root xmlns:a=\"\(main)\" xmlns:zz='urn:z'>"
            + "<a:c/><zz:foo/><zz:c/><bar xmlns=\"urn:y\"/><!-- <no -->x &lt; y</a:root>"
        scanner.feed(Array(xml.utf8)[...])
        let names = scanner.finish()
        #expect(names.all == ["root", "c", "foo", "bar"])
        #expect(names.foreign == ["foo", "c", "bar"])
        #expect(scanner.declaresForeignEncoding)
    }
}

// MARK: - analyze before and after

private struct Summary: Equatable {
    let verdict: String
    let statuses: [String]
    let codes: [String]
    let uncompressed: [String: Int64]
    let counts: String
}

/// What must not change: the verdict, the status of each module, the multiset of finding codes, the uncompressed
/// size of every part, and every number of the structure report (A-02) and of the pictures (A-03).
private func summary(_ url: URL) async throws -> Summary {
    let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
    let result = try await runner.run(url)
    let snapshot = result.snapshot
    var sizes: [String: Int64] = [:]
    if let context = result.preflight?.context {
        for entry in context.index.entries { sizes[entry.entryName] = entry.uncompressedSize }
    }
    let codes = (snapshot.preflightFindings + snapshot.modules.flatMap(\.findings)).map(\.code.rawValue).sorted()
    var numbers: [String] = []
    let encoder = ReportExport.makeEncoder(Redaction(profile: .corpus, key: key))
    for module in snapshot.modules where ["A-02", "A-03"].contains(module.module.rawValue) {
        if let report = module.report {
            let json = try encoder.encode(AnyReport(report))
            numbers.append(numbersOnly(String(decoding: json, as: UTF8.self)))
        }
    }
    return Summary(
        verdict: "\(snapshot.format.verdict)", statuses: snapshot.modules.map { "\($0.module.rawValue):\($0.status)" },
        codes: codes, uncompressed: sizes, counts: numbers.joined(separator: "|"))
}

/// The JSON without its strings and without the sizes that follow the compressed size (design 2.6, 3.4: the
/// compressed size changes, the uncompressed does not): keys, numbers and booleans stay.
private func numbersOnly(_ json: String) -> String {
    json.replacing(/"(compressedSize|footprint)" : [0-9.]+/) { "\"\($0.1)\" : 0" }.replacing(
        /: "(?:[^"\\]|\\.)*"/, with: ": \"\""
    ).replacing(/^\s*"(?:[^"\\]|\\.)*",?$/.anchorsMatchLineEndings(), with: "\"\"")
}

private struct AnyReport: Encodable {
    let report: any AnalyzerReport
    init(_ report: any AnalyzerReport) { self.report = report }
    func encode(to encoder: any Encoder) throws { try report.encode(to: encoder) }
}
