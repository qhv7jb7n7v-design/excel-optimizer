import Foundation
import Testing
import XLPackage

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

private let environment = ProcessInfo.processInfo.environment

/// The counting handler of spike 2: cells, rows, `s=` and `r=`.
private final class CellCounter: XMLEventHandler {
    static let vocabulary = XMLVocabulary([
        XMLName(.spreadsheetML, "c"), XMLName(.spreadsheetML, "row"), XMLName(nil, "s"), XMLName(nil, "r"),
    ])

    var cells = 0
    var rows = 0
    var styles = 0
    var references = 0

    private let cell = vocabulary.id(of: XMLName(.spreadsheetML, "c"))
    private let row = vocabulary.id(of: XMLName(.spreadsheetML, "row"))
    private let style = vocabulary.id(of: XMLName(nil, "s"))
    private let reference = vocabulary.id(of: XMLName(nil, "r"))

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.name == cell {
            cells += 1
            if let style, element.hasAttribute(style) { styles += 1 }
            if let reference, element.hasAttribute(reference) { references += 1 }
        } else if element.name == row {
            rows += 1
        }
        return .proceed
    }
}

private func peakResidentBytes() -> Int {
    var usage = rusage()
    #if canImport(Darwin)
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss)
    #else
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        return Int(usage.ru_maxrss) * 1024
    #endif
}

@Suite struct XMLThroughputTests {
    /// Full path ZIP → inflate → SAX2. Median of 5 runs after one warm-up, as in spike 2.
    @Test(.enabled(if: environment["XLOPT_BENCH_FILE"] != nil && environment["XLOPT_BENCH_PART"] != nil))
    func throughput() throws {
        let path = try #require(environment["XLOPT_BENCH_FILE"])
        let part = PartName(rawValue: try #require(environment["XLOPT_BENCH_PART"]))
        let clock = ContinuousClock()
        var seconds: [Double] = []
        var bytes: Int64 = 0
        var counts = ""
        for run in 0...5 {
            let counter = CellCounter()
            let elapsed = try clock.measure {
                let limits = ReadLimits()
                let file = try ReadOnlyFile(url: URL(filePath: path))
                let package = ZipPackage(
                    file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
                    budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
                let reader = XMLReader(vocabulary: CellCounter.vocabulary, limits: limits)
                bytes = try reader.parse(try package.stream(part), handler: counter).bytesConsumed
            }
            if run > 0 { seconds.append(elapsed / .seconds(1)) }
            counts = "cells \(counter.cells), rows \(counter.rows), s= \(counter.styles), r= \(counter.references)"
        }
        let median = seconds.sorted()[seconds.count / 2]
        print(
            """
            BENCH \(bytes / 1_000_000) MB, median \(String(format: "%.3f", median)) s, \
            \(Int(Double(bytes) / median / 1_000_000)) MB/s, peak RSS \
            \(String(format: "%.1f", Double(peakResidentBytes()) / 1_000_000)) MB; \(counts)
            """)
        #expect(bytes > 0)
    }
}
