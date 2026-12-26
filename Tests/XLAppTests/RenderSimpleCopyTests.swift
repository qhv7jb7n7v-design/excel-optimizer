import SwiftUI
import Testing
import XLReport

@testable import XLApp

// Design 6.1, step 4: the write, the saved copy and three ways to end without one.

private enum CopyCase: String, CaseIterable {
    case writing, comparing, saved, savedMacros, difference, place, sourceChanged

    func screen(_ words: SimpleWords) -> SimpleCopyScreen {
        let title = words(.simpleCopyFailedTitle)
        switch self {
        case .writing:
            return .writing(
                SimpleWriting(
                    stage: .writing, title: words(.simpleCopyWriting), note: words(.simpleCopyReadOnly), fraction: 0.4))
        case .comparing:
            return .writing(
                SimpleWriting(
                    stage: .comparing, title: words(.simpleCopyComparing), note: words(.simpleCopyReadOnly),
                    fraction: nil))
        case .saved, .savedMacros:
            var lines = [
                SimpleLine(kind: .passed, text: words(.simpleCopyDoneValues)),
                SimpleLine(kind: .passed, text: words(.simpleCopyDoneSource)),
                SimpleLine(text: words(.optimizeResultNotExcel)),
            ]
            if self == .savedMacros { lines.append(SimpleLine(text: words(.simpleCopyDoneMacros))) }
            return .saved(
                SimpleSaved(
                    title: words(.optimizeResultTitleSaved),
                    fileName: "Quarterly_sales_and_stock_report_of_all_regions_2026_(optimized).xlsm",
                    sizes: words.sizes, lines: lines,
                    cleanup: SimplePresenter(language: words.localizer.language).cleaned(
                        Cleanup(
                            items: self == .saved
                                ? []
                                : Cleanup.Kind.allCases.enumerated().map {
                                    Cleanup.Item(
                                        kind: $0.element, removed: Int64(7 + $0.offset * 31_415),
                                        before: $0.element == .cells ? nil : Int64(76 + $0.offset * 31_500))
                                }, packed: 5_500_000)),
                    details: words.disclosure(words(.simpleCopyDoneMore))))
        case .difference:
            return .stopped(
                SimpleStopped(
                    title: title, reason: words(.simpleCopyFailedAfter, [.literal(words(.simpleQFormatTitle))]),
                    assurance: words(.simpleCopyFailedSafe) + " " + words(.simpleCopyFailedRest)))
        case .place:
            return .stopped(
                SimpleStopped(
                    title: title, reason: words(.optimizeFailureDiskFull, [.byteCount(4_000_000), .byteCount(10)]),
                    assurance: words(.simpleCopyFailedSafe),
                    details: words.disclosure(words(.simpleMore))))
        case .sourceChanged:
            return .stopped(SimpleStopped(title: title, reason: words(.optimizeFailureSourceChanged), assurance: nil))
        }
    }
}

@MainActor @Suite(.serialized) struct RenderSimpleCopyTests {
    @Test(arguments: ReportLanguage.allCases)
    func copy(language: ReportLanguage) throws {
        for state in CopyCase.allCases {
            let view = SimpleCopyView(screen: state.screen(SimpleWords(language)))
            try drawSimpleEverywhere(view, "copy-\(state.rawValue)-\(language.rawValue)")
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func savedInFull(language: ReportLanguage) throws {
        try drawSimpleEverywhere(
            SimpleCopyView(screen: CopyCase.savedMacros.screen(SimpleWords(language))),
            "copy-expanded-\(language.rawValue)", expanded: true)
    }
}
