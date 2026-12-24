import Crypto
import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// Execution (design 2.2, section 4; T8): gates, target ≠ source, space, temporary file, L1, commit, cancellation.
// Every refusal leaves no target and no temporary file, and the source keeps its SHA-256 (НФТ-1, НФТ-2).

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// A folder of its own per test: the target, the temporary file and copies of sources live there.
private final class Workspace {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-executor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func url(_ name: String) -> URL { folder.appending(path: name) }

    /// A copy of a fixture, so that tests may link, replace and change it.
    func copy(_ fixture: String, as name: String = "source.xlsx") throws -> URL {
        let url = url(name)
        try FileManager.default.copyItem(at: Fixtures.url(fixture), to: url)
        return url
    }

    /// Names in the folder, sorted: a leftover temporary file shows up here.
    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func open(_ url: URL) async -> PreflightResult {
    await preflight(url, limits: ReadLimits(), log: SilentLog())
}

/// PKG-001 in its plainest form: every deflated part, replaced only if smaller.
private func recompression(_ result: PreflightResult) throws -> OptimizationOpportunity {
    let index = try #require(result.context?.index)
    let changes = index.entries.compactMap { entry -> PartChange? in
        guard let part = entry.part, entry.method == .deflated else { return nil }
        return PartChange(part: part, action: .recompressIfSmaller)
    }
    return OptimizationOpportunity(id: OpportunityID(rawValue: "PKG-001"), risk: .low, changeSet: ChangeSet(changes))
}

private func plan(_ result: PreflightResult, _ opportunities: [OptimizationOpportunity]) throws -> ExecutionPlan {
    try Planner(policy: result.policy, opportunities: opportunities).plan(selection: Set(opportunities.map(\.id)))
}

private func run(
    _ source: URL, _ result: PreflightResult, plan: ExecutionPlan, to destination: OutputDestination,
    granted: Set<WriteConfirmation> = Set(WriteConfirmation.allCases),
    progress: some ExecutionProgress =
        NoExecutionProgress(), hooks: Executor.Hooks = Executor.Hooks()
) async throws(ExecutionError) -> ExecutionReport {
    let request = ExecutionRequest(plan: plan, granted: granted, destination: destination, source: source)
    return try await Executor.execute(request, source: result, integrity: nil, progress: progress, hooks: hooks)
}

/// Runs and returns the error, or nil if the run succeeded.
private func failure(
    _ source: URL, _ result: PreflightResult, plan: ExecutionPlan, to destination: OutputDestination,
    granted: Set<WriteConfirmation> = Set(WriteConfirmation.allCases),
    progress: some ExecutionProgress =
        NoExecutionProgress(), hooks: Executor.Hooks = Executor.Hooks()
) async -> ExecutionError? {
    do throws(ExecutionError) {
        _ = try await run(
            source, result, plan: plan, to: destination, granted: granted, progress: progress, hooks: hooks)
        return nil
    } catch {
        return error
    }
}

/// Records phases; cancels the running task when `cancelAt` begins.
private final class Recorder: ExecutionProgress {
    let cancelAt: ExecutionPhase?
    let events = Mutex<[(ExecutionPhase, Int64, Int64)]>([])
    let temporary = Mutex<[URL?]>([])

    init(cancelAt: ExecutionPhase? = nil) {
        self.cancelAt = cancelAt
    }

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        events.withLock { $0.append((phase, done, total)) }
        if phase == cancelAt, done == 0 { withUnsafeCurrentTask { $0?.cancel() } }
    }

    func temporaryFile(_ url: URL?) {
        temporary.withLock { $0.append(url) }
    }

    var phases: [ExecutionPhase] {
        events.withLock { list in
            list.map(\.0).reduce(into: []) { result, phase in if result.last != phase { result.append(phase) } }
        }
    }
}

/// The output file until `limit` bytes, then a full disk.
private final class FullDisk: PositionalByteSink {
    let file: OutputFile
    let limit: Int64

    init(_ file: OutputFile, limit: Int64) {
        self.file = file
        self.limit = limit
    }

    var bytesWritten: Int64 { file.bytesWritten }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        if file.bytesWritten + Int64(bytes.count) > limit { throw OutputFileError.io(errno: ENOSPC) }
        try file.write(bytes)
    }

    func overwrite(_ bytes: [UInt8], at offset: Int64) throws { try file.overwrite(bytes, at: offset) }
    func truncate(to length: Int64) throws { try file.truncate(to: length) }
}

private let weak = "PKG-001/pos_weak_deflate.xlsx"

@Suite struct ExecutorTests {
    // MARK: The happy path

    @Test func writesASmallerCopyThatPassesL1() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let before = try sha256(source)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let target = space.url("out.xlsx")
        let recorder = Recorder()

        let report = try await run(
            source, result, plan: plan, to: .sibling(target, overwrite: false), progress: recorder)

        #expect(report.l1.passed)
        #expect(report.resultSize < report.sourceSize)
        #expect(report.resultSize == Int64(try Data(contentsOf: target).count))
        #expect(report.sourceSHA256 == before)
        #expect(report.parts.contains { $0.kind == .recompressed })
        #expect(report.selected == [OpportunityID(rawValue: "PKG-001")])
        #expect(try sha256(source) == before)
        #expect(space.names == ["out.xlsx"])
        #expect(recorder.phases == [.verifyingSource, .writing, .validating, .committing])
        let writing = recorder.events.withLock { $0.filter { $0.0 == .writing } }
        #expect(writing.last.map { $0.1 == $0.2 } == true)
        #expect(writing.allSatisfy { $0.1 <= $0.2 })
        // the temporary file was announced and then withdrawn
        let temporary = recorder.temporary.withLock { $0 }
        #expect(temporary.count == 2 && temporary.last == .some(nil))
        #expect(temporary.first??.lastPathComponent.hasPrefix(".out.xlsx.xlopt-") == true)

        // the result opens as a workbook with nothing to block a second write
        let reopened = await open(target)
        #expect(reopened.policy.writeBlockers == [])
        #expect(reopened.format.kind == result.format.kind)
    }

    @Test func theCopyIsAsClosedAsTheSource() async throws {
        let space = try Workspace()
        let source = try space.copy(weak)
        #expect(chmod(source.path, 0o600) == 0)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        // no wider while it is written either
        var hooks = Executor.Hooks()
        hooks.written = { url in
            #expect((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int == 0o600)
        }
        for (name, destination) in [
            ("cli.xlsx", OutputDestination.sibling(space.url("cli.xlsx"), overwrite: false)),
            ("app.xlsx", .replacementDirectory(space.url("app.xlsx"))),
        ] {
            let report = try await run(source, result, plan: plan, to: destination, hooks: hooks)
            #expect(report.protectionLosses == [])
            let attributes = try FileManager.default.attributesOfItem(atPath: space.url(name).path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func twoRunsGiveTheSameBytes() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        _ = try await run(source, result, plan: plan, to: .sibling(space.url("a.xlsx"), overwrite: false))
        _ = try await run(source, result, plan: plan, to: .sibling(space.url("b.xlsx"), overwrite: false))
        #expect(try sha256(space.url("a.xlsx")) == sha256(space.url("b.xlsx")))
    }

    @Test func theAppDestinationWritesThroughTheReplacementFolder() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let target = space.url("chosen.xlsx")

        let first = try await run(source, result, plan: plan, to: .replacementDirectory(target))
        #expect(first.l1.passed)
        // the save panel asked already: an existing file is replaced
        try Data("old".utf8).write(to: target)
        _ = try await run(source, result, plan: plan, to: .replacementDirectory(target))
        #expect(try Data(contentsOf: target).count == Int(first.resultSize))
        #expect(space.names == ["chosen.xlsx"])
    }

    @Test func aLongTargetNameStillWritesInBothDestinations() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        // 225 characters: legal on APFS (255), but the 48 characters of the suffix of the temporary name would
        // not fit (M-11); the limit counts characters, not bytes, so the name is Latin
        let long = String(repeating: "a", count: 220) + ".xlsx"
        #expect(long.count == 225)

        let app = space.url(long)
        _ = try await run(source, result, plan: plan, to: .replacementDirectory(app))
        let cli = space.url(String(long.dropFirst(10)))
        _ = try await run(source, result, plan: plan, to: .sibling(cli, overwrite: false))
        #expect(FileManager.default.fileExists(atPath: app.path))
        #expect(FileManager.default.fileExists(atPath: cli.path))
        #expect(space.names.count == 2)  // no temporary file is left
    }

    @Test func theTemporaryNameBaseIsCutBetweenCharacters() {
        #expect(TemporaryFile.shortened("a.xlsx") == "a.xlsx")
        let cut = TemporaryFile.shortened(String(repeating: "я", count: 120))
        #expect(cut.utf8.count <= 100 && cut == String(repeating: "я", count: 50))
    }

    @Test func anExistingTargetIsReplacedOnlyWithOverwrite() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let target = space.url("out.xlsx")
        try Data("keep me".utf8).write(to: target)

        let refused = await failure(source, result, plan: plan, to: .sibling(target, overwrite: false))
        #expect(refused == .targetExists)
        #expect(try Data(contentsOf: target) == Data("keep me".utf8))
        #expect(space.names == ["out.xlsx"])

        let report = try await run(source, result, plan: plan, to: .sibling(target, overwrite: true))
        #expect(try Data(contentsOf: target).count == Int(report.resultSize))
        #expect(space.names == ["out.xlsx"])
    }

    // MARK: Target ≠ source

    @Test func theSourceItselfIsNeverTheTarget() async throws {
        let space = try Workspace()
        let source = try space.copy(weak)
        let before = try sha256(source)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])

        let hard = space.url("hard.xlsx")
        try FileManager.default.linkItem(at: source, to: hard)
        let symbolic = space.url("symbolic.xlsx")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: source)
        let spelled = space.folder.appending(path: "sub/../source.xlsx")

        for target in [source, spelled, hard, symbolic] {
            for overwrite in [false, true] {
                let error = await failure(source, result, plan: plan, to: .sibling(target, overwrite: overwrite))
                #expect(error == .targetIsSource, "\(target.lastPathComponent), overwrite \(overwrite)")
            }
            #expect(await failure(source, result, plan: plan, to: .replacementDirectory(target)) == .targetIsSource)
        }
        #expect(try sha256(source) == before)
        #expect(space.names == ["hard.xlsx", "source.xlsx", "symbolic.xlsx"])
    }

    @Test func onlyARegularFileIsReplaced() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let folder = space.url("folder.xlsx")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let dangling = space.url("dangling.xlsx")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: space.url("none").path)

        #expect(
            await failure(source, result, plan: plan, to: .sibling(folder, overwrite: true)) == .targetNotRegularFile)
        #expect(await failure(source, result, plan: plan, to: .sibling(dangling, overwrite: false)) == .targetExists)
        #expect(
            await failure(source, result, plan: plan, to: .sibling(dangling, overwrite: true)) == .targetNotRegularFile)
        #expect(space.names == ["dangling.xlsx", "folder.xlsx"])
    }

    @Test func aSourceReplacedBeforeTheCommitIsNotWrittenOver() async throws {
        let space = try Workspace()
        let source = try space.copy(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let other = try space.copy(weak, as: "other.xlsx")
        var hooks = Executor.Hooks()
        // another program saves the workbook while we validate: the path now leads to another file
        hooks.beforeCommit = { try? FileCommit.replace(source, with: other) }

        let error = await failure(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false), hooks: hooks)
        #expect(error == .sourceChanged)
        #expect(space.names == ["source.xlsx"])
    }

    // MARK: Gates

    @Test func confirmationsAreCheckedAgain() async throws {
        let space = try Workspace()
        let source = Fixtures.url("PKG-001/pos_signed.xlsx")
        let result = await open(source)
        #expect(result.policy.writeConfirmations == [.signedPackage])
        let plan = try plan(result, [try recompression(result)])
        let error = await failure(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false), granted: [])
        #expect(error == .confirmationMissing([.signedPackage]))
        #expect(space.names == [])
    }

    @Test func damageFoundBySourceIntegrityBlocksTheWrite() async throws {
        let space = try Workspace()
        let source = Fixtures.url("PKG-001/neg_crc_mismatch.xlsx")
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let error = await failure(source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false))
        #expect(error == .blocked([.crcMismatchInSource]))
        #expect(space.names == [])
    }

    @Test func aScopeWiderThanThePolicyIsRefused() async throws {
        let space = try Workspace()
        let source = Fixtures.url("PKG-001/pos_xlsb.xlsb")
        let result = await open(source)
        #expect(result.policy.writeScope == .packageOnly)
        let sheet = PartName(rawValue: "/xl/worksheets/sheet1.bin")
        let edit = XMLEdit(selector: .pageSetup(relationshipIds: ["rId1"]), removal: .element, expectedMatches: 1)
        let id = OpportunityID(rawValue: "META-001.printerSettings")
        let plan = ExecutionPlan(
            selected: [id],
            changes: [
                PlannedChange(
                    part: sheet, action: .edit([edit]),
                    contributions: [Contribution(opportunity: id, action: .edit([edit]))])
            ],
            scope: .full, requiredConfirmations: [])
        let error = await failure(source, result, plan: plan, to: .sibling(space.url("out.xlsb"), overwrite: false))
        #expect(error == .plan(.scopeNotAllowed(id, needed: .full, allowed: .packageOnly)))
        #expect(space.names == [])
    }

    @Test func aPlanOfAnotherFileIsRefused() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let missing = PartName(rawValue: "/xl/nothing.xml")
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: "TEST"), risk: .low,
            changeSet: ChangeSet([PartChange(part: missing, action: .delete)]))
        let plan = try plan(result, [opportunity])
        let error = await failure(source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false))
        #expect(error == .partNotInSource(missing))
        #expect(space.names == [])
    }

    @Test func aSelectorThatDoesNotMatchStopsTheWrite() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let rels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
        let edit = XMLEdit(selector: .relationship(id: "rIdNotThere"), removal: .element, expectedMatches: 1)
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: "TEST"), risk: .low,
            changeSet: ChangeSet([PartChange(part: rels, action: .edit([edit]))]))
        let plan = try plan(result, [opportunity])
        let error = await failure(source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false))
        #expect(error == .plan(.spliceFailed(part: rels, .matchCount)))
        #expect(space.names == [])
    }

    // MARK: Space, L1, cancellation

    @Test func tooLittleSpaceIsRefusedBeforeWriting() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        var hooks = Executor.Hooks()
        hooks.availableSpace = { _ in 1000 }
        let error = await failure(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false), hooks: hooks)
        let size = Int64(try Data(contentsOf: source).count)
        #expect(error == .diskFull(needed: size + Executor.spareBytes, available: 1000))
        #expect(space.names == [])
    }

    @Test(arguments: [Int64(0), 100, 2000])
    func aDiskThatFillsUpWhileWritingLeavesNothing(limit: Int64) async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        var hooks = Executor.Hooks()
        hooks.sink = { FullDisk($0, limit: limit) }
        let error = await failure(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false), hooks: hooks)
        guard case .diskFull = error else {
            Issue.record("expected diskFull, got \(String(describing: error))")
            return
        }
        #expect(space.names == [])
    }

    @Test func aFailedL1LeavesNothing() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let failed = L1Report(
            failures: [L1Failure(.untouchedBytes, .bytesDiffer)], partsChecked: 0, duration: Fixed1(rounding: 0))
        var hooks = Executor.Hooks()
        hooks.l1 = { _ in failed }
        let target = space.url("out.xlsx")
        try Data("old".utf8).write(to: target)
        let error = await failure(source, result, plan: plan, to: .sibling(target, overwrite: true), hooks: hooks)
        #expect(error == .validationFailed(failed))
        #expect(try Data(contentsOf: target) == Data("old".utf8))
        #expect(space.names == ["out.xlsx"])
    }

    @Test func aFailedL2LeavesNothing() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let before = try sha256(source)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let failed = L2Report(
            sheetsChecked: 1,
            differences: [L2Difference(part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), check: .content, row: 1)])
        var hooks = Executor.Hooks()
        hooks.l2 = { report in
            #expect(report == nil)  // the plan has no sheet rule: L2 had nothing to say
            return failed
        }
        let target = space.url("out.xlsx")
        try Data("old".utf8).write(to: target)
        let error = await failure(source, result, plan: plan, to: .sibling(target, overwrite: true), hooks: hooks)
        #expect(error == .semanticsChanged(failed))
        #expect(try Data(contentsOf: target) == Data("old".utf8))
        #expect(space.names == ["out.xlsx"])
        #expect(try sha256(source) == before)
    }

    @Test(arguments: [ExecutionPhase.verifyingSource, .writing, .validating])
    func cancellingLeavesNoTargetAndNoTemporaryFile(phase: ExecutionPhase) async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let before = try sha256(source)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let recorder = Recorder(cancelAt: phase)
        let error = await failure(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false), progress: recorder)
        #expect(error == .cancelled)
        #expect(space.names == [])
        #expect(try sha256(source) == before)
        #expect(recorder.phases.last == phase)
    }

    /// One rename: once the commit has begun, the result is there whole.
    @Test func cancellingDuringTheCommitIsIgnored() async throws {
        let space = try Workspace()
        let source = Fixtures.url(weak)
        let result = await open(source)
        let plan = try plan(result, [try recompression(result)])
        let report = try await run(
            source, result, plan: plan, to: .sibling(space.url("out.xlsx"), overwrite: false),
            progress: Recorder(cancelAt: .committing))
        #expect(report.l1.passed)
        #expect(space.names == ["out.xlsx"])
    }

    // MARK: CRC of edited content

    @Test func theChecksumOfNewContentIsZlibs() {
        var generator = SystemRandomNumberGenerator()
        for count in [0, 1, 7, 8, 9, 63, 64, 1000, 65_537] {
            let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
            #expect(Int(PartChecksum.crc32(bytes)) == crc32(bytes), "\(count) bytes")
        }
    }
}

// MARK: - The same result as the reference of the techcards

/// `Tools/fixtures/pkg_reference.py` plans every operation of PKG-001, PKG-003 and META-001 on a fixture; the
/// Executor runs the same deletions, cuts and recompressions. The reference compresses with zlib-9 (Python has no
/// libdeflate), so its own result can differ in deflate streams and in which tiny parts get smaller. Checks: every
/// part zlib-9 makes smaller we replace too; given our replace decisions and a `deflate` that answers our
/// compressed bytes for the same content, the reference writes our result byte for byte; its L1 subset passes;
/// the source keeps its SHA-256.
@Suite struct ExecutorReferenceTests {
    static let repository = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent()

    static func python(_ arguments: [String], input: Data) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = arguments
        let stdout = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        do {
            try process.run()
            let handle = stdin.fileHandleForWriting
            Thread.detachNewThread {
                try? handle.write(contentsOf: input)
                try? handle.close()
            }
            let data = try stdout.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        } catch {
            return (-1, Data())
        }
    }

    static let available = python(["python3", "-I", "-c", "import zipfile"], input: Data()).status == 0

    static let script = """
        import json, sys
        sys.path.insert(0, sys.argv[1])
        import pkg_reference as R
        request = json.load(sys.stdin)
        out = {}
        if request["phase"] == 1:
            for path in request["paths"]:
                out[path] = R.plan(path)
        else:
            deflate = R.deflate
            for path, item in request["items"].items():
                ours = open(item["result"], "rb").read()
                z = R.read_zip(ours)
                table = {}
                for e in z["entries"]:
                    if not e.is_dir and e.method == 8:
                        table[R.inflate(ours, e)] = ours[e.data_off:e.data_off + e.csize]
                # unknown content: something never smaller, so the reference keeps the entry raw
                R.deflate = lambda data: table.get(data, bytes(2 * len(data) + 65536))
                reference = R.apply(path, item["plan"])
                R.deflate = deflate
                errors = R.verify(path, ours, item["plan"], item["result"] + ".verify")
                out[path] = {"equal": reference == ours, "size": len(reference), "errors": errors}
        json.dump(out, sys.stdout)
        """

    static func reference(_ request: [String: Any]) throws -> [String: Any] {
        let input = try JSONSerialization.data(withJSONObject: request)
        let tools = repository.appending(path: "Tools/fixtures").path
        let (status, output) = python(["python3", "-I", "-c", script, tools], input: input)
        try #require(status == 0)
        return try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
    }

    /// The reference plan as two opportunities: every deletion and cut, and PKG-001 on every deflated part.
    static func opportunities(_ plan: [String: Any], _ result: PreflightResult) throws -> [OptimizationOpportunity] {
        let operations = plan["operations"] as? [String: Any] ?? [:]
        var deleted: Set<String> = []
        var confirmations: Set<WriteConfirmation> = []
        for case let operation as [String: Any] in operations.values {
            deleted.formUnion(operation["delete"] as? [String] ?? [])
            let printer = operation["printerSettings"] as? [String: Any] ?? [:]
            deleted.formUnion(printer["delete"] as? [String] ?? [])
            for name in (operation["confirmations"] as? [String] ?? []) + (printer["confirmations"] as? [String] ?? [])
            {
                confirmations.insert(try #require(WriteConfirmation(rawValue: name)))
            }
        }
        let edits = plan["edits"] as? [String: Any] ?? [:]
        var changes = deleted.map { PartChange(part: PartName(zipEntryName: $0), action: .delete) }
        for (rels, ids) in edits["relationships"] as? [String: [String]] ?? [:] {
            let list = ids.map { XMLEdit(selector: .relationship(id: $0), removal: .element, expectedMatches: 1) }
            changes.append(PartChange(part: PartName(zipEntryName: rels), action: .edit(list)))
        }
        let overrides = edits["overrides"] as? [String] ?? []
        if !overrides.isEmpty {
            let list = overrides.map {
                XMLEdit(
                    selector: .contentTypeOverride(part: PartName(zipEntryName: $0)), removal: .element,
                    expectedMatches: 1)
            }
            changes.append(PartChange(part: .contentTypes, action: .edit(list)))
        }
        for (sheet, ids) in edits["pageSetup"] as? [String: [String]] ?? [:] {
            let edit = XMLEdit(
                selector: .pageSetup(relationshipIds: ids), removal: .attribute(XMLName(.officeRelationships, "id")),
                expectedMatches: ids.count)
            changes.append(PartChange(part: PartName(zipEntryName: sheet), action: .edit([edit])))
        }
        var opportunities: [OptimizationOpportunity] = []
        if !changes.isEmpty {
            opportunities.append(
                OptimizationOpportunity(
                    id: OpportunityID(rawValue: "REF"), risk: .low, confirmations: Array(confirmations),
                    changeSet: ChangeSet(changes)))
        }
        let deletedKeys = Set(deleted.map { PartName(zipEntryName: $0).asciiLowercased })
        let index = try #require(result.context?.index)
        let recompress = index.entries.compactMap { entry -> PartChange? in
            guard let part = entry.part, entry.method == .deflated, !deletedKeys.contains(part.asciiLowercased) else {
                return nil
            }
            return PartChange(part: part, action: .recompressIfSmaller)
        }
        if !recompress.isEmpty {
            opportunities.append(
                OptimizationOpportunity(
                    id: OpportunityID(rawValue: "PKG-001"), risk: .low, changeSet: ChangeSet(recompress)))
        }
        return opportunities
    }

    @Test(.enabled(if: ExecutorReferenceTests.available, "python3 is not available"))
    func sameResultAsTheReferenceOnPackagingFixtures() async throws {
        let space = try Workspace()
        let files = try ["PKG-001", "PKG-003", "META-001"].flatMap { try Fixtures.files($0) }
            .filter { ["xlsx", "xlsm", "xlsb"].contains($0.pathExtension) }
        let plans = try Self.reference(["phase": 1, "paths": files.map(\.path)])

        var items: [String: Any] = [:]
        var written = 0
        for file in files {
            let plan = try #require(plans[file.path] as? [String: Any])
            let result = await open(file)
            let blocked = !(plan["writeBlockers"] as? [String] ?? []).isEmpty
            // blocked by either (П-1 in Preflight, a CRC error only the full check sees): nothing to compare
            guard !blocked, result.policy.writeBlockers.isEmpty else { continue }
            let before = try sha256(file)
            let opportunities = try Self.opportunities(plan, result)
            let selection = try Planner(policy: result.policy, opportunities: opportunities)
                .plan(selection: Set(opportunities.map(\.id)))
            let target = space.url("\(file.deletingPathExtension().lastPathComponent).out.\(file.pathExtension)")
            let report: ExecutionReport
            do throws(ExecutionError) {
                report = try await run(file, result, plan: selection, to: .sibling(target, overwrite: false))
            } catch {
                Issue.record("\(file.lastPathComponent): \(error)")
                continue
            }
            #expect(report.l1.passed, "\(file.lastPathComponent)")
            #expect(try sha256(file) == before, "\(file.lastPathComponent): the source changed")

            // whatever zlib-9 gains, libdeflate-9 gains too; on tiny parts it gains where zlib-9 does not
            let operations = plan["operations"] as? [String: Any] ?? [:]
            var pkg001 = operations["PKG-001"] as? [String: Any] ?? [:]
            let replaced = Set((pkg001["replace"] as? [String] ?? []).map { PartName(zipEntryName: $0) })
            let ours = report.parts.filter { $0.kind == .recompressed }.map(\.part)
            #expect(replaced.isSubset(of: ours), "\(file.lastPathComponent)")
            // the codec decides what is replaced: the reference takes our decisions, then must give our bytes
            pkg001["replace"] = ours.map { String($0.rawValue.dropFirst()) }
            var adopted = plan
            var adoptedOperations = operations
            adoptedOperations["PKG-001"] = pkg001
            adopted["operations"] = adoptedOperations
            items[file.path] = ["plan": adopted, "result": target.path]
            written += 1
        }
        #expect(written >= 30)
        #expect(items.keys.contains { $0.hasSuffix("META-001/pos_printer_settings_layout.xlsx") })
        #expect(items.keys.contains { $0.hasSuffix("PKG-003/pos_calcchain_rels_layout.xlsx") })

        let compared = try Self.reference(["phase": 2, "items": items])
        for (path, value) in compared {
            let item = try #require(value as? [String: Any])
            let name = URL(filePath: path).lastPathComponent
            #expect(item["equal"] as? Bool == true, "\(name): differs from the reference")
            #expect((item["errors"] as? [String] ?? ["?"]).isEmpty, "\(name): \(item["errors"] ?? "")")
        }
        #expect(compared.count == written)
    }
}

// MARK: - A copy that is no smaller (ADR-0012, item 4; design 3.2, 4.3)

@Suite(.enabled(if: ExecutorReferenceTests.available, "python3 is not available")) struct WorthWritingTests {
    /// Every operation and every pair on a sheet our codec has already made as small as it can, with a RANGE-003
    /// whose ranges take more than its rule gave.
    @Test func tidyOperationsAreWrittenWithoutASaving() async throws {
        let book = try SheetBook()
        let first = try await book.open()
        let recompression = try Planner(policy: first.policy, opportunities: [try recompression(first)])
        _ = try await book.write([SheetBook.recompress], recompression, first, requireSaving: true)
        try FileManager.default.removeItem(at: book.url)
        try FileManager.default.moveItem(at: book.folder.appending(path: "copy.xlsx"), to: book.url)

        let ranges = SheetBook.rangesInPieces
        let operations = try SheetBook.operations(ranges: ranges)
        let result = try await book.open()
        let planner = try Planner(policy: result.policy, opportunities: operations)
        let dryRun = try DryRun(source: result, planner: planner)
        let ids = operations.map(\.id)
        let before = try sha256(book.url)
        var refused: Set<Set<OpportunityID>> = []
        var grown = 0
        for selection in Set(ids.flatMap { one in ids.map { Set([one, $0]) } }) {
            let estimate = try await dryRun.estimate(selection: selection)
            do throws(ExecutionError) {
                let report = try await book.write(selection, planner, result, requireSaving: true)
                #expect(estimate.isWorthWriting, "\(selection)")
                #expect(report.savings == estimate.savings && report.resultSize == estimate.resultSize)
                #expect(report.offered == estimate.offered && !report.offered.isEmpty)
                if report.saved < 0 { grown += 1 }
                #expect(book.names == ["copy.xlsx", "source.xlsx"])
                try? FileManager.default.removeItem(at: report.target)
            } catch {
                guard case .nothingToGain(let report) = error else {
                    Issue.record("\(selection): \(error)")
                    continue
                }
                refused.insert(selection)
                #expect(!estimate.isWorthWriting && report.savings == estimate.savings, "\(selection)")
                #expect(report.offered.isEmpty)
                #expect(book.names == ["source.xlsx"])
            }
            let shares = Dictionary(uniqueKeysWithValues: estimate.savings.map { ($0.id, $0) })
            if selection.contains(SheetBook.range3) {
                let share = try #require(shares[SheetBook.range3])
                #expect(share.bytes < 0 && share.verdict == .applies, "\(selection)")
                #expect(!refused.contains(selection))
            }
            if selection.contains(SheetBook.range2) { #expect(!refused.contains(selection)) }
        }
        #expect(refused.contains([SheetBook.recompress]))
        #expect(grown >= 3)
        #expect(try sha256(book.url) == before)
    }
}

// MARK: - Parts above the buffer: streamed zlib-6

/// A sheet above 256 MiB goes through the streamed codec (ADR-0002): once recompressed as it is, once with a cut.
/// Slow and large: only with XLOPT_EXECUTOR_LARGE=1.
@Suite struct ExecutorLargePartTests {
    static let enabled = ProcessInfo.processInfo.environment["XLOPT_EXECUTOR_LARGE"] == "1"

    static let generator = """
        import sys, zipfile
        main = "http://schemas.openxmlformats.org/"
        rel = main + "officeDocument/2006/relationships"
        size = 260 << 20  # just above the buffer of 256 MiB
        head = ('<worksheet xmlns="' + main + 'spreadsheetml/2006/main" xmlns:r="' + rel + '"><sheetData>').encode()
        tail = b'</sheetData><pageSetup orientation="landscape" r:id="rId1"/></worksheet>'
        parts = {
            "[Content_Types].xml": '<?xml version="1.0"?><Types xmlns="' + main + 'package/2006/content-types">'
                '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                '<Default Extension="xml" ContentType="application/xml"/>'
                '<Default Extension="bin" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.printerSettings"/>'
                '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
                '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
                '</Types>',
            "_rels/.rels": '<?xml version="1.0"?><Relationships xmlns="' + main + 'package/2006/relationships">'
                '<Relationship Id="rId1" Type="' + rel + '/officeDocument" Target="xl/workbook.xml"/></Relationships>',
            "xl/workbook.xml": '<?xml version="1.0"?><workbook xmlns="' + main + 'spreadsheetml/2006/main" xmlns:r="'
                + rel + '"><sheets><sheet name="A" sheetId="1" r:id="rId1"/></sheets></workbook>',
            "xl/_rels/workbook.xml.rels": '<?xml version="1.0"?><Relationships xmlns="' + main
                + 'package/2006/relationships"><Relationship Id="rId1" Type="' + rel
                + '/worksheet" Target="worksheets/sheet1.xml"/></Relationships>',
            "xl/worksheets/_rels/sheet1.xml.rels": '<?xml version="1.0"?><Relationships xmlns="' + main
                + 'package/2006/relationships"><Relationship Id="rId1" Type="' + rel
                + '/printerSettings" Target="../printerSettings/printerSettings1.bin"/></Relationships>',
            "xl/printerSettings/printerSettings1.bin": "x" * 1000,
        }
        with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED, compresslevel=1) as z:
            for name, data in parts.items():
                z.writestr(name, data)
            with z.open("xl/worksheets/sheet1.xml", "w", force_zip64=False) as sheet:
                sheet.write(head)
                written, row = len(head) + len(tail), 1
                # numbers that vary like real data: the ratio stays far below the 200:1 of analysis
                while written < size:
                    block = b"<row><c><v>1</v></c></row>" * 10000 if len(sys.argv) > 2 else "".join(
                        f'<row r="{r}"><c r="A{r}"><v>{(r * 2654435761) % 1000003}</v></c>'
                        f'<c r="B{r}"><v>{(r * 40503) % 65521}.{r % 97}</v></c></row>'
                        for r in range(row, row + 10000)).encode()
                    sheet.write(block)
                    written += len(block)
                    row += 10000
                sheet.write(tail)
        """

    /// Rows all alike: the streamed zlib goes beyond the 200:1 of the reader (ADR-0002, item 8).
    @Test(.enabled(if: enabled && ExecutorReferenceTests.available, "XLOPT_EXECUTOR_LARGE=1 and python3"))
    func aStreamedPartStaysWithinTheRatioLimit() async throws {
        let space = try Workspace()
        let source = space.url("large.xlsx")
        let made = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", Self.generator, source.path, "alike"], input: Data())
        try #require(made.status == 0)
        let result = await open(source)
        let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let limits = ReadLimits()
        let before = try #require(result.context?.index.entry(for: sheet))
        try #require(before.uncompressedSize > Deflater.bufferLimit)
        try #require(limits.acceptsRatio(uncompressed: before.uncompressedSize, compressed: before.compressedSize))

        let cut = XMLEdit(
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        let edit = OptimizationOpportunity(
            id: OpportunityID(rawValue: "TEST"), risk: .low,
            changeSet: ChangeSet([PartChange(part: sheet, action: .edit([cut]))]))
        for (name, opportunity) in [("recompressed", try recompression(result)), ("edited", edit)] {
            let planner = try Planner(policy: result.policy, opportunities: [opportunity])
            let estimate = try await DryRun(source: result, planner: planner).estimateAll()
            let report = try await run(
                source, result, plan: try plan(result, [opportunity]),
                to: .sibling(space.url("\(name).xlsx"), overwrite: false))
            #expect(report.l1.passed)
            #expect(estimate.resultSize == report.resultSize && estimate.parts == report.parts)
            let outcome = try #require(report.parts.first { $0.part == sheet })
            #expect(outcome.kind == (name == "edited" ? .edited : .notSmaller))
            #expect(
                limits.acceptsRatio(
                    uncompressed: outcome.uncompressedAfter, compressed: outcome.compressedAfter))
        }
    }

    @Test(.enabled(if: enabled && ExecutorReferenceTests.available, "XLOPT_EXECUTOR_LARGE=1 and python3"))
    func aSheetAboveTheBufferIsStreamed() async throws {
        let space = try Workspace()
        let source = space.url("large.xlsx")
        let made = ExecutorReferenceTests.python(["python3", "-I", "-c", Self.generator, source.path], input: Data())
        try #require(made.status == 0)
        let before = try sha256(source)
        let result = await open(source)
        try #require(result.policy.writeBlockers == [])
        let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let size = try #require(result.context?.index.entries.first { $0.part == sheet }?.uncompressedSize)
        #expect(size > Deflater.bufferLimit)

        let recompressed = try await run(
            source, result, plan: try plan(result, [try recompression(result)]),
            to: .sibling(space.url("recompressed.xlsx"), overwrite: false))
        #expect(recompressed.l1.passed)
        #expect(recompressed.parts.first { $0.part == sheet }?.kind == .recompressed)

        let cut = XMLEdit(
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        let edit = OptimizationOpportunity(
            id: OpportunityID(rawValue: "TEST"), risk: .low,
            changeSet: ChangeSet([PartChange(part: sheet, action: .edit([cut]))]))
        let edited = try await run(
            source, result, plan: try plan(result, [edit]), to: .sibling(space.url("edited.xlsx"), overwrite: false))
        #expect(edited.l1.passed)
        let outcome = try #require(edited.parts.first { $0.part == sheet })
        #expect(outcome.kind == .edited)
        #expect(outcome.uncompressedAfter == size - Int64(#" r:id="rId1""#.utf8.count))
        #expect(try sha256(source) == before)

        // a sheet edit is counted on the streamed way too (T17)
        let package = try #require(result.package as? ZipPackage)
        let writer = ZipWriter(source: package.file, index: package.index)
        let entry = try #require(writer.entry(of: sheet))
        let change = PlannedChange(part: sheet, action: .editSheet(SheetEdit(elements: [cut])), contributions: [])
        let transformer = try PartTransformer(
            plan: ExecutionPlan(selected: [], changes: [change], scope: .full, requiredConfirmations: []),
            package: package, xmlLimits: ReadLimits(), writer: writer)
        guard case .stream = try await transformer.replacement(entry) else {
            Issue.record("the sheet was buffered")
            return
        }
        #expect(transformer.sheetCounts[entry]?.tally.elementBytes == [Int64(#" r:id="rId1""#.utf8.count)])
        #expect(space.names == ["edited.xlsx", "large.xlsx", "recompressed.xlsx"])
    }
}

// C-3 (design 2.7): `EXDEV` of the App's temporary folder is "choose a folder on this Mac"; the CLI keeps the errno;
// `ENOTSUP` is never mapped (exFAT is handled by `FileCommit`).
@Suite struct CommitErrorMappingTests {
    @Test func exdevInTheReplacementDirectoryIsUnavailable() {
        #expect(
            TemporaryFile.map(.io(errno: EXDEV), replacementDirectory: true) == .replacementDirectoryUnavailable)
        #expect(TemporaryFile.map(.io(errno: EXDEV), replacementDirectory: false) == .io(errno: EXDEV))
    }

    @Test(arguments: [ENOTSUP, EPERM, EACCES, ENOSPC])
    func otherCodesStayPlain(code: Int32) {
        #expect(TemporaryFile.map(.io(errno: code), replacementDirectory: true) == .io(errno: code))
        #expect(TemporaryFile.map(.exists, replacementDirectory: true) == .targetExists)
    }

    @Test func aTemporaryFileInTheReplacementFolderMapsByItsFolder() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "xlopt-nope-\(UUID().uuidString)")
        let app = TemporaryFile(url: missing.appending(path: "t"), folder: missing)
        let cli = TemporaryFile(url: missing.appending(path: "t"), folder: nil)
        // the temporary file is missing: ENOENT either way, not EXDEV
        #expect(throws: ExecutionError.io(errno: ENOENT)) {
            try app.commit(to: missing.appending(path: "x"), overwrite: false)
        }
        #expect(throws: ExecutionError.io(errno: ENOENT)) {
            try cli.commit(to: missing.appending(path: "x"), overwrite: false)
        }
    }
}
