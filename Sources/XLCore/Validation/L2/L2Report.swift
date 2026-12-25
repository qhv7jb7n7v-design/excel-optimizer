// L2: a written sheet still shows and computes what the source did, and only the declared changed (V-03; design 3.2,
// section 5; ADR-0012 §6); the workbook lost the declared names and links and nothing that is used (V-06; design 4.2). The report names parts, checks and rows, never a value or a text of the workbook.

public enum L2Check: String, Codable, Sendable, CaseIterable, Comparable {
    /// A cell with content, or an empty cell that is more than a style: address, attributes, children.
    case content
    /// What an empty place shows: the visible key of a cell, a row or a column.
    case visibleStyle
    /// Height, hiding, grouping and every other row attribute but the style and `spans`.
    case rowAttributes
    /// Width, hiding, grouping and every other column attribute but the style.
    case columnAttributes
    /// Everything of the sheet outside `sheetData`, `cols`, `dimension` and conditional formatting.
    case otherElements
    /// The last row and column with content.
    case boundary
    /// `dimension/@ref` is neither the source's nor the rectangle of the cells left.
    case dimension
    /// The sheet is not the source with exactly the declared changes.
    case undeclaredChange
    /// The numbers of the plan are not the numbers of what goes.
    case counts
    /// Conditional formatting: the blocks, or the rules that apply to a cell.
    case formatRules
    /// Names of the workbook: one is gone, added or changed other than declared, or a removed one is still used.
    case definedNames
    /// External links: other than the declared ones are gone.
    case externalLinks
    /// An `[N]` of a formula leads to another workbook than it did.
    case linkTargets
    /// Cell styles: a cell format has another sample or name, or a style that is in use is gone.
    case styles
    /// Something could not be read or decided: nothing is proven, so it is a difference.
    case unreadable

    public static func < (lhs: L2Check, rhs: L2Check) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        Self.allCases.firstIndex(of: self) ?? Self.allCases.count
    }
}

public struct L2Difference: Codable, Sendable, Hashable, Comparable {
    public let part: PartName
    public let check: L2Check
    /// nil: the difference is not in one row.
    public let row: Int?

    public init(part: PartName, check: L2Check, row: Int? = nil) {
        self.part = part
        self.check = check
        self.row = row
    }

    /// Part, then check, then row; a difference of the whole sheet first.
    public static func < (lhs: L2Difference, rhs: L2Difference) -> Bool {
        if lhs.part != rhs.part { return lhs.part < rhs.part }
        if lhs.check != rhs.check { return lhs.check < rhs.check }
        return (lhs.row ?? 0) < (rhs.row ?? 0)
    }
}

public struct L2Report: Codable, Sendable, Hashable {
    /// The list holds this many at most; `differenceCount` counts all.
    public static let listLimit = 100

    public let sheetsChecked: Int
    /// Parts looked through because names or links went, those sheets too, and the part that cell styles went from; 0 if
    /// nothing of this went. The parts of the source that are searched for the names of the styles are not counted.
    public let partsChecked: Int
    /// Sorted, without repeats.
    public let differences: [L2Difference]
    public let differenceCount: Int
    /// The operations a difference may come from, sorted: a hint for the way out that is offered, not a finding. Empty if
    /// none can be named. Nothing that decides about the copy reads it, `passed` least of all.
    public let suspects: [OpportunityID]
    public var passed: Bool { differenceCount == 0 }

    /// - Parameter plan: only to name `suspects`, from every difference and not only those of the list.
    init(sheetsChecked: Int, partsChecked: Int = 0, differences: [L2Difference], plan: ExecutionPlan) {
        self.init(
            sheetsChecked: sheetsChecked, partsChecked: partsChecked, differences: differences,
            suspects: L2Suspects.find(for: differences, in: plan))
    }

    public init(
        sheetsChecked: Int, partsChecked: Int = 0, differences: [L2Difference], suspects: [OpportunityID] = []
    ) {
        let sorted = Set(differences).sorted()
        self.sheetsChecked = sheetsChecked
        self.partsChecked = partsChecked
        self.differences = Array(sorted.prefix(Self.listLimit))
        differenceCount = sorted.count
        self.suspects = suspects
    }

    private enum CodingKeys: String, CodingKey {
        case sheetsChecked, partsChecked, differences, differenceCount, suspects
    }

    /// A report that lists differences and counts fewer is not decoded: it could pass for a passed one.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sheetsChecked = try container.decode(Int.self, forKey: .sheetsChecked)
        // reports before 0.4 have none
        partsChecked = try container.decodeIfPresent(Int.self, forKey: .partsChecked) ?? 0
        differences = try container.decode([L2Difference].self, forKey: .differences)
        differenceCount = try container.decode(Int.self, forKey: .differenceCount)
        // reports before 1.1 have none
        suspects = try container.decodeIfPresent([OpportunityID].self, forKey: .suspects) ?? []
        guard differences.count == min(differenceCount, Self.listLimit) else {
            throw DecodingError.dataCorruptedError(
                forKey: .differenceCount, in: container,
                debugDescription: "\(differenceCount) contradicts \(differences.count) differences")
        }
    }
}
