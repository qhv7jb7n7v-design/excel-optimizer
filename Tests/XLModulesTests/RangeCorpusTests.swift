import Foundation
import Testing
import XLModules

// The operations of 0.3 over the RANGE fixtures and the local corpora (design 3.2, T16). The corpora are never in the
// repository and absent in CI. Every book: Preflight → the optimizers of `ModuleCatalog.optimizers03` → every
// opportunity selected, every confirmation granted → Execution → L1 → L2 of the sheets changed by rule → the result
// opened again → the rules of the sheets find nothing more in it. The corpora: `corpus.py optimize --catalog 0.3`.
//
// The variables are those of PackagingCorpusTests: XLOPT_OPTIMIZE_LIST, XLOPT_OPTIMIZE_OUT, XLOPT_OPTIMIZE_REPORT.
// A row of the report holds codes, part names and numbers, never a sheet name, an address or a value.

private let environment = ProcessInfo.processInfo.environment

private struct MuteLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let rangeModules = ["RANGE-001", "RANGE-002", "RANGE-003"]

/// What the whole path of 0.3 did with one book.
struct OptimizationRun {
    let gate: PreflightResult
    var opportunities: [OptimizationOpportunity] = []
    var findings: [Finding] = []
    var plan: ExecutionPlan?
    var status = PackagingStatus.notWritable
    /// The result opened again (only when written).
    var result: PreflightResult?
    var proposing = Duration.zero
    var executing = Duration.zero

    var report: ExecutionReport? {
        if case .written(let report) = status { report } else { nil }
    }
}

/// XLOPT_OPTIMIZE_SELECTION=default takes what is selected before the user confirms anything, as `xlopt optimize`
/// without `--confirm` does; otherwise everything offered is taken.
private let takesDefaultsOnly = environment["XLOPT_OPTIMIZE_SELECTION"] == "default"

/// `xlopt optimize --confirm all` with the catalog of 0.3, or without `--confirm`. `target` must not exist; it is
/// left for the caller.
func runOptimization(_ source: URL, target: URL) async throws -> OptimizationRun {
    let gate = await preflight(source, limits: ReadLimits(), log: MuteLog())
    var run = OptimizationRun(gate: gate)
    guard let context = gate.context, let package = gate.package, gate.policy.writeScope != .none else { return run }
    let clock = ContinuousClock()
    var start = clock.now
    for optimizer in ModuleCatalog.optimizers03 {
        let output = try await optimizer.propose(package, context: context)
        run.opportunities += output.opportunities
        run.findings += output.findings
    }
    run.proposing = clock.now - start
    if !gate.policy.writeBlockers.isEmpty {
        run.status = .blocked(gate.policy.writeBlockers)
        return run
    }
    var selection = Set(run.opportunities.map(\.id))
    if takesDefaultsOnly {
        selection = Set(run.opportunities.filter(\.selectedByDefault).map(\.id))
    }
    guard !selection.isEmpty else {
        run.status = .nothingOffered
        return run
    }
    do {
        run.plan = try Planner(policy: gate.policy, opportunities: run.opportunities).plan(selection: selection)
    } catch {
        run.status = .planRefused(error)
        return run
    }
    guard let plan = run.plan else { return run }
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases),
        destination: .sibling(target, overwrite: false), source: source)
    start = clock.now
    do {
        run.status = .written(try await Executor.execute(request, source: gate, progress: NoExecutionProgress()))
    } catch ExecutionError.blocked(let blockers) {
        run.status = .blocked(blockers)
    } catch {
        run.status = .executionRefused(error)
    }
    run.executing = clock.now - start
    if run.report != nil { run.result = await preflight(target, limits: ReadLimits(), log: MuteLog()) }
    return run
}

// MARK: - what the plan removes

/// The numbers of the plan. `Executor` refuses a sheet whose cut gives other numbers, so of a written book they are
/// what was removed.
private func removed(_ plan: ExecutionPlan) -> [String: Int64] {
    var total: [String: Int64] = [:]
    func add(_ key: String, _ count: Int64) { total[key, default: 0] += count }
    for change in plan.changes {
        guard case .editSheet(let edit) = change.action else { continue }
        add("sheets", 1)
        if let cells = edit.cells?.expected {
            add(edit.cells?.clearsSheetWithoutData == true ? "sheetsRANGE-001.noData" : "sheetsRANGE-001", 1)
            add("cells", cells.cells)
            add("cellRows", cells.rows)
        }
        if let lines = edit.lines?.expected {
            add("sheetsRANGE-002", 1)
            add("rowStyles", lines.rows)
            add("columnStyles", lines.columns)
            add("columns", lines.removedColumns)
            add("lineRowsAlone", lines.removedRowsAlone)
        }
        switch (edit.cells?.expected, edit.lines?.expected) {
        case (_?, let lines?): add("rows", lines.removedRowsWithCells)
        case (let cells?, nil): add("rows", cells.rows)
        case (nil, let lines?): add("rows", lines.removedRowsAlone)
        case (nil, nil): break
        }
        if !edit.formats.isEmpty { add("sheetsRANGE-003", 1) }
        for block in edit.formats {
            add("rules", Int64(block.rules - block.groups.reduce(0) { $0 + $1.rules.count }))
        }
    }
    return total
}

// MARK: - the second run

/// What the rules of the sheets still offer for the copy: "id:sheets".
private func leftInTheCopy(_ run: OptimizationRun) async throws -> [String] {
    guard let package = run.result?.package, let context = run.result?.context else { return ["notOpened"] }
    var left: [String] = []
    for optimizer in ModuleCatalog.optimizers03 where rangeModules.contains(optimizer.id.rawValue) {
        for opportunity in try await optimizer.propose(package, context: context).opportunities
        where !takesDefaultsOnly || opportunity.selectedByDefault {
            left.append("\(opportunity.id.rawValue):\(opportunity.changeSet.changes.count)")
        }
    }
    return left
}

// MARK: - the row of a book

private func refusal(_ error: PlanError) -> [String: Any] {
    switch error {
    case .conflict(let conflict):
        ["kind": "conflict", "part": bareName(conflict.part), "reasons": [conflict.reason.rawValue]]
    case .spliceFailed(let part, let failure):
        ["kind": "spliceFailed", "part": bareName(part), "reasons": [failure.rawValue]]
    default: ["kind": String("\(error)".prefix { $0 != "(" })]
    }
}

private func refusal(_ error: ExecutionError) -> [String: Any] {
    switch error {
    case .plan(let plan): return refusal(plan)
    case .validationFailed(let l1):
        return [
            "kind": "validationFailed", "reasons": l1.failures.map { "\($0.check.rawValue).\($0.reason.rawValue)" },
        ]
    case .semanticsChanged(let l2):
        // the checks and the parts, nothing of the content
        return [
            "kind": "semanticsChanged", "reasons": Set(l2.differences.map { "\($0.check)" }).sorted(),
            "parts": Set(l2.differences.map { bareName($0.part) }).sorted(),
        ]
    case .sourcePartUnreadable(let part): return ["kind": "sourcePartUnreadable", "part": bareName(part)]
    case .partOverReadLimit(let part): return ["kind": "partOverReadLimit", "part": bareName(part)]
    case .unwritable(let reason): return ["kind": "unwritable", "reasons": [reason]]
    default: return ["kind": String("\(error)".prefix { $0 != "(" })]
    }
}

private func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }

private func row(corpus: String, name: String, source: URL, folder: URL) async throws -> [String: Any] {
    let target = folder.appending(path: "result-\(UUID().uuidString).\(source.pathExtension)")
    defer { try? FileManager.default.removeItem(at: target) }
    let run = try await runOptimization(source, target: target)
    var row: [String: Any] = [
        "corpus": corpus, "file": name,
        "sourceSize": run.gate.context?.index.fileSize ?? 0,
        "kind": run.gate.context?.format.kind?.rawValue ?? "none",
        "offered": run.opportunities.map { ["id": $0.id.rawValue, "risk": $0.risk.rawValue] },
        "findings": run.findings.map { finding -> [String: Any] in
            // `literal` is a fixed technical token; sheet names are `sensitive` and are not taken
            let tokens = finding.message.arguments.compactMap { argument -> String? in
                if case .literal(let text) = argument { text } else { nil }
            }
            return ["code": finding.code.rawValue, "arguments": tokens]
        },
        "proposeSeconds": seconds(run.proposing), "executeSeconds": seconds(run.executing),
    ]
    if let plan = run.plan { row["confirmations"] = plan.requiredConfirmations.map(\.rawValue) }
    switch run.status {
    case .notWritable: row["status"] = "notWritable"
    case .nothingOffered: row["status"] = "nothingOffered"
    case .blocked(let blockers):
        row["status"] = "blocked"
        row["blockers"] = blockers.map(\.rawValue)
    case .planRefused(let error):
        row["status"] = "planRefused"
        row["refusal"] = refusal(error)
    case .executionRefused(let error):
        row["status"] = "executionRefused"
        row["refusal"] = refusal(error)
    case .written(let report):
        row["status"] = "written"
        row["resultSize"] = report.resultSize
        row["l1Passed"] = report.l1.passed
        row["savedByOperation"] = Dictionary(uniqueKeysWithValues: report.savings.map { ($0.id.rawValue, $0.bytes) })
        row["overhead"] = report.overhead
        row["reopened"] = run.result?.context != nil
        row["reopenedBlockers"] = run.result?.policy.writeBlockers.map(\.rawValue) ?? []
        row["removed"] = run.plan.map(removed) ?? [:]
        // `Executor` has run L2 (a difference would have refused the write); nil: no sheet was changed by rule
        row["l2"] = report.l2?.differences.map { "\($0.check)" } ?? []
        row["l2Sheets"] = report.l2?.sheetsChecked ?? 0
        row["validateSeconds"] = Double(report.durations.validating.tenths) / 10
        let clock = ContinuousClock()
        let start = clock.now
        row["left"] = try await leftInTheCopy(run)
        row["secondSeconds"] = seconds(clock.now - start)
    }
    return row
}

private func expectSound(_ row: [String: Any], _ label: Comment) {
    switch row["status"] as? String {
    case "written":
        #expect(row["l1Passed"] as? Bool == true, label)
        #expect((row["l2"] as? [String]) == [], label)
        #expect(row["l2Sheets"] as? Int == Int((row["removed"] as? [String: Int64])?["sheets"] ?? 0), label)
        #expect(row["reopened"] as? Bool == true, label)
        #expect((row["reopenedBlockers"] as? [String]) == [], label)
        #expect((row["left"] as? [String]) == [], label)
    case "planRefused", "executionRefused":
        // no damage (the source is untouched), but a gap the report must explain
        Issue.record("\(label): \(row["status"] ?? "") \(row["refusal"] ?? "")")
    default: break
    }
}

@Suite("Operations of 0.3 over the fixtures and the corpora", .serialized)
struct RangeCorpusTests {
    @Test("every RANGE fixture: written, L1, L2, nothing left", arguments: rangeModules)
    func fixtures(_ card: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-range-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var withTheRule = 0
        for fixture in try expectations(card).keys.sorted() {
            let source = Fixtures.url("\(card)/\(fixture)")
            let row = try await row(corpus: card, name: fixture, source: source, folder: folder)
            expectSound(row, "\(card)/\(fixture)")
            let offered = row["offered"] as? [[String: String]] ?? []
            if row["status"] as? String == "written", offered.contains(where: { $0["id"] == card }) { withTheRule += 1 }
        }
        #expect(withTheRule >= 3, "\(card)")
    }

    @Test func everyBookOfTheList() async throws {
        guard let list = environment["XLOPT_OPTIMIZE_LIST"], let out = environment["XLOPT_OPTIMIZE_OUT"],
            let reportPath = environment["XLOPT_OPTIMIZE_REPORT"]
        else { return }
        let books = String(decoding: try Data(contentsOf: URL(filePath: list)), as: UTF8.self)
            .split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        let folder = URL(filePath: out)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: reportPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(filePath: reportPath))
        defer { try? handle.close() }
        // one book at a time: the biggest sheets take hundreds of megabytes
        for fields in books where fields.count == 3 {
            let source = URL(filePath: fields[1])
            let row = try await row(corpus: fields[0], name: fields[2], source: source, folder: folder)
            try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            try handle.write(contentsOf: Data("\n".utf8))
            expectSound(row, "\(fields[0])/\(fields[2])")
        }
    }
}
