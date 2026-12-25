import Foundation
import Synchronization
import Testing
import XLPackage
import XLReport

@testable import xlopt

// Code 6 names the operation and the way out (О-5). The way out is a new run by hand: the program never repeats a write
// by itself, and the new copy goes through L1 and L2 like any other.

private func fixture(_ path: String) -> String {
    URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLoptTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures/\(path)").path
}

private func id(_ name: String) -> OpportunityID { OpportunityID(rawValue: name) }

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-refusal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func names(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["<unreadable>"]).sorted()
}

private func run(_ arguments: [String]) async -> Outcome {
    await CommandLineInterface.run(arguments: ["optimize"] + arguments, environment: ["LANG": "en_US.UTF-8"])
}

private func checks(_ outcome: Outcome) -> [Bool?] {
    let report = (try? JSONSerialization.jsonObject(with: outcome.output) as? [String: Any]) ?? [:]
    return ["l1", "l2"].map { (report[$0] as? [String: Any])?["passed"] as? Bool }
}

/// `source` with one text of its first sheet changed.
private func changed(_ source: String, _ old: String, _ new: String, to target: URL) throws {
    let script = """
        import sys, zipfile
        source, target, old, new = sys.argv[1:]
        name = "xl/worksheets/sheet1.xml"
        with zipfile.ZipFile(source) as z: p = {n: z.read(n) for n in z.namelist()}
        assert old.encode() in p[name]
        p[name] = p[name].replace(old.encode(), new.encode())
        with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
            for n, data in p.items(): z.writestr(n, data)
        """
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = ["python3", "-I", "-c", script, source, target.path, old, new]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}

@Suite struct OptimizeRefusalTests {
    /// The real modules and the real L2: they read the number of a link differently.
    @Test func theOperationIsNamedAndTheRunWithoutItIsChecked() async throws {
        try await withFolder { folder in
            let source = folder.appending(path: "source.xlsx")
            try changed(fixture("LINK-001/pos_after_names.xlsx"), "[3]Data", "[03]Data", to: source)
            let before = try Data(contentsOf: source)
            let copy = folder.appending(path: "copy.xlsx")
            let arguments = [
                source.path, "--out", copy.path, "--format", "json", "--confirm",
                "definedNameRemoval,externalLinkRemoval",
            ]
            let refused = await run(arguments)
            #expect(refused.exitCode == 6)
            #expect(checks(refused) == [nil, false])
            #expect(
                refused.errors.dropFirst() == [
                    "xlopt: this is an error of SheetSlim; it may come from: LINK-001",
                    "xlopt: to make a copy without that, run again with --skip LINK-001",
                    "xlopt: to make a copy with recompression only, run again with --only PKG-001",
                ])
            #expect(names(in: folder) == ["source.xlsx"], "nothing is written, and nothing is tried again")

            let without = await run(arguments + ["--skip", "LINK-001"])
            #expect(without.exitCode == 0 && without.errors.isEmpty, "\(without.errors)")
            #expect(checks(without) == [true, true])
            #expect(names(in: folder) == ["copy.xlsx", "source.xlsx"])
            #expect(try Data(contentsOf: source) == before)
        }
    }

    /// A copy refused on purpose: one write only, whatever is suspected.
    @Test(arguments: [
        (
            ExecutionError.semanticsChanged(
                L2Report(
                    sheetsChecked: 1,
                    differences: [L2Difference(part: PartName(rawValue: "/xl/a.xml"), check: .content)],
                    suspects: [id("RANGE-001"), id("RANGE-002")])), 4
        ),
        (
            .semanticsChanged(
                L2Report(
                    sheetsChecked: 1,
                    differences: [L2Difference(part: PartName(rawValue: "/xl/a.xml"), check: .unreadable)])), 2
        ),
        (
            .validationFailed(
                L1Report(
                    failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 1, duration: Fixed1(rounding: 0))), 2
        ),
        // the workbook was changed by somebody: another selection does not help
        (
            .validationFailed(
                L1Report(
                    failures: [L1Failure(.sourceUnchanged, .digestDiffers)], partsChecked: 1,
                    duration: Fixed1(rounding: 0))), 1
        ),
    ])
    func aRefusedCopyIsNotTriedAgain(_ error: ExecutionError, lines: Int) async throws {
        try await withFolder { folder in
            var options = OptimizeOptions(file: fixture("RANGE-001/excel_tail_after_delete.xlsx"))
            options.out = folder.appending(path: "copy.xlsx").path
            let writes = Mutex(0)
            var command = OptimizeCommand(options: options, messages: Messages(.en), diagnostics: { _ in })
            command.write = { _, _, _, _ async throws(ExecutionError) in
                writes.withLock { $0 += 1 }
                throw error
            }
            let outcome = await command.run()
            #expect(outcome.exitCode == 6)
            #expect(outcome.errors.count == lines, "\(outcome.errors)")
            #expect(writes.withLock { $0 } == 1)
            #expect(names(in: folder).isEmpty)
        }
    }

    @Test func theWayOutIsNotTheSameRunAgain() {
        let command = OptimizeCommand(
            options: OptimizeOptions(file: "a"), messages: Messages(.ru), diagnostics: { _ in })
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let refused = ExecutionError.semanticsChanged(
            L2Report(
                sheetsChecked: 1, differences: [L2Difference(part: part, check: .content)],
                suspects: [id("RANGE-001")]))
        func hints(_ error: ExecutionError, _ selected: [String]) -> [String] {
            Array(command.mapped(error, selected: selected.map(id)).errors.dropFirst())
        }
        #expect(hints(refused, ["PKG-001", "RANGE-001"]).count == 3)
        // without it nothing is left to do
        #expect(
            hints(refused, ["RANGE-001"]) == [
                "xlopt: это ошибка SheetSlim; возможная причина: RANGE-001",
                "xlopt: чтобы получить копию только со сжатием, повторите с --only PKG-001",
            ])
        let damaged = L1Report(
            failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 1, duration: Fixed1(rounding: 0))
        #expect(hints(.validationFailed(damaged), ["PKG-001"]).isEmpty)
    }
}
