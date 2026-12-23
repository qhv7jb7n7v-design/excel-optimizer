import Crypto
import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLPackage

// ADR-0011 (design 2.6, T1): `Executor.rewrite`, the rewrite job of `PartTransformer`, L1-R1 and L1-R2.
// Every refusal leaves no target and no temporary file, and the source keeps its SHA-256 (НФТ-1, НФТ-2).

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private final class Workspace {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-rewrite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func url(_ name: String) -> URL { folder.appending(path: name) }

    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let sheetXML =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    + "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\">"
    + "<c r=\"A1\" t=\"inlineStr\"><is><t>Hello, World</t></is></c>"
    + "<c r=\"B1\" t=\"inlineStr\"><is><t><![CDATA[Secret <b>]]></t></is></c>"
    + "</row></sheetData><!-- Note to self --></worksheet>"
private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")

/// A one-sheet workbook with text in the sheet (stored entries: the rewrite deflates the sheet).
private func source(in workspace: Workspace) throws -> URL {
    let url = workspace.url("source.xlsx")
    try Data(zip(smallWorkbook(sheet: sheetXML))).write(to: url)
    return url
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func open(_ url: URL) async -> PreflightResult {
    await preflight(url, limits: ReadLimits(), log: SilentLog())
}

/// Reads all of `source` into memory.
private func drain(_ source: some ByteSource) throws(RewriteError) -> [UInt8] {
    var all: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        var outcome: Result<Int, PartReadError> = .success(0)
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: bytes))
            } catch {
                outcome = .failure(error)
            }
        }
        switch outcome {
        case .success(0): return all
        case .success(let count): all += buffer[0..<count]
        case .failure(let error): throw .read(error)
        }
    }
}

private func push(_ bytes: [UInt8], to sink: some ByteSink) throws(RewriteError) {
    do {
        try sink.write(bytes)
    } catch {
        throw .cancelled
    }
}

/// What the test rewriters do with the content.
private enum Behaviour: Sendable {
    /// ASCII case flipped in every value byte (text, CDATA, comments, attribute values), as L1 classifies them.
    case flipCase
    /// One byte more at the end.
    case longer
    /// One byte fewer.
    case shorter
    /// The attribute name `r` of the first cell becomes `s`: markup.
    case renameAttribute
    /// The default namespace's URI changes, at the same length.
    case changeNamespace
    /// A double quote inside the first attribute value: the classes after it shift.
    case quoteInValue
    /// Fails like a lexer that lost its place.
    case desync
    /// Copies the content unchanged.
    case identity
}

private final class Counter: Sendable {
    private let value = Mutex(0)
    func add() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

private struct TestRewriter: PartRewriter {
    let behaviour: Behaviour
    var auditFailures: [RewriteAuditFailure] = []
    /// Counts audits, to see it runs after L1.
    let audits = Counter()
    /// Counts passes over a part.
    let passes = Counter()

    func rewrite(_ part: PartName, kind: RewriteKind, from source: some ByteSource, to sink: some ByteSink)
        throws(RewriteError)
    {
        passes.add()
        var bytes = try drain(source)
        switch behaviour {
        case .identity: break
        case .flipCase:
            var lexer = XMLValueLexer()
            for index in bytes.indices where lexer.step(bytes[index]) == .value {
                let byte = bytes[index]
                if (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) { bytes[index] = byte ^ 0x20 }
            }
        case .longer: bytes.append(0x20)
        case .shorter: bytes.removeLast()
        case .renameAttribute: replaceFirst(&bytes, "<c r=", "<c s=")
        case .changeNamespace: replaceFirst(&bytes, "spreadsheetml/2006/main", "spreadsheetml/2006/maiN")
        case .quoteInValue: replaceFirst(&bytes, "r=\"A1\"", "r=\"\"1\"")
        case .desync: throw .desync(tag: 3)
        }
        try push(bytes, to: sink)
    }

    func audit(result: any ReadOnlyPackage) async throws -> [RewriteAuditFailure] {
        audits.add()
        return auditFailures
    }

    private func replaceFirst(_ bytes: inout [UInt8], _ old: String, _ new: String) {
        let old = Array(old.utf8)
        let new = Array(new.utf8)
        guard old.count == new.count,
            let start = bytes.indices.first(where: { bytes[$0...].starts(with: old) })
        else { return }
        bytes.replaceSubrange(start..<(start + old.count), with: new)
    }
}

/// Cancels the running task when `cancelAt` begins; records the temporary file.
private final class Recorder: ExecutionProgress {
    let cancelAt: ExecutionPhase?
    let temporary = Mutex<[URL?]>([])

    init(cancelAt: ExecutionPhase? = nil) {
        self.cancelAt = cancelAt
    }

    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {
        if phase == cancelAt, done == 0 { withUnsafeCurrentTask { $0?.cancel() } }
    }

    func temporaryFile(_ url: URL?) {
        temporary.withLock { $0.append(url) }
    }
}

private func rewrite(
    _ source: URL, _ result: PreflightResult, _ rewriter: TestRewriter, to destination: OutputDestination,
    parts: [PartName: RewriteKind] = [sheet: .xml], progress: some ExecutionProgress = NoExecutionProgress()
) async -> Result<RewriteReport, ExecutionError> {
    let request = RewriteRequest(
        plan: RewritePlan(parts: parts, rewriter: rewriter), granted: Set(WriteConfirmation.allCases),
        destination: destination, source: source)
    do throws(ExecutionError) {
        return .success(try await Executor.rewrite(request, source: result, progress: progress))
    } catch {
        return .failure(error)
    }
}

private func error(_ outcome: Result<RewriteReport, ExecutionError>) -> ExecutionError? {
    if case .failure(let error) = outcome { error } else { nil }
}

/// The content of a part of a written package.
private func content(of part: PartName, in url: URL) async throws -> [UInt8] {
    let result = await open(url)
    let package = try #require(result.package)
    return try drain(try package.stream(part))
}

@Suite struct RewriteExecutorTests {
    @Test func aRewriterThatFlipsCaseInValuesPassesAndOnlyValuesChange() async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let before = try sha256(url)
        let result = await open(url)
        let rewriter = TestRewriter(behaviour: .flipCase)
        let target = workspace.url("out.xlsx")
        let report = try await rewrite(url, result, rewriter, to: .sibling(target, overwrite: false)).get()

        #expect(report.l1.passed)
        #expect(rewriter.audits.count == 1)
        #expect(report.parts.map(\.part) == [sheet])
        #expect(report.parts.first?.kind == "xml")
        #expect(report.parts.first?.uncompressedSize == Int64(sheetXML.utf8.count))
        let written = String(decoding: try await content(of: sheet, in: target), as: UTF8.self)
        #expect(written.contains("hELLO, wORLD"))
        #expect(written.contains("sECRET"))
        #expect(written.contains("nOTE TO SELF"))
        #expect(written.contains("xmlns=\"\(main)\""))
        // every other part is the source's
        for part in ["/xl/workbook.xml", "/_rels/.rels", "/[Content_Types].xml"].map({ PartName(rawValue: $0) }) {
            let after = try await content(of: part, in: target)
            let before = try await content(of: part, in: url)
            #expect(after == before)
        }
        #expect(try sha256(url) == before)
        #expect(workspace.names == ["out.xlsx", "source.xlsx"])
    }

    /// Rows all alike go beyond 200:1 with both codecs: the part is compressed again with its beginning stored. In
    /// the buffer the rewriter runs once; a streamed part (above 256 MiB, here above 1 MiB) is rewritten again.
    @Test(arguments: [false, true])
    func aRewrittenPartStaysWithinTheRatioLimit(streams: Bool) async throws {
        let workspace = try Workspace()
        let url = workspace.url("source.xlsx")
        let text =
            "<worksheet xmlns=\"\(main)\"><sheetData>" + String(repeating: "<row><c><v>1</v></c></row>", count: 60_000)
            + "</sheetData></worksheet>"
        var parts = smallWorkbook(sheet: text)
        parts[parts.count - 1].crc = PartChecksum.crc32(Array(text.utf8))
        try Data(zip(parts)).write(to: url)
        let rewriter = TestRewriter(behaviour: .identity)
        let target = workspace.url("out.xlsx")
        let request = RewriteRequest(
            plan: RewritePlan(parts: [sheet: .xml], rewriter: rewriter), granted: [],
            destination: .sibling(target, overwrite: false), source: url)
        var hooks = Executor.Hooks()
        if streams { hooks.bufferLimit = 1 << 20 }
        let report = try await Executor.rewrite(
            request, source: await open(url), progress: NoExecutionProgress(), hooks: hooks)
        #expect(report.l1.passed)
        #expect(rewriter.passes.count == (streams ? 2 : 1))
        // read with the usual limits
        #expect(try await content(of: sheet, in: target) == Array(text.utf8))
        let size = try Data(contentsOf: target).count
        #expect(size > text.utf8.count / 200 && size < text.utf8.count / 200 * 11 / 10 + 4_000)
    }

    @Test func aRewriterThatWritesOneByteMoreOrLessIsStoppedBeforeL1() async throws {
        for behaviour in [Behaviour.longer, .shorter] {
            let workspace = try Workspace()
            let url = try source(in: workspace)
            let before = try sha256(url)
            let outcome = await rewrite(
                url, await open(url), TestRewriter(behaviour: behaviour),
                to: .sibling(workspace.url("out.xlsx"), overwrite: false))
            #expect(error(outcome) == .rewriteLengthChanged(sheet), "\(behaviour)")
            #expect(workspace.names == ["source.xlsx"])
            #expect(try sha256(url) == before)
        }
    }

    @Test func changedMarkupIsRefusedByL1R2() async throws {
        let cases: [(Behaviour, L1Reason)] = [
            (.renameAttribute, .markupChanged), (.changeNamespace, .namespaceChanged),
            (.quoteInValue, .markupChanged),
        ]
        for (behaviour, reason) in cases {
            let workspace = try Workspace()
            let url = try source(in: workspace)
            let rewriter = TestRewriter(behaviour: behaviour)
            let outcome = await rewrite(
                url, await open(url), rewriter, to: .sibling(workspace.url("out.xlsx"), overwrite: false))
            guard case .validationFailed(let l1)? = error(outcome) else {
                Issue.record("\(behaviour): \(String(describing: error(outcome)))")
                continue
            }
            #expect(l1.failures.contains(L1Failure(.rewrittenXML, reason, subjects: [.part(sheet)])), "\(behaviour)")
            #expect(rewriter.audits.count == 0)
            #expect(workspace.names == ["source.xlsx"])
        }
    }

    @Test func aFailingRewriterNamesThePartAndItsCode() async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let outcome = await rewrite(
            url, await open(url), TestRewriter(behaviour: .desync),
            to: .sibling(workspace.url("out.xlsx"), overwrite: false))
        #expect(error(outcome) == .rewriteFailed(sheet, .desync(tag: 3)))
        #expect(workspace.names == ["source.xlsx"])
    }

    @Test func anAuditFindingRefusesTheCommit() async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let residue = RewriteAuditFailure(code: "residue", part: sheet, count: 2)
        var rewriter = TestRewriter(behaviour: .identity)
        rewriter.auditFailures = [residue]
        let outcome = await rewrite(
            url, await open(url), rewriter, to: .sibling(workspace.url("out.xlsx"), overwrite: false))
        #expect(error(outcome) == .auditFailed([residue]))
        #expect(workspace.names == ["source.xlsx"])
    }

    @Test func theSourceAsTargetIsRefused() async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let before = try sha256(url)
        let result = await open(url)
        let hard = workspace.url("hard.xlsx")
        try FileManager.default.linkItem(at: url, to: hard)
        for target in [url, hard] {
            for overwrite in [false, true] {
                let outcome = await rewrite(
                    url, result, TestRewriter(behaviour: .identity), to: .sibling(target, overwrite: overwrite))
                #expect(error(outcome) == .targetIsSource, "\(target.lastPathComponent), overwrite \(overwrite)")
            }
        }
        #expect(try sha256(url) == before)
        #expect(workspace.names == ["hard.xlsx", "source.xlsx"])
    }

    @Test(arguments: [ExecutionPhase.writing, .validating, .committing])
    func cancellingRemovesTheTemporaryFile(_ phase: ExecutionPhase) async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let result = await open(url)
        let recorder = Recorder(cancelAt: phase)
        let target = workspace.url("out.xlsx")
        let outcome = await Task {
            await rewrite(
                url, result, TestRewriter(behaviour: .flipCase), to: .sibling(target, overwrite: false),
                progress: recorder)
        }.value
        if phase == .committing {
            // from the commit on, cancellation is ignored: one rename, all or nothing
            #expect(error(outcome) == nil)
            #expect(workspace.names == ["out.xlsx", "source.xlsx"])
        } else {
            #expect(error(outcome) == .cancelled)
            #expect(workspace.names == ["source.xlsx"])
        }
        let temporary = recorder.temporary.withLock { $0 }
        #expect(temporary.count == 2)
        #expect(temporary.last == .some(nil))
    }

    @Test func aPartTheSourceDoesNotHaveIsRefused() async throws {
        let workspace = try Workspace()
        let url = try source(in: workspace)
        let missing = PartName(rawValue: "/xl/worksheets/sheet9.xml")
        let outcome = await rewrite(
            url, await open(url), TestRewriter(behaviour: .identity),
            to: .sibling(workspace.url("out.xlsx"), overwrite: false), parts: [missing: .xml])
        #expect(error(outcome) == .partNotInSource(missing))
        #expect(workspace.names == ["source.xlsx"])
    }

    @Test func theSpaceRuleIsTheSourceAndAQuarterMore() {
        #expect(Executor.rewriteSpace(sourceSize: 400) == 500 + Executor.spareBytes)
    }
}

// MARK: - L1-R2 on its own

@Suite struct ValueOnlyComparisonTests {
    private func compare(_ source: String, _ result: String) -> ValueOnlyComparison.Outcome {
        ValueOnlyComparison.compare(MemoryByteSource(Array(source.utf8)), MemoryByteSource(Array(result.utf8)))
    }

    private let document =
        "\u{FEFF}<?xml version=\"1.0\"?><r xmlns=\"urn:a\" xmlns:p='urn:b' p:k=\"v1\"><t>text</t>"
        + "<![CDATA[x]]y]]><!--c-->tail</r>"

    @Test func valuesMayChange() {
        let changed = document.replacingOccurrences(of: "v1", with: "w2")
            .replacingOccurrences(of: "text", with: "TEXT").replacingOccurrences(of: "x]]y", with: "abcd")
            .replacingOccurrences(of: "<!--c-->", with: "<!--d-->").replacingOccurrences(of: "tail", with: "liat")
        #expect(compare(document, changed) == .same)
    }

    @Test func everyMarkupByteIsGuarded() {
        let bytes = Array(document.utf8)
        var lexer = XMLValueLexer()
        let classes = bytes.map { lexer.step($0) }
        for index in bytes.indices where classes[index] != .value {
            var mutated = bytes
            mutated[index] = mutated[index] == 0x5A ? 0x59 : 0x5A
            let outcome = ValueOnlyComparison.compare(MemoryByteSource(bytes), MemoryByteSource(mutated))
            let expected: ValueOnlyComparison.Outcome =
                classes[index] == .namespace ? .namespaceChanged : .markupChanged
            #expect(outcome == expected, "byte \(index)")
        }
    }

    @Test func aValueThatClosesItselfEarlyIsMarkup() {
        #expect(compare(document, document.replacingOccurrences(of: "v1", with: "\"1")) == .markupChanged)
        #expect(compare(document, document.replacingOccurrences(of: "text", with: "te<t")) == .markupChanged)
        #expect(compare(document, document.replacingOccurrences(of: "x]]y", with: "]]>y")) == .markupChanged)
        #expect(compare(document, document.replacingOccurrences(of: "<!--c-->", with: "<!--->->")) == .markupChanged)
    }

    @Test func lengthAndEncoding() {
        #expect(compare(document, document + " ") == .lengthChanged)
        // UTF-32 is never rewritten (UTF-16: ValueOnlyComparisonUTF16Tests)
        let utf32: [UInt8] = [0xFF, 0xFE, 0x00, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x72, 0x00, 0x00, 0x00]
        #expect(ValueOnlyComparison.compare(MemoryByteSource(utf32), MemoryByteSource(utf32)) == .notUTF8)
    }
}

// MARK: - The pipe of the streamed path

@Suite struct RewritePipeTests {
    private func pipeOutput(_ input: [UInt8], _ behaviour: Behaviour, limit: Int64? = nil) -> (
        [UInt8], (failure: RewriteError?, overflowed: Bool, count: Int64)
    ) {
        let pipe = RewritePipe(limit: limit ?? Int64(input.count))
        pipe.start(
            TestRewriter(behaviour: behaviour), part: sheet, kind: .xml, stream: MemoryByteSource(input))
        let source = PipeSource(pipe)
        var output: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 7)
        while true {
            let count = buffer.withUnsafeMutableBytes { (try? source.read(into: $0)) ?? 0 }
            if count == 0 { break }
            output += buffer[0..<count]
        }
        pipe.close()
        return (output, pipe.outcome)
    }

    @Test func thePipeCarriesTheRewrittenBytes() {
        let input = Array(sheetXML.utf8)
        let (output, outcome) = pipeOutput(input, .identity)
        #expect(output == input)
        #expect(outcome.failure == nil)
        #expect(!outcome.overflowed)
        #expect(outcome.count == Int64(input.count))
    }

    @Test func aLongerRewriteOverflowsAndAFailureIsKept() {
        let input = Array(sheetXML.utf8)
        #expect(pipeOutput(input, .longer).1.overflowed)
        #expect(pipeOutput(input, .desync).1.failure == .desync(tag: 3))
    }

    @Test func closingEarlyStopsTheRewriter() {
        // nothing pulls: `close` stops the queue and waits for the rewriter's thread
        let input = [UInt8](repeating: 0x61, count: 1 << 20)
        let pipe = RewritePipe(limit: Int64(input.count))
        pipe.start(TestRewriter(behaviour: .identity), part: sheet, kind: .xml, stream: MemoryByteSource(input))
        pipe.close()
        #expect(pipe.outcome.count <= Int64(input.count))
    }
}
