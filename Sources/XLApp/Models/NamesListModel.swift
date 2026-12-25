import Foundation
import Observation
import XLCore
import XLPackage
import XLReport

/// The list of the names and links the plan can remove (design 4.2, 8; techcard NAME-001, 11.1). There may be
/// 200 000 names, so what is kept is their positions; the words are read from the workbook for the rows on the screen,
/// and a search reads them once more off the main actor. No SwiftUI here.
@MainActor @Observable
public final class NamesListModel {
    public enum Kind: Sendable, Equatable, CaseIterable {
        case names, links
    }

    /// A row of the list: a name by its position in the workbook, a link by its number.
    public struct RowID: Sendable, Hashable, Identifiable {
        public let kind: Kind
        public let value: UInt32
        public var id: Self { self }
    }

    public struct Row: Sendable, Equatable {
        /// The name, or the address of the link: as it is, this is the screen (profile `interface`).
        public let title: String
        /// The sheet and the group of a name; the part and the size of a link.
        public let detail: String
        /// What the name refers to, one line, cut; nil for a link. On the screen an address is text.
        public var reference: String?
    }

    public private(set) var kind: Kind
    /// nil: every group.
    public private(set) var group: NameGroup?
    public private(set) var query = ""
    /// What the list shows, in the order of the workbook.
    public private(set) var rows: [RowID] = []
    public private(set) var isSearching = false
    /// The workbook could not be read for the search: not the same as nothing found.
    public private(set) var searchFailed = false
    /// The words of the rows read so far.
    public private(set) var loaded: [RowID: Row] = [:]

    public var nameCount: Int { names.count }
    public var linkCount: Int { links.count }

    @ObservationIgnored private let source: NamesListSource
    /// Of the workbook: the saved list is for no one else.
    @ObservationIgnored let readers: FileReaders
    @ObservationIgnored private var fileTask: Task<Data, any Error>?
    /// The sheet is gone, or the workbook: nothing more is read.
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored private let names: [(index: UInt32, group: NameGroup)]
    @ObservationIgnored private let links: [UInt32]
    @ObservationIgnored private var wanted: Set<RowID> = []
    /// The rows on the screen; their words are kept when the others are dropped.
    @ObservationIgnored private var visible: Set<RowID> = []
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private(set) var searchTask: Task<Void, Never>?

    /// Rows read in one pass over the workbook.
    static let page = 200
    /// Words kept; a list scrolled through does not keep them all.
    static let cacheLimit = 4_000
    @ObservationIgnored var cacheLimit = NamesListModel.cacheLimit
    /// Characters of what a name refers to that are kept and shown; a formula may be thousands long.
    nonisolated static let referenceLimit = 200

    init(source: NamesListSource, readers: FileReaders, opportunities: [OptimizationOpportunity]) {
        self.source = source
        self.readers = readers
        let basis = opportunities.lazy.compactMap { $0.changeSet.book?.basis }.first
        let offered = Set(
            opportunities.compactMap { opportunity -> NameGroup? in
                if case .names(let group) = opportunity.changeSet.book?.part { group } else { nil }
            })
        names = (basis?.candidates ?? []).filter { offered.contains($0.group) }.map { ($0.index, $0.group) }
        let offersLinks = opportunities.contains { $0.changeSet.book?.part == .links }
        links =
            offersLinks
            ? (basis?.links.enumerated().filter { !$0.element.isHeld }.map { UInt32($0.offset + 1) } ?? [])
            : []
        kind = names.isEmpty ? .links : .names
        rows = shown()
    }

    func close() {
        isClosed = true
        loadTask?.cancel()
        searchTask?.cancel()
        fileTask?.cancel()
        wanted = []
        visible = []
        isSearching = false
    }

    // MARK: what is shown

    public func show(_ kind: Kind, group: NameGroup? = nil) {
        self.kind = kind
        self.group = group
        refresh()
    }

    public func search(_ text: String) {
        query = text
        refresh()
    }

    private func shown() -> [RowID] {
        switch kind {
        case .names:
            names.lazy.filter { [group] in group == nil || $0.group == group }
                .map { RowID(kind: .names, value: $0.index) }
        case .links:
            links.map { RowID(kind: .links, value: $0) }
        }
    }

    private func refresh() {
        guard !isClosed else { return }
        searchTask?.cancel()
        let all = shown()
        let text = query.trimmingCharacters(in: .whitespaces)
        searchFailed = false
        guard !text.isEmpty else {
            rows = all
            isSearching = false
            return
        }
        isSearching = true
        rows = []
        let kind = kind
        let source = source
        searchTask = Task { [weak self] in
            let search = Task.detached(priority: .userInitiated) {
                Self.matching(text, among: all, kind: kind, source: source)
            }
            let found = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            rows = found ?? []
            searchFailed = found == nil
            isSearching = false
        }
    }

    /// The rows whose name (for a link: address or part) holds `text`, whatever the case.
    private nonisolated static func matching(
        _ text: String, among all: [RowID], kind: Kind, source: NamesListSource
    ) -> [RowID]? {
        let values = all.map(\.value)
        let list = RemovedList(names: kind == .names ? values : [], links: kind == .links ? values : [])
        var found: Set<UInt32> = []
        do {
            try source.read(list) { row in
                switch row {
                case .name(let name, _):
                    if name.name.value.localizedCaseInsensitiveContains(text) { found.insert(UInt32(name.index)) }
                case .link(let link):
                    let words = [link.address?.value ?? "", link.part.rawValue]
                    if words.contains(where: { $0.localizedCaseInsensitiveContains(text) }) {
                        found.insert(UInt32(link.number))
                    }
                }
            }
        } catch {
            return nil
        }
        return all.filter { found.contains($0.value) }
    }

    // MARK: the words of the rows

    /// A row came onto the screen. Rows asked for at once are read in one pass.
    public func need(_ id: RowID, language: ReportLanguage) {
        guard !isClosed else { return }
        visible.insert(id)
        guard loaded[id] == nil else { return }
        wanted.insert(id)
        guard loadTask == nil else { return }
        loadTask = Task { [weak self] in await self?.read(language) }
    }

    /// A row left the screen.
    public func gone(_ id: RowID) {
        visible.remove(id)
    }

    private func read(_ language: ReportLanguage) async {
        // the rows of one screen appear one after another: wait for all of them
        await Task.yield()
        while !wanted.isEmpty, !Task.isCancelled {
            let batch = Array(
                wanted.sorted { ($0.kind == .names ? 0 : 1, $0.value) < ($1.kind == .names ? 0 : 1, $1.value) }
                    .prefix(Self.page))
            wanted.subtract(batch)
            let source = source
            let pass = Task.detached(priority: .userInitiated) {
                Self.words(of: batch, language: language, source: source)
            }
            let read = await withTaskCancellationHandler {
                await pass.value
            } onCancel: {
                pass.cancel()
            }
            guard !Task.isCancelled else { break }
            if loaded.count + read.count > cacheLimit { loaded = loaded.filter { visible.contains($0.key) } }
            loaded.merge(read) { _, new in new }
        }
        loadTask = nil
    }

    private nonisolated static func words(
        of batch: [RowID], language: ReportLanguage, source: NamesListSource
    ) -> [RowID: Row] {
        let localizer = Localizer(language: language)
        let list = RemovedList(
            names: batch.filter { $0.kind == .names }.map(\.value),
            links: batch.filter { $0.kind == .links }.map(\.value))
        let sheets = source.sheetNames
        var words: [RowID: Row] = [:]
        do {
            try source.read(list) { row in
                switch row {
                case .name(let name, let body):
                    words[RowID(kind: .names, value: UInt32(name.index))] = Row(
                        title: TextSafety.line(name.name.value),
                        detail: Self.detail(of: name, sheets: sheets, localizer: localizer),
                        reference: Self.reference(body))
                case .link(let link):
                    words[RowID(kind: .links, value: UInt32(link.number))] = Row(
                        title: "[\(link.number)] " + TextSafety.line(link.address?.value ?? "—"),
                        detail: TextSafety.line(link.part.rawValue) + " · " + localizer.byteCount(link.size))
                }
            }
        } catch {
            // the source went away: the rows stay empty, saving says why
        }
        return words
    }

    /// The sheet of a name of one sheet, its group, and that it is hidden.
    nonisolated static func detail(of name: RemovedName, sheets: [Int: String], localizer: Localizer) -> String {
        var words = [localizer.string("removed.group.\(key(name.group))")]
        if name.isHidden, name.group != .hidden { words.append(localizer.string("removed.group.hidden")) }
        if let sheet = name.sheet {
            let named = sheets[sheet].map { localizer.string("removed.sheet", [.literal(TextSafety.line($0))]) }
            words.insert(named ?? localizer.string("removed.tab", [.integer(Int64(sheet) + 1)]), at: 0)
        }
        return words.joined(separator: " · ")
    }

    private nonisolated static func reference(_ body: RemovedBody) -> String {
        let text = body.pieces.map { piece in
            switch piece {
            case .text(let text): text
            case .address(let address): address.value
            }
        }.joined()
        // cut before the line is cleaned: nothing past the limit is looked at
        let head = text.prefix(referenceLimit)
        return "=" + TextSafety.line(String(head)) + (head.endIndex < text.endIndex ? "…" : "")
    }

    private nonisolated static func key(_ group: NameGroup) -> String {
        switch group {
        case .broken: "broken"
        case .external: "external"
        case .ordinary: "ordinary"
        case .hidden: "hidden"
        }
    }

    // MARK: the file

    /// What the file holds: every name and link the list offers, whatever tab is open, group chosen or words
    /// searched: it is named after both (design 4.2: the whole list is a file). `CancellationError` once the list
    /// is closed: half a list is not to be written.
    func file(language: ReportLanguage) async throws -> Data {
        guard !isClosed else { throw CancellationError() }
        let list = RemovedList(names: names.map(\.index), links: links)
        let source = source
        let task = Task.detached(priority: .userInitiated) {
            let data = try source.file(list, language: language)
            try Task.checkCancellation()
            return data
        }
        fileTask = task
        let data = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        guard !isClosed else { throw CancellationError() }
        return data
    }
}
