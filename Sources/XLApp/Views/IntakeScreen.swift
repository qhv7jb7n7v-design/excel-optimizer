import SwiftUI
import UniformTypeIdentifiers
import XLReport

/// A window: takes a file by drop, the open panel or the system, shows the analysis and then the report
/// (design 1.7 §2).
struct IntakeScreen: View {
    @State private var session: AnalysisSession
    /// Above the switch of the views: the steps, the signature and the refusals outlive it.
    @State private var desk: SimpleDesk
    @State private var taker: OpenWorkbookTaker
    /// Where the panels and the refusals of this screen go.
    @State private var book: BookWindow
    @AppStorage private var mode: ViewMode
    @State private var isChoosing = false
    @State private var isTargeted = false

    init(
        session: AnalysisSession? = nil, desk: SimpleDesk? = nil, taker: OpenWorkbookTaker? = nil,
        defaults: UserDefaults = .standard
    ) {
        _session = State(initialValue: session ?? AnalysisSession(language: Localizer.app.language))
        _desk = State(initialValue: desk ?? SimpleDesk())
        let book = BookWindow()
        _book = State(initialValue: book)
        _taker = State(initialValue: taker ?? .system(in: book))
        _mode = AppStorage(wrappedValue: ViewMode.initial, ViewMode.key, store: defaults)
    }

    private var hasReport: Bool {
        if case .report = session.state { true } else { false }
    }

    /// `IntakeOpeningView` or the panel of a workbook open in Excel is over the screen.
    private var isWaiting: Bool {
        session.opening != nil || session.optimization?.isCheckingPlace == true || taker.isBusy
    }

    /// Nil while the window is at something else: a write, a sheet or a panel, an answer that is awaited.
    private var takeAction: OpenWorkbookAction? {
        let model = session.optimization
        guard taker.isAvailable, !isWaiting, !isChoosing, model?.isWriting != true, model?.isChoosing != true
        else { return nil }
        // the screen is not captured: a closed window must be freed and stop the waiting
        return OpenWorkbookAction { [taker, session, book, text = OpenWorkbookText(localizer: localizer)] in
            taker.take(
                message: text.message,
                refuse: { await OpenWorkbookTaker.refuse($0, text: text, in: book) },
                open: { [weak session] in session?.open([$0]) })
        }
    }

    private var localizer: Localizer { Localizer(language: session.language) }

    var body: some View {
        content
            // Esc, Enter and the rest of the keys belong to what is over the screen
            .disabled(isWaiting)
            .frame(minWidth: WindowMetrics.minimumWidth, maxWidth: .infinity)
            .frame(minHeight: WindowMetrics.minimumHeight, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let notice = session.refused {
                    IntakeBanner(text: IntakeText(localizer: localizer).notice(notice))
                } else if let count = session.openedFirstOf {
                    IntakeBanner(text: IntakeText(localizer: localizer).openedFirst(of: count))
                }
            }
            // the whole window takes files, also during an analysis and over a report
            .acceptsDroppedFiles(isTargeted: $isTargeted) { session.open($0) }
            // any data: Preflight tells the type, not the extension
            .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.data]) { choice in
                // a failure of the panel leaves the window as it was
                if case .success(let file) = choice { session.open([file]) }
            }
            // SwiftUI calls this once, with the first of the files the system opens together: no "first of N" here
            .onOpenURL { session.open([$0]) }
            // a file from Finder or the Dock comes to this window, not to a new one
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .focusedSceneValue(\.intakeOpen, taker.isBusy ? nil : IntakeOpenAction { isChoosing = true })
            // the empty window and the analysis are the same in both views: nothing to switch there
            .toolbar {
                if hasReport {
                    ToolbarItem { ViewModeSwitch(mode: $mode, localizer: localizer) }
                }
            }
            .modifier(SimpleDeskRefresh(desk: desk, session: session, mode: mode))
            // ⇧⌘E, the toolbar button and the save panel of the report
            .exportingReport(of: session, in: book)
            // a disk that is slow to answer about a file that was dropped: the wait is seen and can be cancelled
            .overlay {
                if let name = session.opening {
                    IntakeOpeningView(
                        text: localizer.t(.analyzeOpening, [.literal(TextSafety.line(name))]),
                        cancelTitle: localizer.t(.analyzeCancel), cancel: session.cancel)
                } else if session.optimization?.isCheckingPlace == true {
                    // the place for the copy is being checked on a slow disk: back to the plan is the way out
                    IntakeOpeningView(
                        text: localizer.t(.analyzeCheckingPlace), cancelTitle: localizer.t(.analyzeCancel),
                        cancel: { session.optimization?.backToPlan() })
                }
            }
            // the workbook that is open in Excel: the command of the menu, the wait
            .modifier(OpenWorkbookTaking(taker: taker, localizer: localizer, action: takeAction))
            // the sheet of confirmations, the save panel of the copy, ⌘S
            .optimizeFlow(of: session, in: book)
            // ⌘S of the simple view: outside, to win over the one of `optimizeFlow`
            .modifier(SimpleSaveCommand(desk: desk, session: session, mode: mode))
            // the commands of the menu do not know that the screen is off; the outer value wins, but only if not nil
            .focusedSceneValue(\.optimizeSave, isWaiting ? OptimizeSaveAction {} : nil)
            .focusedSceneValue(\.simpleQuestions, isWaiting ? SimpleQuestionsAction(items: []) { _, _ in } : nil)
            .background { AppKitBacked { BookWindowMark(book: book).accessibilityHidden(true) } }
            // the end of an analysis is spoken: the screen changes with no action of the user
            .onChange(of: announcement) { _, words in
                if let words { Announcement.post(words) }
            }
    }

    private var announcement: String? {
        Announcement.words(
            for: session.state, openedFirstOf: session.openedFirstOf, refused: session.refused,
            localizer: localizer)
    }

    @ViewBuilder private var content: some View {
        switch session.state {
        case .empty:
            empty(nil)
        case .notice(let notice):
            empty(notice)
        case .analyzing(let progress):
            IntakeProgressView(localizer: localizer, progress: progress, cancel: session.cancel)
                .navigationTitle(TextSafety.line(progress.fileName))
        case .report(let result):
            // another file starts at the overview
            IntakeReport(
                result: result, language: session.language, optimization: session.optimization,
                reopen: { session.reopenSource() },
                simple: mode == .simple ? SimpleContext(session: session, desk: desk) : nil
            )
            .equatable()
            .id("\(result.file.name.value)\n\(result.file.sha256 ?? "")")
        }
    }

    private func empty(_ notice: IntakeNotice?) -> some View {
        IntakeEmptyView(
            localizer: localizer, notice: notice, isTargeted: isTargeted,
            choose: { isChoosing = true }, take: taker.isAvailable ? { takeAction?.run() } : nil,
            dismiss: session.cancel
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if VersionReminder.shared.isShown {
                VersionBanner(
                    localizer: localizer, open: { ReleasesPage.open() }, hide: { VersionReminder.shared.hide() })
            }
        }
    }
}
