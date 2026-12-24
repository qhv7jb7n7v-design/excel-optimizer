import Crypto
import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

// Design 2.6 T10: end to end, as `xlopt anonymize` does it — `Anonymizer.plan` → `Executor.rewrite` (L1, L1-R1,
// L1-R2, then the audit A-1…A-3 and L1-R3) — over every fixture of `Tests/Fixtures/F-07` and every workbook of
// `Tests/Corpus/public`. A positive fixture: written, no marker in ANY byte of ANY part (raw UTF-8, UTF-16LE and the
// escaped spellings of XML), the same entries with the same uncompressed sizes, the `keep` strings still there. A
// negative one: the refusal `expected.json` names, and with the option that lifts it, a result without markers.

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let key = SymmetricKey(data: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 3) }))

private struct Marker: Sendable {
    let part: String
    let marker: String
}

private struct Fixture: Sendable, CustomTestStringConvertible {
    let name: String
    let kind: String
    let markers: [Marker]
    let keep: [Marker]
    let refusal: String?
    /// The `with…` expectations of a negative fixture that end in a written copy.
    let scrubs: Bool
    let needsConfirm: Bool
    var testDescription: String { name }
}

private func fixtures() throws -> [Fixture] {
    let data = try Data(contentsOf: Fixtures.url("F-07/expected.json"))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let all = try #require(root["fixtures"] as? [String: [String: Any]])
    func pairs(_ items: Any?, _ key: String) -> [Marker] {
        (items as? [[String: Any]] ?? []).compactMap { item in
            guard let part = item["part"] as? String, let value = item[key] as? String else { return nil }
            return Marker(part: part, marker: value)
        }
    }
    return all.keys.sorted().compactMap { name in
        guard let entry = all[name] else { return nil }
        let expect = entry["expect"] as? [String: Any] ?? [:]
        return Fixture(
            name: name, kind: entry["kind"] as? String ?? "", markers: pairs(entry["markers"], "marker"),
            keep: pairs(entry["keep"], "text"), refusal: expect["refusal"] as? String,
            scrubs: expect["withScrubOpaque"] != nil || expect["withConfirmAndScrubOpaque"] != nil,
            needsConfirm: expect["withConfirmAndScrubOpaque"] != nil)
    }
}

private final class Workspace {
    let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-anon-corpus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }
}

private enum Outcome {
    case written(URL, RewriteReport, AnonymizationAuditResult?, ReplacedValues)
    case refused(String)
    case failed(ExecutionError)
}

/// Plan and Execution as the command runs them; the destination is a sibling in `workspace` unless given.
private func anonymize(
    _ source: URL, into workspace: Workspace, options: AnonymizeOptions = .init(),
    granted: Set<WriteConfirmation> = [.signedPackage], destination: OutputDestination? = nil
) async throws -> Outcome {
    let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
    let plan: AnonymizationPlan
    do throws(AnonymizeRefusal) {
        plan = try await Anonymizer.plan(gate, key: key, options: options)
    } catch {
        return .refused(error.code)
    }
    let target = workspace.folder.appending(path: UUID().uuidString + "-" + source.lastPathComponent)
    let request = RewriteRequest(
        plan: plan.rewrite, granted: granted, destination: destination ?? .sibling(target, overwrite: false),
        source: source)
    do throws(ExecutionError) {
        let report = try await Executor.rewrite(request, source: gate, progress: NoExecutionProgress())
        return .written(target, report, plan.audit.result, plan.values.result)
    } catch {
        return .failed(error)
    }
}

/// Every entry of a ZIP in order, with its uncompressed bytes.
private func entries(of url: URL) async throws -> [(name: String, bytes: [UInt8])] {
    let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
    let package = try #require(gate.package)
    let context = try #require(gate.context)
    var result: [(String, [UInt8])] = []
    for entry in context.index.entries {
        guard let part = entry.part else {
            result.append((entry.entryName, []))
            continue
        }
        let stream = try package.stream(part)
        var all: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { break }
            all += buffer[0..<count]
        }
        result.append((entry.entryName, all))
    }
    return result
}

/// The spellings a marker may hide under: raw UTF-8, UTF-16LE and UTF-16BE, XML entities and `&#…;`, CDATA,
/// `_xHHHH_`, `%HH` (in a part with a UTF-16 byte order mark, after decoding it).
private func leaks(_ marker: String, in bytes: [UInt8]) -> Bool {
    if bytes.firstRange(of: Array(marker.utf8)) != nil { return true }
    let utf16 = marker.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    if bytes.firstRange(of: utf16) != nil { return true }
    let utf16BE = marker.utf16.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }
    if bytes.firstRange(of: utf16BE) != nil { return true }
    var decoded = String(decoding: bytes, as: UTF8.self)
    if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
        let bigEndian = bytes[0] == 0xFE
        var units: [UInt16] = []
        for index in stride(from: 2, to: bytes.count - 1, by: 2) {
            let (first, second) = (UInt16(bytes[index]), UInt16(bytes[index + 1]))
            units.append(bigEndian ? first << 8 | second : second << 8 | first)
        }
        decoded = String(decoding: units, as: UTF16.self)
    }
    var text = decoded.replacing("<![CDATA[", with: "").replacing("]]>", with: "")
    for (entity, value) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'")] {
        text = text.replacing(entity, with: value)
    }
    text = text.replacing(/&#(x?)([0-9A-Fa-f]+);/) { match in
        UInt32(match.2, radix: match.1.isEmpty ? 10 : 16).flatMap(Unicode.Scalar.init).map { String($0) } ?? ""
    }
    text = text.replacing(/_x([0-9A-Fa-f]{4})_/) { match in
        UInt32(match.1, radix: 16).flatMap(Unicode.Scalar.init).map { String($0) } ?? ""
    }
    return text.contains(marker) || (text.removingPercentEncoding ?? "").contains(marker)
}

/// A written copy: same entries, same uncompressed sizes, no marker anywhere, the `keep` strings, a clean audit.
private func expectClean(
    _ outcome: Outcome, of fixture: Fixture, source: URL, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    guard case .written(let url, let report, let audit, _) = outcome else {
        Issue.record("\(fixture.name): not written: \(outcome)", sourceLocation: sourceLocation)
        return
    }
    #expect(report.l1.passed, "\(fixture.name)", sourceLocation: sourceLocation)
    let result = try #require(audit, "\(fixture.name): the audit did not run", sourceLocation: sourceLocation)
    #expect(result.failures.isEmpty, "\(fixture.name)", sourceLocation: sourceLocation)
    let before = try await entries(of: source)
    let after = try await entries(of: url)
    #expect(before.map(\.name) == after.map(\.name), "\(fixture.name)", sourceLocation: sourceLocation)
    #expect(before.map(\.bytes.count) == after.map(\.bytes.count), "\(fixture.name)", sourceLocation: sourceLocation)
    for marker in Set(fixture.markers.map(\.marker)).sorted() {
        for (name, bytes) in after where leaks(marker, in: bytes) {
            Issue.record("\(fixture.name): \(marker) is still in \(name)", sourceLocation: sourceLocation)
        }
    }
    let parts = Dictionary(after.map { ($0.name, $0.bytes) }, uniquingKeysWith: { first, _ in first })
    for keep in fixture.keep {
        #expect(
            (parts[keep.part] ?? []).firstRange(of: Array(keep.marker.utf8)) != nil,
            "\(fixture.name): \(keep.part) lost \(keep.marker)", sourceLocation: sourceLocation)
    }
}

// MARK: - the open workbooks of Tests/Corpus/public

private let corpusRoot = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")

private struct Book: Sendable, CustomTestStringConvertible {
    let path: String
    /// nil: written; otherwise the refusal of the plan.
    let refusal: String?
    var testDescription: String { path }
}

/// Every workbook of the folder (as `PublicCorpusGoldenTests`): written, or refused for the reason given.
private let books: [Book] = [
    Book(path: "calamine/cfb_difat_oom.xls", refusal: "notWritable"),  // not a ZIP (F-01 rejects it)
    Book(path: "calamine/chart_sheet_range.xlsx", refusal: nil),
    Book(path: "calamine/errors.xlsx", refusal: nil),
    Book(path: "calamine/issues.xlsb", refusal: "unsupportedFormat"),
    Book(path: "calamine/macro_sheets.xlsb", refusal: "unsupportedFormat"),
    Book(path: "calamine/password_protected.xlsx", refusal: "notWritable"),  // encrypted
    Book(path: "calamine/picture_richdata.xlsx", refusal: "opaqueContent"),  // rich values (review 0.2, В-1)
    Book(path: "calamine/pivots.xlsx", refusal: "opaqueContent"),  // DataMashup (Power Query) in UTF-16 custom XML
    Book(path: "calamine/too_small.xls", refusal: "notWritable"),
    Book(path: "calamine/vba.xlsm", refusal: "opaqueContent"),  // VBA
    Book(path: "calamine/zip_local_header_mismatch.xlsx", refusal: "notWritable"),  // damaged ZIP
    Book(path: "closedxml/Other/Cubes/CubeFromRange-Input.xlsx", refusal: "opaqueContent"),  // data model
    Book(path: "closedxml/Other/GoogleSheets/file1.xlsx", refusal: nil),
    Book(path: "closedxml/TryToLoad/AllShapes.xlsx", refusal: nil),
    Book(path: "closedxml/TryToLoad/DialogSheet.xlsx", refusal: nil),
    Book(path: "closedxml/TryToLoad/FileWithButton.xlsm", refusal: nil),
    Book(path: "poi/SampleSS.strict.xlsx", refusal: nil),
    Book(path: "poi/Simple.xlsb", refusal: "unsupportedFormat"),
    Book(path: "poi/SimpleStrict.xlsx", refusal: nil),
    Book(path: "poi/duplicate-filename.xlsx", refusal: "notWritable"),  // damaged ZIP
    Book(path: "poi/poc-shared-strings.xlsx", refusal: nil),
    Book(path: "poi/poc-xmlbomb.xlsx", refusal: "unreadable"),  // a DTD: refused by the plan, not at write
    Book(path: "poi/test.xltx", refusal: nil),
    Book(path: "poi/xmldsign/hello-world-signed.xlsx", refusal: "opaqueContent"),  // signature, thumbnail.wmf
]

@Suite struct AnonymizerCorpusTests {
    // MARK: F-07

    @Test(arguments: try fixtures().filter { $0.kind == "pos" })
    fileprivate func positiveFixtureIsCleanEverywhere(_ fixture: Fixture) async throws {
        let workspace = try Workspace()
        let source = Fixtures.url("F-07/\(fixture.name)")
        try await expectClean(try await anonymize(source, into: workspace), of: fixture, source: source)
    }

    @Test(arguments: try fixtures().filter { $0.kind == "neg" && $0.refusal != "outputIsSource" })
    fileprivate func negativeFixtureIsRefused(_ fixture: Fixture) async throws {
        let workspace = try Workspace()
        let source = Fixtures.url("F-07/\(fixture.name)")
        let outcome = try await anonymize(source, into: workspace, granted: [])
        switch (fixture.refusal, outcome) {
        case ("signedPackage", .refused(let code)):
            // the signature parts are opaque: the plan refuses before Execution asks for the confirmation
            #expect(code == "opaqueContent")
        case (let expected?, .refused(let code)):
            #expect(code == expected, "\(fixture.name)")
        default:
            Issue.record("\(fixture.name): \(outcome)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.folder.path).isEmpty)
        guard fixture.scrubs else { return }
        let scrubbed = try await anonymize(
            source, into: workspace, options: .init(scrubOpaque: true), granted: fixture.needsConfirm ? [] : [])
        if fixture.needsConfirm {
            guard case .failed(.confirmationMissing(let missing)) = scrubbed else {
                Issue.record("\(fixture.name): no confirmation asked: \(scrubbed)")
                return
            }
            #expect(missing == [.signedPackage])
            let confirmed = try await anonymize(
                source, into: workspace, options: .init(scrubOpaque: true), granted: [.signedPackage])
            try await expectClean(confirmed, of: fixture, source: source)
        } else {
            try await expectClean(scrubbed, of: fixture, source: source)
        }
    }

    @Test func replacedValuesAreCountedInTheOnePassOfTheWrite() async throws {
        let workspace = try Workspace()
        var counts: [String: ReplacedValues] = [:]
        for name in ["pos_cells.xlsx", "pos_formulas.xlsx", "pos_sheet_names.xlsx", "pos_links.xlsx"] {
            let outcome = try await anonymize(Fixtures.url("F-07/\(name)"), into: workspace)
            guard case .written(_, _, _, let values) = outcome else {
                Issue.record("\(name): not written")
                continue
            }
            counts[name] = values
        }
        #expect((counts["pos_cells.xlsx"]?.texts ?? 0) > 0)
        #expect((counts["pos_cells.xlsx"]?.numbers ?? 0) > 0)
        #expect((counts["pos_formulas.xlsx"]?.formulas ?? 0) > 0)
        #expect((counts["pos_sheet_names.xlsx"]?.names ?? 0) > 0)
        #expect((counts["pos_links.xlsx"]?.locations ?? 0) > 0)
        // the same run again gives the same counts: nothing is carried over between plans
        let repeated = try await anonymize(Fixtures.url("F-07/pos_cells.xlsx"), into: workspace)
        guard case .written(_, _, _, let again) = repeated else { return }
        #expect(again == counts["pos_cells.xlsx"])
    }

    /// A streamed part is rewritten again at every weaker level it needs (ADR-0002, item 8).
    @Test func aPartRewrittenAgainIsCountedOnce() throws {
        let xml = Array(
            ("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData><row>"
                + "<c><v>12</v></c><c><v>34</v></c></row></sheetData></worksheet>").utf8)
        let pseudonymizer = Pseudonymizer(key: key)
        var scanner = TagScan.Scanner()
        scanner.feed(xml[...])
        let plan = XMLPartPlan(
            family: .spreadsheet, attributeElements: Anonymizer.attributeElements(.spreadsheet, scanner.finish()))
        let outcome = ReplacedValuesOutcome()
        let rewriter = XMLPartRewriter(
            pseudonymizer: pseudonymizer, sheets: try SheetNameTable(pseudonymizer, names: ["Sheet1"]),
            sheetNames: ["sheet1"], limits: ReadLimits(), observer: nil, counts: outcome)
        for _ in 1...3 {
            try rewriter.rewrite(
                PartName(rawValue: "/xl/worksheets/sheet1.xml"), plan: plan, from: MemoryByteSource(xml),
                to: MemorySink())
        }
        #expect(outcome.result.numbers == 2)
        try rewriter.rewrite(
            PartName(rawValue: "/xl/worksheets/sheet2.xml"), plan: plan, from: MemoryByteSource(xml), to: MemorySink())
        #expect(outcome.result.numbers == 4)
    }

    /// A formula that cannot be written back token by token is replaced as text, but its error values stay: a private
    /// book lost three `#REF!` of its defined names, and `analyze` counts those names.
    @Test func errorValuesStayInAFormulaReplacedAsText() throws {
        let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        // a character reference longer than 12 bytes (valid XML): the value is not read character by character
        let formula = "Secretus!#REF!+#N/A&amp;\"Zqsecret&#x000000000041;\""
        let xml =
            "<workbook \(main)><definedNames><definedName name=\"N\">\(formula)</definedName>"
            + "</definedNames></workbook>"
        let pseudonymizer = Pseudonymizer(key: key)
        let table = try SheetNameTable(pseudonymizer, names: ["Sheet1"])
        var scanner = TagScan.Scanner()
        scanner.feed(Array(xml.utf8)[...])
        let plan = XMLPartPlan(
            family: .spreadsheet, attributeElements: Anonymizer.attributeElements(.spreadsheet, scanner.finish()))
        let rewriter = XMLPartRewriter(
            pseudonymizer: pseudonymizer, sheets: table, sheetNames: ["sheet1"], limits: ReadLimits(), observer: nil)
        let sink = MemorySink()
        try rewriter.rewrite(
            PartName(rawValue: "/xl/workbook.xml"), plan: plan, from: MemoryByteSource(Array(xml.utf8)), to: sink)
        let out = String(decoding: sink.bytes, as: UTF8.self)
        #expect(sink.bytes.count == xml.utf8.count)
        #expect(!out.contains("Secretus") && !out.contains("Zqsecret"))
        #expect(out.contains("#REF!+#N/A"))
    }

    /// Owner's decision of 20.12.2026: the driver's data of a DEVMODE is filled from the key, the public fields stay.
    @Test func devmodeDriverDataIsFilledAndPublicFieldsStay() throws {
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
        func utf16(_ text: String) -> [UInt8] {
            var bytes: [UInt8] = []
            for unit in text.utf16 { bytes += le16(Int(unit)) }
            return bytes
        }
        let name = utf16("\\\\srv\\Q4250")
        var original = name + [UInt8](repeating: 0, count: 64 - name.count)
        original += le16(0x0401) + le16(0x0600)  // dmSpecVersion, dmDriverVersion
        original += le16(220) + le16(120)  // dmSize, dmDriverExtra
        original += (72..<220).map { UInt8(truncatingIfNeeded: $0) }  // public fields: paper, orientation…
        let secret = utf16("Domain Users;CA_Confidential")
        original += secret
        original += [UInt8](repeating: 0x20, count: 120 - secret.count)
        original += [0xAA, 0xBB]  // after the driver data: kept as it is
        #expect(Devmode.driverExtra(original) == 220..<340)

        let pseudonymizer = Pseudonymizer(key: key)
        let sink = MemorySink()
        try Devmode.rewrite(
            PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), from: MemoryByteSource(original),
            to: sink, pseudonymizer: pseudonymizer)
        let result = sink.bytes
        #expect(result.count == original.count)
        #expect(result[64..<102] == original[64..<102] && result[166..<220] == original[166..<220])
        #expect(Devmode.formName(original) == 102..<166)
        #expect(result[340...] == original[340...])
        #expect(result[220..<340] != original[220..<340])
        #expect(result.firstRange(of: secret) == nil)
        #expect(result.prefix(64) != original.prefix(64))

        // a header that does not hold together leaves everything but the name as it is
        var broken = original
        broken.replaceSubrange(68..<70, with: le16(4_000))
        let brokenSink = MemorySink()
        try Devmode.rewrite(
            PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), from: MemoryByteSource(broken),
            to: brokenSink, pseudonymizer: pseudonymizer)
        #expect(Devmode.driverExtra(broken) == nil)
        #expect(brokenSink.bytes[64...] == broken[64...])
    }

    @Test func outputThatIsTheSourceIsRefusedAndTheSourceStays() async throws {
        let workspace = try Workspace()
        let source = workspace.folder.appending(path: "neg_out_is_source.xlsx")
        try FileManager.default.copyItem(at: Fixtures.url("F-07/neg_out_is_source.xlsx"), to: source)
        let link = workspace.folder.appending(path: "link.xlsx")
        try FileManager.default.linkItem(at: source, to: link)
        let original = try Data(contentsOf: source)
        for target in [source, link] {
            let outcome = try await anonymize(
                source, into: workspace, destination: .sibling(target, overwrite: true))
            guard case .failed(.targetIsSource) = outcome else {
                Issue.record("\(target.lastPathComponent): \(outcome)")
                continue
            }
        }
        #expect(try Data(contentsOf: source) == original)
    }

    // MARK: Tests/Corpus/public

    @Test func everyOpenWorkbookHasAnExpectation() throws {
        let extensions: Set<String> = ["xlsx", "xlsm", "xlsb", "xltx", "xltm", "xlam", "xls"]
        let base = corpusRoot.standardizedFileURL.path(percentEncoded: false)
        let walker = try #require(FileManager.default.enumerator(at: corpusRoot, includingPropertiesForKeys: nil))
        var found: [String] = []
        for case let url as URL in walker where extensions.contains(url.pathExtension.lowercased()) {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            found.append(String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        #expect(found.sorted() == books.map(\.path).sorted())
    }

    @Test(arguments: books)
    fileprivate func openWorkbook(_ book: Book) async throws {
        let workspace = try Workspace()
        let source = corpusRoot.appending(path: book.path)
        let outcome = try await anonymize(source, into: workspace)
        switch (book.refusal, outcome) {
        case (nil, .written(_, let report, let audit, _)):
            #expect(report.l1.passed)
            let result = try #require(audit, "the audit did not run")
            #expect(result.failures.isEmpty)
            #expect(!result.sampled)
            let before = try await entries(of: source)
            let after = try await entries(of: report.target)
            #expect(before.map(\.name) == after.map(\.name))
            #expect(before.map(\.bytes.count) == after.map(\.bytes.count))
        case (let expected?, .refused(let code)):
            #expect(code == expected)
        default:
            Issue.record("expected \(book.refusal ?? "written"), got \(outcome)")
        }
    }
}
