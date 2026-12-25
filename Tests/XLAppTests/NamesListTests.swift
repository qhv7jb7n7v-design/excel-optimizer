import AppKit
import Foundation
import SwiftUI
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// The cards of names and links, the list of what goes and the export (design 4.2, 3, 6, 8; T18, T19).

private let card = NameCardID.card
private let links = OpportunityID(rawValue: "LINK-001")
private let broken = OpportunityID(rawValue: "NAME-001.broken")
private let ordinary = OpportunityID(rawValue: "NAME-001.ordinary")

/// The model of a fixture, its figures settled.
@MainActor
private func opened(_ fixture: String, in folder: Workfolder) async throws -> (AnalysisSession, OptimizationModel) {
    let (session, found) = await openedSession(try folder.copy(fixture))
    let model = try #require(found)
    await model.settle()
    return (session, model)
}

@MainActor
private func screen(_ model: OptimizationModel, _ language: ReportLanguage = .en) throws -> PlanScreen {
    try #require(model.planScreen(source: PlanSource(name: "Book.xlsx", size: 5_000), language: language))
}

@MainActor
@Suite struct NamesPlanTests {
    @Test func theCardOfNamesTakesTheTickedGroupsOnly() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened("NAME-001/pos_groups_all.xlsx", in: folder)

        #expect(model.selection.isDisjoint(with: [broken, ordinary]))
        #expect(model.nameTicks == [.broken])
        var names = try #require(try screen(model).cards.first { $0.id == card })
        #expect(!names.isSelected)
        #expect(names.groups.map(\.isTicked) == [true, false])

        model.toggle(card)
        #expect(model.selection.contains(broken) && !model.selection.contains(ordinary))
        #expect(model.requiredConfirmations == [.definedNameRemoval])
        model.toggle(ordinary)
        #expect(model.selection.contains(ordinary))
        #expect(model.requiredConfirmations == [.definedNameRemoval, .plainNameRemoval])
        await model.settle()
        names = try #require(try screen(model).cards.first { $0.id == card })
        #expect(names.isSelected && names.hasList && names.warning != nil)

        model.toggle(card)
        #expect(model.selection.isDisjoint(with: [broken, ordinary]))
        // the ticks stay for the next time, and a tick in a card that is off selects nothing
        #expect(model.nameTicks == [.broken, .ordinary])
        model.toggle(ordinary)
        #expect(model.selection.isDisjoint(with: [broken, ordinary]))
    }

    @Test func linksThatWaitAreShownAndNotHidden() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened("LINK-001/pos_after_names.xlsx", in: folder)

        var found = try screen(model)
        var linked = try #require(found.cards.first { $0.id == links })
        #expect(!model.notOffered.contains(links))
        #expect(linked.notes.contains { $0.hasPrefix("Can be removed once") }, "\(linked.notes)")
        let order = found.cards.map(\.id)
        #expect(order.firstIndex(of: links) == order.firstIndex(of: card).map { $0 + 1 })

        model.toggle(card)
        #expect(model.separate[links]?.isMeasured != true, "the figure was for other names")
        model.toggle(links)
        await model.settle()
        found = try screen(model)
        linked = try #require(found.cards.first { $0.id == links })
        #expect(linked.notes.contains("Links to remove: 1"), "\(linked.notes)")
        #expect(found.cards.map(\.id) == order, "a tick does not move the cards")
        #expect(!linked.notes.contains { $0.hasPrefix("Can be removed once") })
    }

    @Test func theWarningsOfTheSearchStandOnTheCardsAndInTheSheet() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened("NAME-001/neg_indirect.xlsx", in: folder)
        let proposal = try #require(model.proposal)
        try #require(proposal.findings.contains { $0.code.rawValue == "NAME-001.indirect" })
        model.toggle(card)

        let found = try screen(model)
        let warning = try #require(found.cards.first { $0.id == card }?.warning)
        #expect(warning.contains("INDIRECT"), "\(warning)")
        #expect(!found.notDone.contains { $0.code == "NAME-001.indirect" })
        let presented = ConfirmationPresenter(language: .en)
            .presentation(proposal: proposal, selection: model.selection)
        #expect(presented.warnings.contains { $0.contains("INDIRECT") }, "\(presented.warnings)")
    }

    @Test func theExportOfAResultTellsOfNamesAndLinksWithoutAddresses() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, model) = try await opened("LINK-001/pos_after_names.xlsx", in: folder)
        model.toggle(card)
        model.toggle(links)
        await model.settle()
        model.requestSave()
        model.confirm(Set(model.requiredConfirmations))
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let text = String(decoding: try session.exportOptimization(.markdown).data, as: UTF8.self)
        #expect(text.contains("## Names and links"), "\(text)")
        #expect(text.contains("Unused external links removed: 1"), "\(text)")
        #expect(!text.contains(".xlsx]") && !text.contains("file:///"))
        let json = String(decoding: try session.exportOptimization(.json).data, as: UTF8.self)
        #expect(json.contains("\"book\""))
    }

    /// Without the names that hold it no link goes: nothing to ask, and the copy is written without the operation.
    @Test func aLinkThatStaysIsNotAskedAbout() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, model) = try await opened("LINK-001/pos_after_names.xlsx", in: folder)
        model.toggle(links)
        await model.settle()
        try #require(model.selection.contains(links) && model.selection.count > 1)
        #expect(model.removal?.removedLinks.isEmpty == true)
        #expect(!model.writeSelection.contains(links))
        #expect(!model.requiredConfirmations.contains(.externalLinkRemoval))

        // with the names ticked the link goes, and is asked about
        model.toggle(card)
        await model.settle()
        #expect(model.writeSelection.contains(links))
        #expect(model.requiredConfirmations.contains(.externalLinkRemoval))
        model.toggle(card)
        await model.settle()

        model.requestSave()
        model.confirm(Set(model.requiredConfirmations))
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(!report.selected.contains(links) && !report.selected.isEmpty)
    }
}

@MainActor
@Suite struct NamesListTests {
    private func list(_ fixture: String, in folder: Workfolder) async throws -> (NamesListModel, OptimizationModel) {
        let (_, model) = try await opened(fixture, in: folder)
        return (try #require(await model.namesList()), model)
    }

    @Test func rowsAreReadWhenAskedForAndSearched() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)

        #expect(list.kind == .names && list.rows.count == list.nameCount && list.rows.count > 1)
        #expect(list.loaded.isEmpty)
        let first = try #require(list.rows.first)
        list.need(first, language: .en)
        await list.loadTask?.value
        let row = try #require(list.loaded[first])
        #expect(!row.title.isEmpty && !row.detail.isEmpty)
        #expect(list.loaded.count == 1)

        list.search(row.title.lowercased())
        await list.searchTask?.value
        #expect(list.rows.contains(first) && !list.isSearching)
        list.search("no such name anywhere")
        await list.searchTask?.value
        #expect(list.rows.isEmpty)
        list.search("")
        #expect(list.rows.count == list.nameCount)

        list.show(.names, group: .ordinary)
        #expect(!list.rows.isEmpty && list.rows.count < list.nameCount)
        list.show(.names, group: .external)
        #expect(list.rows.isEmpty)
    }

    @Test func aLinkShowsItsAddressAndTheFileDoesNot() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("LINK-001/pos_after_names.xlsx", in: folder)
        list.show(.links)
        let first = try #require(list.rows.first)
        list.need(first, language: .en)
        await list.loadTask?.value
        let row = try #require(list.loaded[first])
        #expect(row.title.hasPrefix("[1] ") && row.title.contains(".xls"), "\(row.title)")

        let address = String(row.title.dropFirst(4))
        let file = String(decoding: try await list.file(language: .en), as: UTF8.self)
        #expect(file.split(separator: "\n").count > 1 + list.linkCount)  // the names too
        #expect(!file.contains(address))
    }

    /// The file is named after names and links: it holds both, whatever the list shows now.
    @Test func theFileHoldsTheWholeList() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("LINK-001/pos_after_names.xlsx", in: folder)
        try #require(list.nameCount > 0 && list.linkCount > 0)
        // without the hashes: an address is hashed with a new key for each file
        func file() async throws -> [String] {
            String(decoding: try await list.file(language: .en), as: UTF8.self)
                .replacing(/[0-9a-f]{16}/, with: "#").split(separator: "\n").map(String.init)
        }
        let whole = try await file()
        #expect(whole.count == 1 + list.nameCount + list.linkCount)
        list.show(.links)
        #expect(try await file() == whole)
        list.show(.names, group: .broken)
        list.search("no such name anywhere")
        await list.searchTask?.value
        #expect(try await file() == whole)
    }

    @Test func aRowSaysWhatTheNameRefersTo() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        for id in list.rows { list.need(id, language: .en) }
        await list.loadTask?.value
        #expect(list.loaded.count == list.rows.count && !list.rows.isEmpty)
        #expect(list.loaded.values.allSatisfy { $0.reference?.hasPrefix("=") == true }, "\(list.loaded)")
        #expect(list.loaded.values.contains { $0.reference?.contains("#REF!") == true })
    }

    @Test func theLineOfANameSaysItsSheetAndThatItIsHidden() {
        let localizer = Localizer(language: .en)
        func line(_ sheet: Int?, _ group: NameGroup, hidden: Bool) -> String {
            let name = RemovedName(
                index: 0, name: SensitiveText(value: "Rate", sensitivity: .userName), sheet: sheet, group: group,
                isHidden: hidden)
            return NamesListModel.detail(of: name, sheets: [0: "Data"], localizer: localizer)
        }
        #expect(line(nil, .ordinary, hidden: false) == "ordinary")
        #expect(line(0, .broken, hidden: true) == "sheet “Data” · broken · hidden")
        #expect(line(4, .hidden, hidden: true) == "sheet no. 5 · hidden")
    }

    @Test func aHiddenNameIsMarked() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_hidden.xlsx", in: folder)
        for id in list.rows { list.need(id, language: .en) }
        await list.loadTask?.value
        #expect(list.loaded.values.contains { $0.detail.contains("hidden") })
    }

    @Test func closingTheSheetStopsTheReading() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        let host = NSHostingView(rootView: NamesListView(model: list, text: ReportText(language: .en), close: {}))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 640, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!list.isClosed)
        // the sheet is dismissed: its view leaves the window
        window.contentView = NSView()
        for _ in 0..<50 where !list.isClosed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(list.isClosed)
        #expect(list.loadTask?.isCancelled != false)
    }

    @Test func theWordsOfTheRowsOnTheScreenStayWhenTheCacheIsFull() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        let shown = try #require(list.rows.first)
        let passed = try #require(list.rows.last)
        #expect(shown != passed)
        list.cacheLimit = 1
        list.need(passed, language: .en)
        await list.loadTask?.value
        list.gone(passed)
        list.need(shown, language: .en)
        await list.loadTask?.value
        #expect(list.loaded[shown] != nil && list.loaded[passed] == nil)
        // the cache is full again, and the row on the screen keeps its words
        list.need(passed, language: .en)
        await list.loadTask?.value
        #expect(list.loaded[shown] != nil && list.loaded[passed] != nil)
    }

    @Test func aWorkbookThatCannotBeReadIsNotAnEmptySearch() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        // the same file, the same length, no workbook in it any more
        let url = folder.url.appending(path: "pos_groups_all.xlsx")
        let handle = try FileHandle(forWritingTo: url)
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(count: Int(length)))
        try handle.close()
        list.search("Bad")
        await list.searchTask?.value
        #expect(list.searchFailed && list.rows.isEmpty && !list.isSearching)
        list.search("")
        #expect(!list.searchFailed && !list.rows.isEmpty)
    }

    @Test func theListSheetIsNamedSoThatThePanelFindsIt() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 640, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let mark = NamesSheetWindow()
        window.contentView = NSHostingView(
            rootView: NamesListView(model: list, text: ReportText(language: .en), mark: mark, close: {}))
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<50 where window.identifier != AppSavePanel.namesListWindow {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.identifier == AppSavePanel.namesListWindow)
        #expect(mark.window === window)
        mark.closes()
        #expect(window.identifier != AppSavePanel.namesListWindow)
    }

    @Test func theListReadsTheOpenedWorkbookNotThePath() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, _) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        try FileManager.default.removeItem(at: folder.url.appending(path: "pos_groups_all.xlsx"))
        let first = try #require(list.rows.first)
        list.need(first, language: .en)
        await list.loadTask?.value
        #expect(list.loaded[first] != nil)
    }

    @Test func closingTheWorkbookStopsTheReading() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, model) = try await self.list("NAME-001/pos_groups_all.xlsx", in: folder)
        let first = try #require(list.rows.first)
        list.need(first, language: .en)
        list.search("a")
        // the window is closed or another file is opened
        model.shutDown()
        #expect(list.isClosed && !list.isSearching)
        #expect(list.loadTask?.isCancelled == true && list.searchTask?.isCancelled == true)
        await list.loadTask?.value
        await list.searchTask?.value
        #expect(list.loaded.isEmpty && list.rows.isEmpty)
        list.need(first, language: .en)
        #expect(list.loaded.isEmpty)
        await #expect(throws: CancellationError.self) { _ = try await list.file(language: .en) }
        #expect(await model.namesList() == nil)
    }

    @Test func theListNeverReplacesTheSource() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (list, model) = try await self.list("NAME-001/pos_ref_error.xlsx", in: folder)
        let source = folder.url.appending(path: "pos_ref_error.xlsx")
        let digest = try sha(source)
        let data = try await list.file(language: .en)
        #expect(model.isSource(source))
        let alias = folder.url.appending(path: "alias.txt")
        try FileManager.default.linkItem(at: source, to: alias)
        await #expect(throws: NamesListView.ListWriteError.self) {
            try await NamesListView.write(data, to: alias, isSource: model.isSource(alias), for: list.readers)
        }
        await #expect(throws: NamesListView.ListWriteError.self) {
            try await NamesListView.write(
                data, to: folder.url.appending(path: "a.xlsx"), isSource: false, for: list.readers)
        }
        let target = folder.url.appending(path: "list.txt")
        try await NamesListView.write(data, to: target, isSource: false, for: .owner)
        #expect(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o600)
        #expect(try sha(source) == digest)
    }
}
