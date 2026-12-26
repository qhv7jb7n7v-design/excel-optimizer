import Crypto
import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// The first write of a repair (design 7.1 §2, T15): from the fixes of REPAIR-001 to the corrected file, on the fixtures
// of the card. L2 is a stand-in here; the diagnosis is the real one.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct StandInCheck: ContentChecking {
    var failures: [ContentL2Failure] = []
    var called: @Sendable (ReadOnlyFile, [ContentFix]) -> Void = { _, _ in }

    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report {
        called(result, fixes)
        return ContentL2Report(checkedParts: 0, differences: 0, failures: failures)
    }
}

/// A-09 over the result: what the fixes promise.
private struct Diagnosis: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] {
        guard let package = result.package, let context = result.context,
            let output = try? await OpeningAnalyzer().analyze(package, context: context), !output.report.isPartial
        else { return [.unreadable(nil)] }
        return output.report.entries.map {
            .causeRemains(FindingCode(rawValue: "A-09.\($0.rule.rawValue)"), count: $0.count)
        }
    }
}

private struct FixedAudit: ResultAudit {
    let answer: [AuditFailure]
    func audit(_ result: PreflightResult) async -> [AuditFailure] { answer }
}

/// Cancels the running task when a phase begins.
private struct Canceller: ExecutionProgress {
    let phase: ExecutionPhase
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if phase == self.phase, done == 0 { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

/// The workbook of a person, and an empty folder for the corrected one.
private final class Desk {
    let folder: URL
    let source: URL
    let made: URL

    init(_ book: String) throws {
        let manager = FileManager.default
        folder = manager.temporaryDirectory.appending(path: "xlopt-content-\(UUID().uuidString)")
        made = folder.appending(path: "made")
        try manager.createDirectory(at: made, withIntermediateDirectories: true)
        let original = Fixtures.url("REPAIR-001/\(book)")
        source = folder.appending(path: "book").appendingPathExtension(original.pathExtension)
        try manager.copyItem(at: original, to: source)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var target: URL { made.appending(path: "corrected").appendingPathExtension(source.pathExtension) }

    /// Names in the folder of the corrected file, a leftover temporary file among them.
    var names: [String] { (try? FileManager.default.contentsOfDirectory(atPath: made.path)) ?? ["no folder"] }

    func open() async -> PreflightResult { await preflight(source, limits: ReadLimits(), log: SilentLog()) }

    func proposal(_ opened: PreflightResult) async throws -> ContentProposal {
        try await RepairFixer().propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
    }

    /// The error of a write, nil after a corrected file was made.
    func write(
        _ change: (inout Setup) -> Void = { _ in }
    ) async throws -> (file: CorrectedFile?, error: ContentError?) {
        let opened = await open()
        var setup = Setup(proposal: try await proposal(opened), target: target)
        change(&setup)
        do throws(ContentError) {
            let request = ContentWriteRequest(
                plan: try ContentPlanner(opened).plan(setup.proposal, mode: .repair), proposal: setup.proposal,
                mode: .repair, accepted: setup.accepted, granted: [], source: source, file: setup.target,
                audit: setup.audit)
            guard let check = setup.check else {
                let writer = ContentExecution()
                return (try await writer.write(request, source: opened, progress: setup.progress), nil)
            }
            return (
                try await Executor.applyContent(
                    request, source: opened, check: check, progress: setup.progress, hooks: setup.hooks), nil
            )
        } catch {
            return (nil, error)
        }
    }
}

private struct Setup {
    var proposal: ContentProposal
    var target: URL
    var accepted = Set(ConsentKind.allCases)
    /// nil: as the app makes it.
    var check: StandInCheck? = StandInCheck()
    var audit: any ResultAudit = Diagnosis()
    var progress: any ExecutionProgress = NoExecutionProgress()
    var hooks = Executor.Hooks()
}

/// The books that the module corrects completely.
private func corrected() throws -> [(name: String, row: JSONValue)] {
    try expectations("REPAIR-001").filter { $0.key.hasPrefix("pos_") && $0.value["copy"]?.bool == true }
        .sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
}

/// A book with several edited parts.
private let sample = "pos_two_causes.xlsx"

@Suite struct ContentExecutionTests {
    @Test func theCorrectedFilesDifferInThePartsOfTheReferenceAndHaveNoCauseLeft() async throws {
        var written = 0
        for (name, row) in try corrected() {
            let desk = try Desk(name)
            let opened = await desk.open()
            // a cause the module does not correct yet
            guard try await desk.proposal(opened).canStart else { continue }
            let before = try sha256(desk.source)
            let (made, error) = try await desk.write()
            guard let file = made else {
                Issue.record("\(name): \(String(describing: error))")
                continue
            }
            written += 1
            #expect(desk.names == [desk.target.lastPathComponent], "\(name)")
            #expect(try sha256(desk.source) == before, "\(name)")
            #expect(file.origin.sha256 == before, "\(name)")
            #expect(file.sha256 == (try sha256(desk.target)), "\(name)")
            #expect(file.size == (try Data(contentsOf: desk.target).count).asInt64, "\(name)")
            #expect(file.l1.passed, "\(name)")

            let result = await preflight(desk.target, limits: ReadLimits(), log: SilentLog())
            #expect(result.policy.writeBlockers.isEmpty, "\(name)")
            let (old, new) = (try contents(opened), try contents(result))
            let changed = Set(new.keys.filter { new[$0] != old[$0] })
            #expect(changed == Set(try #require(row["changed"]?.object).keys.map { "/" + $0 }), "\(name)")
            #expect(Set(old.keys).subtracting(new.keys).count == row["removed"]?.array?.count, "\(name)")
        }
        #expect(written >= 20)
    }

    @Test func theCorrectedFileIsClosedToOthers() async throws {
        let desk = try Desk(sample)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: desk.source.path)
        let made = try await desk.write()
        #expect(made.error == nil)
        let mode = try FileManager.default.attributesOfItem(atPath: desk.target.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func itIsASoundSourceForTheSecondWrite() async throws {
        let desk = try Desk(sample)
        let made = try await desk.write()
        let corrected = try #require(made.file)
        let second = await preflight(desk.target, limits: ReadLimits(), log: SilentLog())
        let session = OptimizationSession(
            preflight: second, optimizers: ModuleCatalog.optimizers02, sourceURL: desk.target, origin: corrected.origin,
            audit: Diagnosis())
        let saved = desk.folder.appending(path: "book (fixed).xlsx")
        let selection = await session.proposals().defaultSelection
        let copy = try await session.execute(
            selection, granted: [], to: .sibling(saved, overwrite: false), progress: NoExecutionProgress())
        #expect(copy.sourceSHA256 == corrected.sha256)
        await #expect(throws: ExecutionError.targetIsSource) {
            try await session.execute(
                selection, granted: [], to: .sibling(desk.source, overwrite: true), progress: NoExecutionProgress())
        }
    }

    // MARK: Refusals: each leaves no file

    @Test func everyCheckboxIsNeeded() async throws {
        let desk = try Desk(sample)
        let wanted = try await desk.proposal(await desk.open()).consents().map(\.kind)
        let made = try await desk.write { $0.accepted = [] }
        #expect(made.error == .consentMissing(wanted))
        #expect(desk.names.isEmpty)
    }

    @Test func aFixThatDoesNotFitTheSourceIsNamed() async throws {
        let desk = try Desk(sample)
        let opened = await desk.open()
        let good = try #require(try await desk.proposal(opened).fixes.first)
        let workbook = try #require(opened.format.mainPart)
        let bad = ContentFix(
            id: good.id, place: .workbook, loss: good.loss,
            edits: [
                ContentEdit(
                    part: workbook, site: .node([NodeStep("workbook", 0), NodeStep("nothing", 0)]), operation: .remove)
            ])
        let made = try await desk.write { $0.proposal = ContentProposal(fixes: [bad]) }
        #expect(made.error == .invalidFix(good.id, .sourceDiffers))
        #expect(desk.names.isEmpty)
    }

    @Test func whatL2FindsReachesTheCaller() async throws {
        let desk = try Desk(sample)
        let failure = ContentL2Failure(reason: .undeclared, part: PartName(rawValue: "/xl/workbook.xml"))
        let seen = Mutex<[Int]>([])
        let made = try await desk.write {
            $0.check = StandInCheck(failures: [failure]) { _, fixes in seen.withLock { $0.append(fixes.count) } }
        }
        #expect(
            made.error == .contentCheckFailed(ContentL2Report(checkedParts: 0, differences: 0, failures: [failure])))
        #expect(seen.withLock { $0 } == [try await desk.proposal(await desk.open()).fixes.count])
        #expect(desk.names.isEmpty)
    }

    /// A refusal of both is told as the one of L2; the diagnosis alone refuses too, and an unfinished one.
    @Test func eitherCheckRefuses() async throws {
        let desk = try Desk(sample)
        let failure = ContentL2Failure(reason: .undeclared)
        let both = try await desk.write {
            $0.check = StandInCheck(failures: [failure])
            $0.audit = FixedAudit(answer: [.unreadable(nil)])
        }
        #expect(
            both.error == .contentCheckFailed(ContentL2Report(checkedParts: 0, differences: 0, failures: [failure])))
        let unfinished = try await desk.write { $0.audit = FixedAudit(answer: [.unreadable(nil)]) }
        #expect(unfinished.error == .auditFailed([.unreadable(nil)]))
        #expect(desk.names.isEmpty)
    }

    /// The writer everybody uses: L2 of content with the list of the module, on every book it corrects.
    @Test func theRealL2AgreesWithEveryCorrectedBook() async throws {
        var written = 0
        for (name, _) in try corrected() {
            let desk = try Desk(name)
            guard try await desk.proposal(await desk.open()).canStart else { continue }
            let (made, error) = try await desk.write { $0.check = nil }
            #expect(error == nil && made?.l2.passed == true, "\(name)")
            #expect((made?.l2.checkedParts ?? 0) > 0 && (made?.l2.differences ?? 0) > 0, "\(name)")
            written += 1
        }
        #expect(written > 30)
    }

    @Test func aCauseThatRemainsMeansNoFile() async throws {
        let desk = try Desk(sample)
        let found: [AuditFailure] = [.causeRemains(FindingCode(rawValue: "A-09.emptyList"), count: 2)]
        let made = try await desk.write { $0.audit = FixedAudit(answer: found) }
        #expect(made.error == .auditFailed(found))
        #expect(desk.names.isEmpty)
    }

    /// The module forgot one of two causes: the diagnosis, not the list, has the last word.
    @Test func aForgottenCauseIsFoundInTheResult() async throws {
        let desk = try Desk(sample)
        let made = try await desk.write { setup in
            let kept = setup.proposal.fixes.first?.kind
            setup.proposal = ContentProposal(fixes: setup.proposal.fixes.filter { $0.kind == kept })
        }
        guard case .auditFailed(let failures) = made.error else {
            Issue.record("\(String(describing: made.error))")
            return
        }
        #expect(!failures.isEmpty)
        #expect(desk.names.isEmpty)
    }

    @Test func aSourceChangedDuringTheWriteIsRefused() async throws {
        let desk = try Desk(sample)
        let made = try await desk.write {
            $0.hooks.beforeCommit = {
                do {
                    let data = try Data(contentsOf: desk.source)
                    try FileManager.default.removeItem(at: desk.source)
                    try data.write(to: desk.source)
                } catch { Issue.record(error) }
            }
        }
        #expect(made.error == .execution(.sourceChanged))
        #expect(desk.names.isEmpty)
    }

    @Test func noSpaceIsSaidBeforeTheWrite() async throws {
        let desk = try Desk(sample)
        let made = try await desk.write { $0.hooks.availableSpace = { _ in 10 } }
        let size = try Data(contentsOf: desk.source).count.asInt64
        #expect(made.error == .execution(.diskFull(needed: size + size / 4 + (16 << 20), available: 10)))
        #expect(desk.names.isEmpty)
    }

    @Test func neitherTheSourceNorAnExistingFileIsWrittenOver() async throws {
        let desk = try Desk(sample)
        #expect(try await desk.write { $0.target = desk.source }.error == .execution(.targetIsSource))
        #expect(try await desk.write().error == nil)
        #expect(try await desk.write().error == .execution(.targetExists))
        #expect(desk.names == [desk.target.lastPathComponent])
    }

    @Test(arguments: [ExecutionPhase.verifyingSource, .writing, .validating])
    func cancellingLeavesNoFile(_ phase: ExecutionPhase) async throws {
        let desk = try Desk(sample)
        let made = try await desk.write { $0.progress = Canceller(phase: phase) }
        #expect(made.error == .cancelled)
        #expect(desk.names.isEmpty)
    }

    private func contents(_ result: PreflightResult) throws -> [String: [UInt8]] {
        let package = try #require(result.package)
        var bytes: [String: [UInt8]] = [:]
        for part in try #require(result.context).index.entries.compactMap(\.part) {
            let stream = try package.stream(part)
            var content: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                content += buffer[..<count]
            }
            bytes[part.rawValue] = content
        }
        return bytes
    }
}

extension Int {
    fileprivate var asInt64: Int64 { Int64(self) }
}
