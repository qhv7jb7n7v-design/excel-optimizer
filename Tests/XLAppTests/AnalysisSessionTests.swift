import Foundation
import Testing
import XLCore
import XLModules

@testable import XLApp

private let first = URL(filePath: "/nowhere/first.xlsx")
private let second = URL(filePath: "/nowhere/second.xlsx")
private let moduleOne = ModuleID(rawValue: "M-1")
private let moduleTwo = ModuleID(rawValue: "M-2")

private struct BrokenReport: AnalyzerReport {
    static let schemaVersion = 1
}

private struct BrokenAnalyzer: Analyzer {
    struct Failure: Error {}

    let id = ModuleID(rawValue: "Z-99")

    func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<BrokenReport> {
        throw Failure()
    }
}

@MainActor
@Suite struct AnalysisSessionTests {
    /// The disk is asked off the main actor first; the progress then names the file as the disk knows it.
    @Test func theProgressNamesTheFileAndItsSizeWhileTheAnalysisRuns() async throws {
        let file = AnalysisFixtures.url("A-02/pos_charts.xlsx")
        let size = try Data(contentsOf: file).count
        let latch = Latch()
        let service = StubService { file, _ in
            await latch.wait()
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .ru, access: Recorder().access)

        session.open([file])
        #expect(try await until { session.progress != nil })
        #expect(session.progress?.fileName == "pos_charts.xlsx")
        #expect(session.progress?.fileSize == Int64(size))
        #expect(session.progress?.stage == .checkingFormat)
        await latch.open()
        await session.task?.value
        #expect(session.result != nil)
    }

    @Test func aSupportedFileGivesAReportOfEveryModuleAndStaysAsItWas() async throws {
        let file = AnalysisFixtures.url("A-02/pos_charts.xlsx")
        let before = try Data(contentsOf: file)
        let session = AnalysisSession(language: .ru)

        session.open([file])
        await session.task?.value

        let result = try #require(session.result)
        #expect(result.file.name.value == "pos_charts.xlsx")
        #expect(result.snapshot.policy.displayVerdict == .supported)
        #expect(result.snapshot.modules.map(\.module) == RunnerService().modules)
        #expect(result.snapshot.modules.allSatisfy { $0.status == .completed })
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func aRefusedFileGivesAReportWithoutModules() async throws {
        let session = AnalysisSession(language: .en)

        session.open([AnalysisFixtures.url("F-01/neg_random.xlsx")])
        await session.task?.value

        let result = try #require(session.result)
        #expect(!result.snapshot.policy.canAnalyze)
        #expect(result.snapshot.modules.isEmpty)
    }

    @Test func aMissingFileGivesAReportOfPreflight() async throws {
        let session = AnalysisSession(language: .en)

        session.open([first])
        #expect(session.progress?.fileSize == nil)
        await session.task?.value

        let result = try #require(session.result)
        #expect(result.snapshot.policy.displayVerdict == .unsupported)
    }

    @Test func aFailedModuleIsPartOfTheReport() async throws {
        let service = RunnerService(analyzers: ModuleCatalog.release01 + [BrokenAnalyzer()])
        let session = AnalysisSession(service: service, language: .en)

        session.open([AnalysisFixtures.url("A-02/pos_charts.xlsx")])
        await session.task?.value

        let modules = try #require(session.result).snapshot.modules
        #expect(modules.count == ModuleCatalog.release01.count + 1)
        let broken = try #require(modules.first { $0.module.rawValue == "Z-99" })
        #expect(broken.report == nil)
        guard case .failed = broken.status else {
            Issue.record("the broken module is not failed")
            return
        }
        #expect(modules.filter { $0.status == .completed }.count == ModuleCatalog.release01.count)
    }

    @Test func anErrorOfTheServiceGivesANotice() async {
        let session = AnalysisSession(
            service: StubService { _, _ in throw CocoaError(.fileReadUnknown) }, language: .en)

        session.open([first])
        await session.task?.value

        #expect(session.notice == .analysisFailed)
    }

    @Test func theEventsOfARunMoveTheStage() async throws {
        let halfway = Latch()
        let end = Latch()
        let service = StubService { file, progress in
            progress(.preflightFinished(.supported))
            progress(.moduleStarted(moduleOne))
            progress(.moduleStarted(moduleTwo))
            await halfway.wait()
            progress(.moduleFinished(moduleOne, .completed))
            await end.wait()
            progress(.moduleFinished(moduleTwo, .completed))
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .en)

        session.open([first])
        #expect(try await until { session.progress?.verdict == .supported })
        #expect(session.progress?.stage == .module(moduleOne, number: 1, total: 2))
        await halfway.open()
        #expect(try await until { session.progress?.stage == .module(moduleTwo, number: 2, total: 2) })
        await end.open()
        await session.task?.value

        #expect(session.result?.file.name.value == "first.xlsx")
    }

    @Test func cancelGoesBackToTheStartAndNoReportAppears() async throws {
        let latch = Latch()
        let recorder = Recorder()
        let service = StubService { file, _ in
            await latch.wait()
            recorder.add("cancelled \(Task.isCancelled)")
            // as a module that does not look at cancellation
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .en, access: recorder.access)

        session.open([first])
        #expect(try await until { session.progress != nil })  // the disk answered, the analysis runs
        let task = session.task
        session.cancel()
        #expect(session.isEmpty)
        await latch.open()
        await task?.value

        #expect(session.isEmpty)
        #expect(recorder.all == ["start first.xlsx", "cancelled true", "stop first.xlsx"])
    }

    @Test func aCancellationFromTheServiceGoesBackToTheStart() async {
        let session = AnalysisSession(service: StubService { _, _ in throw CancellationError() }, language: .en)

        session.open([first])
        await session.task?.value

        #expect(session.isEmpty)
    }

    /// The second file is opened before the first one is done, and they finish in either order. The first one
    /// sends events and a result all the same.
    @Test(arguments: [true, false])
    func onlyTheSecondOfTwoRunsIsShown(firstEndsFirst: Bool) async throws {
        let latches = [first.lastPathComponent: Latch(), second.lastPathComponent: Latch()]
        let service = StubService { file, progress in
            await latches[file.lastPathComponent]?.wait()
            if file.lastPathComponent == "first.xlsx" {
                progress(.preflightFinished(.corrupted))
                progress(.moduleFinished(moduleOne, .completed))
            }
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .en)

        session.open([first])
        let older = session.task
        session.open([second])
        let newer = session.task
        if firstEndsFirst {
            await latches["first.xlsx"]?.open()
            await older?.value
            let progress = try #require(session.progress)
            #expect(progress.fileName == "second.xlsx")
            #expect(progress.verdict == nil)
            #expect(progress.finished.isEmpty)
            await latches["second.xlsx"]?.open()
            await newer?.value
        } else {
            await latches["second.xlsx"]?.open()
            await newer?.value
            await latches["first.xlsx"]?.open()
            await older?.value
        }

        #expect(session.result?.file.name.value == "second.xlsx")
    }

    @Test func twoRunsOfTheRealServiceShowTheSecondFile() async throws {
        let session = AnalysisSession(language: .en)

        session.open([AnalysisFixtures.url("A-02/pos_charts.xlsx")])
        let older = session.task
        session.open([AnalysisFixtures.url("F-01/pos_xlsx_minimal.xlsx")])
        await older?.value
        await session.task?.value

        #expect(session.result?.file.name.value == "pos_xlsx_minimal.xlsx")
    }

    @Test func anErrorOfAnOlderRunDoesNotReplaceTheNewOne() async {
        let latch = Latch()
        let service = StubService { file, _ in
            if file.lastPathComponent == "first.xlsx" {
                await latch.wait()
                throw CocoaError(.fileReadUnknown)
            }
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .en)

        session.open([first])
        let older = session.task
        session.open([second])
        await session.task?.value
        await latch.open()
        await older?.value

        #expect(session.result?.file.name.value == "second.xlsx")
    }

    @Test func ofSeveralFilesOnlyTheFirstIsOpened() async {
        let recorder = Recorder()
        let service = StubService { file, _ in stubResult(file.lastPathComponent) }
        let session = AnalysisSession(service: service, language: .en, access: recorder.access)

        session.open([first, second, second])
        await session.task?.value

        #expect(session.result?.file.name.value == "first.xlsx")
        #expect(session.openedFirstOf == 3)
        #expect(recorder.all == ["start first.xlsx", "stop first.xlsx"])

        session.open([second])
        await session.task?.value
        #expect(session.openedFirstOf == nil)
    }

    @Test func aFolderIsRefused() async {
        let recorder = Recorder()
        let service = StubService { _, _ in
            recorder.add("run")
            return stubResult("never")
        }
        let session = AnalysisSession(service: service, language: .en, access: recorder.access)

        session.open([AnalysisFixtures.url("F-01"), first])
        await session.task?.value

        #expect(session.notice == .folder)
        #expect(session.openedFirstOf == nil)
        #expect(recorder.all == ["start F-01", "stop F-01"])
        session.cancel()
        #expect(session.isEmpty)
    }

    @Test func aFolderOverAReportLeavesTheReport() async throws {
        let session = AnalysisSession(
            service: StubService { file, _ in stubResult(file.lastPathComponent) }, language: .en)
        session.open([first])
        await session.task?.value

        session.open([AnalysisFixtures.url("F-01")])
        await session.task?.value

        #expect(session.result?.file.name.value == "first.xlsx")
        #expect(session.refused == .folder)
        session.open([second])
        await session.task?.value
        #expect(session.refused == nil)
        #expect(session.result?.file.name.value == "second.xlsx")
    }

    @Test func aFolderOverARunningAnalysisDoesNotStopIt() async throws {
        let latch = Latch()
        let service = StubService { file, _ in
            await latch.wait()
            return stubResult(file.lastPathComponent)
        }
        let session = AnalysisSession(service: service, language: .en)
        session.open([first])
        #expect(try await until { session.progress != nil })

        session.open([AnalysisFixtures.url("F-01")])
        #expect(try await until { session.refused == .folder })
        await latch.open()
        #expect(try await until { session.result != nil })

        #expect(session.result?.file.name.value == "first.xlsx")
    }

    @Test func aURLThatIsNotAFileIsRefused() throws {
        let session = AnalysisSession(language: .en)

        session.open([try #require(URL(string: "https://example.invalid/book.xlsx"))])

        #expect(session.notice == .notAFile)
        #expect(session.task == nil)
    }

    @Test func nothingToOpenAndNothingToCancelChangeNothing() async {
        let session = AnalysisSession(
            service: StubService { file, _ in stubResult(file.lastPathComponent) }, language: .en)

        session.open([])
        session.cancel()
        #expect(session.isEmpty)

        session.open([first])
        await session.task?.value
        session.open([])
        session.cancel()
        #expect(session.result != nil)
    }

    @Test func closeGoesBackToTheEmptyWindow() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let recorder = Recorder()
        let session = AnalysisSession(service: RunnerService(), language: .en, access: recorder.access)
        session.close()
        #expect(session.isEmpty)

        session.open([try folder.copy("META-001/pos_printer_settings.xlsx")])
        await session.task?.value
        let model = try #require(session.optimization)
        await model.settle()
        model.requestSave()
        #expect(model.isChoosing)
        session.close()  // at the panel nothing is closed
        #expect(session.optimization === model && session.result != nil)
        #expect(recorder.all.count == 1)

        model.backToPlan()
        session.close()
        #expect(session.isEmpty && session.optimization == nil)
        #expect(session.source == nil && session.sourceURL == nil && session.copyTarget == nil)
        #expect(!model.canSave, "whoever still holds the model cannot save with it")
        #expect(recorder.all == ["start pos_printer_settings.xlsx", "stop pos_printer_settings.xlsx"])
    }

    @Test func closeWaitsForAWrite() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let session = AnalysisSession(language: .en)
        session.open([try folder.copy("META-001/pos_printer_settings.xlsx")])
        await session.task?.value
        let model = try #require(session.optimization)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        try #require(model.isWriting)
        session.close()
        #expect(session.optimization === model && model.isWriting)
        await model.writeTask?.value
        #expect(FileManager.default.fileExists(atPath: folder.url.appending(path: "copy.xlsx").path))
        session.close()
        #expect(session.isEmpty)
    }

    /// A report on the screen and the next file still being looked at: neither stays.
    @Test func closeForgetsAFileOnItsWay() async throws {
        let recorder = Recorder()
        let service = StubService { file, _ in stubResult(file.lastPathComponent) }
        let session = AnalysisSession(service: service, language: .en, access: recorder.access)
        session.open([first])
        await session.task?.value
        session.open([second])
        let task = session.task
        session.close()
        await task?.value
        #expect(session.isEmpty && session.opening == nil)
        #expect(
            recorder.all.sorted() == ["start first.xlsx", "start second.xlsx", "stop first.xlsx", "stop second.xlsx"])
    }

    @Test func aSessionThatIsGoneCancelsItsRun() async throws {
        let latch = Latch()
        let recorder = Recorder()
        let service = StubService { file, _ in
            await latch.wait()
            recorder.add("cancelled \(Task.isCancelled)")
            return stubResult(file.lastPathComponent)
        }
        var session: AnalysisSession? = AnalysisSession(service: service, language: .en)
        session?.open([first])
        #expect(try await until { session?.progress != nil })
        let task = session?.task

        session = nil
        await latch.open()
        await task?.value

        #expect(recorder.all == ["cancelled true"])
    }
}
