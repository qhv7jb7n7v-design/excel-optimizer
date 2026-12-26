import AppKit
import SwiftUI
import Testing
import XLReport

@testable import XLApp

// Design 6.1: the screens of the steps "Findings" and "Permissions" in both languages, both themes and both
// window sizes. The screens are made by hand with the words of the catalog: the views take nothing else.

/// The words of the catalog, for the screens of these tests and of `RenderSimpleCopyTests`.
struct SimpleWords {
    let localizer: Localizer

    init(_ language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    func callAsFunction(_ key: UIKey, _ arguments: [TextArgument] = []) -> String {
        localizer.string(key.rawValue, arguments)
    }

    var sizes: SimpleSizes {
        let before = localizer.byteCount(8_400_000)
        let after = localizer.byteCount(5_100_000)
        let less = self(.simpleFoundLess, [.byteCount(3_300_000), .literal("39 %")])
        return SimpleSizes(sizes: "\(before) → \(after)", less: less, spoken: "\(before), \(after), \(less)")
    }

    func disclosure(_ title: String) -> SimpleDisclosure {
        SimpleDisclosure(
            title: title,
            items: [
                SimpleItem(
                    id: 0, title: self(.simpleQFormatTitle), text: self(.simpleQFormatText),
                    figure: "−" + localizer.byteCount(2_900_000)),
                SimpleItem(id: 1, title: self(.simplePartService)),
            ])
    }
}

/// The view in a window that is never shown. It fails when something is wider than the window; what is taller has
/// to scroll. With XLOPT_SIMPLE_SNAPSHOTS=<folder> the window is written there, and the whole page beside it.
@discardableResult
@MainActor func drawSimple(
    _ view: some View, _ name: String, size: CGSize, dark: Bool, expanded: Bool = false,
    sourceLocation: SourceLocation = #_sourceLocation
) throws -> (picture: Data, pageHeight: CGFloat) {
    let shown = view.environment(\.opensSimpleDisclosures, expanded).background(Color(.windowBackgroundColor))
    let host = NSHostingView(rootView: shown)
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setContentSize(size)

    let height = try #require(settledScroller(in: host)?.documentView, sourceLocation: sourceLocation).frame.height
    let picture = try png(of: host, name)
    let scroll = try #require(settledScroller(in: host), sourceLocation: sourceLocation)
    let page = try #require(scroll.documentView, sourceLocation: sourceLocation)
    #expect(page.frame.width <= scroll.contentSize.width + 0.5, "\(name) is cut", sourceLocation: sourceLocation)
    if height > size.height {
        window.setContentSize(CGSize(width: size.width, height: height))
        _ = try png(of: host, "\(name)-whole")
    }
    return (picture, height)
}

@MainActor private func settledScroller(in view: NSView) -> NSScrollView? {
    view.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    return scroller(in: view)
}

@MainActor private func scroller(in view: NSView) -> NSScrollView? {
    (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scroller(in: $0) }.first
}

@MainActor func png(of view: NSView, _ name: String) throws -> Data {
    view.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: picture)
    let data = try #require(picture.representation(using: .png, properties: [:]))
    if let folder = ProcessInfo.processInfo.environment["XLOPT_SIMPLE_SNAPSHOTS"] {
        try data.write(to: URL(filePath: folder).appending(path: "\(name).png"))
    }
    return data
}

/// The smallest window of the app and a large one.
let simpleSizes = [
    CGSize(width: WindowMetrics.minimumWidth, height: WindowMetrics.minimumHeight), CGSize(width: 1000, height: 700),
]

/// Both sizes and both themes. A width of half the smallest window stands for large text: macOS has no setting a
/// render can turn on.
@MainActor func drawSimpleEverywhere(
    _ view: some View, _ name: String, expanded: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let narrow = CGSize(width: WindowMetrics.minimumWidth / 2, height: WindowMetrics.minimumHeight)
    for size in simpleSizes + [narrow] {
        let pictures = try [false, true].map { dark in
            try drawSimple(
                view, "\(name)-\(Int(size.width))-\(dark ? "dark" : "light")", size: size, dark: dark,
                expanded: expanded, sourceLocation: sourceLocation
            ).picture
        }
        #expect(pictures[0] != pictures[1], "the theme changes nothing", sourceLocation: sourceLocation)
    }
}

private enum FoundCase: String, CaseIterable {
    case loading, ordinary, macros, mayNotOpenFixable, mayNotOpenAsIs, refining, compact, refused, noPlan

    func screen(_ words: SimpleWords) -> SimpleFoundScreen {
        let lead = words(
            .simpleFoundWillLead,
            [
                .literal(
                    [UIKey.simplePartCells, .simplePartStyles, .simplePartService].map { words($0) }.joined(
                        separator: ", "))
            ])
        var lines = [SimpleLine(text: lead), SimpleLine(text: words(.simpleFoundKeep))]
        let details = [
            words.disclosure(words(.simpleFoundWhatExactly)),
            words.disclosure(words(.simpleFoundWhatWrong, [.integer(2)])),
        ]
        switch self {
        case .loading:
            return SimpleFoundScreen(title: words(.optimizeLoading), lines: [])
        case .compact:
            return SimpleFoundScreen(
                title: words(.simpleCompactTitle), lines: [SimpleLine(text: words(.simpleCompactText))])
        case .refused:
            return SimpleFoundScreen(
                title: words(.simpleRefusedTitle), lines: [SimpleLine(text: words(.simpleRefusedLegacyXls))])
        case .noPlan:
            return SimpleFoundScreen(
                title: words(.simpleRefusedTitle), lines: [SimpleLine(text: words(.simpleRefusedAnalysisOnly))])
        case .ordinary:
            break
        case .macros:
            lines.append(SimpleLine(text: words(.simpleFoundMacros)))
            lines.append(SimpleLine(text: words(.simpleFoundNoQuestionsLittle)))
        case .mayNotOpenFixable, .mayNotOpenAsIs:
            let isFixable = self == .mayNotOpenFixable
            if !isFixable { lines.append(SimpleLine(text: words(.simpleFoundMacros))) }
            // not words of a reason, but as long
            let reasons = [
                SimpleItem(id: 0, title: words(.simpleQNamesText), text: words(.simpleQNamesFormulas)),
                SimpleItem(id: 1, title: words(.simpleQFormatText), text: words(.simpleQMacrosText)),
            ]
            let more = SimpleDisclosure(title: words(.simpleFoundMayNotOpenMore, [.integer(2)]), items: reasons)
            return SimpleFoundScreen(
                title: words(.simpleFoundMayNotOpenTitle),
                opening: SimpleOpening(
                    reasons: reasons, more: isFixable ? nil : more,
                    outcome: isFixable
                        ? words(.simpleFoundMayNotOpenFixable) : words.localizer.string("problem.opening.note")),
                sizeTitle: words(.simpleFoundTitle), sizes: words.sizes, lines: lines, details: details)
        case .refining:
            var sizes = words.sizes
            sizes.status = words(.optimizeLoading)
            return SimpleFoundScreen(title: words(.simpleFoundTitle), sizes: sizes, lines: lines)
        }
        return SimpleFoundScreen(title: words(.simpleFoundTitle), sizes: words.sizes, lines: lines, details: details)
    }
}

private enum PermissionsCase: String, CaseIterable {
    case fourQuestions, signed, signatureHint, signedOnly, fromAdvanced

    func screen(_ words: SimpleWords) -> SimplePermissionsScreen {
        func row(
            _ id: String, _ title: String, _ text: String, bytes: Int64? = 900_000, isOn: Bool = false,
            isRequired: Bool = false
        ) -> SimpleQuestionRow {
            let figure = bytes.map { "−" + words.localizer.byteCount($0) }
            return SimpleQuestionRow(
                id: id, title: title, text: text, figure: figure, isOn: isOn, isRequired: isRequired,
                spoken: [title, text, figure].compactMap { $0 }.joined(separator: ", "))
        }
        let signature = row(
            "signature", words(.simpleQSignedTitle), words(.simpleQSignedText), bytes: nil, isRequired: true)
        let own = [
            row(
                "names", words(.simpleQNamesTitleWithLinks, [.integer(14), .integer(2)]),
                words(.simpleQNamesText) + " " + words(.simpleQNamesFixes), bytes: 20_000),
            row(
                "futureFormat", words(.simpleQFormatTitle),
                words(.simpleQFormatText) + " " + words(.simpleQFormatMacros), isOn: true),
            row("rules", words(.optimizeOpRange003Title), words(.simpleQRulesText), bytes: 100_000),
            row("printer", words(.simpleQPrinterTitle, [.integer(3)]), words(.simpleQPrinterText), bytes: nil),
        ]
        let rest = SimpleDisclosure(
            title: words(.simpleMore),
            items: [SimpleItem(id: 0, title: words(.simplePermMoreAdvanced, [.byteCount(400_000)]))])
        let title = words(.simplePermTitle)
        let hint = words(.simplePermHint)
        switch self {
        case .fourQuestions:
            return SimplePermissionsScreen(title: title, hint: hint, questions: own, rest: rest)
        case .signed:
            return SimplePermissionsScreen(title: title, hint: hint, questions: [signature] + own)
        case .signatureHint:
            return SimplePermissionsScreen(
                title: title, hint: hint, questions: [signature] + own, signatureHint: words(.simpleQSignedHint))
        case .signedOnly:
            return SimplePermissionsScreen(title: words(.simplePermTitleSigned), hint: nil, questions: [signature])
        case .fromAdvanced:
            return SimplePermissionsScreen(
                title: title, hint: hint, questions: [own[2]], advancedTitle: words(.simplePermFromAdvanced),
                advanced: [row("adv.STYLE-003", words(.simpleQMacrosTitle), words(.simpleQMacrosText), isOn: true)],
                rest: rest)
        }
    }
}

@MainActor @Suite(.serialized) struct RenderSimpleStepsTests {
    @Test(arguments: ReportLanguage.allCases)
    func found(language: ReportLanguage) throws {
        for state in FoundCase.allCases {
            let view = SimpleFoundView(screen: state.screen(SimpleWords(language))) { _ in }
            try drawSimpleEverywhere(view, "found-\(state.rawValue)-\(language.rawValue)")
        }
    }

    /// The disclosures open, and the place for "Repair" taken.
    @Test(arguments: ReportLanguage.allCases)
    func foundInFull(language: ReportLanguage) throws {
        let words = SimpleWords(language)
        var screen = FoundCase.mayNotOpenFixable.screen(words)
        screen.problemAction = SimpleButton(title: words(.simpleNext), action: .next)
        try drawSimpleEverywhere(
            SimpleFoundView(screen: screen) { _ in }, "found-expanded-\(language.rawValue)", expanded: true)
    }

    @Test(arguments: ReportLanguage.allCases)
    func permissions(language: ReportLanguage) throws {
        for state in PermissionsCase.allCases {
            let view = SimplePermissionsView(screen: state.screen(SimpleWords(language))) { _, _ in }
            try drawSimpleEverywhere(view, "permissions-\(state.rawValue)-\(language.rawValue)")
        }
    }

    /// Four questions do not fit into the smallest window: they scroll.
    @Test(arguments: ReportLanguage.allCases)
    func fourQuestionsScroll(language: ReportLanguage) throws {
        let view = SimplePermissionsView(screen: PermissionsCase.fourQuestions.screen(SimpleWords(language))) { _, _ in
        }
        let shot = try drawSimple(
            view, "permissions-scroll-\(language.rawValue)", size: simpleSizes[0], dark: false)
        #expect(shot.pageHeight > WindowMetrics.minimumHeight)
    }
}
