import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// Parts the write cannot edit, or the check of the copy cannot read: the operation that needs them is not offered,
// says why, and everything else of the plan is written. Each of these books used to lose the whole optimization.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Written {
    let offered: [String]
    /// Code and the literal argument: "PKG-003.partUnreadable malformed".
    let reasons: [String]
}

/// Everything the modules offer, selected, confirmed and written.
private func writeAll(
    _ source: URL, with optimizers: [any Optimizer] = ModuleCatalog.optimizers03
) async throws -> Written {
    let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    var opportunities: [OptimizationOpportunity] = []
    var reasons: [String] = []
    for optimizer in optimizers {
        let output = try await optimizer.propose(package, context: context)
        opportunities += output.opportunities
        for finding in output.findings where !finding.code.rawValue.hasPrefix("PKG-001") {
            let literal = finding.message.arguments.lazy.compactMap { argument -> String? in
                if case .literal(let text) = argument { text } else { nil }
            }.first
            let reason = "\(finding.code.rawValue) \(literal ?? "")"
            if !reasons.contains(reason) { reasons.append(reason) }
        }
    }
    let target = FileManager.default.temporaryDirectory.appending(
        path: "\(UUID().uuidString).\(source.pathExtension)")
    defer { try? FileManager.default.removeItem(at: target) }
    let report = try await Executor.execute(
        ExecutionRequest(
            plan: try Planner(policy: context.policy, opportunities: opportunities)
                .plan(selection: Set(opportunities.map(\.id))),
            granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false), source: source),
        source: gate, progress: NoExecutionProgress())
    #expect(report.l1.passed)
    #expect(report.l2?.passed ?? true)
    return Written(offered: opportunities.map(\.id.rawValue).sorted(), reasons: reasons.sorted())
}

/// The parts of a fixture, for the test to change; stored in the new file, so PKG-001 has nothing to do in it.
private func parts(of fixture: String) async throws -> [String: [UInt8]] {
    let gate = await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: SilentLog())
    let package = try #require(gate.package)
    let context = try #require(gate.context)
    var found: [String: [UInt8]] = [:]
    for part in context.index.parts {
        let stream = try package.stream(part)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
            bytes += buffer[..<count]
        }
        found[String(part.rawValue.dropFirst())] = bytes
    }
    return found
}

private func writeAll(
    _ fixture: String, with optimizers: [any Optimizer] = ModuleCatalog.optimizers03,
    _ change: (inout [String: [UInt8]]) throws -> Void
) async throws -> Written {
    var parts = try await parts(of: fixture)
    try change(&parts)
    let entries = parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) }
    return try await withFile(zip(entries), extension: "xlsx") { try await writeAll($0, with: optimizers) }
}

private let types = "[Content_Types].xml"
private let sheet = "xl/worksheets/sheet1.xml"

extension [String: [UInt8]] {
    fileprivate mutating func replace(_ old: String, with new: String, in part: String) throws {
        let text = String(decoding: try #require(self[part]), as: UTF8.self)
        try #require(text.contains(old))
        self[part] = Array(text.replacing(old, with: new).utf8)
    }

    fileprivate mutating func encodeAsUTF16(_ part: String) throws {
        try replace("encoding=\"UTF-8\"", with: "encoding=\"UTF-16\"", in: part)
        let text = String(decoding: try #require(self[part]), as: UTF8.self)
        self[part] = [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    /// The `Override` of `part` a second time.
    fileprivate mutating func repeatOverride(of part: String) throws {
        let text = String(decoding: try #require(self[types]), as: UTF8.self)
        let start = try #require(text.range(of: "<Override PartName=\"/\(part)\""))
        let end = try #require(text[start.upperBound...].range(of: "/>"))
        let element = String(text[start.lowerBound..<end.upperBound])
        try replace(element, with: element + element, in: types)
    }
}

@Suite struct UneditablePartsTests {
    @Test(arguments: [
        ("META-001/neg_printer_settings_utf16.xlsx", "META-001.printerSettingsPresent unsupportedEncoding"),
        ("META-001/neg_printer_settings_in_cell.xlsx", "META-001.printerSettingsPresent referencedOutsidePageSetup"),
        (
            "META-001/neg_printer_settings_in_cell_and_page.xlsx",
            "META-001.printerSettingsPresent referencedOutsidePageSetup"
        ),
        ("PKG-003/neg_relationship_used.xlsx", "PKG-003.relationshipUsed "),
        ("PKG-003/neg_override_repeated.xlsx", "PKG-003.partUnreadable repeatedOverride"),
        ("RANGE-001/neg_styles_utf16.xlsx", "A-05.partUnreadable unsupportedEncoding"),
        ("RANGE-001/neg_styles_relationship_repeated.xlsx", "A-05.partUnreadable repeatedRelationship"),
    ])
    func theRestIsWritten(_ fixture: String, _ reason: String) async throws {
        let written = try await writeAll(Fixtures.url(fixture))
        #expect(written.offered == ["PKG-001"])
        #expect(written.reasons == [reason])
    }

    /// The list would be cut whole and the comment with it. The part is sound, and the reason must not say otherwise.
    @Test func aCommentAmongTheNamesIsNotDamage() async throws {
        var parts = try await parts(of: "NAME-001/pos_groups_all.xlsx")
        try parts.replace("<definedNames>", with: "<definedNames><!-- x -->", in: "xl/workbook.xml")
        let entries = parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) }
        let names = try await withFile(zip(entries), extension: "xlsx") { try await NamesSource($0).names }
        #expect(names.opportunities.isEmpty)
        let finding = try #require(names.findings.first { $0.code.rawValue == "NAME-001.partUnreadable" })
        #expect(finding.message.arguments.last == .literal("unexpectedMarkup"))
    }

    /// The check of the copy reads the properties of the document to their end, and so does the module: the damage
    /// may stand past the root. The names used to be offered and the whole copy refused.
    @Test(arguments: ["docProps/app.xml", "docProps/core.xml"], [true, false])
    func namesWithUnreadableProperties(_ part: String, inTheRoot: Bool) async throws {
        let isApp = part.hasSuffix("app.xml")
        let main = "http://schemas.openxmlformats.org/"
        let root = isApp ? "Properties" : "cp:coreProperties"
        let namespace =
            isApp
            ? "xmlns=\"\(main)officeDocument/2006/extended-properties\""
            : "xmlns:cp=\"\(main)package/2006/metadata/core-properties\""
        let child = isApp ? "TitlesOfParts" : "cp:keywords"
        func book(_ attributes: String) async throws -> Written {
            try await writeAll("NAME-001/pos_groups_all.xlsx", with: ModuleCatalog.optimizers05) {
                let (first, second) = inTheRoot ? (attributes, "") : ("", attributes)
                $0[part] = Array("<\(root) \(namespace)\(first)><\(child)\(second)/></\(root)>".utf8)
                try $0.replace(
                    "</Types>",
                    with: "<Override PartName=\"/\(part)\" ContentType=\"application/"
                        + "vnd.openxmlformats-\(isApp ? "officedocument.extended" : "package.core")-properties+xml\"/>"
                        + "</Types>", in: types)
            }
        }
        #expect(try await book("").offered.contains { $0.hasPrefix("NAME-001") })
        let bad = try await book((0...1_000).map { " a\($0)=\"\"" }.joined())
        #expect(!bad.offered.contains { $0.hasPrefix("NAME-001") || $0.hasPrefix("LINK-001") })
        #expect(bad.reasons.contains { $0.hasPrefix("NAME-001.unreadablePart") }, "\(bad.reasons)")
    }

    @Test(arguments: [types, "xl/_rels/workbook.xml.rels"])
    func calcChainWithAPackagePartInUTF16(_ part: String) async throws {
        let written = try await writeAll("PKG-003/pos_calcchain.xlsx") { try $0.encodeAsUTF16(part) }
        #expect(!written.offered.contains("PKG-003"))
        #expect(written.reasons == ["PKG-003.partUnreadable unsupportedEncoding"])
    }

    /// Nothing has to be cut from `[Content_Types].xml` then, whatever its encoding.
    @Test func calcChainWithoutAnOverride() async throws {
        let written = try await writeAll("PKG-003/pos_calcchain_no_override.xlsx") { try $0.encodeAsUTF16(types) }
        #expect(written.offered.contains("PKG-003"))
        #expect(written.reasons == [])
    }

    /// The workbook of an .xlsb names its relationships in strings: length, then UTF-16LE.
    @Test(arguments: [("rId2", false), ("rId22", true)])
    func calcChainNamedInABinaryWorkbook(_ id: String, _ offered: Bool) async throws {
        var parts = try await parts(of: "PKG-003/pos_calcchain.xlsb")
        let units: [UInt8] = id.utf8.flatMap { [$0, UInt8(0)] }
        let string = [UInt8(id.utf8.count), 0, 0, 0] + units
        // a record of an unknown type (0x0FFF) at the end
        let record: [UInt8] = [0xFF, 0x1F, UInt8(string.count)] + string
        parts["xl/workbook.bin", default: []] += record
        let entries = parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) }
        let written = try await withFile(zip(entries), extension: "xlsb") { try await writeAll($0) }
        #expect(written.offered.contains("PKG-003") == offered)
        #expect(written.reasons.contains("PKG-003.relationshipUsed ") != offered)
    }

    /// A plan that forgets the `pageSetup` inside a cell, as META-001 once did: L1 alone keeps the file from being
    /// written, though no byte of the sheet changes and L2 has nothing to do.
    @Test func l1StopsAPlanThatLeavesAReference() async throws {
        let source = Fixtures.url("META-001/neg_printer_settings_in_cell.xlsx")
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        let printer = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
        func cut(_ part: String, _ selector: ElementSelector) -> PartChange {
            PartChange(
                part: PartName(rawValue: part),
                action: .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)]))
        }
        let forged = OptimizationOpportunity(
            id: OpportunityID(rawValue: "META-001.printerSettings"), risk: .medium,
            confirmations: [.printerSettingsReset],
            changeSet: ChangeSet([
                PartChange(part: printer, action: .delete),
                cut("/xl/worksheets/_rels/sheet1.xml.rels", .relationship(id: "rId1")),
                cut("/[Content_Types].xml", .contentTypeOverride(part: printer)),
            ]))
        let target = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        defer { try? FileManager.default.removeItem(at: target) }
        let plan = try Planner(policy: gate.policy, opportunities: [forged]).plan(selection: [forged.id])
        let sheet = ObjectRef.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))
        do {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: source),
                source: gate, progress: NoExecutionProgress())
            Issue.record("the copy was written")
        } catch ExecutionError.validationFailed(let report) {
            #expect(report.failures == [L1Failure(.opcIntegrity, .removedIdReferenced, subjects: [sheet])])
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    /// The repeated elements are of parts the operation does not touch.
    @Test func repeatsElsewhereDoNotMatter() async throws {
        let written = try await writeAll("PKG-003/pos_calcchain.xlsx") {
            try $0.repeatOverride(of: "docProps/app.xml")
            let sheetLink = "<Relationship Id=\"rId9\" Type=\"urn:example\" TargetMode=\"External\" Target=\"urn:x\"/>"
            try $0.replace("</Relationships>", with: sheetLink + sheetLink + "</Relationships>", in: workbookLinks)
        }
        #expect(written.offered.contains("PKG-003"))
        #expect(written.reasons == [])
    }
    private var workbookLinks: String { "xl/_rels/workbook.xml.rels" }

    @Test func thumbnail() async throws {
        let fixture = "META-001/pos_thumbnail_override.xlsx"
        let twice = try await writeAll(fixture) { try $0.repeatOverride(of: "docProps/thumbnail.wmf") }
        #expect(!twice.offered.contains("META-001.thumbnail"))
        #expect(twice.reasons == ["META-001.partUnreadable repeatedOverride"])
        let links = try await writeAll(fixture) { try $0.encodeAsUTF16("_rels/.rels") }
        #expect(!links.offered.contains("META-001.thumbnail"))
        #expect(links.reasons == ["META-001.partUnreadable unsupportedEncoding"])
    }

    @Test func printerSettings() async throws {
        let fixture = "META-001/pos_printer_settings.xlsx"
        let id = "META-001.printerSettings"
        let twice = try await writeAll(fixture) {
            try $0.repeatOverride(of: "xl/printerSettings/printerSettings1.bin")
        }
        #expect(!twice.offered.contains(id))
        #expect(twice.reasons == ["META-001.printerSettingsPresent repeatedOverride"])
        for part in [types, "xl/worksheets/_rels/sheet1.xml.rels"] {
            let written = try await writeAll(fixture) { try $0.encodeAsUTF16(part) }
            #expect(!written.offered.contains(id), "\(part)")
            #expect(written.reasons == ["META-001.printerSettingsPresent packagePart"], "\(part)")
        }
        // the sheet does not name the part: nothing has to be cut from it
        let unnamed = try await writeAll(fixture) {
            try $0.replace(" r:id=\"rId1\"", with: "", in: sheet)
            try $0.encodeAsUTF16(sheet)
        }
        #expect(unnamed.offered.contains(id))
        #expect(!unnamed.reasons.contains { $0.hasPrefix("META-001") })
    }

    /// One bad `Override` or sheet does not keep the printer settings of the others.
    @Test func printerSettingsOneByOne() async throws {
        let written = try await writeAll("META-001/pos_printer_settings_layout.xlsx") {
            try $0.repeatOverride(of: "xl/printerSettings/printerSettings2.bin")
        }
        #expect(written.offered.contains("META-001.printerSettings"))
        #expect(written.reasons == ["META-001.printerSettingsPresent repeatedOverride"])
    }

    /// Two prefixes of one namespace, one value: which of the attributes to cut cannot be told.
    @Test func ambiguousPageSetup() async throws {
        let written = try await writeAll("META-001/pos_printer_settings.xlsx") {
            try $0.replace(
                "<pageSetup ", with: "<pageSetup xmlns:q=\"urn:example\" q:id=\"rId1\" ", in: sheet)
        }
        #expect(!written.offered.contains("META-001.printerSettings"))
        #expect(written.reasons == ["META-001.printerSettingsPresent unreadableSheet"])
    }

    /// L2 stops at a rule of a pivot table without a priority; RANGE-003 knew that, RANGE-001 did not.
    /// A pivot table behind a relationship of another type is one all the same, for L2 and for the module.
    @Test(arguments: ["pivotTable", "x"])
    func pivotRuleWithoutAPriority(type: String) async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        func book(_ rule: String) async throws -> Written {
            try await writeAll("RANGE-001/pos_tail_rows.xlsx") {
                $0["xl/pivotTables/pivotTable1.xml"] = Array(
                    ("<pivotTableDefinition xmlns=\"\(main)\"><location ref=\"A1:B2\"/><conditionalFormats>"
                        + "<conditionalFormat\(rule)/></conditionalFormats></pivotTableDefinition>").utf8)
                $0["xl/worksheets/_rels/sheet1.xml.rels"] = Array(
                    ("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                        + "<Relationship Id=\"rId1\" Type=\"\(office)/\(type)\" "
                        + "Target=\"../pivotTables/pivotTable1.xml\"/></Relationships>").utf8)
            }
        }
        #expect(try await book(" priority=\"1\"").offered.contains("RANGE-001"))
        let bad = try await book("")
        #expect(!bad.offered.contains("RANGE-001"))
        #expect(bad.reasons == ["RANGE-001.unreadableSheet "])
    }
}

/// Many relationships to one part: the modules ask about the part once, not once per relationship.
@Suite struct RepeatedRelationshipTests {
    private static let count = 3_000

    struct Row: Sendable, CustomTestStringConvertible {
        let fixture: String
        let rels: String
        let type: String
        let operation: String
        var testDescription: String { operation }
    }

    static let rows = [
        Row(
            fixture: "META-001/pos_printer_settings.xlsx", rels: "xl/worksheets/_rels/sheet1.xml.rels",
            type: "printerSettings", operation: "META-001.printerSettings"),
        Row(
            fixture: "META-001/pos_thumbnail.xlsx", rels: "_rels/.rels", type: "thumbnail",
            operation: "META-001.thumbnail"),
        Row(
            fixture: "PKG-003/pos_calcchain.xlsx", rels: "xl/_rels/workbook.xml.rels", type: "calcChain",
            operation: "PKG-003"),
    ]

    /// `rename` gives every repeat an id of its own.
    private func book(_ row: Row, rename: Bool) async throws -> [UInt8] {
        var parts = try await parts(of: row.fixture)
        let text = String(decoding: try #require(parts[row.rels]), as: UTF8.self)
        let pattern = try Regex("<Relationship [^<>]*/\(row.type)\"[^<>]*/>")
        let match = try #require(text.firstMatch(of: pattern))
        let one = String(text[match.range])
        let id = try #require(one.firstMatch(of: /Id="[^"]*"/)).range
        let (head, tail) = (one[..<id.lowerBound], one[id.upperBound...])
        let repeats = (1..<Self.count).map { rename ? "\(head)Id=\"many\($0)\"\(tail)" : one }
        parts[row.rels] = Array(text.replacingCharacters(in: match.range, with: one + repeats.joined()).utf8)
        return zip(parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) })
    }

    private func propose(
        _ data: [UInt8], _ body: @Sendable (any ReadOnlyPackage, AnalysisContext) async throws -> Void
    ) async throws {
        try await withFile(data, extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            try await body(try #require(gate.package), try #require(gate.context))
        }
    }

    @Test(arguments: rows, [false, true])
    func areJudgedOnce(row: Row, rename: Bool) async throws {
        try await propose(try await book(row, rename: rename)) { package, context in
            let clock = ContinuousClock()
            let started = clock.now
            var offered: [String] = []
            for optimizer in [any Optimizer](arrayLiteral: CalcChainOptimizer(), MetadataOptimizer()) {
                offered += try await optimizer.propose(package, context: context).opportunities.map(\.id.rawValue)
            }
            #expect(!offered.contains(row.operation))
            // hundredths of a second; one pass over the repeats for each of them took three seconds
            #expect(clock.now - started < .seconds(1))
        }
    }

    /// Nothing is wrong with such a book: every sheet has the same printer settings.
    @Test func onePartForManySheets() async throws {
        let sheets = 2...2_000
        var parts = try await parts(of: "META-001/pos_printer_settings.xlsx")
        let rels = "xl/worksheets/_rels/sheet1.xml.rels"
        let (sheetBody, relsBody) = (try #require(parts[sheet]), try #require(parts[rels]))
        for number in sheets {
            parts["xl/worksheets/sheet\(number).xml"] = sheetBody
            parts["xl/worksheets/_rels/sheet\(number).xml.rels"] = relsBody
        }
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        func add(_ part: String, before end: String, _ element: (Int) -> String) throws {
            try parts.replace(end, with: sheets.map(element).joined() + end, in: part)
        }
        try add("xl/workbook.xml", before: "</sheets>") {
            "<sheet xmlns:q=\"\(office)\" name=\"Many\($0)\" sheetId=\"\($0 + 100)\" q:id=\"many\($0)\"/>"
        }
        try add("xl/_rels/workbook.xml.rels", before: "</Relationships>") {
            "<Relationship Id=\"many\($0)\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet\($0).xml\"/>"
        }
        try add(types, before: "</Types>") {
            "<Override PartName=\"/xl/worksheets/sheet\($0).xml\" ContentType="
                + "\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        }
        let data = zip(parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) })
        try await propose(data) { package, context in
            #expect(context.graph.relationships.count { $0.kind.rawValue == "printerSettings" } == sheets.upperBound)
            let clock = ContinuousClock()
            let started = clock.now
            let output = try await MetadataOptimizer().propose(package, context: context)
            #expect(clock.now - started < .seconds(1))
            #expect(!output.opportunities.contains { $0.id.rawValue == "META-001.printerSettings" })
            // one part, one finding, however many sheets lead to it
            #expect(output.findings.count { $0.code.rawValue == "META-001.printerSettingsPresent" } == 1)
        }
    }

    /// The walk itself, past the check at the start of the module.
    @Test func canBeCancelled() async throws {
        try await propose(try await book(Self.rows[0], rename: true)) { package, context in
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await PrinterSettingsProposal.make(
                    package, context: context, overrides: [:], declined: [],
                    factory: FindingFactory(module: MetadataOptimizer.moduleID))
            }
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
    }
}
