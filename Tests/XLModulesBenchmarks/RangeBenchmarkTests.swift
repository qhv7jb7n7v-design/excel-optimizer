// Design 3.2, sections 2.3 and 5.5 (T33): time and memory of the range operations. Never on a busy machine, one book
// to a process, so that the peak memory is that of the book.
//
// Synthetic books (XLOPT_BENCH_SCALE, default 1, shrinks them for a smoke run):
// XLOPT_BENCH_DIR=<folder> Tools/test.sh -c release -Xswiftc -enable-testing --filter RangeBenchmarkTests/synthetic
// One book, synthetic or the worst of the corpus (private books: print numbers only):
// XLOPT_BENCH_RANGE=<path> Tools/test.sh -c release -Xswiftc -enable-testing --filter RangeBenchmarkTests/oneBook
//
// Goals per 100 MB of sheet XML: cut pass 1.2 s, L1 1.2 s, L2 2.5 s (over 5 s goes back to the architect), the whole
// write 10 s; memory 64 MB over the buffers of the compression.

#if canImport(Darwin)
    import Darwin
    import Foundation
    import Testing
    import XLPackage

    @testable import XLCore
    @testable import XLModules

    private let environment = ProcessInfo.processInfo.environment
    private let benchFolder = environment["XLOPT_BENCH_DIR"]
    private let benchBook = environment["XLOPT_BENCH_RANGE"]
    private let scale = environment["XLOPT_BENCH_SCALE"].flatMap(Double.init) ?? 1

    private struct QuietLog: CoreLog {
        func debug(_ message: @autoclosure () -> String) {}
        func warning(_ message: @autoclosure () -> String) {}
    }

    // MARK: synthetic books

    private let main = "http://schemas.openxmlformats.org/"
    private let sheetStart = "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\">"
    private let columns = (0..<20).map { String(UnicodeScalar(UInt8(65 + $0))) }

    /// One row of data, then rows of empty cells until the sheet is `bytes` long: twenty cells to a row, a hundred in
    /// the longest sheets, which would otherwise pass the 1 048 576 rows a sheet may have.
    private func tail(bytes: Int) -> [UInt8] {
        var sheet = Array((sheetStart + "<sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row>").utf8)
        sheet.reserveCapacity(bytes + 8192)
        let letters = (0..<26).map { String(UnicodeScalar(UInt8(65 + $0))) }
        let wide = columns + letters.flatMap { first in letters.map { first + $0 } }.prefix(80)
        let names = bytes > 300_000_000 ? wide : columns
        var row = 2
        while sheet.count < bytes {
            sheet += "<row r=\"\(row)\">".utf8
            for column in names { sheet += "<c r=\"\(column)\(row)\"/>".utf8 }
            sheet += "</row>".utf8
            row += 1
        }
        sheet += "</sheetData></worksheet>".utf8
        return sheet
    }

    /// Tens of thousands of areas past the data: merges and ranges of a data validation, which keep cells.
    private func areas(_ count: Int) -> [UInt8] {
        var sheet = Array((sheetStart + "<sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row>").utf8)
        for row in 2...(count + 1) {
            sheet += "<row r=\"\(row)\">".utf8
            for column in columns { sheet += "<c r=\"\(column)\(row)\"/>".utf8 }
            sheet += "</row>".utf8
        }
        sheet += "</sheetData><mergeCells count=\"\(count)\">".utf8
        for row in 2...(count + 1) { sheet += "<mergeCell ref=\"A\(row):B\(row)\"/>".utf8 }
        let ranges = (2...(count + 1)).map { "D\($0):E\($0)" }.joined(separator: " ")
        sheet += "</mergeCells><dataValidations count=\"1\"><dataValidation sqref=\"\(ranges)\"/>".utf8
        sheet += "</dataValidations></worksheet>".utf8
        return sheet
    }

    /// Heavy zones (review 0.3, B-2): one block of many ranges and many rules, and blocks that repeat some of them.
    private func zones(ranges: Int, rules: Int) -> [UInt8] {
        var sheet = Array((sheetStart + "<sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row></sheetData>").utf8)
        func block(_ sqref: String, _ numbers: Range<Int>) {
            sheet += "<conditionalFormatting sqref=\"\(sqref)\">".utf8
            for number in numbers {
                sheet += "<cfRule type=\"expression\" priority=\"\(number + 1)\"><formula>$A$1=\(number)</formula>".utf8
                sheet += "</cfRule>".utf8
            }
            sheet += "</conditionalFormatting>".utf8
        }
        block((1...ranges).map { "A\($0 * 2)" }.joined(separator: " "), 0..<rules)
        block((1...ranges).map { "C\($0 * 2)" }.joined(separator: " "), 0..<min(10, rules))
        sheet += "</worksheet>".utf8
        return sheet
    }

    private func crc32(_ bytes: [UInt8]) -> Int {
        let table: [UInt32] = (0..<256).map { index in
            (0..<8).reduce(UInt32(index)) { value, _ in (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
        var value = UInt32.max
        for byte in bytes { value = (value >> 8) ^ table[Int((value ^ UInt32(byte)) & 0xFF)] }
        return Int(~value)
    }

    /// A one-sheet `.xlsx`, every part deflated.
    private func book(sheet: [UInt8]) throws -> [UInt8] {
        func relationships(_ type: String, _ target: String) -> String {
            "<Relationships xmlns=\"\(main)package/2006/relationships\"><Relationship Id=\"r1\" "
                + "Type=\"\(main)officeDocument/2006/relationships/\(type)\" Target=\"\(target)\"/></Relationships>"
        }
        let types =
            "<Types xmlns=\"\(main)package/2006/content-types\">"
            + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
            + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
            + "<Override PartName=\"/xl/workbook.xml\" "
            + "ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/></Types>"
        let workbook =
            "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" "
            + "xmlns:r=\"\(main)officeDocument/2006/relationships\">"
            + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>"
        let parts: [(String, [UInt8])] = [
            ("[Content_Types].xml", Array(types.utf8)),
            ("_rels/.rels", Array(relationships("officeDocument", "xl/workbook.xml").utf8)),
            ("xl/workbook.xml", Array(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Array(relationships("worksheet", "worksheets/sheet1.xml").utf8)),
            ("xl/worksheets/sheet1.xml", sheet),
        ]
        func little(_ value: Int, _ width: Int) -> [UInt8] {
            (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
        var out: [UInt8] = []
        var central: [UInt8] = []
        for (name, content) in parts {
            let data = [UInt8](try (Data(content) as NSData).compressed(using: .zlib) as Data)
            let fields =
                little(20, 2) + little(0, 2) + little(8, 2) + little(0, 4) + little(crc32(content), 4)
                + little(data.count, 4) + little(content.count, 4) + little(name.utf8.count, 2) + little(0, 2)
            central += little(0x0201_4b50, 4) + little(20, 2) + fields + little(0, 10) + little(out.count, 4)
            central += name.utf8
            out += little(0x0403_4b50, 4) + fields
            out += name.utf8
            out += data
        }
        let offset = out.count
        out += central
        out += little(0x0605_4b50, 4) + little(0, 4) + little(parts.count, 2) + little(parts.count, 2)
        out += little(central.count, 4) + little(offset, 4) + little(0, 2)
        return out
    }

    // MARK: measuring

    private func seconds(_ duration: Duration) -> String {
        String(format: "%.2f", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    private func peakMegabytes() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss) >> 20
    }

    @Suite("Range operations, time and memory", .serialized)
    struct RangeBenchmarkTests {
        @Test(.enabled(if: benchFolder != nil))
        func synthetic() throws {
            let folder = URL(filePath: try #require(benchFolder))
            func write(_ name: String, _ sheet: [UInt8]) throws {
                let url = folder.appending(path: name + ".xlsx")
                try Data(try book(sheet: sheet)).write(to: url)
                print("bench: \(name): sheet \(sheet.count >> 20) MB")
            }
            try write("tail100", tail(bytes: Int(100e6 * scale)))
            try write("tail500", tail(bytes: Int(500e6 * scale)))
            try write("areas", areas(max(10, Int(40_000 * scale))))
            try write("zones", zones(ranges: max(10, Int(4_000 * scale)), rules: max(10, Int(400 * scale))))
            // over the limit of 20 million pairs: the answer has to be a quick refusal
            try write("zonesOver", zones(ranges: max(10, Int(20_000 * scale)), rules: max(10, Int(1_500 * scale))))
        }

        @Test(.enabled(if: benchBook != nil))
        func oneBook() async throws {
            let source = URL(filePath: try #require(benchBook))
            let target = FileManager.default.temporaryDirectory
                .appending(path: "xlopt-bench-\(UUID().uuidString).\(source.pathExtension)")
            defer { try? FileManager.default.removeItem(at: target) }
            let clock = ContinuousClock()

            var start = clock.now
            let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
            let context = try #require(gate.context)
            let package = try #require(gate.package)
            print("bench: preflight \(seconds(clock.now - start)) s, peak \(peakMegabytes()) MB")

            var opportunities: [OptimizationOpportunity] = []
            for optimizer in ModuleCatalog.optimizers03 {
                start = clock.now
                opportunities += try await optimizer.propose(package, context: context).opportunities
                let id = optimizer.id.rawValue
                print("bench: propose \(id) \(seconds(clock.now - start)) s, peak \(peakMegabytes()) MB")
            }
            let selection = Set(opportunities.map(\.id))
            try #require(!selection.isEmpty)
            let planner = try Planner(policy: gate.policy, opportunities: opportunities)
            let plan = try planner.plan(selection: selection)
            let request = ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases),
                destination: .sibling(target, overwrite: false), source: source)

            start = clock.now
            let report = try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
            print("bench: write \(seconds(clock.now - start)) s, peak \(peakMegabytes()) MB")
            print("bench: phases \(report.durations)")

            // L2 alone, over the copy just written
            let copy = try ReadOnlyFile(url: target)
            start = clock.now
            let l2 = try await L2Validator.validate(result: copy, source: gate, plan: plan)
            print("bench: L2 alone \(seconds(clock.now - start)) s, \(l2?.sheetsChecked ?? 0) sheets")
            #expect(l2?.passed != false)
            let unpacked = context.index.entries.reduce(Int64(0)) { $0 + Int64($1.uncompressedSize) }
            print("bench: unpacked \(unpacked >> 20) MB, \(report.sourceSize >> 10) -> \(report.resultSize >> 10) KB")
        }
    }
#endif
