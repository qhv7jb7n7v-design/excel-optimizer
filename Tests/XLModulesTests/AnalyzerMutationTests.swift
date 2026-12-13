import Foundation
import Testing
import XLModules

// A cheap stand-in for fuzzing (design 1.6 §5, D-16): single bytes of the XML parts of small fixtures are
// replaced, the package is rebuilt and analyzed. Nothing may crash and no module may fail.
// By default at most `positionsPerPart` positions of a part are tried; XLOPT_MUTATION_FULL=1 takes every byte.

private let fixtures = [
    "A-02/pos_styles_counts.xlsx", "A-02/pos_defined_names.xlsx", "A-02/pos_tables_pivot.xlsx",
    "A-02/pos_comments_threaded.xlsx", "A-02/pos_slicers_timeline.xlsx", "A-03/pos_basic_png_jpeg.xlsx",
    "A-03/pos_chart_and_shape_fill.xlsx", "A-03/pos_background_headerfooter.xlsx", "A-03/pos_svg_fallback.xlsx",
    "A-03/pos_in_cell_picture.xlsx",
]

private let replacements: [UInt8] = [UInt8(ascii: "<"), UInt8(ascii: "\""), 0]
private let isFull = ProcessInfo.processInfo.environment["XLOPT_MUTATION_FULL"] == "1"
private let positionsPerPart = 150

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let crcTable: [UInt32] = (0..<256).map { byte in
    (0..<8).reduce(UInt32(byte)) { value, _ in (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
}

private func checksum(_ bytes: [UInt8]) -> UInt32 {
    ~bytes.reduce(UInt32.max) { crc, byte in crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
}

private func isMutated(_ name: String) -> Bool {
    if name.hasPrefix("xl/drawings/") { return name.hasSuffix(".xml") || name.hasSuffix(".vml") }
    return name == "xl/styles.xml" || name == "xl/workbook.xml"
}

/// The entries of a fixture, unpacked: the builder stores them.
private func entries(of url: URL) async throws -> [PackagePart] {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    var result: [PackagePart] = []
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    for entry in context.index.entries {
        guard let part = entry.part else { continue }
        let stream = try package.stream(part)
        var bytes: [UInt8] = []
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { break }
            bytes += buffer[..<count]
        }
        var copy = PackagePart(entry.entryName, bytes: bytes)
        copy.crc = checksum(bytes)
        result.append(copy)
    }
    return result
}

private struct Mutation: Sendable {
    let entry: Int
    let position: Int
    let byte: UInt8
}

/// nil when nothing failed.
private func failure(_ parts: [PackagePart], _ mutation: Mutation) async throws -> String? {
    var mutated = parts
    mutated[mutation.entry].data[mutation.position] = mutation.byte
    mutated[mutation.entry].crc = checksum(mutated[mutation.entry].data)
    return try await withFile(zip(mutated), extension: "xlsx") { url in
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
        let result = try await runner.run(url)
        let failed = result.snapshot.modules.filter { $0.status != .completed }.map(\.module.rawValue)
        guard !failed.isEmpty else { return nil }
        return "\(parts[mutation.entry].name) @\(mutation.position) = \(mutation.byte): \(failed)"
    }
}

@Suite struct AnalyzerMutationTests {
    @Test(arguments: fixtures)
    func oneByteOfAnXMLPart(fixture: String) async throws {
        let parts = try await entries(of: Fixtures.url(fixture))
        var mutations: [Mutation] = []
        for (index, part) in parts.enumerated() where isMutated(part.name) {
            let step = isFull ? 1 : max(1, part.data.count / positionsPerPart)
            for position in stride(from: 0, to: part.data.count, by: step) {
                mutations += replacements.map { Mutation(entry: index, position: position, byte: $0) }
            }
        }
        #expect(!mutations.isEmpty)

        let failures = try await withThrowingTaskGroup(of: String?.self) { group in
            var next = mutations.makeIterator()
            func start() {
                guard let mutation = next.next() else { return }
                group.addTask { try await failure(parts, mutation) }
            }
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount { start() }
            var found: [String] = []
            for try await result in group {
                if let result { found.append(result) }
                start()
            }
            return found
        }
        #expect(failures.isEmpty, "\(failures.sorted().prefix(20).joined(separator: "\n"))")
    }
}
