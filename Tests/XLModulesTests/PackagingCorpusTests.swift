import Foundation
import Testing
import XLModules

// The three operations of 0.2 over the local corpora (design 2.2, T13), never in the repository and absent in CI.
// Every book: Preflight → the optimizers of `ModuleCatalog.optimizers02` → every opportunity selected, every
// confirmation granted → Execution → L1 → the result opened again. Run by `python3 -I Tools/corpus.py optimize`.
//
// XLOPT_OPTIMIZE_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_OPTIMIZE_OUT: a temporary folder for the results; every result is deleted once it is checked.
// XLOPT_OPTIMIZE_REPORT: a JSON Lines file, one row per book: codes, part names and numbers, never content.

private let environment = ProcessInfo.processInfo.environment

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Part names as the references spell them: no leading "/".
func bareName(_ part: PartName) -> String {
    part.rawValue.hasPrefix("/") ? String(part.rawValue.dropFirst()) : part.rawValue
}

/// What the whole path did with one book.
enum PackagingStatus: Equatable {
    /// Preflight: no package, or a scope of `none` (rejected, analysis only).
    case notWritable
    /// `policy.writeBlockers` (П-1, Р-3, …) or a blocker of `SourceIntegrity` at Execution.
    case blocked([WriteBlocker])
    /// No optimizer offered anything.
    case nothingOffered
    case planRefused(PlanError)
    case executionRefused(ExecutionError)
    case written(ExecutionReport)
}

struct PackagingRun {
    let gate: PreflightResult
    let opportunities: [OptimizationOpportunity]
    let findings: [Finding]
    let plan: ExecutionPlan?
    let status: PackagingStatus
    /// The result opened again (only when written).
    let result: PreflightResult?

    func opportunity(_ id: String) -> OptimizationOpportunity? {
        opportunities.first { $0.id.rawValue == id }
    }

    var report: ExecutionReport? {
        if case .written(let report) = status { report } else { nil }
    }
}

/// The optimizers of 0.2, with `declined` passed to META-001 (the user refused those confirmations).
func packagingOptimizers(declined: Set<WriteConfirmation>) -> [any Optimizer] {
    ModuleCatalog.optimizers02.map { optimizer in
        optimizer is MetadataOptimizer && !declined.isEmpty ? MetadataOptimizer(declined: declined) : optimizer
    }
}

/// The path of `xlopt optimize --confirm all`: every optimizer, every opportunity (or the given ones), every
/// confirmation but the declined ones. `target` must not exist; it is left in place for the caller.
func runPackaging(
    _ source: URL, target: URL, declined: Set<WriteConfirmation> = [], only: Set<OpportunityID>? = nil
) async throws -> PackagingRun {
    let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
    guard let context = gate.context, let package = gate.package, gate.policy.writeScope != .none else {
        return PackagingRun(gate: gate, opportunities: [], findings: [], plan: nil, status: .notWritable, result: nil)
    }
    var opportunities: [OptimizationOpportunity] = []
    var findings: [Finding] = []
    for optimizer in packagingOptimizers(declined: declined) {
        let output = try await optimizer.propose(package, context: context)
        opportunities += output.opportunities
        findings += output.findings
    }
    func finish(_ plan: ExecutionPlan?, _ status: PackagingStatus, _ result: PreflightResult? = nil) -> PackagingRun {
        PackagingRun(
            gate: gate, opportunities: opportunities, findings: findings, plan: plan, status: status, result: result)
    }
    if !gate.policy.writeBlockers.isEmpty { return finish(nil, .blocked(gate.policy.writeBlockers)) }
    let selection = Set(opportunities.map(\.id)).filter { only?.contains($0) ?? true }
    guard !selection.isEmpty else { return finish(nil, .nothingOffered) }

    let plan: ExecutionPlan
    do {
        plan = try Planner(policy: gate.policy, opportunities: opportunities).plan(selection: selection)
    } catch {
        return finish(nil, .planRefused(error))
    }
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases).subtracting(declined),
        destination: .sibling(target, overwrite: false), source: source)
    let report: ExecutionReport
    do {
        report = try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
    } catch ExecutionError.blocked(let blockers) {
        return finish(plan, .blocked(blockers))
    } catch {
        return finish(plan, .executionRefused(error))
    }
    let result = await preflight(target, limits: ReadLimits(), log: SilentLog())
    return finish(plan, .written(report), result)
}

// MARK: - the corpus run

private struct Book {
    let corpus: String
    let url: URL
    let name: String
}

private func books() throws -> [Book] {
    guard let list = environment["XLOPT_OPTIMIZE_LIST"] else { return [] }
    return String(decoding: try Data(contentsOf: URL(filePath: list)), as: UTF8.self)
        .split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return fields.count == 3 ? Book(corpus: fields[0], url: URL(filePath: fields[1]), name: fields[2]) : nil
        }
}

/// A token for a refusal: the case and its reason, never a path.
private func token(_ error: PlanError) -> [String: Any] {
    switch error {
    case .blocked(let blockers): ["kind": "planBlocked", "reasons": blockers.map(\.rawValue)]
    case .confirmationMissing(let missing): ["kind": "confirmationMissing", "reasons": missing.map(\.rawValue)]
    case .unknownOpportunity(let id): ["kind": "unknownOpportunity", "opportunity": id.rawValue]
    case .duplicateOpportunity(let id): ["kind": "duplicateOpportunity", "opportunity": id.rawValue]
    case .invalidOpportunity(let id, let reason):
        ["kind": "invalidOpportunity", "opportunity": id.rawValue, "reasons": [reason.rawValue]]
    case .riskNotAllowed(let id): ["kind": "riskNotAllowed", "opportunity": id.rawValue]
    case .scopeNotAllowed(let id, _, _): ["kind": "scopeNotAllowed", "opportunity": id.rawValue]
    case .conflict(let conflict):
        ["kind": "conflict", "part": bareName(conflict.part), "reasons": [conflict.reason.rawValue]]
    case .spliceFailed(let part, let failure):
        ["kind": "spliceFailed", "part": bareName(part), "reasons": [failure.rawValue]]
    }
}

private func token(_ error: ExecutionError) -> [String: Any] {
    switch error {
    case .plan(let plan): token(plan)
    case .validationFailed(let l1):
        [
            "kind": "validationFailed",
            "reasons": l1.failures.map { "\($0.check.rawValue).\($0.reason.rawValue)" },
            "parts": l1.failures.flatMap(\.subjects).compactMap { subject -> String? in
                if case .part(let part) = subject { bareName(part) } else { nil }
            },
        ]
    case .sourcePartUnreadable(let part): ["kind": "sourcePartUnreadable", "part": bareName(part)]
    case .partOverReadLimit(let part): ["kind": "partOverReadLimit", "part": bareName(part)]
    case .partNotInSource(let part): ["kind": "partNotInSource", "part": bareName(part)]
    case .unwritable(let reason): ["kind": "unwritable", "reasons": [reason]]
    default: ["kind": "\(error)".prefix { $0 != "(" }.description]
    }
}

/// The encoding of an XML part by its first bytes (ECMA-376 Part 2 §8.1.5 allows UTF-8 and UTF-16).
private func encoding(of part: PartName, in package: any ReadOnlyPackage) -> String {
    guard let stream = try? package.prefix(part, upTo: 4) else { return "unreadable" }
    var head = [UInt8](repeating: 0, count: 4)
    let count = (try? head.withUnsafeMutableBytes { try stream.read(into: $0) }) ?? 0
    let bytes = Array(head.prefix(count))
    if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) { return "utf16" }
    if bytes.count >= 2, bytes[0] == 0 || bytes[1] == 0 { return "utf16" }
    return "utf8"
}

/// One row of the report: the outcome of the full selection and, when it was refused, of PKG-001 alone.
private func row(_ book: Book, folder: URL) async throws -> [String: Any] {
    let target = folder.appending(path: "result-\(UUID().uuidString).\(book.url.pathExtension)")
    defer { try? FileManager.default.removeItem(at: target) }
    let started = Date()
    let run = try await runPackaging(book.url, target: target)
    var row: [String: Any] = [
        "corpus": book.corpus, "file": book.name,
        "sourceSize": run.gate.context?.index.fileSize ?? 0,
        "kind": run.gate.context?.format.kind?.rawValue ?? "none",
        "offered": run.opportunities.map { ["id": $0.id.rawValue, "risk": $0.risk.rawValue] },
        "findings": run.findings.map { finding -> [String: Any] in
            [
                "code": finding.code.rawValue,
                "arguments": finding.message.arguments.compactMap { argument -> String? in
                    if case .literal(let text) = argument { text } else { nil }
                },
            ]
        },
    ]
    if let plan = run.plan, let package = run.gate.package {
        // which parts the plan edits, and in what encoding: `XMLSplice` refuses UTF-16 (T12 note)
        row["editedEncodings"] = plan.changes.compactMap { change -> [String: String]? in
            guard case .edit = change.action else { return nil }
            return ["part": bareName(change.part), "encoding": encoding(of: change.part, in: package)]
        }
        row["confirmations"] = plan.requiredConfirmations.map(\.rawValue)
    }
    row.merge(describe(run.status, result: run.result)) { $1 }
    row["seconds"] = Date().timeIntervalSince(started)

    // refused with everything selected: what PKG-001 alone gives, so the saving is still measured
    if case .planRefused = run.status, run.opportunity("PKG-001") != nil {
        row["fallback"] = try await fallback(book, folder: folder)
    } else if case .executionRefused = run.status, run.opportunity("PKG-001") != nil {
        row["fallback"] = try await fallback(book, folder: folder)
    }
    return row
}

private func fallback(_ book: Book, folder: URL) async throws -> [String: Any] {
    let target = folder.appending(path: "fallback-\(UUID().uuidString).\(book.url.pathExtension)")
    defer { try? FileManager.default.removeItem(at: target) }
    let run = try await runPackaging(book.url, target: target, only: [OpportunityID(rawValue: "PKG-001")])
    return describe(run.status, result: run.result)
}

private func describe(_ status: PackagingStatus, result: PreflightResult?) -> [String: Any] {
    switch status {
    case .notWritable: return ["status": "notWritable"]
    case .blocked(let blockers): return ["status": "blocked", "blockers": blockers.map(\.rawValue)]
    case .nothingOffered: return ["status": "nothingOffered"]
    case .planRefused(let error): return ["status": "planRefused", "refusal": token(error)]
    case .executionRefused(let error): return ["status": "executionRefused", "refusal": token(error)]
    case .written(let report):
        var saved: [String: Int64] = [:]
        var counts: [String: Int] = [:]
        for part in report.parts {
            saved[part.kind.rawValue, default: 0] += part.footprintBefore - part.compressedAfter
            counts[part.kind.rawValue, default: 0] += 1
        }
        return [
            "status": "written",
            "resultSize": report.resultSize,
            "saved": report.saved,
            "l1Passed": report.l1.passed,
            "l1Failures": report.l1.failures.map { "\($0.check.rawValue).\($0.reason.rawValue)" },
            "partsByKind": counts,
            "becameZip64": report.becameZip64,
            "reopened": result?.context != nil,
            "reopenedBlockers": result?.policy.writeBlockers.map(\.rawValue) ?? [],
        ]
    }
}

@Suite("PKG-001, PKG-003, META-001 over the corpora", .serialized)
struct PackagingCorpusTests {
    @Test func everyBookOfTheList() async throws {
        let list = try books()
        guard !list.isEmpty, let out = environment["XLOPT_OPTIMIZE_OUT"],
            let reportPath = environment["XLOPT_OPTIMIZE_REPORT"]
        else { return }
        let folder = URL(filePath: out)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: reportPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(filePath: reportPath))
        defer { try? handle.close() }

        var written: [String: (source: Int64, result: Int64)] = [:]
        for book in list {
            let row = try await row(book, folder: folder)
            try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            try handle.write(contentsOf: Data("\n".utf8))
            let label: Comment = "\(book.corpus)/\(book.name)"
            switch row["status"] as? String {
            case "written":
                #expect(row["l1Passed"] as? Bool == true, label)
                #expect(row["reopened"] as? Bool == true, label)
                #expect((row["reopenedBlockers"] as? [String])?.isEmpty == true, label)
                let source = row["sourceSize"] as? Int64 ?? 0
                let result = row["resultSize"] as? Int64 ?? source
                written[book.corpus, default: (0, 0)].source += source
                written[book.corpus, default: (0, 0)].result += result
            case "planRefused", "executionRefused":
                // a refusal is no damage (the source is untouched), but it is a gap the report must explain
                Issue.record("\(label): \(row["status"] ?? "") \(row["refusal"] ?? "")")
            default: break
            }
        }
        // PKG-001 item 11: the private corpus gets at least 23 % smaller
        if let sizes = written["private"], sizes.source > 0 {
            let share = 1 - Double(sizes.result) / Double(sizes.source)
            #expect(share >= 0.23, "private corpus saved \(share)")
        }
    }
}
