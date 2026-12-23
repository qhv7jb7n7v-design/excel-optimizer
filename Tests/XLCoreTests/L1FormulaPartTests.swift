import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L1 of the workbook and other parts with formulas (design 4.2, T13; ADR-0013): copies made by plans of NAME-001 and
// LINK-001 pass, copies that differ from the plan and plans that contradict the package do not.

private let main = "http://schemas.openxmlformats.org/"
private let spreadsheet = "\(main)spreadsheetml/2006/main"
private let relationshipsNS = "\(main)officeDocument/2006/relationships"
private let types = "application/vnd.openxmlformats-officedocument."
private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let workbookRels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let table = PartName(rawValue: "/xl/tables/table1.xml")
private func link(_ number: Int) -> PartName { PartName(rawValue: "/xl/externalLinks/externalLink\(number).xml") }

private let workbookText =
    #"<workbook xmlns="\#(spreadsheet)" xmlns:r="\#(relationshipsNS)"><sheets>"#
    + #"<sheet name="S" sheetId="1" r:id="r1"/></sheets><externalReferences><externalReference r:id="L1"/>"#
    + #"<externalReference r:id="L2"/><externalReference r:id="L3"/></externalReferences><definedNames>"#
    + #"<definedName name="Dead">[1]Data!$A$1</definedName><definedName name="Bad" hidden="1">#REF!</definedName>"#
    + #"<definedName name="Live">[2]Data!$A$1</definedName></definedNames></workbook>"#

private func relationship(_ id: String, _ type: String, _ target: String, external: Bool = false) -> String {
    #"<Relationship Id="\#(id)" Type="\#(relationshipsNS)/\#(type)" Target="\#(target)""#
        + (external ? #" TargetMode="External"/>"# : "/>")
}

private func rels(_ items: String...) -> String {
    #"<Relationships xmlns="\#(main)package/2006/relationships">\#(items.joined())</Relationships>"#
}

private func override(_ part: PartName, _ type: String) -> String {
    #"<Override PartName="\#(part.rawValue)" ContentType="\#(types)spreadsheetml.\#(type)+xml"/>"#
}

/// Three links, the last two in use: one by a name, one by a column of a table.
private func sourceBytes() -> [UInt8] {
    var parts = smallWorkbook(
        workbook: workbookText,
        sheet: #"<worksheet xmlns="\#(spreadsheet)"><sheetData/></worksheet>"#)
    parts[0].data = Array(
        String(decoding: parts[0].data, as: UTF8.self).replacing(
            "</Types>",
            with: override(sheet, "worksheet") + override(table, "table")
                + (1...3).map { override(link($0), "externalLink") }.joined() + "</Types>"
        ).utf8)
    parts[3] = PackagePart(
        "xl/_rels/workbook.xml.rels",
        rels(
            relationship("r1", "worksheet", "worksheets/sheet1.xml"),
            (1...3).map { relationship("L\($0)", "externalLink", "externalLinks/externalLink\($0).xml") }.joined()))
    parts.append(
        PackagePart("xl/worksheets/_rels/sheet1.xml.rels", rels(relationship("t1", "table", "../tables/table1.xml"))))
    parts.append(
        PackagePart(
            "xl/tables/table1.xml",
            #"<table xmlns="\#(spreadsheet)"><calculatedColumnFormula>[3]Data!A1+[2]Data!B1</calculatedColumnFormula>"#
                + "</table>"))
    for number in 1...3 {
        parts.append(
            PackagePart(
                "xl/externalLinks/externalLink\(number).xml",
                #"<externalLink xmlns="\#(spreadsheet)" xmlns:r="\#(relationshipsNS)">"#
                    + #"<externalBook r:id="x1"/></externalLink>"#))
        parts.append(
            PackagePart(
                "xl/externalLinks/_rels/externalLink\(number).xml.rels",
                rels(relationship("x1", "externalLinkPath", "Book\(number).xlsx", external: true))))
    }
    return zip(parts)
}

private func count(_ number: UInt32, _ count: Int = 1) -> LinkCount { LinkCount(number: number, count: count) }

/// Written by hand, as the modules would.
private let basis = BookBasis(
    workbook: workbook, names: 3,
    candidates: [
        NameCandidate(index: 0, group: .external, names: [], holds: [1], numbers: [count(1)]),
        NameCandidate(index: 1, group: .broken, names: [], holds: [], numbers: []),
    ],
    links: (1...3).map {
        BookLink(part: link($0), relationship: "L\($0)", hasRelationships: true, isHeld: false, isMovable: true)
    },
    places: [
        NumberedPart(part: workbook, isSheet: false, counts: [count(2)]),
        NumberedPart(part: table, isSheet: false, counts: [count(2), count(3)]),
    ])

private let opportunities = [
    ("NAME-001.external", BookChangePart.names(.external)), ("NAME-001.broken", .names(.broken)), ("LINK-001", .links),
].map {
    OptimizationOpportunity(
        id: OpportunityID(rawValue: $0.0), risk: .medium, confirmations: [.definedNameRemoval],
        changeSet: ChangeSet([], book: BookChange(basis: basis, part: $0.1)))
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1book-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func content(_ part: PartName, of url: URL) async throws -> String {
    let found = await preflight(url, limits: ReadLimits(), log: QuietLog())
    let package = try #require(found.package as? ZipPackage)
    let stream = try package.stream(part)
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { return String(decoding: bytes, as: UTF8.self) }
        bytes += chunk[..<count]
    }
}

private func execute(_ plan: ExecutionPlan, _ source: URL, to target: URL) async throws -> ExecutionReport {
    try await Executor.execute(
        ExecutionRequest(
            plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
            source: source),
        source: await preflight(source, limits: ReadLimits(), log: QuietLog()), progress: NoExecutionProgress())
}

private struct Book {
    let folder: URL
    let source: URL
    let preflighted: PreflightResult
    let package: ZipPackage
    let sha256: String

    init() async throws {
        folder = try temporaryFolder()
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
        let selection = opportunities.map(\.id).filter { ids?.contains($0.rawValue) ?? true }
        return try Planner(policy: preflighted.policy, opportunities: opportunities).plan(selection: Set(selection))
    }

    /// Writes the plan as `Executor` does; `replacing` puts other content into an entry, planned or not.
    func write(_ plan: ExecutionPlan, replacing: [PartName: String] = [:]) async throws -> URL {
        let writer = ZipWriter(source: package.file, index: package.index)
        let transformer = try PartTransformer(plan: plan, package: package, xmlLimits: ReadLimits(), writer: writer)
        var actions = transformer.actions
        var data: [Int: ZipReplacementData] = [:]
        for entry in package.index.physicalOrder {
            if case .replace? = actions[entry] { data[entry] = try await transformer.replacement(entry) }
        }
        for (part, text) in replacing {
            let bytes = Array(text.utf8)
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

    /// The failures of the correct copy with `part` changed by `damage`.
    func failures(_ part: PartName, damage: (String) -> String) async throws -> [L1Failure] {
        let plan = try plan()
        let good = try await content(part, of: try await write(plan))
        let bad = damage(good)
        #expect(bad != good, "the damage changed nothing")
        return try validate(try await write(plan, replacing: [part: bad]), plan)
    }

    /// The failures of a copy written by a plan with one action changed.
    func failures(changing part: PartName, to action: PartAction?) async throws -> [L1Failure] {
        let plan = try plan()
        let forged = Self.plan(
            plan.changes.compactMap { change in
                guard change.part == part else { return change }
                return action.map { PlannedChange(part: part, action: $0, contributions: change.contributions) }
            })
        return try validate(try await write(forged), forged)
    }

    static func plan(_ changes: [PlannedChange]) -> ExecutionPlan {
        ExecutionPlan(selected: [], changes: changes, scope: .full, requiredConfirmations: [])
    }
}

private func failure(_ check: L1Check, _ reason: L1Reason, _ part: PartName) -> L1Failure {
    L1Failure(check, reason, subjects: [.part(part)])
}

@Suite struct L1FormulaPartTests {
    @Test func everySelectionIsWritten() async throws {
        let book = try await Book()
        defer { book.remove() }
        let before = try Data(contentsOf: book.source)
        for mask in 1..<(1 << opportunities.count) {
            let ids = opportunities.indices.filter { mask & (1 << $0) != 0 }.map { opportunities[$0].id.rawValue }
            let plan = try book.plan(Set(ids))
            guard !plan.changes.isEmpty else {
                #expect(ids == ["LINK-001"])  // the name still holds the link
                continue
            }
            let report = try await execute(plan, book.source, to: book.folder.appending(path: "copy\(mask).xlsx"))
            #expect(report.l1.failures == [], "\(ids)")
        }
        #expect(try Data(contentsOf: book.source) == before)
        let copy = book.folder.appending(path: "copy7.xlsx")
        #expect(
            try await content(workbook, of: copy).hasSuffix(
                #"<externalReferences><externalReference r:id="L2"/><externalReference r:id="L3"/>"#
                    + #"</externalReferences><definedNames><definedName name="Live">[1]Data!$A$1</definedName>"#
                    + "</definedNames></workbook>"))
        #expect(try await content(table, of: copy).contains(">[2]Data!A1+[1]Data!B1<"))
    }

    // MARK: the fixtures whose sheets keep their numbers

    static let fixtures: [(String, names: IndexedCut?, links: IndexedCut?)] = [
        ("LINK-001/pos_all.xlsx", nil, IndexedCut(total: 3, indices: [0, 1, 2])),
        ("LINK-001/pos_unused_last.xlsx", nil, IndexedCut(total: 2, indices: [1])),
        ("NAME-001/pos_unused.xlsx", IndexedCut(total: 3, indices: [0]), nil),
        ("NAME-001/pos_groups_all.xlsx", IndexedCut(total: 2, indices: [0, 1]), nil),
        ("NAME-001/neg_vba_names.xlsm", IndexedCut(total: 9, indices: [3]), nil),
    ]

    @Test(arguments: fixtures)
    func aFixtureIsWritten(_ name: String, names: IndexedCut?, links: IndexedCut?) async throws {
        func cut(_ selector: ElementSelector) -> XMLEdit {
            XMLEdit(selector: selector, removal: .element, expectedMatches: 1)
        }
        let numbers = (links?.indices ?? []).map { Int($0) + 1 }
        var changes = [PartChange(part: workbook, action: .editFormulas(FormulaPartEdit(names: names, links: links)))]
        if !numbers.isEmpty {
            changes += [
                PartChange(
                    part: workbookRels, action: .edit(numbers.map { cut(.relationship(id: "rIdL\($0)")) })),
                PartChange(
                    part: .contentTypes, action: .edit(numbers.map { cut(.contentTypeOverride(part: link($0))) })),
            ]
            changes += numbers.flatMap {
                [
                    PartChange(part: link($0), action: .delete),
                    PartChange(part: link($0).relationshipsPart, action: .delete),
                ]
            }
        }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let plan = Book.plan(changes.map { PlannedChange(part: $0.part, action: $0.action, contributions: []) })
        let source = Fixtures.url(name)
        let report = try await execute(plan, source, to: folder.appending(path: "copy.\(source.pathExtension)"))
        #expect(report.l1.failures == [])
    }

    // MARK: copies that are not what the plan makes

    @Test func aChangedByteIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let damages: [(PartName, String, String)] = [
            (table, "[2]Data!A1", "[1]Data!A1"), (table, "[1]Data!B1", "[2]Data!B1"), (table, "</table>", "</table >"),
            (workbook, "[1]Data", "[2]Data"), (workbook, #"sheetId="1""#, #"sheetId="2""#),
        ]
        for (part, old, new) in damages {
            let found = try await book.failures(part) { $0.replacing(old, with: new) }
            #expect(found == [failure(.editedParts, .bytesDiffer, part)], "\(new)")
        }
    }

    @Test func anotherNameOrLinkIsCountedToo() async throws {
        let book = try await Book()
        defer { book.remove() }
        let live = #"<definedName name="Live">[1]Data!$A$1</definedName>"#
        let damages: [(String, String)] = [
            // the wrong one went, one too many, one changed in its body or its attributes
            (live, #"<definedName name="Dead">[1]Data!$A$1</definedName>"#), (live, ""),
            (live, live.replacing("$A$1", with: "$A$2")), (live, live + live),
            (live, live.replacing("name=", with: #"hidden="1" name="#)),
            (#"<externalReference r:id="L2"/>"#, ""),
            (#""L2"/><externalReference r:id="L3""#, #""L3"/><externalReference r:id="L2""#),
        ]
        for (old, new) in damages {
            let found = try await book.failures(workbook) { $0.replacing(old, with: new) }
            #expect(found.contains(failure(.editedParts, .bytesDiffer, workbook)), "\(new)")
            #expect(found.contains(failure(.editedParts, .modelDiffers, workbook)), "\(new)")
        }
    }

    @Test func aPartLeftAsItWasIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let found = try await book.failures(workbook) { _ in workbookText }
        // the relationship of the first link is gone, and the workbook still names it
        for reason in [L1Reason.bytesDiffer, .modelDiffers, .removedIdReferenced] {
            #expect(found.contains(failure(.editedParts, reason, workbook)), "\(reason)")
        }
        let old = try await content(table, of: book.source)
        #expect(try await book.failures(table) { _ in old } == [failure(.editedParts, .bytesDiffer, table)])
    }

    // MARK: plans that do not fit the package

    @Test func countsTheSourceDoesNotGiveAreCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan()
        let good = try await book.write(plan)
        guard case .editFormulas(let edit)? = plan.changes.first(where: { $0.part == workbook })?.action,
            let numbers = edit.numbers
        else {
            Issue.record("no edit of the workbook")
            return
        }
        let wrong = [
            FormulaPartEdit(names: IndexedCut(total: 4, indices: [0, 1]), links: edit.links, numbers: numbers),
            FormulaPartEdit(names: edit.names, links: IndexedCut(total: 2, indices: [0]), numbers: numbers),
            FormulaPartEdit(
                names: edit.names, links: edit.links,
                numbers: LinkNumbers(moves: numbers.moves, expected: numbers.expected + 1)),
        ]
        for edit in wrong {
            let lying = Book.plan(
                plan.changes.map {
                    $0.part == workbook
                        ? PlannedChange(part: $0.part, action: .editFormulas(edit), contributions: []) : $0
                })
            #expect(try book.validate(good, lying) == [failure(.editedParts, .modelDiffers, workbook)])
        }
    }

    /// The first link leaves the list, and its relationship stays; then the other way round.
    @Test func aLinkGoesOnlyWithItsRelationship() async throws {
        let book = try await Book()
        defer { book.remove() }
        let cut = FormulaPartEdit(links: IndexedCut(total: 3, indices: [0]))
        let alone = Book.plan([PlannedChange(part: workbook, action: .editFormulas(cut), contributions: [])])
        #expect(
            try book.validate(try await book.write(alone), alone)
                == [failure(.opcIntegrity, .declarationLost, workbook)])

        let names = FormulaPartEdit(names: IndexedCut(total: 3, indices: [0, 1]))
        #expect(
            try await book.failures(changing: workbook, to: .editFormulas(names))
                == [failure(.editedParts, .removedIdReferenced, workbook)])
        #expect(
            try await book.failures(changing: workbook, to: nil)
                == [failure(.opcIntegrity, .removedIdReferenced, workbook)])
        // another link than the one whose relationship and part go
        let other = FormulaPartEdit(links: IndexedCut(total: 3, indices: [1]))
        let found = try await book.failures(changing: workbook, to: .editFormulas(other))
        #expect(found.contains(failure(.editedParts, .removedIdReferenced, workbook)))
        #expect(found.contains(failure(.opcIntegrity, .declarationLost, workbook)))
    }

    /// The numbers of a sheet are `SheetCutter`'s to change. Until it can (T5), nothing writes such a plan, and L1 has
    /// no expected sheet to compare with.
    @Test func aSheetWithNumbersIsComparedToo() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let text =
            #"<worksheet xmlns="\#(spreadsheet)"><sheetData><row r="1"><c r="A1"><f>[2]Data!A1</f></c></row>"#
            + "</sheetData></worksheet>"
        let source = folder.appending(path: "source.xlsx")
        let bytes = zip(smallWorkbook(sheet: text))
        try Data(bytes).write(to: source)
        let copy = folder.appending(path: "copy.xlsx")
        try Data(zip(smallWorkbook(sheet: text.replacing("[2]", with: "[1]")))).write(to: copy)
        let numbers = LinkNumbers(moves: [LinkMove(old: 2, new: 1)], expected: 1)
        let plan = Book.plan([
            PlannedChange(part: sheet, action: .editSheet(SheetEdit(numbers: numbers)), contributions: [])
        ])
        let sha256 = SHA256.hash(data: bytes).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        let preflighted = await preflight(source, limits: ReadLimits(), log: QuietLog())
        func reasons(_ url: URL) throws -> [L1Reason] {
            // both archives are stored: only the content is looked at here
            try L1Validator.validate(
                result: try ReadOnlyFile(url: url), source: preflighted, sourceSHA256: sha256, plan: plan
            ).failures.map(\.reason).filter { $0 != .headerFieldsDiffer }
        }
        let ofCopy = try reasons(copy)
        let ofSource = try reasons(source)
        withKnownIssue("SheetCutter does not change numbers before T5", isIntermittent: true) {
            #expect(ofCopy == [])
            #expect(ofSource == [.bytesDiffer])
        }
    }

    @Test func cancellingStopsTheCheck() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan()
        let url = try await book.write(plan)
        let stopped = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try book.validate(url, plan)
                return false
            } catch {
                return error as? L1ValidationError == .cancelled
            }
        }.value
        #expect(stopped)
    }
}
