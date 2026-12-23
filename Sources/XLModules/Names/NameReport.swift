// What A-06 (names) and A-07 (external links) say: counts, reasons and short lists (design 4.2, 4.3). Bodies of names
// are never here, they may hold data or an address.

import XLCore

public struct NameReport: AnalyzerReport {
    public static let schemaVersion = 1

    /// Names listed one by one; the rest are only counted.
    public static let listLimit = 200

    /// `definedName` elements; nil: the names were not read.
    public let total: Int?
    public let broken: Int
    /// Pointing to other workbooks.
    public let external: Int
    public let hidden: Int
    /// Every group, in the order of `ReportedGroup`; empty when usage is not decided.
    public let unused: [NameGroupCount]
    /// Why names in use stay; only the reasons that hold anything.
    public let kept: [KeptNames]
    /// The first `listLimit` unused names, in the order of the workbook.
    public let listed: [UnusedName]
    public let unlisted: Int
    public let state: BookState

    public var unusedCount: Int { unused.reduce(0) { $0 + $1.count } }

    public init(
        total: Int? = 0, broken: Int = 0, external: Int = 0, hidden: Int = 0, unused: [NameGroupCount] = [],
        kept: [KeptNames] = [], listed: [UnusedName] = [], unlisted: Int = 0, state: BookState = BookState()
    ) {
        self.total = total
        self.broken = broken
        self.external = external
        self.hidden = hidden
        self.unused = unused
        self.kept = kept
        self.listed = listed
        self.unlisted = unlisted
        self.state = state
    }
}

public struct LinkReport: AnalyzerReport {
    public static let schemaVersion = 1

    public static let listLimit = 200

    public let total: Int
    /// The first `listLimit` links.
    public let links: [LinkEntry]
    public let unlisted: Int
    /// What can go while every name stays; nil: not decided.
    public let freeNow: LinkAmount?
    /// What can go once every unused name is removed, `freeNow` included.
    public let freeAfterNames: LinkAmount?
    /// The number of a link that stays would change where it is not edited.
    public let isRefused: Bool
    /// The workbook has defined names too: what `state` says is then said under A-06.
    public let hasNames: Bool
    public let state: BookState

    /// Links that only unused names hold; nil: not decided, or refused now.
    public var heldByNames: Int? {
        guard !isRefused, let freeNow, let freeAfterNames else { return nil }
        return freeAfterNames.count - freeNow.count
    }

    public init(
        total: Int = 0, links: [LinkEntry] = [], unlisted: Int = 0, freeNow: LinkAmount? = nil,
        freeAfterNames: LinkAmount? = nil, isRefused: Bool = false, hasNames: Bool = false,
        state: BookState = BookState()
    ) {
        self.total = total
        self.links = links
        self.unlisted = unlisted
        self.freeNow = freeNow
        self.freeAfterNames = freeAfterNames
        self.isRefused = isRefused
        self.hasNames = hasNames
        self.state = state
    }
}

/// What holds for the names and the links of a workbook alike.
public struct BookState: Codable, Sendable, Equatable {
    /// Why nothing may be removed.
    public let obstacles: [BookObstacle]
    /// The parts behind `unreadablePart`.
    public let unreadable: [PartName]
    /// What the search cannot see.
    public let warnings: [BookWarning]
    /// false: no copy of this workbook may be written with changes of this kind, whatever the names are.
    public let isCopyAllowed: Bool

    public init(
        obstacles: [BookObstacle] = [], unreadable: [PartName] = [], warnings: [BookWarning] = [],
        isCopyAllowed: Bool = true
    ) {
        self.obstacles = obstacles
        self.unreadable = unreadable
        self.warnings = warnings
        self.isCopyAllowed = isCopyAllowed
    }
}

public enum BookObstacle: String, Codable, Sendable, CaseIterable {
    case sharedWorkbookHistory, unreadablePart, linkListBroken, tooManyNames, tooManyLinks, tooManyMentions
}

public enum BookWarning: String, Codable, Sendable, CaseIterable {
    case indirect, vba, vbaUnreadable, powerQuery, activeXBinary
}

/// Why a name stays.
public enum NameKeepReason: String, Codable, Sendable, CaseIterable {
    case builtin, slicer, queryTable, solver, customView, macro, notOneWord, duplicate, unreadableScope,
        powerQueryList, vbaUnreadable, mentioned, inQuery, inMacro, liveName, indirect
}

/// `NameGroup` in words: the report does not show its numbers.
public enum ReportedGroup: String, Codable, Sendable, CaseIterable {
    case broken, external, ordinary, hidden

    init(_ group: NameGroup) {
        switch group {
        case .broken: self = .broken
        case .external: self = .external
        case .ordinary: self = .ordinary
        case .hidden: self = .hidden
        }
    }
}

public struct NameGroupCount: Codable, Sendable, Equatable {
    public let group: ReportedGroup
    public let count: Int

    public init(group: ReportedGroup, count: Int) {
        self.group = group
        self.count = count
    }
}

public struct KeptNames: Codable, Sendable, Equatable {
    public let reason: NameKeepReason
    public let count: Int

    public init(reason: NameKeepReason, count: Int) {
        self.reason = reason
        self.count = count
    }
}

public struct UnusedName: Codable, Sendable {
    public let name: SensitiveText
    /// The sheet the name belongs to; nil: the whole workbook, or the order of the sheets is not known.
    public let sheet: SensitiveText?
    public let group: ReportedGroup
    public let isHidden: Bool

    public init(name: SensitiveText, sheet: SensitiveText?, group: ReportedGroup, isHidden: Bool) {
        self.name = name
        self.sheet = sheet
        self.group = group
        self.isHidden = isHidden
    }
}

public struct LinkAmount: Codable, Sendable, Equatable {
    public let count: Int
    /// Compressed, the `.rels` of the parts included.
    public let bytes: Int64

    public init(count: Int, bytes: Int64) {
        self.count = count
        self.bytes = bytes
    }
}

public struct LinkEntry: Codable, Sendable {
    /// `[N]` in formulas; nil: the list of links could not be read.
    public let number: Int?
    public let part: PartName
    /// Compressed, its `.rels` included.
    public let bytes: Int64
    public let address: Observed<SensitiveText>
    public let status: LinkStatus?

    public init(number: Int?, part: PartName, bytes: Int64, address: Observed<SensitiveText>, status: LinkStatus?) {
        self.number = number
        self.part = part
        self.bytes = bytes
        self.address = address
        self.status = status
    }
}

public enum LinkStatus: String, Codable, Sendable, CaseIterable {
    /// Nothing refers to it.
    case unused
    /// Only unused names refer to it.
    case heldByNames
    case used
}
