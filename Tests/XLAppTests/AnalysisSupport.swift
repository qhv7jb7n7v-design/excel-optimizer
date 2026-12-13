import Foundation
import Synchronization
import XLCore
import XLReport

@testable import XLApp

enum AnalysisFixtures {
    static func url(_ path: String) -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()  // XLAppTests
            .deletingLastPathComponent()  // Tests
            .appending(path: "Fixtures")
            .appending(path: path)
    }
}

/// A result without reading anything: the name tells which run it came from.
func stubResult(_ name: String) -> AnalysisResult {
    AnalysisResult(
        snapshot: WorkbookSnapshot(
            format: FormatInfo(verdict: .corrupted),
            policy: FormatPolicy(verdict: .corrupted, canAnalyze: false, writeScope: .none),
            preflightFindings: [], modules: []),
        file: FileFacts(name: SensitiveText(value: name, sensitivity: .userName), size: 1, sha256: nil))
}

/// A door that a stub waits at. It does not look at cancellation, as a slow module may not.
actor Latch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

struct StubService: AnalysisService {
    typealias Body = @Sendable (URL, @Sendable (AnalysisEvent) -> Void) async throws -> AnalysisResult

    var modules: [ModuleID] = [ModuleID(rawValue: "M-1"), ModuleID(rawValue: "M-2")]
    let body: Body

    func run(
        _ file: URL, progress: @escaping @Sendable (AnalysisEvent) -> Void
    ) async throws -> AnalysisResult {
        try await body(file, progress)
    }
}

/// What the stubs and the access closure saw.
final class Recorder: Sendable {
    private let entries = Mutex<[String]>([])

    func add(_ entry: String) { entries.withLock { $0.append(entry) } }
    var all: [String] { entries.withLock { $0 } }

    var access: AnalysisSession.Access {
        { file in
            self.add("start \(file.lastPathComponent)")
            return { self.add("stop \(file.lastPathComponent)") }
        }
    }
}

extension AnalysisSession {
    var progress: AnalysisProgress? {
        if case .analyzing(let progress) = state { progress } else { nil }
    }

    var result: AnalysisResult? {
        if case .report(let result) = state { result } else { nil }
    }

    var notice: IntakeNotice? {
        if case .notice(let notice) = state { notice } else { nil }
    }

    var isEmpty: Bool {
        if case .empty = state { true } else { false }
    }
}

/// Lets the main actor run until the condition holds, for at most five seconds.
@MainActor
func until(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<5_000 {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}
