import Foundation
import Testing
import XLModules

// The no-op round trip over the local corpora (task 2.9, Q-02; V-01): every writable book goes through Execution with
// an empty plan (no operation selected, `requireSaving: false`), so the writer copies every part raw and L1 checks
// the copy. The CLI has no such path (an empty selection ends as "nothing to optimize" without a file), hence this
// harness. The result stays in XLOPT_NOOP_OUT for `python3 -I Tools/corpus.py noop`, which compares it with the
// source part by part, independently of the Swift code, and deletes it. Absent in CI: without the variables the
// test does nothing.
//
// XLOPT_NOOP_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_NOOP_OUT: the folder for the results, named by the line number of the book.
// XLOPT_NOOP_REPORT: JSON Lines, one row per book: status, codes and numbers, never content.

private let noopEnvironment = ProcessInfo.processInfo.environment

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// An empty plan of a writable book, written to `target`: the status and what L1 said. Every confirmation is
/// granted: a signed book asks for `signedPackage` even when nothing changes.
func runNoop(_ source: URL, target: URL) async -> [String: Any] {
    let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
    guard gate.context != nil, gate.package != nil, gate.policy.writeScope != .none else {
        return ["status": "notWritable"]
    }
    if !gate.policy.writeBlockers.isEmpty {
        return ["status": "blocked", "blockers": gate.policy.writeBlockers.map(\.rawValue)]
    }
    let plan: ExecutionPlan
    do {
        plan = try Planner(policy: gate.policy, opportunities: []).plan(selection: [])
    } catch {
        return ["status": "planRefused", "reason": "\(error)".prefix { $0 != "(" }.description]
    }
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
        source: source)
    do {
        let report = try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
        return [
            "status": "written", "resultSize": report.resultSize, "sourceSize": report.sourceSize,
            "l1Passed": report.l1.passed,
            "l1Failures": report.l1.failures.map { "\($0.check.rawValue).\($0.reason.rawValue)" },
            "reportedParts": report.parts.count, "becameZip64": report.becameZip64,
        ]
    } catch ExecutionError.blocked(let blockers) {
        return ["status": "blocked", "blockers": blockers.map(\.rawValue)]
    } catch {
        return ["status": "executionRefused", "reason": "\(error)".prefix { $0 != "(" }.description]
    }
}

@Suite("No-op round trip over the corpora", .serialized)
struct NoopCorpusTests {
    @Test func everyBookOfTheList() async throws {
        guard let list = noopEnvironment["XLOPT_NOOP_LIST"], let out = noopEnvironment["XLOPT_NOOP_OUT"],
            let reportPath = noopEnvironment["XLOPT_NOOP_REPORT"]
        else { return }
        let lines = String(decoding: try Data(contentsOf: URL(filePath: list)), as: UTF8.self)
            .split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        let folder = URL(filePath: out)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: reportPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(filePath: reportPath))
        defer { try? handle.close() }
        for (index, fields) in lines.enumerated() where fields.count == 3 {
            let source = URL(filePath: fields[1])
            let target = folder.appending(path: "\(index).\(source.pathExtension)")
            var row = await runNoop(source, target: target)
            row["corpus"] = fields[0]
            row["file"] = fields[2]
            row["index"] = index
            if row["status"] as? String == "written" { row["result"] = target.path }
            try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            try handle.write(contentsOf: Data("\n".utf8))
            let label: Comment = "\(fields[0])/\(fields[2])"
            if row["status"] as? String == "written" {
                #expect(row["l1Passed"] as? Bool == true, label)
            }
            if ["planRefused", "executionRefused"].contains(row["status"] as? String) {
                Issue.record("\(label): \(row["status"] ?? "") \(row["reason"] ?? "")")
            }
        }
    }
}
