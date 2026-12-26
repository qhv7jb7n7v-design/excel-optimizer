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
        let again = plan.changes.filter(\.isMeasuredTwice).map(\.part.rawValue)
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

    /// М-19: the figures of a dry run replace the extra compression; the report and the copy are the same.
    @Test func aWriteAfterTheDryRunMeasuresNothingAgain() async throws {
        let fixture = "META-001/pos_printer_settings.xlsx"
        let source = await open(fixture)
        let planner = try Planner(
            policy: source.policy, opportunities: [try recompression(source), printerSettings()])
        let plan = try planner.plan(selection: Set(planner.opportunities.map(\.id)))
        let dryRun = try DryRun(source: source, planner: planner)
        #expect(await dryRun.originals(of: plan).isEmpty)
        let estimate = try await dryRun.estimateAll()
        let known = await dryRun.originals(of: plan)
        #expect(!known.isEmpty)
        let again = Set(plan.changes.filter(\.isMeasuredTwice).map(\.part.asciiLowercased))
        let recompressed = plan.changes.filter { $0.action == .recompressIfSmaller }.map(\.part.asciiLowercased)
        #expect(!again.isEmpty && Set(known.keys) == again.union(recompressed))

        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-known-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var copies: [Data] = []
        for originals in [[:], known] {
            let target = folder.appending(path: "out\(copies.count).xlsx")
            let seen = Mutex<[PartName]>([])
            var hooks = Executor.Hooks()
            hooks.compressed = { part in seen.withLock { $0.append(part) } }
            let report = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: Fixtures.url(fixture)),
                source: source, integrity: nil, originals: originals, progress: NoExecutionProgress(), hooks: hooks)
            #expect(report.savings == estimate.savings && report.overhead == estimate.overhead)
            let twice = Dictionary(grouping: seen.withLock { $0 }, by: \.asciiLowercased).filter { $1.count > 1 }
            #expect(Set(twice.keys) == (originals.isEmpty ? again : []))
            copies.append(try Data(contentsOf: target))
        }
        #expect(copies[0] == copies[1])
    }

    /// A part the dry run found no smaller is copied without compressing it to find that out again.
    @Test func aWriteDoesNotCompressWhatWouldBeKept() async throws {
        let fixture = "PKG-001/pos_weak_deflate.xlsx"
        let first = await open(fixture)
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        func write(
            _ source: PreflightResult, _ url: URL, _ name: String, known: Bool
        ) async throws -> (copy: URL, compressed: Int, report: ExecutionReport) {
            let planner = try Planner(policy: source.policy, opportunities: [try recompression(source)])
            let plan = try planner.plan(selection: [pkg001])
            let dryRun = try DryRun(source: source, planner: planner)
            if known { _ = try await dryRun.estimateAll() }
            let target = folder.appending(path: name)
            let seen = Mutex<Int>(0)
            var hooks = Executor.Hooks()
            hooks.compressed = { _ in seen.withLock { $0 += 1 } }
            let report = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: url),
                source: source, integrity: nil, originals: await dryRun.originals(of: plan),
                progress: NoExecutionProgress(), hooks: hooks)
            return (target, seen.withLock { $0 }, report)
        }
        // our codec has written every part of this one
        let ours = try await write(first, Fixtures.url(fixture), "ours.xlsx", known: false).copy
        let source = await preflight(ours, limits: ReadLimits(), log: SilentLog())
        let plain = try await write(source, ours, "plain.xlsx", known: false)
        let quick = try await write(source, ours, "quick.xlsx", known: true)
        #expect(plain.compressed > 0 && quick.compressed == 0)
        #expect(quick.report.parts == plain.report.parts && quick.report.savings == plain.report.savings)
        #expect(try Data(contentsOf: quick.copy) == Data(contentsOf: plain.copy))
    }

    /// The write keeps several large parts in memory; one more beside it raised the peak by up to 190 MB.
    @Test func theExtraCompressionWaitsForTheEndOfTheWrite() async throws {
        let fixture = "META-001/pos_printer_settings.xlsx"
        let source = await open(fixture)
        let planner = try Planner(
            policy: source.policy, opportunities: [try recompression(source), printerSettings()])
        let plan = try planner.plan(selection: Set(planner.opportunities.map(\.id)))
        #expect(!plan.changes.filter(\.isMeasuredTwice).isEmpty)
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let events = Mutex<[String]>([])
        var hooks = Executor.Hooks()
        hooks.written = { _ in events.withLock { $0.append("written") } }
        hooks.measuring = { events.withLock { $0.append("measuring") } }
        _ = try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases),
                destination: .sibling(folder.appending(path: "out.xlsx"), overwrite: false),
                source: Fixtures.url(fixture)),
            source: source, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
        #expect(events.withLock { $0 } == ["written", "measuring"])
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

// MARK: - Sheets edited by rule (ADR-0012, items 3–5; design 3.2, 4.3 and 6; T17)

/// A workbook with one sheet made for these tests, and the operations of 0.3 on it.
final class SheetBook {
    static let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
    static let range1 = OpportunityID(rawValue: "RANGE-001")
    static let range2 = OpportunityID(rawValue: "RANGE-002")
    static let range3 = OpportunityID(rawValue: "RANGE-003")
    static let meta = OpportunityID(rawValue: "META-001")
    static let recompress = OpportunityID(rawValue: "PKG-001")

    // what each operation cuts, as it stands in the sheet
    static let cell = #"<c r="C1" s="1"/>"#
    static let styledRow = #"<row r="8" s="1" customFormat="1"/>"#
    static let emptyRow = #"<row r="9"><c r="B9"/></row>"#
    static let cellOfBoth = #"<c r="D10"/>"#
    static let columnStyle = #" style="1""#
    static let rowStyle = #" s="1" customFormat="1""#
    static let relationship = #" r:id="rId1""#
    static let secondBlock = rules("A2", 2)

    /// The cells of the two rules of the sheet, which RANGE-003 makes one: as short as they can be named...
    static let ranges = "A1:A2 F1:G59999"
    /// ...and the same cells in 60 pieces: nothing changes for L2, and the sheet becomes longer than it was.
    static let rangesInPieces: String = {
        let starts = (0..<60).map { $0 == 0 ? 1 : $0 * 977 + $0 * $0 * 37 % 900 } + [60_000]
        return "A1:A2 " + zip(starts, starts.dropFirst()).map { "F\($0):G\($1 - 1)" }.joined(separator: " ")
    }()

    static func rules(_ sqref: String, _ priority: Int) -> String {
        #"<conditionalFormatting sqref="\#(sqref)"><cfRule type="expression" priority="\#(priority)">"#
            + "<formula>1</formula></cfRule></conditionalFormatting>"
    }

    static let sheet: [UInt8] = {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        // rows of data: enough for a real compression
        let data = (2...7).map { #"<row r="\#($0)"><c r="A\#($0)"><v>\#($0 * 7919)</v></c></row>"# }.joined()
        let text =
            #"<worksheet xmlns="\#(main)" xmlns:r="\#(office)"><dimension ref="A1:D10"/>"#
            + #"<sheetFormatPr defaultRowHeight="15"/><cols><col min="1" max="1" width="9" style="1"/><col min="3" max="3" width="9"\#(columnStyle)/></cols>"#
            + #"<sheetData><row r="1"><c r="A1"><v>1</v></c>\#(cell)</row>\#(data)\#(styledRow)\#(emptyRow)"#
            + #"<row r="10"\#(rowStyle)>\#(cellOfBoth)</row></sheetData>\#(rules("A1 F1:G59999", 1))\#(secondBlock)"#
            + #"<pageSetup orientation="landscape"\#(relationship)/></worksheet>"#
        return Array(text.utf8)
    }()

    /// Formats 0 and 1 show nothing on an empty cell, as `basis` says.
    static let styles =
        #"<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cellXfs count="2">"#
        + #"<xf numFmtId="0"/><xf numFmtId="14"/></cellXfs></styleSheet>"#

    static let basis = SheetBasis(boundary: DataBoundary(maxRow: 7, maxColumn: 1), styleClasses: [0, 0], keep: [])

    /// - Parameter ranges: of the rule that stays, `ranges` or `rangesInPieces`.
    static func operations(ranges: String = ranges) throws -> [OptimizationOpportunity] {
        let tally = try SheetCutter.count(basis: basis, input: [], in: MemoryByteSource(sheet), limits: ReadLimits())
        let page = XMLEdit(
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        let formats = [
            FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: ranges, rules: [0])]),
            FormatBlockEdit(block: 1, rules: 1, groups: []),
        ]
        func operation(_ id: OpportunityID, _ action: PartAction, _ benefit: Benefit = .size) -> OptimizationOpportunity
        {
            OptimizationOpportunity(
                id: id, risk: .low, changeSet: ChangeSet([PartChange(part: part, action: action)]), benefit: benefit)
        }
        // the reference goes with its relationship and the settings themselves, or L1 refuses the copy
        let printer = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
        func cut(_ selector: ElementSelector) -> PartAction {
            .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)])
        }
        let settings = [
            PartChange(part: printer, action: .delete),
            PartChange(part: part.relationshipsPart, action: cut(.relationship(id: "rId1"))),
            PartChange(part: .contentTypes, action: cut(.contentTypeOverride(part: printer))),
        ]
        return [
            operation(range1, .editSheet(SheetEdit(basis: basis, cells: CellTrim(expected: tally.cellCounts)))),
            operation(
                range2,
                .editSheet(SheetEdit(basis: basis, lines: LineStyleTrim(input: [], expected: tally.lineCounts))), .tidy),
            operation(range3, .editSheet(SheetEdit(formats: formats)), .tidy),
            OptimizationOpportunity(
                id: meta, risk: .low, changeSet: ChangeSet(settings + [PartChange(part: part, action: .edit([page]))])),
            operation(recompress, .recompressIfSmaller),
        ]
    }

    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-book-\(UUID().uuidString)")
    let url: URL

    /// A fixture with printer settings and `sheet` instead of its own.
    init(level: Int = 1) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appending(path: "source.xlsx")
        let script = """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1]) as old, zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED,
                    compresslevel=int(sys.argv[3])) as new:
                sheet = sys.stdin.buffer.read()
                kind = "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"
                link = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles"
                more = {"xl/worksheets/sheet1.xml": lambda data: sheet,
                        "[Content_Types].xml": lambda data: data.replace(b"</Types>",
                            f'<Override PartName="/xl/styles.xml" ContentType="{kind}"/></Types>'.encode()),
                        "xl/_rels/workbook.xml.rels": lambda data: data.replace(b"</Relationships>",
                            f'<Relationship Id="s1" Type="{link}" Target="styles.xml"/></Relationships>'.encode())}
                for name in old.namelist():
                    new.writestr(name, more.get(name, lambda data: data)(old.read(name)))
                new.writestr("xl/styles.xml", sys.argv[4])
            """
        let fixture = Fixtures.url("META-001/pos_printer_settings.xlsx")
        let made = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", script, fixture.path, url.path, String(level), Self.styles], input: Data(Self.sheet)
        )
        try #require(made.status == 0)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    func open() async throws -> PreflightResult {
        let result = await open(url)
        try #require(result.policy.writeBlockers == [])
        return result
    }

    private func open(_ url: URL) async -> PreflightResult {
        await preflight(url, limits: ReadLimits(), log: SilentLog())
    }

    /// Writes the selection, every check on.
    func write(
        _ selection: Set<OpportunityID>, _ planner: Planner, _ result: PreflightResult, requireSaving: Bool
    ) async throws(ExecutionError) -> ExecutionReport {
        let plan: ExecutionPlan
        do throws(PlanError) { plan = try planner.plan(selection: selection) } catch { throw .plan(error) }
        return try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases),
                destination: .sibling(folder.appending(path: "copy.xlsx"), overwrite: true), source: url,
                requireSaving: requireSaving),
            source: result, integrity: nil, progress: NoExecutionProgress())
    }
}

@Suite(.enabled(if: ExecutorReferenceTests.available, "python3 is not available")) struct SheetAttributionTests {
    private func length(_ texts: String...) -> Int64 { texts.reduce(0) { $0 + Int64($1.utf8.count) } }

    /// The bytes every operation cuts from the sheet, from its text and not from the cutter.
    private func weights(_ selection: Set<OpportunityID>) -> [OpportunityID: Int64] {
        let both = selection.isSuperset(of: [SheetBook.range1, SheetBook.range2])
        var result = [
            SheetBook.range1: length(SheetBook.cell, SheetBook.emptyRow, SheetBook.cellOfBoth),
            // row 10 goes only when both are selected; its shell is then RANGE-002's
            SheetBook.range2: length(SheetBook.styledRow, SheetBook.columnStyle)
                + (both ? length(#"<row r="10">"#, SheetBook.rowStyle, "</row>") : length(SheetBook.rowStyle)),
            SheetBook.range3: length(SheetBook.secondBlock), SheetBook.meta: length(SheetBook.relationship),
        ]
        result = result.filter { selection.contains($0.key) }
        return result
    }

    /// Every selection: the estimate is the write, per operation too; PKG-001 gets what it would have saved alone,
    /// the rest goes by the bytes cut.
    @Test(arguments: [SheetBook.ranges, SheetBook.rangesInPieces])
    func everySelectionIsSharedByBytes(ranges: String) async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let operations = try SheetBook.operations(ranges: ranges)
        let planner = try Planner(policy: result.policy, opportunities: operations)
        let dryRun = try DryRun(source: result, planner: planner)
        let alone = try await dryRun.estimate(selection: [SheetBook.recompress])
        let recompressed = try #require(alone.savings.first).bytes
        #expect(recompressed > 0)
        for selection in subsets(operations.map(\.id)) {
            let estimate = try await dryRun.estimate(selection: selection)
            let report = try await book.write(selection, planner, result, requireSaving: false)
            if ranges == SheetBook.rangesInPieces, selection == [SheetBook.range3, SheetBook.recompress] {
                #expect(try #require(report.savings.first { $0.id == SheetBook.range3 }).bytes < 0)
            }
            #expect(estimate.savings == report.savings, "\(selection.sorted())")
            #expect(estimate.overhead == report.overhead && estimate.resultSize == report.resultSize)
            #expect(estimate.savings.reduce(0) { $0 + $1.bytes } + estimate.overhead == estimate.saved)

            let outcome = try #require(report.parts.first { $0.part == SheetBook.part })
            var rest = outcome.compressedBefore - outcome.compressedAfter
            var expected: [OpportunityID: Int64] = [:]
            if selection.contains(SheetBook.recompress) {
                expected[SheetBook.recompress] = recompressed
                rest -= recompressed
            }
            var weights = weights(selection)
            // the rule in pieces is longer than what it replaces: RANGE-003 pays, the others keep what they cut
            if ranges == SheetBook.rangesInPieces, weights.removeValue(forKey: SheetBook.range3) != nil {
                let sum = weights.values.reduce(Int64(0)) {
                    $0 + ($1 * outcome.compressedAfter + outcome.uncompressedAfter - 1) / outcome.uncompressedAfter
                }
                for (id, weight) in weights {
                    let bytes = weight * outcome.compressedAfter
                    expected[id] = (bytes + outcome.uncompressedAfter - 1) / outcome.uncompressedAfter
                    #expect(expected[id] ?? 0 > 0)
                }
                expected[SheetBook.range3] = rest - sum
                #expect(rest < 0)
                weights = [:]
            }
            // one `edit` alone: ADR-0010, all of it
            let sum = max(1, weights.values.reduce(0, +))
            for (id, weight) in weights { expected[id] = rest * weight / sum }
            if let first = weights.keys.min() {
                expected[first, default: 0] += rest - weights.values.reduce(0) { $0 + rest * $1 / sum }
            }
            // the other parts are META-001's alone
            for other in report.parts where other.part != SheetBook.part {
                expected[SheetBook.meta, default: 0] +=
                    other.kind == .deleted ? other.footprintBefore : other.compressedBefore - other.compressedAfter
            }
            let shares = Dictionary(uniqueKeysWithValues: report.savings.map { ($0.id, $0.bytes) })
            #expect(shares == expected, "\(selection.sorted())")

            for saving in report.savings {
                let isTidy = try #require(operations.first { $0.id == saving.id }).benefit == .tidy
                #expect(saving.verdict == (saving.bytes > 0 ? .saves : isTidy ? .applies : .nothingToGain))
            }
        }
    }

    /// `applies` is for what the module calls `tidy`, whatever its edit looks like (М-2 of the review of 0.3).
    @Test func theBenefitOfTheModuleDecidesTheVerdict() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        // the same edits with the benefits the other way round, on a sheet that grows
        let operations = try SheetBook.operations(ranges: SheetBook.rangesInPieces).map {
            OptimizationOpportunity(
                id: $0.id, risk: $0.risk, changeSet: $0.changeSet, benefit: $0.benefit == .tidy ? .size : .tidy)
        }
        let dryRun = try DryRun(source: result, planner: try Planner(policy: result.policy, opportunities: operations))
        let grown = try await dryRun.estimate(selection: [SheetBook.range3])
        #expect(try #require(grown.savings.first).bytes < 0)
        #expect(grown.savings.first?.verdict == .nothingToGain && !grown.isWorthWriting)
        // to compress again is no tidying
        let recompressed = OptimizationOpportunity(
            id: SheetBook.recompress, risk: .low,
            changeSet: ChangeSet([PartChange(part: .contentTypes, action: .recompressIfSmaller)]), benefit: .tidy)
        let plan = try Planner(policy: result.policy, opportunities: [recompressed]).plan(selection: [recompressed.id])
        let size: Int64 = 100
        let outcome = PartOutcome(
            part: .contentTypes, kind: .notSmaller, compressedBefore: size, compressedAfter: size,
            uncompressedBefore: size, uncompressedAfter: size, footprintBefore: size)
        let summary = Attribution.summarize(
            plan: plan, outcomes: [outcome], originals: [:], sheets: [:], formulas: [:], sourceSize: size,
            resultSize: size)
        #expect(summary.savings.first?.verdict == .nothingToGain)
    }

    @Test func theCountsAreKeptWithTheFigure() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let operations = try SheetBook.operations()
        let dryRun = try DryRun(source: result, planner: try Planner(policy: result.policy, opportunities: operations))
        var first: [Set<OpportunityID>: SavingsEstimate] = [:]
        for selection in subsets(operations.map(\.id)) {
            first[selection] = try await dryRun.estimate(selection: selection)
        }
        let log = await dryRun.compressionLog
        #expect(Set(log).count == log.count)
        for (selection, estimate) in first { #expect(try await dryRun.estimate(selection: selection) == estimate) }
        #expect(await dryRun.compressionLog == log)
    }

    @Test func whoDeletesTheSheetGetsAllOfIt() async throws {
        let book = try SheetBook()
        let result = try await book.open()
        let deleter = OpportunityID(rawValue: "Z-DELETE")
        // a cut by selector and `delete` conflict
        let sheetOperations = try SheetBook.operations().filter { $0.id != SheetBook.meta }
        let planner = try Planner(
            policy: result.policy,
            opportunities: sheetOperations + [
                OptimizationOpportunity(
                    id: deleter, risk: .low,
                    changeSet: ChangeSet([PartChange(part: SheetBook.part, action: .delete)]))
            ])
        let estimate = try await DryRun(source: result, planner: planner).estimateAll()
        let footprint = try #require(estimate.parts.first).footprintBefore
        for saving in estimate.savings {
            // the sheet is gone: there is nothing left to tidy either
            #expect(saving.bytes == (saving.id == deleter ? footprint : 0), "\(saving.id)")
            #expect(saving.verdict == (saving.id == deleter ? .saves : .nothingToGain), "\(saving.id)")
        }
    }

    /// Two sizes of large sheets multiplied do not fit in 64 bits.
    @Test func sharesOfVeryLargeSheetsDoNotOverflow() {
        let ids = [SheetBook.range1, SheetBook.range2]
        let edits = [
            SheetEdit(basis: SheetBook.basis, cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 0))),
            SheetEdit(
                basis: SheetBook.basis,
                lines: LineStyleTrim(
                    input: [],
                    expected: LineStyleCounts(
                        rows: 1, columns: 0, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 0))),
        ]
        let merged = SheetEdit(basis: SheetBook.basis, cells: edits[0].cells, lines: edits[1].lines)
        let plan = ExecutionPlan(
            selected: ids,
            changes: [
                PlannedChange(
                    part: SheetBook.part, action: .editSheet(merged),
                    contributions: zip(ids, edits).map { Contribution(opportunity: $0, action: .editSheet($1)) })
            ], scope: .full, requiredConfirmations: [])
        var counts = SheetCounts()
        counts.tally.cellBytes = 3 << 32
        counts.tally.lineBytesTogether = 1 << 32
        counts.tally.lineBytesAlone = 1
        func shares(after: Int64) -> [OpportunityID: Int64] {
            Attribution.attribute(
                plan: plan,
                outcomes: [
                    PartOutcome(
                        part: SheetBook.part, kind: .edited, compressedBefore: 4 << 32, compressedAfter: after,
                        uncompressedBefore: 0, uncompressedAfter: 0, footprintBefore: 0)
                ], originals: [:], sheets: [SheetBook.part.asciiLowercased: counts])
        }
        #expect(shares(after: 0) == [ids[0]: 3 << 32, ids[1]: 1 << 32])
        // a sheet that grew
        #expect(shares(after: 8 << 32) == [ids[0]: -(3 << 32), ids[1]: -(1 << 32)])
    }
}

// MARK: - Names and links (ADR-0013; design 4.2, section 6; T16)

/// A workbook of 12 external links and many names, and the five operations of 0.4 on it.
///
/// Link 1 is held by the external names, link 3, which has no `.rels`, by the ordinary ones, the others by names in
/// use. The hidden names mention nothing. The chart and the sheet mention links in use, two rules of the sheet too.
final class LinkBook {
    static let workbook = PartName(rawValue: "/xl/workbook.xml")
    static let chart = PartName(rawValue: "/xl/charts/chart1.xml")
    static let groups: [NameGroup: OpportunityID] = [
        .broken: OpportunityID(rawValue: "NAME-001.broken"), .external: OpportunityID(rawValue: "NAME-001.external"),
        .ordinary: OpportunityID(rawValue: "NAME-001.ordinary"), .hidden: OpportunityID(rawValue: "NAME-001.hidden"),
    ]
    static let links = OpportunityID(rawValue: "LINK-001")
    static let range = OpportunityID(rawValue: "RANGE-003")
    static let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")
    static let recompress = OpportunityID(rawValue: "PKG-001")
    static let linkCount = 12

    static func link(_ number: Int) -> PartName {
        PartName(rawValue: "/xl/externalLinks/externalLink\(number).xml")
    }

    static let rows = 30
    /// What RANGE-003 takes: the rule of the first block again. Next to it stands one with a link, which it never
    /// merges, so the number is in a block it writes anew.
    static let secondRule = rule(2, "$B$1&gt;1")
    private static func rule(_ priority: Int, _ formula: String) -> String {
        #"<cfRule type="expression" priority="\#(priority)"><formula>\#(formula)</formula></cfRule>"#
    }
    private static func block(_ sqref: String, _ rules: String) -> String {
        #"<conditionalFormatting sqref="\#(sqref)">\#(rules)</conditionalFormatting>"#
    }
    static let sheet: String = {
        let data = (1...rows).map {
            #"<row r="\#($0)"><c r="A\#($0)"><f>[10]Data!$B$\#($0 * 13)</f><v>\#($0)</v></c></row>"#
        }
        return #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#
            + data.joined() + "</sheetData>" + block("A1:A9", rule(1, "$B$1&gt;1"))
            + block("F1", secondRule + rule(3, "[11]Data!$A$1&gt;1")) + "</worksheet>"
    }()

    /// RANGE-003: the first two rules of the sheet, equal but for the cells, become one.
    static let rangeOperation = OptimizationOpportunity(
        id: range, risk: .low,
        changeSet: ChangeSet([
            PartChange(
                part: sheetPart,
                action: .editSheet(
                    SheetEdit(formats: [
                        FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:A9 F1", rules: [0])]),
                        FormatBlockEdit(block: 1, rules: 2, groups: [FormatGroup(sqref: "F1", rules: [1])]),
                    ])))
        ]))

    /// `definedName` elements, and the group of those not in use.
    static func names(perGroup: Int) -> [(xml: String, group: NameGroup?)] {
        var names: [(String, NameGroup?)] = (2...linkCount).filter { $0 != 3 }.map { number in
            (#"<definedName name="Live\#(number)">[\#(number)]Data!$A$1</definedName>"#, nil)
        }
        for number in 0..<perGroup {
            // no two of a length, so that no group has the weight of another
            names.append((#"<definedName name="B\#(number)">#REF!</definedName>"#, .broken))
            names.append(
                (#"<definedName name="External_\#(number)">[1]Data!$A$\#(number + 1)</definedName>"#, .external))
            names.append(
                (#"<definedName name="Ordinary_\#(number)">[3]Data!$B$\#(number * 7 + 1)</definedName>"#, .ordinary))
            names.append(
                (
                    #"<definedName name="Hidden_name_\#(number)" hidden="1">Sheet1!$C$\#(number + 1)</definedName>"#,
                    .hidden
                ))
        }
        return names
    }

    static func basis(_ names: [(xml: String, group: NameGroup?)]) -> BookBasis {
        let candidates = names.enumerated().compactMap { index, name -> NameCandidate? in
            guard let group = name.group else { return nil }
            let holds: [UInt32] = group == .external ? [1] : group == .ordinary ? [3] : []
            return NameCandidate(
                index: UInt32(index), group: group, names: [], holds: holds,
                numbers: holds.map { LinkCount(number: $0, count: 1) })
        }
        return BookBasis(
            workbook: workbook, names: names.count, candidates: candidates,
            links: (1...linkCount).map {
                BookLink(
                    part: link($0), relationship: "rIdL\($0)", hasRelationships: $0 != 3, isHeld: $0 != 1 && $0 != 3,
                    isMovable: true)
            },
            places: [
                NumberedPart(
                    part: workbook, isSheet: false,
                    counts: (2...linkCount).filter { $0 != 3 }.map { LinkCount(number: UInt32($0), count: 1) }),
                NumberedPart(part: chart, isSheet: false, counts: [LinkCount(number: 10, count: 1)]),
                NumberedPart(
                    part: sheetPart, isSheet: true,
                    counts: [LinkCount(number: 10, count: rows), LinkCount(number: 11, count: 1)]),
            ])
    }

    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-links-\(UUID().uuidString)")
    let url: URL
    let names: [(xml: String, group: NameGroup?)]

    init(perGroup: Int = 40, level: Int = 1) throws {
        names = Self.names(perGroup: perGroup)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appending(path: "source.xlsx")
        let script = """
            import sys, zipfile
            office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            kind = "application/vnd.openxmlformats-officedocument.spreadsheetml.externalLink+xml"
            count = int(sys.argv[4])
            sheet = sys.argv[5]
            more = range(4, count + 1)
            def types(data):
                new = "".join(f'<Override PartName="/xl/externalLinks/externalLink{n}.xml" ContentType="{kind}"/>' for n in more)
                return data.replace(b"</Types>", new.encode() + b"</Types>")
            def rels(data):
                new = "".join(f'<Relationship Id="rIdL{n}" Type="{office}/externalLink" '
                              f'Target="externalLinks/externalLink{n}.xml"/>' for n in more)
                return data.replace(b"</Relationships>", new.encode() + b"</Relationships>")
            def workbook(data):
                start = data.index(b"<externalReferences>")
                links = "".join(f'<externalReference r:id="rIdL{n}"/>' for n in range(1, count + 1))
                return (data[:start] + f"<externalReferences>{links}</externalReferences><definedNames>".encode()
                        + sys.stdin.buffer.read() + b"</definedNames></workbook>")
            edits = {"[Content_Types].xml": types, "xl/_rels/workbook.xml.rels": rels, "xl/workbook.xml": workbook,
                     "xl/worksheets/sheet1.xml": lambda data: sheet}
            with zipfile.ZipFile(sys.argv[1]) as old, zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED,
                    compresslevel=int(sys.argv[3])) as new:
                for name in old.namelist():
                    if name != "xl/externalLinks/_rels/externalLink3.xml.rels":
                        new.writestr(name, edits.get(name, lambda data: data)(old.read(name)))
                for n in more:
                    for name in ["xl/externalLinks/externalLink%d.xml", "xl/externalLinks/_rels/externalLink%d.xml.rels"]:
                        new.writestr(name % n, old.read(name % 2))
                new.writestr("xl/charts/chart1.xml",
                    '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea>'
                    '<c:lineChart><c:ser><c:val><c:numRef><c:f>[10]Data!$A$1:$A$9</c:f></c:numRef></c:val></c:ser>'
                    '</c:lineChart></c:plotArea></c:chart></c:chartSpace>')
            """
        let made = ExecutorReferenceTests.python(
            [
                "python3", "-I", "-c", script, Fixtures.url("LINK-001/pos_after_names.xlsx").path, url.path,
                String(level), String(Self.linkCount), Self.sheet,
            ], input: Data(names.map(\.xml).joined().utf8))
        try #require(made.status == 0)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func open() async throws -> PreflightResult {
        let result = await preflight(url, limits: ReadLimits(), log: SilentLog())
        try #require(result.policy.writeBlockers == [])
        return result
    }

    /// - Parameter nameBenefit: NAME-001 decides it; both must give sound figures.
    func operations(_ result: PreflightResult, nameBenefit: Benefit = .size) throws -> [OptimizationOpportunity] {
        let basis = Self.basis(names)
        func one(_ id: OpportunityID, _ part: BookChangePart, _ benefit: Benefit) -> OptimizationOpportunity {
            OptimizationOpportunity(
                id: id, risk: .medium, confirmations: [.definedNameRemoval],
                heuristic: SizeEstimate(bytes: 40, confidence: Fixed1(rounding: 0.5)),
                changeSet: ChangeSet([], book: BookChange(basis: basis, part: part)),
                benefit: benefit)
        }
        let parts = try #require(result.context?.index).entries.compactMap(\.part)
        return Self.groups.map { one($0.value, .names($0.key), nameBenefit) } + [
            one(Self.links, .links, .size),
            OptimizationOpportunity(
                id: Self.recompress, risk: .low,
                changeSet: ChangeSet(parts.map { PartChange(part: $0, action: .recompressIfSmaller) })),
        ]
    }

    /// The write with every part of it.
    func write(
        _ selection: Set<OpportunityID>, _ planner: Planner, _ result: PreflightResult, requireSaving: Bool = false
    ) async throws -> ExecutionReport {
        let hooks = Executor.Hooks()
        return try await Executor.execute(
            ExecutionRequest(
                plan: try planner.plan(selection: selection), granted: Set(WriteConfirmation.allCases),
                destination: .sibling(folder.appending(path: "copy.xlsx"), overwrite: true), source: url,
                requireSaving: requireSaving),
            source: result, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
    }
}

@Suite(.enabled(if: ExecutorReferenceTests.available, "python3 is not available")) struct LinkAttributionTests {
    /// What the parts of the plan lost: the shares make up exactly this, and nothing slips into "service".
    private func lost(_ parts: [PartOutcome]) -> Int64 {
        parts.reduce(0) { $0 + ($1.kind == .deleted ? $1.footprintBefore : $1.compressedBefore - $1.compressedAfter) }
    }

    @Test func everySelectionIsTheWrittenFileToTheByte() async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let operations = try book.operations(result).sorted { $0.id < $1.id }
        let planner = try Planner(policy: result.policy, opportunities: operations)
        let dryRun = try DryRun(source: result, planner: planner)
        let turned = try DryRun(
            source: result, planner: try Planner(policy: result.policy, opportunities: operations.reversed()))
        let selections = subsets(operations.map(\.id))
        #expect(selections.count == 63)
        var inOrder: [SavingsEstimate] = []
        for selection in selections {
            let estimate = try await dryRun.estimate(selection: selection)
            inOrder.append(estimate)
            let report = try await book.write(selection, planner, result)
            #expect(estimate.resultSize == report.resultSize, "\(selection.sorted())")
            #expect(estimate.savings == report.savings, "\(selection.sorted())")
            #expect(estimate.overhead == report.overhead && estimate.parts == report.parts)
            #expect(estimate.savings.reduce(0) { $0 + $1.bytes } == lost(estimate.parts), "\(selection.sorted())")
        }
        // neither the order of the modules nor that of the clicks
        var backwards: [SavingsEstimate] = []
        for selection in selections.reversed() { backwards.append(try await turned.estimate(selection: selection)) }
        #expect(backwards.reversed() == inOrder)
        let log = await dryRun.compressionLog
        #expect(Set(log).count == log.count, "a part was compressed twice with one action")
    }

    /// The new numbers and RANGE-003 on one sheet, with and without PKG-001 and the names.
    @Test func newNumbersMeetTheRulesOfTheSheet() async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let operations = try book.operations(result) + [LinkBook.rangeOperation]
        let planner = try Planner(policy: result.policy, opportunities: operations)
        let dryRun = try DryRun(source: result, planner: planner)
        let external = try #require(LinkBook.groups[.external])
        for selection in subsets([external, LinkBook.links, LinkBook.recompress]).map({ $0.union([LinkBook.range]) }) {
            let estimate = try await dryRun.estimate(selection: selection)
            let report = try await book.write(selection, planner, result)
            #expect(estimate.resultSize == report.resultSize && estimate.overhead == report.overhead)
            #expect(estimate.savings == report.savings, "\(selection.sorted())")
            #expect(estimate.savings.reduce(0) { $0 + $1.bytes } == lost(estimate.parts), "\(selection.sorted())")
        }
        // without PKG-001 the sheet goes by bytes: one digit of every `[10]`, and what the rules took
        let plan = try planner.plan(selection: [external, LinkBook.links, LinkBook.range])
        let estimate = try await dryRun.estimate(selection: [external, LinkBook.links, LinkBook.range])
        let sheet = try #require(estimate.parts.first { $0.part == LinkBook.sheetPart })
        let shorter = Int64(LinkBook.secondRule.utf8.count - " F1".utf8.count)
        #expect(sheet.uncompressedBefore - sheet.uncompressedAfter == shorter + Int64(LinkBook.rows))
        let saved = sheet.compressedBefore - sheet.compressedAfter
        let range = try #require(estimate.savings.first { $0.id == LinkBook.range }).bytes
        let numbers = Int64(LinkBook.rows)
        #expect(plan.changes.contains { $0.part == LinkBook.sheetPart && $0.contributions.count == 2 })
        let cut = Int64(LinkBook.secondRule.utf8.count)
        #expect(range == saved * cut / (cut + numbers), "\(range) of \(saved)")
    }

    /// The shares of the workbook go by the source bytes, found in its text and not by the cutter.
    @Test func theWorkbookIsSharedByTheBytesOfTheNames() async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let planner = try Planner(policy: result.policy, opportunities: try book.operations(result))
        let dryRun = try DryRun(source: result, planner: planner)
        let estimate = try await dryRun.estimate(selection: Set(LinkBook.groups.values))
        let part = try #require(estimate.parts.first)
        #expect(estimate.parts.count == 1 && part.part == LinkBook.workbook)
        let saved = part.compressedBefore - part.compressedAfter
        var weights: [OpportunityID: Int64] = [:]
        for (group, id) in LinkBook.groups {
            weights[id] = book.names.filter { $0.group == group }.reduce(0) { $0 + Int64($1.xml.utf8.count) }
        }
        #expect(Set(weights.values).count == 4)
        let sum = weights.values.reduce(0, +)
        for (position, saving) in estimate.savings.enumerated() {
            let share = saved * (weights[saving.id] ?? 0) / sum
            #expect(saving.bytes == share || (position == 0 && saving.bytes - share < 4), "\(saving.id)")
        }
        #expect(estimate.savings.reduce(0) { $0 + $1.bytes } == saved)
    }

    /// 100 bytes less of source: 60 of names, 25 of a link and the list, 10 of new numbers, 5 of the list of names.
    @Test func theLinksGetTheirElementsAndTheDigits() {
        let names = OpportunityID(rawValue: "NAME")
        let links = OpportunityID(rawValue: "LINK")
        let numbers = LinkNumbers(moves: [LinkMove(old: 10, new: 9)], expected: 10)
        let own = FormulaPartEdit(names: IndexedCut(total: 9, indices: [2, 7]))
        let other = FormulaPartEdit(names: IndexedCut(total: 9, indices: [5]))
        let link = FormulaPartEdit(links: IndexedCut(total: 1, indices: [0]), numbers: numbers)
        let whole = FormulaPartEdit(
            names: IndexedCut(total: 9, indices: [2, 5, 7]), links: link.links, numbers: numbers)
        let part = LinkBook.workbook
        let another = OpportunityID(rawValue: "OTHER")
        let plan = ExecutionPlan(
            selected: [links, names, another],
            changes: [
                PlannedChange(
                    part: part, action: .editFormulas(whole),
                    contributions: [
                        Contribution(opportunity: links, action: .editFormulas(link)),
                        Contribution(opportunity: names, action: .editFormulas(own)),
                        Contribution(opportunity: another, action: .editFormulas(other)),
                    ])
            ], scope: .full, requiredConfirmations: [])
        var tally = FormulaPartTally()
        tally.names = [10, 30, 20]
        tally.links = [15]
        tally.linksFrame = 10
        tally.namesFrame = 5
        let outcome = PartOutcome(
            part: part, kind: .edited, compressedBefore: 1_095, compressedAfter: 1_000, uncompressedBefore: 5_100,
            uncompressedAfter: 5_000, footprintBefore: 0)
        func shares(_ formulas: [String: FormulaPartTally]) -> [OpportunityID: Int64] {
            Attribution.attribute(plan: plan, outcomes: [outcome], originals: [:], formulas: formulas)
        }
        #expect(shares([part.asciiLowercased: tally]) == [links: 35, names: 30, another: 30])
        #expect(shares([:]).values.reduce(0, +) == 95)
    }

    /// The links alone: names hold both that could go, and the figure says so.
    @Test func linksWithoutNamesWait() async throws {
        let book = try LinkBook()
        let result = try await book.open()
        let planner = try Planner(policy: result.policy, opportunities: try book.operations(result))
        let dryRun = try DryRun(source: result, planner: planner)
        func saving(_ selection: Set<OpportunityID>) async throws -> (SavingsEstimate, OpportunitySaving) {
            let estimate = try await dryRun.estimate(selection: selection)
            return (estimate, try #require(estimate.savings.first { $0.id == LinkBook.links }))
        }
        let index = try #require(result.context?.index)
        func footprint(_ numbers: Int...) -> Int64 {
            let parts = Set(numbers.flatMap { [LinkBook.link($0), LinkBook.link($0).relationshipsPart] })
            return index.entries.filter { $0.part.map(parts.contains) ?? false }.reduce(0) { $0 + $1.footprint }
        }
        let (alone, waiting) = try await saving([LinkBook.links])
        #expect(waiting == OpportunitySaving(id: LinkBook.links, bytes: 0, verdict: .waits))
        #expect(alone.waiting == WaitingLinks(count: 2, bytes: footprint(1, 3)))
        #expect(alone.parts.isEmpty && !alone.isWorthWriting && alone.nothingToGain.isEmpty)
        #expect(alone.offered == [LinkBook.links])
        await #expect {
            _ = try await book.write([LinkBook.links], planner, result, requireSaving: true)
        } throws: { error in
            guard case .nothingToGain(let report)? = error as? ExecutionError else { return false }
            return report.savings.map(\.verdict) == [.waits]
        }

        // names that hold no link change nothing; the external ones free link 1
        let hidden = try #require(LinkBook.groups[.hidden])
        let external = try #require(LinkBook.groups[.external])
        #expect(try await saving([LinkBook.links, hidden]).1.verdict == .waits)
        let (partly, freed) = try await saving([LinkBook.links, external])
        #expect(freed.verdict == .saves && freed.bytes >= footprint(1))
        #expect(partly.waiting == WaitingLinks(count: 1, bytes: footprint(3)))
        let (whole, _) = try await saving(Set(LinkBook.groups.values).union([LinkBook.links]))
        #expect(whole.waiting == nil && whole.book?.removedLinks == [1, 3])
        // nobody asked for the links
        let names = try await dryRun.estimate(selection: [external])
        #expect(names.waiting == nil && names.book?.linkOpportunity == nil)
    }
}
