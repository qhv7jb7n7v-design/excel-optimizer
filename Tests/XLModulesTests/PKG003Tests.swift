import Foundation
import Testing

@testable import XLModules

// PKG-003 (task 2.4, T10): the optimizer against `Tests/Fixtures/PKG-003/expected.json`, row by row.
// A key without a mapping fails the test.

private let rowKeys: Set<String> = [
    "offered", "notOffered", "note", "writeBlockers", "confirmations", "delete", "findings", "overrides", "risk",
]

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// "/xl/calcChain.xml" → "xl/calcChain.xml", as the references spell part names.
private func spelled(_ part: PartName) -> String {
    part.rawValue.hasPrefix("/") ? String(part.rawValue.dropFirst()) : part.rawValue
}

private struct Proposed {
    let gate: PreflightResult
    let output: OptimizerOutput
}

private func propose(_ url: URL) async throws -> Proposed {
    let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
    guard let context = gate.context, let package = gate.package else {
        return Proposed(gate: gate, output: OptimizerOutput())
    }
    return Proposed(gate: gate, output: try await CalcChainOptimizer().propose(package, context: context))
}

/// "name" or "name:part", the reference's spelling of a finding of PKG-003.
private func findingKeys(_ findings: [Finding], withParts: Bool) -> [String] {
    findings.map { finding in
        let name = String(finding.code.rawValue.dropFirst("PKG-003.".count))
        guard withParts else { return name }
        let part = finding.subjects.compactMap { subject -> String? in
            if case .part(let part) = subject { spelled(part) } else { nil }
        }.first
        return part.map { "\(name):\($0)" } ?? name
    }.sorted()
}

@Suite struct PKG003Tests {
    @Test func fixturesMatchTheReference() async throws {
        let rows = try expectations("PKG-003")
        #expect(rows.count == 21)
        for (fixture, row) in rows.sorted(by: { $0.key < $1.key }) {
            let label: Comment = "\(fixture)"
            #expect(Set((row.object ?? [:]).keys).isSubset(of: rowKeys), label)
            let proposed = try await propose(Fixtures.url("PKG-003/\(fixture)"))
            let output = proposed.output
            #expect(
                proposed.gate.policy.writeBlockers.map(\.rawValue).sorted() == (row["writeBlockers"]?.strings ?? []),
                label)
            guard row["offered"]?.bool != false else {
                #expect(output.opportunities.isEmpty, label)
                #expect(
                    findingKeys(output.findings, withParts: true) == (row["notOffered"]?.strings ?? []).sorted(), label)
                continue
            }
            let opportunity = try #require(output.opportunities.first, label)
            #expect(output.opportunities.count == 1, label)
            #expect(opportunity.id.rawValue == "PKG-003", label)
            #expect(opportunity.risk.rawValue.uppercased() == row["risk"]?.string, label)
            #expect(opportunity.selectedByDefault == (row["risk"]?.string == "LOW"), label)
            let own = Set(opportunity.confirmations)
            let all = own.union(proposed.gate.policy.writeConfirmations).map(\.rawValue).sorted()
            #expect(all == (row["confirmations"]?.strings ?? []).sorted(), label)
            #expect(findingKeys(output.findings, withParts: false) == (row["findings"]?.strings ?? []).sorted(), label)

            let changes = opportunity.changeSet.changes
            #expect(opportunity.changeSet.scope == .packageOnly, label)
            #expect(changes.filter { $0.action == .delete }.map { spelled($0.part) } == row["delete"]?.strings, label)
            let overrides = changes.filter { $0.part == .contentTypes }.flatMap { change -> [String] in
                guard case .edit(let edits) = change.action else { return [] }
                return edits.compactMap { edit in
                    if case .contentTypeOverride(let part) = edit.selector { spelled(part).lowercased() } else { nil }
                }
            }
            #expect(overrides == (row["overrides"]?.strings ?? []), label)
            // one relationship cut per deleted part, in the `.rels` of the main part
            let relationshipCuts = changes.filter { $0.part.relationshipsSource != nil }.flatMap { change -> [String] in
                guard case .edit(let edits) = change.action else { return [] }
                return edits.compactMap { edit in
                    if case .relationship(let id) = edit.selector { id } else { nil }
                }
            }
            #expect(relationshipCuts.count == row["delete"]?.array?.count, label)
            #expect(changes.count == 1 + 1 + (overrides.isEmpty ? 0 : 1), label)
            #expect((opportunity.heuristic?.bytes ?? 0) > 0, label)
        }
    }

    @Test func mediumNeedsTheConfirmation() async throws {
        let proposed = try await propose(Fixtures.url("PKG-003/neg_iterate.xlsx"))
        let context = try #require(proposed.gate.context)
        let planner = try Planner(policy: context.policy, opportunities: proposed.output.opportunities)
        #expect(planner.defaultSelection.isEmpty)
        let plan = try planner.plan(selection: [OpportunityID(rawValue: "PKG-003")])
        #expect(plan.requiredConfirmations == [.iterativeCalculation])
        #expect(throws: PlanError.confirmationMissing([.iterativeCalculation])) {
            try planner.authorize(plan, granted: [])
        }
        try planner.authorize(plan, granted: [.iterativeCalculation])
    }

    @Test func lowIsSelectedByDefault() async throws {
        let proposed = try await propose(Fixtures.url("PKG-003/pos_calcchain.xlsx"))
        let context = try #require(proposed.gate.context)
        let planner = try Planner(policy: context.policy, opportunities: proposed.output.opportunities)
        #expect(planner.defaultSelection == [OpportunityID(rawValue: "PKG-003")])
        let plan = try planner.plan(selection: planner.defaultSelection)
        #expect(plan.scope == .packageOnly)
        #expect(plan.changes.count == 3)
    }

    // MARK: .xlsb: BrtCalcProp (MS-XLSB, record 157)

    /// The fixture's `.xlsb` with the record of `calcProp` rewritten: `length` bytes of payload with `flags`, `copies` times.
    private func binaryBook(length: Int, flags: UInt8, copies: Int = 1) async throws -> [UInt8] {
        try await rebuilt(Fixtures.url("PKG-003/pos_calcchain.xlsb"), part: "xl/workbook.bin") {
            try patched($0, length, flags, copies)
        }
    }

    private func patched(_ workbook: [UInt8], _ length: Int, _ flags: UInt8, _ copies: Int) throws -> [UInt8] {
        // BrtCalcProp: type 157 takes two bytes (0x9D 0x01), then the size (one byte below 128)
        let at = try #require(workbook.indices.dropLast(3).first { workbook[$0] == 0x9D && workbook[$0 + 1] == 0x01 })
        let size = Int(workbook[at + 2])
        let start = at + 3
        var payload = Array(workbook[start..<start + size])
        payload = Array(payload.prefix(24)) + [flags, 0b1100_0000 >> 6] + Array(repeating: 0, count: max(size - 26, 0))
        payload = Array(payload.prefix(length))
        let record = [0x9D, 0x01, UInt8(length)] + payload
        return Array(workbook[..<at]) + (0..<copies).flatMap { _ in record } + Array(workbook[(start + size)...])
    }

    private func risk(of book: [UInt8], extension type: String = "xlsb") async throws -> (RiskLevel, [String]) {
        try await withFile(book, extension: type) { url in
            let proposed = try await propose(url)
            let opportunity = try #require(proposed.output.opportunities.first)
            return (opportunity.risk, findingKeys(proposed.output.findings, withParts: false))
        }
    }

    @Test func calcPropOfTwentySixBytesWithoutIterationIsLow() async throws {
        let result = try await risk(of: binaryBook(length: 26, flags: 0b0000_1010))
        #expect(result.0 == .low)
        #expect(result.1.isEmpty)
    }

    @Test func fIterIsBitTwo() async throws {
        let result = try await risk(of: binaryBook(length: 26, flags: 0b0000_1110))
        #expect(result.0 == .medium)
        #expect(result.1 == ["iterativeCalculation"])
    }

    @Test func calcPropOfTwentyFiveBytesIsUnknownAndMedium() async throws {
        let result = try await risk(of: binaryBook(length: 25, flags: 0b0000_1010))
        #expect(result.0 == .medium)
        #expect(result.1 == ["calcSettingsUnknown"])
    }

    @Test func twoRecordsOfSettingsAreUnknown() async throws {
        let result = try await risk(of: binaryBook(length: 26, flags: 0b0000_1010, copies: 2))
        #expect(result.0 == .medium)
        #expect(result.1 == ["calcSettingsUnknown"])
    }

    // MARK: .xlsx: calcPr

    /// Only a clear "no" goes without a question.
    @Test(arguments: [
        ("", nil), ("<calcPr/>", nil), ("<calcPr iterate=\"0\"/>", nil), ("<calcPr iterate=\"false\"/>", nil),
        ("<calcPr x:iterate=\"1\" xmlns:x=\"urn:x\"/>", nil), ("<x:calcPr iterate=\"1\" xmlns:x=\"urn:x\"/>", nil),
        ("<calcPr iterate=\"1\"/>", "iterativeCalculation"), ("<calcPr iterate=\"true\"/>", "iterativeCalculation"),
        ("<calcPr iterate=\"on\"/>", "calcSettingsUnknown"), ("<calcPr iterate=\"TRUE\"/>", "calcSettingsUnknown"),
        ("<calcPr iterate=\" 1 \"/>", "calcSettingsUnknown"), ("<calcPr iterate=\"\"/>", "calcSettingsUnknown"),
        ("<calcPr iterate=\"0\"/><calcPr iterate=\"1\"/>", "calcSettingsUnknown"),
        ("<calcPr/><calcPr/>", "calcSettingsUnknown"),
        (
            "<mc:AlternateContent><mc:Choice Requires=\"x\">CALC</mc:Choice></mc:AlternateContent>",
            "iterativeCalculation"
        ),
        ("<mc:AlternateContent><mc:Fallback>CALC</mc:Fallback></mc:AlternateContent>", "iterativeCalculation"),
        ("<extLst><ext uri=\"x\">CALC</ext></extLst>", "iterativeCalculation"),
    ])
    func calcPrOfAWorkbook(settings: String, finding: String?) async throws {
        let text = settings.replacing("CALC", with: "<calcPr iterate=\"1\"/>").replacing(
            "<mc:AlternateContent>",
            with: "<mc:AlternateContent xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\">")
        let book = try await rebuilt(Fixtures.url("PKG-003/pos_calcchain.xlsx"), part: "xl/workbook.xml") { bytes in
            let workbook = String(decoding: bytes, as: UTF8.self).replacing(/<calcPr[^>]*>/, with: "")
            return Array(workbook.replacing("</workbook>", with: text + "</workbook>").utf8)
        }
        let result = try await risk(of: book, extension: "xlsx")
        #expect(result.0 == (finding == nil ? .low : .medium))
        #expect(result.1 == (finding.map { [$0] } ?? []))
    }
}
