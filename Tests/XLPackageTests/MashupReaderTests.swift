import Foundation
import Testing

@testable import XLPackage

private let namespace = "http://schemas.microsoft.com/DataMashup"
private let source = #"section Section1; shared Q = Excel.CurrentWorkbook(){[Name="Rate"]}[Content];"#

/// The binary stream of MS-QDEFF 2.2.
private func stream(_ archive: [UInt8], version: UInt32 = 0, length: UInt32? = nil) -> [UInt8] {
    var out: [UInt8] = []
    out.le32(version)
    out.le32(length ?? UInt32(archive.count))
    out += archive
    for field in ["permissions", "metadata", "bindings"] {
        out.le32(UInt32(field.utf8.count))
        out += Array(field.utf8)
    }
    return out
}

private func archive(_ text: [UInt8] = Array(source.utf8), name: String = "Formulas/Section1.m") -> [UInt8] {
    ZipBuilder([
        ZipBuilder.Entry("Config/Package.xml", Array("<Package/>".utf8), method: 8),
        ZipBuilder.Entry(name, text, method: 8),
    ]).build()
}

private func base64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

private func xml(_ content: String) -> [UInt8] {
    Array("<?xml version=\"1.0\"?><DataMashup xmlns=\"\(namespace)\">\(content)</DataMashup>".utf8)
}

/// Reads a book that holds `item` only.
private func read(
    item: [UInt8], limits: ReadLimits = ReadLimits(), budget: DecompressionBudget? = nil, method: UInt16 = 0
) throws -> MashupReading {
    let file = ReadOnlyFile(bytes: ZipBuilder([ZipBuilder.Entry("customXml/item1.xml", item, method: method)]).build())
    let budget = budget ?? DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
    let package = ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits, budget: budget)
    return MashupReader.read(
        PartName(rawValue: "/customXml/item1.xml"), in: package, limits: limits, budget: budget)
}

extension MashupReading {
    fileprivate var text: String? { if case .queries(let queries) = self { queries.text } else { nil } }
    fileprivate var defect: MashupDefect? { if case .unreadable(let defect) = self { defect } else { nil } }
    fileprivate var isAbsent: Bool { if case .absent = self { true } else { false } }
}

@Suite struct MashupReaderTests {
    /// The queries of every candidate part of a book on the disk.
    private func readings(_ url: URL) throws -> [MashupReading] {
        let limits = ReadLimits()
        let file = try ReadOnlyFile(url: url)
        let budget = DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
        let package = ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits, budget: budget)
        return package.index.parts.filter(MashupReader.isCandidate).map {
            MashupReader.read($0, in: package, limits: limits, budget: budget)
        }
    }

    /// The texts are the ones of `make_name001_fixtures.py`; the parts are UTF-16.
    @Test(arguments: [
        (
            "neg_power_query.xlsx",
            #"section Section1; shared Q = Excel.CurrentWorkbook(){[Name="InQuery"]}[Content];"#, false
        ),
        ("neg_power_query_list.xlsx", "section Section1; shared Q = Excel.CurrentWorkbook();", true),
    ])
    func fixtures(name: String, text: String, whole: Bool) throws {
        let found = try readings(Fixtures.url("NAME-001/\(name)"))
        #expect(found.count == 1)
        guard case .queries(let queries)? = found.first else {
            Issue.record("not read")
            return
        }
        #expect(queries.text == text)
        #expect(queries.readsWholeNameList == whole)
    }

    @Test func encodingsOfThePart() throws {
        let content = base64(stream(archive()))
        #expect(try read(item: xml(content)).text == source)
        #expect(try read(item: [0xEF, 0xBB, 0xBF] + xml(content)).text == source)
        for bigEndian in [false, true] {
            var item: [UInt8] = bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
            var encoder = UTF8ToUTF16(bigEndian: bigEndian)
            encoder.encode(xml(content), into: &item)
            #expect(try read(item: item).text == source)
        }
        // white space, character references, a prefix
        let wrapped = content.enumerated().map { $0 % 76 == 75 ? "\($1)\r\n" : "\($1)" }.joined()
        #expect(try read(item: xml("\n  \(wrapped)\n")).text == source)
        #expect(try read(item: xml("&#65;" + content.dropFirst())).text == source)
        let prefixed = "<m:DataMashup xmlns:m=\"\(namespace)\">\(content)</m:DataMashup>"
        #expect(try read(item: Array(prefixed.utf8)).text == source)
    }

    @Test func otherPartsAreAbsent() throws {
        #expect(try read(item: Array("<b:Sources xmlns:b=\"urn:b\">text</b:Sources>".utf8)).isAbsent)
        // the rest of a foreign part is not read, so its defects do not matter here
        #expect(try read(item: Array("<Sources><a></Sources>".utf8)).isAbsent)
        #expect(MashupReader.isCandidate(PartName(rawValue: "/customXml/item12.xml")))
        #expect(MashupReader.isCandidate(PartName(rawValue: "/CustomXML/Item.xml")))
        #expect(!MashupReader.isCandidate(PartName(rawValue: "/customXml/_rels/item1.xml.rels")))
        for name in ["/customXml/queries.xml", "/customXml/a/b.XML", "/customXml/itemProps/a.xml", "/customXml/.xml"] {
            #expect(MashupReader.isCandidate(PartName(rawValue: name)), "\(name)")
        }
        for name in [
            "/xl/workbook.xml", "/customXml/itemProps1.xml", "/customXml/ItemProps12.xml", "/customXml/data.bin",
            "/customXml/_rels/queries.xml.rels", "/xl/customXml/item1.xml", "/customXml.xml",
        ] {
            #expect(!MashupReader.isCandidate(PartName(rawValue: name)), "\(name)")
        }
    }

    @Test func missingPart() throws {
        let file = ReadOnlyFile(bytes: ZipBuilder([ZipBuilder.Entry("a.xml", [])]).build())
        let limits = ReadLimits()
        let budget = DecompressionBudget(limit: 1 << 20)
        let package = ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits, budget: budget)
        let part = PartName(rawValue: "/customXml/item1.xml")
        #expect(MashupReader.read(part, in: package, limits: limits, budget: budget).defect == .xml)
    }

    // MARK: hostile data

    @Test func brokenXML() throws {
        let content = base64(stream(archive()))
        #expect(try read(item: []).defect == .xml)
        #expect(try read(item: Array("no xml".utf8)).defect == .xml)
        #expect(try read(item: xml(content).dropLast(3)).defect == .xml)
        #expect(try read(item: xml("<a/>" + content)).defect == .xml)
        let declaration = Array("<!DOCTYPE a [<!ENTITY b \"c\">]>".utf8)
        #expect(try read(item: declaration + xml(content).dropFirst(21)).defect == .xml)
    }

    @Test func brokenBase64() throws {
        let content = base64(stream(archive() + [0]))
        for bad in ["A", "AB", "ABC", "A===", "AB=", "AB==AB==", "ABC=A", "====", "AB*D", "A-_D", "АБВГ", "AAAA="] {
            #expect(try read(item: xml(bad)).defect == .base64, "\(bad)")
        }
        // every cut is noticed: by the base64 itself or by the lengths of the stream
        for count in stride(from: 0, to: content.count - 1, by: 7) {
            #expect(try read(item: xml(String(content.prefix(count)))).defect != nil)
        }
    }

    @Test func base64AsFoundationReadsIt() throws {
        // the text comes back through all three endings
        for extra in 0..<3 {
            let text = source + String(repeating: " ", count: extra)
            let package = ZipBuilder([ZipBuilder.Entry("Formulas/Section1.m", Array(text.utf8))]).build()
            #expect(try read(item: xml(base64(stream(package)))).text == text)
        }
    }

    @Test func wrongLengths() throws {
        let package = archive()
        let count = UInt32(package.count)
        for length in [0, 1, count - 1, count + 1, count + 1000, UInt32(Int32.max), .max] {
            #expect(try read(item: xml(base64(stream(package, length: length)))).defect == .stream, "\(length)")
        }
        #expect(try read(item: xml(base64(stream(package, version: 1)))).defect == .stream)
        #expect(try read(item: xml(base64(stream(package) + [0]))).defect == .stream)
        #expect(try read(item: xml("")).defect == .stream)
        #expect(try read(item: xml(base64(stream([])))).defect == .archive)
    }

    @Test func brokenArchive() throws {
        func defect(_ entry: ZipBuilder.Entry) throws -> MashupDefect? {
            try read(item: xml(base64(stream(ZipBuilder([entry]).build())))).defect
        }
        let bytes = Array(source.utf8)
        #expect(try read(item: xml(base64(stream(Array("not a ZIP archive, only text".utf8))))).defect == .archive)
        #expect(try read(item: xml(base64(stream(archive(name: "Formulas/Section2.txt"))))).defect == .noSource)
        #expect(try read(item: xml(base64(stream(archive(name: "Formulas/Section2.m"))))).defect == .noSource)
        #expect(try defect(ZipBuilder.Entry("Formulas/Section1.m", [0xFF, 0xFE, 0x41, 0x00])) == .encoding)

        var entry = ZipBuilder.Entry("Formulas/Section1.m", bytes, method: 8)
        entry.crc = 1
        #expect(try defect(entry) == .archive)
        entry = ZipBuilder.Entry("Formulas/Section1.m", bytes, method: 8)
        entry.flags = 1  // encrypted
        #expect(try defect(entry) == .archive)
        entry.flags = 0
        entry.declaredSize = 3 << 30  // memory is not taken for it
        #expect(try defect(entry) == .archive)
        entry.declaredSize = 5 << 30
        entry.zip64 = .full
        #expect(try defect(entry) == .limit)
    }

    @Test func bombs() throws {
        let spaces = [UInt8](repeating: 0x20, count: MashupReader.maxSourceBytes + 1)
        let bomb = xml(base64(stream(archive(spaces))))
        #expect(try read(item: bomb).defect == .limit)  // the ratio
        var loose = ReadLimits()
        loose.maxCompressionRatio = .max
        #expect(try read(item: bomb, limits: loose).defect == .limit)  // the size of the text
        // the ZIP inside spends the budget of the book
        let budget = DecompressionBudget(limit: 1 << 20)
        #expect(try read(item: bomb, limits: loose, budget: budget).defect == .limit)
        #expect(!budget.consume(0))
        // base64 longer than the limit
        let long = xml(String(repeating: "A", count: MashupReader.maxEncodedBytes + 1))
        #expect(try read(item: long).defect == .limit)
    }

    /// A package inside the package stays shut, whatever it holds.
    @Test func nestedArchivesAreNotOpened() throws {
        let package = ZipBuilder([
            ZipBuilder.Entry("Formulas/Section1.m", Array(source.utf8), method: 8),
            ZipBuilder.Entry("Content/7690c5d6", archive(Array("shared Inner = 1;".utf8))),
        ]).build()
        #expect(try read(item: xml(base64(stream(package)))).text == source)
    }

    @Test func everySourceIsRead() throws {
        let package = ZipBuilder([
            ZipBuilder.Entry("Formulas/Section1.m", Array("one".utf8)),
            ZipBuilder.Entry("Formulas/Section2.M", Array("two".utf8)),
        ]).build()
        #expect(try read(item: xml(base64(stream(package)))).text == "one\ntwo")
    }

    /// A long text comes through libxml2 in many pieces.
    @Test func longQueries() throws {
        var random = SplitMix64(state: 9)
        let text = (0..<200_000).map { _ in String(random.next(), radix: 36) }.joined(separator: " ")
        #expect(try read(item: xml(base64(stream(archive(Array(text.utf8)))))).text == text)
    }

    @Test func cancelledTaskSaysSo() async throws {
        let item = xml(base64(stream(archive())))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try read(item: item).defect
        }
        #expect(try await task.value == .cancelled)
    }

    // MARK: the list of names

    @Test(arguments: [
        ("", false),
        ("section Section1;", false),
        (#"Excel.CurrentWorkbook(){[Name="A"]}[Content]"#, false),
        ("Excel.CurrentWorkbook ( )\r\n{ [ Name\t= \"Ставка\" ] }", false),
        (#"Excel.CurrentWorkbook(){[Name="A"]} Excel.CurrentWorkbook()"#, true),
        ("Excel.CurrentWorkbook()", true),
        ("Excel.CurrentWorkbook", true),
        ("Table.SelectRows(Excel.CurrentWorkbook(), each [Name] = \"A\")", true),
        ("Excel.CurrentWorkbook(){0}", true),
        ("Excel.CurrentWorkbook(){[Name=Parameter]}", true),
        (#"Excel.CurrentWorkbook(){[Name="A" & Suffix]}"#, true),
        (##"Excel.CurrentWorkbook(){[Name="#(0041)"]}"##, true),
        (#"Excel.CurrentWorkbook(){[Name="A"#, true),
        (##"#"Excel.CurrentWorkbook"()"##, true),
        ("List = Excel.CurrentWorkbook, All = List()", true),
        ("Excel.Workbook(File.Contents(\"a\"))", false),
        ("Record.Field(#shared, \"Excel.\" & Rest)()", true),
        ("Expression.Evaluate(Text)", true), ("Record.Field(#sections[Section1], Name)", true),
        (##"#"Excel.Current#(0057)orkbook"()"##, true), (##"#"#(0045,0078)cel.#(00000043)urrentWorkbook""##, true),
        (##"#"Expression#(002E)Evaluate"(Text)"##, true), (##"#"a #(new)" = 1"##, true), (##"#"a #(lf"##, true),
        (##"#"#(D800)" = 1"##, true),
        // names of steps as Excel writes them
        (##"#"Changed Type" = #"a ""b"" #(lf)#(tab)#(cr)#(#)", Tab = "#(tab)""##, false),
        (##"#"open"##, false), ("#\"", false),
    ])
    func wholeList(text: String, expected: Bool) {
        #expect(MashupQueries(text: text).readsWholeNameList == expected)
    }

    /// Queries are private: neither printing nor dumping shows them.
    @Test func textIsNotPrinted() throws {
        let reading = try read(item: xml(base64(stream(archive()))))
        var dumped = ""
        dump(reading, to: &dumped)
        for output in [dumped, "\(reading)", String(reflecting: reading), String(describing: Optional(reading))] {
            #expect(output.contains("MashupQueries"))
            #expect(!output.contains("Rate"))
            #expect(!output.contains("section"))
        }
    }

    // MARK: fuzzing

    /// Damaged bytes at each of the three levels: the ZIP inside, the binary stream, the XML part. The text is
    /// guarded by a CRC, so it is either the right one or not read. `XLOPT_FUZZ_SECONDS` runs it longer.
    @Test func damagedBytes() throws {
        let seconds = ProcessInfo.processInfo.environment["XLOPT_FUZZ_SECONDS"].flatMap(Double.init)
        var random = SplitMix64(state: 0x9_2026_1223)
        let archive = archive()
        let binary = stream(archive)
        let part = xml(base64(binary))
        let start = Date()
        var outcomes: [String: Int] = [:]
        var runs = 0
        while seconds.map({ Date().timeIntervalSince(start) < $0 }) ?? (runs < 3000) {
            let reading: MashupReading
            switch runs % 3 {
            case 0: reading = try read(item: xml(base64(stream(damage(archive, &random)))))
            case 1: reading = try read(item: xml(base64(damage(binary, &random))))
            default: reading = try read(item: damage(part, &random))
            }
            runs += 1
            switch reading {
            case .absent: outcomes["absent", default: 0] += 1
            case .queries(let queries):
                outcomes["read", default: 0] += 1
                #expect(queries.text == source)
            case .unreadable(let defect): outcomes[defect.rawValue, default: 0] += 1
            }
        }
        #expect((outcomes["archive"] ?? 0) > 0 && (outcomes["stream"] ?? 0) > 0 && (outcomes["xml"] ?? 0) > 0)
        if seconds != nil { print("mashup fuzzing: \(runs) runs, \(outcomes.sorted { $0.key < $1.key })") }
    }

    // MARK: corpus

    /// Numbers only: the corpus is confidential.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_CORPUS_PRIVATE"] != nil))
    func corpus() throws {
        let root = try #require(ProcessInfo.processInfo.environment["XLOPT_CORPUS_PRIVATE"])
        let files = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
        var books = 0
        var withQueries = 0
        var whole = 0
        var bytes = 0
        var defects: [String: Int] = [:]
        for case let url as URL in files?.allObjects ?? []
        where ["xlsx", "xlsm", "xlsb", "xltx", "xltm"].contains(url.pathExtension.lowercased()) {
            guard let found = try? readings(url) else { continue }
            books += 1
            let texts = found.compactMap { if case .queries(let queries) = $0 { queries } else { nil } }
            if !texts.isEmpty { withQueries += 1 }
            if texts.contains(where: \.readsWholeNameList) { whole += 1 }
            bytes += texts.reduce(0) { $0 + $1.text.utf8.count }
            for case .unreadable(let defect) in found { defects[defect.rawValue, default: 0] += 1 }
        }
        print("mashup corpus: \(books) books, \(withQueries) read, \(whole) whole list, \(bytes) bytes, \(defects)")
        #expect(defects.isEmpty)
    }
}

/// SplitMix64: the same damage on every run.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// One to four bytes changed, set to an edge value, removed or doubled, or the end cut off.
private func damage(_ bytes: [UInt8], _ random: inout SplitMix64) -> [UInt8] {
    var bytes = bytes
    for _ in 0..<Int.random(in: 1...4, using: &random) {
        guard !bytes.isEmpty else { return bytes }
        let index = Int.random(in: 0..<bytes.count, using: &random)
        switch Int.random(in: 0..<16, using: &random) {
        case 0: bytes.removeSubrange(index...)
        case 1: bytes.remove(at: index)
        case 2: bytes.insert(bytes[index], at: index)
        case 3...8: bytes[index] = random.next() & 1 == 0 ? 0xFF : 0x00
        default: bytes[index] ^= UInt8(1) << Int.random(in: 0..<8, using: &random)
        }
    }
    return bytes
}
