import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// Copies with styles taken out (design 5.2, 4.3; ADR-0014): the write, the dry run and the shares agree, L1 passes them
// and passes no copy that differs from the plan. L2 passes what is written too; what it refuses is in `L2StyleTests`.

private let main = "http://schemas.openxmlformats.org/"
private let sheetML = "\(main)spreadsheetml/2006/main"
private let revision = "http://schemas.microsoft.com/office/spreadsheetml/2014/revision"
private let styles = StyleFixture.part
private let unusedID = OpportunityID(rawValue: "STYLE-003")
private let equalID = OpportunityID(rawValue: "STYLE-002")
private let packing = OpportunityID(rawValue: "PKG-001")

/// Samples 1 and 3 go with their names; the formats are on 0, 2 and 4.
private let source =
    #"<?xml version="1.0"?><styleSheet xmlns="\#(sheetML)" xmlns:r2="\#(revision)"><fonts count="2"><font><sz val="11"/>"#
    + #"</font><font/></fonts><cellStyleXfs count="5"><xf fontId="0"/><xf fontId="1"/><xf fontId="0" fillId="1"/>"#
    + #"<xf fontId="1" fillId="1"/><xf fontId="1" fillId="0"/></cellStyleXfs><cellXfs count="4"><xf fontId="0"/>"#
    + #"<xf fontId="1" xfId="2"/><xf fontId="1" xfId='4'/><xf xfId="0"/></cellXfs><cellStyles count="5">"#
    + #"<cellStyle name="A" r2:uid="{00000000-0009-0000-0000-000000000001}" xfId="1"/><cellStyle name="B" xfId="2"/><cellStyle name="C" xfId="3"/>"#
    + #"<cellStyle name="D" xfId="4" xmlns:n="urn:new" n:v="1"/><cellStyle name="Normal" xfId="0" builtinId="0"/>"#
    + "</cellStyles>\n<dxfs count=\"1\"><dxf><font><b/></font></dxf></dxfs></styleSheet>"

private let basis = StyleBasis(
    part: styles, samples: 5, formats: 4, formatsBySample: [1, 0, 1, 0, 1],
    names: [
        StyleName(sample: 1, isUnused: true), StyleName(sample: 2, isUnused: false),
        StyleName(sample: 3, isUnused: true), StyleName(sample: 4, isUnused: false),
        StyleName(sample: 0, isUnused: false),
    ])

private func bookBytes(_ stylesText: [UInt8]) -> [UInt8] {
    var parts = smallWorkbook(sheet: #"<worksheet xmlns="\#(sheetML)"><sheetData/></worksheet>"#)
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    parts[0].data = Array(
        String(decoding: parts[0].data, as: UTF8.self).replacing(
            "</Types>",
            with: #"<Override PartName="/xl/worksheets/sheet1.xml" ContentType="\#(type)worksheet+xml"/>"#
                + #"<Override PartName="/xl/styles.xml" ContentType="\#(type)styles+xml"/></Types>"#
        ).utf8)
    parts[3].data = Array(
        String(decoding: parts[3].data, as: UTF8.self).replacing(
            "</Relationships>",
            with: #"<Relationship Id="r2" Type="\#(main)officeDocument/2006/relationships/styles" "#
                + #"Target="styles.xml"/></Relationships>"#
        ).utf8)
    var part = PackagePart("xl/styles.xml", "")
    part.data = stylesText
    parts.append(part)
    return zip(parts)
}

private func execute(_ plan: ExecutionPlan, _ source: URL, to target: URL) async throws -> ExecutionReport {
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
        source: source)
    let book = await preflight(source, limits: ReadLimits(), log: QuietLog())
    let report = try await Executor.execute(request, source: book, integrity: nil, progress: NoExecutionProgress())
    #expect(report.l2?.passed == true)
    return report
}

private func content(_ part: PartName, of url: URL) async throws -> [UInt8] {
    let found = await preflight(url, limits: ReadLimits(), log: QuietLog())
    let stream = try #require(found.package as? ZipPackage).stream(part)
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { return bytes }
        bytes += chunk[..<count]
    }
}

private func opportunities(_ basis: StyleBasis, recompress: Bool = false) -> [OptimizationOpportunity] {
    var list = [
        OptimizationOpportunity(
            id: unusedID, risk: .low, changeSet: ChangeSet([], styles: StyleChange(basis: basis, part: .unusedNames)))
    ]
    if recompress {
        list.append(
            OptimizationOpportunity(
                id: packing, risk: .low, changeSet: ChangeSet([PartChange(part: styles, action: .recompressIfSmaller)]))
        )
    }
    return list
}

private struct Book {
    let folder: URL
    let url: URL
    let opened: PreflightResult
    let package: ZipPackage
    let sha256: String

    init(_ text: String = source) async throws { try await self.init(Array(text.utf8)) }

    init(_ bytes: [UInt8]) async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1styles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appending(path: "source.xlsx")
        let whole = bookBytes(bytes)
        try Data(whole).write(to: url)
        opened = await preflight(url, limits: ReadLimits(), log: QuietLog())
        package = try #require(opened.package as? ZipPackage)
        sha256 = SHA256.hash(data: whole).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        #expect(opened.policy.writeBlockers.isEmpty)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func plan() throws -> ExecutionPlan {
        try Planner(policy: opened.policy, opportunities: opportunities(basis)).plan(selection: [unusedID])
    }

    static func plan(_ edit: StyleSheetEdit) -> ExecutionPlan {
        ExecutionPlan(
            selected: [], changes: [PlannedChange(part: styles, action: .editStyles(edit), contributions: [])],
            scope: .full, requiredConfirmations: [])
    }

    /// The copy with this text for styles, whatever a plan says.
    func write(_ text: String) async throws -> URL {
        let writer = ZipWriter(source: package.file, index: package.index)
        let entry = try #require(writer.entry(of: styles))
        let bytes = Array(text.utf8)
        let target = folder.appending(path: "copy-\(UUID().uuidString).xlsx")
        let file = try OutputFile(creating: target)
        _ = try await writer.write(to: file, actions: [entry: .replace(onlyIfSmaller: false)]) { _ in
            .compressed(
                bytes.withUnsafeBytes { Deflater.compress($0) }, crc32: PartChecksum.crc32(bytes),
                uncompressedSize: UInt64(bytes.count))
        }
        try file.close()
        return target
    }

    func failures(_ text: String, _ plan: ExecutionPlan) async throws -> [L1Failure] {
        try L1Validator.validate(
            result: try ReadOnlyFile(url: try await write(text)), source: opened, sourceSHA256: sha256, plan: plan
        ).failures
    }
}

private func failure(_ reason: L1Reason) -> L1Failure {
    L1Failure(.editedParts, reason, subjects: [.part(styles)])
}

/// What the plan makes of `source`, written by hand.
private let good =
    source.replacing(#"<cellStyleXfs count="5">"#, with: #"<cellStyleXfs count="3">"#)
    .replacing(#"<xf fontId="0"/><xf fontId="1"/>"#, with: #"<xf fontId="0"/>"#)
    .replacing(#"<xf fontId="1" fillId="1"/>"#, with: "")
    .replacing(#"<xf fontId="1" xfId="2"/>"#, with: #"<xf fontId="1" xfId="1"/>"#)
    .replacing("xfId='4'", with: "xfId='2'")
    .replacing(#"<cellStyles count="5">"#, with: #"<cellStyles count="3">"#)
    .replacing(#"<cellStyle name="A" r2:uid="{00000000-0009-0000-0000-000000000001}" xfId="1"/>"#, with: "")
    .replacing(#"<cellStyle name="C" xfId="3"/>"#, with: "")
    .replacing(#"name="B" xfId="2""#, with: #"name="B" xfId="1""#)
    .replacing(#"name="D" xfId="4""#, with: #"name="D" xfId="2""#)

@Suite struct L1StyleTests {
    @Test func theCopyIsWrittenAndPasses() async throws {
        let book = try await Book()
        defer { book.remove() }
        let before = try Data(contentsOf: book.url)
        let target = book.folder.appending(path: "copy.xlsx")
        let report = try await execute(try book.plan(), book.url, to: target)
        #expect(report.l1.failures == [])
        #expect(String(decoding: try await content(styles, of: target), as: UTF8.self) == good)
        #expect(try Data(contentsOf: book.url) == before)
        #expect(try await book.failures(good, try book.plan()) == [])
    }

    @Test(arguments: StyleSheetCutterTests.fixtures.map(\.0))
    func aFixtureIsWritten(_ file: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l1styles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = Fixtures.url("STYLE-003/\(file)")
        let basis = try StyleFixture.basis(file, try await StyleFixture.styles(file))
        let opened = await preflight(url, limits: ReadLimits(), log: QuietLog())
        for recompress in [false, true] {
            let planner = try Planner(
                policy: opened.policy, opportunities: opportunities(basis, recompress: recompress))
            let selection = Set(planner.opportunities.map(\.id))
            let target = folder.appending(path: "copy\(recompress).\(url.pathExtension)")
            let report = try await execute(try planner.plan(selection: selection), url, to: target)
            #expect(report.l1.failures == [])
            let estimate = try await DryRun(source: opened, planner: planner).estimate(selection: selection)
            #expect(estimate.resultSize == report.resultSize)
            #expect(estimate.savings == report.savings)
            #expect(estimate.overhead == report.overhead)
            #expect(estimate.parts == report.parts)
        }
    }

    /// Too large for the buffer: the same content by way of the stream.
    @Test func aStreamedCopyIsTheSame() async throws {
        let book = try await Book()
        defer { book.remove() }
        var hooks = Executor.Hooks()
        hooks.bufferLimit = 100
        let target = book.folder.appending(path: "copy.xlsx")
        let report = try await Executor.execute(
            ExecutionRequest(
                plan: try book.plan(), granted: [], destination: .sibling(target, overwrite: false), source: book.url),
            source: book.opened, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
        #expect(report.l1.failures == [])
        #expect(String(decoding: try await content(styles, of: target), as: UTF8.self) == good)
        #expect(report.l2?.passed == true)
        #expect(report.savings.map(\.id) == [unusedID])
    }

    // MARK: copies that are not what the plan makes

    static let damages: [(String, String)] = [
        // a wrong count, none, one more
        (#"<cellStyles count="3">"#, #"<cellStyles count="5">"#), (#"<cellStyles count="3">"#, "<cellStyles>"),
        (#"<cellStyleXfs count="3">"#, #"<cellStyleXfs count="5">"#),
        // a number past the list, the neighbour, spelled otherwise, gone, added
        (#"<xf fontId="1" xfId="1"/>"#, #"<xf fontId="1" xfId="3"/>"#),
        (#"<xf fontId="1" xfId="1"/>"#, #"<xf fontId="1" xfId="2"/>"#),
        (#"<xf fontId="1" xfId="1"/>"#, #"<xf fontId="1" xfId="x"/>"#),
        (#"<xf fontId="1" xfId="1"/>"#, #"<xf fontId="1"/>"#),
        (#"<cellXfs count="4"><xf fontId="0"/>"#, #"<cellXfs count="4"><xf fontId="0" xfId="0"/>"#),
        (#"name="D" xfId="2""#, #"name="D" xfId="1""#),
        // one name too many, too few, another, in another order
        ("</cellStyles>", #"<cellStyle name="C" xfId="0"/></cellStyles>"#),
        (#"<cellStyle name="B" xfId="1"/>"#, ""), (#"name="B""#, #"name="A""#),
        // samples and formats
        (#"<xf fontId="0" fillId="1"/>"#, ""), (#"<xf fontId="0" fillId="1"/>"#, #"<xf fontId="1" fillId="1"/>"#),
        (
            #"<xf fontId="0" fillId="1"/><xf fontId="1" fillId="0"/>"#,
            #"<xf fontId="1" fillId="0"/><xf fontId="0" fillId="1"/>"#
        ),
        (#"<xf xfId="0"/>"#, ""), (#"<xf xfId="0"/>"#, #"<xf xfId="0"/><xf xfId="0"/>"#),
        // outside the lists
        (#"<sz val="11"/>"#, #"<sz val="12"/>"#), ("<b/>", ""), ("</cellStyles>\n", "</cellStyles>x"),
        (#"<dxfs count="1">"#, #"<dxfs count="2">"#),
    ]

    @Test(arguments: damages)
    func aDamagedCopyIsCaughtTwice(_ old: String, _ new: String) async throws {
        let book = try await Book()
        defer { book.remove() }
        let bad = good.replacing(old, with: new)
        #expect(bad != good)
        #expect(
            try await book.failures(bad, try book.plan()) == [failure(.bytesDiffer), failure(.modelDiffers)])
    }

    /// The bytes alone tell these.
    @Test(arguments: [("'2'", "\"2\""), ("</cellStyles>", "</cellStyles >"), ("<dxfs", "<!-- --><dxfs")])
    func everyByteCounts(_ old: String, _ new: String) async throws {
        let book = try await Book()
        defer { book.remove() }
        #expect(
            try await book.failures(good.replacing(old, with: new), try book.plan()) == [failure(.bytesDiffer)])
    }

    @Test func otherContentIsCaught() async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = try book.plan()
        #expect(try await book.failures(source, plan).contains(failure(.modelDiffers)))
        #expect(try await book.failures(String(good.dropLast(4)), plan).contains(failure(.malformedXML)))
        let root = good.replacing("styleSheet", with: "sheet")
        #expect(try await book.failures(root, plan).contains(failure(.rootChanged)))
    }

    // MARK: plans that do not fit the source

    static let forged: [StyleSheetEdit] = [
        // a name less in the source, a wrong count of numbers, a sample in use, a sample without its new number
        StyleSheetEdit(names: IndexedCut(total: 6, indices: [0])),
        StyleSheetEdit(
            samples: IndexedCut(total: 5, indices: [3]),
            sampleMoves: NumberMoves(moves: [NumberMove(old: 4, new: 3)], expected: 7)),
        StyleSheetEdit(names: IndexedCut(total: 5, indices: [3]), samples: IndexedCut(total: 5, indices: [4])),
        StyleSheetEdit(names: IndexedCut(total: 5, indices: [0]), samples: IndexedCut(total: 5, indices: [1])),
    ]

    @Test(arguments: forged)
    func aPlanOfAnotherBookIsRefused(_ edit: StyleSheetEdit) async throws {
        let book = try await Book()
        defer { book.remove() }
        let plan = Book.plan(edit)
        #expect(try await book.failures(good, plan) == [failure(.modelDiffers)])
        let target = book.folder.appending(path: "copy.xlsx")
        await #expect(throws: ExecutionError.plan(.spliceFailed(part: styles, .countsDiffer))) {
            try await execute(plan, book.url, to: target)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    /// Sample 1 would go with an extension: neither the write nor the check lets it.
    @Test func anExtensionOfASampleIsNotTakenOut() async throws {
        let sample = #"<xf fontId="1"/><xf fontId="0" fillId="1"/>"#
        #expect(source.contains(sample))
        let extended = sample.replacing(
            "<xf fontId=\"1\"/>", with: "<xf fontId=\"1\"><extLst><ext uri=\"u\"/></extLst></xf>")
        let book = try await Book(source.replacing(sample, with: extended))
        defer { book.remove() }
        let target = book.folder.appending(path: "copy.xlsx")
        await #expect(throws: ExecutionError.plan(.spliceFailed(part: styles, .countsDiffer))) {
            try await execute(try book.plan(), book.url, to: target)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try await book.failures(good, try book.plan()) == [failure(.modelDiffers)])
    }

    @Test func stylesInUTF16AreNotEdited() async throws {
        let bytes: [UInt8] = [0xFF, 0xFE] + source.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let book = try await Book(bytes)
        defer { book.remove() }
        let target = book.folder.appending(path: "copy.xlsx")
        await #expect(throws: ExecutionError.plan(.spliceFailed(part: styles, .notUTF8))) {
            try await execute(try book.plan(), book.url, to: target)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try await book.failures(good, try book.plan()) == [failure(.modelDiffers)])
    }

    // MARK: shares

    /// STYLE-003 takes a name and two samples, STYLE-002 a name; its numbers cost `mergeGrowth`.
    private func shares(mergeGrowth: Int64, saved: Int64) -> [OpportunityID: Int64] {
        func cut(_ total: Int, _ indices: UInt32...) -> IndexedCut { IndexedCut(total: total, indices: indices) }
        let shift = NumberMove(old: 9, new: 7)
        let merge = NumberMove(old: 5, new: 6, isMerge: true)
        let unused = StyleSheetEdit(
            names: cut(9, 2), samples: cut(9, 1, 8), sampleMoves: NumberMoves(moves: [shift], expected: 1))
        let equal = StyleSheetEdit(
            names: cut(9, 4), samples: cut(9, 5), sampleMoves: NumberMoves(moves: [merge], expected: 1))
        let whole = StyleSheetEdit(
            names: cut(9, 2, 4), samples: cut(9, 1, 5, 8),
            sampleMoves: NumberMoves(moves: [shift, merge], expected: 2))
        let plan = ExecutionPlan(
            selected: [equalID, unusedID],
            changes: [
                PlannedChange(
                    part: styles, action: .editStyles(whole),
                    contributions: [
                        Contribution(opportunity: equalID, action: .editStyles(equal)),
                        Contribution(opportunity: unusedID, action: .editStyles(unused)),
                    ])
            ], scope: .full, requiredConfirmations: [])
        var tally = StyleSheetTally()
        tally.names = [10, 20]
        tally.samples = [15, 5, 25]
        tally.shiftGrowth = -10
        tally.mergeGrowth = mergeGrowth
        let outcome = PartOutcome(
            part: styles, kind: .edited, compressedBefore: 1_000 + saved, compressedAfter: 1_000,
            uncompressedBefore: 5_000, uncompressedAfter: 4_000, footprintBefore: 0)
        return Attribution.attribute(
            plan: plan, outcomes: [outcome], originals: [:], styles: [styles.asciiLowercased: tally])
    }

    @Test func eachIsGivenWhatItTook() {
        #expect(shares(mergeGrowth: 0, saved: 85) == [unusedID: 60, equalID: 25])
        #expect(shares(mergeGrowth: 5, saved: 80) == [unusedID: 60, equalID: 20])
    }

    /// The merge made numbers longer than what it took out: STYLE-003 keeps its own.
    @Test func aMergeThatCostsPaysAlone() {
        let shares = shares(mergeGrowth: 125, saved: -10)
        #expect(shares[unusedID] == 15)  // 60 bytes at the compression of the new part
        #expect(shares[equalID] == -25)
    }
}
