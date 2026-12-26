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

    /// Relationships we read otherwise than the module: the place is not where the list has it. There is no copy, and
    /// the file is to blame.
    @Test(arguments: [
        (
            "A-09/pos_pivot_dates_number.xlsx", "xl/worksheets/_rels/sheet2.xml.rels",
            "\"http://schemas.openxmlformats.org/package/2006/relationships\"", "\"0\""
        ),
        (
            "REPAIR-001/pos_long_text_space.xlsx", "xl/_rels/workbook.xml.rels",
            "openxmlformats.org/officeDocument/2006/relationships/worksheet\"",
            "openxMlformats.org/officeDocument/2006/relationships/worksheet\""
        ),
    ])
    func damagedRelationships(name: String, links: String, old: String, new: String) async throws {
        let opened = await preflight(Fixtures.url(name), limits: ReadLimits(), log: SilentLog())
        let package = try #require(opened.package)
        let parts = try #require(opened.context).index.parts.map { part in
            let bytes = try package.stream(part).readAll(maxBytes: 1 << 24)
            guard part.rawValue == "/" + links else {
                return PackagePart(String(part.rawValue.dropFirst()), bytes: bytes)
            }
            let text = String(decoding: bytes, as: UTF8.self)
            try #require(text.contains(old))
            return PackagePart(links, text.replacing(old, with: new))
        }
        let book = FileManager.default.temporaryDirectory.appending(path: "xlopt-l2-\(UUID().uuidString).xlsx")
        defer { try? FileManager.default.removeItem(at: book) }
        try Data(zip(parts)).write(to: book)
        let failures = try #require(try await write(book)).report.failures
        #expect(!failures.isEmpty)
        #expect(
            failures.allSatisfy { $0.reason == .unreadable && $0.part == PartName(zipEntryName: links) }, "\(failures)")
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
