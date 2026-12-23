import Foundation
import Observation
import XLCore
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
    }

    public private(set) var kind: Kind
    /// nil: every group.
    public private(set) var group: NameGroup?
    public private(set) var query = ""
    /// What the list shows, in the order of the workbook.
    public private(set) var rows: [RowID] = []
    public private(set) var isSearching = false
    /// The words of the rows read so far.
    public private(set) var loaded: [RowID: Row] = [:]

    public var nameCount: Int { names.count }
    public var linkCount: Int { links.count }

    @ObservationIgnored private let preflight: PreflightResult
    @ObservationIgnored private let names: [(index: UInt32, group: NameGroup)]
    @ObservationIgnored private let links: [UInt32]
    @ObservationIgnored private var wanted: Set<RowID> = []
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private(set) var searchTask: Task<Void, Never>?

    /// Rows read in one pass over the workbook.
    static let page = 200
    /// Words kept; a list scrolled through does not keep them all.
    static let cacheLimit = 4_000

    init(preflight: PreflightResult, opportunities: [OptimizationOpportunity]) {
        self.preflight = preflight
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
        searchTask?.cancel()
        let all = shown()
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            rows = all
            isSearching = false
            return
        }
        isSearching = true
        rows = []
        let kind = kind
        let preflight = preflight
        searchTask = Task { [weak self] in
            let search = Task.detached(priority: .userInitiated) {
                Self.matching(text, among: all, kind: kind, preflight: preflight)
            }
            let found = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            rows = found
            isSearching = false
        }
    }

    /// The rows whose name (for a link: address or part) holds `text`, whatever the case.
    private nonisolated static func matching(
        _ text: String, among all: [RowID], kind: Kind, preflight: PreflightResult
    ) -> [RowID] {
        let values = all.map(\.value)
        let list = RemovedList(names: kind == .names ? values : [], links: kind == .links ? values : [])
        var found: Set<UInt32> = []
        var next = values.makeIterator()
        do {
            try list.read(from: preflight) { row in
                switch row {
                case .name(let name, _):
                    if name.name.value.localizedCaseInsensitiveContains(text) { found.insert(UInt32(name.index)) }
                    _ = next.next()
                case .link(let link):
                    let words = [link.address?.value ?? "", link.part.rawValue]
                    if words.contains(where: { $0.localizedCaseInsensitiveContains(text) }) {
                        found.insert(UInt32(link.number))
                    }
                }
            }
        } catch {
            return []
        }
        return all.filter { found.contains($0.value) }
    }

    // MARK: the words of the rows

    /// A row came onto the screen. Rows asked for at once are read in one pass.
    public func need(_ id: RowID, language: ReportLanguage) {
        guard loaded[id] == nil else { return }
        wanted.insert(id)
        guard loadTask == nil else { return }
        loadTask = Task { [weak self] in await self?.read(language) }
    }

    private func read(_ language: ReportLanguage) async {
        // the rows of one screen appear one after another: wait for all of them
        await Task.yield()
        while !wanted.isEmpty, !Task.isCancelled {
            let batch = Array(
                wanted.sorted { ($0.kind == .names ? 0 : 1, $0.value) < ($1.kind == .names ? 0 : 1, $1.value) }
                    .prefix(Self.page))
            wanted.subtract(batch)
            let preflight = preflight
            let read = await Task.detached(priority: .userInitiated) {
                Self.words(of: batch, language: language, preflight: preflight)
            }.value
            if loaded.count + read.count > Self.cacheLimit { loaded = [:] }
            loaded.merge(read) { _, new in new }
        }
        loadTask = nil
    }

    private nonisolated static func words(
        of batch: [RowID], language: ReportLanguage, preflight: PreflightResult
    ) -> [RowID: Row] {
        let localizer = Localizer(language: language)
        let list = RemovedList(
            names: batch.filter { $0.kind == .names }.map(\.value),
            links: batch.filter { $0.kind == .links }.map(\.value))
        let sheets = sheetNames(preflight)
        var words: [RowID: Row] = [:]
        do {
            try list.read(from: preflight) { row in
                switch row {
                case .name(let name, _):
                    var detail = [localizer.string("removed.group.\(Self.key(name.group))")]
                    if let sheet = name.sheet {
                        detail.insert(
                            sheets[sheet].map(TextSafety.line)
                                ?? localizer.string("removed.tab", [.integer(Int64(sheet) + 1)]), at: 0)
                    }
                    words[RowID(kind: .names, value: UInt32(name.index))] = Row(
                        title: TextSafety.line(name.name.value), detail: detail.joined(separator: " · "))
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

    private nonisolated static func sheetNames(_ preflight: PreflightResult) -> [Int: String] {
        let named = (preflight.context?.sheets.entries ?? []).compactMap { entry -> (Int, String)? in
            guard let index = entry.index, case .value(let name) = entry.name else { return nil }
            return (index, name.value)
        }
        return Dictionary(named, uniquingKeysWith: { first, _ in first })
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

    /// What the file holds: the rows of the list as it is filtered by group, not by the search; in the format of
    /// `--removed-list` of `xlopt`, addresses as hashes.
    func file(language: ReportLanguage) async throws -> Data {
        let values = shown().map(\.value)
        let list = RemovedList(names: kind == .names ? values : [], links: kind == .links ? values : [])
        let preflight = preflight
        return try await Task.detached(priority: .userInitiated) {
            let sheets = Self.sheetNames(preflight).mapValues { SensitiveText(value: $0, sensitivity: .userName) }
            let renderer = RemovedListRenderer(
                language: language, redaction: .random(profile: .userJSON), sheets: sheets)
            return try renderer.file(list, from: preflight)
        }.value
    }
}
