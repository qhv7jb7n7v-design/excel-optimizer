import Foundation
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

@MainActor @Suite struct IntakeRenderTests {
    private func expectDrawn(_ view: some View, sourceLocation: SourceLocation = #_sourceLocation) {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(
                content: view.frame(width: WindowMetrics.minimumWidth, height: WindowMetrics.minimumHeight)
                    .environment(\.colorScheme, scheme))
            let image = renderer.cgImage
            #expect((image?.width ?? 0) > 0 && (image?.height ?? 0) > 0, sourceLocation: sourceLocation)
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func emptyWindowDraws(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        for notice in [nil, IntakeNotice.folder, .notAFile, .analysisFailed] {
            expectDrawn(IntakeEmptyView(localizer: localizer, notice: notice, choose: {}, dismiss: {}))
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func runningAnalysisDraws(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        var progress = AnalysisProgress(
            fileName: "book.xlsx", fileSize: 12_345_678, modules: [ModuleID(rawValue: "A-01")])
        expectDrawn(IntakeProgressView(localizer: localizer, progress: progress, cancel: {}))
        progress.apply(.preflightFinished(.supported))
        expectDrawn(IntakeProgressView(localizer: localizer, progress: progress, cancel: {}))
        expectDrawn(IntakeBanner(text: IntakeText(localizer: localizer).openedFirst(of: 3)))
    }
}

@Suite struct IntakeTextTests {
    @Test(arguments: ReportLanguage.allCases)
    func noTextIsAKey(language: ReportLanguage) {
        let text = IntakeText(localizer: Localizer(language: language))
        let modules = ["A-01", "A-02", "A-03"].map { ModuleID(rawValue: $0) }
        var strings = [IntakeNotice.folder, .notAFile, .analysisFailed].map(text.notice)
        strings += [1, 2, 5, 21].map(text.openedFirst)
        strings += [.checkingFormat, .finishing].map(text.stage)
        strings += modules.map { text.stage(.module($0, number: 1, total: 3)) }

        strings += modules.compactMap { text.stageDetail(.module($0, number: 1, total: 3)) }

        for string in strings {
            #expect(!string.contains("ui."))
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theModuleIsNamedInTheDetailOnly(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let text = IntakeText(localizer: localizer)
        let stage = AnalysisProgress.Stage.module(ModuleID(rawValue: "A-02"), number: 2, total: 3)

        #expect(text.stage(stage) == localizer.t(.analyzeLooking))
        #expect(
            text.stageDetail(stage)
                == localizer.t(.analyzeModule, [.integer(2), .integer(3), .literal(localizer.t(.moduleStructure))]))
        #expect(text.stageDetail(.checkingFormat) == nil)
        #expect(text.stageDetail(.finishing) == nil)
    }
}

/// Design 1.7 §1.3, У-6: the app opens Excel files and is never their default program.
@Suite struct DocumentTypeTests {
    @Test func everyDocumentTypeIsViewerWithoutRank() throws {
        let plist = URL(filePath: #filePath)
            .deletingLastPathComponent()  // XLAppTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()
            .appending(path: "App/Support/Info.plist")
        let data = try Data(contentsOf: plist)
        let root = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let types = try #require(root["CFBundleDocumentTypes"] as? [[String: Any]])

        for type in types {
            #expect(type["LSHandlerRank"] as? String == "None")
            #expect(type["CFBundleTypeRole"] as? String == "Viewer")
        }
        let identifiers = Set(types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })
        #expect(identifiers.count == 6)
    }
}
