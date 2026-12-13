import Foundation
import Synchronization
import Testing

@testable import XLModules

// Comparison with the A-02 reference (design 1.6 §2.3): the typed model is mapped to the shape of the
// reference and every expected path is looked up in it. A path the mapping lacks fails.

/// Notes which parts were asked for whole.
private final class RecordingPackage: ReadOnlyPackage {
    private let base: any ReadOnlyPackage
    let whole = Mutex<[String]>([])

    init(_ base: any ReadOnlyPackage) {
        self.base = base
    }

    func stream(_ part: PartName) throws(PartReadError) -> PartStream {
        whole.withLock { $0.append(part.rawValue) }
        return try base.stream(part)
    }

    func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream {
        try base.prefix(part, upTo: bytes)
    }
}

private func optional<Value>(_ value: Value?, _ map: (Value) -> JSONValue) -> JSONValue {
    value.map(map) ?? .null
}

private func text(_ observed: Observed<SensitiveText>) -> JSONValue {
    .observed(observed) { .string($0.value) }
}

private func number(_ observed: Observed<Int>) -> JSONValue { .observed(observed) { .number($0) } }
private func string(_ observed: Observed<String>) -> JSONValue { .observed(observed) { .string($0) } }
private func flag(_ observed: Observed<Bool>) -> JSONValue { .observed(observed) { .bool($0) } }
private func identifier(_ observed: Observed<UInt32>) -> JSONValue { .observed(observed) { .number(Int($0)) } }
private func part(_ name: PartName) -> JSONValue { .string(name.rawValue) }

private func sheet(_ info: SheetInfo) -> JSONValue {
    let name: JSONValue =
        if case .value(let value) = info.name { .string(value.value) } else { .null }
    return .object([
        "index": optional(info.index) { .number($0) },
        "sheetId": identifier(info.sheetId),
        "name": name,
        "kind": optional(info.kind) { .string($0.rawValue) },
        "state": .observed(info.state) { .string($0.rawValue) },
        "part": optional(info.part, part),
        "codeName": text(info.codeName),
        "dimension": string(info.dimension),
        "tables": .array(
            info.tables.map {
                .object([
                    "part": part($0.part), "name": text($0.name), "displayName": text($0.displayName),
                    "ref": string($0.ref), "tableType": string($0.tableType),
                ])
            }),
        "pivotTables": .array(
            info.pivotTables.map {
                .object(["part": part($0.part), "name": text($0.name), "cacheId": identifier($0.cacheId)])
            }),
        "slicerCount": number(info.slicerCount),
        "timelineCount": number(info.timelineCount),
        "chartCount": .number(info.chartCount),
        "comments": optional(info.comments) {
            .object([
                "legacyComments": number($0.legacyComments), "notes": number($0.notes),
                "threads": number($0.threads), "replies": number($0.replies),
            ])
        },
    ])
}

private func styles(_ counts: StyleCounts) -> JSONValue {
    .object([
        "numFmts": .number(counts.numFmts), "fonts": .number(counts.fonts), "fills": .number(counts.fills),
        "borders": .number(counts.borders), "cellStyleXfs": .number(counts.cellStyleXfs),
        "cellXfs": .number(counts.cellXfs), "dxfs": .number(counts.dxfs),
        "cellStylesBuiltIn": .number(counts.cellStylesBuiltIn),
        "cellStylesCustom": .number(counts.cellStylesCustom),
        "tableStylesCustom": .number(counts.tableStylesCustom),
        "declaredCountMismatches": .array(counts.declaredCountMismatches.map { .string($0) }),
    ])
}

private func names(_ counts: DefinedNameCounts) -> JSONValue {
    .object([
        "total": .number(counts.total), "builtIn": .number(counts.builtIn), "hidden": .number(counts.hidden),
        "local": .number(counts.local), "textContainsRefError": .number(counts.textContainsRefError),
        "duplicates": .number(counts.duplicates),
    ])
}

private func link(_ info: ExternalLinkInfo) -> JSONValue {
    // a plain boolean in the reference where the workbook could be read (design 1.6, D-12)
    let listed: JSONValue =
        if case .value(let value) = info.listedInWorkbook { .bool(value) } else { flag(info.listedInWorkbook) }
    return .object([
        "part": part(info.part),
        "kind": .observed(info.kind) { .string($0.rawValue) },
        "target": .observed(info.target) { .string(addressDigest($0)) },
        "listedInWorkbook": listed,
    ])
}

private func cache(_ info: PivotCacheInfo) -> JSONValue {
    .object([
        "part": part(info.part), "cacheId": identifier(info.cacheId),
        "recordsPart": optional(info.recordsPart, part), "recordCount": number(info.recordCount),
        "refreshOnLoad": flag(info.refreshOnLoad), "saveData": flag(info.saveData),
        "sourceType": string(info.sourceType), "usedByPivotTables": .number(info.usedByPivotTables),
    ])
}

/// The whole report in the shape of the reference.
private func tree(_ report: WorkbookStructure) -> JSONValue {
    let vba = optional(report.macros.vba) {
        JSONValue.object([
            "part": part($0.part), "compressedSize": .number(Int($0.compressedSize)),
            "uncompressedSize": .number(Int($0.uncompressedSize)), "hasCfbSignature": .bool($0.hasCfbSignature),
            "isSigned": .bool($0.isSigned), "macroSheetCount": .number(report.macros.macroSheetCount),
            "dialogSheetCount": .number(report.macros.dialogSheetCount),
        ])
    }
    return .object([
        "isPackageLevelOnly": .bool(report.isPackageLevelOnly),
        "workbookCodeName": text(report.workbookCodeName),
        "sheets": .array(report.sheets.map(sheet)),
        "sheetOrderKnown": .bool(report.sheetOrderKnown),
        "styles": .observed(report.styles, styles),
        "definedNames": .observed(report.definedNames, names),
        "vba": vba,
        "pivotCaches": .array(report.pivotCaches.map(cache)),
        "externalLinks": .array(report.externalLinks.map(link)),
        "slicerCacheCount": .number(report.slicerCacheCount),
        "timelineCacheCount": .number(report.timelineCacheCount),
        "connectionCount": number(report.connectionCount),
        "sharedStrings": .observed(report.sharedStrings) {
            .object(["count": number($0.count), "uniqueCount": number($0.uniqueCount)])
        },
        "personCount": number(report.personCount),
    ])
}

/// `a.b` is a key, `a.0` an element, `a.*.b` that key of every element, `a.#` the number of elements.
private func look(_ path: [String], in value: JSONValue) -> JSONValue? {
    guard let step = path.first else { return value }
    let rest = Array(path.dropFirst())
    switch step {
    case "#":
        return value.array.map { .number($0.count) }
    case "*":
        guard let items = value.array else { return nil }
        let found = items.compactMap { look(rest, in: $0) }
        return found.count == items.count ? .array(found) : nil
    default:
        if let index = Int(step) {
            guard let items = value.array, items.indices.contains(index) else { return nil }
            return look(rest, in: items[index])
        }
        return value[step].flatMap { look(rest, in: $0) }
    }
}

@Suite struct StructureReferenceTests {
    @Test func everyRowOfTheReferenceHolds() async throws {
        let rows = try expectations("A-02")
        #expect(rows.count == 22)
        for (file, row) in rows.sorted(by: { $0.key < $1.key }) {
            let analyzed = try await analyze(Fixtures.url("A-02/\(file)"), with: StructureAnalyzer())
            let checks = try #require(row["checks"]?.object, "\(file)")
            let expected = try #require(row["findings"]?.strings, "\(file)").sorted()
            let unknown = Set(row.object?.keys ?? [:].keys).subtracting(
                ["checks", "findings", "maxInflated", "sameAs"])
            #expect(unknown.isEmpty, "\(file): no mapping for \(unknown)")

            guard let output = analyzed.output else {
                #expect(checks["notApplicable"]?.string == analyzed.gate.policy.displayVerdict.rawValue, "\(file)")
                #expect(findingNames(analyzed.gate.findings, of: "F-01") == expected, "\(file)")
                continue
            }
            let found = findingNames(output.findings, of: "A-02")
            // a code given once per sheet or per part is one entry in the reference
            #expect(Set(found) == Set(expected), "\(file): \(found) instead of \(expected)")
            let report = tree(output.report)
            for (path, value) in checks.sorted(by: { $0.key < $1.key }) {
                let actual = look(path.split(separator: ".").map(String.init), in: report)
                #expect(actual == value, "\(file): \(path) is \(String(describing: actual))")
            }
            if let twin = row["sameAs"]?.string {
                let other = try await analyze(Fixtures.url("A-02/\(twin)"), with: StructureAnalyzer())
                #expect(tree(try #require(other.output).report) == report, "\(file) differs from \(twin)")
            }
        }
    }

    /// The `maxInflated` row of the reference: a sheet is only ever read as a prefix. How little of that
    /// prefix is inflated is checked on the scanner.
    @Test func aSheetIsNeverReadWhole() async throws {
        let opened = try await OpenedFixture("pos_large_dimension.xlsx")
        let package = RecordingPackage(opened.package)
        _ = try await StructureAnalyzer().analyze(package, context: opened.context)
        let whole = package.whole.withLock { $0 }
        #expect(whole.contains("/xl/workbook.xml"))
        #expect(!whole.contains { $0.hasPrefix("/xl/worksheets/") })
    }

    /// Levels of techcard A-02, §14, for every finding the fixtures give.
    @Test func theLevelsFollowTheTechCard() async throws {
        let warnings: Set = [
            "noVisibleSheet", "sheetPartMissing", "sheetRelationshipUnexpected", "sheetRelationshipUnlisted",
            "duplicateSheetName", "vbaInNonMacroWorkbook", "vbaProjectNotCfb", "definedNamesWithRefError",
            "duplicateDefinedName", "localSheetIdOutOfRange", "externalReferenceMismatch", "partUnreadable",
            "mixedConformance",
        ]
        let infos: Set = [
            "hiddenSheets", "veryHiddenSheets", "macroSheetsPresent", "dialogSheetsPresent",
            "vbaPresentAffectsNames", "styleCountMismatch", "manyCellFormats", "manyCustomCellStyles",
            "manyDxfs", "largeDimension", "hiddenDefinedNames", "externalLinksPresent",
            "pivotCacheWithoutPivotTable",
        ]
        for name in warnings { #expect(StructureRun.severity(name) == .warning, "\(name)") }
        for name in infos { #expect(StructureRun.severity(name) == .info, "\(name)") }
        for url in try Fixtures.files("A-02") {
            let analyzed = try await analyze(url, with: StructureAnalyzer())
            for finding in analyzed.output?.findings ?? [] {
                let name = String(finding.code.rawValue.dropFirst("A-02.".count))
                #expect(warnings.union(infos).contains(name), "\(name) is not in the techcard")
                #expect(finding.severity == (warnings.contains(name) ? .warning : .info), "\(name)")
            }
        }
    }

    /// Design 1.6 §5, invariant 2: A-02 counts exactly what the relationship graph holds.
    @Test(arguments: ["A-01", "A-02"])
    func theCountsAgreeWithTheGraph(folder: String) async throws {
        for url in try Fixtures.files(folder) {
            let analyzed = try await analyze(url, with: StructureAnalyzer())
            guard let output = analyzed.output, let context = analyzed.gate.context else { continue }
            let report = output.report
            let name = url.lastPathComponent
            func parts(_ kinds: String...) -> Int {
                Set(
                    context.graph.relationships.compactMap { relationship -> PartName? in
                        guard kinds.contains(relationship.kind.rawValue), case .part(let target) = relationship.target
                        else { return nil }
                        return target
                    }
                ).count
            }
            let sheetRelationships = context.graph.relationships(from: context.format.mainPart)
                .count { $0.kind.isSheet }
            let unlisted = findingNames(output.findings, of: "A-02").count { $0 == "sheetRelationshipUnlisted" }
            #expect(report.sheets.count { $0.part != nil } + unlisted == sheetRelationships, "\(name)")
            #expect(report.sheets.reduce(0) { $0 + $1.tables.count } == parts("table"), "\(name)")
            #expect(report.sheets.reduce(0) { $0 + $1.pivotTables.count } == parts("pivotTable"), "\(name)")
            #expect(report.pivotCaches.count == parts("pivotCacheDefinition"), "\(name)")
            #expect(report.slicerCacheCount == parts("ms:slicerCache"), "\(name)")
            #expect(report.timelineCacheCount == parts("ms:timelineCache", "ms:TimelineCache"), "\(name)")
            #expect(report.externalLinks.count == parts("externalLink"), "\(name)")

            for (kinds, counts) in [
                (["ms:slicer"], report.sheets.map(\.slicerCount)),
                (["ms:timeline", "ms:Timeline"], report.sheets.map(\.timelineCount)),
            ] {
                let values = counts.compactMap { if case .value(let count) = $0 { count } else { nil } }
                guard values.count == counts.count else { continue }  // binary parts
                let total = values.reduce(0, +)
                let found = Set(
                    context.graph.relationships.compactMap { relationship -> PartName? in
                        guard kinds.contains(relationship.kind.rawValue), case .part(let target) = relationship.target
                        else { return nil }
                        return target
                    }
                ).count
                #expect(total >= found && (total == 0) == (found == 0), "\(name): \(kinds)")
            }
        }
    }

    @Test(arguments: ["r:id=\"\"", ""])
    func aSheetWithoutARelationshipIdHasNoPart(attribute: String) async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let workbook =
            "<workbook xmlns=\"\(main)\" xmlns:r=\"\(relationships)\"><sheets>"
            + "<sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/>"
            + "<sheet name=\"M\" sheetId=\"2\" state=\"veryHidden\" \(attribute)/></sheets></workbook>"
        try await withFile(zip(smallWorkbook(workbook: workbook)), extension: "xlsx") { url in
            let output = try #require(try await analyze(url, with: StructureAnalyzer()).output)
            #expect(output.report.sheets.map { $0.part?.rawValue } == ["/xl/worksheets/sheet1.xml", nil])
            #expect(findingNames(output.findings, of: "A-02") == ["sheetPartMissing", "veryHiddenSheets"])
            let missing = output.findings.first { $0.code.rawValue == "A-02.sheetPartMissing" }
            #expect(missing?.subjects == [.sheet(.tabIndex(1))])
        }
    }

    @Test func anUnreadableSheetKeepsTheRestOfTheReport() async throws {
        let parts = smallWorkbook(sheet: "<!DOCTYPE a [<!ENTITY e \"x\">]><a/>")
        try await withFile(zip(parts), extension: "xlsx") { url in
            let output = try #require(try await analyze(url, with: StructureAnalyzer()).output)
            #expect(output.report.sheets.map(\.dimension) == [.unavailable(.malformed)])
            #expect(output.report.definedNames == .value(DefinedNameCounts()))
            #expect(findingNames(output.findings, of: "A-02") == ["partUnreadable"])
        }
    }

    @Test func aPartOfTheOtherVariantIsReported() async throws {
        let parts = smallWorkbook(sheet: "<worksheet xmlns=\"http://purl.oclc.org/ooxml/spreadsheetml/main\"/>")
        try await withFile(zip(parts), extension: "xlsx") { url in
            let output = try #require(try await analyze(url, with: StructureAnalyzer()).output)
            let mixed = output.findings.first { $0.code.rawValue == "A-02.mixedConformance" }
            #expect(mixed?.subjects == [.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))])
        }
    }
}
