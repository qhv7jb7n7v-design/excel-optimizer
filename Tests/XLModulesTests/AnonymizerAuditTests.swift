import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

// The anonymizer's audit A-1…A-3 (design 2.6, sections 6 and 10, T7): residue of replaced words, old sheet
// names in formulas, kept attribute values that look like text. The packages are parts in memory.

@Suite struct AnonymizerAuditTests {
    private let pseudonymizer = Pseudonymizer(key: PseudonymizerTests.testKey)

    private static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let chart = "http://schemas.openxmlformats.org/drawingml/2006/chart"

    /// The values a test plants; none may appear in what the audit says.
    private static let secrets = ["Konstantin", "Petrov", "Sales 2024", "Ромашка"]

    private struct Package {
        var parts: [PartName: [UInt8]]
        /// Bytes handed out per read: 1 cuts every reference and every tag.
        var chunk = Int.max

        func open(_ part: PartName) throws(PartReadError) -> any ByteSource {
            guard let bytes = parts[part] else { throw .missing }
            return ChunkedSource(bytes, chunk: chunk)
        }
    }

    private final class ChunkedSource: ByteSource {
        private let bytes: [UInt8]
        private let chunk: Int
        private var offset = 0

        init(_ bytes: [UInt8], chunk: Int) {
            self.bytes = bytes
            self.chunk = chunk
        }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
            let count = min(buffer.count, chunk, bytes.count - offset)
            guard count > 0 else { return 0 }
            buffer.copyBytes(from: bytes[offset..<offset + count])
            offset += count
            return count
        }
    }

    private static func name(_ text: String) -> PartName { PartName(rawValue: text) }

    /// A test rewriter: every `<t>` text of the part is replaced, unless `gap` (the test flag) skips the part.
    private func rewriteTexts(_ xml: String, gap: Bool, _ dictionary: AuditDictionary) -> String {
        var result = ""
        var rest = Substring(xml)
        while let open = rest.range(of: "<t>"), let close = rest[open.upperBound...].range(of: "</t>") {
            result += rest[..<open.upperBound]
            let value = Array(rest[open.upperBound..<close.lowerBound].utf8)
            if gap {
                result += String(decoding: value, as: UTF8.self)
            } else {
                let replacement = pseudonymizer.text(value)
                dictionary.replaced(xml: value, with: replacement)
                result += String(decoding: replacement, as: UTF8.self)
            }
            rest = rest[close.lowerBound...]
        }
        return result + rest
    }

    private struct Book {
        var source: [String: String]
        var result: [String: String]
        var rewritten: [String: RewriteKind]
    }

    /// A shared-strings part and a comments part with the same name in them; styles untouched.
    private func makeBook(gapInComments: Bool) -> (Book, AuditDictionary) {
        let dictionary = AuditDictionary()
        let strings = "<sst xmlns=\"\(Self.main)\"><si><t>Konstantin Petrov</t></si><si><t>ООО Ромашка</t></si></sst>"
        let comments =
            "<comments xmlns=\"\(Self.main)\"><authors><author>Kp</author></authors><commentList>"
            + "<comment ref=\"A1\" authorId=\"0\"><text><r><t>Konstantin: проверить</t></r></text></comment>"
            + "</commentList></comments>"
        let styles =
            "<styleSheet xmlns=\"\(Self.main)\"><cellStyles><cellStyle name=\"Normal\"/></cellStyles></styleSheet>"
        let source = ["/xl/sharedStrings.xml": strings, "/xl/comments1.xml": comments, "/xl/styles.xml": styles]
        let result = [
            "/xl/sharedStrings.xml": rewriteTexts(strings, gap: false, dictionary),
            "/xl/comments1.xml": rewriteTexts(comments, gap: gapInComments, dictionary),
            "/xl/styles.xml": styles,
        ]
        let rewritten: [String: RewriteKind] = ["/xl/sharedStrings.xml": .xml, "/xl/comments1.xml": .xml]
        return (Book(source: source, result: result, rewritten: rewritten), dictionary)
    }

    /// `utf16`: parts written in UTF-16 with a byte order mark (big-endian: true), in the source and the result.
    private func audit(
        _ book: Book, _ dictionary: AuditDictionary, sheetNames: [String: String] = [:], chunk: Int = Int.max,
        utf16: [String: Bool] = [:]
    ) throws -> AnonymizationAuditResult {
        func bytes(_ part: String, _ text: String) -> [UInt8] {
            guard let bigEndian = utf16[part] else { return Array(text.utf8) }
            let units = text.utf16.flatMap {
                bigEndian ? [UInt8($0 >> 8), UInt8($0 & 0xFF)] : [UInt8($0 & 0xFF), UInt8($0 >> 8)]
            }
            return (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) + units
        }
        func package(_ parts: [String: String]) -> Package {
            Package(
                parts: Dictionary(uniqueKeysWithValues: parts.map { (Self.name($0.key), bytes($0.key, $0.value)) }),
                chunk: chunk)
        }
        let source = package(book.source)
        let result = package(book.result)
        let audit = AnonymizationAudit(
            dictionary: dictionary, sheetNames: sheetNames, parts: book.source.keys.map(Self.name),
            rewritten: Dictionary(uniqueKeysWithValues: book.rewritten.map { (Self.name($0.key), $0.value) }))
        return try audit.run(
            source: { part throws(PartReadError) in try source.open(part) },
            result: { part throws(PartReadError) in try result.open(part) })
    }

    private func expectNoValues(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for secret in Self.secrets {
            #expect(!text.contains(secret), "a value of the book in the audit's output", sourceLocation: sourceLocation)
        }
    }

    // MARK: A-1

    @Test func aCompleteRewritePasses() throws {
        let (book, dictionary) = makeBook(gapInComments: false)
        let result = try audit(book, dictionary)
        #expect(result.failures.isEmpty)
        #expect(result.keptTextLike.isEmpty)
        #expect(!result.sampled)
    }

    @Test func aRuleGapGivesResidue() throws {
        let (book, dictionary) = makeBook(gapInComments: true)
        let result = try audit(book, dictionary)
        #expect(
            result.failures == [RewriteAuditFailure(code: "residue", part: Self.name("/xl/comments1.xml"), count: 1)])
        expectNoValues(String(describing: result))
        expectNoValues(String(reflecting: result))
        let json = try JSONEncoder().encode(result.failures)
        expectNoValues(String(decoding: json, as: UTF8.self))
    }

    @Test func theAuditFollowsEveryCutOfTheBytes() throws {
        let (book, dictionary) = makeBook(gapInComments: true)
        for chunk in [1, 2, 3, 7] {
            let result = try audit(book, dictionary, chunk: chunk)
            #expect(result.failures.map(\.count) == [1], "chunk \(chunk)")
        }
    }

    @Test(arguments: [false, true])
    func aUTF16PartIsReadAsText(bigEndian: Bool) throws {
        // custom XML in UTF-16 (decision of 20.12.2026): the audit decodes it before it looks for words
        for chunk in [1, 3, Int.max] {
            let (clean, cleanDictionary) = makeBook(gapInComments: false)
            let utf16 = ["/xl/comments1.xml": bigEndian, "/xl/sharedStrings.xml": bigEndian]
            #expect(try audit(clean, cleanDictionary, chunk: chunk, utf16: utf16).failures.isEmpty)
            let (gap, dictionary) = makeBook(gapInComments: true)
            #expect(
                try audit(gap, dictionary, chunk: chunk, utf16: utf16).failures
                    == [RewriteAuditFailure(code: "residue", part: Self.name("/xl/comments1.xml"), count: 1)],
                "chunk \(chunk)")
        }
    }

    @Test func aWordIsFoundBehindReferencesAndInAnyCase() throws {
        let (base, dictionary) = makeBook(gapInComments: false)
        // `K` as a reference, the rest in upper case; inside a comment and a CDATA section too
        for leak in [
            "<t>&#x4B;ONSTANTIN</t>", "<t>&#75;onstantin</t>", "<!-- konstantin -->", "<t><![CDATA[Konstantin]]></t>",
            "<t>_x004B_onstantin</t>", "<t>%4Bonstantin</t>",
        ] {
            var book = base
            book.result["/xl/sharedStrings.xml"] =
                (book.result["/xl/sharedStrings.xml"] ?? "").replacingOccurrences(of: "</sst>", with: leak + "</sst>")
            book.source["/xl/sharedStrings.xml"] =
                (book.source["/xl/sharedStrings.xml"] ?? "").replacingOccurrences(of: "</sst>", with: leak + "</sst>")
            let result = try audit(book, dictionary, chunk: 5)
            #expect(result.failures.map(\.code) == ["residue"], "\(leak.count) bytes")
        }
    }

    @Test func untouchedPartsAndKeptNotesAreKeptPositions() throws {
        let dictionary = AuditDictionary()
        // a cell said "Normal", the style keeps its name; the rules keep `c:formatCode` on purpose
        dictionary.replaced("Normal General", with: pseudonymizer.text("Normal General"))
        dictionary.kept("General")
        let styles = "<styleSheet><cellStyle name=\"Normal\"/></styleSheet>"
        let chart =
            "<c:chartSpace xmlns:c=\"\(Self.chart)\"><c:formatCode>General</c:formatCode><c:t>Normal</c:t></c:chartSpace>"
        let book = Book(
            source: ["/xl/styles.xml": styles, "/xl/charts/chart1.xml": chart],
            result: ["/xl/styles.xml": styles, "/xl/charts/chart1.xml": chart],
            rewritten: ["/xl/charts/chart1.xml": .xml])
        #expect(try audit(book, dictionary).failures.isEmpty)
    }

    @Test func shortWordsAndWordsSomeReplacementProducedAreNotLookedFor() {
        let dictionary = AuditDictionary()
        dictionary.replaced("Ivan Bob", with: "Wxyz Qrs")
        dictionary.replaced("Wxyz", with: "Abcd")
        let words = dictionary.snapshot()
        #expect(words == Set(AuditText.words("ivan".utf8, minimum: 4)))
        #expect(AuditText.words("Bob".utf8, minimum: 4).isEmpty)
        #expect(AuditText.words("&#1048;ВАН".utf8, minimum: 3) == AuditText.words("иван".utf8, minimum: 3))
        #expect(AuditText.words("Иван2Петров".utf8, minimum: 4).count == 2)
    }

    @Test func aLargeDictionaryIsSampledWithAWarning() {
        let dictionary = AuditDictionary(capacity: 8)
        for index in 0..<64 {
            // six letters, one per bit of the index: 64 different words
            var letters: [UInt8] = []
            for bit in 0..<6 {
                let set = (index >> bit) & 1
                letters.append(UInt8(97 + set * (bit + 1)))
            }
            let word = String(decoding: letters, as: UTF8.self)
            dictionary.replaced(word + "q", with: "zzzzzzz")
        }
        #expect(dictionary.isSampled)
        #expect(dictionary.snapshot().count <= 8)
    }

    @Test func binaryPartsAreSearchedInUTF8AndUTF16AtBothAlignments() throws {
        let (base, dictionary) = makeBook(gapInComments: false)
        for prefix in [[UInt8](), [0x00], [0x41, 0x00, 0x7F]] {
            for encoded in [
                Array("Petrov".utf8), Array("Petrov".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] },
            ] {
                var source = base.source.mapValues { Array($0.utf8) }
                var result = base.result.mapValues { Array($0.utf8) }
                let device = "/xl/printerSettings/printerSettings1.bin"
                source[device] = [UInt8](repeating: 0x20, count: 64)
                result[device] = prefix + encoded + [UInt8](repeating: 0, count: 8)
                let audit = AnonymizationAudit(
                    dictionary: dictionary, sheetNames: [:], parts: source.keys.map(Self.name),
                    rewritten: [
                        Self.name("/xl/sharedStrings.xml"): .xml, Self.name("/xl/comments1.xml"): .xml,
                        Self.name(device): .devmode,
                    ])
                let sourcePackage = Package(
                    parts: Dictionary(uniqueKeysWithValues: source.map { (Self.name($0.key), $0.value) }))
                let resultPackage = Package(
                    parts: Dictionary(uniqueKeysWithValues: result.map { (Self.name($0.key), $0.value) }), chunk: 3)
                let found = try audit.run(
                    source: { part throws(PartReadError) in try sourcePackage.open(part) },
                    result: { part throws(PartReadError) in try resultPackage.open(part) })
                #expect(
                    found.failures == [RewriteAuditFailure(code: "residue", part: Self.name(device), count: 1)],
                    "prefix \(prefix.count), \(encoded.count) bytes")
            }
        }
    }

    // MARK: A-2

    private func chartBook(_ formula: String, workbookName: String = "Qwert 9183") -> Book {
        let chart =
            "<c:chartSpace xmlns:c=\"\(Self.chart)\"><c:chart><c:ser><c:val><c:numRef><c:f>\(formula)</c:f>"
            + "</c:numRef></c:val></c:ser></c:chart></c:chartSpace>"
        let workbook =
            "<workbook xmlns=\"\(Self.main)\"><sheets><sheet name=\"\(workbookName)\" sheetId=\"1\"/></sheets></workbook>"
        let oldWorkbook =
            "<workbook xmlns=\"\(Self.main)\"><sheets><sheet name=\"Sales 2024\" sheetId=\"1\"/></sheets></workbook>"
        let oldChart = chart.replacingOccurrences(of: formula, with: "'Sales 2024'!$A$1:$A$5")
        return Book(
            source: ["/xl/charts/chart1.xml": oldChart, "/xl/workbook.xml": oldWorkbook],
            result: ["/xl/charts/chart1.xml": chart, "/xl/workbook.xml": workbook],
            rewritten: ["/xl/charts/chart1.xml": .xml, "/xl/workbook.xml": .xml])
    }

    private let sheets = ["Sales 2024": "Qwert 9183", "Data": "Fhkw", "---": "---"]

    @Test func anOldSheetNameInAChartFormulaRefuses() throws {
        for formula in ["'Sales 2024'!$A$1:$A$5", "'SALES 2024'!A1", "SUM('Sales 2024:Qwert 9183'!A1)", "Data!A1+1"] {
            let result = try audit(chartBook(formula), AuditDictionary(), sheetNames: sheets)
            #expect(
                result.failures
                    == [RewriteAuditFailure(code: "oldSheetName", part: Self.name("/xl/charts/chart1.xml"), count: 1)],
                "\(formula.count) bytes")
            expectNoValues(String(reflecting: result))
        }
    }

    @Test func newNamesOtherBooksAndUnchangedNamesPass() throws {
        for formula in [
            "'Qwert 9183'!$A$1:$A$5", "[1]Data!A1", "'C:\\dir\\[Book.xlsx]Data'!A1", "---!A1", "\"Data!A1\"", "Data",
        ] {
            let result = try audit(chartBook(formula), AuditDictionary(), sheetNames: sheets)
            #expect(result.failures.isEmpty, "\(formula.count) bytes")
        }
    }

    @Test func anOldNameOfASheetInTheBookRefuses() throws {
        let book = chartBook("'Qwert 9183'!A1", workbookName: "Sales 2024")
        let result = try audit(book, AuditDictionary(), sheetNames: sheets)
        #expect(
            result.failures == [
                RewriteAuditFailure(code: "oldSheetName", part: Self.name("/xl/workbook.xml"), count: 1)
            ])
    }

    @Test func formulaReferencesAreDecodedBeforeTheCheck() throws {
        let result = try audit(chartBook("&apos;Sales 2024&apos;!A1"), AuditDictionary(), sheetNames: sheets)
        #expect(result.failures.map(\.code) == ["oldSheetName"])
    }

    // MARK: A-3

    @Test func keptTextLikeAttributesAreCountedWithoutValuesAndAreNotResidue() throws {
        let (base, dictionary) = makeBook(gapInComments: false)
        var book = base
        let drawing =
            "<xdr:wsDr xmlns:xdr=\"urn:d\" xmlns:mc=\"urn:mc\" mc:Ignorable=\"x14ac xr xr2\"><xdr:cNvPr id=\"2\" "
            + "name=\"Konstantin Petrov\" descr=\"Ромашка\" title=\"%@\" ref=\"A1 B2:C3\"/>"
            + "<xdr:cNvPr name=\"Picture 1\" descr=\"Qwerty\"/></xdr:wsDr>"
        book.source["/xl/drawings/drawing1.xml"] = drawing
        // `descr` of the second picture is replaced, the rest is kept
        book.result["/xl/drawings/drawing1.xml"] = drawing.replacingOccurrences(of: "Qwerty", with: "Zxcvbn")
        book.rewritten["/xl/drawings/drawing1.xml"] = .xml
        let result = try audit(book, dictionary)
        #expect(result.failures.isEmpty)
        #expect(
            result.keptTextLike == [
                KeptTextLikeAttribute(element: "xdr:cNvPr", attribute: "descr", count: 1),
                KeptTextLikeAttribute(element: "xdr:cNvPr", attribute: "name", count: 2),
            ])
        expectNoValues(String(reflecting: result))
    }

    // MARK: Encoded data (21.12.2026)

    private func vmlBook(source gfx: String, result gfxResult: String, other: String = "") -> (
        Book, AuditDictionary
    ) {
        let (base, dictionary) = makeBook(gapInComments: false)
        var book = base
        func vml(_ data: String, _ extra: String) -> String {
            "<xml xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:o=\"urn:schemas-microsoft-com:office:office\">"
                + "<v:shape id=\"_x0000_s1025\" o:gfxdata=\"\(data)\"\(extra)/></xml>"
        }
        book.source["/xl/drawings/vmlDrawing1.vml"] = vml(gfx, other)
        book.result["/xl/drawings/vmlDrawing1.vml"] = vml(gfxResult, other)
        book.rewritten["/xl/drawings/vmlDrawing1.vml"] = .xml
        return (book, dictionary)
    }

    @Test func aKeptGfxdataRefuses() throws {
        // short, no line breaks: neither A-3 nor the length would see it
        let data = Data("Konstantin".utf8).base64EncodedString()
        let (book, dictionary) = vmlBook(source: data, result: data)
        let result = try audit(book, dictionary)
        #expect(
            result.failures == [
                RewriteAuditFailure(code: "encodedResidue", part: Self.name("/xl/drawings/vmlDrawing1.vml"), count: 1)
            ])
        expectNoValues(String(reflecting: result))
    }

    @Test func aReplacedGfxdataIsNotSearchedForWords() throws {
        // the placeholder is made from the key; here it happens to spell a replaced word
        let source = Data("Konstantin Petrov".utf8).base64EncodedString()
        let placeholder =
            String(repeating: "Petrov", count: source.count / 6) + String(repeating: "A", count: source.count % 6)
        let (book, dictionary) = vmlBook(source: source, result: placeholder)
        let result = try audit(book, dictionary)
        #expect(result.failures.isEmpty)
    }

    @Test func aLongBase64AttributeKeptAnywhereRefuses() throws {
        let long = Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7) }).base64EncodedString()
        let hash = Data((0..<64).map { UInt8($0) }).base64EncodedString()  // 88 characters: a password hash stays
        let (book, dictionary) = vmlBook(
            source: "QQ==", result: "Zw==", other: " o:blob=\"\(long)\" hashValue=\"\(hash)\"")
        let result = try audit(book, dictionary)
        #expect(result.failures.map(\.code) == ["encodedResidue"])
        #expect(result.failures.first?.count == 1)

        let (short, shortDictionary) = vmlBook(source: "QQ==", result: "Zw==", other: " hashValue=\"\(hash)\"")
        #expect(try audit(short, shortDictionary).failures.isEmpty)

        // a long list of references is of the same characters, in short words (a `sqref` of the open corpus)
        let references = (1...200).map { "B\($0)" }.joined(separator: " ")
        let (list, listDictionary) = vmlBook(source: "QQ==", result: "Zw==", other: " sqref=\"\(references)\"")
        #expect(try audit(list, listDictionary).failures.isEmpty)
    }

    // MARK: Errors

    @Test func errorsNameThePartOnly() throws {
        let (base, dictionary) = makeBook(gapInComments: false)
        var book = base
        book.result["/xl/comments1.xml"] = (book.result["/xl/comments1.xml"] ?? "")
            .replacingOccurrences(of: "ref=\"A1\"", with: "ref=\"A1\" extra=\"Konstantin\"")
        do {
            _ = try audit(book, dictionary)
            Issue.record("a result with another attribute passed")
        } catch let error as AnonymizationAuditError {
            #expect(error == .markupMismatch(Self.name("/xl/comments1.xml")))
            expectNoValues(String(reflecting: error))
        }

        book = base
        book.result["/xl/sharedStrings.xml"] = "<sst><si><t>Konstantin</t></si"
        do {
            _ = try audit(book, dictionary)
            Issue.record("a broken result passed")
        } catch let error as AnonymizationAuditError {
            #expect(error == .malformed(Self.name("/xl/sharedStrings.xml")))
        }

        book = base
        book.result["/xl/styles.xml"] = nil
        do {
            _ = try audit(book, dictionary)
            Issue.record("a missing part passed")
        } catch let error as AnonymizationAuditError {
            #expect(error == .read(Self.name("/xl/styles.xml"), .missing))
        }
    }

    @Test func aFormulaLongerThanTheTextLimitFailsClosed() throws {
        let book = chartBook(String(repeating: "A1+", count: 20) + "A1")
        var limits = ReadLimits()
        limits.maxTextAccumulationBytes = 16
        let audit = AnonymizationAudit(
            dictionary: AuditDictionary(), sheetNames: sheets, parts: book.source.keys.map(Self.name),
            rewritten: Dictionary(uniqueKeysWithValues: book.rewritten.map { (Self.name($0.key), $0.value) }),
            limits: limits)
        let source = Package(
            parts: Dictionary(uniqueKeysWithValues: book.source.map { (Self.name($0.key), Array($0.value.utf8)) }))
        let result = Package(
            parts: Dictionary(uniqueKeysWithValues: book.result.map { (Self.name($0.key), Array($0.value.utf8)) }))
        #expect(throws: AnonymizationAuditError.formulaTooLong(Self.name("/xl/charts/chart1.xml"))) {
            try audit.run(
                source: { part throws(PartReadError) in try source.open(part) },
                result: { part throws(PartReadError) in try result.open(part) })
        }
    }
}
