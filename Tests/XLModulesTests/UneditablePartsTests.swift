import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// Parts the write cannot edit, or the check of the copy cannot read: the operation that needs them is not offered,
// says why, and everything else of the plan is written. Each of these books used to lose the whole optimization.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Written {
    let offered: [String]
    /// Code and the literal argument: "PKG-003.partUnreadable malformed".
    let reasons: [String]
}

/// Everything the modules offer, selected, confirmed and written.
private func writeAll(_ source: URL) async throws -> Written {
    let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    var opportunities: [OptimizationOpportunity] = []
    var reasons: [String] = []
    for optimizer in ModuleCatalog.optimizers03 {
        let output = try await optimizer.propose(package, context: context)
        opportunities += output.opportunities
        for finding in output.findings where !finding.code.rawValue.hasPrefix("PKG-001") {
            let literal = finding.message.arguments.lazy.compactMap { argument -> String? in
                if case .literal(let text) = argument { text } else { nil }
            }.first
            let reason = "\(finding.code.rawValue) \(literal ?? "")"
            if !reasons.contains(reason) { reasons.append(reason) }
        }
    }
    let target = FileManager.default.temporaryDirectory.appending(
        path: "\(UUID().uuidString).\(source.pathExtension)")
    defer { try? FileManager.default.removeItem(at: target) }
    let report = try await Executor.execute(
        ExecutionRequest(
            plan: try Planner(policy: context.policy, opportunities: opportunities)
                .plan(selection: Set(opportunities.map(\.id))),
            granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false), source: source),
        source: gate, progress: NoExecutionProgress())
    #expect(report.l1.passed)
    #expect(report.l2?.passed ?? true)
    return Written(offered: opportunities.map(\.id.rawValue).sorted(), reasons: reasons.sorted())
}

/// The parts of a fixture, for the test to change; stored in the new file, so PKG-001 has nothing to do in it.
private func parts(of fixture: String) async throws -> [String: [UInt8]] {
    let gate = await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: SilentLog())
    let package = try #require(gate.package)
    let context = try #require(gate.context)
    var found: [String: [UInt8]] = [:]
    for part in context.index.parts {
        let stream = try package.stream(part)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
            bytes += buffer[..<count]
        }
        found[String(part.rawValue.dropFirst())] = bytes
    }
    return found
}

@Suite struct UneditablePartsTests {
    @Test(arguments: [
        ("META-001/neg_printer_settings_in_cell.xlsx", "META-001.printerSettingsPresent referencedOutsidePageSetup"),
        (
            "META-001/neg_printer_settings_in_cell_and_page.xlsx",
            "META-001.printerSettingsPresent referencedOutsidePageSetup"
        ),
        ("PKG-003/neg_relationship_used.xlsx", "PKG-003.relationshipUsed "),
    ])
    func theRestIsWritten(_ fixture: String, _ reason: String) async throws {
        let written = try await writeAll(Fixtures.url(fixture))
        #expect(written.offered == ["PKG-001"])
        #expect(written.reasons == [reason])
    }

    /// The workbook of an .xlsb names its relationships in strings: length, then UTF-16LE.
    @Test(arguments: [("rId2", false), ("rId22", true)])
    func calcChainNamedInABinaryWorkbook(_ id: String, _ offered: Bool) async throws {
        var parts = try await parts(of: "PKG-003/pos_calcchain.xlsb")
        let units: [UInt8] = id.utf8.flatMap { [$0, UInt8(0)] }
        let string = [UInt8(id.utf8.count), 0, 0, 0] + units
        // a record of an unknown type (0x0FFF) at the end
        let record: [UInt8] = [0xFF, 0x1F, UInt8(string.count)] + string
        parts["xl/workbook.bin", default: []] += record
        let entries = parts.sorted { $0.key < $1.key }.map { PackagePart($0.key, bytes: $0.value) }
        let written = try await withFile(zip(entries), extension: "xlsb") { try await writeAll($0) }
        #expect(written.offered.contains("PKG-003") == offered)
        #expect(written.reasons.contains("PKG-003.relationshipUsed ") != offered)
    }

    /// A plan that forgets the `pageSetup` inside a cell, as META-001 once did: L1 alone keeps the file from being
    /// written, though no byte of the sheet changes and L2 has nothing to do.
    @Test func l1StopsAPlanThatLeavesAReference() async throws {
        let source = Fixtures.url("META-001/neg_printer_settings_in_cell.xlsx")
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        let printer = PartName(rawValue: "/xl/printerSettings/printerSettings1.bin")
        func cut(_ part: String, _ selector: ElementSelector) -> PartChange {
            PartChange(
                part: PartName(rawValue: part),
                action: .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)]))
        }
        let forged = OptimizationOpportunity(
            id: OpportunityID(rawValue: "META-001.printerSettings"), risk: .medium,
            confirmations: [.printerSettingsReset],
            changeSet: ChangeSet([
                PartChange(part: printer, action: .delete),
                cut("/xl/worksheets/_rels/sheet1.xml.rels", .relationship(id: "rId1")),
                cut("/[Content_Types].xml", .contentTypeOverride(part: printer)),
            ]))
        let target = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        defer { try? FileManager.default.removeItem(at: target) }
        let plan = try Planner(policy: gate.policy, opportunities: [forged]).plan(selection: [forged.id])
        let sheet = ObjectRef.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))
        do {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: source),
                source: gate, progress: NoExecutionProgress())
            Issue.record("the copy was written")
        } catch ExecutionError.validationFailed(let report) {
            #expect(report.failures == [L1Failure(.opcIntegrity, .removedIdReferenced, subjects: [sheet])])
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}
