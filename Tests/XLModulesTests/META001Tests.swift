import Foundation
import Testing

@testable import XLModules

// META-001 against the reference (`Tests/Fixtures/META-001/expected.json`): the two opportunities of the module,
// their ChangeSets, the findings. A key the test has no mapping for fails it (design 1.6 §2).

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Proposed {
    let context: AnalysisContext
    let output: OptimizerOutput

    func opportunity(_ name: String) -> OptimizationOpportunity? {
        output.opportunities.first { $0.id.rawValue == "META-001.\(name)" }
    }
}

private func propose(
    _ fixture: String, declined: Set<WriteConfirmation> = []
) async throws -> Proposed {
    let gate = await preflight(Fixtures.url("META-001/\(fixture)"), limits: ReadLimits(), log: QuietLog())
    let context = try #require(gate.context, "\(fixture)")
    let package = try #require(gate.package, "\(fixture)")
    return Proposed(
        context: context, output: try await MetadataOptimizer(declined: declined).propose(package, context: context))
}

/// Part names as the reference writes them: no leading "/".
private func bare(_ part: PartName) -> String { String(part.rawValue.dropFirst()) }

private func deleted(_ opportunity: OptimizationOpportunity?) -> [String] {
    (opportunity?.changeSet.changes ?? []).compactMap {
        if case .delete = $0.action { bare($0.part) } else { nil }
    }.sorted()
}

/// `Override` elements the opportunity removes, lower-cased as the reference lists them.
private func overrides(_ opportunity: OptimizationOpportunity?) -> [String] {
    (opportunity?.changeSet.changes ?? []).flatMap { change -> [String] in
        guard case .edit(let edits) = change.action else { return [] }
        return edits.compactMap {
            if case .contentTypeOverride(let part) = $0.selector { bare(part).lowercased() } else { nil }
        }
    }.sorted()
}

private let allowedKeys: Set<String> = [
    "confirmations", "delete", "note", "notOffered", "offered", "overrides", "printerSettings",
    "printerSettingsReportOnly", "risk", "whenDeclined", "writeBlockers",
]

@Suite struct META001ThumbnailTests {
    @Test func thumbnailMatchesTheReference() async throws {
        let rows = try expectations("META-001")
        #expect(rows.count == 14)
        var checked = 0
        for (fixture, row) in rows.sorted(by: { $0.key < $1.key }) where fixture.contains("thumbnail") {
            let label: Comment = "\(fixture)"
            #expect(Set((row.object ?? [:]).keys).isSubset(of: allowedKeys), label)
            let proposed = try await propose(fixture)
            let thumbnail = proposed.opportunity("thumbnail")
            if row["offered"]?.bool == true {
                let opportunity = try #require(thumbnail, label)
                #expect(opportunity.risk == .low, label)
                #expect(opportunity.selectedByDefault, label)
                #expect(deleted(opportunity) == (row["delete"]?.strings ?? []), label)
                #expect(overrides(opportunity) == (row["overrides"]?.strings ?? []), label)
                // `signedPackage` comes from the policy of the format, not from the opportunity
                let wanted = Set(row["confirmations"]?.strings ?? [])
                let given = Set(
                    (opportunity.confirmations + proposed.context.policy.writeConfirmations).map(\.rawValue))
                #expect(given == wanted, label)
                #expect(opportunity.confirmations.isEmpty, label)
                #expect(opportunity.changeSet.scope == .packageOnly, label)
                try expectRelationshipCuts(opportunity, proposed.context, label)
            } else {
                #expect(proposed.output.opportunities.isEmpty, label)
                let names = proposed.output.findings.map {
                    (
                        $0.code.rawValue,
                        $0.subjects.compactMap { if case .part(let part) = $0 { bare(part) } else { nil } }
                    )
                }
                for note in row["notOffered"]?.strings ?? [] {
                    let parts = note.split(separator: ":", maxSplits: 1).map(String.init)
                    #expect(
                        names.contains { $0.0 == "META-001.\(parts[0])" && $0.1 == [parts[1]] }, "\(label) \(note)")
                }
                let blockers = proposed.context.policy.writeBlockers.map(\.rawValue)
                #expect(blockers == (row["writeBlockers"]?.strings ?? []), label)
            }
            checked += 1
        }
        #expect(checked == 7)
    }

    /// One `Relationship` of the package root is cut per deleted part, and nothing else is edited.
    private func expectRelationshipCuts(
        _ opportunity: OptimizationOpportunity, _ context: AnalysisContext, _ label: Comment
    ) throws {
        let edited = opportunity.changeSet.changes.filter {
            if case .edit = $0.action { true } else { false }
        }
        let rels = edited.filter { $0.part == PartName.rootRelationships }
        #expect(rels.count == 1, label)
        guard case .edit(let edits)? = rels.first?.action else { return }
        #expect(edits.count == deleted(opportunity).count, label)
        for edit in edits {
            guard case .relationship(let id) = edit.selector else {
                Issue.record("a selector that is not a relationship")
                continue
            }
            let relationship = try #require(context.graph.relationship(from: nil, id: id), label)
            #expect(relationship.kind == .thumbnail, label)
            #expect(edit.removal == .element && edit.expectedMatches == 1, label)
        }
        // `Default` elements stay: only `.rels` and, with an Override, `[Content_Types].xml` are edited
        #expect(edited.allSatisfy { $0.part == .contentTypes || $0.part == .rootRelationships }, label)
    }

    @Test func docPropsAreNeverTouched() async throws {
        let rows = try expectations("META-001")
        #expect(rows["neg_docprops.xlsx"]?["offered"]?.bool == false)
        let proposed = try await propose("neg_docprops.xlsx")
        #expect(proposed.output.opportunities.isEmpty)
        for change in proposed.output.opportunities.flatMap(\.changeSet.changes) {
            #expect(!change.part.rawValue.hasPrefix("/docProps/"))
        }
        // core, app and custom are in the package, with their relationships: that is what is left alone
        let kinds = Set(proposed.context.graph.relationships(from: nil).map(\.kind.rawValue))
        #expect(kinds.contains("pkg:metadata/core-properties") && kinds.contains("extended-properties"))
    }
}
