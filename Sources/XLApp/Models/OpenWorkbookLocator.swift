import Foundation

/// The workbook in front in Excel, as Excel names it.
struct OpenWorkbook: Sendable, Equatable {
    /// Changes in Excel that are not on the disk, where the app reads the file.
    enum Changes: Sendable {
        case none
        case unsaved
        /// Excel named the workbook but did not say.
        case unknown
    }

    let file: URL
    let changes: Changes
}

/// "Use the workbook open in Excel": asks a running Excel for two properties of its active workbook, the full name
/// and whether it is saved. Nothing else is read and nothing is changed there; Excel is never launched for this.
/// The app learns a name only: the right to read the file comes from the open panel.
struct OpenWorkbookLocator: Sendable {
    enum Property: Sendable {
        case fullName
        case saved
    }

    /// What came back for one property.
    enum Answer: Sendable, Equatable {
        case text(String)
        case flag(Bool)
        /// "missing value", or a reply without a value.
        case nothing
        case error(Int)
    }

    enum Failure: Error, Sendable, Equatable, CaseIterable {
        case notRunning
        case noWorkbook
        case neverSaved
        /// Excel gave an address (OneDrive, SharePoint) instead of a path.
        case online
        /// The user, or the administrator of the Mac, does not let the app ask Excel.
        case denied
        case noAnswer
        case failed(code: Int)

        static let allCases: [Failure] = [
            .notRunning, .noWorkbook, .neverSaved, .online, .denied, .noAnswer, .failed(code: -50),
        ]
    }

    /// Codes of AppleEvents.h and AEDataModel.h.
    enum Code {
        static let timeout = -1712
        static let noSuchObject = -1728
        static let notPermitted = -1743
        static let processNotFound = -600
        static let connectionInvalid = -609
    }

    var isInstalled: @MainActor () -> Bool
    /// The process of Excel; nil when it is not running.
    var process: @MainActor () -> pid_t?
    /// Asks macOS, which may ask the user: it returns when they have answered. Zero is "yes". Off the main actor.
    var permission: @Sendable (pid_t) -> Int
    /// One question to Excel, with a limit of time. Off the main actor.
    var ask: @Sendable (pid_t, Property) -> Answer
    /// HFS paths begin with the name of the volume.
    var startupVolume: @Sendable () -> String? = {
        try? URL(filePath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName
    }

    /// Nil when the task was cancelled.
    @MainActor func find() async -> Result<OpenWorkbook, Failure>? {
        guard let excel = process() else { return .failure(.notRunning) }
        let permission = permission
        guard let allowed = await OffMain.run({ permission(excel) }) else { return nil }
        guard allowed == 0 else { return .failure(failure(allowed)) }

        let ask = ask
        guard let name = await OffMain.run({ ask(excel, .fullName) }) else { return nil }
        let file: URL
        switch name {
        case .text(let words):
            switch Self.place(words, startupVolume: startupVolume()) {
            case .success(let url): file = url
            case .failure(let reason): return .failure(reason)
            }
        case .nothing: return .failure(.noWorkbook)
        case .error(let code): return .failure(failure(code))
        case .flag: return .failure(.failed(code: 0))
        }

        // only a warning hangs on it: without an answer the file is opened all the same
        guard let saved = await OffMain.run({ ask(excel, .saved) }) else { return nil }
        let changes: OpenWorkbook.Changes =
            switch saved {
            case .flag(true): .none
            case .flag(false): .unsaved
            default: .unknown
            }
        return .success(OpenWorkbook(file: file, changes: changes))
    }

    @MainActor private func failure(_ code: Int) -> Failure {
        switch code {
        case Code.timeout: .noAnswer
        case Code.notPermitted: .denied
        case Code.noSuchObject: .noWorkbook
        // the sandbox says the same about an Excel it hides: then "not running" would be untrue
        case Code.processNotFound, Code.connectionInvalid: process() == nil ? .notRunning : .failed(code: code)
        default: .failed(code: code)
        }
    }

    /// What the full name says about the place: a POSIX path, an HFS path (`Macintosh HD:Users:…`), an address, or a
    /// bare name when the workbook has never been saved.
    static func place(_ fullName: String, startupVolume: String?) -> Result<URL, Failure> {
        if fullName.isEmpty { return .failure(.noWorkbook) }
        if fullName.hasPrefix("/") { return .success(URL(filePath: fullName, directoryHint: .notDirectory)) }
        if fullName.contains("://") {
            guard let url = URL(string: fullName), url.isFileURL else { return .failure(.online) }
            return .success(url)
        }
        // in HFS paths the colon separates, and a slash is a part of a name; in POSIX it is the other way round
        var parts = fullName.split(separator: ":").map { String($0).replacing("/", with: ":") }
        guard parts.count > 1 else { return .failure(.neverSaved) }
        let volume = parts.removeFirst()
        let root = volume == startupVolume?.replacing("/", with: ":") ? "/" : "/Volumes/\(volume)/"
        return .success(URL(filePath: root + parts.joined(separator: "/"), directoryHint: .notDirectory))
    }
}
