import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L1 of a sheet changed by rule (design 3.2, T15; ADR-0012): the correct result of every combination of
// operations passes; a result that differs from the source with the patches of the plan does not.
// Results are written by `ZipWriter`, with the content of an entry replaced where a test wants damage.

private let main = "http://schemas.openxmlformats.org/"
private let relationshipsNS = "\(main)officeDocument/2006/relationships"
private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let sheetRels = PartName(rawValue: "/xl/worksheets/_rels/sheet1.xml.rels")
private let printer = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let sheetSubject = ObjectRef.part(sheetPart)

private func block(_ areas: String, _ priority: Int) -> String {
    #"<conditionalFormatting sqref="\#(areas)"><cfRule type="expression" priority="\#(priority)">"#
        + "<formula>1</formula></cfRule></conditionalFormatting>"
}

private let sheetText =
    #"<worksheet xmlns="\#(main)spreadsheetml/2006/main" xmlns:r="\#(relationshipsNS)">"#
    + #"<dimension ref="A1:C9"/><cols><col min="1" max="1" width="9" style="1"/>"#
    + #"<col min="3" max="3" width="9" style="1"/></cols><sheetData><row r="1"><c r="A1"><v>1</v></c>"#
    + #"<c r="C1" s="1"/></row><row r="8" s="1" customFormat="1"/><row r="9"><c r="B9"/></row></sheetData>"#
    + block("A1", 1) + block("A2", 2) + #"<pageSetup orientation="landscape" r:id="rId1"/></worksheet>"#

private let basis = SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: [])
private let formats = [
    FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:A2", rules: [0])]),
    FormatBlockEdit(block: 1, rules: 1, groups: []),
]
private let pageCut = XMLEdit(
    selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
    expectedMatches: 1)

private func tally() throws -> SheetTally {
    try SheetCutter.count(basis: basis, input: [], in: MemoryByteSource(Array(sheetText.utf8)), limits: ReadLimits())
}

private func changes() throws -> [(String, [PartChange])] {
    let counts = try tally()
    func one(_ action: PartAction) -> [PartChange] { [PartChange(part: sheetPart, action: action)] }
    let relationship = XMLEdit(selector: .relationship(id: "rId1"), removal: .element, expectedMatches: 1)
    return [
        ("RANGE-001", one(.editSheet(SheetEdit(basis: basis, cells: CellTrim(expected: counts.cellCounts))))),
        (
            "RANGE-002",
            one(.editSheet(SheetEdit(basis: basis, lines: LineStyleTrim(input: [], expected: counts.lineCounts))))
        ),
        ("RANGE-003", one(.editSheet(SheetEdit(formats: formats)))),
        (
            "META-001",
            [
                PartChange(part: printer, action: .delete),
                PartChange(part: sheetRels, action: .edit([relationship])),
            ] + one(.edit([pageCut]))
        ),
        ("PKG-001", one(.recompressIfSmaller)),
    ]
}

private func sourceBytes() -> [UInt8] {
    var parts = smallWorkbook(sheet: sheetText)
    let types = String(decoding: parts[0].data, as: UTF8.self)
    parts[0].data = Array(
        types.replacing(
            "</Types>",
            with: #"<Default Extension="bin" ContentType="application/vnd.openxmlformats-officedocument."#
                + #"spreadsheetml.printerSettings"/></Types>"#
        ).utf8)
    parts.append(
        PackagePart(
            "xl/worksheets/_rels/sheet1.xml.rels",
            #"<Relationships xmlns="\#(main)package/2006/relationships"><Relationship Id="rId1" "#
                + #"Type="\#(relationshipsNS)/printerSettings" "#
                + #"Target="../printerSettings/printerSettings1.bin"/></Relationships>"#))
    parts.append(PackagePart("xl/printerSettings/printerSettings1.bin", String(repeating: "7", count: 64)))
    return zip(parts)
}

private struct Book {
    let folder: URL
    let source: URL
    let preflighted: PreflightResult
    let package: ZipPackage
    let sha256: String

    init() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1sheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        source = folder.appending(path: "source.xlsx")
        let bytes = sourceBytes()
        try Data(bytes).write(to: source)
        preflighted = await preflight(source, limits: ReadLimits(), log: QuietLog())
        package = try #require(preflighted.package as? ZipPackage)
        sha256 = SHA256.hash(data: bytes).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        #expect(preflighted.policy.writeBlockers.isEmpty)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func plan(_ ids: Set<String>? = nil) throws -> ExecutionPlan {
        let opportunities = try changes().map {
            OptimizationOpportunity(id: OpportunityID(rawValue: $0.0), risk: .low, changeSet: ChangeSet($0.1))
        }
        let selection = opportunities.map(\.id).filter { ids?.contains($0.rawValue) ?? true }
        return try Planner(policy: preflighted.policy, opportunities: opportunities).plan(selection: Set(selection))
    }

    /// The content the plan gives a part.
    func content(_ part: PartName, of url: URL) async throws -> [UInt8] {
        let found = await preflight(url, limits: ReadLimits(), log: QuietLog())
        let package = try #require(found.package as? ZipPackage)
        let stream = try package.stream(part)
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { return bytes }
            bytes += chunk[..<count]
        }
    }

    /// Writes the plan as `Executor` does; `replacing` puts other content into an entry, planned or not.
    func write(_ plan: ExecutionPlan, replacing: [PartName: [UInt8]] = [:]) async throws -> URL {
        let writer = ZipWriter(source: package.file, index: package.index)
        let transformer = try PartTransformer(plan: plan, package: package, xmlLimits: ReadLimits(), writer: writer)
        var actions = transformer.actions
        var data: [Int: ZipReplacementData] = [:]
        for entry in package.index.physicalOrder {
            if case .replace? = actions[entry] { data[entry] = try await transformer.replacement(entry) }
        }
        for (part, bytes) in replacing {
            let entry = try #require(writer.entry(of: part))
            actions[entry] = .replace(onlyIfSmaller: false)
            data[entry] = .compressed(
                bytes.withUnsafeBytes { Deflater.compress($0) }, crc32: PartChecksum.crc32(bytes),
                uncompressedSize: UInt64(bytes.count))
        }
        let url = folder.appending(path: "result-\(UUID().uuidString).xlsx")
        let file = try OutputFile(creating: url)
        _ = try await writer.write(to: file, actions: actions) { entry in
            guard let found = data[entry] else { throw ExecutionError.unwritable(reason: "unplannedEntry") }
            return found
        }
        try file.close()
        return url
    }

    func validate(_ url: URL, _ plan: ExecutionPlan) throws -> [L1Failure] {
        try L1Validator.validate(
            result: try ReadOnlyFile(url: url), source: preflighted, sourceSHA256: sha256, plan: plan
        ).failures
    }

    /// The failures of a result whose sheet is the correct one changed by `damage`.
    func failures(
        _ ids: Set<String>?, damage: (inout String) -> Void
    ) async throws -> [L1Failure] {
        let plan = try plan(ids)
        let good = try await write(plan)
        var text = String(decoding: try await content(sheetPart, of: good), as: UTF8.self)
        let before = text
        damage(&text)
        #expect(text != before, "the damage changed nothing")
        return try validate(try await write(plan, replacing: [sheetPart: Array(text.utf8)]), plan)
    }
}

private let bytesDiffer = L1Failure(.editedParts, .bytesDiffer, subjects: [sheetSubject])
private let countsDiffer = L1Failure(.editedParts, .modelDiffers, subjects: [sheetSubject])

@Suite struct L1SheetEditTests {
    @Test func everyCombinationPasses() async throws {
        let book = try await Book()
        defer { book.remove() }
        let ids = try changes().map(\.0)
        var sheets = 0
        // not PKG-001 alone: the builder stores its entries, and PKG-001 is never offered a stored part
        for mask in 1..<(1 << ids.count) where mask != 1 << (ids.count - 1) {
            let plan = try book.plan(Set(ids.indices.filter { mask & (1 << $0) != 0 }.map { ids[$0] }))
            #expect(try book.validate(try await book.write(plan), plan) == [], "\(plan.selected)")
            if case .editSheet? = plan.changes.first(where: { $0.part == sheetPart })?.action { sheets += 1 }
        }
        // every mask with one of the three range operations
        #expect(sheets == 28)
    }

    static let selections: [Set<String>] = [
        ["RANGE-001"], ["RANGE-002"], ["RANGE-003"], ["RANGE-001", "RANGE-002", "RANGE-003", "META-001", "PKG-001"],
    ]

    @Test(arguments: selections)
    func aChangedAddedOrMissingByteIsCaught(selection: Set<String>) async throws {
        let book = try await Book()
        defer { book.remove() }
        let damages: [(inout String) -> Void] = [
            { $0 = $0.replacing("<v>1</v>", with: "<v>2</v>") },
            { $0 = $0.replacing("<v>1</v>", with: "<v>1 </v>") },
            { $0 = $0.replacing("<v>1</v>", with: "<v></v>") },
            { $0 += " " },
            { $0 = $0.replacing("</worksheet>", with: "</worksheet >") },
        ]
        for damage in damages {
            #expect(try await book.failures(selection, damage: damage) == [bytesDiffer])
        }
    }

    @Test(arguments: selections)
    func aSheetLeftAsItWasIsCaught(selection: Set<String>) async throws {
        let book = try await Book()
        defer { book.remove() }
        let failures = try await book.failures(selection) { $0 = sheetText }
        #expect(failures.contains(bytesDiffer))
    }

    @Test func countsThePlanDoesNotFindInTheSourceAreCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let counts = try tally()
        let cells = CellTrim(
            expected: CellTrimCounts(cells: counts.cellCounts.cells + 1, rows: counts.cellCounts.rows))
        let wrong: [(Set<String>, SheetEdit)] = [
            (["RANGE-001"], SheetEdit(basis: basis, cells: cells)),
            (
                ["RANGE-003"],
                SheetEdit(formats: [FormatBlockEdit(block: 0, rules: 2, groups: formats[0].groups), formats[1]])
            ),
        ]
        for (selection, edit) in wrong {
            let plan = try book.plan(selection)
            let result = try await book.write(plan)
            let lying = ExecutionPlan(
                selected: plan.selected,
                changes: [PlannedChange(part: sheetPart, action: .editSheet(edit), contributions: [])],
                scope: .full, requiredConfirmations: [])
            #expect(try book.validate(result, lying) == [countsDiffer], "\(selection)")
        }
    }

    @Test func anotherPartChangedBesideTheSheetIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan(["RANGE-001"])
        for part in [workbook, printer] {
            let other = try await book.content(part, of: book.source) + Array(" ".utf8)
            let result = try await book.write(plan, replacing: [part: other])
            let failures = try book.validate(result, plan)
            #expect(failures.contains { $0.check == .untouchedBytes && $0.subjects == [.part(part)] }, "\(part)")
            #expect(!failures.contains { $0.check == .editedParts })
        }
    }

    @Test func aSheetStoredInsteadOfDeflatedIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan(["RANGE-001"])
        let url = try await book.write(plan)
        var bytes = [UInt8](try Data(contentsOf: url))
        let name = Array("xl/worksheets/sheet1.xml".utf8)
        var patched = 0
        // the method field of the local header (offset 8) and of the directory record (offset 10)
        for (signature, method, nameAt) in [([0x50, 0x4B, 3, 4], 8, 30), ([0x50, 0x4B, 1, 2], 10, 46)] {
            for start in 0..<(bytes.count - nameAt - name.count)
            where bytes[start..<(start + 4)].elementsEqual(signature.map(UInt8.init))
                && bytes[(start + nameAt)..<(start + nameAt + name.count)].elementsEqual(name)
            {
                bytes[start + method] = 0
                patched += 1
            }
        }
        #expect(patched == 2)
        try Data(bytes).write(to: url)
        let failures = try book.validate(url, plan)
        #expect(failures.contains(L1Failure(.editedParts, .headerFieldsDiffer, subjects: [sheetSubject])))
    }

    /// META-001 rules hold on a sheet that also changes by rule.
    @Test func aRemovedRelationshipStillReferencedIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        // the `.rels` loses rId1, and the sheet edit forgets to cut `pageSetup/@r:id`
        let plan = try book.plan(["META-001", "RANGE-001"])
        let edit = SheetEdit(basis: basis, cells: CellTrim(expected: try tally().cellCounts))
        let forgetful = ExecutionPlan(
            selected: plan.selected,
            changes: plan.changes.map {
                $0.part == sheetPart
                    ? PlannedChange(part: $0.part, action: .editSheet(edit), contributions: $0.contributions) : $0
            },
            scope: plan.scope, requiredConfirmations: [])
        let result = try await book.write(forgetful)
        #expect(
            try book.validate(result, forgetful)
                == [L1Failure(.editedParts, .removedIdReferenced, subjects: [sheetSubject])])

        // the plan cuts it, the result keeps it
        let kept = try await book.write(plan, replacing: [sheetPart: try await book.content(sheetPart, of: result)])
        let failures = try book.validate(kept, plan)
        for reason in [L1Reason.bytesDiffer, .selectorStillMatches, .removedIdReferenced] {
            #expect(failures.contains(L1Failure(.editedParts, reason, subjects: [sheetSubject])), "\(reason)")
        }
    }

    @Test func cancellingStopsTheCheck() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan(["RANGE-001"])
        let url = try await book.write(plan)
        let whole = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try book.validate(url, plan)
                return false
            } catch {
                return error as? L1ValidationError == .cancelled
            }
        }.value
        #expect(whole)
        // and inside the check of the sheet, not only before it
        guard case .editSheet(let edit)? = plan.changes.first?.action else {
            Issue.record("no sheet edit")
            return
        }
        let found = await preflight(url, limits: ReadLimits(), log: QuietLog())
        let written = try #require(found.package as? ZipPackage)
        let inside = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            let run = L1Run(
                result: book.package.file, source: book.preflighted, sourceSHA256: book.sha256, plan: plan,
                rewritten: [:])
            do throws(L1ValidationError) {
                try run.checkSheet(
                    sheetPart, sheetPart, edit: edit, sourceReader: book.package, resultReader: written,
                    limits: ReadLimits(), subject: sheetSubject)
                return false
            } catch {
                return run.failures.isEmpty  // cancelled, and nothing blamed on the files
            }
        }.value
        #expect(inside)
    }
}

// MARK: - time

/// Release only: XLOPT_L1_BENCH_FILE (a workbook) and XLOPT_L1_BENCH_PART (its sheet). All styles look alike, so
/// the whole tail goes (RANGE-001). Prints times and sizes, nothing of the content.
@Suite struct L1SheetEditBenchmark {
    private static let environment = ProcessInfo.processInfo.environment

    private final class Probe: XMLEventHandler {
        static let vocabulary = XMLVocabulary(
            [XMLName(.spreadsheetML, "c"), XMLName(.spreadsheetML, "v"), XMLName(.spreadsheetML, "f")]
                + [XMLName(.spreadsheetML, "is"), XMLName(nil, "r")])
        private let cell = vocabulary.id(of: XMLName(.spreadsheetML, "c"))
        private let reference = vocabulary.id(of: XMLName(nil, "r"))
        private var current: XMLCellAddress?
        var maxRow = 0
        var maxColumn = 0

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            if element.name == cell {
                current = reference.flatMap { element.cellAddress($0).value }
            } else if element.name != nil, let current {
                maxRow = max(maxRow, current.row)
                maxColumn = max(maxColumn, current.column)
            }
            return .proceed
        }
    }

    @Test(.enabled(if: environment["XLOPT_L1_BENCH_FILE"] != nil && environment["XLOPT_L1_BENCH_PART"] != nil))
    func aLargeSheet() async throws {
        let source = URL(filePath: try #require(Self.environment["XLOPT_L1_BENCH_FILE"]))
        let part = PartName(rawValue: try #require(Self.environment["XLOPT_L1_BENCH_PART"]))
        let preflighted = await preflight(source, limits: ReadLimits(), log: QuietLog())
        let package = try #require(preflighted.package as? ZipPackage)
        let probe = Probe()
        _ = try XMLReader(vocabulary: Probe.vocabulary, limits: ReadLimits()).parse(
            try package.stream(part), handler: probe)
        let basis = SheetBasis(
            boundary: DataBoundary(maxRow: probe.maxRow, maxColumn: probe.maxColumn),
            styleClasses: [UInt32](repeating: 0, count: 70_000), keep: [])
        let counts = try SheetCutter.count(basis: basis, input: nil, in: try package.stream(part), limits: ReadLimits())
        let edit = SheetEdit(basis: basis, cells: CellTrim(expected: counts.cellCounts))
        let plan = ExecutionPlan(
            selected: [], changes: [PlannedChange(part: part, action: .editSheet(edit), contributions: [])],
            scope: .full, requiredConfirmations: [])
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "result.xlsx")
        let integrity = try SourceIntegrity.verify(preflighted)
        let report = try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases),
                destination: .sibling(target, overwrite: false), source: source),
            source: preflighted, integrity: integrity, progress: NoExecutionProgress())
        let start = Foundation.clock()
        var l1: L1Report?
        let wall = try ContinuousClock().measure {
            l1 = try L1Validator.validate(
                result: try ReadOnlyFile(url: target), source: preflighted, sourceSHA256: integrity.sha256, plan: plan)
        }
        let processor = Double(Foundation.clock() - start) / Double(CLOCKS_PER_SEC)
        #expect(l1?.passed == true)
        let sheet = try #require(report.parts.first)
        print(
            "BENCH L1: \(String(format: "%.2f", wall / .seconds(1))) s, processor \(String(format: "%.2f", processor)) s;"
                + " sheet \(sheet.uncompressedBefore) -> \(sheet.uncompressedAfter) bytes, file \(report.sourceSize)")
    }
}
