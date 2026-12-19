@_exported import XLCore

// Analyzers and optimizers live here; the first ones arrive with task 1.6.

/// The modules of a release. A module knows nothing about the others.
public enum ModuleCatalog {
    public static let release01: [any Analyzer] = [WeightMapAnalyzer(), StructureAnalyzer(), ImagesAnalyzer()]

    /// The optimizers of 0.2 «Упаковка» (design 2.2, T13): deletions first, recompression last, as the Planner
    /// orders them anyway. A confirmation the user refuses is passed to `MetadataOptimizer(declined:)` by the caller.
    public static let optimizers02: [any Optimizer] = [
        CalcChainOptimizer(), MetadataOptimizer(), PackageRecompression(),
    ]
}
