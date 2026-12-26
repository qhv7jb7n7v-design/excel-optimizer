import Foundation
import Testing
import XLCore
import XLReport

@testable import XLApp

/// "What we removed from the workbook" against the copy itself.
@MainActor @Suite struct CleanupTests {
    /// Writes a copy with everything offered; the copy is read again for what is left.
    private func written(_ fixture: String) async throws -> (Cleanup, before: PlanProposal, after: PlanProposal) {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy(fixture))
        let model = try #require(found)
        await model.settle()
        let before = try #require(model.proposal)
        model.select(Set(before.opportunities.map(\.id)), true)
        #expect(model.cleanup == nil)
        model.requestSave(granted: Set(WriteConfirmation.allCases))
        let copy = folder.url.appending(path: "copy." + URL(filePath: fixture).pathExtension)
        model.save(to: copy)
        await model.writeTask?.value
        let cleanup = try #require(model.cleanup, "\(fixture): \(model.phase)")
        withExtendedLifetime(session) {}
        let (again, left) = await openedSession(copy)
        await left?.settle()
        withExtendedLifetime(again) {}
        return (cleanup, before, try #require(left?.proposal))
    }

    private func names(_ proposal: PlanProposal) -> Int {
        proposal.opportunities.compactMap { $0.changeSet.book?.basis.candidates.count }.max() ?? 0
    }

    @Test(arguments: [
        ("NAME-001/pos_groups_all.xlsx", [Cleanup.Kind.names]), ("LINK-001/pos_after_names.xlsx", [.names, .links]),
        ("RANGE-001/pos_data_and_form.xlsx", [.cells]), ("RANGE-003/pos_exact_copy.xlsx", [.rules]),
        ("STYLE-002/pos_merge_basic.xlsx", [.styles]), ("STYLE-003/pos_macro_book.xlsm", [.styles]),
        ("PKG-003/pos_calcchain.xlsx", [.calcChain]), ("META-001/pos_printer_settings.xlsx", [.printer]),
    ])
    func theCopyNoLongerHasWhatIsNamed(fixture: String, kinds: [Cleanup.Kind]) async throws {
        let (cleanup, before, after) = try await written(fixture)
        let shown = cleanup.items.map(\.kind)
        #expect(Set(shown).isSuperset(of: kinds), "\(fixture): \(cleanup.items)")
        #expect(
            cleanup.items.allSatisfy { $0.removed > 0 && ($0.before ?? 0) >= $0.removed },
            "\(fixture): \(cleanup.items)")
        if let gone = cleanup.items.first(where: { $0.kind == .names }) {
            #expect(
                gone.before
                    == before.opportunities.lazy.compactMap { $0.changeSet.book?.basis }.first.map { Int64($0.names) })
            #expect(names(before) - names(after) == Int(gone.removed), "\(fixture)")
        }
        // no cells are offered again
        for operation in after.opportunities where kinds.contains(.cells) {
            #expect(
                operation.changeSet.changes.allSatisfy { change in
                    if case .editSheet(let edit) = change.action { return edit.cells == nil }
                    return true
                })
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theWordsOfTheScreen(language: ReportLanguage) {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let shown = presenter.cleaned(
            Cleanup(
                items: [
                    .init(kind: .names, removed: 28_162, before: 28_231), .init(kind: .rules, removed: 5, before: nil),
                    .init(kind: .calcChain, removed: 133_300, before: 133_300),
                ], packed: 2_000_000))
        #expect(shown.title == l.t(.simpleCleanedTitle))
        #expect(
            shown.rows.map(\.title)
                == [.simpleCleanedNames, .simpleCleanedRules, .simpleCleanedCalcChain].map { (key: UIKey) in l.t(key) })
        let size = l.byteCount(133_300)
        #expect(shown.rows.map(\.change) == ["\(l.integer(28_231)) → 69", nil, "\(size) → 0"])
        #expect(shown.rows.map(\.removed) == ["(−\(l.integer(28_162)))", "(−5)", "(−\(size))"])
        #expect(shown.rows[0].spoken.contains(l.integer(28_231)) && shown.rows[0].spoken.contains("69"))
        #expect(shown.note == l.t(.simpleCleanedPacked, [.literal(l.byteCount(2_000_000))]))
        // no heading over nothing, and no garbage that was not there
        let packed = presenter.cleaned(Cleanup(items: [], packed: 2_000_000))
        #expect(packed.title == nil && packed.rows.isEmpty && packed.note == l.t(.simpleCleanedNothing))
    }
}
