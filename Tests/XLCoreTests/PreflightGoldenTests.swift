import Crypto
import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func run(_ url: URL, limits: ReadLimits = ReadLimits()) async -> PreflightResult {
    await preflight(url, limits: limits, log: SilentLog())
}

// MARK: expectations of the Python references, read as they are

private enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case number(Int)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }
}

private struct WeightRow: Decodable {
    let formatVerdict: String?
    let findings: [String]?
    let unaccounted: Int64?
    let shared: [String]?
    let sheetOwns, sheetNotOwns: [String: [String]]?
    let sheetNames: [String: String]?
    let sheetNamesFromWorkbook: Bool?
}

private struct StructureRow: Decodable {
    let checks: [String: JSONValue]?
    let findings: [String]?
}

private func expectations<Row: Decodable>(_ folder: String) -> [String: Row] {
    guard let data = try? Data(contentsOf: Fixtures.url("\(folder)/expected.json")) else { return [:] }
    return (try? JSONDecoder().decode([String: Row].self, from: data)) ?? [:]
}

private let weightRows: [String: WeightRow] = expectations("A-01")
private let structureRows: [String: StructureRow] = expectations("A-02")
/// Rows of files that are analyzed; the rejected ones are covered by the F-01 table.
private let analyzedWeightRows = weightRows.filter { $0.value.formatVerdict == nil }.keys.sorted()
private let analyzedStructureRows = structureRows.filter { $0.value.findings?.contains("formatRejected") != true }.keys
    .sorted()

private func sheetName(_ entry: SheetEntry) -> String? {
    if case .value(let text) = entry.name { text.value } else { nil }
}

private func json(_ part: PartName?) -> JSONValue { part.map { .string($0.rawValue) } ?? .null }

private func actual(_ key: String, _ sheets: SheetDirectory) -> JSONValue? {
    func all(_ value: (SheetEntry) -> JSONValue) -> JSONValue { .array(sheets.entries.map(value)) }
    switch key {
    case "sheets.#": return .number(sheets.entries.count)
    case "sheets.*.name": return all { sheetName($0).map(JSONValue.string) ?? .null }
    case "sheets.*.part": return all { json($0.part) }
    case "sheets.*.kind": return all { $0.kind.map { .string($0.rawValue) } ?? .null }
    case "sheets.*.index": return all { $0.index.map(JSONValue.number) ?? .null }
    case "sheets.*.state.value":
        return all { if case .value(let state) = $0.state { .string(state.rawValue) } else { .null } }
    case "sheets.*.sheetId.value":
        return all { if case .value(let id) = $0.sheetId { .number(Int(id)) } else { .null } }
    case "sheetOrderKnown": return .bool(sheets.orderKnown)
    default: return nil
    }
}

@Suite struct PreflightGoldenTests {
    @Test func theExpectationsAreRead() {
        #expect(analyzedWeightRows.count == 22)
        #expect(analyzedStructureRows.count == 21)
    }

    /// The data A-01 takes from Preflight (design 1.4 §5.3); categories belong to task 1.6.
    @Test(arguments: analyzedWeightRows)
    func weightMapData(name: String) async throws {
        let result = await run(Fixtures.url("A-01/\(name)"))
        let context = try #require(result.context)
        let row = try #require(weightRows[name])
        let expected = Set(row.findings ?? [])
        let index = context.index

        let unaccounted = index.unaccounted.reduce(0) { $0 + $1.length }
        if let bytes = row.unaccounted { #expect(unaccounted == bytes) }
        let accounted =
            index.entries.reduce(0) { $0 + $1.footprint }
            + index.archiveRecords.reduce(0) { $0 + $1.range.length } + unaccounted
        #expect(accounted == index.fileSize)

        #expect(!index.unaccounted.isEmpty == expected.contains("unaccountedBytes"))
        #expect(!context.graph.orphans.isEmpty == expected.contains("orphanPart"))
        #expect(!context.graph.brokenRelationships.isEmpty == expected.contains("brokenRelationship"))
        #expect(!context.graph.partsWithoutContentType.isEmpty == expected.contains("noContentType"))
        #expect(!context.graph.contentTypes.overridesWithoutPart.isEmpty == expected.contains("overrideWithoutPart"))
        #expect((context.sheets.source == .partNamesOnly) == expected.contains("sheetNamesUnavailable"))
        if let fromWorkbook = row.sheetNamesFromWorkbook {
            #expect((context.sheets.source != .partNamesOnly) == fromWorkbook)
        }
        for (part, expectedName) in row.sheetNames ?? [:] {
            let entry = context.sheets.entries.first { $0.part?.rawValue == part }
            #expect(entry.flatMap(sheetName) == expectedName)
        }

        func owned(_ sheet: String) throws -> Set<String> {
            let part = try #require(context.sheets.entries.first { sheetName($0) == sheet }?.part)
            return Set(context.ownership.parts(ownedBy: part).map(\.rawValue))
        }
        for (sheet, parts) in row.sheetOwns ?? [:] {
            #expect(Set(parts).isSubset(of: try owned(sheet)), "\(sheet)")
        }
        for (sheet, parts) in row.sheetNotOwns ?? [:] {
            #expect(Set(parts).isDisjoint(with: try owned(sheet)), "\(sheet)")
        }
        if let shared = row.shared {
            #expect(context.ownership.sharedBetweenSheets.map(\.rawValue) == shared.sorted())
        }
    }

    @Test(arguments: analyzedStructureRows)
    func sheetDirectory(name: String) async throws {
        let result = await run(Fixtures.url("A-02/\(name)"))
        let context = try #require(result.context)
        let row = try #require(structureRows[name])
        for (key, expected) in row.checks ?? [:] {
            guard let value = actual(key, context.sheets) else { continue }
            #expect(value == expected, "\(key)")
        }
        let missing = context.sheets.entries.contains { $0.part == nil }
        #expect(missing == (row.findings ?? []).contains("sheetPartMissing"))
    }

    @Test func xlsbWithFourExtraBytes() async throws {
        let context = try #require(await run(Fixtures.url("A-02/pos_xlsb_bundle_extra_bytes.xlsb")).context)
        #expect(context.sheets.source == .bundleSh)
        #expect(context.sheets.entries.count > 0)
        #expect(context.sheets.entries.allSatisfy { $0.part != nil && sheetName($0)?.isEmpty == false })
    }

    /// Invariants of design 1.4 §5.2: the same answer twice, the source untouched (NFR-1).
    @Test func deterministicAndReadOnly() async throws {
        for url in try ["F-01", "A-01", "A-02", "A-03"].flatMap(Fixtures.files) {
            func state() throws -> (String, Date?) {
                let digest = SHA256.hash(data: try Data(contentsOf: url)).description
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                return (digest, attributes[.modificationDate] as? Date)
            }
            let before = try state()
            let first = await run(url)
            let second = await run(url)
            #expect(try state() == before)
            #expect(first.findings == second.findings)
            #expect(first.policy.displayVerdict == second.policy.displayVerdict)
            #expect(first.format.diagnostics == second.format.diagnostics)
            #expect(first.format.kind == second.format.kind)
            #expect((first.context == nil) == (first.package == nil))
            #expect((first.context == nil) == !first.policy.canAnalyze)
            #expect(first.context?.sheets.entries == second.context?.sheets.entries)
        }
    }

    @Test func gateFindings() async throws {
        func codes(_ path: String) async -> [String] {
            await run(Fixtures.url(path)).findings.map(\.code.rawValue)
        }
        #expect(await codes("F-01/pos_xlsx_minimal.xlsx") == [])
        #expect(await codes("F-01/pos_xlsm_as_xlsx_ext.xlsx") == ["F-01.extensionMismatch"])
        #expect(await codes("F-01/pos_xlam_addin.xlam") == ["F-01.addIn"])
        #expect(await codes("F-01/pos_xlsx_backslash_names.xlsx") == ["F-01.backslashNames"])
        #expect(await codes("F-01/pos_xlsx_signed.xlsx") == ["F-01.signedPackage"])
        #expect(await codes("A-01/pos_trailing_bytes.xlsx") == ["F-02.unaccountedBytes"])
        #expect(await codes("F-01/neg_random.xlsx") == ["F-01.formatRejected"])
        let signed = await run(Fixtures.url("F-01/pos_xlsx_signed.xlsx"))
        #expect(signed.policy.writeConfirmations == [.signedPackage])
    }

    /// An unreadable sheet list does not stop the analysis: the sheets are listed by their parts.
    @Test func sheetsByPartNamesWhenThePrefixIsTooShort() async throws {
        var limits = ReadLimits()
        limits.defaultPrefixBytes = 64
        let context = try #require(await run(Fixtures.url("A-01/pos_shared_image.xlsx"), limits: limits).context)
        #expect(context.sheets.source == .partNamesOnly)
        #expect(!context.sheets.orderKnown)
        #expect(
            context.sheets.entries.map(\.part?.rawValue) == ["/xl/worksheets/sheet1.xml", "/xl/worksheets/sheet2.xml"])
        #expect(context.sheets.entries.allSatisfy { $0.name == .unavailable(.limitExceeded) && $0.index == nil })
    }

    /// A damaged sheet list longer than the prefix is reported as damaged, not as over a limit.
    @Test func damagedSheetListLongerThanThePrefix() async throws {
        let main = "http://schemas.openxmlformats.org/"
        let workbook = "<workbook><sheets></workbook>" + String(repeating: " ", count: 4_096)
        let archive = storedZip([
            (
                "[Content_Types].xml",
                "<Types xmlns=\"\(main)package/2006/content-types\"><Override PartName=\"/xl/workbook.xml\" "
                    + "ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
                    + "</Types>"
            ),
            (
                "_rels/.rels",
                "<Relationships xmlns=\"\(main)package/2006/relationships\"><Relationship Id=\"r1\" "
                    + "Type=\"\(main)officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/>"
                    + "</Relationships>"
            ),
            ("xl/workbook.xml", workbook),
            (
                "xl/_rels/workbook.xml.rels",
                "<Relationships xmlns=\"\(main)package/2006/relationships\"><Relationship Id=\"r1\" "
                    + "Type=\"\(main)officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                    + "</Relationships>"
            ),
        ])
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString).xlsx")
        try Data(archive).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var limits = ReadLimits()
        limits.defaultPrefixBytes = 1_024
        let context = try #require(await run(url, limits: limits).context)
        #expect(context.sheets.source == .partNamesOnly)
        #expect(context.sheets.entries.map(\.name) == [.unavailable(.malformed)])
    }
}

/// A ZIP of stored entries, enough for a small package.
private func storedZip(_ parts: [(name: String, text: String)]) -> [UInt8] {
    func little(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
    func crc(_ bytes: [UInt8]) -> Int {
        let value = bytes.reduce(UInt32.max) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
        return Int(~value)
    }
    var out: [UInt8] = []
    var central: [UInt8] = []
    for part in parts {
        let name = Array(part.name.utf8)
        let data = Array(part.text.utf8)
        // version, flags, method, time and date, CRC, two sizes, name and extra lengths
        let fields =
            little(20, 2) + little(0, 8) + little(crc(data), 4) + little(data.count, 4) + little(data.count, 4)
            + little(name.count, 2) + little(0, 2)
        central += little(0x0201_4b50, 4) + little(20, 2) + fields + little(0, 10) + little(out.count, 4) + name
        out += little(0x0403_4b50, 4) + fields + name + data
    }
    let offset = out.count
    out += central
    out += little(0x0605_4b50, 4) + little(0, 4) + little(parts.count, 2) + little(parts.count, 2)
    out += little(central.count, 4) + little(offset, 4) + little(0, 2)
    return out
}
