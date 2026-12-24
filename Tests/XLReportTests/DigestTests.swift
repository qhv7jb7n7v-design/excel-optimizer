import Foundation
import Testing
import XLReport

@testable import XLModules

// The digests of design 1.7 §3 against the JSON report of the same run: the screen and the export must
// not tell different stories.

private struct Analyzed {
    let weight: WeightMap?
    let structure: WorkbookStructure?
    let images: ImagesReport?
    private let modules: [String: Any]

    init(_ path: String) async throws {
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
        let result = try await runner.run(Fixtures.url(path))
        let reports = result.snapshot.modules.compactMap(\.report)
        weight = reports.lazy.compactMap { $0 as? WeightMap }.first
        structure = reports.lazy.compactMap { $0 as? WorkbookStructure }.first
        images = reports.lazy.compactMap { $0 as? ImagesReport }.first
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
            xloptVersion: "0.0.0-test")
        let data = try ReportExport.encode(report, redaction: testRedaction(.userJSON))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try #require(root["modules"] as? [[String: Any]])
        modules = Dictionary(
            uniqueKeysWithValues: entries.compactMap { entry in
                (entry["module"] as? String).flatMap { name in entry["report"].map { (name, $0) } }
            })
    }

    func report(_ module: String) throws -> [String: Any] {
        try #require(modules[module] as? [String: Any], "no report of \(module)")
    }
}

/// A digest value in the shape it has in the JSON report.
private func json(_ value: some Encodable) throws -> NSObject {
    let data = try ReportExport.document(value, redaction: testRedaction(.userJSON))
    return try #require(try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? NSObject)
}

private func same(
    _ value: some Encodable, _ expected: Any?, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let actual = try json(value)
    #expect(
        actual.isEqual(expected), "\(what): \(actual) != \(String(describing: expected))",
        sourceLocation: sourceLocation)
}

private func rows(_ value: Any?) throws -> [[String: Any]] {
    try #require(value as? [[String: Any]])
}

private func byKey(_ rows: [[String: Any]], _ key: String) -> [String: [String: Any]] {
    Dictionary(rows.compactMap { row in (row[key] as? String).map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
}

private func number(_ row: [String: Any], _ key: String) throws -> Int64 {
    try #require(row[key] as? NSNumber).int64Value
}

private let fixtures = ["A-01", "A-02", "A-03"].flatMap { set in
    ((try? Fixtures.files(set)) ?? []).map { "\(set)/\($0.lastPathComponent)" }
}

@Suite struct DigestTests {
    @Test func theFixturesAreThere() {
        #expect(fixtures.count >= 60)
    }

    @Test(arguments: fixtures)
    func weightMapAgreesWithTheReport(path: String) async throws {
        let analyzed = try await Analyzed(path)
        guard let map = analyzed.weight else { return }
        let digest = WeightMapDigest(map)
        let report = try analyzed.report("A-01")

        try same(digest.fileSize, report["fileSize"], "fileSize")
        let categories = byKey(try rows(report["categories"]), "category")
        #expect(digest.categories.count == categories.count)
        for row in digest.categories {
            let expected = try #require(categories[row.category.rawValue])
            try same(row.footprint, expected["footprint"], "footprint")
            try same(row.compressedSize, expected["compressedSize"], "compressedSize")
            try same(row.uncompressedSize, expected["uncompressedSize"], "uncompressedSize")
            try same(row.partCount, expected["partCount"], "partCount")
            #expect(row.share == Double(row.footprint) / Double(digest.fileSize))
        }
        #expect(digest.categories.map(\.footprint) == digest.categories.map(\.footprint).sorted(by: >))
        #expect(abs(digest.categories.reduce(0) { $0 + $1.share } - 1) < 1e-9)

        let parts = byKey(try rows(report["parts"]), "name")
        #expect(digest.parts.count == parts.count)
        for part in digest.parts { try same(part, parts[part.name.rawValue], part.name.rawValue) }
        #expect(digest.parts.map(\.footprint) == digest.parts.map(\.footprint).sorted(by: >))
        #expect(digest.topParts.map(\.name) == digest.parts.prefix(10).map(\.name))

        let sheets = byKey(try rows(report["sheets"]), "part")
        #expect(digest.sheets.count == sheets.count)
        for sheet in digest.sheets { try same(sheet, sheets[sheet.part.rawValue], sheet.part.rawValue) }
        #expect(digest.sheets.map(\.footprint) == digest.sheets.map(\.footprint).sorted(by: >))

        let unaccounted = try rows(report["unaccounted"]).reduce(0) { try $0 + number($1, "length") }
        #expect(digest.unaccountedBytes == unaccounted)
    }

    @Test(arguments: fixtures)
    func structureAgreesWithTheReport(path: String) async throws {
        let analyzed = try await Analyzed(path)
        guard let structure = analyzed.structure else { return }
        let digest = StructureDigest(structure)
        let report = try analyzed.report("A-02")

        try same(digest.isPackageLevelOnly, report["isPackageLevelOnly"], "isPackageLevelOnly")
        try same(digest.sheetOrderKnown, report["sheetOrderKnown"], "sheetOrderKnown")
        try same(digest.definedNames, report["definedNames"], "definedNames")
        try same(digest.macros, report["macros"], "macros")
        try same(digest.externalLinks, report["externalLinks"], "externalLinks")
        try same(digest.styles, report["styles"], "styles")

        let sheets = try rows(report["sheets"])
        try #require(digest.sheets.count == sheets.count)
        for (sheet, expected) in zip(digest.sheets, sheets) {
            // an optional that is nil has no key in the report
            try same(sheet.index, expected["index"] ?? NSNull(), "index")
            try same(sheet.part, expected["part"] ?? NSNull(), "part")
            try same(sheet.kind, expected["kind"] ?? NSNull(), "kind")
            try same(sheet.name, expected["name"], "name")
            try same(sheet.state, expected["state"], "state")
            try same(sheet.dimension, expected["dimension"], "dimension")
            let tables = try rows(expected["tables"])
            let pivots = try rows(expected["pivotTables"])
            #expect(sheet.tableCount == tables.count)
            #expect(sheet.pivotTableCount == pivots.count)
            try same(sheet.chartCount, expected["chartCount"], "chartCount")
        }
    }

    @Test(arguments: fixtures)
    func imagesAgreeWithTheReport(path: String) async throws {
        let analyzed = try await Analyzed(path)
        guard let images = analyzed.images else { return }
        let digest = ImagesDigest(images)
        let report = try analyzed.report("A-03")

        let all = try rows(report["images"])
        #expect(digest.imageCount == all.count)
        #expect(digest.footprint == (try all.reduce(0) { try $0 + number($1, "footprint") }))
        let byPart = byKey(all, "part")
        for image in digest.topImages { try same(image, byPart[image.part.rawValue], image.part.rawValue) }
        #expect(digest.topImages.count == min(all.count, 10))
        #expect(digest.topImages.map(\.footprint) == digest.topImages.map(\.footprint).sorted(by: >))

        let groups = byKey(try rows(report["duplicateGroups"]), "sha256")
        #expect(digest.duplicateGroups.count == groups.count)
        for group in digest.duplicateGroups { try same(group, groups[group.sha256], group.sha256) }
        #expect(
            digest.redundantFootprint == (try groups.values.reduce(0) { try $0 + number($1, "redundantFootprint") }))
        try same(digest.externalImages, report["externalImages"], "externalImages")
    }

    @Test func pinnedWeightMap() async throws {
        let gap = try await Analyzed("A-01/pos_gap_between_entries.xlsx")
        #expect(WeightMapDigest(try #require(gap.weight)).unaccountedBytes == 1000)

        let binary = try await Analyzed("A-01/pos_xlsb_sheet_names.xlsb")
        let sheets = WeightMapDigest(try #require(binary.weight)).sheets
        #expect(sheets.map(\.part.rawValue) == ["/xl/worksheets/sheet1.bin"])
        guard case .value(let name) = sheets.first?.name else {
            Issue.record("no sheet name")
            return
        }
        #expect(name.value == "Итоги")
    }

    @Test func pinnedStructure() async throws {
        let states = try await Analyzed("A-02/pos_sheet_states.xlsx")
        let digest = StructureDigest(try #require(states.structure))
        #expect(!digest.isPackageLevelOnly)
        #expect(digest.sheets.map(\.index) == [0, 1, 2, 3])
        #expect(
            digest.sheets.map(\.state) == [.value(.hidden), .value(.visible), .value(.veryHidden), .value(.visible)])
        #expect(digest.sheets.last?.dimension == .absent)

        let names = try await Analyzed("A-02/pos_defined_names.xlsx")
        guard case .value(let counts) = StructureDigest(try #require(names.structure)).definedNames else {
            Issue.record("no defined names")
            return
        }
        #expect((counts.total, counts.hidden, counts.local) == (10, 1, 5))
    }

    @Test func binaryWorkbookSaysWhatIsUnavailable() async throws {
        let analyzed = try await Analyzed("A-02/pos_xlsb_structure.xlsb")
        let digest = StructureDigest(try #require(analyzed.structure))
        #expect(digest.isPackageLevelOnly)
        #expect(digest.definedNames == .unavailable(.binaryPart))
        #expect(digest.styles == .unavailable(.binaryPart))
        #expect(digest.sheets.count == 3)
        #expect(digest.sheets.allSatisfy { $0.dimension == .unavailable(.binaryPart) })
        #expect(digest.macros.hasMacros)
        let link = try #require(digest.externalLinks.first)
        #expect(link.kind == .unavailable(.binaryPart))
        guard case .value(let target) = link.target else {
            Issue.record("no target")
            return
        }
        #expect(target.sensitivity == .address)
    }

    @Test func binaryWorkbookImages() async throws {
        let analyzed = try await Analyzed("A-03/pos_xlsb_media.xlsb")
        let digest = ImagesDigest(try #require(analyzed.images))
        #expect(digest.imageCount == 3)
        #expect(
            digest.duplicateGroups.map { $0.parts.map(\.rawValue) } == [
                ["/xl/media/image1.png", "/xl/media/image2.png"]
            ])
        #expect(digest.redundantFootprint > 0)
    }

    @Test func unavailableImageFactsStayUnavailable() async throws {
        let bomb = try await Analyzed("A-03/neg_image_bomb.xlsx")
        let bombImages = try #require(bomb.images)
        let huge = try #require(ImagesDigest(bombImages).topImages.first)
        #expect(huge.effectivePPI == .unavailable(.limitExceeded))

        let emf = try await Analyzed("A-03/pos_ole_preview_emf.xlsx")
        let emfImages = try #require(emf.images)
        let vector = try #require(ImagesDigest(emfImages).topImages.first)
        #expect(vector.pixelSize == .absent)
        #expect(vector.vectorFrameMM == .unavailable(.notInThisVersion))
    }

    /// No fixture has more than ten images or two duplicate groups.
    @Test func imagesAreRankedAndCut() {
        let images = (1...12).map { number in
            ImageInfo(
                part: PartName(rawValue: "/xl/media/image\(number).png"), contentType: nil, formatBySignature: .png,
                formatByContentType: nil, compressedSize: 0, uncompressedSize: 0, footprint: Int64(number % 11),
                sha256: .absent, pixelSize: .absent, vectorFrameMM: .absent, dpi: nil, owner: .workbook,
                isOrphan: false, sameBytesAs: nil, usages: [], effectivePPI: .absent)
        }
        let groups = [("a", 5), ("b", 9), ("c", 5)].map { hash, bytes in
            DuplicateGroup(
                sha256: hash, parts: [], redundantFootprint: Int64(bytes), sameContentType: true,
                involvesSvgPair: false)
        }
        let digest = ImagesDigest(ImagesReport(images: images, duplicateGroups: groups))
        #expect(digest.imageCount == 12)
        #expect(digest.topImages.map(\.footprint) == [10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
        // equal weights: by part name
        #expect(digest.topImages.last?.part.rawValue == "/xl/media/image1.png")
        #expect(digest.duplicateGroups.map(\.sha256) == ["b", "a", "c"])
        #expect(digest.redundantFootprint == 19)
    }
}
