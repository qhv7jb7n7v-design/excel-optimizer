// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [
    .library(name: "XLPackage", targets: ["XLPackage"]),
    .library(name: "XLCore", targets: ["XLCore"]),
]

var targets: [Target] = [
    .systemLibrary(name: "CXML", pkgConfig: "libxml-2.0", providers: [.apt(["libxml2-dev"])]),
    .systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])]),
    // vendored libdeflate (ADR-0002, design 2.2 §3.2): compressor only, no unsafeFlags
    .target(
        name: "CLibdeflate", exclude: ["COPYING", "VERSION"], sources: ["lib"],
        publicHeadersPath: "include", cSettings: [.define("NDEBUG")]),
    .target(name: "XLPackage", dependencies: ["CXML", "CZlib", "CLibdeflate"]),
    .target(
        name: "XLCore",
        dependencies: ["XLPackage", .product(name: "Crypto", package: "swift-crypto")]
    ),
    .testTarget(
        name: "XLPackageTests",
        dependencies: ["XLPackage", "CXML", "CZlib", .product(name: "Crypto", package: "swift-crypto")]),
    // design 1.4, 5.6: public API only, run in release with XLOPT_BENCH_FILE and XLOPT_BENCH_PART
    .testTarget(name: "XLPackageBenchmarks", dependencies: ["XLPackage"]),
    .testTarget(
        name: "XLCoreTests",
        dependencies: ["XLCore", "CXML", .product(name: "Crypto", package: "swift-crypto")]
    ),
]

// ADR-0004: XLPackage and XLCore build on macOS and Linux, everything else is macOS only.
#if os(macOS)
    products += [
        .library(name: "XLModules", targets: ["XLModules"]),
        .library(name: "XLReport", targets: ["XLReport"]),
        .library(name: "XLApp", targets: ["XLApp"]),
        .executable(name: "xlopt", targets: ["xlopt"]),
    ]
    targets += [
        .target(
            name: "XLModules",
            dependencies: ["XLCore", "XLPackage", .product(name: "Crypto", package: "swift-crypto")]
        ),
        // texts and Markdown, shared by the CLI and the app (design 1.5 §1)
        .target(name: "XLReport", dependencies: ["XLCore", "XLModules"]),
        .executableTarget(
            name: "xlopt",
            dependencies: ["XLCore", "XLModules", "XLReport", .product(name: "Crypto", package: "swift-crypto")]),
        .testTarget(
            name: "XLModulesTests",
            dependencies: ["XLModules", "XLReport", .product(name: "Crypto", package: "swift-crypto")]),
        // design 1.6, 6: public API only, run in release with XLOPT_BENCH_FILE
        .testTarget(name: "XLModulesBenchmarks", dependencies: ["XLModules"]),
        .testTarget(
            name: "XLReportTests", dependencies: ["XLReport", .product(name: "Crypto", package: "swift-crypto")]),
        .testTarget(name: "XLoptTests", dependencies: ["xlopt", "XLReport"]),
        // screens and view models of the app; the bundle itself is App/ (design 1.7 §1)
        .target(name: "XLApp", dependencies: ["XLCore", "XLModules", "XLReport"]),
        .testTarget(
            name: "XLAppTests",
            dependencies: [
                "XLApp", "XLCore", "XLModules", "XLReport", .product(name: "Crypto", package: "swift-crypto"),
                // the export of the app is compared with what `xlopt analyze` writes
                "xlopt",
            ]),
    ]
#endif

let package = Package(
    name: "excel-optimizer",
    platforms: [.macOS(.v15)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0")
    ],
    targets: targets,
    swiftLanguageModes: [.v6]
)
