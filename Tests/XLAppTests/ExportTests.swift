import Crypto
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
import XLCore
import XLModules
import XLReport

@testable import XLApp
@testable import xlopt

private let linked = "A-02/pos_external_links.xlsx"
private let plain = "A-01/pos_minimal.xlsx"

private func analyzed(_ url: URL) async throws -> AnalysisResult {
    try await RunnerService().run(url) { _ in }
}

private func text(_ file: ReportFile) -> String {
    String(decoding: file.data, as: UTF8.self)
}

/// What `xlopt analyze` writes to standard output.
private func cli(_ fixture: String, _ kind: ExportKind, _ language: ReportLanguage) async -> String {
    let arguments = [
        "analyze", AnalysisFixtures.url(fixture).path, "--format", kind.fileExtension, "--lang", language.rawValue,
    ]
    let outcome = await CommandLineInterface.run(arguments: arguments, environment: [:])
    return String(decoding: outcome.output, as: UTF8.self)
}

/// Hashes are 16 hex digits and nothing else in quotes or back ticks is.
private func withoutHashes(_ report: String) -> String {
    report.replacing(/\b[0-9a-f]{16}\b/, with: "<hash>")
}

private func hashes(_ report: String) -> Set<Substring> {
    Set(report.matches(of: /\b[0-9a-f]{16}\b/).map(\.output))
}

@Suite struct ExportTests {
    /// No address, no hash: the bytes are those of the CLI, whatever the key.
    @Test(arguments: ExportKind.allCases, ReportLanguage.allCases)
    func sameBytesAsTheCommandLine(kind: ExportKind, language: ReportLanguage) async throws {
        let result = try await analyzed(AnalysisFixtures.url(plain))
        let exported = try ReportExporter.file(result, as: kind, language: language)
        #expect(await cli(plain, kind, language) == text(exported))
    }

    /// With addresses only the hashes differ, since the CLI draws a key of its own.
    @Test(arguments: ExportKind.allCases, ReportLanguage.allCases)
    func onlyTheHashesDifferFromTheCommandLine(kind: ExportKind, language: ReportLanguage) async throws {
        let result = try await analyzed(AnalysisFixtures.url(linked))
        let exported = text(try ReportExporter.file(result, as: kind, language: language))
        let written = await cli(linked, kind, language)
        #expect(!hashes(exported).isEmpty)
        #expect(withoutHashes(written) == withoutHashes(exported))
    }

    @Test(arguments: ExportKind.allCases)
    func aFixedKeyGivesFixedBytes(kind: ExportKind) async throws {
        let result = try await analyzed(AnalysisFixtures.url(linked))
        let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let first = try ReportExporter.file(result, as: kind, language: .ru, redaction: redaction)
        let second = try ReportExporter.file(result, as: kind, language: .ru, redaction: redaction)
        #expect(first.data == second.data)
    }

    @MainActor @Test(arguments: ExportKind.allCases)
    func everyExportHasANewKey(kind: ExportKind) async throws {
        let session = AnalysisSession(language: .en)
        session.open([AnalysisFixtures.url(linked)])
        await session.task?.value
        let first = hashes(text(try session.export(kind)))
        let second = hashes(text(try session.export(kind)))
        #expect(!first.isEmpty)
        #expect(first.count == second.count)
        #expect(first.isDisjoint(with: second))
    }

    @MainActor @Test func thereIsNothingToExportWithoutAReport() {
        let session = AnalysisSession(language: .en)
        #expect(throws: ExportError.noReport) { try session.export(.json) }
    }

    @MainActor @Test func theSourceStaysByteForByte() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "book.xlsx")
        try FileManager.default.copyItem(at: AnalysisFixtures.url(linked), to: source)
        let before = try Data(contentsOf: source)
        let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

        let session = AnalysisSession(language: .ru)
        session.open([source])
        await session.task?.value
        for kind in ExportKind.allCases {
            #expect(try session.export(kind).defaultName == "book.report.\(kind.fileExtension)")
        }

        #expect(try Data(contentsOf: source) == before)
        let after = try URL(filePath: source.path).resourceValues(forKeys: [.contentModificationDateKey])
        #expect(after.contentModificationDate == modified)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["book.xlsx"])
    }

    /// The panel ends a name with an extension of its format, so only a source that has one could be chosen.
    @Test(arguments: [("data.json", ExportKind.json), ("DATA.JSON", .json), ("a.md", .markdown)])
    func aSourceThePanelCouldNameIsRefused(name: String, kind: ExportKind) {
        #expect(throws: ExportError.sourceExtension) {
            try ReportExporter.file(stubResult(name), as: kind, language: .en)
        }
    }

    @Test(arguments: ExportKind.allCases)
    func thePanelAddsTheExtensionOfTheFormat(kind: ExportKind) throws {
        let type = kind.contentType
        #expect(type.preferredFilenameExtension == kind.fileExtension)
        let allowed = type.tags[.filenameExtension] ?? []
        #expect(Set(allowed.map { $0.lowercased() }).subtracting(kind.panelExtensions) == [])
        for source in ["xlsx", "xlsm", "xlsb", "xltx", "xltm", "xlam", "xls"] {
            #expect(!allowed.contains(source))
        }
    }

    @Test(arguments: [
        ("book.xlsx", "book.report.json"), ("a.b.xlsm", "a.b.report.json"), ("noext", "noext.report.json"),
        (".hidden.xlsx", "hidden.report.json"), (".xlsx", "xlsx.report.json"), ("...", "report.json"),
    ])
    func defaultNames(source: String, name: String) {
        #expect(ReportExporter.defaultName(for: source, .json) == name)
    }

    @Test func aLongNameIsCutToFit() {
        let name = ReportExporter.defaultName(for: String(repeating: "ж", count: 125) + ".xlsx", .markdown)
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".report.md"))
    }

    /// A temporary folder with a workbook under `name` in it.
    private func workbook(_ name: String) throws -> (folder: URL, source: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: name)
        try FileManager.default.copyItem(at: AnalysisFixtures.url(linked), to: source)
        return (folder, source)
    }

    @MainActor private func report(of file: URL) async -> AnalysisSession {
        let session = AnalysisSession(language: .en)
        session.open([file])
        await session.task?.value
        return session
    }

    @MainActor @Test(arguments: [("data.json", ExportKind.json), ("notes.md", .markdown)])
    func aLinkDoesNotHideTheExtensionOfTheSource(name: String, kind: ExportKind) async throws {
        let (folder, source) = try workbook(name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appending(path: "book.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let session = await report(of: link)

        let error = #expect(throws: ExportError.sourceExtension) { try session.export(kind) }

        let localizer = Localizer(language: .en)
        let words = ReportWriter.failureText(try #require(error), localizer: localizer)
        #expect(words.contains(localizer.string("ui.export.sourceExtension")))
        #expect(!words.contains("ui."))
    }

    @MainActor @Test(arguments: [false, true])
    func aTargetThatIsTheSourceIsNotWritten(isHardLink: Bool) async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: source)
        let target = folder.appending(path: "book.json")
        if isHardLink {
            try FileManager.default.linkItem(at: source, to: target)
        } else {
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: source)
        }
        let session = await report(of: source)
        let file = try session.export(.json)

        let error = #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: target) }

        let words = ReportWriter.failureText(try #require(error), localizer: Localizer(language: .ru))
        #expect(!words.contains("ui."))
        #expect(try Data(contentsOf: source) == before)
        #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: source) }
        #expect(try Data(contentsOf: source) == before)
    }

    /// The source was saved anew after the analysis, so it is another file on the disk now.
    @MainActor @Test func aLinkToAWorkbookIsNotWritten() async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = await report(of: source)
        let file = try session.export(.json)
        let saved = Data("saved again".utf8)
        try saved.write(to: source, options: .atomic)
        let target = folder.appending(path: "book.json")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: source)

        #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: target) }

        #expect(try Data(contentsOf: source) == saved)
    }

    @MainActor @Test
    func theWriteOffTheMainActorGivesTheSameBytesAndTheSameRefusal() async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = await report(of: source)
        let file = try session.export(.json)
        let target = folder.appending(path: file.defaultName)

        try await ReportWriter.writeOffMain(file, to: target)
        #expect(try Data(contentsOf: target) == file.data)

        let before = try Data(contentsOf: source)
        await #expect(throws: ExportError.protectedTarget) { try await ReportWriter.writeOffMain(file, to: source) }
        #expect(try Data(contentsOf: source) == before)
    }

    @MainActor @Test(arguments: ExportKind.allCases)
    func anOrdinaryTargetGetsTheBytesOfTheReport(kind: ExportKind) async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = await report(of: source)
        let file = try session.export(kind)
        let target = folder.appending(path: file.defaultName)

        try ReportWriter.write(file, to: target)
        try ReportWriter.write(file, to: target)  // the panel asked to replace

        #expect(try Data(contentsOf: target) == file.data)
    }

    /// The report holds the names of the sheets. A file it replaces may be more closed than the workbook.
    @MainActor @Test(arguments: [(0o600, nil), (0o600, 0o644), (0o644, 0o600), (0o644, nil)] as [(Int, Int?)])
    func theReportIsNoMoreOpenThanTheWorkbook(book: Int, replaced: Int?) async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        func set(_ mode: Int, _ url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try set(book, source)
        let file = try await report(of: source).export(.json)
        let target = folder.appending(path: file.defaultName)
        if let replaced {
            try Data("old".utf8).write(to: target)
            try set(replaced, target)
        }

        try ReportWriter.write(file, to: target)

        let mode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
        #expect(mode == book & (replaced ?? 0o666))
        #expect(try Data(contentsOf: target) == file.data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    /// The link stays a link, and the file behind it gets the report.
    @MainActor @Test func aLinkToAnotherReportStays() async throws {
        let (folder, source) = try workbook("book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await report(of: source).export(.json)
        let (old, link) = (folder.appending(path: "old.json"), folder.appending(path: "link.json"))
        try Data("old".utf8).write(to: old)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        try ReportWriter.write(file, to: link)
        #expect(try Data(contentsOf: old) == file.data)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == old.path)
    }
}

// MARK: - the report of an optimization

/// A fixture copied to a folder of its own, its copy saved by the App with `operations` added to the default ones.
@MainActor private func optimized(
    _ fixture: String, adding operations: [String], language: ReportLanguage
) async throws -> (session: AnalysisSession, folder: Workfolder, source: URL, copy: URL) {
    let folder = try Workfolder()
    let source = try folder.copy(fixture)
    let session = AnalysisSession(language: language)
    session.open([source])
    await session.task?.value
    let model = try #require(session.optimization)
    await model.settle()
    for id in operations {
        model.toggle(try #require(model.id(id)))
        await model.settle()
    }
    let copy = folder.url.appending(path: "copy." + source.pathExtension)
    model.requestSave()
    if case .confirming(let required) = model.phase { model.confirm(Set(required)) }
    model.save(to: copy)
    await model.writeTask?.value
    return (session, folder, source, copy)
}

@MainActor @Suite(.serialized) struct OptimizationExportTests {
    /// The report of the App is the one `xlopt optimize --report` writes for the same book and choice.
    @Test(
        arguments: [
            ("RANGE-002/pos_row_style.xlsx", ["RANGE-002"]), ("RANGE-001/neg_cell_indirect.xlsx", []),
            ("RANGE-003/pos_fragments.xlsx", ["RANGE-003"]),
        ], ExportKind.allCases)
    func theSameAsTheCommandLine(book: (path: String, adding: [String]), kind: ExportKind) async throws {
        let done = try await optimized(book.path, adding: book.adding, language: .ru)
        defer { done.folder.remove() }
        let exported = try done.session.exportOptimization(kind)

        guard case .result(let report) = done.session.optimization?.phase else {
            Issue.record("no result")
            return
        }
        let written = done.folder.url.appending(path: "report." + kind.fileExtension)
        var arguments = [
            "optimize", done.source.path, "--out",
            done.folder.url.appending(path: "cli." + done.source.pathExtension).path,
            "--only", report.selected.map(\.rawValue).joined(separator: ","), "--report", written.path,
            "--format", kind.fileExtension, "--lang", "ru",
        ]
        let needed = done.session.optimization?.requiredConfirmations ?? []
        if !needed.isEmpty { arguments += ["--confirm", needed.map(\.rawValue).joined(separator: ",")] }
        let outcome = await CommandLineInterface.run(arguments: arguments, environment: [:])
        #expect(outcome.exitCode == 0, "\(outcome.errors)")
        let cli = String(decoding: try Data(contentsOf: written), as: UTF8.self)
        #expect(withoutHashes(text(exported)) == withoutHashes(cli))
    }

    @Test(arguments: ExportKind.allCases)
    func neitherTheSourceNorTheCopyIsReplaced(kind: ExportKind) async throws {
        let done = try await optimized("RANGE-002/pos_row_style.xlsx", adding: ["RANGE-002"], language: .en)
        defer { done.folder.remove() }
        let file = try done.session.exportOptimization(kind)
        #expect(file.defaultName == "pos_row_style (optimization report).\(kind.fileExtension)")
        let before = (try Data(contentsOf: done.source), try Data(contentsOf: done.copy))

        for book in [done.source, done.copy] {
            #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: book) }
            // a link with the extension of the format that leads to the book
            let link = done.folder.url.appending(path: "link-\(book.deletingPathExtension().lastPathComponent)")
                .appendingPathExtension(kind.fileExtension)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: book)
            #expect(throws: ExportError.protectedTarget) { try ReportWriter.write(file, to: link) }
        }
        #expect((try Data(contentsOf: done.source), try Data(contentsOf: done.copy)) == before)

        let target = done.folder.url.appending(path: file.defaultName)
        try ReportWriter.write(file, to: target)
        #expect(try Data(contentsOf: target) == file.data)
    }

    @Test func withoutAResultThereIsNothingToSave() async throws {
        let session = AnalysisSession(language: .en)
        #expect(!session.hasOptimizationReport)
        #expect(throws: ExportError.noReport) { try session.exportOptimization(.json) }
        session.open([AnalysisFixtures.url("RANGE-002/pos_row_style.xlsx")])
        await session.task?.value
        await session.optimization?.settle()
        #expect(!session.hasOptimizationReport)
    }

    /// The screen of a result draws with the line of L2, the details of the rows and the button of the report.
    @Test(arguments: ReportLanguage.allCases)
    func theResultScreen(language: ReportLanguage) async throws {
        let done = try await optimized("RANGE-002/pos_row_style.xlsx", adding: ["RANGE-002"], language: language)
        defer { done.folder.remove() }
        let model = try #require(done.session.optimization)
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let plan = model.planScreen(source: PlanSource(name: "a.xlsx", size: 1), language: language)
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: plan)
        #expect(screen.semanticsPassed == true && screen.rows.contains { $0.detail != nil })
        #expect(OptimizeResultView.symbol(of: nil) != OptimizeResultView.symbol(of: true))

        let view = OptimizeResultView(screen: screen, toPlan: {}, toPlanLabel: "Plan", finderLabel: "Finder")
            .frame(width: 600)
        let plain = try #require(rendered(view))
        let withExport = view.environment(
            \.optimizationExport,
            OptimizationExport(localizer: Localizer(language: language), action: ReportExportAction { _ in }))
        let exporting = try #require(rendered(withExport))
        // the warning about the names adds lines of text
        #expect(exporting.height > plain.height, "\(plain.height) \(exporting.height)")
    }
}
