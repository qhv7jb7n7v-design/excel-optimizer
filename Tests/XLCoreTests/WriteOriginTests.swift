import Crypto
import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// The second write of a repair (С-1, T11 of the content design): the corrected temporary file is the source, the
// workbook the person opened is the origin. Neither is written over, and a refused result leaves nothing behind.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// `opened/book.xlsx` is the origin; `made/corrected.xlsx`, a file of its own, is what the write reads.
private final class Desk {
    let folder: URL
    let opened: URL
    let origin: URL
    let corrected: URL

    init() throws {
        let manager = FileManager.default
        folder = manager.temporaryDirectory.appending(path: "xlopt-origin-\(UUID().uuidString)")
        opened = folder.appending(path: "opened")
        origin = opened.appending(path: "book.xlsx")
        corrected = folder.appending(path: "made/corrected.xlsx")
        try manager.createDirectory(at: opened, withIntermediateDirectories: true)
        try manager.createDirectory(at: corrected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: Fixtures.url("PKG-003/pos_calcchain.xlsx"), to: origin)
        try manager.copyItem(at: Fixtures.url("PKG-001/pos_weak_deflate.xlsx"), to: corrected)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var target: URL { opened.appending(path: "book (fixed).xlsx") }

    func sourceOrigin() throws -> SourceOrigin {
        SourceOrigin(url: origin, identity: try #require(FileIdentity(url: origin)), sha256: try sha256(origin))
    }

    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: opened.path)) ?? []).sorted()
    }
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private struct FixedAudit: ResultAudit {
    let answer: [AuditFailure]
    var seen: @Sendable (PreflightResult) -> Void = { _ in }

    func audit(_ result: PreflightResult) async -> [AuditFailure] {
        seen(result)
        return answer
    }
}

private func write(
    _ desk: Desk, origin: SourceOrigin?, to destination: OutputDestination? = nil, audit: (any ResultAudit)? = nil,
    hooks: Executor.Hooks = Executor.Hooks()
) async throws -> Result<ExecutionReport, ExecutionError> {
    let source = await preflight(desk.corrected, limits: ReadLimits(), log: SilentLog())
    let plan = try Planner(policy: source.policy, opportunities: []).plan(selection: [])
    let request = ExecutionRequest(
        plan: plan, granted: [], destination: destination ?? .sibling(desk.target, overwrite: false),
        source: desk.corrected, origin: origin, audit: audit)
    do throws(ExecutionError) {
        return .success(
            try await Executor.execute(
                request, source: source, integrity: nil, progress: NoExecutionProgress(), hooks: hooks))
    } catch {
        return .failure(error)
    }
}

extension Result where Failure == ExecutionError {
    fileprivate var refusal: ExecutionError? {
        if case .failure(let error) = self { error } else { nil }
    }
}

@Suite struct WriteOriginTests {
    @Test func neitherTheOriginNorTheCorrectedFileIsTheTarget() async throws {
        let desk = try Desk()
        let manager = FileManager.default
        let hard = desk.opened.appending(path: "hard.xlsx")
        try manager.linkItem(at: desk.origin, to: hard)
        let symbolic = desk.opened.appending(path: "symbolic.xlsx")
        try manager.createSymbolicLink(at: symbolic, withDestinationURL: desk.origin)
        let folder = desk.folder.appending(path: "other")
        try manager.createSymbolicLink(at: folder, withDestinationURL: desk.opened)
        var targets = [
            desk.origin, hard, symbolic, folder.appending(path: "book.xlsx"),
            desk.opened.appending(path: "../opened/book.xlsx"), desk.corrected,
        ]
        // another case is the same file where the volume says so
        let upper = desk.opened.appending(path: "BOOK.XLSX")
        if manager.fileExists(atPath: upper.path) { targets.append(upper) }
        let origin = try desk.sourceOrigin()
        let names = desk.names

        for target in targets {
            for destination: OutputDestination in [
                .sibling(target, overwrite: false), .sibling(target, overwrite: true), .replacementDirectory(target),
            ] {
                let refusal = try await write(desk, origin: origin, to: destination).refusal
                #expect(refusal == .targetIsSource, "\(target.lastPathComponent)")
            }
        }
        #expect(try sha256(desk.origin) == origin.sha256)
        #expect(desk.names == names)
    }

    @Test func aSoundWriteKeepsBothAndTakesThePermissionsOfTheOrigin() async throws {
        let desk = try Desk()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: desk.origin.path)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: desk.corrected.path)
        let origin = try desk.sourceOrigin()
        let before = try sha256(desk.corrected)

        let report = try await write(desk, origin: origin).get()

        #expect(report.sourceSHA256 == before)
        #expect(try sha256(desk.origin) == origin.sha256)
        #expect(try sha256(desk.corrected) == before)
        #expect(desk.names == ["book (fixed).xlsx", "book.xlsx"])
        let mode = try manager.attributesOfItem(atPath: desk.target.path)[.posixPermissions] as? Int
        #expect(mode == 0o644)
    }

    enum Change: CaseIterable {
        case replaced, removed, rewrittenInPlace, sameSizeInPlace

        func apply(to url: URL) throws {
            switch self {
            case .removed: try FileManager.default.removeItem(at: url)
            case .replaced:
                // the same bytes in another file: still not the one that was opened
                let data = try Data(contentsOf: url)
                let other = url.deletingLastPathComponent().appending(path: "../another")
                try data.write(to: other)
                try FileManager.default.removeItem(at: url)
                try FileManager.default.moveItem(at: other, to: url)
            case .rewrittenInPlace, .sameSizeInPlace:
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                if self == .rewrittenInPlace { try handle.seekToEnd() } else { try handle.seek(toOffset: 40) }
                try handle.write(contentsOf: Data([0xFF, 0x01]))
            }
        }
    }

    @Test(arguments: Change.allCases) func anOriginChangedBeforeTheWriteIsRefused(_ change: Change) async throws {
        let desk = try Desk()
        let origin = try desk.sourceOrigin()
        try change.apply(to: desk.origin)
        let names = desk.names
        #expect(try await write(desk, origin: origin).refusal == .sourceChanged)
        #expect(desk.names == names)
    }

    @Test(arguments: Change.allCases) func anOriginChangedDuringTheWriteIsRefused(_ change: Change) async throws {
        let desk = try Desk()
        let origin = try desk.sourceOrigin()
        var hooks = Executor.Hooks()
        hooks.written = { _ in
            do { try change.apply(to: desk.origin) } catch { Issue.record(error) }
        }
        #expect(try await write(desk, origin: origin, hooks: hooks).refusal == .sourceChanged)
        #expect(desk.names == (change == .removed ? [] : ["book.xlsx"]))
    }

    @Test(arguments: [Change.replaced, .removed]) func theLastLookIsRightBeforeTheRename(_ change: Change) async throws
    {
        let desk = try Desk()
        let origin = try desk.sourceOrigin()
        var hooks = Executor.Hooks()
        hooks.beforeCommit = {
            do { try change.apply(to: desk.origin) } catch { Issue.record(error) }
        }
        #expect(try await write(desk, origin: origin, hooks: hooks).refusal == .sourceChanged)
        #expect(desk.names == (change == .removed ? [] : ["book.xlsx"]))
    }

    @Test func aTargetThatBecomesTheOriginBeforeTheRenameIsRefused() async throws {
        let desk = try Desk()
        let origin = try desk.sourceOrigin()
        var hooks = Executor.Hooks()
        hooks.beforeCommit = {
            do {
                try FileManager.default.linkItem(at: desk.origin, to: desk.target)
            } catch { Issue.record(error) }
        }
        let refusal = try await write(
            desk, origin: origin, to: .replacementDirectory(desk.target), hooks: hooks
        ).refusal
        #expect(refusal == .targetIsSource)
        #expect(try sha256(desk.origin) == origin.sha256)
    }
}

@Suite struct ResultAuditTests {
    private static let found: [AuditFailure] = [
        .causeRemains(FindingCode(rawValue: "A-09.badAddress"), count: 3),
        .unreadable(PartName(rawValue: "/xl/workbook.xml")), .unreadable(nil),
    ]

    @Test func whatTheAuditFindsReachesTheCallerAndNothingIsWritten() async throws {
        let desk = try Desk()
        let refusal = try await write(desk, origin: nil, audit: FixedAudit(answer: Self.found)).refusal
        guard case .auditFailed(let failures) = refusal else {
            Issue.record("\(String(describing: refusal))")
            return
        }
        #expect(failures.map(\.resultAudit) == Self.found)
        #expect(desk.names == ["book.xlsx"])
    }

    @Test func theAuditReadsTheFileThatIsSaved() async throws {
        let desk = try Desk()
        let seen = Mutex<[Int64]>([])
        let audit = FixedAudit(answer: []) { result in
            let size = (result.package as? ZipPackage)?.file.size ?? -1
            // the finished file, not yet under its name
            seen.withLock { $0.append(result.policy.writeBlockers.isEmpty ? size : -2) }
        }
        let report = try await write(desk, origin: nil, audit: audit).get()
        #expect(seen.withLock { $0 } == [report.resultSize])
    }

    @Test func aResultThatFailedL1IsNotAudited() async throws {
        let desk = try Desk()
        let called = Mutex(false)
        var hooks = Executor.Hooks()
        hooks.written = { url in
            do { try Data("junk".utf8).write(to: url) } catch { Issue.record(error) }
        }
        let audit = FixedAudit(answer: []) { _ in called.withLock { $0 = true } }
        let refusal = try await write(desk, origin: nil, audit: audit, hooks: hooks).refusal
        guard case .validationFailed = refusal else {
            Issue.record("\(String(describing: refusal))")
            return
        }
        #expect(!called.withLock { $0 })
        #expect(desk.names == ["book.xlsx"])
    }

    @Test func anAuditThatWasCancelledIsNotAnApproval() async throws {
        let desk = try Desk()
        let audit = FixedAudit(answer: []) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let refusal = try await write(desk, origin: nil, audit: audit).refusal
        #expect(refusal == .cancelled)
        #expect(desk.names == ["book.xlsx"])
    }

    @Test func theSessionPassesBothOn() async throws {
        let desk = try Desk()
        let source = await preflight(desk.corrected, limits: ReadLimits(), log: SilentLog())
        func save(to target: URL, _ answer: [AuditFailure]) async throws -> ExecutionError? {
            let session = OptimizationSession(
                preflight: source, optimizers: [], sourceURL: desk.corrected, origin: try desk.sourceOrigin(),
                audit: FixedAudit(answer: answer))
            do throws(ExecutionError) {
                _ = try await session.execute(
                    [], granted: [], to: .sibling(target, overwrite: true), progress: NoExecutionProgress())
                return nil
            } catch {
                return error
            }
        }
        #expect(try await save(to: desk.origin, []) == .targetIsSource)
        #expect(
            try await save(to: desk.target, Self.found) == .auditFailed(Self.found.map(RewriteAuditFailure.init)))
        #expect(desk.names == ["book.xlsx"])
        #expect(try await save(to: desk.target, []) == nil)
        #expect(desk.names == ["book (fixed).xlsx", "book.xlsx"])
        // an empty selection: the corrected file as it is
        #expect(try sha256(desk.target) == sha256(desk.corrected))
    }
}
