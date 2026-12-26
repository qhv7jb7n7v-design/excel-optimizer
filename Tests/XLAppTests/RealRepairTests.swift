import Crypto
import Foundation
import Synchronization
import Testing
import XLReport

@testable import XLApp
@testable import XLCore
@testable import XLPackage

// From the opened workbook to the saved copy with nothing in place of the core: the session as the program makes it,
// the books of REPAIR-001, and their reference (`expected.json`, made in Python) for the content of the copy.

private struct Reference: Decodable {
    struct Splice: Decodable {
        let offset, length: Int
        let new: String
    }
    struct Changed: Decodable {
        let compare, sha256: String
        let splices: [Splice]
    }
    let changed: [String: Changed]
    let removed: [String]

    static func of(_ book: String) throws -> Reference {
        let all = try JSONSerialization.jsonObject(
            with: Data(contentsOf: AnalysisFixtures.url("REPAIR-001/expected.json")))
        let row = try #require((all as? [String: Any])?[book])
        return try JSONDecoder().decode(Reference.self, from: JSONSerialization.data(withJSONObject: row))
    }
}

/// Every part, unpacked, as our own reader gives it.
func unpackedParts(_ file: URL) async throws -> [String: Data] {
    let opened = try #require(try await RunnerService().run(file, progress: { _ in }).preflight)
    let package = try #require(opened.package as? ZipPackage)
    var parts: [String: Data] = [:]
    for entry in package.index.entries {
        guard let name = entry.part else { continue }
        var bytes = [UInt8](repeating: 0, count: Int(entry.uncompressedSize))
        if !bytes.isEmpty { _ = try package.stream(name).fill(&bytes) }
        parts[entry.entryName] = Data(bytes)
    }
    return parts
}

func canonicalXML(_ data: Data) throws -> String {
    try XMLDocument(data: data).canonicalXMLStringPreservingComments(true)
}

/// The copy is the original with the changes of the reference and no others. `isOptimized`: the chain of calculation
/// may be gone too, with what leads to it.
private func check(_ copy: URL, of source: URL, book: String, isOptimized: Bool) async throws {
    let reference = try Reference.of(book)
    let (old, new) = (try await unpackedParts(source), try await unpackedParts(copy))
    var expected = Set(old.keys).subtracting(reference.removed)
    var spared: Set<String> = []
    let chain = "xl/calcChain.xml"
    if isOptimized, expected.contains(chain), new[chain] == nil {
        expected.remove(chain)
        spared = ["[Content_Types].xml", "xl/_rels/workbook.xml.rels"]
    }
    #expect(Set(new.keys) == expected, "\(book)")
    for (name, data) in new where !spared.contains(name) {
        guard let change = reference.changed[name] else {
            #expect(data == old[name], "\(book) \(name)")
            continue
        }
        if change.compare == "bytes" {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(digest == change.sha256, "\(book) \(name)")
        } else {
            var bytes = try #require(old[name])
            for splice in change.splices.sorted(by: { $0.offset > $1.offset }) {
                bytes.replaceSubrange(splice.offset..<(splice.offset + splice.length), with: Data(splice.new.utf8))
            }
            #expect(try canonicalXML(data) == canonicalXML(bytes), "\(book) \(name)")
        }
    }
}

@MainActor final class RepairWalk {
    let folder: Workfolder
    /// Where the corrected files of this walk lie, and nobody else's: the tests of other targets that run in the same
    /// process repair workbooks too.
    private let temporary: Workfolder
    let file: URL
    let mode: ViewMode
    var session: AnalysisSession?
    let desk = SimpleDesk(
        excel: ExcelOpener(application: { nil }, launch: { _, _ in nil }), threshold: .zero,
        flow: SimpleFlow(reading: .zero), reveal: { _ in })

    /// - Parameter edit: of the XML of the first sheet; the parts are packed again, and badly.
    init(_ book: String, mode: ViewMode = .simple, edit: ((String) -> String)? = nil) async throws {
        folder = try Workfolder()
        temporary = try Workfolder()
        self.mode = mode
        file = try folder.copy(book)
        if let edit { try Self.pack(file, edit) }
        session = AnalysisSession(language: .en, corrected: RepairWorkspace(in: temporary.url))
        session?.open([file])
        await session?.task?.value
        await repair?.task?.value
        await session?.adaptation?.task?.value
        refresh()
    }

    /// Not in `finish`: the tests look for leftovers after it.
    isolated deinit { temporary.remove() }

    /// The corrected files there are now.
    var correctedFiles: [URL] {
        let everything = FileManager.default.enumerator(at: temporary.url, includingPropertiesForKeys: nil)
        return (everything?.allObjects as? [URL] ?? []).filter { $0.lastPathComponent.hasPrefix("corrected") }
    }

    /// So long that there is something to make smaller.
    nonisolated static func withLongComment(_ sheet: String) -> String {
        sheet + "<!--" + (1...20_000).map(String.init).joined(separator: " ") + "-->"
    }

    private static func pack(_ file: URL, _ edit: (String) -> String) throws {
        let parts = try Workfolder()
        defer { parts.remove() }
        let packed = parts.url.appending(path: "packed.xlsx")
        let content = parts.url.appending(path: "parts")
        for (tool, arguments) in [
            ("unzip", ["-q", file.path, "-d", content.path]),
            ("zip", ["-q", "-1", "-X", "-D", "-r", packed.path, "."]),
        ] {
            if tool == "zip" {
                let sheet = content.appending(path: "xl/worksheets/sheet1.xml")
                try Data(edit(String(contentsOf: sheet, encoding: .utf8)).utf8).write(to: sheet)
            }
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/" + tool)
            process.arguments = arguments
            process.currentDirectoryURL = tool == "zip" ? content : parts.url
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: packed, to: file)
    }

    var repair: ContentModel? { session?.repair }
    var model: OptimizationModel? { session?.optimization }
    var copies: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? [])
            .filter { $0 != file.lastPathComponent }
    }

    func refresh() {
        for _ in 1...2 { desk.refresh(model: model, mode: mode, sourceSize: session?.result?.file.size) }
    }

    func press(_ action: SimpleAction) throws {
        refresh()
        desk.perform(action, session: try #require(session))
        refresh()
    }

    func tickAll() {
        for question in repair?.questions ?? [] { repair?.perform(.accept(question.kind, true)) }
    }

    /// "Adapt for Excel" of a workbook that opens as it is.
    func adapt() throws {
        let session = try #require(session)
        if mode == .advanced { desk.openAdaptation(of: session) } else { try press(.adapt) }
        #expect(repair != nil)
    }

    func start() throws {
        let session = try #require(session)
        if mode == .advanced { desk.openRepair(of: session) }
        tickAll()
        #expect(repair?.canRepair == true)
        try press(.next)
        #expect(repair?.isWorking == true)
    }

    func makeCorrected() async throws {
        try start()
        await repair?.task?.value
        refresh()
        await model?.settle()
        refresh()
    }

    /// Up to the save panel. Nothing that needs a consent of its own is ticked.
    func askForPlace() throws {
        let model = try #require(model)
        if mode == .advanced {
            for id in model.selection { model.select([id], false) }
            model.requestSave()
        } else {
            for _ in 1...2 {
                if case .choosingTarget = model.phase { break }
                try press(.save)
            }
        }
        guard case .choosingTarget = model.phase else {
            Issue.record("\(model.phase)")
            throw ExportError.noReport
        }
    }

    /// Where the panel would save.
    func save(to target: URL? = nil) async throws -> URL {
        let place = try #require(session?.copyTarget)
        let target = target ?? place.directory.appending(path: place.defaultName)
        try askForPlace()
        model?.save(to: target)
        await model?.writeTask?.value
        await repair?.task?.value
        refresh()
        return target
    }

    func root(_ language: ReportLanguage = .en) throws -> SimpleRootView {
        let session = try #require(session)
        let result = try #require(session.result)
        return SimpleRootView(
            context: SimpleContext(session: session, desk: desk, isOverReport: mode == .advanced),
            report: ReportPresenter(language: language).screen(result), policy: result.snapshot.policy,
            source: PlanSource(name: result.file.name.value, size: result.file.size), language: language)
    }

    func finish() async {
        let models = [repair, session?.adaptation]
        session?.close()
        for model in models { await model?.task?.value }
        folder.remove()
    }
}

/// The suites with real writes are extensions of this one, so that they go one after another: each looks into the folder
/// of the corrected files, one for the whole app.
@MainActor @Suite(.serialized) struct RealRepairTests {
    private nonisolated static let books = [
        "pos_merge_repeated.xlsx", "pos_bad_address_value.xlsx", "pos_floor_three.xlsx",
        "pos_sheet_name_taken.xlsx",
        "pos_two_causes.xlsx", "pos_sheet_name_macro.xlsm", "pos_theme_missing.xlsx",
    ]

    @Test(arguments: books, [ViewMode.simple, .advanced])
    func fromTheBookToTheCopy(book: String, mode: ViewMode) async throws {
        let walk = try await RepairWalk("REPAIR-001/" + book, mode: mode)
        let before = try sha(walk.file)
        #expect(walk.repair != nil && walk.model == nil)
        try await walk.makeCorrected()
        guard case .repaired(let proposal, let report)? = walk.repair?.state else {
            Issue.record("\(String(describing: walk.repair?.state))")
            return
        }
        #expect(walk.correctedFiles.count == 1 && walk.copies.isEmpty && !proposal.fixes.isEmpty)

        let copy = try await walk.save()
        let name = (book as NSString).deletingPathExtension
        #expect(copy.lastPathComponent == "\(name) (fixed).\((book as NSString).pathExtension)")
        guard case .result(let written)? = walk.model?.phase else {
            Issue.record("\(String(describing: walk.model?.phase))")
            return
        }
        #expect(written.sourceSize == report.sourceSize && written.sourceSHA256 == before)
        #expect(try sha(walk.file) == before)
        #expect(walk.copies == [copy.lastPathComponent] && walk.correctedFiles.isEmpty)
        try await check(copy, of: walk.file, book: book, isOptimized: mode == .simple)

        // the copy has nothing left to repair, and its report is that of a repair
        let again = AnalysisSession(language: .en)
        again.open([copy])
        await again.task?.value
        #expect(again.repair == nil && again.optimization?.opening.isEmpty == true)
        again.close()
        let export = try #require(walk.session).exportOptimization(.json)
        #expect(throws: Never.self) { try JSONDecoder().decode(ContentRepairReport.self, from: export.data) }
        await walk.finish()
    }

    @Test(arguments: [ViewMode.simple, .advanced]) func aCauseThatStaysLeavesNoCopy(mode: ViewMode) async throws {
        let walk = try await RepairWalk("REPAIR-001/neg_one_cause_left.xlsx", mode: mode)
        guard case .blocked(let proposal)? = walk.repair?.state else {
            Issue.record("\(String(describing: walk.repair?.state))")
            return
        }
        #expect(!proposal.leftovers.isEmpty && walk.model == nil && walk.session?.copyTarget == nil)
        #expect(walk.copies.isEmpty && walk.correctedFiles.isEmpty)
        await walk.finish()
    }

    @Test func aSoundBookGoesTheWayOf11() async throws {
        let walk = try await RepairWalk("PKG-003/pos_calcchain.xlsx")
        #expect(walk.repair == nil)
        await walk.model?.settle()
        #expect(walk.model?.canSave == true && walk.model?.repaired == nil)
        #expect(walk.session?.copyTarget?.defaultName == "pos_calcchain (optimized).xlsx")
        await walk.finish()
    }

    /// No copy of these may be written, so nobody offers a repair of them.
    @Test func whatMayNotBeWrittenHasNoRepair() async throws {
        let folder = AnalysisFixtures.url("F-01")
        var kinds: Set<String> = []
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where ["xlsb", "xlam", "xlsx"].contains(file.pathExtension) {
            guard let opened = try? await RunnerService().run(file, progress: { _ in }).preflight else { continue }
            let isStrict = opened.format.conformance == .strict
            guard file.pathExtension != "xlsx" || isStrict else { continue }
            #expect(AnalysisSession.repairSession(opened, file, .repair) == nil, "\(file.lastPathComponent)")
            kinds.insert(isStrict ? "strict" : file.pathExtension)
        }
        #expect(kinds == ["xlsb", "xlam", "strict"])
    }

    @Test func theTypedNameIsInTheCopy() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_sheet_name_macro.xlsm")
        let field = try #require(walk.repair?.questions.flatMap(\.names).first)
        walk.repair?.perform(.rename(field.sheet, "Bad/Name"))
        walk.tickAll()
        #expect(walk.repair?.canRepair == false)
        walk.repair?.perform(.rename(field.sheet, "Sales"))
        #expect(walk.repair?.questions.flatMap(\.names).map(\.typed) == ["Sales"])
        #expect(walk.repair?.questions.flatMap(\.changes).contains { $0.after == .content("Sales") } == true)
        try walk.start()
        await walk.repair?.task?.value
        // the consent was to a list with this very name
        #expect(walk.repair?.book != nil)
        await walk.model?.settle()
        let copy = try await walk.save()
        let workbook = String(
            decoding: try #require(try await unpackedParts(copy)["xl/workbook.xml"]), as: UTF8.self)
        #expect(workbook.contains("name=\"Sales\""))
        await walk.finish()
    }

    // MARK: What goes wrong at the second write

    @Test func theOriginalIsNeverTheTarget() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx")
        let before = try sha(walk.file)
        try await walk.makeCorrected()
        let link = walk.folder.url.appending(path: "link.xlsx")
        try FileManager.default.linkItem(at: walk.file, to: link)
        for target in [walk.file, link] {
            _ = try await walk.save(to: target)
            #expect(try stopped(walk).reason == Localizer(language: .en).t(.optimizeFailureTargetIsSource))
            try walk.press(.chooseTargetAgain)
            walk.model?.backToPlan()
            // the core says the same, if the screen does not
            let book = try #require(walk.repair?.book)
            await #expect(throws: ExecutionError.targetIsSource) {
                try await book.optimization.execute(
                    [], granted: [], to: .replacementDirectory(target), requireSaving: false,
                    progress: NoProgress())
            }
        }
        #expect(try sha(walk.file) == before && walk.correctedFiles.count == 1)
        // nothing is lost: the same corrected file is saved elsewhere
        let copy = try await walk.save(to: walk.folder.url.appending(path: "good.xlsx"))
        #expect(FileManager.default.fileExists(atPath: copy.path))
        await walk.finish()
    }

    @Test func aBookThatChangedIsOpenedAgain() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx")
        try await walk.makeCorrected()
        let other = try Data(contentsOf: AnalysisFixtures.url("REPAIR-001/pos_merge_repeated.xlsx"))
        try other.write(to: walk.file, options: .atomic)
        let copy = try await walk.save()
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try stopped(walk).reason == Localizer(language: .en).t(.optimizeFailureSourceChanged))
        #expect(try walk.root().shown.chrome.primary?.action == .reopen)
        let first = walk.repair
        try walk.press(.reopen)
        await walk.session?.task?.value
        await first?.task?.value
        await walk.repair?.task?.value
        #expect(walk.repair !== first && walk.repair?.questions.count == 1 && walk.correctedFiles.isEmpty)
        await walk.finish()
    }

    /// The system emptied its temporary folder: not a word about the original, and the same answers repair again.
    @Test(arguments: [ViewMode.simple, .advanced]) func aCorrectedFileThatIsGoneIsMadeAgain(mode: ViewMode)
        async throws
    {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx", mode: mode)
        try await walk.makeCorrected()
        try FileManager.default.removeItem(at: try #require(walk.correctedFiles.first))
        let copy = try await walk.save()
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        guard case .failed(.repairedFileGone)? = walk.model?.phase else {
            Issue.record("\(String(describing: walk.model?.phase))")
            return
        }
        if mode == .simple {
            #expect(try stopped(walk).reason == Localizer(language: .en).t(.optimizeFailureRepairedGone))
            let button = try #require(try walk.root().shown.chrome.primary)
            #expect(button.title == Localizer(language: .en).t(.repairStart))
            try walk.press(button.action)
        } else {
            walk.model?.backToPlan()
        }
        #expect(walk.repair?.canRepair == true && walk.repair?.book == nil && walk.model == nil)
        try await walk.makeCorrected()
        #expect(FileManager.default.fileExists(atPath: try await walk.save().path))
        await walk.finish()
    }

    /// One change of the list, and every formula that gets the new name is counted, before the tick and on the result.
    @Test func aNewSheetNameSaysHowManyPlacesChange() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_sheet_name_everywhere.xlsx")
        guard case .choosing(let proposal)? = walk.repair?.state else {
            Issue.record("\(String(describing: walk.repair?.state))")
            return
        }
        let count = try #require(proposal.fixes.first { $0.kind == .longSheetName }).edits.count - 1
        let words = Localizer(language: .en).t(.repairQAlsoReferences, [.integer(Int64(count))])
        let input = try #require(walk.repair).input(fileName: "Book.xlsx", causes: [])
        guard case .choice(let choice)? = ContentPresenter(language: .en).screen(input) else {
            Issue.record("no choice")
            return
        }
        let row = try #require(choice.rows.first { $0.id == .sheetName })
        #expect(count > 5 && row.text.contains(words) && row.spoken.contains(words))
        #expect(row.list.rows.allSatisfy { ($0.note == nil) == (row.list.rows.count == 1) })
        let result = ContentPresenter(language: .en).savedPart(input).list.rows
        #expect(result.filter { $0.note == words && $0.spoken.hasSuffix(words) }.count == 1)
        await walk.finish()
    }

    /// From a finding of the report to the step of the repair, unless a cause stays.
    @Test func aFindingLeadsToTheRepair() async throws {
        for (book, isOffered) in [
            ("pos_two_causes", true), ("neg_one_cause_left", true), ("neg_floor_name", false),
        ] {
            let walk = try await RepairWalk("REPAIR-001/\(book).xlsx", mode: .advanced)
            let result = try #require(walk.session?.result)
            let rows = ReportPresenter(language: .en).screen(result).problems.filter { $0.topic == .opening }
                .flatMap(\.rows)
            #expect(!rows.isEmpty && rows.allSatisfy { $0.isRepairable == isOffered }, "\(book)")
            // the list of fixes knows what the report cannot
            #expect(RepairOffer.isClosed(try #require(walk.repair).state) == book.hasPrefix("neg"), "\(book)")
            await walk.finish()
        }
    }

    private func stopped(_ walk: RepairWalk) throws -> SimpleStopped {
        guard case .copy(.stopped(let stopped)) = try walk.root().shown.screen else {
            Issue.record("\(try walk.root().shown.screen)")
            throw ExportError.noReport
        }
        return stopped
    }

    // MARK: The corrected file goes

    @Test(arguments: ["open", "close", "window", "free", "quit"]) func nothingIsLeft(way: String) async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx")
        try await walk.makeCorrected()
        #expect(walk.correctedFiles.count == 1)
        let repair = try #require(walk.repair)
        switch way {
        case "open": walk.session?.open([AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx")])
        case "close": walk.session?.close()
        case "window": await hostedWindow(try #require(walk.session)).close()
        case "free": walk.session = nil
        default: #expect(await QuitGuard.shared.prepareToQuit(among: [], repairs: [repair]) { false })
        }
        await walk.session?.task?.value
        await repair.task?.value
        #expect(walk.correctedFiles.isEmpty)
        await walk.finish()
    }

    @Test func anotherRepairTakesThePlaceOfTheFile() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_sheet_name_macro.xlsm")
        try await walk.makeCorrected()
        let first = walk.correctedFiles
        try walk.press(.back)
        let field = try #require(walk.repair?.questions.flatMap(\.names).first)
        walk.repair?.perform(.rename(field.sheet, "Sales"))
        try await walk.makeCorrected()
        #expect(first.count == 1 && walk.correctedFiles.count == 1 && walk.correctedFiles != first)
        await walk.finish()
        #expect(walk.correctedFiles.isEmpty)
    }

    @Test func aCancelledRepairLeavesNothingAndMayBeRepeated() async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx")
        try walk.start()
        try walk.press(.cancelWrite)
        await walk.repair?.task?.value
        #expect(walk.repair?.wasCancelled == true && walk.model == nil && walk.correctedFiles.isEmpty)
        try await walk.makeCorrected()
        let copy = try await walk.save()
        #expect(FileManager.default.fileExists(atPath: copy.path))
        await walk.finish()
    }

    /// At once after the cancel, wherever the first repair has come to: the second waits for its end and has its own file.
    @Test(arguments: [0, 5, 20, 60]) func aCancelledRepairIsRepeatedAtOnce(milliseconds: Int) async throws {
        let walk = try await RepairWalk("REPAIR-001/pos_two_causes.xlsx")
        try walk.start()
        try await Task.sleep(for: .milliseconds(milliseconds))
        walk.repair?.cancel()
        // when the first one was quicker, this is only its answer again
        walk.repair?.repair()
        await walk.repair?.task?.value
        guard case .repaired? = walk.repair?.state else {
            Issue.record("\(String(describing: walk.repair?.state))")
            return
        }
        #expect(walk.correctedFiles.count == 1 && walk.repair?.book != nil)
        await walk.finish()
        #expect(walk.correctedFiles.isEmpty)
    }

    // MARK: The window lives

    /// Making the questions of a long list takes seconds in a debug build: the main actor must not wait for it.
    @Test func aLongListDoesNotHoldTheWindow() async throws {
        let one = try #require(
            RepairSamples.many.fixes.first { $0.before != nil && $0.after != nil && $0.input == nil })
        let fixes = (0..<100_000).map { index in
            ContentFix(
                id: FixID(one.kind, index), place: one.place, before: one.before, after: one.after, loss: one.loss,
                edits: [])
        }
        let list = ContentProposal(fixes: fixes, leftovers: [])
        let model = ContentModel(repairing: StubRepair { _ in list }, hasMacros: false, isSigned: false)
        let clock = ContinuousClock()
        let start = clock.now
        var (longest, last) = (Duration.zero, start)
        while case .listing = model.state {
            try await Task.sleep(for: .milliseconds(2))
            longest = max(longest, clock.now - last)
            last = clock.now
        }
        let whole = clock.now - start
        #expect(model.questions.first?.changes.count == fixes.count)
        #expect(longest < whole / 2, "\(longest) of \(whole)")
        model.shutDown()
    }

    /// The work of the core is not on the main actor either.
    @Test func theRepairRunsOffTheMainThread() async throws {
        let file = AnalysisFixtures.url("REPAIR-001/pos_two_causes.xlsx")
        let opened = try #require(try await RunnerService().run(file, progress: { _ in }).preflight)
        let repairing = try #require(AnalysisSession.repairSession(opened, file, .repair))
        let proposal = try await repairing.proposal(ContentAnswers())
        let watch = ThreadWatch()
        _ = try await repairing.repair(
            ContentAnswers(), accepted: Set(proposal.consents().map(\.kind)), granted: [], progress: watch)
        await repairing.discard()
        let seen = watch.seen.withLock { $0 }
        #expect(!seen.isEmpty && !seen.contains(true))
    }
}

private final class ThreadWatch: RepairProgressReceiver {
    let seen = Mutex<[Bool]>([])
    func report(_ progress: RepairProgress) { seen.withLock { $0.append(Thread.isMainThread) } }
}

private struct NoProgress: ExecutionProgress {
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {}
}
