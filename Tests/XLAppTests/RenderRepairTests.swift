import AppKit
import Foundation
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 7.2: the screens of the repair in both languages, both themes and both window sizes. The words and the frame
// are those of `ContentPresenter`, the moments those of `RepairSamples`; names of sheets and causes are made up.

/// One moment of the step "Repair": the screen alone, and in the frame of the steps with its buttons.
@MainActor struct RepairMoment {
    let screen: RepairScreen
    let chrome: SimpleChromeModel
    let language: ReportLanguage

    init(_ input: RepairInput, _ language: ReportLanguage) throws {
        let presenter = ContentPresenter(language: language, mode: input.mode)
        screen = try #require(presenter.screen(input))
        chrome = try #require(presenter.chrome(input))
        self.language = language
    }

    func draw(_ name: String, expanded: Bool = false) throws {
        let view = RepairView(screen: screen, perform: { _ in })
        let name = "repair-\(name)-\(language.rawValue)"
        try drawSimpleEverywhere(view, name, expanded: expanded)
        try drawRepair(framed(view, chrome, language), name, expanded: expanded)
    }
}

@MainActor private func framed(_ content: some View, _ chrome: SimpleChromeModel, _ language: ReportLanguage)
    -> some View
{
    SimpleChrome(model: chrome, localizer: Localizer(language: language), perform: { _ in }, content: { content })
}

/// The screen alone, so that the whole page is seen; then in the frame of the steps, which must keep the size of the
/// window.
@MainActor private func drawRepair(
    _ framed: some View, _ name: String, expanded: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    for size in simpleSizes {
        // as the window does it: without the least width the text would be measured one letter wide
        let window = framed.frame(minWidth: size.width, minHeight: size.height)
        for dark in [false, true] {
            let shot = try drawSimple(
                window, "frame-\(name)-\(Int(size.width))-\(dark ? "dark" : "light")", size: size, dark: dark,
                expanded: expanded, sourceLocation: sourceLocation)
            let picture = try #require(NSBitmapImageRep(data: shot.picture), sourceLocation: sourceLocation)
            #expect(picture.size == size, "\(name): the frame does not fit", sourceLocation: sourceLocation)
        }
    }
}

@MainActor @Suite(.serialized) struct RenderRepairTests {
    @Test(arguments: ReportLanguage.allCases)
    func choice(language: ReportLanguage) throws {
        let many = RepairState.choosing(RepairSamples.many)
        let untouched = try RepairSamples.input(many, accepted: [], isSigned: true, language: language)
        try RepairMoment(untouched, language).draw("choice")
        // every tick, and the name that is too long typed back
        let wrongName = try RepairSamples.input(
            many, sheetName: RepairSamples.longName, isSigned: true, language: language)
        try RepairMoment(wrongName, language).draw("choice-expanded", expanded: true)
        try RepairMoment(try RepairSamples.input(many, wasCancelled: true, language: language), language).draw(
            "cancelled")
        let revised = try RepairSamples.input(
            many, accepted: [.record, .lost, .fontSize, .longText, .rounding, .address], revised: [.sheetName],
            language: language)
        try RepairMoment(revised, language).draw("revised")
        try RepairMoment(
            try RepairSamples.input(.choosing(RepairSamples.spread), causes: 1, language: language), language
        ).draw("spread", expanded: true)
        let numerous = try RepairSamples.input(.choosing(RepairSamples.numerous), causes: 1, language: language)
        try RepairMoment(numerous, language).draw("numerous", expanded: true)
    }

    @Test(arguments: ReportLanguage.allCases)
    func otherStates(language: ReportLanguage) throws {
        let many = RepairSamples.many
        let states: [(String, RepairState)] = [
            ("cannot", .blocked(RepairSamples.blocked)), ("not-linked", .blocked(RepairSamples.notLinked)),
            ("listing", .listing),
            ("working", .working(many, RepairProgress(phase: .fixing, fraction: 0.6))),
            ("stopped", .failed(many, .auditFailed([]))), ("noList", .failed(nil, .proposalFailed(nil))),
        ]
        for (name, state) in states {
            try RepairMoment(try RepairSamples.input(state, language: language), language).draw(name, expanded: true)
        }
    }

    /// The question before the way out. SwiftUI shows it in a window of its own, which a hidden window never opens, so
    /// this is the same system alert with the same words and buttons.
    @Test(arguments: ReportLanguage.allCases)
    func leaving(language: ReportLanguage) throws {
        let words = Localizer(language: language)
        for dark in [false, true] {
            let alert = NSAlert()
            alert.messageText = words.t(.repairLeaveTitle)
            alert.informativeText = words.t(.repairLeaveText)
            alert.addButton(withTitle: words.t(.simpleAnother)).hasDestructiveAction = true
            alert.addButton(withTitle: words.t(.optimizeConfirmCancel))
            alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            alert.layout()
            let content = try #require(alert.window.contentView)
            // the window draws its background elsewhere
            let background = NSBox(frame: content.bounds)
            (background.boxType, background.borderWidth) = (.custom, 0)
            background.fillColor = .windowBackgroundColor
            content.addSubview(background, positioned: .below, relativeTo: nil)
            _ = try png(of: content, "repair-leave-\(language.rawValue)-\(dark ? "dark" : "light")")
            for button in alert.buttons { #expect(button.frame.width >= button.intrinsicContentSize.width) }
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func copy(language: ReportLanguage) throws {
        let presenter = ContentPresenter(language: language)
        let words = SimpleWords(language)

        let ready = RepairReadyView(screen: presenter.ready(sizes: words.sizes))
        let readyName = "repair-ready-\(language.rawValue)"
        try drawSimpleEverywhere(ready, readyName)
        try drawRepair(
            framed(ready, presenter.readyChrome(fileName: "Prices.xlsx", isChecking: false), language), readyName)

        for (size, proposal) in [
            ("one", RepairSamples.one), ("many", RepairSamples.many), ("numerous", RepairSamples.numerous),
        ] {
            let input = try RepairSamples.input(
                .repaired(proposal, RepairSamples.report(proposal)), language: language)
            let ordinary = SimpleSaved(
                title: words(.optimizeResultTitleSaved), fileName: "Prices (fixed).xlsx", sizes: words.sizes,
                lines: [
                    SimpleLine(kind: .passed, text: words(.simpleCopyDoneValues)),
                    SimpleLine(kind: .passed, text: words(.simpleCopyDoneSource)),
                    SimpleLine(text: words(.optimizeResultNotExcel)),
                ],
                details: words.disclosure(words(.simpleCopyDoneMore)))
            let view = SimpleCopyView(screen: .saved(presenter.saved(ordinary, input: input)))
            let chrome = presenter.chrome(
                repaired: SimpleChromeModel(
                    steps: SimpleStep.repairCases, current: .copy, isDone: true, spokenStep: "",
                    safeLine: words(.simpleSafe, [.literal("Prices.xlsx")]),
                    primary: SimpleButton(title: words(.simpleAnother), action: .anotherBook), back: nil),
                step: .copy, asks: true)
            for (state, expanded) in [("saved-\(size)", false), ("saved-\(size)-open", true)] {
                let name = "repair-\(state)-\(language.rawValue)"
                try drawSimpleEverywhere(view, name, expanded: expanded)
                try drawRepair(framed(view, chrome, language), name, expanded: expanded)
            }
        }
    }
}
