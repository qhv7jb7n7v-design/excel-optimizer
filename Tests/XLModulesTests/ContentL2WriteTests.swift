import Foundation
import Synchronization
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

/// The whole way of the first write with the real module, the real writer and the real check: two answers to the same
/// questions by code that has nothing in common.
@Suite struct ContentL2WriteTests {
    /// nil: there is nothing to correct in the book, or something stays.
    private func write(_ source: URL) async throws -> (report: ContentL2Report, seconds: Double)? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = await preflight(source, limits: ReadLimits(), log: SilentLog())
        guard let package = opened.package, let context = opened.context else { return nil }
        do {
            let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
            let request = ContentWriteRequest(
                plan: try ContentPlanner(opened).plan(proposal, mode: .repair), proposal: proposal, mode: .repair,
                accepted: Set(ConsentKind.allCases), granted: Set(WriteConfirmation.allCases), source: source,
                file: folder.appending(path: "copy").appendingPathExtension(source.pathExtension), audit: NoAudit())
            let timer = Timer()
            let file = try await Executor.applyContent(
                request, source: opened, check: timer, progress: NoExecutionProgress(), hooks: Executor.Hooks())
            return (file.l2, timer.seconds.withLock { $0 })
        } catch ContentError.nothingToFix {
            return nil
        } catch ContentError.notRepairable {
            return nil
        } catch ContentError.contentCheckFailed(let report) {
            return (report, 0)
        }
    }

    private final class Timer: ContentChecking {
        let seconds = Mutex(0.0)

        func check(
            result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
        ) async throws(L2Error) -> ContentL2Report {
            let start = ContinuousClock.now
            let report = try await ContentComparison().check(result: result, source: source, mode: mode, fixes: fixes)
            let time = (ContinuousClock.now - start) / Duration.seconds(1)
            seconds.withLock { $0 = time }
            return report
        }
    }

    @Test func whatTheModuleAsksForIsWhatTheCheckFinds() async throws {
        let books = try expectations("REPAIR-001").filter { name, row in
            row["copy"]?.bool == true && name.hasPrefix("pos_")
        }
        #expect(books.count > 50)
        for name in books.keys.sorted() {
            let result = try await write(Fixtures.url("REPAIR-001/\(name)"))
            let report = try #require(result?.report, "\(name)")
            #expect(report.passed && report.differences > 0, "\(name): \(report.failures)")
        }
    }

    /// The same over folders of real books: `XLOPT_REPAIR_BOOKS=folder:folder`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_REPAIR_BOOKS"] != nil))
    func realBooks() async throws {
        let folders = (ProcessInfo.processInfo.environment["XLOPT_REPAIR_BOOKS"] ?? "").split(separator: ":")
        var (checked, left) = (0, 0)
        for folder in folders {
            let files = FileManager.default.enumerator(
                at: URL(filePath: String(folder)), includingPropertiesForKeys: nil)
            for case let file as URL in files?.allObjects ?? [] where file.pathExtension.hasPrefix("xls") {
                do {
                    guard let (report, seconds) = try await write(file) else {
                        left += 1
                        continue
                    }
                    checked += 1
                    print("CHECKED", report.differences, seconds.formatted(), report.passed)
                    #expect(report.passed, "\(file.lastPathComponent): \(report.failures.prefix(5))")
                } catch {
                    print("STOPPED", file.lastPathComponent, error)
                }
            }
        }
        print("REAL BOOKS checked \(checked), left \(left)")
    }
}
