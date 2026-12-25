@_exported import XLCore

// Analyzers and optimizers live here; the first ones arrive with task 1.6.

/// The modules of a release. A module knows nothing about the others.
public enum ModuleCatalog {
    /// The analyzers the CLI and the app run: those of 0.1, A-05 since 0.3 (design 3.2, B-2: the sheets are
    /// read when the workbook is opened), A-06 and A-07 since 0.4 (design 4.2, 4), A-04, A-08 and GSHEET-001 since 0.5 (design 5.2),
    /// A-09 since 1.1 (card A-09).
    public static let release01: [any Analyzer] = [
        WeightMapAnalyzer(), StructureAnalyzer(), ImagesAnalyzer(), RangeAnalyzer(),
        NameAnalyzer(), LinkAnalyzer(), StyleAnalyzer(), FormulaAnalyzer(), GoogleSheetsAnalyzer(),
        OpeningAnalyzer(),
    ]

    /// The optimizers of 0.2 «Упаковка» (design 2.2, T13): deletions first, recompression last, as the Planner
    /// orders them anyway. A confirmation the user refuses is passed to `MetadataOptimizer(declined:)` by the caller.
    public static let optimizers02: [any Optimizer] = [
        CalcChainOptimizer(), MetadataOptimizer(), PackageRecompression(),
    ]
}

extension ModuleCatalog {
    /// The optimizers of 0.3 «Диапазоны» (design 3.2, T16): those of 0.2 and the three rules of the sheets. The order
    /// is the order of the offers only: the Planner merges what they give for one sheet, and whatever is selected the
    /// same plan comes out (design 3.2, section 4).
    public static let optimizers03: [any Optimizer] = [
        CalcChainOptimizer(), MetadataOptimizer(), RangeTrimOptimizer(), LineStyleOptimizer(), RuleMergeOptimizer(),
        PackageRecompression(),
    ]
}

extension ModuleCatalog {
    /// The optimizers of 0.4 «Имена и связи» (design 4.2, T21): those of 0.3, the unused names and the unused links.
    /// Names before links, because links wait for them; both before the rules of the sheets, because links are parts
    /// to delete. As before, the order is that of the offers only.
    public static let optimizers04: [any Optimizer] = [
        CalcChainOptimizer(), MetadataOptimizer(), NameOptimizer(), LinkOptimizer(), RangeTrimOptimizer(),
        LineStyleOptimizer(), RuleMergeOptimizer(), PackageRecompression(),
    ]
}

extension ModuleCatalog {
    /// The optimizers of 0.5 «Диагностика» (design 5.2): those of 0.4, the unused named styles and the equal ones. As before, the
    /// order is that of the offers only.
    public static let optimizers05: [any Optimizer] = [
        CalcChainOptimizer(), MetadataOptimizer(), NameOptimizer(), LinkOptimizer(), NamedStyleOptimizer(),
        NamedStyleMergeOptimizer(), RangeTrimOptimizer(), LineStyleOptimizer(), RuleMergeOptimizer(),
        PackageRecompression(),
    ]
}
