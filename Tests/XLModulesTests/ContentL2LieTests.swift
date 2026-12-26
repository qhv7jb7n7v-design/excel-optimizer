import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct NoAudit: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] { [] }
}

@Suite struct ContentL2LieTests {
    /// What the person was shown is what was done, for every kind of fix the module has.
    @Test func noLieGoesThrough() async throws {
        let liar = Liar()
        let books = try expectations("REPAIR-001").filter { name, row in
            row["copy"]?.bool == true && name.hasPrefix("pos_")
        }
        for name in books.keys.sorted() {
            let source = Fixtures.url("REPAIR-001/\(name)")
            let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-lie-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let opened = await preflight(source, limits: ReadLimits(), log: SilentLog())
            let package = try #require(opened.package)
            let context = try #require(opened.context)
            let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
            let request = ContentWriteRequest(
                plan: try ContentPlanner(opened).plan(proposal, mode: .repair), proposal: proposal, mode: .repair,
                accepted: Set(ConsentKind.allCases), granted: Set(WriteConfirmation.allCases), source: source,
                file: folder.appending(path: "copy").appendingPathExtension(source.pathExtension), audit: NoAudit())
            let file = try await Executor.applyContent(
                request, source: opened, check: liar, progress: NoExecutionProgress(), hooks: Executor.Hooks())
            #expect(file.l2.passed, "\(name)")
        }
        let believed = liar.believed.withLock { $0 }.sorted()
        #expect(believed.isEmpty, "\(believed.count): \(believed)")
        #expect(liar.told.withLock { $0.count } == Lie.allCases.count - Lie.ofGoogle.count)
        #expect(liar.kinds.withLock { $0.count } >= 30)
    }
}
