import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// The writer never makes a part that the reader refuses for its ratio (ADR-0009, item 2; ADR-0002, item 8).
// The limit is set to the exact ratio of the test's own sheet, and one below it.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let attribute = #" r:id="rId9""#
private let settingsPart = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
private let pkg001 = OpportunityID(rawValue: "PKG-001")
private let editor = OpportunityID(rawValue: "TEST-EDIT")

/// About 1.8 MiB; the numbers make weaker levels do visibly worse than level 9.
private let sheetText: String = {
    let main = "http://schemas.openxmlformats.org/"
    let rows = (1...30_000).map {
        #"<row r="\#($0)"><c r="A\#($0)" s="1"><v>\#($0 * 7919 % 101)</v></c></row>"#
    }.joined()
    return #"<worksheet xmlns="\#(main)spreadsheetml/2006/main" "#
        + #"xmlns:r="\#(main)officeDocument/2006/relationships"><sheetData>\#(rows)</sheetData>"#
        + #"<pageSetup orientation="landscape"\#(attribute)/></worksheet>"#
}()
private let editedText = sheetText.replacing(attribute, with: "")

private func fast(_ text: String, level: Int32) throws -> [UInt8] {
    let sink = MemorySink()
    _ = try Deflater.stream(from: MemoryByteSource(Array(text.utf8)), to: sink, level: level) { false }
    return sink.bytes
}

private func compressed(_ text: String, level: Int32) -> [UInt8] {
    Array(text.utf8).withUnsafeBytes { Deflater.compress($0, level: level) }
}

/// The smallest whole limit that accepts these sizes.
private func bound(_ text: String, _ size: Int) -> Int64 {
    Int64((text.utf8.count + size - 1) / size)
}

private struct Outcome {
    let estimate: Result<SavingsEstimate, ExecutionError>
    let written: Result<ExecutionReport, ExecutionError>
    /// The sheet in the result: its compressed bytes, and whether the reader takes it within the limits.
    var data: [UInt8] = []
    var isReadable = false
    var targetExists = false
}

/// The dry run and the write of one workbook whose sheet is compressed at `sourceLevel` (0: stored blocks).
private func run(
    sourceLevel: Int32 = 0, ratio: Int64, recompress: Bool, edit: Bool,
    hooks: Executor.Hooks = Executor.Hooks()
) async throws -> Outcome {
    var parts = smallWorkbook()
    var sheet = PackagePart("xl/worksheets/sheet1.xml", "")
    sheet.data = compressed(sheetText, level: sourceLevel)
    sheet.method = 8
    sheet.declaredSize = sheetText.utf8.count
    sheet.crc = PartChecksum.crc32(Array(sheetText.utf8))
    parts[parts.count - 1] = sheet
    // what the edit cuts from the sheet goes with its relationship and part, or L1 refuses the copy
    let main = "http://schemas.openxmlformats.org/"
    let settings =
        "<Default Extension=\"bin\" ContentType=\"application/vnd.openxmlformats-officedocument."
        + "spreadsheetml.printerSettings\"/></Types>"
    parts[0].data = Array(String(decoding: parts[0].data, as: UTF8.self).replacing("</Types>", with: settings).utf8)
    parts.append(
        PackagePart(
            "xl/worksheets/_rels/sheet1.xml.rels",
            "<Relationships xmlns=\"\(main)package/2006/relationships\"><Relationship Id=\"rId9\" "
                + "Type=\"\(main)officeDocument/2006/relationships/printerSettings\" "
                + "Target=\"../printerSettings/printerSettings1.bin\"/></Relationships>"))
    parts.append(PackagePart("xl/printerSettings/printerSettings1.bin", "settings"))
    var limits = ReadLimits()
    limits.maxCompressionRatio = ratio
    return try await withFile(zip(parts), extension: "xlsx") { [limits] url in
        let source = await preflight(url, limits: limits, log: SilentLog())
        try #require(source.policy.writeBlockers == [])
        var offers: [OptimizationOpportunity] = []
        if recompress {
            let change = PartChange(part: sheetPart, action: .recompressIfSmaller)
            offers.append(OptimizationOpportunity(id: pkg001, risk: .low, changeSet: ChangeSet([change])))
        }
        if edit {
            let cut = XMLEdit(
                selector: .pageSetup(relationshipIds: ["rId9"]),
                removal: .attribute(XMLName(.officeRelationships, "id")), expectedMatches: 1)
            let relationship = XMLEdit(selector: .relationship(id: "rId9"), removal: .element, expectedMatches: 1)
            let changes = [
                PartChange(part: sheetPart, action: .edit([cut])),
                PartChange(part: sheetPart.relationshipsPart, action: .edit([relationship])),
                PartChange(part: settingsPart, action: .delete),
            ]
            offers.append(OptimizationOpportunity(id: editor, risk: .low, changeSet: ChangeSet(changes)))
        }
        let selection = Set(offers.map(\.id))
        let planner = try Planner(policy: source.policy, opportunities: offers)
        let dryRun = try DryRun(source: source, planner: planner)
        let estimate: Result<SavingsEstimate, ExecutionError>
        do throws(ExecutionError) {
            estimate = .success(try await dryRun.estimate(selection: selection))
        } catch {
            estimate = .failure(error)
        }
        let target = url.appendingPathExtension("copy.xlsx")
        defer { try? FileManager.default.removeItem(at: target) }
        let request = ExecutionRequest(
            plan: try planner.plan(selection: selection), granted: [],
            destination: .sibling(target, overwrite: false), source: url)
        do throws(ExecutionError) {
            let report = try await Executor.execute(
                request, source: source, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
            var outcome = Outcome(estimate: estimate, written: .success(report))
            outcome.targetExists = true
            let file = try! ReadOnlyFile(url: target)
            let index = try! ZipArchiveReader.read(file, limits: limits)
            let position = index.position(of: sheetPart)!
            let entry = index.raw.entries[position]
            let bytes = Array(try! Data(contentsOf: target))
            let start = Int(entry.localOffset) + 30 + sheet.name.utf8.count
            outcome.data = Array(bytes[start..<start + Int(entry.compressedSize)])
            let package = ZipPackage(
                file: file, index: index, limits: limits, budget: DecompressionBudget(limit: 1 << 30))
            outcome.isReadable = (try? package.stream(sheetPart).readAll(maxBytes: 1 << 30)) != nil
            return outcome
        } catch {
            var outcome = Outcome(estimate: estimate, written: .failure(error))
            outcome.targetExists = FileManager.default.fileExists(atPath: target.path(percentEncoded: false))
            return outcome
        }
    }
}

/// Estimate = fact, and returns the report.
private func agreed(_ outcome: Outcome) throws -> ExecutionReport {
    let estimate = try outcome.estimate.get()
    let report = try outcome.written.get()
    #expect(estimate.resultSize == report.resultSize)
    #expect(estimate.parts == report.parts)
    #expect(estimate.savings == report.savings)
    #expect(estimate.overhead == report.overhead)
    #expect(report.l1.passed)
    return report
}

@Suite struct RatioLimitTests {
    // MARK: The rule

    @Test func theReaderAndTheWriterShareTheExactBound() {
        let limits = ReadLimits()
        let size: Int64 = 10_000
        #expect(limits.acceptsRatio(uncompressed: 200 * size, compressed: size))
        #expect(!limits.acceptsRatio(uncompressed: 200 * size + 1, compressed: size))
        #expect(limits.acceptsRatio(uncompressed: 1 << 20, compressed: 1))
        #expect(!limits.acceptsRatio(uncompressed: 1 << 20 + 1, compressed: 1))
        #expect(limits.leastCompressedSize(uncompressed: 1 << 20) == 0)
        for uncompressed in [200 * size - 1, 200 * size, 200 * size + 1] {
            let least = limits.leastCompressedSize(uncompressed: uncompressed)
            #expect(limits.acceptsRatio(uncompressed: uncompressed, compressed: least))
            #expect(!limits.acceptsRatio(uncompressed: uncompressed, compressed: least - 1))
        }
        var unbounded = limits
        unbounded.maxCompressionRatio = .max
        #expect(unbounded.leastCompressedSize(uncompressed: 4 << 30) == 0)
    }

    // MARK: Not edited

    @Test func recompressionUpToTheLimitIsTaken() async throws {
        let best = compressed(sheetText, level: 9)
        let outcome = try await run(ratio: bound(sheetText, best.count), recompress: true, edit: false)
        let report = try agreed(outcome)
        #expect(report.parts.map(\.kind) == [.recompressed])
        #expect(outcome.data == best)
        #expect(outcome.isReadable)
    }

    @Test func recompressionBeyondTheLimitKeepsTheSourceBytes() async throws {
        let best = compressed(sheetText, level: 9)
        let outcome = try await run(ratio: bound(sheetText, best.count) - 1, recompress: true, edit: false)
        let report = try agreed(outcome)
        #expect(report.parts.map(\.kind) == [.notSmaller])
        #expect(report.savings.map(\.bytes) == [0])
        #expect(outcome.data == compressed(sheetText, level: 0))
        #expect(outcome.isReadable)
    }

    // MARK: Edited

    @Test(arguments: [false, true])
    func anEditUpToTheLimitUsesTheUsualLevel(recompress: Bool) async throws {
        let best = compressed(editedText, level: 9)
        let outcome = try await run(ratio: bound(editedText, best.count), recompress: recompress, edit: true)
        _ = try agreed(outcome)
        #expect(outcome.data == best)
        #expect(outcome.isReadable)
    }

    @Test(arguments: [false, true])
    func anEditBeyondTheLimitTakesTheNextLevelThatFits(recompress: Bool) async throws {
        let ratio = bound(editedText, compressed(editedText, level: 9).count) - 1
        let expected = try #require(
            ((1...8).reversed().map { compressed(editedText, level: $0) }
                + (1...5).reversed().map { try fast(editedText, level: $0) })
                .first { Int64(editedText.utf8.count) <= ratio * Int64($0.count) })
        let outcome = try await run(ratio: ratio, recompress: recompress, edit: true)
        let report = try agreed(outcome)
        #expect(report.parts.first { $0.part == sheetPart }?.kind == .edited)
        #expect(outcome.data == expected)
        #expect(outcome.isReadable)
        // PKG-001 alone would have kept the source bytes: it saves nothing here, the edit gets it all
        if recompress { #expect(report.savings.first { $0.id == pkg001 }?.bytes == 0) }
    }

    @Test func anEditThatFitsAtNoLevelIsRefused() async throws {
        let sizes =
            try (1...9).map { compressed(editedText, level: $0).count }
            + (1...5).map { try fast(editedText, level: $0).count }
        let ratio = bound(editedText, try #require(sizes.max())) - 1
        let outcome = try await run(ratio: ratio, recompress: true, edit: true)
        #expect(throws: ExecutionError.partOverReadLimit(sheetPart)) { try outcome.estimate.get() }
        #expect(throws: ExecutionError.partOverReadLimit(sheetPart)) { try outcome.written.get() }
        #expect(!outcome.targetExists)
    }

    // MARK: Beyond the limit in the source already

    @Test(arguments: [false, true])
    func aPartBeyondTheLimitInTheSourceIsTreatedAsBefore(edit: Bool) async throws {
        let text = edit ? editedText : sheetText
        let ratio = bound(sheetText, compressed(sheetText, level: 1).count) - 1
        let outcome = try await run(sourceLevel: 1, ratio: ratio, recompress: !edit, edit: edit)
        // an edit reads the sheet through the parser, which has no ratio limit of its own
        _ = try agreed(outcome)
        #expect(outcome.data == compressed(text, level: 9))
        #expect(!outcome.isReadable)
    }

    // MARK: Parts above the buffer

    @Test func theHoldingSinkPassesNothingOnBeforeTheLeastSize() throws {
        let sink = MemorySink()
        let held = HoldingSink(sink, least: 5)
        try held.write([1, 2])
        try held.write([3, 4])
        #expect(sink.bytes.isEmpty && !held.isReleased && held.bytesWritten == 4)
        try held.write([5])
        try held.write([6])
        #expect(sink.bytes == [1, 2, 3, 4, 5, 6] && held.isReleased && held.bytesWritten == 6)
        #expect(HoldingSink(sink, least: 0).isReleased)
    }
}
