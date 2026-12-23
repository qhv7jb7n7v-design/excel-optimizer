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

/// About 1.8 MiB.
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

private func compressed(_ text: String, storedPrefix: Int = 0) -> [UInt8] {
    Array(text.utf8).withUnsafeBytes { Deflater.compress($0, storedPrefix: storedPrefix) }
}

private func streamed(_ text: String, storedPrefix: Int64 = 0) throws -> [UInt8] {
    let sink = MemorySink()
    let source = MemoryByteSource(Array(text.utf8))
    _ = try Deflater.stream(from: source, to: sink, storedPrefix: storedPrefix) { false }
    return sink.bytes
}

/// Any reader's inflate, here zlib through the reader of the package.
private func inflated(_ data: [UInt8], size: Int) async throws -> [UInt8] {
    var part = PackagePart("a.bin", "")
    (part.data, part.method, part.declaredSize) = (data, 8, size)
    part.crc = PartChecksum.crc32(Array(editedText.utf8))
    var limits = ReadLimits()
    limits.maxCompressionRatio = .max
    return try await withFile(zip([part]), extension: "zip") { [limits] url in
        let file = try ReadOnlyFile(url: url)
        let package = ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
            budget: DecompressionBudget(limit: 1 << 30))
        return try package.stream(PartName(zipEntryName: "a.bin")).readAll(maxBytes: 1 << 30)
    }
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

/// The dry run and the write of one workbook. `sourcePrefix`: how much of its sheet is stored, all by default.
private func run(
    sourcePrefix: Int = .max, ratio: Int64, recompress: Bool, edit: Bool,
    hooks: Executor.Hooks = Executor.Hooks()
) async throws -> Outcome {
    var parts = smallWorkbook()
    var sheet = PackagePart("xl/worksheets/sheet1.xml", "")
    sheet.data = compressed(sheetText, storedPrefix: sourcePrefix)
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
        let dryRun = try DryRun(source: source, planner: planner, bufferLimit: hooks.bufferLimit)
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
        let best = compressed(sheetText)
        let outcome = try await run(ratio: bound(sheetText, best.count), recompress: true, edit: false)
        let report = try agreed(outcome)
        #expect(report.parts.map(\.kind) == [.recompressed])
        #expect(outcome.data == best)
        #expect(outcome.isReadable)
    }

    @Test func recompressionBeyondTheLimitKeepsTheSourceBytes() async throws {
        let best = compressed(sheetText)
        let outcome = try await run(ratio: bound(sheetText, best.count) - 1, recompress: true, edit: false)
        let report = try agreed(outcome)
        #expect(report.parts.map(\.kind) == [.notSmaller])
        #expect(report.savings.map(\.bytes) == [0])
        #expect(outcome.data == compressed(sheetText, storedPrefix: .max))
        #expect(outcome.isReadable)
    }

    // MARK: Edited

    @Test(arguments: [false, true])
    func anEditUpToTheLimitUsesTheUsualLevel(recompress: Bool) async throws {
        let best = compressed(editedText)
        let outcome = try await run(ratio: bound(editedText, best.count), recompress: recompress, edit: true)
        _ = try agreed(outcome)
        #expect(outcome.data == best)
        #expect(outcome.isReadable)
    }

    /// Buffered, and streamed as a part above 256 MiB is: the threshold is lowered, the way is the same.
    @Test(arguments: [false, true], [false, true])
    func anEditBeyondTheLimitStaysJustWithinIt(recompress: Bool, streams: Bool) async throws {
        let usual = streams ? try streamed(editedText) : compressed(editedText)
        let ratio = bound(editedText, usual.count) - 2
        var hooks = Executor.Hooks()
        if streams { hooks.bufferLimit = 1 << 20 }
        let outcome = try await run(ratio: ratio, recompress: recompress, edit: true, hooks: hooks)
        let report = try agreed(outcome)
        #expect(report.parts.first { $0.part == sheetPart }?.kind == .edited)
        #expect(outcome.isReadable)
        #expect(outcome.data != usual)
        var limits = ReadLimits()
        limits.maxCompressionRatio = ratio
        let least = Int(limits.leastCompressedSize(uncompressed: Int64(editedText.utf8.count)))
        #expect(outcome.data.count >= least && outcome.data.count < least + least / 20)
        #expect(try await inflated(outcome.data, size: editedText.utf8.count) == Array(editedText.utf8))
        // PKG-001 alone would have kept the source bytes: it saves nothing here, the edit gets it all
        if recompress { #expect(report.savings.first { $0.id == pkg001 }?.bytes == 0) }
    }

    /// The copy again: nothing to gain, the part keeps its bytes.
    @Test func theCopyIsNotRecompressedAgain() async throws {
        let ratio = bound(sheetText, compressed(sheetText).count) - 2
        var limits = ReadLimits()
        limits.maxCompressionRatio = ratio
        let least = limits.leastCompressedSize(uncompressed: Int64(sheetText.utf8.count))
        var prefix = StoredPrefix(size: Int64(sheetText.utf8.count))
        var data = compressed(sheetText)
        while prefix.grow(from: Int64(data.count), to: least) {
            data = compressed(sheetText, storedPrefix: Int(prefix.length))
        }
        let outcome = try await run(sourcePrefix: Int(prefix.length), ratio: ratio, recompress: true, edit: false)
        #expect(try agreed(outcome).parts.map(\.kind) == [.notSmaller])
        #expect(outcome.data == data)
        #expect(outcome.isReadable)
    }

    // MARK: The stored beginning

    @Test(arguments: [0, 1, 65_535, 65_536, 200_000, Int.max])
    func aStoredBeginningKeepsTheContent(prefix: Int) async throws {
        let content = Array(editedText.utf8)
        for data in [
            compressed(editedText, storedPrefix: prefix),
            try streamed(editedText, storedPrefix: Int64(prefix)),
        ] {
            #expect(try await inflated(data, size: content.count) == content)
            #expect(data.count > min(prefix, content.count))
        }
    }

    @Test func theStoredBeginningGrowsUntilThePartIsAllStored() {
        // half of what is stored was compressed data before
        var prefix = StoredPrefix(size: 10_000)
        var lengths: [Int64] = []
        while prefix.grow(from: 100 + prefix.length / 2, to: 740) { lengths.append(prefix.length) }
        #expect(lengths == [714, 1_364])  // 640 and 1/64 of it and 64; then 1 280
        // stored bytes that bring nothing
        prefix = StoredPrefix(size: 10_000)
        lengths = []
        while prefix.grow(from: 100, to: 740) { lengths.append(prefix.length) }
        #expect(lengths == [714, 1_514, 3_139, 6_440, 10_000])
        var enough = StoredPrefix(size: 10_000)
        let grown = enough.grow(from: 100, to: 100)
        #expect(!grown && enough.length == 0)
    }

    // MARK: Beyond the limit in the source already

    @Test(arguments: [false, true])
    func aPartBeyondTheLimitInTheSourceIsTreatedAsBefore(edit: Bool) async throws {
        let text = edit ? editedText : sheetText
        let ratio = bound(sheetText, compressed(sheetText, storedPrefix: 500).count) - 1
        let outcome = try await run(sourcePrefix: 500, ratio: ratio, recompress: !edit, edit: edit)
        // an edit reads the sheet through the parser, which has no ratio limit of its own
        _ = try agreed(outcome)
        #expect(outcome.data == compressed(text))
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
