import Crypto
import Foundation
import Testing
import XLPackage

@testable import XLCore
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

    /// An empty element gets no `end()`: its frame must not stay the parent of what follows (21.12.2026).
    @Test func cellsAfterAnEmptySharedFormulaKeepTheirType() throws {
        let xml =
            "<worksheet \(main)><sheetData><row r=\"1\"><c r=\"A1\" s=\"1\"/>"
            + "<c r=\"B1\" t=\"e\"><f t=\"shared\" si=\"0\"/><v>#DIV/0!</v></c>"
            + "<c r=\"C1\" t=\"b\"><f t=\"shared\" si=\"1\"/><v>1</v></c>"
            + "<c r=\"D1\" t=\"s\"><f t=\"shared\" si=\"2\"/><v>7</v></c>"
            + "<c r=\"E1\"><f t=\"shared\" si=\"3\"/><v>4815</v></c></row></sheetData></worksheet>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(out.contains("<v>#DIV/0!</v>"))
        #expect(out.contains("si=\"1\"/><v>1</v>"))
        #expect(out.contains("si=\"2\"/><v>7</v>"))
        #expect(!out.contains("<v>4815</v>"))
    }

    @Test func theStackOfFramesStaysAsDeepAsTheDocument() throws {
        let pseudonymizer = Pseudonymizer(key: key)
        let table = try SheetNameTable(pseudonymizer, names: ["Sheet1"])
        let cells = (1...5_000).map { "<c r=\"A\($0)\" s=\"1\"/>" }.joined()
        let xml =
            "<worksheet \(main)><sheetData><row r=\"1\">\(cells)<c r=\"B1\"><v>12</v></c></row></sheetData></worksheet>"
        let plan = XMLPartPlan(family: .spreadsheet, attributeElements: ["c"])
        var delegate = RulesDelegate(
            part: PartName(rawValue: "/x.xml"), plan: plan, pseudonymizer: pseudonymizer, sheets: table,
            sheetNames: ["sheet1"], observer: nil)
        let sink = MemorySink()
        _ = try XMLRewrite.run(&delegate, from: MemoryByteSource(Array(xml.utf8)), to: sink, limits: ReadLimits())
        // worksheet, sheetData, row and at most a frame of an empty cell left over
        #expect(delegate.stackDepth <= 4)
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

    // MARK: VML: base64 data, WordArt, signature lines (21.12.2026)

    private let vml =
        "xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:o=\"urn:schemas-microsoft-com:office:office\""

    /// A DrawingML package of a shape as Excel writes it into `o:gfxdata`: base64, a line break every 76 characters.
    private func gfxdata(_ payload: String) -> String {
        let base64 = Data(payload.utf8).base64EncodedString()
        var lines: [String] = []
        var rest = Substring(base64)
        while !rest.isEmpty {
            lines.append(String(rest.prefix(76)))
            rest = rest.dropFirst(76)
        }
        return lines.joined(separator: "&#xA;")
    }

    private func attribute(_ name: String, in xml: String) -> String? {
        guard let start = xml.range(of: " \(name)=\"") else { return nil }
        guard let end = xml[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(xml[start.upperBound..<end])
    }

    @Test(arguments: [
        "Konstantin Petrov: Sales 2024", "Ромашка, ООО — отчёт", "x", "xy", "Zqsecretlatin shape text and more",
    ])
    func gfxdataIsAPlaceholderOfTheSameShape(payload: String) throws {
        let data = gfxdata(payload)
        let xml = "<xml \(vml)><v:shape id=\"_x0000_s1025\" o:gfxdata=\"\(data)\" o:spid=\"_x0000_s1025\"/></xml>"
        let out = try rewrite(xml, family: .vml)
        let replaced = try #require(attribute("o:gfxdata", in: out))
        #expect(replaced != data)
        #expect(replaced.utf8.count == data.utf8.count)
        // line breaks and the padding stay where they were
        #expect(
            replaced.components(separatedBy: "&#xA;").map(\.count) == data.components(separatedBy: "&#xA;").map(\.count)
        )
        #expect(replaced.filter { $0 == "=" }.count == data.filter { $0 == "=" }.count)
        // valid base64 of as many bytes, no byte of the payload
        let decoded = try #require(Data(base64Encoded: replaced.replacingOccurrences(of: "&#xA;", with: "")))
        #expect(decoded.count == payload.utf8.count)
        #expect(Data(base64Encoded: data.replacingOccurrences(of: "&#xA;", with: "")) != decoded)
        // the rest of the shape stays; the same key gives the same bytes
        #expect(attribute("o:spid", in: out) == "_x0000_s1025")
        #expect(try rewrite(xml, family: .vml) == out)
    }

    @Test func gfxdataOfTheFixtureIsGoneEndToEnd() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_vml_gfxdata.xlsx", into: workspace)
        let url = try #require(run.url, "\(run.refusal ?? "")")
        let vmlPart = "xl/drawings/vmlDrawing1.vml"
        let source = String(
            decoding: try await parts(of: Fixtures.url("F-07/pos_vml_gfxdata.xlsx"))[vmlPart] ?? [], as: UTF8.self)
        let result = String(decoding: try await parts(of: url)[vmlPart] ?? [], as: UTF8.self)
        let before = try #require(attribute("o:gfxdata", in: source))
        let after = try #require(attribute("o:gfxdata", in: result))
        #expect(after.utf8.count == before.utf8.count && after != before)
        let decode = { (value: String) in Data(base64Encoded: value.replacingOccurrences(of: "&#xA;", with: "")) }
        let payload = try #require(decode(before))
        let placeholder = try #require(decode(after))
        #expect(payload.count == placeholder.count)
        #expect(payload.range(of: Data("Zqsecretlatingfx".utf8)) != nil)
        #expect(placeholder.range(of: Data("Zqsecretlatingfx".utf8)) == nil)
        // the marker's base64 as `expected.json` writes it
        let entry = try #require(try fixtures().first { $0.name == "pos_vml_gfxdata.xlsx" })
        #expect(entry.markers.contains { $0.marker == "Zqsecretlatingfx" })
        let written = try Self.writtenForm(of: "Zqsecretlatingfx", in: "pos_vml_gfxdata.xlsx")
        let core = try #require(written)
        #expect(source.contains(core) && !result.contains(core))
        #expect(run.plan?.audit.result?.failures.isEmpty == true)
        #expect(run.plan?.audit.result?.keptTextLike.contains { $0.attribute.hasSuffix("gfxdata") } == false)
    }

    private static func writtenForm(of marker: String, in fixture: String) throws -> String? {
        let data = try Data(contentsOf: Fixtures.url("F-07/expected.json"))
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let entry = (root?["fixtures"] as? [String: [String: Any]])?[fixture]
        let markers = entry?["markers"] as? [[String: Any]] ?? []
        return markers.first { $0["marker"] as? String == marker }?["as"] as? String
    }

    @Test func base64UnderAnUnlistedNameIsAPlaceholderToo() throws {
        // a VML shape with a base64 package in an unprefixed attribute of no standard name (a private book)
        let data = gfxdata(String(repeating: "Konstantin Petrov; ", count: 20))
        let short = Data("Konstantin".utf8).base64EncodedString()
        let references = (1...200).map { "B\($0)" }.joined(separator: " ")
        let xml =
            "<xml \(vml)><v:shape id=\"_x0000_s1025\" xQ7zz=\"\(data)\" short=\"\(short)\" "
            + "list=\"\(references)\"/></xml>"
        let out = try rewrite(xml, family: .vml)
        let replaced = try #require(attribute("xQ7zz", in: out))
        #expect(replaced != data && replaced.utf8.count == data.utf8.count)
        #expect(Data(base64Encoded: replaced.replacingOccurrences(of: "&#xA;", with: "")) != nil)
        // short values and lists of references are no base64 data: they stay
        #expect(attribute("short", in: out) == short)
        #expect(attribute("list", in: out) == references)
        #expect(EncodedData.looksEncoded(Array(data.utf8)))
        #expect(!EncodedData.looksEncoded(Array(references.utf8)))
    }

    @Test func gfxdataThatIsNotBase64IsReplacedAsText() throws {
        let xml = "<xml \(vml)><v:shape o:gfxdata=\"Konstantin &amp; Petrov\"/></xml>"
        let out = try rewrite(xml, family: .vml)
        #expect(!out.contains("Konstantin") && !out.contains("Petrov") && out.contains("&amp;"))
    }

    @Test func placeholderEndsWithZeroBits() {
        let pseudonymizer = Pseudonymizer(key: key)
        // 2 and 3 characters past the last full group: a strict decoder wants the unused bits zero (RFC 4648)
        for value in ["QUJDRA==", "QUJDREU=", "QUJD", "QQ", "QUI", " QUJD &#13;&#xA;QUI= "] {
            let placeholder = String(
                decoding: EncodedData.placeholder(Array(value.utf8), pseudonymizer: pseudonymizer) ?? [], as: UTF8.self)
            #expect(placeholder.utf8.count == value.utf8.count)
            let bare = placeholder.replacingOccurrences(of: "&#13;&#xA;", with: "").filter { !$0.isWhitespace }
            let padded = bare.padding(toLength: (bare.count + 3) / 4 * 4, withPad: "=", startingAt: 0)
            let data = Data(base64Encoded: padded)
            #expect(data != nil, "\(value) → \(placeholder)")
            #expect(data.map { $0.base64EncodedString() } == padded)
        }
        for value in ["", "===", "QU=JD", "QUJD&#x41;", "QUJD&amp;", "Ab-c"] {
            #expect(EncodedData.placeholder(Array(value.utf8), pseudonymizer: pseudonymizer) == nil, "\(value)")
        }
    }

    @Test func wordArtAndSignatureLinesAreText() throws {
        let xml =
            "<xml \(vml)><v:shape><v:textpath string=\"Konstantin Petrov\" style=\"font-family:Arial\"/>"
            + "<o:signatureline v:ext=\"edit\" id=\"{AAAAAAAA-0000-4000-8000-000000000002}\" "
            + "o:suggestedsigner=\"Ivan Secretov\" o:suggestedsigner2=\"Director General\" "
            + "o:suggestedsigneremail=\"ivan@secret.example\" signinginstructions=\"Sign here, Ivan\"/>"
            + "</v:shape></xml>"
        let out = try rewrite(xml, family: .vml)
        for secret in ["Konstantin", "Petrov", "Ivan", "Secretov", "Director", "secret.example"] {
            #expect(!out.contains(secret), "\(secret)")
        }
        #expect(out.contains("font-family:Arial") && out.contains("{AAAAAAAA-0000-4000-8000-000000000002}"))
        #expect(out.contains("@"))
    }

    // MARK: VML of notes and controls, styles, themes, number formats (22.12.2026)

    @Test func clientDataKeepsItsSettingsAndReplacesItsText() throws {
        let xml =
            "<xml \(vml) xmlns:x=\"urn:schemas-microsoft-com:office:excel\" xmlns:w=\"urn:z:word\"><v:shape>"
            + "<w:note>Secret word</w:note><x:ClientData ObjectType=\"Drop\"><x:Anchor>1, 15, 0, 2</x:Anchor>"
            + "<x:Row>4</x:Row><x:Column>2</x:Column><x:DropStyle>Combo</x:DropStyle><x:LCT>Normal</x:LCT>"
            + "<x:FmlaLink>Sheet1!$B$1</x:FmlaLink><x:FmlaRange>Sheet1!$A$1:$A$3</x:FmlaRange>"
            + "<x:ListItem>Ivanov</x:ListItem><x:ScriptText>Petrov</x:ScriptText><x:Future>Sidorov</x:Future>"
            + "</x:ClientData></v:shape></xml>"
        let out = try rewrite(xml, family: .vml)
        #expect(out.contains("<x:ClientData ObjectType=\"Drop\"><x:Anchor>1, 15, 0, 2</x:Anchor>"))
        #expect(out.contains("<x:Row>4</x:Row><x:Column>2</x:Column><x:DropStyle>Combo</x:DropStyle>"))
        #expect(out.contains("<x:LCT>Normal</x:LCT>"))
        #expect(out.contains("!$B$1</x:FmlaLink>") && out.contains("!$A$1:$A$3</x:FmlaRange>"))
        for secret in ["Sheet1", "Ivanov", "Petrov", "Sidorov", "Secret"] {
            #expect(!out.contains(secret), "\(secret)")
        }
    }

    @Test func clientDataOfTheFixtureKeepsItsTypeEndToEnd() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_comments.xlsx", into: workspace)
        let before = try await parts(of: Fixtures.url("F-07/pos_comments.xlsx"))
        let after = try await parts(of: try #require(run.url))
        let structure = /<x:ClientData[^>]*>.*<\/x:ClientData>/
        let original = String(decoding: before["xl/drawings/vmlDrawing1.vml"] ?? [], as: UTF8.self)
        let copy = String(decoding: after["xl/drawings/vmlDrawing1.vml"] ?? [], as: UTF8.self)
        let kept = try #require(try? structure.firstMatch(in: original)).output
        #expect(try structure.firstMatch(in: copy)?.output == kept)
        #expect(copy.contains("ObjectType=\"Note\""))
    }

    private let styles = "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""

    @Test func namesOfCustomStylesAreReplacedAndBuiltInOnesStay() throws {
        let xml =
            "\(styles) xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\"><cellStyles>"
            + "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/><cellStyle name=\"Обычный_Отчёт ООО Ромашка\" xfId=\"1\"/>"
            + "</cellStyles><tableStyles defaultTableStyle=\"Romashka Table\" defaultPivotStyle=\"PivotStyleLight16\">"
            + "<tableStyle name=\"Romashka Table\" pivot=\"0\"/></tableStyles><x14:slicerStyles "
            + "defaultSlicerStyle=\"SlicerStyleLight1\"><x14:slicerStyle name=\"Romashka Slicer\"/></x14:slicerStyles>"
            + "</styleSheet>"
        let out = try rewrite(xml, family: .styles)
        #expect(out.contains("<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>"))
        #expect(out.contains("defaultPivotStyle=\"PivotStyleLight16\"") && out.contains("\"SlicerStyleLight1\""))
        for secret in ["Отчёт", "Ромашка", "Romashka"] {
            #expect(!out.contains(secret), "\(secret)")
        }
        // the default and the definition of a table style are one name, replaced the same
        let names = out.matches(of: /Style="([^"]*)" defaultPivot|tableStyle name="([^"]*)"/)
        let replaced = names.compactMap { ($0.output.1 ?? $0.output.2).map(String.init) }
        #expect(replaced.count == 2 && replaced[0] == replaced[1])
        // a table that refers to it by name, in its own part, gets the same replacement
        let table =
            "<table xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><tableStyleInfo "
            + "name=\"Romashka Table\" showRowStripes=\"1\"/></table>"
        #expect(try rewrite(table, family: .spreadsheet).contains("name=\"\(replaced[0])\""))
        let builtIn = table.replacingOccurrences(of: "Romashka Table", with: "TableStyleMedium2")
        #expect(try rewrite(builtIn, family: .spreadsheet) == builtIn)
    }

    @Test func styleReferencesOfTheFixtureAgreeEndToEnd() async throws {
        let workspace = try Workspace()
        let run = try await anonymize("pos_styles_theme.xlsx", into: workspace)
        let plan = try #require(run.plan)
        #expect(plan.families[PartName(rawValue: "/xl/styles.xml")] == PartFamily.styles.rawValue)
        #expect(plan.families[PartName(rawValue: "/xl/theme/theme1.xml")] == PartFamily.theme.rawValue)
        let result = try await parts(of: try #require(run.url))
        let styles = String(decoding: result["xl/styles.xml"] ?? [], as: UTF8.self)
        let table = String(decoding: result["xl/tables/table1.xml"] ?? [], as: UTF8.self)
        let name = String(try #require(try? /<tableStyle name="([^"]*)"/.firstMatch(in: styles)).output.1)
        #expect(name != "Zqsecretlatintablestyle")
        #expect(table.contains("<tableStyleInfo name=\"\(name)\""))
        // a cell style named by a table: the custom one as in styles.xml, the built-in one as it is (p110)
        let cellStyles = try /<cellStyle name="([^"]*)" xfId="1"\/>/.firstMatch(in: styles)
        let cellStyle = String(try #require(cellStyles).output.1)
        #expect(cellStyle != "Zqsecretlatincellstyle")
        #expect(table.contains("dataCellStyle=\"\(cellStyle)\""))
        #expect(table.contains("dataCellStyle=\"Normal\""))
    }

    // MARK: L3 0.2 and review 0.2 (22.12.2026)

    /// The value of the first attribute of this name.
    private func value(_ name: String, in xml: String) -> String? {
        guard let start = xml.range(of: " \(name)=\"") else { return nil }
        let rest = xml[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    @Test func anchorsOfNotesStay() throws {
        let xml =
            "<comments \(main) xmlns:xdr=\"http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing\">"
            + "<commentList><comment ref=\"A1\" authorId=\"0\"><text><t>Secret</t></text><commentPr><anchor>"
            + "<from><xdr:col>1</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>2</xdr:rowOff></from>"
            + "</anchor></commentPr></comment></commentList></comments>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(out.contains("<xdr:col>1</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>2<"))
        #expect(!out.contains("Secret"))
    }

    @Test func aDeletedReferenceOfAnExtensionStays() throws {
        let xml =
            "<worksheet \(main)><extLst><ext uri=\"{X}\" xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\">"
            + "<xm:f>Sheet1!#REF!</xm:f></ext></extLst></worksheet>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(out.contains("!#REF!</xm:f>"))
        #expect(!out.contains("Sheet1!"))
    }

    @Test func smartArtKeepsItsAttributes() throws {
        let xml =
            "<dgm:dataModel xmlns:dgm=\"http://schemas.openxmlformats.org/drawingml/2006/diagram\" "
            + "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"><dgm:ptLst><dgm:pt modelId=\"1\" type=\"doc\">"
            + "<dgm:prSet loTypeId=\"urn:microsoft.com/office/officeart/2005/8/layout/default\" presName=\"diagram\"/>"
            + "<dgm:t><a:p><a:r><a:t>Secret words</a:t></a:r></a:p></dgm:t></dgm:pt></dgm:ptLst></dgm:dataModel>"
        let out = try rewrite(xml, family: .diagram)
        #expect(out.contains("<dgm:prSet loTypeId=\"urn:microsoft.com/office/officeart/2005/8/layout/default\""))
        #expect(out.contains("type=\"doc\""))
        #expect(out.contains("presName=\"diagram\""))
        #expect(!out.contains("Secret"))
    }

    @Test func olapCachesAreOpaque() throws {
        let xml =
            "<pivotCacheDefinition \(main)><cacheHierarchies><cacheHierarchy uniqueName=\"[Sales]\"/>"
            + "</cacheHierarchies></pivotCacheDefinition>"
        var scanner = TagScan.Scanner()
        scanner.feed(Array(xml.utf8)[...])
        #expect(!scanner.finish().all.isDisjoint(with: Anonymizer.olapElements))
    }

    @Test func guidsOfCellsAreReplacedByGuids() throws {
        let guid = "1b2c3d4e-0000-4111-8222-333344445555"
        let xml =
            "<sst \(main)><si><t>\(guid)</t></si><si><r><t>{\(guid)}</t></r></si></sst>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(!out.contains(guid))
        let pattern = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
        let found = out.matches(of: pattern).map { String($0.output) }
        #expect(found.count == 2 && found[0] == found[1])
        // an id that other parts name stays (`x14:id` of a conditional format)
        let ids =
            "<worksheet \(main)><x14:id xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\">"
            + "{\(guid)}</x14:id></worksheet>"
        let kept = try rewrite(ids, family: .spreadsheet)
        #expect(kept.contains(guid))
    }

    @Test func passwordsOfProtectionsLoseTheirHashes() throws {
        let xml =
            "<worksheet \(main)><sheetProtection password=\"CC1A\" algorithmName=\"SHA-512\" "
            + "hashValue=\"QWxhZGRpbjpvcGVuIHNlc2FtZQ==\" saltValue=\"c2FsdHNhbHQ=\" spinCount=\"100000\"/></worksheet>"
        let out = try rewrite(xml, family: .spreadsheet)
        #expect(!out.contains("CC1A") && !out.contains("QWxhZGRpbjpvcGVuIHNlc2FtZQ") && !out.contains("c2FsdHNhbHQ"))
        #expect(out.contains("algorithmName=\"SHA-512\"") && out.contains("spinCount=\"100000\""))
        let hash = try #require(value("hashValue", in: out))
        #expect(hash.hasSuffix("==") && Data(base64Encoded: hash) != nil)
        let password = try #require(value("password", in: out))
        #expect(password.count == 4 && password.allSatisfy(\.isHexDigit))
    }

    @Test func instructionsWithDataAreSeen() {
        var with = TagScan.Scanner()
        with.feed(Array("<?xml version=\"1.0\"?><?zq Secret?><a/>".utf8)[...])
        _ = with.finish()
        #expect(with.hasInstructionData)
        var without = TagScan.Scanner()
        without.feed(Array("<?xml version=\"1.0\"?><?mso-contentType ?><a/>".utf8)[...])
        _ = without.finish()
        #expect(!without.hasInstructionData)
    }

    @Test func boundsOfPivotCachesBoundTheirItems() throws {
        let xml =
            "<pivotCacheDefinition \(main)><cacheFields><cacheField name=\"A\"><sharedItems containsNumber=\"1\" "
            + "containsInteger=\"1\" minValue=\"1\" maxValue=\"4\"><n v=\"1\"/><n v=\"2\"/><n v=\"3\"/><n v=\"4\"/>"
            + "</sharedItems></cacheField></cacheFields></pivotCacheDefinition>"
        let out = try rewrite(xml, family: .spreadsheet)
        let low = try #require(value("minValue", in: out).flatMap(Double.init))
        let high = try #require(value("maxValue", in: out).flatMap(Double.init))
        let items = out.matches(of: /<n v="([^"]*)"\/>/).compactMap { Double(String($0.output.1)) }
        #expect(items.count == 4 && Set(items).count == 4)
        #expect(items.allSatisfy { low <= $0 && $0 <= high })
    }

    @Test(arguments: [
        ("#,##0\\ \"руб.\";[Red]\\-#,##0\\ \"руб.\"", "#,##0\\ \"???.\";[Red]\\-#,##0\\ \"???.\""),
        ("0\\k\\g", "0\\?\\?"),
        ("[$-F800]dddd\\,\\ mmmm\\ dd", "[$-F800]dddd\\,\\ mmmm\\ dd"),
        ("[$руб.-419]#,##0;@\" Ivanov\"", "[$руб.-419]#,##0;@\" ??????\""),
        ("General", "General"),
        ("0.0\"", "0.0\""),
    ])
    func numberFormatsLoseTheirLiteralsOnly(format: String, shape: String) {
        let out = FormatCode.rewrite(format) { text in String(text.map { $0.isLetter ? "?" : $0 }) }
        #expect(out == shape)
    }

    @Test func formatCodesOfStylesAndChartsKeepTheirCodes() throws {
        let xml =
            "\(styles)><numFmts><numFmt numFmtId=\"164\" formatCode=\"#,##0&quot;ООО Ромашка&quot;\"/>"
            + "<numFmt numFmtId=\"165\" formatCode=\"0\\I\\v\\a\\n\"/></numFmts></styleSheet>"
        let out = try rewrite(xml, family: .styles)
        #expect(!out.contains("Ромашка") && !out.contains("\\I\\v\\a\\n"))
        #expect(out.contains("formatCode=\"#,##0&quot;") && out.contains("formatCode=\"0\\"))
        let chart =
            "<c:chartSpace xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:numCache>"
            + "<c:formatCode>0\"Ivanov\"</c:formatCode></c:numCache><c:numFmt formatCode=\"General\" "
            + "sourceLinked=\"0\"/><c:numFmt formatCode=\"0&quot;Petrov&quot;\"/></c:chartSpace>"
        let drawn = try rewrite(chart, family: .drawing)
        #expect(!drawn.contains("Ivanov") && !drawn.contains("Petrov"))
        #expect(drawn.contains("<c:formatCode>0\"") && drawn.contains("formatCode=\"General\""))
    }

    @Test func themeNamesAreReplacedAndFontsStay() throws {
        let xml =
            "<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"Romashka\">"
            + "<a:themeElements><a:clrScheme name=\"Romashka colours\"><a:dk1><a:srgbClr val=\"000000\"/></a:dk1>"
            + "</a:clrScheme><a:fontScheme name=\"Romashka fonts\"><a:majorFont><a:latin typeface=\"Calibri Light\"/>"
            + "</a:majorFont></a:fontScheme><a:fmtScheme name=\"Romashka\"/></a:themeElements></a:theme>"
        let out = try rewrite(xml, family: .theme)
        #expect(!out.contains("Romashka"))
        #expect(out.contains("typeface=\"Calibri Light\"") && out.contains("val=\"000000\""))
    }

    @Test func builtInStyleNames() {
        for name in [
            "TableStyleMedium2", "TableStyleLight21", "PivotStyleDark28", "SlicerStyleOther2",
            "TimeSlicerStyleLight6",
        ] {
            #expect(BuiltinStyle.isBuiltin(Array(name.utf8)), "\(name)")
        }
        for name in ["TableStyleMedium2 2", "TableStyle", "TableStyleMedium", "MyTableStyleMedium2", "Normal"] {
            #expect(!BuiltinStyle.isBuiltin(Array(name.utf8)), "\(name)")
        }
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
