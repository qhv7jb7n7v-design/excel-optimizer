import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// Dry run and savings estimate (design 2.2, section 6; T14): the estimate is the write's result to the byte,
// the opportunities plus "service" add up to the difference of sizes, a change of selection does not compress
// a part again, and an opportunity that saves nothing is reported as such.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func open(_ fixture: String) async -> PreflightResult {
    await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: SilentLog())
}

private let pkg001 = OpportunityID(rawValue: "PKG-001")
private let pkg003 = OpportunityID(rawValue: "PKG-003")
private let printer = OpportunityID(rawValue: "META-001.printerSettings")

/// PKG-001: every deflated part, replaced only if smaller; `only` limits it to some parts.
private func recompression(_ result: PreflightResult, only: Set<PartName>? = nil) throws -> OptimizationOpportunity {
    let index = try #require(result.context?.index)
    let changes = index.entries.compactMap { entry -> PartChange? in
        guard let part = entry.part, entry.method == .deflated else { return nil }
        if let only, !only.contains(part) { return nil }
        return PartChange(part: part, action: .recompressIfSmaller)
    }
    return OptimizationOpportunity(
        id: pkg001, risk: .low, heuristic: SizeEstimate(bytes: 100, confidence: Fixed1(rounding: 0.5)),
        changeSet: ChangeSet(changes))
}

private func override(_ part: String) -> PartChange {
    PartChange(
        part: .contentTypes,
        action: .edit([
            XMLEdit(
                selector: .contentTypeOverride(part: PartName(rawValue: part)), removal: .element, expectedMatches: 1)
        ]))
}

private func relationship(_ rels: String, _ id: String) -> PartChange {
    PartChange(
        part: PartName(rawValue: rels),
        action: .edit([XMLEdit(selector: .relationship(id: id), removal: .element, expectedMatches: 1)]))
}

/// PKG-003 on `PKG-003/pos_calcchain.xlsx`: the part, its relationship and its Override.
private func calcChain() -> OptimizationOpportunity {
    let part = "/xl/calcChain.xml"
    // two edits of one part cannot be listed twice: the Override edit is the only one of `[Content_Types].xml`
    return OptimizationOpportunity(
        id: pkg003, risk: .low, heuristic: SizeEstimate(bytes: 200, confidence: Fixed1(rounding: 1)),
        changeSet: ChangeSet([
            PartChange(part: PartName(rawValue: part), action: .delete),
            relationship("/xl/_rels/workbook.xml.rels", "rId2"), override(part),
        ]))
}

/// META-001 printerSettings on `META-001/pos_printer_settings.xlsx`: the part, its relationship and the cut of
/// its Override and the cut of the sheet's `pageSetup`.
private func printerSettings() -> OptimizationOpportunity {
    let cut = XMLEdit(
        selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
        expectedMatches: 1)
    return OptimizationOpportunity(
        id: printer, risk: .medium, confirmations: [.printerSettingsReset],
        changeSet: ChangeSet([
            PartChange(part: PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), action: .delete),
            relationship("/xl/worksheets/_rels/sheet1.xml.rels", "rId1"),
            override("/xl/printerSettings/printerSettings1.bin"),
            PartChange(part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), action: .edit([cut])),
        ]))
}

private func subsets(_ ids: [OpportunityID]) -> [Set<OpportunityID>] {
    var result: [Set<OpportunityID>] = [[]]
    for id in ids { result += result.map { $0.union([id]) } }
    return result.filter { !$0.isEmpty }
}

/// The file `Executor` writes for the same selection.
private func write(
    _ fixture: String, _ result: PreflightResult, planner: Planner, selection: Set<OpportunityID>
) async throws -> (report: ExecutionReport, size: Int64) {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-dryrun-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appending(path: "out.xlsx")
    let request = ExecutionRequest(
        plan: try planner.plan(selection: selection), granted: Set(WriteConfirmation.allCases),
        destination: .sibling(target, overwrite: false), source: Fixtures.url(fixture))
    let report = try await Executor.execute(request, source: result, progress: NoExecutionProgress())
    let size = try #require(try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int64)
    return (report, size)
}

@Suite struct DryRunTests {
    private struct Case: Sendable {
        let fixture: String
        let make: @Sendable (PreflightResult) throws -> [OptimizationOpportunity]
    }

    private static let cases: [Case] = [
        Case(fixture: "PKG-001/pos_weak_deflate.xlsx") { [try recompression($0)] },
        Case(fixture: "PKG-001/pos_data_descriptor.xlsx") { [try recompression($0)] },
        Case(fixture: "PKG-003/pos_calcchain.xlsx") { [try recompression($0), calcChain()] },
        Case(fixture: "META-001/pos_printer_settings.xlsx") { [try recompression($0), printerSettings()] },
    ]

    // MARK: Estimate = fact

    @Test(arguments: cases) private func theEstimateIsTheWrittenFileToTheByte(_ item: Case) async throws {
        let result = await open(item.fixture)
        let opportunities = try item.make(result)
        let planner = try Planner(policy: result.policy, opportunities: opportunities)
        let dryRun = try DryRun(source: result, planner: planner)
        for selection in subsets(opportunities.map(\.id)) {
            let estimate = try await dryRun.estimate(selection: selection)
            let (report, size) = try await write(item.fixture, result, planner: planner, selection: selection)
            #expect(estimate.resultSize == size, "\(item.fixture) \(selection.sorted())")
            #expect(estimate.resultSize == report.resultSize)
            #expect(estimate.sourceSize == report.sourceSize)
            #expect(estimate.parts == report.parts)
            #expect(estimate.becameZip64 == report.becameZip64)
            #expect(estimate.selected == report.selected)
            // the opportunities and "service" make up the difference of sizes
            #expect(estimate.savings.reduce(0) { $0 + $1.bytes } + estimate.overhead == estimate.saved)
            #expect(estimate.saved == report.saved)
            // В-2: the write itself says what each opportunity saved: the dry run's figures, to the byte
            #expect(estimate.savings == report.savings, "\(item.fixture) \(selection.sorted())")
            #expect(estimate.overhead == report.overhead)
            #expect(report.savings.reduce(0) { $0 + $1.bytes } + report.overhead == report.saved)
        }
    }

    @Test func serviceIsTheDroppedDescriptors() async throws {
        let fixture = "PKG-001/pos_data_descriptor.xlsx"
        let result = await open(fixture)
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result)])
        let estimate = try await DryRun(source: result, planner: planner).estimate(selection: [pkg001])
        let index = try #require(result.context?.index)
        let replaced = Set(estimate.parts.filter { $0.kind == .recompressed }.map(\.part))
        let descriptors = index.entries.filter { $0.part.map(replaced.contains) ?? false }
            .reduce(Int64(0)) { $0 + $1.dataDescriptorLength }
        #expect(descriptors > 0)
        let unaccounted = index.unaccounted.reduce(Int64(0)) { $0 + $1.length }
        #expect(estimate.overhead == descriptors + unaccounted)
    }

    @Test func eachOpportunityGetsWhatItRemoved() async throws {
        let fixture = "PKG-003/pos_calcchain.xlsx"
        let result = await open(fixture)
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result), calcChain()])
        let estimate = try await DryRun(source: result, planner: planner).estimateAll()
        let calc = try #require(estimate.savings.first { $0.id == pkg003 })
        let index = try #require(result.context?.index)
        let deleted = try #require(index.entries.first { $0.part == PartName(rawValue: "/xl/calcChain.xml") })
        // the footprint of the deleted part, plus what the two edits took off the relationships and the Override
        #expect(calc.bytes >= deleted.footprint)
        #expect(calc.verdict == .saves)
    }

    // MARK: Cache

    @Test func aChangeOfSelectionCompressesNothingAgain() async throws {
        for item in Self.cases {
            let result = await open(item.fixture)
            let opportunities = try item.make(result)
            let dryRun = try DryRun(
                source: result, planner: try Planner(policy: result.policy, opportunities: opportunities))
            _ = try await dryRun.estimateAll()
            #expect(!(await dryRun.compressionLog).isEmpty)
            // every selection once: a part that was never compressed with this action is compressed now (a part the
            // full plan deleted, and PKG-001 alone recompresses) ...
            for selection in subsets(opportunities.map(\.id)) { _ = try await dryRun.estimate(selection: selection) }
            let first = await dryRun.compressionLog
            #expect(Set(first).count == first.count, "\(item.fixture): a part was compressed twice with one action")
            // ... and every selection again: nothing
            for selection in subsets(opportunities.map(\.id)).reversed() {
                _ = try await dryRun.estimate(selection: selection)
            }
            #expect(await dryRun.compressionLog == first, "\(item.fixture): the second round compressed")
        }
    }

    @Test func theEditedSheetIsCompressedTwiceAndNoMore() async throws {
        let result = await open("META-001/pos_printer_settings.xlsx")
        let planner = try Planner(
            policy: result.policy, opportunities: [try recompression(result), printerSettings()])
        let dryRun = try DryRun(source: result, planner: planner)
        _ = try await dryRun.estimateAll()
        _ = try await dryRun.estimate(selection: [pkg001])
        _ = try await dryRun.estimate(selection: [printer])
        let sheet = "/xl/worksheets/sheet1.xml".lowercased()
        // once with the cut (the full plan), once as it was (r(orig), for PKG-001's share)
        #expect(await dryRun.compressionLog.filter { $0.part == sheet }.count == 2)
    }

    // MARK: Nothing to gain

    @Test func anOpportunityThatSavesNothingIsNotOffered() async throws {
        // Parts the codec cannot make smaller: found by compressing, as `propose` cannot know them.
        var found: (fixture: String, parts: Set<PartName>)?
        for fixture in [
            "PKG-001/pos_weak_deflate.xlsx", "PKG-001/neg_nothing_to_gain.xlsx", "PKG-003/pos_calcchain.xlsx",
        ] {
            let result = await open(fixture)
            let planner = try Planner(policy: result.policy, opportunities: [try recompression(result)])
            let estimate = try await DryRun(source: result, planner: planner).estimateAll()
            let stuck = Set(estimate.parts.filter { $0.kind == .notSmaller }.map(\.part))
            if !stuck.isEmpty {
                found = (fixture, stuck)
                break
            }
        }
        let (fixture, parts) = try #require(found)
        let result = await open(fixture)
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result, only: parts)])
        let estimate = try await DryRun(source: result, planner: planner).estimateAll()

        #expect(estimate.nothingToGain == [pkg001])
        #expect(estimate.offered.isEmpty)
        let saving = try #require(estimate.savings.first)
        #expect(saving.bytes == 0)
        #expect(saving.verdict == .nothingToGain)
        #expect(estimate.parts.allSatisfy { $0.kind == .notSmaller })
        // and the write agrees: the same size, every part copied raw
        let (report, size) = try await write(fixture, result, planner: planner, selection: [pkg001])
        #expect(estimate.resultSize == size)
        #expect(report.parts.allSatisfy { $0.kind == .notSmaller })
    }

    @Test func nothingToGainIsPerSelection() async throws {
        let result = await open("PKG-003/pos_calcchain.xlsx")
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result), calcChain()])
        let estimate = try await DryRun(source: result, planner: planner).estimate(selection: [pkg003])
        #expect(estimate.nothingToGain.isEmpty)
        #expect(estimate.offered == [pkg003])
    }

    // MARK: Heuristic

    @Test func theHeuristicSumsTheOptimizersFigures() async throws {
        let result = await open("PKG-003/pos_calcchain.xlsx")
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result), calcChain()])
        let dryRun = try DryRun(source: result, planner: planner)
        let both = await dryRun.heuristic(selection: [pkg001, pkg003])
        #expect(both.bytes == 300)
        #expect(both.confidence == Fixed1(rounding: 0.5))
        #expect(both.perOpportunity.count == 2)
        let exact = await dryRun.heuristic(selection: [pkg003])
        #expect(exact.bytes == 200)
        #expect(exact.confidence == Fixed1(rounding: 1))
        #expect(await dryRun.heuristic(selection: []).bytes == 0)
    }

    // MARK: Errors

    @Test func anXlsbIsEstimatedAndAnUnknownIdIsRefused() async throws {
        let result = await open("PKG-001/pos_xlsb.xlsb")
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result)])
        let dryRun = try DryRun(source: result, planner: planner)
        let estimate = try await dryRun.estimate(selection: [pkg001])
        #expect(estimate.resultSize <= estimate.sourceSize)
        let unknown = OpportunityID(rawValue: "NOPE")
        await #expect(throws: ExecutionError.plan(.unknownOpportunity(unknown))) {
            try await dryRun.estimate(selection: [unknown])
        }
    }
}

// MARK: - The split of an edited part (6.2)

@Suite struct AttributionTests {
    private let rels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")

    private func outcome(_ kind: PartOutcome.Kind, before: Int64, after: Int64, footprint: Int64 = 0) -> PartOutcome {
        PartOutcome(
            part: rels, kind: kind, compressedBefore: before, compressedAfter: after, uncompressedBefore: 0,
            uncompressedAfter: 0, footprintBefore: footprint)
    }

    private func edit(_ matches: Int) -> PartAction {
        .edit([XMLEdit(selector: .relationship(id: "rId\(matches)"), removal: .element, expectedMatches: matches)])
    }

    private func plan(_ contributions: [Contribution], action: PartAction) -> ExecutionPlan {
        ExecutionPlan(
            selected: Set(contributions.map(\.opportunity)).sorted(),
            changes: [PlannedChange(part: rels, action: action, contributions: contributions)], scope: .packageOnly,
            requiredConfirmations: [])
    }

    @Test func anEditedPartGoesToPKG001AndToTheEditorsByCuts() {
        let a = OpportunityID(rawValue: "A")
        let b = OpportunityID(rawValue: "B")
        let contributions = [
            Contribution(opportunity: a, action: edit(1)), Contribution(opportunity: b, action: edit(2)),
            Contribution(opportunity: pkg001, action: .recompressIfSmaller),
        ]
        // 100 → 59: 41 in all; PKG-001 alone would have made it 90 (10); 31 left for the editors, 1 : 2
        let shares = Attribution.attribute(
            plan: plan(contributions, action: edit(3)), outcomes: [outcome(.edited, before: 100, after: 59)],
            originals: [rels.asciiLowercased: 90])
        #expect(shares[pkg001] == 10)
        #expect(shares[a] == 11)  // 10 and the remainder of the division
        #expect(shares[b] == 20)
        #expect(shares.values.reduce(0, +) == 41)
    }

    @Test func withoutPKG001TheEditorsTakeAll() {
        let a = OpportunityID(rawValue: "A")
        let shares = Attribution.attribute(
            plan: plan([Contribution(opportunity: a, action: edit(1))], action: edit(1)),
            outcomes: [outcome(.edited, before: 100, after: 59)], originals: [:])
        #expect(shares == [a: 41])
    }

    @Test func aDeletionGivesTheFootprintAndANotSmallerPartGivesZero() {
        let a = OpportunityID(rawValue: "A")
        let deleted = Attribution.attribute(
            plan: plan([Contribution(opportunity: a, action: .delete)], action: .delete),
            outcomes: [outcome(.deleted, before: 50, after: 0, footprint: 130)], originals: [:])
        #expect(deleted == [a: 130])
        let stuck = Attribution.attribute(
            plan: plan([Contribution(opportunity: pkg001, action: .recompressIfSmaller)], action: .recompressIfSmaller),
            outcomes: [outcome(.notSmaller, before: 50, after: 50)], originals: [:])
        #expect(stuck == [pkg001: 0])
    }

    @Test func aPartPKG001MadeNoSmallerGivesItNothingOutOfTheEdit() {
        let a = OpportunityID(rawValue: "A")
        let contributions = [
            Contribution(opportunity: a, action: edit(1)),
            Contribution(opportunity: pkg001, action: .recompressIfSmaller),
        ]
        let shares = Attribution.attribute(
            plan: plan(contributions, action: edit(1)), outcomes: [outcome(.edited, before: 100, after: 80)],
            originals: [rels.asciiLowercased: 120])
        #expect(shares[pkg001] == 0)
        #expect(shares[a] == 20)
    }

    // MARK: В-2: the write measures, nothing is compressed twice

    /// How many times a write compressed each part, and the parts R-2 says may be measured one more time:
    /// edited parts that PKG-001 also asked for (`r(orig)`).
    private func compressions(
        _ fixture: String, _ opportunities: [OptimizationOpportunity]
    ) async throws -> (counts: [String: Int], measuredAgain: Set<String>) {
        let result = await open(fixture)
        let planner = try Planner(policy: result.policy, opportunities: opportunities)
        let plan = try planner.plan(selection: Set(opportunities.map(\.id)))
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-once-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = ExecutionRequest(
            plan: plan, granted: Set(WriteConfirmation.allCases),
            destination: .sibling(folder.appending(path: "out.xlsx"), overwrite: false), source: Fixtures.url(fixture))
        let seen = Mutex<[String]>([])
        var hooks = Executor.Hooks()
        hooks.compressed = { part in seen.withLock { $0.append(part.rawValue) } }
        _ = try await Executor.execute(
            request, source: result, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
        let again = plan.changes.filter {
            guard $0.recompressionRequested, case .edit = $0.action else { return false }
            return true
        }.map(\.part.rawValue)
        return (seen.withLock { $0 }.reduce(into: [:]) { $0[$1, default: 0] += 1 }, Set(again))
    }

    @Test(arguments: [
        "PKG-001/pos_weak_deflate.xlsx", "PKG-003/pos_calcchain.xlsx", "META-001/pos_printer_settings.xlsx",
    ])
    func aWriteCompressesEachPartOnce(_ fixture: String) async throws {
        let result = await open(fixture)
        var opportunities = [try recompression(result)]
        if fixture.hasPrefix("PKG-003") { opportunities.append(calcChain()) }
        if fixture.hasPrefix("META-001") { opportunities.append(printerSettings()) }
        let (counts, again) = try await compressions(fixture, opportunities)
        #expect(!counts.isEmpty)
        for (part, count) in counts {
            // R-2: the one extra compression is `r(orig)` of an edited part PKG-001 also asked for
            #expect(count == (again.contains(part) ? 2 : 1), "\(fixture) \(part) ×\(count)")
        }
        #expect(counts["/xl/calcChain.xml"] == nil, "a deleted part is not compressed")
    }

    @Test func theExtraCompressionIsOnlyWithPKG001() async throws {
        let fixture = "META-001/pos_printer_settings.xlsx"
        let (counts, again) = try await compressions(fixture, [printerSettings()])
        #expect(again.isEmpty)
        #expect(counts.values.allSatisfy { $0 == 1 }, "\(counts)")
    }

    @Test func requireSavingLeavesNothingWhenNoOpportunitySaves() async throws {
        let fixture = "PKG-001/pos_weak_deflate.xlsx"
        let result = await open(fixture)
        let planner = try Planner(policy: result.policy, opportunities: [try recompression(result)])
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-none-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // the first write is already as small as our codec makes it
        let once = folder.appending(path: "once.xlsx")
        let plan = try planner.plan(selection: [pkg001])
        _ = try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: [], destination: .sibling(once, overwrite: false), source: Fixtures.url(fixture)),
            source: result, progress: NoExecutionProgress())

        let second = await preflight(once, limits: ReadLimits(), log: SilentLog())
        let again = try Planner(policy: second.policy, opportunities: [try recompression(second)])
        let target = folder.appending(path: "twice.xlsx")
        let secondPlan = try again.plan(selection: [pkg001])
        do throws(ExecutionError) {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: secondPlan, granted: [],
                    destination: .sibling(target, overwrite: false), source: once, requireSaving: true),
                source: second, progress: NoExecutionProgress())
            Issue.record("expected nothingToGain")
        } catch {
            guard case .nothingToGain(let report) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(report.savings.allSatisfy { $0.verdict == .nothingToGain })
            #expect(report.offered.isEmpty)
        }
        // no target and no temporary file
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["once.xlsx"])
    }
}
