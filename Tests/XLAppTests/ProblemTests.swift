import Foundation
import Testing
import XLCore
import XLReport

@testable import XLApp

@MainActor private func screen(_ fixture: String, _ language: ReportLanguage) async throws -> ReportScreen {
    let folder = try Workfolder()
    defer { folder.remove() }
    let (session, _) = await openedSession(try folder.copy(fixture))
    guard case .report(let result) = session.state else { throw ExportError.noReport }
    return ReportPresenter(language: language).screen(result)
}

@MainActor @Suite(.serialized) struct ProblemScreenTests {
    /// Every finding of the screen is a problem or a note, not both.
    @Test(arguments: ["A-02/pos_sheet_states.xlsx", "A-03/pos_exact_duplicates.xlsx"])
    func everyFindingIsShownOnce(fixture: String) async throws {
        let screen = try await screen(fixture, .en)
        let all = screen.findingGroups.flatMap(\.rows)
        let problems = screen.problems.flatMap(\.rows)
        let notes = screen.noteGroups.flatMap(\.rows)
        try #require(!all.isEmpty && !problems.isEmpty)
        let problemCodes = Set(problems.map(\.finding.code))
        #expect(problemCodes.isDisjoint(with: notes.map(\.code)))
        #expect(problemCodes.union(notes.map(\.code)) == Set(all.map(\.code)))
        #expect(notes.count == all.count { !problemCodes.contains($0.code) })
        #expect(Set(problems.map(\.id)).count == problems.count)
    }

    @Test(arguments: ReportLanguage.allCases)
    func aProblemSaysWhatToDoAndWhereItIs(language: ReportLanguage) async throws {
        let screen = try await screen("A-02/pos_sheet_states.xlsx", language)
        let topic = try #require(screen.problems.first { $0.topic == .sheets })
        #expect(topic.title == (language == .ru ? "Листы" : "Sheets"))
        let row = try #require(topic.rows.first { $0.finding.code == "A-02.hiddenSheets" })
        // a note is not a threat
        #expect(row.finding.severity == .info)
        #expect(row.why?.label == (language == .ru ? "Почему важно" : "Why it matters"))
        #expect(row.advice?.label == (language == .ru ? "Что делать" : "What to do"))
        #expect(row.why?.value.isEmpty == false && row.advice?.value.isEmpty == false)
        #expect(row.fix == nil)
        #expect(!row.finding.objects.isEmpty && !row.finding.module.isEmpty)
        #expect(!row.finding.message.contains("md.") && !row.finding.message.isEmpty)
    }
}
