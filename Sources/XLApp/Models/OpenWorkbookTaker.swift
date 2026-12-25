import Foundation
import Observation

/// What the open panel is asked to show for a workbook that Excel named.
struct OpenWorkbookRequest: Equatable {
    let file: URL
    let message: String
}

/// The command "Use the workbook open in Excel…" of one window: asks Excel, shows the panel on the file, hands over
/// what the user chose. It works only when called; nothing is asked in advance or remembered.
@MainActor @Observable final class OpenWorkbookTaker {
    typealias Choose = @MainActor (OpenWorkbookRequest) async -> URL?

    /// From the command until the file is handed over or the refusal is read: the screen under it takes no other command.
    private(set) var isBusy = false
    /// Excel, or the user at the question of macOS, has not answered for a while: the window says so.
    private(set) var isSeenAsking = false

    /// Without Excel on the Mac the command is not offered.
    let isAvailable: Bool

    @ObservationIgnored private let locator: OpenWorkbookLocator
    @ObservationIgnored private let choose: Choose
    @ObservationIgnored private let patience: Duration
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    init(locator: OpenWorkbookLocator, patience: Duration = .milliseconds(300), choose: @escaping Choose) {
        self.locator = locator
        self.patience = patience
        self.choose = choose
        isAvailable = locator.isInstalled()
    }

    isolated deinit {
        task?.cancel()
    }

    /// `message` words the request; `refuse` says why there is nothing to take and returns when it is read; `open` gets
    /// the file the user chose, whichever it is.
    func take(
        message: @escaping (OpenWorkbook) -> String,
        refuse: @escaping @MainActor (OpenWorkbookLocator.Failure) async -> Void,
        open: @escaping @MainActor (URL) -> Void
    ) {
        guard isAvailable, !isBusy else { return }
        isBusy = true
        let locator = locator
        let choose = choose
        let patience = patience
        task = Task { [weak self] in
            let signal = Task { [weak self] in
                try? await Task.sleep(for: patience)
                if !Task.isCancelled { self?.isSeenAsking = true }
            }
            let found = await locator.find()
            signal.cancel()
            // cancelled: `cancel` has already cleared the state, and another command may be on its way
            guard !Task.isCancelled else { return }
            self?.isSeenAsking = false
            switch found {
            case .success(let workbook):
                let file = await choose(OpenWorkbookRequest(file: workbook.file, message: message(workbook)))
                guard !Task.isCancelled, let self else { return }
                isBusy = false
                if let file { open(file) }
            case .failure(let reason):
                await refuse(reason)
                guard !Task.isCancelled else { return }
                self?.isBusy = false
            case nil:
                self?.isBusy = false
            }
        }
    }

    /// Stops the waiting for Excel. An answer that comes later is dropped.
    func cancel() {
        guard isBusy else { return }
        task?.cancel()
        isSeenAsking = false
        isBusy = false
    }
}
