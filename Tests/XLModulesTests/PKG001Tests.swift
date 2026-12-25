import Foundation
import Testing

@testable import XLModules

// PKG-001 (design 2.2, T9): `Tests/Fixtures/PKG-001/expected.json` through Preflight, the optimizer, the
// Planner and Execution; the stored-part rule (review 2.3, М-1); the limits of the candidate split.

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func strings(_ value: JSONValue?) -> [String] {
    guard case .array(let items) = value else { return [] }
    return items.compactMap { if case .string(let text) = $0 { text } else { nil } }
}

/// Part names carry a leading "/", the fixture rows and ZIP entries do not.
private func entryName(_ part: PartName) -> String { String(part.rawValue.dropFirst()) }

private func crc32(of bytes: [UInt8]) -> UInt32 {
    var value = UInt32.max
    for byte in bytes {
        value ^= UInt32(byte)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
    }
    return ~value
}

private func table(_ value: JSONValue?) -> [String: String] {
    guard case .object(let entries) = value else { return [:] }
    return entries.compactMapValues { if case .string(let text) = $0 { text } else { nil } }
}

/// A folder of its own per test for the result files.
private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-pkg001-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private struct Outcome {
    let gate: PreflightResult
    let output: OptimizerOutput
    let plan: ExecutionPlan?
    let report: ExecutionReport?
    let result: PreflightResult?
    /// Refused by Execution after `SourceIntegrity` (a CRC the policy cannot know before the full read).
    let blocked: [WriteBlocker]
}

/// The whole path of the `xlopt optimize` default: propose, plan with the default selection, execute.
private func process(_ source: URL) async throws -> Outcome {
    let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
    guard let context = gate.context, let package = gate.package else {
        return Outcome(gate: gate, output: OptimizerOutput(), plan: nil, report: nil, result: nil, blocked: [])
    }
    let output = try await PackageRecompression().propose(package, context: context)
    guard !output.opportunities.isEmpty else {
        return Outcome(gate: gate, output: output, plan: nil, report: nil, result: nil, blocked: [])
    }
    let planner = try Planner(policy: gate.policy, opportunities: output.opportunities)
    let plan = try planner.plan(selection: planner.defaultSelection)
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appending(path: "result.xlsx")
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
        source: source)
    let report: ExecutionReport
    do {
        report = try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
    } catch ExecutionError.blocked(let blockers) {
        return Outcome(gate: gate, output: output, plan: plan, report: nil, result: nil, blocked: blockers)
    }
    let result = await preflight(target, limits: ReadLimits(), log: QuietLog())
    return Outcome(gate: gate, output: output, plan: plan, report: report, result: result, blocked: [])
}

@Suite("PKG-001: recompression")
struct PKG001Tests {
    @Test("expected.json: replaced parts, skips, confirmations, blockers")
    func expectedRows() async throws {
        let rows = try expectations("PKG-001")
        #expect(rows.count >= 10)
        for (name, row) in rows.sorted(by: { $0.key < $1.key }) {
            guard case .object(let fields) = row else {
                Issue.record("\(name): not an object")
                continue
            }
            let source = Fixtures.url("PKG-001/\(name)")
            let done = try await process(source)

            if let blockers = fields["writeBlockers"] {
                let seen = done.gate.policy.writeBlockers + done.blocked
                #expect(seen.map(\.rawValue).sorted() == strings(blockers).sorted(), "\(name)")
                #expect(done.report == nil, "\(name): written although it may not be")
                continue
            }
            let expectedSkipped = table(fields["skipped"])
            let reported = Dictionary(
                uniqueKeysWithValues: RecompressionCandidates(
                    index: try #require(done.gate.context).index, trash: [], limits: ReadLimits()
                ).skipped.map { (entryName($0.part), $0.reason.rawValue) })
            // `crcMismatchInSource` belongs to the blockers, not to this module
            #expect(reported == expectedSkipped.filter { $0.value != "crcMismatchInSource" }, "\(name): skipped")
            #expect(
                strings(fields["confirmations"]) == (done.plan?.requiredConfirmations.map(\.rawValue) ?? []),
                "\(name): confirmations")

            let report = try #require(done.report, "\(name): not executed")
            #expect(report.l1.passed, "\(name): L1")
            let outcomes = Dictionary(uniqueKeysWithValues: report.parts.map { (entryName($0.part), $0) })
            if fields["replace"] != nil {
                let replaced = outcomes.filter { $0.value.kind == .recompressed }.keys.sorted()
                #expect(replaced == strings(fields["replace"]), "\(name): replaced")
            }
            for part in strings(fields["keep"]) {
                #expect(outcomes[part]?.kind == .notSmaller, "\(name): \(part) must be kept")
            }
            // every replacement is strictly smaller, and the unpacked bytes (CRC, size) are those of the source
            let sourceIndex = try #require(done.gate.context).index
            let resultIndex = try #require(done.result?.context).index
            for outcome in report.parts {
                #expect(outcome.uncompressedAfter == outcome.uncompressedBefore, "\(name): \(outcome.part)")
                if outcome.kind == .recompressed { #expect(outcome.compressedAfter < outcome.compressedBefore) }
            }
            for entry in sourceIndex.entries {
                guard let part = entry.part else { continue }
                let after = try #require(resultIndex.entry(for: part), "\(name): \(part) is gone")
                #expect(
                    after.crc32 == entry.crc32 && after.uncompressedSize == entry.uncompressedSize, "\(name): \(part)")
            }
            #expect(resultIndex.entries.count == sourceIndex.entries.count, "\(name): entry set")
        }
    }

    @Test("a signed package asks for signedPackage even though only PKG-001 is selected (П-4)")
    func signed() async throws {
        let done = try await process(Fixtures.url("PKG-001/pos_signed.xlsx"))
        #expect(done.plan?.requiredConfirmations == [.signedPackage])
        #expect(done.report != nil)
    }

    @Test("nothing to gain: no part gets smaller and the result keeps every entry as it was")
    func nothingToGain() async throws {
        let done = try await process(Fixtures.url("PKG-001/neg_nothing_to_gain.xlsx"))
        let report = try #require(done.report)
        let kept = report.parts.filter { $0.kind == .notSmaller }.map { entryName($0.part) }
        #expect(Set(["xl/empty.xml", "xl/media/image1.png", "xl/one.xml"]).isSubset(of: Set(kept)))
        // the stored part is not even a candidate
        #expect(report.parts.contains { entryName($0.part) == "xl/stored.xml" } == false)
    }

    // MARK: - M-1: a stored part is never taken

    /// A deflate stream that holds `data` in one stored block: valid method 8, and libdeflate shrinks it.
    private func deflatedStoredBlock(_ data: [UInt8]) -> [UInt8] {
        let length = UInt16(data.count)
        return [0x01, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8((~length) >> 8)] + data
    }

    private func workbookWithStoredPart() -> [UInt8] {
        let text = Array(String(repeating: "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>", count: 40).utf8)
        var parts = smallWorkbook()
        for index in parts.indices where parts[index].name == "xl/worksheets/sheet1.xml" {
            parts[index].method = 8
            parts[index].declaredSize = text.count
            parts[index].crc = nil
            let original = parts[index]
            parts[index] = PackagePart(original.name, bytes: deflatedStoredBlock(text))
            parts[index].method = 8
            parts[index].declaredSize = text.count
            parts[index].crc = crc32(of: text)
        }
        // a stored entry that would shrink a lot if it were taken
        let bulky = Array(String(repeating: "stored-and-compressible ", count: 400).utf8)
        parts.append(PackagePart("xl/stored.xml", bytes: bulky))
        return zip(parts)
    }

    @Test("M-1: a stored part is skipped, never offered, and the save is not refused by L1")
    func storedPartIsNeverTaken() async throws {
        let bytes = workbookWithStoredPart()
        try await withFile(bytes, extension: "xlsx") { source in
            let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
            let context = try #require(gate.context)
            let package = try #require(gate.package)
            let output = try await PackageRecompression().propose(package, context: context)

            let opportunity = try #require(output.opportunities.first)
            let offered = opportunity.changeSet.changes.map { entryName($0.part) }
            #expect(!offered.contains("xl/stored.xml"))
            #expect(offered.contains("xl/worksheets/sheet1.xml"))
            #expect(opportunity.changeSet.changes.allSatisfy { $0.action == .recompressIfSmaller })
            let stored = PartName(rawValue: "/xl/stored.xml")
            let skippedFinding = try #require(
                output.findings.first { $0.code.rawValue == "PKG-001.partSkipped" && $0.subjects == [.part(stored)] })
            #expect(skippedFinding.severity == .info)

            // the whole path: Execution and L1 accept it, the stored entry is copied byte for byte
            let done = try await process(source)
            let report = try #require(done.report)
            #expect(report.l1.passed)
            #expect(report.parts.contains { entryName($0.part) == "xl/stored.xml" } == false)
            let resultIndex = try #require(done.result?.context).index
            let entry = try #require(resultIndex.entry(for: PartName(rawValue: "/xl/stored.xml")))
            #expect(
                entry.method == .stored
                    && entry.compressedSize == Int64(Array("stored-and-compressible ".utf8).count * 400))
        }
    }

    // MARK: - the candidate split

    private func split(_ parts: [PackagePart], limits: ReadLimits = ReadLimits()) async throws
        -> RecompressionCandidates
    {
        try await withFile(zip(parts), extension: "xlsx") { url in
            let gate = await preflight(url, limits: limits, log: QuietLog())
            return RecompressionCandidates(index: try #require(gate.context).index, trash: [], limits: limits)
        }
    }

    @Test("stored and ratio skips; directory entries are no candidates")
    func skips() async throws {
        let big = [UInt8](repeating: 0x41, count: 70)
        var parts = smallWorkbook()
        var bomb = PackagePart("xl/bomb.bin", bytes: deflatedStoredBlock(big))
        bomb.method = 8
        bomb.declaredSize = 2 << 20  // 2 MiB unpacked from 75 bytes: far above 200:1
        bomb.crc = 0
        parts.append(bomb)
        parts.append(PackagePart("xl/stored.xml", bytes: big))
        parts.append(PackagePart("xl/dir/", bytes: []))
        var limits = ReadLimits()
        limits.maxCompressionRatio = 200
        let result = try await split(parts, limits: limits)
        let skipped = Dictionary(uniqueKeysWithValues: result.skipped.map { (entryName($0.part), $0.reason) })
        #expect(skipped["xl/stored.xml"] == .stored)
        #expect(skipped["xl/bomb.bin"] == .limitExceeded)
        #expect(!result.candidates.map { entryName($0) }.contains("xl/dir/"))
    }

    @Test("partTooLargeToReplace takes precedence over the ratio rule; the ratio counts only above 1 MiB")
    func tooLarge() {
        let limits = ReadLimits()
        #expect(
            RecompressionCandidates.skipReason(
                method: .deflated, compressed: 1 << 20, uncompressed: 5 << 30, limits: limits)
                == .partTooLargeToReplace)
        #expect(
            RecompressionCandidates.skipReason(
                method: .deflated, compressed: 1_000, uncompressed: 5_000, limits: limits)
                == nil)
        #expect(
            RecompressionCandidates.skipReason(method: .deflated, compressed: 10, uncompressed: 900_000, limits: limits)
                == nil)
        #expect(
            RecompressionCandidates.skipReason(method: .deflated, compressed: 10, uncompressed: 2 << 20, limits: limits)
                == .limitExceeded)
        // one byte over the limit is over it, as for the reader
        for (uncompressed, reason) in [(Int64(2_000_000), nil), (2_000_001, SkipReason.limitExceeded)] {
            #expect(
                RecompressionCandidates.skipReason(
                    method: .deflated, compressed: 10_000, uncompressed: uncompressed, limits: limits) == reason)
        }
        #expect(
            RecompressionCandidates.skipReason(method: .stored, compressed: 10, uncompressed: 10, limits: limits)
                == .stored)
    }

    @Test("a workbook with no candidate reports nothingToGain and offers nothing")
    func noCandidates() async throws {
        let parts = smallWorkbook().map { part -> PackagePart in part }  // all stored (method 0)
        try await withFile(zip(parts), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
            let output = try await PackageRecompression().propose(
                try #require(gate.package), context: try #require(gate.context))
            #expect(output.opportunities.isEmpty)
            #expect(output.findings.map(\.code.rawValue).contains("PKG-001.nothingToGain"))
        }
    }

    @Test("the heuristic is 24 % of the file, capped by what the candidates weigh")
    func heuristic() {
        let optimizer = PackageRecompression()
        #expect(optimizer.heuristic(candidateBytes: 1_000, fileSize: 10_000).bytes == 1_000)
        #expect(optimizer.heuristic(candidateBytes: 1_000, fileSize: 2_000).bytes == 480)
    }
}
