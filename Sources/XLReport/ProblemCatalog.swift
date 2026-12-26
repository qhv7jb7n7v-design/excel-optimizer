import XLCore
import XLModules
import XLPackage

/// The topics of "Problems" (design 5.2, section 9), in the order they are listed.
public enum ProblemTopic: String, CaseIterable, Sendable {
    /// The workbook may not open in Excel: before everything else, and once more before a copy is saved
    /// (`OpeningWarning`).
    case opening
    case formulas, compatibility, links, names, styles, formatting, sheets, file
}

public struct ProblemKind: Sendable, Equatable {
    public let code: FindingCode
    public let topic: ProblemTopic
    /// What can fix it, as `md.optimize.opname.<id>` names it; nil when no operation does.
    public let operation: ModuleID?
}

/// Which findings are problems. A finding is one when its code is here, or when it is a warning or an error: an
/// unknown one goes under "file", so a new finding is not lost by a forgotten line. A new analyzer adds its codes
/// here and two texts for each:
/// `problem.<code>.why` and `problem.<code>.advice`.
public enum ProblemCatalog {
    public static let kinds: [ProblemKind] =
        kinds(
            .opening,
            [
                ("A-08.lostLinks", nil), ("A-08.lostColumns", nil), ("GSHEET-001.mayNotOpen", nil),
                ("A-01.noContentType", nil), ("A-01.brokenRelationship", nil), ("A-02.sheetPartMissing", nil),
                ("A-02.duplicateSheetName", nil), ("F-01.spaceInSheetPartName", nil),
                ("A-02.noVisibleSheet", nil),
            ] + OpeningRule.allCases.map { ("A-09.\($0.rawValue)", nil) })
        + kinds(
            .formulas,
            [
                ("A-08.brokenReferences", nil), ("A-08.brokenNames", nil), ("A-08.brokenPlaces", nil),
                ("A-08.savedErrors", nil), ("A-08.errorConstants", nil), ("A-08.noSavedValues", nil),
                ("A-08.unchecked", nil), ("A-08.uncheckedPlaces", nil),
                ("A-02.definedNamesWithRefError", "NAME-001.broken"), ("RANGE-003.brokenReferences", nil),
            ])
        + kinds(
            .compatibility,
            [
                ("GSHEET-001.frozenFormulas", nil), ("GSHEET-001.frozenErrors", nil),
                ("GSHEET-001.unknownFunctions", nil), ("GSHEET-001.unknownSaved", nil),
                ("GSHEET-001.textFormats", nil), ("GSHEET-001.origin", nil), ("A-02.mixedConformance", nil),
            ])
        + kinds(
            .links,
            [
                ("A-08.externalFormulas", nil), ("A-07.unusedLinks", "LINK-001"), ("A-07.heldByNames", "NAME-001"),
                ("A-02.externalLinksPresent", nil), ("A-02.externalReferenceMismatch", nil),
                ("A-03.externalImage", nil), ("A-07.linkNumberInUnknownPlace", nil),
            ])
        + kinds(
            .names,
            [
                ("A-06.unusedNames", "NAME-001"), ("A-02.duplicateDefinedName", nil),
                ("A-02.localSheetIdOutOfRange", nil), ("A-06.indirect", nil), ("A-06.vbaUnreadable", nil),
                ("A-06.linkListBroken", nil), ("A-06.sharedWorkbookHistory", nil), ("A-06.tooManyLinks", nil),
                ("A-06.tooManyMentions", nil), ("A-06.tooManyNames", nil), ("A-06.unreadablePart", nil),
            ])
        + kinds(
            .styles,
            [
                ("A-04.unusedNamedStyles", "STYLE-003"), ("A-04.heavyStyles", "STYLE-003"),
                ("STYLE-002.duplicateNamedStyles", "STYLE-002"), ("A-04.duplicateDxfs", nil), ("A-04.manyDxfs", nil),
                ("A-02.manyCellFormats", nil), ("A-02.manyCustomCellStyles", "STYLE-003"),
                ("A-02.styleCountMismatch", nil),
            ])
        + kinds(
            .formatting,
            [
                ("RANGE-001.tail", "RANGE-001"), ("RANGE-001.formatDependentFormulas", nil),
                ("RANGE-002.rowColumnStyles", "RANGE-002"), ("RANGE-003.duplicateRules", "RANGE-003"),
            ])
        + kinds(
            .sheets,
            [
                ("A-02.sheetRelationshipUnexpected", nil), ("A-02.sheetRelationshipUnlisted", nil),
                ("A-02.hiddenSheets", nil), ("A-02.veryHiddenSheets", nil), ("A-02.largeDimension", nil),
            ])
        + kinds(
            .file,
            [
                ("A-01.orphanPart", nil), ("A-01.overrideWithoutPart", nil), ("A-02.vbaInNonMacroWorkbook", nil),
                ("A-02.vbaProjectNotCfb", nil),
                ("A-03.exactDuplicates", nil), ("A-03.sameBytesAsOrphan", nil), ("A-03.oversizedResolution", nil),
                ("A-03.uncompressedBitmap", nil), ("A-03.formatMismatch", nil), ("A-03.brokenImageReference", nil),
            ])

    private static let byCode = Dictionary(kinds.map { ($0.code, $0) }, uniquingKeysWith: { first, _ in first })

    public static func kind(of code: FindingCode) -> ProblemKind? { byCode[code] }

    /// The cause stands in defined names. An operation may remove those that nothing uses, and then Excel opens the
    /// copy (checked 24.12.2026); formulas in cells and rules stay as they are.
    static func isInNames(_ finding: Finding) -> Bool {
        inNames.contains(finding.message.key)
    }

    private static let inNames: Set<String> = [
        "finding.A-08.lostLinksInNames", "finding.A-08.lostColumnsInNames", "finding.A-09.emptyName",
        "finding.A-09.nameWithoutSheet", "finding.A-09.nameSeparator", "finding.A-09.badAddressInNames",
        "finding.A-09.argumentCountInNames",
    ]

    /// Forms of a finding that do not keep Excel from opening the workbook, though the others of the same code do
    /// (card A-09, 2.2): they stay under their old topics and have their own two texts,
    /// `problem.<code>.whyMinor` and `.adviceMinor`.
    private static let minor: [String: ProblemTopic] = [
        "finding.A-01.brokenRelationshipOfProperties": .file, "finding.A-02.sheetPartMissingWithoutLink": .sheets,
    ]

    static func isMinor(_ finding: Finding) -> Bool { minor[finding.message.key] != nil }

    /// nil when the finding is only a note.
    public static func topic(of finding: Finding) -> ProblemTopic? {
        minor[finding.message.key] ?? byCode[finding.code]?.topic ?? (finding.severity == .info ? nil : .file)
    }

    /// Whether "Repair the Workbook" can answer for all that keeps this workbook from opening: with one cause left there
    /// is no copy, so nothing is promised about the others either.
    public static func isRepairable(_ findings: [Finding], policy: FormatPolicy, format: FormatInfo) -> Bool {
        // what `ContentPlanner` refuses
        guard policy.writeScope == .full, format.conformance != .strict,
            policy.writeBlockers.allSatisfy({ $0 == .brokenRelationship })
        else { return false }
        let causes = findings.filter { topic(of: $0) == .opening }
        return !causes.isEmpty && causes.allSatisfy { RepairFixer.mayFix($0, mainPart: format.mainPart) }
    }

    /// What Excel shows wrong in a workbook of Google Sheets that it opens, and "Adapt for Excel" can answer for. Only
    /// for the screens: a report does not speak of it.
    public static func isAdaptable(_ code: String) -> Bool { adaptable.contains(code) }

    private static let adaptable: Set<String> = [
        "GSHEET-001.frozenFormulas", "GSHEET-001.frozenErrors", "GSHEET-001.unknownFunctions",
        "GSHEET-001.unknownSaved",
    ]

    /// For the JSON report: `topic` of a finding.
    public static let topics = FindingTopics { topic(of: $0)?.rawValue }

    private static func kinds(_ topic: ProblemTopic, _ codes: [(String, String?)]) -> [ProblemKind] {
        codes.map { code, operation in
            ProblemKind(
                code: FindingCode(rawValue: code), topic: topic, operation: operation.map { ModuleID(rawValue: $0) })
        }
    }
}
