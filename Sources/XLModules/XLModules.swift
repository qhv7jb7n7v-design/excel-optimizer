@_exported import XLCore

// Analyzers and optimizers live here; the first ones arrive with task 1.6.

/// The modules of a release. A module knows nothing about the others.
public enum ModuleCatalog {
    public static let release01: [any Analyzer] = [WeightMapAnalyzer(), StructureAnalyzer(), ImagesAnalyzer()]
}
