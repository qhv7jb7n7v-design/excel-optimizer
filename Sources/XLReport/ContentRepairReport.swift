import XLCore

// The report of a corrected workbook (design 7.1, T17): from the workbook the person opened to the copy, with the
// repair and the operations told apart. No text of a cell or a formula is here, not even as a hash: those are only in
// `ContentListFile`. The names of sheets, tables and defined names are, as in every report.
//
// Stable (ADR-0007, item 8): the order is that of the list of fixes, and there is no clock.

public struct ContentSizes: Codable, Sendable, Hashable {
    /// The workbook the person opened.
    public let source: Int64
    /// After the repair, before the operations; may be more than the source.
    public let corrected: Int64
    /// The saved copy.
    public let copy: Int64

    public init(source: Int64, corrected: Int64, copy: Int64) {
        self.source = source
        self.corrected = corrected
        self.copy = copy
    }

    /// Bytes taken off, negative when the file grew: by the repair, by the operations, by both.
    public var repairSaved: Int64 { source - corrected }
    public var operationsSaved: Int64 { corrected - copy }
    public var saved: Int64 { source - copy }
}

/// `ContentPlace` in a file.
public struct ContentPlaceEntry: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case cells, sheet, name, table, pivotTable, part, workbook
    }

    public let kind: Kind
    /// Of the sheet, the name, the table or the pivot table.
    public let name: SensitiveText?
    /// "B14:B20"
    public let range: String?
    /// Cells inside `range`.
    public let cells: Int?
    public let part: PartName?

    public init(_ place: ContentPlace) {
        var (name, range, cells, part): (SensitiveText?, String?, Int?, PartName?) = (nil, nil, nil, nil)
        switch place {
        case .cells(_, let sheet, let area, let count):
            (kind, name, range, cells) = (.cells, sheet, ContentWording.address(area), count)
        case .sheet(_, let sheet): (kind, name) = (.sheet, sheet)
        case .name(let own): (kind, name) = (.name, own)
        case .table(let own): (kind, name) = (.table, own)
        case .pivotTable(let own): (kind, name) = (.pivotTable, own)
        case .part(let own): (kind, part) = (.part, own)
        case .workbook: kind = .workbook
        }
        (self.name, self.range, self.cells, self.part) = (name, range, cells, part)
    }
}

public struct ContentFixEntry: Codable, Sendable, Hashable {
    public let kind: FixKind
    public let place: ContentPlaceEntry
    /// The other sheets with the same text.
    public let alsoAt: [ContentPlaceEntry]
    public let loss: ContentLossName
    /// Of a sheet that got another one: a name, not a text of the workbook.
    public let newName: SensitiveText?
    /// The old name stays there; only the author of the workbook can correct it.
    public let mentions: [ContentMentionEntry]

    public init(_ fix: ContentFix) {
        kind = fix.kind
        place = ContentPlaceEntry(fix.place)
        alsoAt = fix.alsoAt.map(ContentPlaceEntry.init)
        loss = ContentLossName(fix.loss)
        newName = fix.kind == .longSheetName && fix.after?.sensitivity == .userName ? fix.after : nil
        mentions = fix.mentions.filter { $0.count > 0 }.map(ContentMentionEntry.init)
    }
}

public struct ContentMentionEntry: Codable, Sendable, Hashable {
    public let kind: ContentMention.Kind
    public let part: PartName
    public let count: Int

    init(_ mention: ContentMention) {
        kind = mention.kind
        part = mention.part
        count = mention.count
    }
}

/// The fixes of one checkbox, in the order of the list.
public struct ContentFixGroup: Codable, Sendable, Hashable {
    public let consent: ConsentKind
    public let fixes: [ContentFixEntry]

    public init(consent: ConsentKind, fixes: [ContentFixEntry]) {
        self.consent = consent
        self.fixes = fixes
    }

    /// In the order of the checkboxes; also for a list that is not written yet.
    public static func groups(of fixes: [ContentFix]) throws(ContentError) -> [ContentFixGroup] {
        let own = Dictionary(fixes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return try ContentConsent.group(fixes).map { consent in
            ContentFixGroup(
                consent: consent.kind, fixes: consent.fixes.compactMap { own[$0].map(ContentFixEntry.init) })
        }
    }
}

/// The two checks of the corrected workbook against the original.
public struct ContentCheckEntry: Codable, Sendable, Hashable {
    public let l1: OptimizationL1
    /// Every difference between the two is on the list of fixes, and every fix is there.
    public let l2: ContentL2Report

    public var passed: Bool { l1.passed && l2.passed }
}

public struct ContentRepairReport: Codable, Sendable {
    public static let version = 1

    public let contentReportVersion: Int
    public let mode: ContentMode
    public let sizes: ContentSizes
    public let sourceSHA256: String
    public let correctedSHA256: String
    /// In the order of the checkboxes.
    public let groups: [ContentFixGroup]
    /// What stays as it is and has to be looked at; nil: a repair that has none.
    public let notes: [ContentNoteEntry]?
    /// Excel will calculate the workbook when it opens it.
    public let askedToRecalculate: Bool
    /// `calcChain`: Excel makes it anew.
    public let removedCalculationChain: Bool
    public let check: ContentCheckEntry
    /// The write that made the copy. Its sizes are from the workbook the person opened (`ExecutionReport.measured`),
    /// so its overhead holds what the repair added; its checks compare the copy with the corrected workbook.
    public let optimization: OptimizationReport

    public var fixCount: Int { groups.reduce(0) { $0 + $1.fixes.count } }

    /// `optimization` must be of a written copy.
    public init(
        repair: ContentReport, notes: [ContentNote] = [], copySize: Int64, optimization: OptimizationReport
    ) throws(ContentError) {
        contentReportVersion = Self.version
        mode = repair.mode
        sizes = ContentSizes(source: repair.sourceSize, corrected: repair.correctedSize, copy: copySize)
        sourceSHA256 = repair.sourceSHA256
        correctedSHA256 = repair.correctedSHA256
        groups = try ContentFixGroup.groups(of: repair.fixes)
        self.notes = repair.mode == .adapt || !notes.isEmpty ? notes.map(ContentNoteEntry.init) : nil
        askedToRecalculate = repair.askedToRecalculate
        removedCalculationChain = repair.removedCalculationChain
        check = ContentCheckEntry(l1: OptimizationL1(repair.l1), l2: repair.l2)
        self.optimization = optimization
    }
}
