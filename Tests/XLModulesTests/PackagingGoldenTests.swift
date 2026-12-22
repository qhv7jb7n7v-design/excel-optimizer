import Foundation
import Testing

@testable import XLModules

// The golden map of 0.2 (design 2.2 §2.1 and T13): every key of `Tests/Fixtures/{PKG-001,PKG-003,META-001}/expected.json`
// (written by `Tools/fixtures/pkg_reference.py`, checked by `check_pkg.py`) → what of the Swift result it is
// compared with. The references are not rewritten (as Д-1 of design 1.6): the table maps their shape onto ours.
//
// Unlike PKG001Tests, PKG003Tests and META001Tests, which run one optimizer each, here every fixture goes through
// all three optimizers of `ModuleCatalog.optimizers02` at once, with every opportunity selected and every
// confirmation granted: the merge of the Planner (an edited part is re-deflated, a deleted one is not recompressed),
// Execution and L1 on the combined plan. A key the table lacks fails the test.

/// Where a reference key is found in the Swift result. `nil`: documentation of the fixture, not compared.
private let goldenMap: [String: [String: String?]] = [
    "PKG-001": [
        "writeBlockers": "FormatPolicy.writeBlockers + ExecutionError.blocked (SourceIntegrity); nothing is written",
        "sourceViolations":
            "PackageGraph.brokenRelationships (source .rels, Id) and partsWithoutContentType of the source",
        "skipped": "findings PKG-001.partSkipped (part, reason); crcMismatchInSource is the blocker instead",
        "replace": "PartOutcome.recompressed, or .edited where another operation cut the part (re-deflated)",
        "keep": "PartOutcome.notSmaller",
        "confirmations": "OptimizationOpportunity(PKG-001).confirmations ∪ FormatPolicy.writeConfirmations",
        "decision": nil,
        "note": nil,
    ],
    "PKG-003": [
        "writeBlockers": "FormatPolicy.writeBlockers",
        "offered": "an opportunity PKG-003 exists",
        "notOffered": "findings PKG-003.<name> with their part, \"name:part\"",
        "delete": "ChangeSet: PartAction.delete; in the result PartOutcome.deleted and no entry",
        "overrides": "ChangeSet: ElementSelector.contentTypeOverride, lower-cased",
        "risk": "OptimizationOpportunity.risk, upper-cased",
        "confirmations": "OptimizationOpportunity.confirmations ∪ FormatPolicy.writeConfirmations",
        "findings": "findings PKG-003.<name>",
        "note": nil,
    ],
    "META-001": [
        "writeBlockers": "FormatPolicy.writeBlockers",
        "offered": "META-001.thumbnail or META-001.printerSettings, or a META-001.printerSettingsPresent finding",
        "notOffered": "findings META-001.<name> with their part, \"name:part\"",
        "delete": "ChangeSet of META-001.thumbnail: PartAction.delete; in the result PartOutcome.deleted",
        "overrides": "contentTypeOverride selectors of both META-001 opportunities, lower-cased",
        "risk": "META-001.thumbnail risk; LOW where only printer settings are found",
        "confirmations": "META-001.thumbnail confirmations ∪ FormatPolicy.writeConfirmations",
        "printerSettings":
            "META-001.printerSettings: delete, risk, confirmations (∪ policy), pageSetup selectors per sheet",
        "printerSettingsReportOnly": "findings META-001.printerSettingsPresent (part, reason)",
        "whenDeclined": "the same with MetadataOptimizer(declined: [printerSettingsReset]): reasons of the findings",
        "note": nil,
    ],
]

private let cards = ["PKG-001", "PKG-003", "META-001"]

// MARK: - reading the Swift result in the shape of the references

private func deletions(_ opportunity: OptimizationOpportunity?) -> [String] {
    (opportunity?.changeSet.changes ?? []).compactMap { $0.action == .delete ? bareName($0.part) : nil }.sorted()
}

private func selectors(_ opportunity: OptimizationOpportunity?) -> [(part: PartName, selector: ElementSelector)] {
    (opportunity?.changeSet.changes ?? []).flatMap { change -> [(PartName, ElementSelector)] in
        guard case .edit(let edits) = change.action else { return [] }
        return edits.map { (change.part, $0.selector) }
    }
}

private func overrides(_ opportunities: [OptimizationOpportunity?]) -> [String] {
    opportunities.flatMap(selectors).compactMap { item -> String? in
        if case .contentTypeOverride(let part) = item.selector { bareName(part).lowercased() } else { nil }
    }.sorted()
}

private func pageSetup(_ opportunity: OptimizationOpportunity?) -> [String: [String]] {
    var cuts: [String: [String]] = [:]
    for item in selectors(opportunity) {
        if case .pageSetup(let ids) = item.selector { cuts[bareName(item.part), default: []] += ids }
    }
    return cuts.mapValues { $0.sorted() }
}

private func confirmations(_ opportunity: OptimizationOpportunity?, _ run: PackagingRun) -> [String] {
    Set((opportunity?.confirmations ?? []) + run.gate.policy.writeConfirmations).map(\.rawValue).sorted()
}

/// Findings of one card: "name" or "name:part".
private func findingKeys(_ run: PackagingRun, card: String, withParts: Bool) -> [String] {
    run.findings.filter { $0.code.rawValue.hasPrefix("\(card).") }.map { finding in
        let name = String(finding.code.rawValue.dropFirst(card.count + 1))
        let part = finding.subjects.compactMap { subject -> String? in
            if case .part(let part) = subject { bareName(part) } else { nil }
        }.first
        return withParts ? part.map { "\(name):\($0)" } ?? name : name
    }.sorted()
}

/// "part → reason" of the findings `code` with arguments (part, reason).
private func reasons(_ run: PackagingRun, code: String) -> [String: String] {
    var result: [String: String] = [:]
    for finding in run.findings where finding.code.rawValue == code {
        let arguments = finding.message.arguments
        guard arguments.count == 2, case .part(let part) = arguments[0], case .literal(let reason) = arguments[1]
        else { continue }
        result[bareName(part)] = reason
    }
    return result
}

private func outcomes(_ run: PackagingRun) -> [String: XLCore.PartOutcome.Kind] {
    Dictionary((run.report?.parts ?? []).map { (bareName($0.part), $0.kind) }) { first, _ in first }
}

private func stringMap(_ value: JSONValue?) -> [String: String] {
    (value?.object ?? [:]).compactMapValues(\.string)
}

private func run(_ card: String, _ fixture: String, declined: Set<WriteConfirmation> = []) async throws
    -> PackagingRun
{
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-golden-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = Fixtures.url("\(card)/\(fixture)")
    return try await runPackaging(source, target: folder.appending(path: "result-\(fixture)"), declined: declined)
}

// MARK: - the checks, one per key of the map

private struct Check {
    let card: String
    let fixture: String
    let row: JSONValue
    let run: PackagingRun
    let declined: Bool

    var label: Comment { "\(card)/\(fixture)\(declined ? " (declined)" : "")" }

    var thumbnail: OptimizationOpportunity? { run.opportunity("META-001.thumbnail") }
    var printer: OptimizationOpportunity? { run.opportunity("META-001.printerSettings") }
    var own: OptimizationOpportunity? {
        card == "META-001" ? thumbnail : run.opportunity(card)
    }

    var seenBlockers: [String] {
        var blockers = run.gate.policy.writeBlockers
        if case .blocked(let found) = run.status { blockers += found }
        return Set(blockers.map(\.rawValue)).sorted()
    }

    func compare(_ key: String) {
        let value = row[key]
        switch (card, key) {
        case (_, "note"), (_, "decision"): break
        case (_, "writeBlockers"):
            #expect(seenBlockers == (value?.strings ?? []).sorted(), label)
            #expect(run.report == nil, "\(label): written although it may not be")
        case ("PKG-001", "sourceViolations"):
            let graph = run.gate.context?.graph
            let broken = (graph?.brokenRelationships ?? []).map { relationship -> [String] in
                [bareName(relationship.source?.relationshipsPart ?? .rootRelationships), relationship.id]
            }
            let wanted = (value?["brokenRelationships"]?.array ?? []).map { $0.strings ?? [] }
            #expect(broken == wanted, label)
            #expect(
                (graph?.partsWithoutContentType ?? []).map(bareName).sorted()
                    == (value?["withoutContentType"]?.strings ?? []).sorted(), label)
        case ("PKG-001", "skipped"):
            #expect(
                reasons(run, code: "PKG-001.partSkipped")
                    == stringMap(value).filter { $0.value != "crcMismatchInSource" },
                label)
        case ("PKG-001", "replace"):
            let replaced = outcomes(run).filter { $0.value == .recompressed || $0.value == .edited }.keys.sorted()
            #expect(replaced == (value?.strings ?? []), label)
        case ("PKG-001", "keep"):
            let kinds = outcomes(run)
            for part in value?.strings ?? [] { #expect(kinds[part] == .notSmaller, "\(label): \(part)") }
        case ("PKG-001", "confirmations"), ("PKG-003", "confirmations"), ("META-001", "confirmations"):
            #expect(confirmations(own, run) == (value?.strings ?? []).sorted(), label)
        case ("PKG-003", "offered"):
            #expect((own != nil) == (value?.bool ?? true), label)
        case ("META-001", "offered"):
            let reported = !reasons(run, code: "META-001.printerSettingsPresent").isEmpty
            #expect((thumbnail != nil || printer != nil || reported) == (value?.bool ?? true), label)
        case ("PKG-003", "notOffered"), ("META-001", "notOffered"):
            let keys = findingKeys(run, card: card, withParts: true)
            for note in value?.strings ?? [] { #expect(keys.contains(note), "\(label): \(note)") }
        case ("PKG-003", "delete"), ("META-001", "delete"):
            let wanted = value?.strings ?? []
            #expect(deletions(own) == wanted, label)
            expectDeletedInResult(wanted)
        case ("PKG-003", "overrides"):
            #expect(overrides([own]) == (value?.strings ?? []), label)
        case ("META-001", "overrides"):
            let gone = Set(deletions(printer).map { $0.lowercased() })
            var wanted = value?.strings ?? []
            // refused: the printer settings stay, and so do their Overrides (check_pkg.py does the same)
            if declined { wanted = wanted.filter { !gone.contains($0) && !$0.contains("printersettings") } }
            #expect(overrides([thumbnail, printer]) == wanted, label)
        case ("PKG-003", "risk"):
            #expect(own?.risk.rawValue.uppercased() == value?.string, label)
        case ("META-001", "risk"):
            #expect((thumbnail?.risk ?? .low).rawValue.uppercased() == value?.string, label)
        case ("PKG-003", "findings"):
            #expect(findingKeys(run, card: card, withParts: false) == (value?.strings ?? []).sorted(), label)
        case ("META-001", "printerSettings"):
            if declined {
                #expect(printer == nil, label)
                return
            }
            let opportunity = printer
            #expect(opportunity?.risk.rawValue.uppercased() == value?["risk"]?.string, label)
            #expect(deletions(opportunity) == (value?["delete"]?.strings ?? []), label)
            #expect(confirmations(opportunity, run) == (value?["confirmations"]?.strings ?? []).sorted(), label)
            #expect(
                pageSetup(opportunity) == (value?["pageSetup"]?.object ?? [:]).mapValues { $0.strings ?? [] }, label)
            expectDeletedInResult(value?["delete"]?.strings ?? [])
        case ("META-001", "printerSettingsReportOnly"):
            #expect(reasons(run, code: "META-001.printerSettingsPresent") == stringMap(value), label)
        case ("META-001", "whenDeclined"):
            if declined { #expect(reasons(run, code: "META-001.printerSettingsPresent") == stringMap(value), label) }
        default:
            Issue.record("\(label): no mapping for \(key)")
        }
    }

    /// A deleted part leaves the result: outcome `deleted`, no entry when the result is opened again.
    func expectDeletedInResult(_ parts: [String]) {
        guard run.report != nil else { return }
        let kinds = outcomes(run)
        let left = Set((run.result?.context?.index.parts ?? []).map(bareName))
        for part in parts {
            #expect(kinds[part] == .deleted, "\(label): \(part)")
            #expect(!left.contains(part), "\(label): \(part) is still there")
        }
    }

    /// Whatever the row says: a written result passed L1, opens again without blockers, kept every content byte.
    func expectSoundResult() {
        if case .planRefused(let error) = run.status { Issue.record("\(label): \(error)") }
        if case .executionRefused(let error) = run.status { Issue.record("\(label): \(error)") }
        guard let report = run.report else { return }
        #expect(report.l1.passed, "\(label): \(report.l1.failures)")
        #expect(run.result?.policy.writeBlockers.isEmpty == true, label)
        for part in report.parts where part.kind == .recompressed || part.kind == .notSmaller {
            #expect(part.uncompressedAfter == part.uncompressedBefore, "\(label): \(part.part)")
        }
    }
}

@Suite("Golden map: PKG-001, PKG-003, META-001 together")
struct PackagingGoldenTests {
    @Test("every key of every expected.json is in the map")
    func everyKeyIsMapped() throws {
        for card in cards {
            let keys = Set(try expectations(card).values.flatMap { ($0.object ?? [:]).keys })
            let mapped = Set(goldenMap[card, default: [:]].keys)
            #expect(keys.subtracting(mapped).isEmpty, "\(card): \(keys.subtracting(mapped).sorted())")
            // and the map holds no key the references no longer use
            #expect(mapped.subtracting(keys).isEmpty, "\(card): \(mapped.subtracting(keys).sorted())")
        }
    }

    @Test("every fixture through the three optimizers, Execution and L1", arguments: cards)
    func fixtures(_ card: String) async throws {
        let rows = try expectations(card)
        #expect(rows.count >= 11)
        for (fixture, row) in rows.sorted(by: { $0.key < $1.key }) {
            let done = try await run(card, fixture)
            let check = Check(card: card, fixture: fixture, row: row, run: done, declined: false)
            for key in (row.object ?? [:]).keys.sorted() { check.compare(key) }
            check.expectSoundResult()
            // П-2 = B: the user refuses printerSettingsReset → findings only, the rest is still written
            if row["whenDeclined"] != nil {
                let refused = try await run(card, fixture, declined: [.printerSettingsReset])
                let declined = Check(card: card, fixture: fixture, row: row, run: refused, declined: true)
                for key in ["whenDeclined", "printerSettings", "overrides", "delete", "risk"] { declined.compare(key) }
                declined.expectSoundResult()
            }
        }
    }

    /// None of these books has anything for the rules of the sheets, so the catalog of 0.3 must write the very bytes
    /// the catalog of 0.2 writes.
    @Test("the catalog of 0.3 writes the same copy of these fixtures as that of 0.2", arguments: cards)
    func sameCopyWithTheCatalogOf03(_ card: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var compared = 0
        for fixture in try expectations(card).keys.sorted() {
            let source = Fixtures.url("\(card)/\(fixture)")
            let old = folder.appending(path: "02-\(fixture)")
            let new = folder.appending(path: "03-\(fixture)")
            let before = try await runPackaging(source, target: old)
            let after = try await runOptimization(source, target: new)
            #expect(after.opportunities.map(\.id) == before.opportunities.map(\.id), "\(card)/\(fixture)")
            #expect((after.report == nil) == (before.report == nil), "\(card)/\(fixture)")
            guard before.report != nil, after.report != nil else { continue }
            #expect(try Data(contentsOf: new) == Data(contentsOf: old), "\(card)/\(fixture)")
            compared += 1
        }
        #expect(compared > 0, "\(card)")
    }

    @Test("the catalog of 0.2 holds the three optimizers, deletions before recompression")
    func catalog() {
        #expect(ModuleCatalog.optimizers02.map(\.id.rawValue) == ["PKG-003", "META-001", "PKG-001"])
    }
}
