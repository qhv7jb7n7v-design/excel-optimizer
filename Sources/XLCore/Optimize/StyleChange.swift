// A change of `xl/styles.xml` that depends on what else is selected (ADR-0014, design 5.2 §3): STYLE-003 and STYLE-002.
// As with the names and links of a book, modules give one unchanging basis and their own part of it; the Planner turns
// a selection into an edit. The basis holds numbers only, never a name of a style or a look, and it goes into no report.
//
// Everything here is numbered from 0, as `xfId` is.

/// What one opportunity asks for. All opportunities of a plan carry equal bases.
public struct StyleChange: Codable, Sendable, Hashable {
    public let basis: StyleBasis
    public let part: StyleChangePart

    public init(basis: StyleBasis, part: StyleChangePart) {
        self.basis = basis
        self.part = part
    }
}

public enum StyleChangePart: String, Codable, Sendable, Hashable, CaseIterable {
    /// STYLE-003: the names nothing uses.
    case unusedNames
    /// STYLE-002: names of one look become one.
    case equalNames
}

public struct StyleBasis: Codable, Sendable, Hashable {
    /// `xl/styles.xml`.
    public let part: PartName
    /// All `cellStyleXfs/xf`: the samples the names point to.
    public let samples: Int
    /// All `cellXfs/xf`.
    public let formats: Int
    /// How many `xfId` written in `cellXfs` point to each sample; as many as `samples`. A format without the attribute
    /// is on sample 0 and is not counted.
    public let formatsBySample: [UInt32]
    /// All `cellStyle`, in the order of the file.
    public let names: [StyleName]

    public init(part: PartName, samples: Int, formats: Int, formatsBySample: [UInt32], names: [StyleName]) {
        self.part = part
        self.samples = samples
        self.formats = formats
        self.formatsBySample = formatsBySample
        self.names = names
    }
}

public struct StyleName: Codable, Sendable, Hashable {
    public let sample: UInt32
    /// STYLE-003 may take it out.
    public let isUnused: Bool
    /// nil: it takes no part in the merge.
    public let twin: StyleTwin?
    /// Its sample is that of `Normal` or of a cell without a format.
    public let isNormal: Bool

    public init(sample: UInt32, isUnused: Bool, twin: StyleTwin? = nil, isNormal: Bool = false) {
        self.sample = sample
        self.isUnused = isUnused
        self.twin = twin
        self.isNormal = isNormal
    }
}

public struct StyleTwin: Codable, Sendable, Hashable {
    /// Names of one look have one number.
    public let look: UInt32
    /// The place among them, no two the same; the lowest of those left stays.
    public let rank: UInt32
    public let canGo: Bool

    public init(look: UInt32, rank: UInt32, canGo: Bool) {
        self.look = look
        self.rank = rank
        self.canGo = canGo
    }
}

/// An edit of `xl/styles.xml`. Made by the Planner only.
public struct StyleSheetEdit: Codable, Sendable, Hashable {
    /// `cellStyles/cellStyle` to cut.
    public let names: IndexedCut?
    /// `cellStyleXfs/xf` to cut.
    public let samples: IndexedCut?
    /// `xfId` of `cellStyle` and of `cellXfs/xf`.
    public let sampleMoves: NumberMoves?

    public init(names: IndexedCut? = nil, samples: IndexedCut? = nil, sampleMoves: NumberMoves? = nil) {
        self.names = names
        self.samples = samples
        self.sampleMoves = sampleMoves
    }
}

/// New numbers of one list. Two old ones may become one, unlike in `LinkNumbers`.
public struct NumberMoves: Codable, Sendable, Hashable {
    /// Only what changes, sorted by the old number.
    public let moves: [NumberMove]
    /// How many of these numbers the source holds, the elements this plan cuts included; any other count aborts the
    /// write.
    public let expected: Int

    public init(moves: [NumberMove], expected: Int) {
        self.moves = moves.sorted { $0.old < $1.old }
        self.expected = expected
    }
}

public struct NumberMove: Codable, Sendable, Hashable {
    public let old: UInt32
    public let new: UInt32
    /// To another element, not only to its new place.
    public let isMerge: Bool

    public init(old: UInt32, new: UInt32, isMerge: Bool = false) {
        self.old = old
        self.new = new
        self.isMerge = isMerge
    }
}

/// What became of the styles.
public struct StyleOutcome: Codable, Sendable, Hashable {
    public let unusedNames: Int
    public let mergedNames: Int
    public let removedSamples: Int
    /// Cell formats went to the sample of `Normal`. Excel drops empty cells of such a format, so the used range of a
    /// sheet, and Ctrl+End with it, may get smaller.
    public let mergesIntoNormal: Bool

    public init(unusedNames: Int, mergedNames: Int, removedSamples: Int, mergesIntoNormal: Bool = false) {
        self.unusedNames = unusedNames
        self.mergedNames = mergedNames
        self.removedSamples = removedSamples
        self.mergesIntoNormal = mergesIntoNormal
    }
}

extension StyleBasis {
    /// `StyleOutcome.mergedNames` of a plan with STYLE-002: without STYLE-003 (`withUnused` false) the merge takes the
    /// unused twins too.
    public func mergedNames(withUnused: Bool) -> Int {
        let selection = StyleSelection(
            basis: self, unusedNames: withUnused ? OpportunityID(rawValue: "STYLE-003") : nil,
            equalNames: OpportunityID(rawValue: "STYLE-002"))
        return StyleResolver(selection)?.resolve().outcome.mergedNames ?? 0
    }
}
