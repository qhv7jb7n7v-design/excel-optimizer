import XLCore
import XLModules
import XLPackage

/// The facts of A-02 that the screen and the Markdown section show (design 1.7 §3, §5). `Observed` values
/// stay as they are, so "no data" and its reason reach the reader; `dimension` is raw text from the file.
public struct StructureDigest: Sendable {
    public struct Sheet: Sendable {
        public let index: Int?
        public let name: Observed<SensitiveText>  // unavailable → show `part`
        public let part: PartName?
        public let kind: SheetKind?
        public let state: Observed<SheetState>
        public let dimension: Observed<String>
        public let tableCount, pivotTableCount, chartCount: Int
    }

    public let isPackageLevelOnly: Bool  // .xlsb
    public let sheetOrderKnown: Bool
    public let sheets: [Sheet]  // tab order
    public let definedNames: Observed<DefinedNameCounts>
    public let macros: MacroSummary  // `vba?.isSigned` is the VBA signature
    public let externalLinks: [ExternalLinkInfo]  // `target` is an address: hash it in an export
    public let styles: Observed<StyleCounts>

    public init(_ structure: WorkbookStructure) {
        isPackageLevelOnly = structure.isPackageLevelOnly
        sheetOrderKnown = structure.sheetOrderKnown
        sheets = structure.sheets.map { sheet in
            Sheet(
                index: sheet.index, name: sheet.name, part: sheet.part, kind: sheet.kind, state: sheet.state,
                dimension: sheet.dimension, tableCount: sheet.tables.count,
                pivotTableCount: sheet.pivotTables.count, chartCount: sheet.chartCount)
        }
        definedNames = structure.definedNames
        macros = structure.macros
        externalLinks = structure.externalLinks
        styles = structure.styles
    }
}
