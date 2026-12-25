import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L1 (design 2.2, section 5.2): for every check, a damaged result it catches and the correct result it passes.
// Results are built here, not by `ZipWriter` (T5): the builder below writes the same header bytes for the same
// fields, so an entry left alone is the source's byte for byte, as the writer must keep it.

// MARK: - A ZIP builder with control over every field

private struct Entry {
    var name: String
    var content: [UInt8]
    var data: [UInt8]  // as stored
    var method: UInt16 = 8
    var descriptor = false
    var time: UInt16 = 0x6000
    var localTime: UInt16?  // a local header that disagrees with the directory in a field nobody checks
    var crc: UInt32
    var localCRC: UInt32?
    var externalAttributes: UInt32 = 0
    var versionNeeded: UInt16 = 20
    var optionBits: UInt16 = 0  // general purpose bits 1–2: the level of a deflate stream
    var zip64Offset = false  // the offset moves into a ZIP64 extra of the directory record
    var gapBefore: [UInt8] = []  // bytes that belong to no entry

    /// Deflated as stored blocks inside deflate: valid, larger than its content, so recompression gains.
    static func poor(_ name: String, _ text: String, descriptor: Bool = false) -> Entry {
        let content = Array(text.utf8)
        var data: [UInt8] = []
        var rest = content[...]
        repeat {
            let block = rest.prefix(0xFFFF)
            rest = rest.dropFirst(block.count)
            let length = UInt16(block.count)
            data += [rest.isEmpty ? 1 : 0, UInt8(length & 0xFF), UInt8(length >> 8)]
            data += [UInt8(~length & 0xFF), UInt8(~length >> 8)] + block
        } while !rest.isEmpty
        return Entry(name: name, content: content, data: data, descriptor: descriptor, crc: checksum(content))
    }

    /// For the tests of the header: a switch by key path, so that one loop covers both damages.
    var versionNeededTo10: Bool {
        get { versionNeeded == 10 }
        set { if newValue { versionNeeded = 10 } }
    }

    var optionBitsSet: Bool {
        get { optionBits != 0 }
        set { if newValue { optionBits = 0x6 } }
    }

    static func stored(_ name: String, _ bytes: [UInt8]) -> Entry {
        Entry(name: name, content: bytes, data: bytes, method: 0, crc: checksum(bytes))
    }

    /// What the writer does to a replaced entry: new deflate, no descriptor.
    mutating func recompress() {
        data = content.withUnsafeBytes { Deflater.compress($0) }
        descriptor = false
    }

    mutating func edit(_ text: String) {
        content = Array(text.utf8)
        crc = Self.checksum(content)
        method = 8
        recompress()
    }

    /// Replaces `old` once in the content and recompresses.
    mutating func cut(_ old: String) {
        let text = String(decoding: content, as: UTF8.self)
        precondition(text.contains(old), "\(old) is not in \(name)")
        edit(text.replacing(old, with: "", maxReplacements: 1))
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        UInt32(truncatingIfNeeded: crc32(bytes))
    }
}

private func little(_ value: UInt64, _ width: Int) -> [UInt8] {
    (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// Local entries in `physical` order (indices of `entries`), the directory in the order of `entries`.
private func archive(_ entries: [Entry], physical: [Int]? = nil) -> [UInt8] {
    var out: [UInt8] = []
    var offsets = [Int](repeating: 0, count: entries.count)
    for position in physical ?? Array(entries.indices) {
        let entry = entries[position]
        out += entry.gapBefore
        offsets[position] = out.count
        let name = Array(entry.name.utf8)
        let flags = UInt64((entry.descriptor ? 8 : 0) | entry.optionBits)
        let crc = entry.descriptor ? 0 : UInt64(entry.localCRC ?? entry.crc)
        let compressed = entry.descriptor ? 0 : UInt64(entry.data.count)
        let size = entry.descriptor ? 0 : UInt64(entry.content.count)
        out +=
            little(0x0403_4b50, 4) + little(UInt64(entry.versionNeeded), 2) + little(flags, 2)
            + little(UInt64(entry.method), 2)
        out += little(UInt64(entry.localTime ?? entry.time), 2) + little(0x5A21, 2)
        out += little(crc, 4) + little(compressed, 4) + little(size, 4)
        out += little(UInt64(name.count), 2) + little(0, 2) + name + entry.data
        if entry.descriptor {
            out += little(0x0807_4b50, 4) + little(UInt64(entry.crc), 4)
            out += little(UInt64(entry.data.count), 4) + little(UInt64(entry.content.count), 4)
        }
    }
    let directoryOffset = out.count
    for (position, entry) in entries.enumerated() {
        let name = Array(entry.name.utf8)
        let extra = entry.zip64Offset ? little(1, 2) + little(8, 2) + little(UInt64(offsets[position]), 8) : []
        out += little(0x0201_4b50, 4) + little(20, 2) + little(UInt64(entry.versionNeeded), 2)
        out += little(UInt64((entry.descriptor ? 8 : 0) | entry.optionBits), 2)
        out += little(UInt64(entry.method), 2) + little(UInt64(entry.time), 2) + little(0x5A21, 2)
        out += little(UInt64(entry.crc), 4) + little(UInt64(entry.data.count), 4)
        out += little(UInt64(entry.content.count), 4) + little(UInt64(name.count), 2)
        out += little(UInt64(extra.count), 2) + little(0, 2) + little(0, 2) + little(0, 2)
        out += little(UInt64(entry.externalAttributes), 4)
        out += little(entry.zip64Offset ? 0xFFFF_FFFF : UInt64(offsets[position]), 4) + name + extra
    }
    let directorySize = out.count - directoryOffset
    out += little(0x0605_4b50, 4) + little(0, 4) + little(UInt64(entries.count), 2)
    out += little(UInt64(entries.count), 2) + little(UInt64(directorySize), 4)
    out += little(UInt64(directoryOffset), 4) + little(0, 2)
    return out
}

// MARK: - The workbook and its plan

private let main = "http://schemas.openxmlformats.org/"
private let relationshipsNS = "\(main)officeDocument/2006/relationships"
private let sheetNS = "\(main)spreadsheetml/2006/main"

private func rels(_ items: [(id: String, type: String, target: String)]) -> String {
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        + "<Relationships xmlns=\"\(main)package/2006/relationships\">"
        + items.map { "<Relationship Id=\"\($0.id)\" Type=\"\(relationshipsNS)/\($0.type)\" Target=\"\($0.target)\"/>" }
        .joined()
        + "</Relationships>"
}

private func override(_ part: String, _ type: String) -> String {
    "<Override PartName=\"\(part)\" ContentType=\"application/vnd.openxmlformats-officedocument.\(type)\"/>"
}

private let calcChainOverride = override("/xl/calcChain.xml", "spreadsheetml.calcChain+xml")
private let printerOverride = override(
    "/xl/printerSettings/printerSettings1.bin", "spreadsheetml.printerSettings")
private let mainOverride = override("/xl/workbook.xml", "spreadsheetml.sheet.main+xml")
private let calcChainRelationship =
    "<Relationship Id=\"rId2\" Type=\"\(relationshipsNS)/calcChain\" Target=\"calcChain.xml\"/>"
private let printerRelationship =
    "<Relationship Id=\"rId1\" Type=\"\(relationshipsNS)/printerSettings\" "
    + "Target=\"../printerSettings/printerSettings1.bin\"/>"

private func sheet(extra: String = "", rows extraRows: String = "") -> String {
    let rows = (1...60).map { "<row r=\"\($0)\"><c r=\"A\($0)\"><v>\($0)</v></c></row>" }.joined() + extraRows
    return "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        + "<worksheet xmlns=\"\(sheetNS)\" xmlns:r=\"\(relationshipsNS)\"><sheetData>\(rows)</sheetData>"
        + "<pageSetup orientation=\"landscape\" r:id=\"rId1\"/>\(extra)</worksheet>"
}

/// Ten entries: a directory, two with data descriptors, deflate that recompression beats, a stored binary.
private func sourceEntries(sheetExtra: String = "", sheetRows: String = "") -> [Entry] {
    [
        .poor(
            "[Content_Types].xml",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<Types xmlns=\"\(main)package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + mainOverride + override("/xl/worksheets/sheet1.xml", "spreadsheetml.worksheet+xml")
                + calcChainOverride + printerOverride + override("/docProps/app.xml", "extended-properties+xml")
                + "</Types>"),
        .poor(
            "_rels/.rels",
            rels([("rId1", "officeDocument", "xl/workbook.xml"), ("rId2", "extended-properties", "docProps/app.xml")])),
        .poor(
            "docProps/app.xml",
            "<Properties xmlns=\"\(main)officeDocument/2006/extended-properties\">"
                + "<Application>Microsoft Excel</Application></Properties>",
            descriptor: true),
        .stored("xl/", []),
        .poor(
            "xl/workbook.xml",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
                + "<workbook xmlns=\"\(sheetNS)\" xmlns:r=\"\(relationshipsNS)\"><sheets>"
                + "<sheet name=\"Sheet1\" sheetId=\"1\" r:id=\"rId1\"/></sheets><calcPr calcId=\"191029\"/></workbook>",
            descriptor: true),
        .poor(
            "xl/_rels/workbook.xml.rels",
            rels([("rId1", "worksheet", "worksheets/sheet1.xml"), ("rId2", "calcChain", "calcChain.xml")])),
        .poor("xl/worksheets/sheet1.xml", sheet(extra: sheetExtra, rows: sheetRows)),
        .poor(
            "xl/worksheets/_rels/sheet1.xml.rels",
            rels([("rId1", "printerSettings", "../printerSettings/printerSettings1.bin")])),
        .stored("xl/printerSettings/printerSettings1.bin", Array(repeating: 7, count: 64)),
        .poor("xl/calcChain.xml", "<calcChain xmlns=\"\(sheetNS)\"><c r=\"A1\" i=\"1\"/></calcChain>"),
    ]
}

private enum Name {
    static let contentTypes = 0, rootRels = 1, app = 2, folder = 3, workbook = 4, workbookRels = 5, sheet = 6
    static let sheetRels = 7, printer = 8, calcChain = 9
}

private func part(_ name: String) -> PartName { PartName(rawValue: name) }
private func subject(_ name: String) -> ObjectRef { .part(part(name)) }

private func edit(_ name: String, _ edits: [XMLEdit]) -> PartChange {
    PartChange(part: part(name), action: .edit(edits))
}

private func removing(_ selector: ElementSelector) -> XMLEdit {
    XMLEdit(selector: selector, removal: .element, expectedMatches: 1)
}

private let rId = XMLName(.officeRelationships, "id")

/// A cut no operation needs: the part it is about stays, or it was no part at all.
private struct ForgedCut: Sendable, CustomTestStringConvertible {
    static let link =
        "<Relationship Id=\"rId9\" Type=\"\(relationshipsNS)/hyperlink\" Target=\"https://example.com/\" "
        + "TargetMode=\"External\"/>"

    let testDescription: String
    let entry: Int
    let text: String
    let selector: ElementSelector
    var removal = Removal.element
    /// All that L1 finds: before this check, nothing in the first three cases.
    var failures = 1

    static let all = [
        ForgedCut(
            testDescription: "external link", entry: Name.workbookRels, text: link, selector: .relationship(id: "rId9")),
        ForgedCut(
            testDescription: "Override of a part that stays", entry: Name.contentTypes,
            text: override("/docProps/app.xml", "extended-properties+xml"),
            selector: .contentTypeOverride(part: part("/docProps/app.xml"))),
        ForgedCut(
            testDescription: "r:id of a relationship that stays", entry: Name.sheet, text: " r:id=\"rId1\"",
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(rId)),
        ForgedCut(
            testDescription: "orientation of the page", entry: Name.sheet, text: " orientation=\"landscape\"",
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(nil, "orientation")),
            failures: 2),
    ]
}

/// PKG-001, PKG-003 and META-001.printerSettings as the techcards describe them.
private let opportunities: [OptimizationOpportunity] = [
    OptimizationOpportunity(
        id: OpportunityID(rawValue: "PKG-001"), risk: .low,
        changeSet: ChangeSet(
            [
                "/[Content_Types].xml", "/xl/workbook.xml", "/xl/_rels/workbook.xml.rels", "/xl/worksheets/sheet1.xml",
                "/xl/calcChain.xml",
            ].map { PartChange(part: part($0), action: .recompressIfSmaller) })),
    OptimizationOpportunity(
        id: OpportunityID(rawValue: "PKG-003"), risk: .low,
        changeSet: ChangeSet([
            PartChange(part: part("/xl/calcChain.xml"), action: .delete),
            edit("/xl/_rels/workbook.xml.rels", [removing(.relationship(id: "rId2"))]),
            edit("/[Content_Types].xml", [removing(.contentTypeOverride(part: part("/xl/calcChain.xml")))]),
        ])),
    OptimizationOpportunity(
        id: OpportunityID(rawValue: "META-001.printerSettings"), risk: .medium,
        confirmations: [.printerSettingsReset],
        changeSet: ChangeSet([
            PartChange(part: part("/xl/printerSettings/printerSettings1.bin"), action: .delete),
            edit("/xl/worksheets/_rels/sheet1.xml.rels", [removing(.relationship(id: "rId1"))]),
            edit(
                "/[Content_Types].xml",
                [removing(.contentTypeOverride(part: part("/xl/printerSettings/printerSettings1.bin")))]),
            edit(
                "/xl/worksheets/sheet1.xml",
                [XMLEdit(selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(rId), expectedMatches: 1)]
            ),
        ])),
]

/// What a correct writer makes of `sourceEntries()` under the whole plan above.
private func correctResult(_ source: [Entry] = sourceEntries()) -> [Entry] {
    var entries = source
    entries[Name.contentTypes].cut(calcChainOverride)
    entries[Name.contentTypes].cut(printerOverride)
    entries[Name.workbook].recompress()
    entries[Name.workbookRels].cut(calcChainRelationship)
    entries[Name.sheet].cut(" r:id=\"rId1\"")
    entries[Name.sheetRels].cut(printerRelationship)
    entries.remove(at: Name.calcChain)
    entries.remove(at: Name.printer)
    return entries
}

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func temporaryFile(_ bytes: [UInt8], extension pathExtension: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1-\(UUID().uuidString).\(pathExtension)")
    try Data(bytes).write(to: url)
    return url
}

private func hex(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: Data(bytes)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

/// Preflight of the source, the plan of `selected` (all by default), L1 of `result`.
private func validate(
    source: [Entry] = sourceEntries(), result: [UInt8], offered: [OptimizationOpportunity] = opportunities,
    digest: String? = nil, beforeValidation: (URL) throws -> Void = { _ in }
) async throws -> L1Report {
    let sourceBytes = archive(source)
    let sourceURL = try temporaryFile(sourceBytes, extension: "xlsx")
    let resultURL = try temporaryFile(result, extension: "tmp")
    defer {
        try? FileManager.default.removeItem(at: sourceURL)
        try? FileManager.default.removeItem(at: resultURL)
    }
    let preflighted = await preflight(sourceURL, limits: ReadLimits(), log: SilentLog())
    #expect(preflighted.policy.writeBlockers == [])
    let plan = try Planner(policy: preflighted.policy, opportunities: offered)
        .plan(selection: Set(offered.map(\.id)))
    try beforeValidation(sourceURL)
    return try L1Validator.validate(
        result: try ReadOnlyFile(url: resultURL), source: preflighted, sourceSHA256: digest ?? hex(sourceBytes),
        plan: plan)
}

private func reasons(_ report: L1Report, _ check: L1Check) -> Set<L1Reason> {
    Set(report.failures.filter { $0.check == check }.map(\.reason))
}

private func failure(_ report: L1Report, _ check: L1Check, _ reason: L1Reason) -> L1Failure? {
    report.failures.first { $0.check == check && $0.reason == reason }
}

// MARK: - Tests

@Suite struct L1ValidatorTests {
    // MARK: correct results

    @Test func theCorrectResultPasses() async throws {
        let report = try await validate(result: archive(correctResult()))
        #expect(report.failures == [])
        #expect(report.passed)
        #expect(report.partsChecked == 7)  // eight entries, one of them a folder
    }

    /// PKG-001 alone, nothing became smaller: the writer copies every entry and L1 sees the source again.
    @Test func aResultEqualToTheSourcePassesWhenNothingWasReplaced() async throws {
        let report = try await validate(result: archive(sourceEntries()), offered: [opportunities[0]])
        #expect(report.failures == [])
        #expect(report.partsChecked == 9)
    }

    /// An untouched record may gain a ZIP64 extra when its offset stops fitting (design 2.2, 3.1).
    @Test func anUntouchedEntryMayMoveItsOffsetIntoZip64() async throws {
        var result = correctResult()
        result[Name.app].zip64Offset = true
        let report = try await validate(result: archive(result))
        #expect(report.failures == [])
    }

    // MARK: compression beyond the analysis limit (review 2.3, В-1; F1 of the fuzzing of 0.3)

    /// About 2 MiB of the same row: Excel's zlib stays under 200:1 on real sheets, libdeflate goes far beyond.
    private static let repetitiveRows = String(repeating: "<row><c t=\"n\"><v>1</v></c></row>", count: 70_000)

    @Test func aLargePartCompressedBeyondTheAnalysisRatioFails() async throws {
        let source = sourceEntries(sheetRows: Self.repetitiveRows)
        let result = correctResult(source)
        let sheet = result[Name.sheet]
        #expect(sheet.content.count > 1 << 20)
        #expect(sheet.data.count * 200 < sheet.content.count)  // analysis would refuse it: ratio
        let report = try await validate(source: source, result: archive(result))
        #expect(
            report.failures == [
                L1Failure(.partCRC, .overReadLimit, subjects: [subject("/xl/worksheets/sheet1.xml")])
            ])
    }

    @Test func aPartBeyondTheAnalysisRatioInTheSourceMayStayThere() async throws {
        var source = sourceEntries(sheetRows: Self.repetitiveRows)
        source[Name.sheet].recompress()
        let report = try await validate(source: source, result: archive(correctResult(source)))
        #expect(report.failures == [])
    }

    @Test func theExecutorKeepsALargePartWithinTheAnalysisRatio() async throws {
        let sourceURL = try temporaryFile(archive(sourceEntries(sheetRows: Self.repetitiveRows)), extension: "xlsx")
        let target = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1-\(UUID().uuidString).xlsx")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: target)
        }
        let preflighted = await preflight(sourceURL, limits: ReadLimits(), log: SilentLog())
        let plan = try Planner(policy: preflighted.policy, opportunities: opportunities)
            .plan(selection: Set(opportunities.map(\.id)))
        let request = ExecutionRequest(
            plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
            source: sourceURL)
        // edited, and all alike: its beginning is stored, so that the sheet stays within the limit
        let report = try await Executor.execute(request, source: preflighted, progress: NoExecutionProgress())
        #expect(report.l1.passed)
        let written = try ZipArchiveReader.read(try ReadOnlyFile(url: target), limits: ReadLimits())
        let sheet = try #require(written.entries.first { $0.entryName == "xl/worksheets/sheet1.xml" })
        #expect(sheet.uncompressedSize > 1 << 20)
        #expect(sheet.compressedSize * 200 >= sheet.uncompressedSize)
    }

    // MARK: L1-1

    @Test func aTruncatedResultIsUnreadable() async throws {
        let report = try await validate(result: Array(archive(correctResult()).dropLast(30)))
        #expect(report.failures == [L1Failure(.packageReadable, .zipStructure)])  // L1-8 still ran and passed
    }

    @Test func bytesOfNoEntryAreCaught() async throws {
        var result = correctResult()
        result[Name.workbook].gapBefore = Array(repeating: 0, count: 16)
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .packageReadable).contains(.unaccountedBytes))
    }

    @Test func aLocalHeaderThatDisagreesWithTheDirectoryIsCaught() async throws {
        var result = correctResult()
        result[Name.rootRels].localCRC = 1
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .packageReadable).contains(.localHeaderMismatch))
        #expect(reasons(report, .untouchedBytes) == [.bytesDiffer])
    }

    @Test func anotherKindOfWorkbookIsCaught() async throws {
        var result = correctResult()
        let text = String(decoding: result[Name.contentTypes].content, as: UTF8.self)
        result[Name.contentTypes].edit(
            text.replacing("spreadsheetml.sheet.main+xml", with: "spreadsheetml.template.main+xml"))
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .packageReadable).contains(.kindChanged))
        #expect(reasons(report, .editedParts).contains(.modelDiffers))
    }

    // MARK: L1-2

    @Test func damagedDataOfAReplacedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.workbook].data[result[Name.workbook].data.count / 2] ^= 0x10
        let report = try await validate(result: archive(result))
        let damage = report.failures.filter { $0.check == .partCRC }
        #expect(damage.map(\.subjects) == [[subject("/xl/workbook.xml")]])
        #expect(damage.allSatisfy { [.crcMismatch, .inflate, .sizeMismatch].contains($0.reason) })
        #expect(report.partsChecked == 6)
    }

    @Test func aWrongCRCOfAReplacedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.workbook].crc ^= 1
        let report = try await validate(result: archive(result))
        #expect(failure(report, .partCRC, .crcMismatch)?.subjects == [subject("/xl/workbook.xml")])
        #expect(reasons(report, .recompressedParts).contains(.contentChanged))
    }

    // MARK: L1-3

    @Test func aMissingEntryIsCaught() async throws {
        var result = correctResult()
        result.remove(at: Name.app)
        let report = try await validate(result: archive(result))
        #expect(failure(report, .entrySet, .missingEntry)?.subjects == [subject("/docProps/app.xml")])
        #expect(reasons(report, .opcIntegrity).contains(.brokenRelationship))
    }

    @Test func anExtraEntryIsCaught() async throws {
        var result = correctResult()
        result.append(.poor("xl/extra.xml", "<extra/>"))
        let report = try await validate(result: archive(result))
        #expect(failure(report, .entrySet, .unexpectedEntry)?.subjects == [subject("/xl/extra.xml")])
        #expect(failure(report, .opcIntegrity, .newOrphan)?.subjects == [subject("/xl/extra.xml")])
    }

    @Test func aPartThePlanDeletesMustBeGone() async throws {
        var result = correctResult()
        result.append(sourceEntries()[Name.calcChain])
        let report = try await validate(result: archive(result))
        #expect(failure(report, .entrySet, .unexpectedEntry)?.subjects == [subject("/xl/calcChain.xml")])
    }

    @Test func anotherDirectoryOrderIsCaught() async throws {
        var result = correctResult()
        result.swapAt(Name.app, Name.workbook)
        // the local entries stay where they were
        let physical = [0, 1, Name.workbook, 3, Name.app, 5, 6, 7]
        let report = try await validate(result: archive(result, physical: physical))
        #expect(report.failures == [L1Failure(.entrySet, .centralOrderChanged)])
    }

    @Test func anotherPhysicalOrderIsCaught() async throws {
        let report = try await validate(result: archive(correctResult(), physical: [0, 1, 4, 3, 2, 5, 6, 7]))
        #expect(report.failures == [L1Failure(.entrySet, .physicalOrderChanged)])
    }

    // MARK: L1-4

    @Test func oneByteOfAnUntouchedLocalHeaderIsCaught() async throws {
        var result = correctResult()
        result[Name.rootRels].localTime = 0x6001
        let report = try await validate(result: archive(result))
        #expect(report.failures == [L1Failure(.untouchedBytes, .bytesDiffer, subjects: [subject("/_rels/.rels")])])
    }

    @Test func oneByteOfUntouchedDataIsCaught() async throws {
        var result = correctResult()
        result[Name.app].data[10] ^= 0x01  // inside the stored block: inflates, the CRC does not match
        let report = try await validate(result: archive(result))
        #expect(failure(report, .untouchedBytes, .bytesDiffer)?.subjects == [subject("/docProps/app.xml")])
        #expect(failure(report, .partCRC, .crcMismatch)?.subjects == [subject("/docProps/app.xml")])
    }

    @Test func aChangedDirectoryRecordOfAnUntouchedEntryIsCaught() async throws {
        var result = correctResult()
        result[Name.folder].externalAttributes = 0x10
        let report = try await validate(result: archive(result))
        #expect(report.failures == [L1Failure(.untouchedBytes, .centralRecordDiffers, subjects: [subject("/xl/")])])
    }

    @Test func aRecompressionCandidateKeptAsItWasMustBeTheSourceBytes() async throws {
        var result = correctResult()
        result[Name.workbook] = sourceEntries()[Name.workbook]
        result[Name.workbook].localTime = 0x6001
        let report = try await validate(result: archive(result))
        #expect(report.failures == [L1Failure(.untouchedBytes, .bytesDiffer, subjects: [subject("/xl/workbook.xml")])])
    }

    // MARK: L1-5

    @Test func aRecompressedPartWithADescriptorIsCaught() async throws {
        var result = correctResult()
        result[Name.workbook].descriptor = true
        let report = try await validate(result: archive(result))
        #expect(
            report.failures == [
                L1Failure(.recompressedParts, .dataDescriptorKept, subjects: [subject("/xl/workbook.xml")])
            ])
    }

    @Test func aRecompressedPartThatIsNotSmallerIsCaught() async throws {
        var result = correctResult()
        // an empty stored block in front: still valid deflate, five bytes longer than the source
        result[Name.workbook].data = [0, 0, 0, 0xFF, 0xFF] + sourceEntries()[Name.workbook].data
        let report = try await validate(result: archive(result))
        #expect(
            report.failures == [L1Failure(.recompressedParts, .notSmaller, subjects: [subject("/xl/workbook.xml")])])
    }

    /// M-12: a replaced part is a new deflate stream: version 2.0 at least, bits 1–2 of the flags clear.
    @Test func aReplacedPartWithAnOldVersionOrTheOptionBitsOfTheSourceIsCaught() async throws {
        for damage in [\Entry.versionNeededTo10, \Entry.optionBitsSet] {
            var result = correctResult()
            result[Name.workbook][keyPath: damage] = true
            let report = try await validate(result: archive(result))
            #expect(
                report.failures == [
                    L1Failure(.recompressedParts, .headerFieldsDiffer, subjects: [subject("/xl/workbook.xml")])
                ])
        }
    }

    @Test func aStoredSourcePartThatIsReplacedByAVersionTwoDeflateIsAccepted() async throws {
        var source = sourceEntries()
        source[Name.workbook].versionNeeded = 10  // stored in the source: 1.0, no level bits
        source[Name.workbook].optionBits = 0x6  // and a level the old stream had
        var result = correctResult(source)
        result[Name.workbook].versionNeeded = 20  // what the writer makes of it
        result[Name.workbook].optionBits = 0
        let report = try await validate(source: source, result: archive(result))
        #expect(report.failures.isEmpty)
    }

    @Test func anotherHeaderFieldOfARecompressedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.workbook].time = 0x6001
        result[Name.workbook].localTime = 0x6001
        let report = try await validate(result: archive(result))
        #expect(
            report.failures == [
                L1Failure(.recompressedParts, .headerFieldsDiffer, subjects: [subject("/xl/workbook.xml")])
            ])
    }

    @Test func otherContentOfARecompressedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.workbook].cut("<calcPr calcId=\"191029\"/>")
        let report = try await validate(result: archive(result))
        #expect(failure(report, .recompressedParts, .contentChanged)?.subjects == [subject("/xl/workbook.xml")])
    }

    // MARK: L1-6

    @Test func aRelationshipIdLeftInPageSetupIsCaught() async throws {
        var result = correctResult()
        result[Name.sheet] = sourceEntries()[Name.sheet]
        result[Name.sheet].recompress()
        let report = try await validate(result: archive(result))
        let sheet = subject("/xl/worksheets/sheet1.xml")
        #expect(
            report.failures == [
                L1Failure(.editedParts, .bytesDiffer, subjects: [sheet]),
                L1Failure(.editedParts, .removedIdReferenced, subjects: [sheet]),
                L1Failure(.editedParts, .selectorStillMatches, subjects: [sheet]),
            ])
    }

    @Test func anOverrideLeftForADeletedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.contentTypes] = sourceEntries()[Name.contentTypes]
        result[Name.contentTypes].cut(printerOverride)
        let report = try await validate(result: archive(result))
        let types = subject("/[Content_Types].xml")
        #expect(
            report.failures == [
                L1Failure(.editedParts, .bytesDiffer, subjects: [types]),
                L1Failure(.editedParts, .modelDiffers, subjects: [types]),
                L1Failure(.editedParts, .selectorStillMatches, subjects: [types]),
                L1Failure(.opcIntegrity, .overrideWithoutPart, subjects: [subject("/xl/calcChain.xml")]),
            ])
    }

    @Test func malformedXMLInAnEditedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.workbookRels].cut("</Relationships>")
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .editedParts).isSuperset(of: [.malformedXML, .bytesDiffer]))
    }

    /// The model is the same; only (b) sees the bytes.
    @Test func aByteChangedOutsideTheCutIsCaught() async throws {
        var result = correctResult()
        let text = String(decoding: result[Name.workbookRels].content, as: UTF8.self)
        result[Name.workbookRels].edit(text.replacing("standalone=\"yes\"", with: "standalone='yes'"))
        let report = try await validate(result: archive(result))
        #expect(
            report.failures == [
                L1Failure(.editedParts, .bytesDiffer, subjects: [subject("/xl/_rels/workbook.xml.rels")])
            ])
    }

    @Test func theWrongRelationshipRemovedIsCaught() async throws {
        var result = correctResult()
        result[Name.workbookRels] = sourceEntries()[Name.workbookRels]
        result[Name.workbookRels].cut(
            "<Relationship Id=\"rId1\" Type=\"\(relationshipsNS)/worksheet\" Target=\"worksheets/sheet1.xml\"/>")
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .editedParts).isSuperset(of: [.bytesDiffer, .modelDiffers, .selectorStillMatches]))
    }

    /// Another element of the sheet still names the removed relationship: only the reference check sees it.
    @Test func anotherReferenceToTheRemovedRelationshipIsCaught() async throws {
        let extra = "<legacyDrawingHF r:id=\"rId1\"/>"
        let source = sourceEntries(sheetExtra: extra)
        let report = try await validate(source: source, result: archive(correctResult(source)))
        #expect(
            report.failures == [
                L1Failure(.editedParts, .removedIdReferenced, subjects: [subject("/xl/worksheets/sheet1.xml")])
            ])
    }

    /// A use under a name that no list holds (`r:foo`): L1 goes by the namespace, not by names.
    @Test func aReferenceUnderAnUnknownNameToARemovedRelationshipIsCaught() async throws {
        let source = sourceEntries(sheetExtra: "<extLst><ext r:foo=\"rId1\"/></extLst>")
        let report = try await validate(source: source, result: archive(correctResult(source)))
        #expect(
            report.failures == [
                L1Failure(.editedParts, .removedIdReferenced, subjects: [subject("/xl/worksheets/sheet1.xml")])
            ])
    }

    @Test func aReferenceUnderHrefToARemovedRelationshipIsCaught() async throws {
        let source = sourceEntries(sheetExtra: "<hyperlink r:href=\"rId1\"/>")
        let report = try await validate(source: source, result: archive(correctResult(source)))
        #expect(failure(report, .editedParts, .removedIdReferenced)?.subjects == [subject("/xl/worksheets/sheet1.xml")])
    }

    // MARK: L1-7, references to a lost relationship

    /// The plan cuts the relationship and forgets the sheet: no byte of the sheet changes (or only its
    /// compression), and L1 reads it all the same.
    @Test(arguments: [false, true])
    func aReferenceLeftInAPartThePlanDoesNotEditIsCaught(_ recompressed: Bool) async throws {
        let printer = opportunities[2]
        let forgetful = OptimizationOpportunity(
            id: printer.id, risk: .medium, confirmations: printer.confirmations,
            changeSet: ChangeSet(printer.changeSet.changes.filter { $0.part != part("/xl/worksheets/sheet1.xml") }))
        var result = sourceEntries()
        result[Name.contentTypes].cut(printerOverride)
        result[Name.sheetRels].cut(printerRelationship)
        if recompressed { result[Name.sheet].recompress() }
        result.remove(at: Name.printer)
        let report = try await validate(
            result: archive(result), offered: (recompressed ? [opportunities[0]] : []) + [forgetful])
        #expect(
            report.failures == [
                L1Failure(.opcIntegrity, .removedIdReferenced, subjects: [subject("/xl/worksheets/sheet1.xml")])
            ])
    }

    /// Any part, not only a sheet; and the ids come from the two files, not from the plan.
    @Test func aReferenceLeftInTheWorkbookIsCaught() async throws {
        var source = sourceEntries()
        let text = String(decoding: source[Name.workbook].content, as: UTF8.self)
        source[Name.workbook] = .poor(
            "xl/workbook.xml", text.replacing("<calcPr ", with: "<calcPr r:any=\"rId2\" "), descriptor: true)
        let report = try await validate(source: source, result: archive(correctResult(source)))
        #expect(
            report.failures == [
                L1Failure(.opcIntegrity, .removedIdReferenced, subjects: [subject("/xl/workbook.xml")])
            ])
    }

    // MARK: L1-7, what was cut besides the parts

    /// The copy does what the plan says; the plan cuts a relationship, an `Override` or the paper too many.
    @Test(arguments: ForgedCut.all)
    fileprivate func aDeclarationCutWithoutItsPartIsCaught(_ forged: ForgedCut) async throws {
        var source = sourceEntries()
        source[Name.workbookRels].edit(
            String(decoding: source[Name.workbookRels].content, as: UTF8.self).replacing(
                "</Relationships>", with: ForgedCut.link + "</Relationships>"))
        var result = source
        result[forged.entry].cut(forged.text)
        let edit = XMLEdit(selector: forged.selector, removal: forged.removal, expectedMatches: 1)
        let offered = OptimizationOpportunity(
            id: opportunities[1].id, risk: .low,
            changeSet: ChangeSet([PartChange(part: part("/" + source[forged.entry].name), action: .edit([edit]))]))
        let report = try await validate(source: source, result: archive(result), offered: [offered])
        #expect(
            failure(report, .opcIntegrity, .declarationLost)?.subjects == [subject("/" + source[forged.entry].name)])
        #expect(report.failures.count == forged.failures)
    }

    @Test func anotherHeaderFieldOfAnEditedPartIsCaught() async throws {
        var result = correctResult()
        result[Name.sheetRels].externalAttributes = 0x20
        let report = try await validate(result: archive(result))
        #expect(
            report.failures == [
                L1Failure(
                    .editedParts, .headerFieldsDiffer, subjects: [subject("/xl/worksheets/_rels/sheet1.xml.rels")])
            ])
    }

    @Test func anotherRootVariantIsCaught() async throws {
        var result = correctResult()
        let text = String(decoding: result[Name.sheet].content, as: UTF8.self)
        result[Name.sheet].edit(text.replacing(sheetNS, with: "http://purl.oclc.org/ooxml/spreadsheetml/main"))
        let report = try await validate(result: archive(result))
        #expect(reasons(report, .editedParts).isSuperset(of: [.bytesDiffer, .rootChanged]))
    }

    // MARK: L1-7

    /// A plan that deletes a part and leaves the relationship to it (an optimizer error L1 must stop).
    @Test func aBrokenRelationshipIsCaught() async throws {
        let offered = [
            OptimizationOpportunity(
                id: OpportunityID(rawValue: "TEST-001"), risk: .low,
                changeSet: ChangeSet([PartChange(part: part("/xl/calcChain.xml"), action: .delete)]))
        ]
        var result = sourceEntries()
        result.remove(at: Name.calcChain)
        let report = try await validate(result: archive(result), offered: offered)
        #expect(failure(report, .opcIntegrity, .brokenRelationship)?.subjects == [subject("/xl/calcChain.xml")])
        #expect(reasons(report, .packageReadable) == [.newWriteBlocker])
    }

    @Test func aPartLeftWithoutContentTypeIsCaught() async throws {
        let bin = part("/xl/printerSettings/printerSettings1.bin")
        let offered = [
            OptimizationOpportunity(
                id: OpportunityID(rawValue: "TEST-001"), risk: .low,
                changeSet: ChangeSet([edit("/[Content_Types].xml", [removing(.contentTypeOverride(part: bin))])]))
        ]
        var result = sourceEntries()
        result[Name.contentTypes].cut(printerOverride)
        let report = try await validate(result: archive(result), offered: offered)
        #expect(failure(report, .opcIntegrity, .partWithoutContentType)?.subjects == [.part(bin)])
        #expect(reasons(report, .editedParts) == [])
    }

    /// What programs leave under "[trash]" needs no type; anything else there does, in the source and in the result.
    @Test func onlyATrashItemMayHaveNoContentType() async throws {
        func report(
            _ name: String, isTrash: Bool, bytes: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0, 0]
        ) async throws -> L1Report {
            let entry = Entry.stored(name, bytes)
            let folder = archive(sourceEntries() + [entry])
            let url = try temporaryFile(folder, extension: "xlsx")
            defer { try? FileManager.default.removeItem(at: url) }
            let source = await preflight(url, limits: ReadLimits(), log: SilentLog())
            #expect(
                source.policy.writeBlockers.contains(.partWithoutContentType) == !isTrash, "\(name)"
            )
            // the result alone has the entry: L1 answers by its own reading of the name
            return try await validate(result: archive(sourceEntries() + [entry]))
        }
        for name in ["[trash]/0000.dat", "[trash]/00aF.dat"] {
            #expect(
                failure(try await report(name, isTrash: true), .opcIntegrity, .partWithoutContentType) == nil, "\(name)"
            )
        }
        for name in [
            "[trash]/x000.dat", "[trash]/000.dat", "[trash]/00000.dat", "[trash]/readme.txt", "xl/0000.dat",
            "[trash]/x/0000.dat",
        ] {
            let found = try await report(name, isTrash: false)
            let subjects = failure(found, .opcIntegrity, .partWithoutContentType)?.subjects
            #expect(subjects == [subject("/" + name)], "\(name)")
        }
        for bytes: [UInt8] in [[1, 2, 3], [0xFF, 0xFF, 0xFF], [0xFF, 0xFF, 0xFF, 0xFF, 0, 1], [0, 0, 0, 0, 0]] {
            let found = try await report("[trash]/0000.dat", isTrash: false, bytes: bytes)
            #expect(failure(found, .opcIntegrity, .partWithoutContentType) != nil, "\(bytes)")
        }
    }

    /// The name alone does not make trash of an item: here a relationship of the result leads to it.
    @Test(arguments: ["../[trash]/0000.dat", "/%5Btrash%5D/0000.DAT", "/[trash]/0000%2edat#x"])
    func aLinkedItemInTheTrashNeedsAContentType(target: String) async throws {
        let link = "<Relationship Id=\"rId98\" Type=\"http://example.com/any\" Target=\"\(target)\"/>"
        var result = sourceEntries() + [Entry.stored("[trash]/0000.dat", [0xFF, 0xFF, 0xFF, 0xFF, 0, 0])]
        let list = String(decoding: result[Name.workbookRels].content, as: UTF8.self)
        result[Name.workbookRels].edit(list.replacing("</Relationships>", with: link + "</Relationships>"))
        let report = try await validate(result: archive(result))
        #expect(
            failure(report, .opcIntegrity, .partWithoutContentType)?.subjects == [subject("/[trash]/0000.dat")])
    }

    @Test func aNewOrphanIsCaught() async throws {
        let offered = [
            OptimizationOpportunity(
                id: OpportunityID(rawValue: "TEST-001"), risk: .low,
                changeSet: ChangeSet([edit("/xl/_rels/workbook.xml.rels", [removing(.relationship(id: "rId2"))])]))
        ]
        var result = sourceEntries()
        result[Name.workbookRels].cut(calcChainRelationship)
        let report = try await validate(result: archive(result), offered: offered)
        #expect(
            report.failures == [
                L1Failure(.opcIntegrity, .declarationLost, subjects: [subject("/xl/_rels/workbook.xml.rels")]),
                L1Failure(.opcIntegrity, .newOrphan, subjects: [subject("/xl/calcChain.xml")]),
            ])
    }

    /// The plan deletes the part and the relationship but forgets its Override: the model of the content types
    /// is "source minus the plan" and agrees, so only L1-7 sees it.
    @Test func anOverrideOfAPartTheResultLacksIsCaught() async throws {
        let offered = [
            OptimizationOpportunity(
                id: OpportunityID(rawValue: "TEST-001"), risk: .low,
                changeSet: ChangeSet([
                    PartChange(part: part("/xl/calcChain.xml"), action: .delete),
                    edit("/xl/_rels/workbook.xml.rels", [removing(.relationship(id: "rId2"))]),
                ]))
        ]
        var result = sourceEntries()
        result[Name.workbookRels].cut(calcChainRelationship)
        result.remove(at: Name.calcChain)
        let report = try await validate(result: archive(result), offered: offered)
        #expect(failure(report, .opcIntegrity, .overrideWithoutPart)?.subjects == [subject("/xl/calcChain.xml")])
    }

    // MARK: L1-8

    @Test func anotherDigestOfTheSourceIsCaught() async throws {
        let report = try await validate(result: archive(correctResult()), digest: String(repeating: "0", count: 64))
        #expect(report.failures == [L1Failure(.sourceUnchanged, .digestDiffers)])
    }

    /// The source changes on disk after Preflight: in a byte of the calcChain, which the result does not hold.
    @Test func aSourceChangedOnDiskIsCaught() async throws {
        let sourceBytes = archive(sourceEntries())
        let marker = Array("i=\"1\"".utf8)
        let at = try #require(sourceBytes.indices.first { sourceBytes[$0...].starts(with: marker) })
        let report = try await validate(result: archive(correctResult())) { url in
            let handle = try FileHandle(forWritingTo: url)
            try handle.seek(toOffset: UInt64(at + 3))
            try handle.write(contentsOf: Data([UInt8(ascii: "2")]))
            try handle.close()
        }
        // the chain no longer unpacks either: L1 cannot be sure that it was one
        #expect(
            report.failures == [
                L1Failure(.entrySet, .partNotRemovable, subjects: [subject("/xl/calcChain.xml")]),
                L1Failure(.sourceUnchanged, .digestDiffers),
            ])
    }

    // MARK: Cancellation and the report

    @Test func aCancelledValidationThrows() async throws {
        let sourceBytes = archive(sourceEntries())
        let sourceURL = try temporaryFile(sourceBytes, extension: "xlsx")
        let resultURL = try temporaryFile(archive(correctResult()), extension: "tmp")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: resultURL)
        }
        let preflighted = await preflight(sourceURL, limits: ReadLimits(), log: SilentLog())
        let plan = try Planner(policy: preflighted.policy, opportunities: opportunities)
            .plan(selection: Set(opportunities.map(\.id)))
        let result = try ReadOnlyFile(url: resultURL)
        let digest = hex(sourceBytes)
        let task = Task { () throws(L1ValidationError) -> L1Report in
            withUnsafeCurrentTask { $0?.cancel() }
            return try L1Validator.validate(result: result, source: preflighted, sourceSHA256: digest, plan: plan)
        }
        await #expect(throws: L1ValidationError.cancelled) { try await task.value }
    }

    @Test func theReportIsSortedAndRoundTrips() throws {
        let sheet = subject("/xl/worksheets/sheet1.xml")
        let report = L1Report(
            failures: [
                L1Failure(.sourceUnchanged, .digestDiffers),
                L1Failure(.editedParts, .selectorStillMatches, subjects: [sheet]),
                L1Failure(.editedParts, .bytesDiffer, subjects: [sheet, sheet]),
                L1Failure(.packageReadable, .kindChanged),
                L1Failure(.packageReadable, .kindChanged),
            ],
            partsChecked: 3, duration: Fixed1(rounding: 0.25))
        #expect(!report.passed)
        #expect(report.failedChecks == [.packageReadable, .editedParts, .sourceUnchanged])
        #expect(report.failures.map(\.reason) == [.kindChanged, .bytesDiffer, .selectorStillMatches, .digestDiffers])
        #expect(report.failures[1].subjects == [sheet])
        let data = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(L1Report.self, from: data) == report)
        #expect(
            L1Check.allCases.map(\.rawValue) == [
                "packageReadable", "partCRC", "entrySet", "untouchedBytes", "recompressedParts", "editedParts",
                "opcIntegrity", "sourceUnchanged", "rewrittenLength", "rewrittenXML",
            ])
    }

    @Test func aReportWhosePassedContradictsItsFailuresIsNotDecoded() throws {
        let json =
            #"{"passed":true,"failures":[{"check":"partCRC","reason":"crcMismatch","subjects":[]}],"#
            + #""partsChecked":1,"duration":0.1}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(L1Report.self, from: Data(json.utf8)) }
        let empty = L1Report(failures: [], partsChecked: 0, duration: Fixed1(rounding: 0))
        #expect(empty.passed)
    }
}
