import Foundation
import Testing
import XLReport

@Suite struct AnonymizationReportTests {
    private func report(
        replaced: AnonymizationReplaced?, outcome: AnonymizationOutcome = .written
    ) -> AnonymizationReport {
        AnonymizationReport(
            xloptVersion: "0", outcome: outcome, kind: "xlsx", signed: false, scrubOpaque: false, partsTotal: 3,
            replaced: replaced)
    }

    private let counts = AnonymizationReplaced(texts: 12, numbers: 7, formulas: 3, sheetNames: 2, locations: 1)

    @Test func theEnglishMarkdownListsEveryKind() {
        let text = AnonymizationRenderer(language: .en).render(report(replaced: counts))
        #expect(text.contains("## Replaced values"))
        for line in [
            "- Texts: 12", "- Numbers: 7", "- Formulas (strings, numbers and sheet names inside): 3",
            "- Sheet names: 2", "- Paths, URLs and addresses: 1",
        ] {
            #expect(text.contains(line))
        }
    }

    @Test func theRussianMarkdownListsEveryKind() {
        let text = AnonymizationRenderer(language: .ru).render(report(replaced: counts))
        #expect(text.contains("## Заменённые значения"))
        for line in ["- Текстов: 12", "- Чисел: 7", "- Имён листов: 2", "- Путей, адресов и ссылок: 1"] {
            #expect(text.contains(line))
        }
        #expect(!text.contains("md.anonymize"))
    }

    @Test func withoutCountsThereIsNoSection() {
        let text = AnonymizationRenderer(language: .en).render(report(replaced: nil, outcome: .blocked))
        #expect(!text.contains("Replaced values"))
    }

    @Test func zeroCountsAreShown() {
        let zero = AnonymizationReplaced(texts: 0, numbers: 0, formulas: 0, sheetNames: 0, locations: 0)
        #expect(AnonymizationRenderer(language: .en).render(report(replaced: zero)).contains("- Texts: 0"))
    }

    @Test func theCommandIsMarkedExperimentalAndTheResultPromisesL1Only() {
        let english = AnonymizationRenderer(language: .en).render(report(replaced: counts))
        #expect(english.contains("> The command is experimental: look the copy over before you publish or send it."))
        #expect(
            english.contains("the result check (level 1) passed. The audit does not guarantee that no data is left"))
        #expect(!english.contains("passed the checks"))
        let russian = AnonymizationRenderer(language: .ru).render(report(replaced: counts))
        #expect(russian.contains("> Команда экспериментальная: просмотрите копию перед публикацией или отправкой."))
        #expect(russian.contains("проверка результата (уровень 1) пройдена. Аудит не гарантирует отсутствия данных"))
        let refused = AnonymizationRenderer(language: .en).render(report(replaced: nil, outcome: .blocked))
        #expect(refused.contains("> The command is experimental"))
    }

    @Test func theJSONKeysAreStable() throws {
        let data = try JSONEncoder().encode(report(replaced: counts))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let replaced = try #require(root["replaced"] as? [String: Int])
        #expect(replaced == ["texts": 12, "numbers": 7, "formulas": 3, "sheetNames": 2, "locations": 1])
        #expect(root["anonymizationReportVersion"] as? Int == 1)
        #expect(root["stability"] as? String == "experimental")
        let none = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report(replaced: nil))) as? [String: Any]
        #expect(none?["replaced"] == nil)
    }
}
