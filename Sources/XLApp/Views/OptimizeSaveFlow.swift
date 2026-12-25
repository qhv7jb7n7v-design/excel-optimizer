import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XLReport

// The way from "Save a copy…" to the write (design 2.7 §5, В-1): the panel only chooses a place; the app checks
// the place with `CopyTarget` and hands the URL to `OptimizationModel.save(to:)`, which writes through
// `SessionService` → `Executor`. There is no `fileExporter` and no other path that writes a workbook.

/// What the save panel is asked to show.
struct SavePanelRequest: Equatable {
    let name: String
    let directory: URL
    /// What the name must end in (`CopyTarget.fileExtension`), without a dot; empty when there is none.
    let fileExtension: String
    let prompt: String
    let message: String
}

/// The panel and the refusal, apart from AppKit so that tests can answer for the user.
@MainActor
protocol SavePanel {
    /// The place the user chose, nil on cancel (or when the window went away).
    func choose(_ request: SavePanelRequest) async -> URL?
    /// Says why the chosen place is refused; returns when the user has read it.
    func refuse(title: String, message: String) async
}

/// The panel of the model while it waits for a place: asks, checks, saves; asks again after a refusal.
@MainActor
struct OptimizeSaveFlow {
    let model: OptimizationModel
    let target: CopyTarget
    let panel: any SavePanel
    let language: ReportLanguage
    /// The questions to the disk about the chosen place; tests slow them down.
    var facts: @MainActor (CopyTarget, URL) async -> CopyTarget.TargetFacts? = { await $0.facts(of: $1) }
    /// How long the disk may take before the window says that it waits.
    var patience: Duration = .milliseconds(300)

    func run() async {
        let localizer = Localizer(language: language)
        while isChoosing, !Task.isCancelled {
            let request = SavePanelRequest(
                name: target.defaultName, directory: target.directory, fileExtension: target.fileExtension,
                prompt: localizer.string(UIKey.optimizePanelPrompt.rawValue),
                message: localizer.string(UIKey.optimizePanelMessage.rawValue))
            guard let url = await panel.choose(request) else {
                // Cancel; a panel closed because the window went away or the phase changed is not "back to the plan"
                if isChoosing, !Task.isCancelled { model.backToPlan() }
                return
            }
            guard isChoosing, !Task.isCancelled else { return }
            // the disk may be slow (a network volume): asked off the main actor, so the window stays alive
            guard let facts = await askDisk(about: url) else { return }
            guard isChoosing, !Task.isCancelled else { return }
            do throws(CopyTargetError) {
                try target.check(facts)
            } catch {
                await panel.refuse(
                    title: localizer.string(UIKey.optimizeFailureTitleTarget.rawValue), message: target.text(error))
                continue
            }
            model.save(to: url, facts: facts)
            return
        }
    }

    private var isChoosing: Bool {
        if case .choosingTarget = model.phase { true } else { false }
    }

    /// The wait is shown when it is long; the user may cancel it (the task of the flow ends with the phase).
    private func askDisk(about url: URL) async -> CopyTarget.TargetFacts? {
        let model = model
        let patience = patience
        let signal = Task { @MainActor in
            try? await Task.sleep(for: patience)
            if !Task.isCancelled { model.isCheckingPlace = true }
        }
        defer {
            signal.cancel()
            model.isCheckingPlace = false
        }
        return await facts(target, url)
    }
}

/// `NSSavePanel` as a sheet of the window of the workbook (or a window of its own when there is none).
@MainActor
final class AppSavePanel: SavePanel {
    private var panel: NSSavePanel?

    func choose(_ request: SavePanelRequest) async -> URL? {
        guard !Task.isCancelled, panel == nil else { return nil }
        let clear = await Self.sheetGone()
        guard !Task.isCancelled, panel == nil else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = request.name
        panel.directoryURL = request.directory
        if !request.fileExtension.isEmpty, let type = UTType(filenameExtension: request.fileExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.prompt = request.prompt
        panel.message = request.message
        self.panel = panel
        defer { self.panel = nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let done: (NSApplication.ModalResponse) -> Void = { response in
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
                if clear, let window = AppSavePanel.parentWindow() {
                    panel.beginSheetModal(for: window, completionHandler: done)
                } else {
                    panel.begin(completionHandler: done)
                }
            }
        } onCancel: {
            Task { @MainActor in self.panel?.cancel(nil) }
        }
    }

    /// The window a sheet belongs to. Right after "Continue" the key window is the confirmation sheet that is
    /// still closing: a panel attached to it would close with it and look like a cancel (review 0.2, M-16). The
    /// main window is the one under the sheet.
    ///
    /// The list of names is a sheet that stays: a panel or an alert on the window under it is never shown (review
    /// 0.4, В-1), so while the list is up it belongs to the list.
    ///
    /// While the app is not active it has neither a main nor a key window, and a panel of its own would leave the
    /// workbook under it to be worked with: then it is the window of the workbook that is in front.
    static func parentWindow(
        main: NSWindow? = NSApp.mainWindow, key: NSWindow? = NSApp.keyWindow,
        // the ordered ones may leave out a window on another space
        windows: @autoclosure () -> [NSWindow] = NSApp.orderedWindows + NSApp.windows
    ) -> NSWindow? {
        if key?.identifier == namesListWindow { return key }
        let window = main ?? key?.sheetParent ?? (key is NSPanel ? nil : key) ?? windows().first(where: isBook)
        if let sheet = window?.attachedSheet, sheet.identifier == namesListWindow { return sheet }
        return window
    }

    /// A window a workbook is shown in: not a panel, an alert, a sheet or a popover.
    private static func isBook(_ window: NSWindow) -> Bool {
        window.isVisible && window.styleMask.contains(.titled) && window.sheetParent == nil && !(window is NSPanel)
            && window.identifier != namesListWindow
    }

    static let namesListWindow = NSUserInterfaceItemIdentifier("names-list")

    /// Right after "Continue" the sheet of confirmations is still attached to the window. A panel begun now is made
    /// but never shown, and the window waits for it for ever; so the panel comes after the sheet has gone. The list
    /// of names stays: the panel goes on it. False: the sheet did not go in time, so the panel gets a window of
    /// its own.
    static func sheetGone(
        patience: Duration = .seconds(5), isUp: @MainActor () -> Bool = { isSheetInTheWay(of: parentWindow()) }
    ) async -> Bool {
        let end = ContinuousClock.now + patience
        while isUp(), !Task.isCancelled, ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return !isUp()
    }

    static func isSheetInTheWay(of window: NSWindow?) -> Bool {
        guard let window, window.identifier != namesListWindow else { return false }
        return window.attachedSheet != nil
    }

    func refuse(title: String, message: String) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        if await Self.sheetGone(), let window = Self.parentWindow() {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}

/// The parts of the flow that belong to the window, not to the section: the sheet of confirmations, the panel,
/// "a file came during a write" and the menu action, so that ⌘S works with any section on the screen.
struct OptimizeFlow: ViewModifier {
    let session: AnalysisSession
    private let panel: any SavePanel

    init(session: AnalysisSession, panel: any SavePanel = AppSavePanel()) {
        self.session = session
        self.panel = panel
    }

    private var model: OptimizationModel? { session.optimization }
    private var localizer: Localizer { Localizer(language: session.language) }

    /// The panel's task runs when this turns true.
    var isChoosing: Bool {
        if case .choosingTarget? = model?.phase { true } else { false }
    }

    /// What the sheet asks; nil closes it.
    var confirmations: [WriteConfirmation]? {
        if case .confirming(let required)? = model?.phase { required } else { nil }
    }

    /// The panel of the model while it waits for a place. Without a place to name the copy by (not reachable now:
    /// the target and the model live and die together) the model goes back to the plan instead of waiting for a
    /// panel that never comes (review 0.2, M-19).
    static func chooseTarget(
        model: OptimizationModel, target: CopyTarget?, panel: any SavePanel, language: ReportLanguage
    ) async {
        guard let target else {
            model.backToPlan()
            return
        }
        await OptimizeSaveFlow(model: model, target: target, panel: panel, language: language).run()
    }

    /// ⌘S: there only while the plan can be saved (a selection, a sound source, something to gain).
    static func saveAction(for model: OptimizationModel?) -> OptimizeSaveAction? {
        guard let model, model.canSave else { return nil }
        return OptimizeSaveAction { model.requestSave() }
    }

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.optimizeSave, Self.saveAction(for: model))
            .sheet(
                isPresented: Binding(
                    get: { confirmations != nil },
                    set: { shown in
                        // the user closed the sheet (Esc): back to the plan; "Continue" has moved the phase on
                        if !shown, confirmations != nil { model?.backToPlan() }
                    })
            ) {
                if let model, let proposal = model.proposal, let required = confirmations {
                    OptimizeConfirmSheet(
                        presentation: ConfirmationPresenter(language: session.language).presentation(
                            of: required, sheets: proposal.printerSheetCount(for: model.writeSelection),
                            warnings: ConfirmationPresenter(language: session.language).warnings(
                                of: proposal, selection: model.writeSelection),
                            opening: model.openingWarning(language: session.language)),
                        text: ReportText(language: session.language),
                        proceed: { model.confirm($0) }, cancel: { model.backToPlan() },
                        droppable: model.droppable, drop: { model.drop($0) })
                }
            }
            .task(id: isChoosing) {
                guard isChoosing, let model else { return }
                await Self.chooseTarget(
                    model: model, target: session.copyTarget, panel: panel, language: session.language)
            }
            // a write, its end and its error come with no key press: they are said
            .onChange(of: model?.phase.stage) { _, stage in
                guard stage != nil, let model,
                    let words = OptimizeAnnouncement.words(for: model.phase, language: session.language)
                else { return }
                Announcement.post(words)
            }
            // a notice appears with no action of the user at the keyboard: it is spoken
            .onChange(of: model?.notice) { _, notice in
                switch notice {
                case .waitForWrite: Announcement.post(localizer.t(.optimizeNoticeWaitForWrite))
                case .writeCancelled: Announcement.post(localizer.t(.optimizeNoticeWriteCancelled))
                case nil: break
                }
            }
            .alert(
                localizer.t(.optimizeNoticeWaitForWrite),
                isPresented: Binding(
                    get: { model?.notice == .waitForWrite }, set: { if !$0 { model?.dismissNotice() } })
            ) {
                Button(localizer.t(.optimizeNoticeDismiss)) { model?.dismissNotice() }
            }
    }
}

extension View {
    /// Confirmations, save panel and the notice about a file during a write, for the window of `session`.
    func optimizeFlow(of session: AnalysisSession) -> some View {
        modifier(OptimizeFlow(session: session))
    }
}
