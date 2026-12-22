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

/// Reads `r` and `s` of every cell the way a scan of a sheet does.
private final class CellReader: XMLEventHandler {
    enum Values { case strings, numbers }

    var cells = 0
    var checksum = 0

    private let values: Values
    private let cell = CellCounter.vocabulary.id(of: XMLName(.spreadsheetML, "c"))
    private let style = CellCounter.vocabulary.id(of: XMLName(nil, "s"))
    private let reference = CellCounter.vocabulary.id(of: XMLName(nil, "r"))

    init(_ values: Values) { self.values = values }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name == cell, let style, let reference else { return .proceed }
        cells += 1
        switch values {
        case .strings:
            if let text = element.attribute(style), let number = Int(text) { checksum &+= number }
            if let text = element.attribute(reference) { checksum &+= text.utf8.count }
        case .numbers:
            if let number = element.integer(style).value { checksum &+= number }
            if let address = element.cellAddress(reference).value { checksum &+= address.column }
        }
        return .proceed
    }
}

/// What a sheet edit does: numbers of every cell, its byte range, the attributes of every row.
private final class SpanReader: XMLTagHandler {
    static let cellName = XMLName(.spreadsheetML, "c")
    static let rowName = XMLName(.spreadsheetML, "row")

    var cells = 0
    var cellBytes: Int64 = 0
    var checksum = 0

    private let cell = CellCounter.vocabulary.id(of: cellName)
    private let row = CellCounter.vocabulary.id(of: rowName)
    private let style = CellCounter.vocabulary.id(of: XMLName(nil, "s"))
    private let reference = CellCounter.vocabulary.id(of: XMLName(nil, "r"))

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard let style, let reference else { return .stop }
        if element.name == cell {
            cells += 1
            if let number = element.integer(style).value { checksum &+= number }
            if let address = element.cellAddress(reference).value { checksum &+= address.column }
        } else if element.name == row, let span = window.attribute(reference, of: element, tag) {
            checksum &+= Int(span.value.upperBound - span.value.lowerBound)
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if name == cell { cellBytes += element.end - element.start }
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

    /// The ways to read one sheet, side by side on the same machine load: SAX2 with nothing read, with `r` and `s`,
    /// and with byte offsets. Best of 3: the others share the machine with other work.
    @Test(.enabled(if: environment["XLOPT_BENCH_FILE"] != nil && environment["XLOPT_BENCH_PART"] != nil))
    func waysToReadASheet() throws {
        let path = try #require(environment["XLOPT_BENCH_FILE"])
        let part = PartName(rawValue: try #require(environment["XLOPT_BENCH_PART"]))
        let limits = ReadLimits()
        func stream() throws -> any ByteSource {
            let file = try ReadOnlyFile(url: URL(filePath: path))
            let package = ZipPackage(
                file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
                budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
            return try package.stream(part)
        }
        let nothing = SpliceEdit(
            selector: .pageSetup(relationshipIds: ["\u{1}"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 0)
        let reader = XMLReader(vocabulary: CellCounter.vocabulary, limits: limits)
        let ways: [(String, () throws -> String)] = [
            (
                "SAX2, hasAttribute r s",
                {
                    let handler = CellCounter()
                    _ = try reader.parse(try stream(), handler: handler)
                    return "cells \(handler.cells)"
                }
            ),
            (
                "SAX2, r s as strings",
                {
                    let handler = CellReader(.strings)
                    _ = try reader.parse(try stream(), handler: handler)
                    return "cells \(handler.cells), sum \(handler.checksum)"
                }
            ),
            (
                "SAX2, r s as numbers",
                {
                    let handler = CellReader(.numbers)
                    _ = try reader.parse(try stream(), handler: handler)
                    return "cells \(handler.cells), sum \(handler.checksum)"
                }
            ),
            (
                "SAX2 + lexer, XMLTagWalk with r s and ranges",
                {
                    let handler = SpanReader()
                    _ = try XMLTagWalk.run(
                        handler, over: try stream(), vocabulary: CellCounter.vocabulary,
                        tracked: [SpanReader.cellName], detailed: [SpanReader.rowName], limits: limits)
                    return "cells \(handler.cells), bytes \(handler.cellBytes), sum \(handler.checksum)"
                }
            ),
            (
                "SAX2 + lexer, XMLSplice.locate",
                { "cuts \(try XMLSplice.locate([nothing], in: try stream(), limits: limits).count)" }
            ),
        ]
        for (name, body) in ways {
            var best = Double.infinity
            var note = ""
            for _ in 0..<3 {
                best = min(best, try ContinuousClock().measure { note = try body() } / .seconds(1))
            }
            print(
                "BENCH \(name): \(String(format: "%.3f", best)) s, peak RSS "
                    + "\(String(format: "%.1f", Double(peakResidentBytes()) / 1_000_000)) MB; \(note)")
        }
    }
}
