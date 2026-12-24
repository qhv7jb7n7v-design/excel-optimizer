import Foundation
import SwiftUI
import Testing

@testable import XLApp
@testable import XLReport

private let day: TimeInterval = 86_400
private let released = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct VersionAgeTests {
    @Test(arguments: [
        (0, false), (59, false), (60, false), (61, true), (4_000, true), (-1, false), (-400, false),
    ])
    func isOverTheLimitOnlyAfterSixtyDays(days: Int, expected: Bool) {
        let now = released.addingTimeInterval(TimeInterval(days) * day)

        #expect(VersionAge(sourceDate: released).isOverLimit(at: now) == expected)
    }

    @Test func theLimitItselfIsNotMoreThanTheLimit() {
        let limit = released.addingTimeInterval(60 * day)

        #expect(!VersionAge(sourceDate: released).isOverLimit(at: limit))
        #expect(VersionAge(sourceDate: released).isOverLimit(at: limit.addingTimeInterval(1)))
    }

    @Test func theDateOfTheBundleIsRead() {
        #expect(VersionAge(info: [VersionAge.infoKey: "1800000000"]).sourceDate == released)
    }

    /// A build made in Xcode, without git, or a damaged value: the age is not known, nothing is said.
    @Test(arguments: ["", "0", "-5", "$(XL_SOURCE_DATE)", "2026-12-24", "99999999999999999999"])
    func aDateThatIsNotThereIsNeverOld(value: String) {
        let age = VersionAge(info: [VersionAge.infoKey: value])

        #expect(age.sourceDate == nil)
        #expect(!age.isOverLimit(at: .distantFuture))
    }

    @Test func aBundleWithoutTheKeyIsNeverOld() {
        #expect(!VersionAge(info: nil).isOverLimit(at: .distantFuture))
        #expect(!VersionAge(info: [:]).isOverLimit(at: .distantFuture))
    }

    /// The app and the build script agree on the name of the key and of the setting.
    @Test func theAppAsksForTheKeyThatTheBuildFills() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "App/Support/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let script = try String(contentsOf: root.appending(path: "Tools/build-app.sh"), encoding: .utf8)

        #expect(plist[VersionAge.infoKey] as? String == "$(XL_SOURCE_DATE)")
        #expect(script.contains("\"XL_SOURCE_DATE=$source_date\""))
    }
}

@MainActor @Suite(.serialized) struct VersionReminderTests {
    @Test func hidingLastsUntilTheNextLaunch() {
        let age = VersionAge(sourceDate: released)
        let now = { released.addingTimeInterval(61 * day) }
        let reminder = VersionReminder(age: age, now: now)
        #expect(reminder.isShown)

        reminder.hide()

        #expect(!reminder.isShown)
        #expect(VersionReminder(age: age, now: now).isShown)
    }

    /// An app that stays open for weeks says it when the day comes.
    @Test func theClockIsAskedEveryTime() {
        var now = released.addingTimeInterval(59 * day)
        let reminder = VersionReminder(age: VersionAge(sourceDate: released), now: { now })
        #expect(!reminder.isShown)

        now = released.addingTimeInterval(61 * day)

        #expect(reminder.isShown)
    }

    @Test func theWordsNameTheLimit() {
        #expect(VersionBanner.text(Localizer(language: .ru)) == "Этой версии больше 60 дней.")
        #expect(VersionBanner.text(Localizer(language: .en)) == "This version is more than 60 days old.")
    }

    @Test func theAddressIsThePageOfTheReleases() throws {
        let url = try #require(URL(string: ReleasesPage.address))

        #expect(url.absoluteString == "https://github.com/qhv7jb7n7v-design/excel-optimizer/releases")
    }

    /// One line in the narrowest window, in both languages and themes.
    @Test(arguments: ReportLanguage.allCases, [ColorScheme.light, ColorScheme.dark])
    func theLineFitsTheNarrowestWindow(language: ReportLanguage, scheme: ColorScheme) throws {
        let banner = VersionBanner(localizer: Localizer(language: language), open: {}, hide: {})
        let natural = try #require(rendered(banner.fixedSize(), scheme))
        let inWindow = try #require(rendered(banner.frame(width: WindowMetrics.minimumWidth), scheme))

        #expect(natural.width <= Int(WindowMetrics.minimumWidth))
        #expect(inWindow.height == natural.height)
    }
}
