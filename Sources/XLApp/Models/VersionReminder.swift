import Foundation
import Observation

/// Where the versions are published. The app only hands the address to the browser: it has no network access.
enum ReleasesPage {
    static let address = "https://github.com/qhv7jb7n7v-design/excel-optimizer/releases"
}

/// How old this version is, without the network: from the date of the commit it was built from. The date of the
/// commit and not of the build, so that two builds of one commit stay the same.
struct VersionAge {
    /// The one threshold: the reminder is shown when more days than this have passed.
    static let limitInDays = 60

    /// Filled by Tools/build-app.sh with seconds since 1970; empty in a build made in Xcode.
    static let infoKey = "XLSourceDate"

    /// Nil when the build does not say it: then nothing is ever shown.
    let sourceDate: Date?

    init(sourceDate: Date?) {
        self.sourceDate = sourceDate
    }

    init(info: [String: Any]?) {
        let seconds = (info?[Self.infoKey] as? String).flatMap(Int64.init) ?? 0
        sourceDate = seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil
    }

    /// False also when the clock of the Mac is behind the date of the version: the age is not known then.
    func isOverLimit(at now: Date) -> Bool {
        guard let sourceDate else { return false }
        return now.timeIntervalSince(sourceDate) > TimeInterval(Self.limitInDays) * 86_400
    }
}

/// The line "This version is more than 60 days old". One for all windows; hidden until the next launch, so
/// nothing is stored.
@MainActor @Observable final class VersionReminder {
    static let shared = VersionReminder(age: VersionAge(info: Bundle.main.infoDictionary))

    private let age: VersionAge
    private let now: () -> Date
    private var isHidden = false

    init(age: VersionAge, now: @escaping () -> Date = { Date() }) {
        self.age = age
        self.now = now
    }

    var isShown: Bool { !isHidden && age.isOverLimit(at: now()) }

    func hide() {
        isHidden = true
    }
}
