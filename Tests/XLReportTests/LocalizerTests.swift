import Foundation
import Testing

@testable import XLReport

private let ru = Localizer(language: .ru)
private let en = Localizer(language: .en)

/// Every text Core can put into a report today.
private let keys = [
    "finding.F-01.formatRejected", "finding.F-01.extensionMismatch", "finding.F-01.addIn",
    "finding.F-01.backslashNames", "finding.F-01.signedPackage", "finding.F-01.spaceInSheetPartName",
    "finding.F-02.unaccountedBytes",
    "finding.F-02.localHeaderMismatch", "finding.F-02.crcMismatch", "finding.F-02.nonStandardEncoding",
    "finding.F-03.relationshipPartUnreadable",
    "finding.moduleFailed", "module.status.failed", "module.status.skipped",
]

@Suite struct LocalizerTests {
    @Test(arguments: keys)
    func bothLanguagesHaveTheKey(key: String) {
        #expect(ru.hasText(for: key))
        #expect(en.hasText(for: key))
    }

    @Test func everyFindingOfTheFixturesHasWords() async throws {
        for url in try ["F-01", "A-01", "A-02", "A-03"].flatMap(Fixtures.files) {
            let result = await preflight(url, limits: ReadLimits(), log: QuietLog())
            for finding in result.findings {
                for localizer in [ru, en] {
                    #expect(localizer.hasText(for: finding.message.key), "\(finding.message.key)")
                    let text = localizer.text(finding.message, redaction: .random(profile: .userJSON))
                    #expect(!text.hasPrefix("finding."), "\(url.lastPathComponent): \(text)")
                }
            }
        }
    }

    @Test(
        arguments: [
            (1, "фрагмент", "fragment"), (2, "фрагмента", "fragments"), (5, "фрагментов", "fragments"),
            (11, "фрагментов", "fragments"), (21, "фрагмент", "fragments"), (112, "фрагментов", "fragments"),
        ] as [(Int64, String, String)])
    func plurals(number: Int64, russian: String, english: String) {
        let arguments: [TextArgument] = [.byteCount(4), .integer(number)]
        #expect(
            ru.string("finding.F-02.unaccountedBytes", arguments)
                == "В архиве 4\u{A0}Б вне частей (\(number) \(russian)). Доступен только анализ.")
        #expect(
            en.string("finding.F-02.unaccountedBytes", arguments)
                == "The archive holds 4\u{A0}B outside its parts (\(number) \(english)). Analysis only.")
    }

    @Test(
        arguments: [
            (0, "0\u{A0}B"), (999, "999\u{A0}B"), (1_000, "1.0\u{A0}KB"), (1_049, "1.0\u{A0}KB"),
            (1_050, "1.1\u{A0}KB"), (999_949, "999.9\u{A0}KB"), (999_950, "1.0\u{A0}MB"), (12_345_678, "12.3\u{A0}MB"),
            (5_000_000_000, "5.0\u{A0}GB"), (-1_500, "-1.5\u{A0}KB"),
        ] as [(Int64, String)])
    func byteCounts(bytes: Int64, expected: String) {
        #expect(en.byteCount(bytes) == expected)
    }

    @Test(
        arguments: [
            (["ru"], .ru), (["ru-RU", "en"], .ru), (["ru_RU"], .ru), (["RU"], .ru), (["en"], .en),
            (["de", "ru"], .en), (["rue"], .en), ([], .en),
        ] as [([String], ReportLanguage)])
    func theLanguageOfTheApp(preferred: [String], expected: ReportLanguage) {
        #expect(ReportLanguage(preferred: preferred) == expected)
    }

    @Test func numbersAndUnitsFollowTheLanguage() {
        #expect(ru.byteCount(12_345_678) == "12,3\u{A0}МБ")
        #expect(ru.integer(1_234_567) == "1\u{A0}234\u{A0}567")
        #expect(en.integer(-1_234) == "-1,234")
        #expect(en.integer(.min) == "-9,223,372,036,854,775,808")
    }

    @Test func anUnknownKeyIsShownWithItsArguments() {
        #expect(en.string("no.such.key") == "no.such.key")
        #expect(en.string("no.such.key", [.integer(3), .literal("a")]) == "no.such.key (3, a)")
        #expect(en.string("finding.F-02.unaccountedBytes", [.literal("x")]) == "finding.F-02.unaccountedBytes (x)")
    }

    @Test func argumentsAreNotTemplates() {
        #expect(Localizer.fill("%1$@ %% %2$lld", with: ["%2$@", "7"]) == "%2$@ % 7")
        #expect(Localizer.fill("%1$d", with: ["x"]) == nil)
        #expect(Localizer.fill("%2$@", with: ["x"]) == nil)
    }

    @Test func sensitiveArgumentsGoThroughTheRedaction() {
        let link = SensitiveText(value: "file:///secret.xlsx", sensitivity: .address)
        let text = LocalizedText(key: "stub", arguments: [.sensitive(link)])
        #expect(!en.text(text, redaction: .random(profile: .userJSON)).contains("secret"))
        #expect(en.string("stub", [.sensitive(link)]) == "stub (<hidden>)")
    }
}

@Suite struct GoldenKeyTests {
    /// Every text key of every golden report is in both catalogs; stubs make up their own.
    @Test func everyKeyOfTheGoldenReportsHasWords() throws {
        func keys(_ value: Any, textual: Bool) -> [String] {
            if let list = value as? [Any] { return list.flatMap { keys($0, textual: false) } }
            guard let object = value as? [String: Any] else { return [] }
            let own = textual ? (object["key"] as? String).map { [$0] } ?? [] : []
            return own
                + object.flatMap { name, value in
                    keys(value, textual: name == "message" || name == "statusMessage")
                }
        }
        let root = Fixtures.url("Report")
        let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".json") }
        var found: Set<String> = []
        for path in paths {
            let data = try Data(contentsOf: root.appending(path: path))
            found.formUnion(keys(try JSONSerialization.jsonObject(with: data), textual: false))
        }
        #expect(found.contains("finding.moduleFailed"))
        for key in found.sorted() where !key.hasPrefix("stub.") {
            #expect(ru.hasText(for: key) && en.hasText(for: key), "\(key)")
        }
    }
}
