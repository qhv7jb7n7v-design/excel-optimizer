// A change of the workbook that depends on what else is selected (ADR-0013, design 4.2 §3): NAME-001 and LINK-001.
// Modules give one unchanging graph, `BookBasis`, and their own part of it; the Planner turns a selection into
// changes of parts. The basis holds numbers only, never a name, a body or an address, and it goes into no report.

/// The part of the graph one opportunity asks for. All opportunities of a plan carry equal bases.
public struct BookChange: Codable, Sendable, Hashable {
    public let basis: BookBasis
    public let part: BookChangePart

    public init(basis: BookBasis, part: BookChangePart) {
        self.basis = basis
        self.part = part
    }
}

public enum BookChangePart: Sendable, Hashable {
    /// NAME-001: the unused names of one group.
    case names(NameGroup)
    /// LINK-001: the external links nothing holds.
    case links
}

/// The group of an unused name; each is an operation of its own.
public enum NameGroup: UInt8, Codable, Sendable, CaseIterable {
    case broken, external, ordinary, hidden
}

public struct BookBasis: Codable, Sendable, Hashable {
    public let workbook: PartName
    /// All `definedName` elements, checked when the part is edited.
    public let names: Int
    /// The unused names, by index.
    public let candidates: [NameCandidate]
    /// `externalReference` elements in their order; the number of a link is its position + 1.
    public let links: [BookLink]
    /// Where `[N]` stands outside `candidates`. The workbook itself may be here: the names in use and whatever else in
    /// it is no candidate.
    public let places: [NumberedPart]
    /// The names that may keep Excel from opening the workbook, by index, used ones too. The write has no use for them:
    /// they are for what is said about the copy before it is made.
    public let blockingNames: [UInt32]

    public init(
        workbook: PartName, names: Int, candidates: [NameCandidate], links: [BookLink], places: [NumberedPart],
        blockingNames: [UInt32] = []
    ) {
        self.workbook = workbook
        self.names = names
        self.candidates = candidates
        self.links = links
        self.places = places
        self.blockingNames = blockingNames
    }
}

public struct NameCandidate: Codable, Sendable, Hashable {
    /// Position among the `definedName` elements; the text of a name is no key.
    public let index: UInt32
    public let group: NameGroup
    /// Candidates its body mentions, words of text constants included.
    public let names: [UInt32]
    /// Every `[N]` of its body, in constants and table columns too: these links stay while the name does.
    public let holds: [UInt32]
    /// Only the `[N]` that are renumbered: for `LinkNumbers.expected`.
    public let numbers: [LinkCount]

    public init(index: UInt32, group: NameGroup, names: [UInt32], holds: [UInt32], numbers: [LinkCount]) {
        self.index = index
        self.group = group
        self.names = names
        self.holds = holds
        self.numbers = numbers
    }
}

public struct BookLink: Codable, Sendable, Hashable {
    public let part: PartName
    public let relationship: String
    /// Whether the package holds the `.rels` of `part`, whatever the part itself says: a DDE link may have none, and
    /// a plan must not delete a part that is not there.
    public let hasRelationships: Bool
    /// By a formula, a live name, a text, an unknown place or another relationship.
    public let isHeld: Bool
    /// False: its number stands, among other places, where we do not edit (`oleObject/@link` too).
    public let isMovable: Bool

    public init(part: PartName, relationship: String, hasRelationships: Bool, isHeld: Bool, isMovable: Bool) {
        self.part = part
        self.relationship = relationship
        self.hasRelationships = hasRelationships
        self.isHeld = isHeld
        self.isMovable = isMovable
    }
}

/// How many times the number of a link stands somewhere.
public struct LinkCount: Codable, Sendable, Hashable {
    public let number: UInt32
    public let count: Int

    public init(number: UInt32, count: Int) {
        self.number = number
        self.count = count
    }
}

public struct NumberedPart: Codable, Sendable, Hashable {
    public let part: PartName
    public let isSheet: Bool
    /// Only what may be renumbered.
    public let counts: [LinkCount]

    public init(part: PartName, isSheet: Bool, counts: [LinkCount]) {
        self.part = part
        self.isSheet = isSheet
        self.counts = counts
    }
}

public struct LinkMove: Codable, Sendable, Hashable {
    public let old: UInt32
    public let new: UInt32

    public init(old: UInt32, new: UInt32) {
        self.old = old
        self.new = new
    }
}

/// The renumbering of `[N]` in one part.
public struct LinkNumbers: Codable, Sendable, Hashable {
    /// Only what changes, sorted by the old number.
    public let moves: [LinkMove]
    /// How many numbers of `moves` the source of the part holds, the names and rules this plan cuts included; any
    /// other count aborts the write.
    public let expected: Int

    public init(moves: [LinkMove], expected: Int) {
        self.moves = moves.sorted { $0.old < $1.old }
        self.expected = expected
    }
}

/// Elements cut by their position among the elements of one kind.
public struct IndexedCut: Codable, Sendable, Hashable {
    /// All of that kind in the source, checked.
    public let total: Int
    /// Sorted.
    public let indices: [UInt32]

    public init(total: Int, indices: [UInt32]) {
        self.total = total
        self.indices = indices.sorted()
    }
}

/// An edit of a part with formulas that is not a sheet: the workbook, charts, drawings, tables, VML. Made by the
/// Planner only.
public struct FormulaPartEdit: Codable, Sendable, Hashable {
    public let elements: [XMLEdit]
    /// `definedName` elements to cut.
    public let names: IndexedCut?
    /// `externalReference` elements to cut.
    public let links: IndexedCut?
    public let numbers: LinkNumbers?

    public init(
        elements: [XMLEdit] = [], names: IndexedCut? = nil, links: IndexedCut? = nil, numbers: LinkNumbers? = nil
    ) {
        self.elements = elements
        self.names = names
        self.links = links
        self.numbers = numbers
    }
}

/// What the selected opportunities ask of the workbook together: the one basis and who asked for what.
struct BookSelection: Sendable, Equatable {
    let basis: BookBasis
    let names: [NameGroup: OpportunityID]
    let links: OpportunityID?

    /// Sorted.
    var owners: [OpportunityID] { (Array(names.values) + [links].compactMap(\.self)).sorted() }
}

// MARK: - JSON: `{"kind": <case>, <named fields>}` (ADR-0008 §7)

extension BookChangePart: Codable {
    private enum Kind: String, Codable { case names, links }
    private enum CodingKeys: String, CodingKey { case kind, group }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .names: self = .names(try container.decode(NameGroup.self, forKey: .group))
        case .links: self = .links
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .names(let group):
            try container.encode(Kind.names, forKey: .kind)
            try container.encode(group, forKey: .group)
        case .links: try container.encode(Kind.links, forKey: .kind)
        }
    }
}
