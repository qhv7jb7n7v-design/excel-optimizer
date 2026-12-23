@_exported import XLCore

// Analyzers and optimizers live here; the first ones arrive with task 1.6.

/// The modules of a release. A module knows nothing about the others.
public enum ModuleCatalog {
    /// The analyzers the CLI and the app run: those of 0.1, A-05 since 0.3 (design 3.2, B-2: the sheets are
    /// read when the workbook is opened), A-06 and A-07 since 0.4 (design 4.2, 4).
    public static let release01: [any Analyzer] = [
        WeightMapAnalyzer(), StructureAnalyzer(), ImagesAnalyzer(), RangeAnalyzer(),
        NameAnalyzer(), LinkAnalyzer(),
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
