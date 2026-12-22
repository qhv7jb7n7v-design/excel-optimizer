import Crypto
import Foundation
import Testing

@testable import XLModules

/// Design 2.6, 3 and 9: what the replacement keeps (length in bytes, class, case, zeros, form) and what it
/// does not (the value).
@Suite struct PseudonymizerTests {
    /// A constant: the tests must give the same bytes on every run.
    static let testKey = SymmetricKey(data: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }))
    static let otherKey = SymmetricKey(data: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 5) }))

    let pseudonymizer = Pseudonymizer(key: testKey)

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    // MARK: Determinism and the key

    // MARK: The keyed hash and the stream (21.12.2026: faster, the same bytes)

    @Test(arguments: [1, 16, 32, 63, 64, 65, 100, 200])
    func keyedHashIsHMACSHA256(keyLength: Int) {
        let key = SymmetricKey(data: Data((0..<keyLength).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }))
        for length in [0, 1, 31, 55, 56, 63, 64, 65, 127, 128, 1_000] {
            let message = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) }
            var keyed = KeyedHash(key: key)
            // in two pieces: the state carries across updates
            message.withUnsafeBytes { keyed.update(UnsafeRawBufferPointer(rebasing: $0[..<(length / 3)])) }
            message.withUnsafeBytes { keyed.update(UnsafeRawBufferPointer(rebasing: $0[(length / 3)...])) }
            let expected = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
            let got = withUnsafeBytes(of: keyed.finalize()) { Array($0) }
            #expect(got == expected, "key \(keyLength), message \(length)")
        }
    }

    /// Block `n` of a stream is `HMAC(key, label ‖ 0 ‖ domain ‖ 0 ‖ attempt ‖ value ‖ n)`, for short values and long.
    @Test(arguments: [0, 1, 6, 64, 65, 300])
    func streamBytesAreTheHMACBlocks(valueLength: Int) {
        let value = (0..<valueLength).map { UInt8(truncatingIfNeeded: $0 &* 5 &+ 48) }
        for attempt in [0, 3] {
            var stream = pseudonymizer.stream(.letters, value, attempt: attempt)
            let bytes = (0..<100).map { _ in stream.nextByte() }
            var expected: [UInt8] = []
            for counter: UInt32 in 0..<4 {
                let input =
                    Pseudonymizer.label + [0, Pseudonymizer.Domain.letters.rawValue, 0]
                    + Pseudonymizer.bigEndian(UInt32(attempt)) + value + Pseudonymizer.bigEndian(counter)
                expected += Array(HMAC<SHA256>.authenticationCode(for: input, using: Self.testKey))
            }
            #expect(bytes == Array(expected.prefix(100)), "value \(valueLength), attempt \(attempt)")
        }
    }

    @Test func theSameKeyGivesTheSameBytesAndAnotherKeyAnotherOnes() {
        let value = "Иванов Иван, ООО «Ромашка» 12 500,00"
        let first = pseudonymizer.text(value)
        #expect(first == Pseudonymizer(key: Self.testKey).text(value))
        #expect(first != Pseudonymizer(key: Self.otherKey).text(value))
        #expect(first != value)
        // the same shape under the other key
        let second = Pseudonymizer(key: Self.otherKey).text(value)
        #expect(second.utf8.count == value.utf8.count)
        #expect(second.count == value.count)
    }

    @Test func equalValuesGiveEqualReplacements() {
        let result = pseudonymizer.text("Иван Иван иван")
        let words = result.split(separator: " ").map { $0.lowercased() }
        #expect(words[0] == words[1] && words[1] == words[2])
        #expect(pseudonymizer.text("Итого").lowercased() == pseudonymizer.text("ИТОГО").lowercased())
    }

    // MARK: Length and classes

    static let texts = [
        "Zqsecretlatin", "Секретовкириллица", "秘密标记", "ΑΒΓ αβγ δ", "Ünïcödé àçcênt", "𠀀𠀁 𠀂",
        "Mixed Смешанный 混合 123 ok", "ǅ Ǆ ǆ", "Kelvin K sign", "Straße İstanbul", "x1y22z333",
        "a.b-c_d e/f\\g:h?i=j&k#l", "", "   ", "😀 emoji 😀 Привет",
    ]

    @Test(arguments: texts)
    func everyTextKeepsItsLengthInBytesAndInCharacters(_ text: String) {
        let result = pseudonymizer.text(text)
        #expect(result.utf8.count == text.utf8.count)
        #expect(result.unicodeScalars.count == text.unicodeScalars.count)
        #expect(pseudonymizer.text(Array(text.utf8)).count == text.utf8.count)
    }

    @Test(arguments: texts)
    func everyCharacterKeepsItsLengthInBytes(_ text: String) {
        let result = pseudonymizer.text(text)
        for (old, new) in zip(text.unicodeScalars, result.unicodeScalars) {
            #expect(String(old).utf8.count == String(new).utf8.count)
        }
    }

    @Test func lettersBecomeLettersOfTheClassAndTheCaseStays() {
        let latin = pseudonymizer.text("Hello WORLD")
        #expect(latin.unicodeScalars.filter { $0 != " " }.allSatisfy { $0.isASCII && $0.properties.isAlphabetic })
        #expect(latin.first?.isUppercase == true)
        #expect(latin.dropFirst().prefix(4).allSatisfy { $0.isLowercase })
        #expect(latin.suffix(5).allSatisfy { $0.isUppercase })

        let cyrillic = pseudonymizer.text("Привет МИР")
        for scalar in cyrillic.unicodeScalars where scalar != " " {
            #expect((0x410...0x44F).contains(scalar.value))
        }
        #expect(cyrillic.first?.isUppercase == true)
        #expect(cyrillic.suffix(3).allSatisfy { $0.isUppercase })

        for scalar in pseudonymizer.text("秘密标记").unicodeScalars { #expect((0x4E00...0x9FA5).contains(scalar.value)) }
        for scalar in pseudonymizer.text("𠀀𠀁").unicodeScalars { #expect((0x2_0000...0x2_A6DF).contains(scalar.value)) }
    }

    @Test func whatIsNotALetterOrADigitStays() {
        let text = "a, b; (c) — «d» [e] {f} ~g~ _x000D_ &amp; 50% 😀 \t\n"
        let result = pseudonymizer.text(text)
        let kept = { (value: String) in
            value.unicodeScalars.filter { !$0.properties.isAlphabetic && $0.properties.numericType == nil }
        }
        #expect(kept(result).map(\.value) == kept(text).map(\.value))
    }

    // MARK: Digits and numbers

    @Test func zerosStayAndOtherDigitsStayNonZero() {
        for text in ["1000", "40500", "0.05", "007", "9", "10203040506070809"] {
            let result = pseudonymizer.text(text)
            #expect(result.count == text.count)
            for (old, new) in zip(text, result) {
                if old == "0" {
                    #expect(new == "0")
                } else if old.isNumber {
                    #expect(new != "0" && new.isNumber)
                } else {
                    #expect(new == old)
                }
            }
        }
    }

    @Test func aDigitStringHasOneReplacementWhereverItStands() {
        let inCell = pseudonymizer.text("2024")
        #expect(pseudonymizer.number("2024") == inCell)
        #expect(pseudonymizer.text("Год 2024").hasSuffix(inCell))
        #expect(pseudonymizer.text("2024") != "2024")
    }

    @Test(arguments: [
        "12500", "-3", "+0.5", "0.30000000000000004", "1.5E-3", "2e10", "45123", "0", "1E+307",
        "1.7976931348623157E+308",
        "9.9E+307", ".5", "5.", "123456789012345678",
    ])
    func aNumberStaysAFiniteNumberOfTheSameForm(_ text: String) throws {
        let result = pseudonymizer.number(text)
        #expect(result.utf8.count == text.utf8.count)
        let value = try #require(Double(result))
        #expect(value.isFinite)
        // sign, point and exponent are where they were
        #expect(result.firstIndex(where: { !$0.isNumber }) == text.firstIndex(where: { !$0.isNumber }))
        if let exponent = text.firstIndex(where: { $0 == "E" || $0 == "e" }) {
            let offset = text.distance(from: text.startIndex, to: exponent)
            #expect(result.dropFirst(offset) == text.dropFirst(offset))
        }
        #expect(result == pseudonymizer.number(text))
    }

    @Test func aNumberAtTheLimitDoesNotOverflow() throws {
        for text in ["1.7976931348623157E+308", "9.99E+307", "1.8E+307", "8E+308"] {
            let result = pseudonymizer.number(text)
            if Double(text)?.isFinite == true {
                let value = try #require(Double(result))
                #expect(value.isFinite)
            }
        }
        // the key that gives a digit above 7 after "1." would overflow without the guard: try many keys
        for seed in 0..<40 {
            let other = Pseudonymizer(key: SymmetricKey(data: Data(repeating: UInt8(seed), count: 32)))
            #expect(Double(other.number("1.7976931348623157E+308"))?.isFinite == true)
        }
    }

    @Test func whatIsNotANumberIsText() {
        #expect(pseudonymizer.number("n/a").utf8.count == 3)
        #expect(pseudonymizer.number("1,5").utf8.count == 3)
        #expect(pseudonymizer.number("12abc") != "12abc")
    }

    // MARK: Character references and escapes

    @Test(arguments: [
        "&#1048;", "&#x418;", "&#X418;", "&#97;", "&#65;", "&#x61;", "&#xE9;", "&#233;", "&#20013;", "&#x4E2D;",
        "&#x20000;", "&#131072;", "&#x0418;", "&#52;", "&#x34;", "&#00097;",
    ])
    func aCharacterReferenceIsReplacedByAReferenceOfTheSameLength(_ reference: String) {
        let text = Array("a\(reference)b".utf8)
        let result = pseudonymizer.text(text)
        #expect(result.count == text.count)
        let string = String(decoding: result, as: UTF8.self)
        // "a" and "b" are letters of the Latin class, the reference in the middle is still a reference
        #expect(string.first?.isASCII == true && string.last?.isASCII == true)
        let middle = string.dropFirst().dropLast()
        #expect(middle.hasPrefix("&#") && middle.hasSuffix(";"))
        #expect(middle.count == reference.count)
        #expect(middle.hasPrefix(reference.hasPrefix("&#x") ? "&#x" : reference.hasPrefix("&#X") ? "&#X" : "&#"))
    }

    @Test func aReferenceToALetterIsWrittenAsAReferenceToALetter() throws {
        let result = String(decoding: pseudonymizer.text(Array("&#1048;&#x418;".utf8)), as: UTF8.self)
        let first = try #require(result.split(separator: ";").first)
        #expect(first.hasPrefix("&#"))
        let value = try #require(UInt32(first.dropFirst(2)))
        #expect((0x410...0x42F).contains(value) || value == 0x401)  // upper-case Cyrillic: the case of the original
        let second = try #require(result.split(separator: ";").last)
        #expect(second.hasPrefix("&#x"))
        let hex = try #require(UInt32(second.dropFirst(3), radix: 16))
        #expect((0x410...0x42F).contains(hex) || hex == 0x401)
    }

    @Test func aWordWrittenWithReferencesGivesTheWordWrittenOut() {
        // "ИВАН" with the first letter as a reference: the decoded word is the same, so is its replacement
        let plain = pseudonymizer.text("ИВАН")
        let withReference = String(decoding: pseudonymizer.text(Array("&#1048;ВАН".utf8)), as: UTF8.self)
        let decoded = withReference.replacingOccurrences(of: "&#", with: "").split(separator: ";")
        let first = UInt32(decoded[0]).flatMap(Unicode.Scalar.init)
        #expect(first.map(String.init) == String(plain.prefix(1)))
        #expect(String(decoded[1]) == String(plain.dropFirst()))
    }

    @Test func entitiesAndEscapesStayWhereTheyAre() {
        let text = Array("A &amp; B &lt;c&gt; &quot;d&quot; &apos;e&apos; _x000D_ _x005F_ x_x0041_y".utf8)
        let result = pseudonymizer.text(text)
        #expect(result.count == text.count)
        let string = String(decoding: result, as: UTF8.self)
        for kept in ["&amp;", "&lt;", "&gt;", "&quot;", "&apos;", "_x000D_", "_x005F_", "_x0041_"] {
            #expect(string.contains(kept))
        }
    }

    @Test func decodedTextHasNoEntities() {
        // as a decoded string "&amp;" is five characters, letters among them
        let result = pseudonymizer.text("&amp;")
        #expect(result.utf8.count == 5)
        #expect(result.first == "&" && result.last == ";")
        #expect(result != "&amp;")
    }

    // MARK: Paths, URLs, e-mail

    @Test func aUrlKeepsItsSchemeSeparatorsAndExtension() {
        let url = "https://example.com/Отчёты/Финансы 2024/Сводка.xlsx?user=ivan&token=a1b2#раздел"
        let result = pseudonymizer.location(url)
        #expect(result.utf8.count == url.utf8.count)
        #expect(result.hasPrefix("https://"))
        let shape = { (value: String) in value.map { $0.isLetter || $0.isNumber ? "x" : $0 } }
        #expect(shape(result) == shape(url))
        #expect(result != url)
        // the extension is in the last segment before "?"
        #expect(result.contains(".xlsx?"))
        #expect(!result.contains("Отчёты") && !result.contains("ivan") && !result.contains("example"))
    }

    @Test func aWindowsPathKeepsTheDriveAndTheExtension() {
        let path = "C:\\Users\\ivanov\\Documents\\Бюджет 2025.xlsx"
        let result = pseudonymizer.location(path)
        #expect(result.utf8.count == path.utf8.count)
        #expect(result.hasPrefix("C:\\"))
        #expect(result.hasSuffix(".xlsx"))
        #expect(!result.contains("ivanov") && !result.contains("Users") && !result.contains("Бюджет"))
        #expect(pseudonymizer.location("\\\\srvmarker\\share\\a.xls").hasSuffix("\\a.xls") == false)
        #expect(pseudonymizer.location("\\\\srvmarker\\share\\a.xls").hasSuffix(".xls"))
        #expect(pseudonymizer.location("file:///D:/data/x.csv").hasPrefix("file:///D:/"))
    }

    @Test func anEmailKeepsItsFormAndTheDomainZone() {
        let result = pseudonymizer.location("mailto:secret@marker.invalid?subject=Привет")
        #expect(result.hasPrefix("mailto:"))
        #expect(result.contains("@") && result.contains(".invalid?") && result.contains("="))
        #expect(!result.contains("secret") && !result.contains("marker") && !result.contains("Привет"))
        let plain = pseudonymizer.location("ivan.petrov@corp.example.ru")
        #expect(plain.hasSuffix(".ru") && plain.utf8.count == 27 && !plain.contains("petrov"))
    }

    @Test func percentEscapesAreReplacedByPercentEscapes() {
        let url = "http://h.example/%D0%98%D0%B2%D0%B0%D0%BD/a%20b%2Fc.pdf"
        let result = Array(pseudonymizer.location(Array(url.utf8)))
        #expect(result.count == url.utf8.count)
        let string = String(decoding: result, as: UTF8.self)
        #expect(!string.contains("%D0"))
        #expect(string.contains("%20") && string.contains("%2F") && string.hasSuffix(".pdf"))
        let escapes = string.split(separator: "/").dropFirst(2).first.map(String.init) ?? ""
        #expect(escapes.count == 24)
        let values = stride(from: 1, to: 24, by: 3).compactMap {
            UInt8(escapes.dropFirst($0).prefix(2), radix: 16)
        }
        #expect(values.count == 8 && values.allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) })
        // lower-case hex stays lower-case
        let lower = String(decoding: pseudonymizer.location(Array("x/%d0%b8".utf8)), as: UTF8.self)
        #expect(lower.dropFirst(2).allSatisfy { !"ABCDEF".contains($0) })
    }

    @Test func percentIsOrdinaryTextOutsideALocation() {
        #expect(pseudonymizer.text("100%AB") != "100%AB")
        #expect(pseudonymizer.text("50%") == pseudonymizer.text("50") + "%")
    }

    // MARK: Dates

    @Test(arguments: [
        "2024-05-17", "1999-12-31", "2024-05-17T00:00:00", "2024-05-17T10:20:30", "2024-05-17T10:20:30.123Z",
        "2024-05-17T10:20:30+03:00", "2024-05-17T00:00:00.000", "0001-01-01",
    ])
    func anIsoDateIsAnotherValidDateOfTheSameForm(_ text: String) throws {
        let result = try #require(pseudonymizer.isoDate(Array(text.utf8)))
        let string = String(decoding: result, as: UTF8.self)
        #expect(result.count == text.utf8.count)
        let parts = string.prefix(10).split(separator: "-").compactMap { Int($0) }
        #expect(parts.count == 3)
        #expect((1900...2099).contains(parts[0]) && (1...12).contains(parts[1]) && (1...28).contains(parts[2]))
        #expect(string.dropFirst(10).first == text.dropFirst(10).first)
        if text.count > 10 {
            let time = string.dropFirst(11).prefix(8).split(separator: ":").compactMap { Int($0) }
            #expect(time.count == 3 && time[0] < 24 && time[1] < 60 && time[2] < 60)
            let zone = text.dropFirst(19).drop { $0 == "." || $0.isNumber }
            #expect(string.hasSuffix(String(zone)))
            #expect(string.dropFirst(19).first == text.dropFirst(19).first)
        }
    }

    @Test func midnightStaysAndTheSameDayIsTheSameDay() throws {
        let midnight = try #require(pseudonymizer.isoDate(Array("2024-05-17T00:00:00".utf8)))
        #expect(String(decoding: midnight, as: UTF8.self).hasSuffix("T00:00:00"))
        let noon = try #require(pseudonymizer.isoDate(Array("2024-05-17T12:34:56".utf8)))
        let day = try #require(pseudonymizer.isoDate(Array("2024-05-17".utf8)))
        #expect(midnight.prefix(10) == noon.prefix(10) && noon.prefix(10) == day.prefix(10))
        #expect(Array(day) != Array("2024-05-17".utf8))
    }

    @Test(arguments: [
        "2024-5-17", "20240517", "2024-05-17 10:20:30", "2024-05-17T10:20", "2024-05-17T10:20:30Q", "x2024-05-17", "",
        "2024-05-17T10:20:30.",
    ])
    func whatIsNotAnIsoDateIsNil(_ text: String) {
        #expect(pseudonymizer.isoDate(Array(text.utf8)) == nil)
    }

    // MARK: GUIDs

    @Test func aGuidKeepsItsFormAndIsTheSameWhereverItStands() {
        let upper = "{3F2504E0-4F89-11D3-9A0C-0305E82C3301}"
        let lower = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"
        #expect(Pseudonymizer.isGUID(Array(upper.utf8)) && Pseudonymizer.isGUID(Array(lower.utf8)))
        let first = String(decoding: pseudonymizer.guid(Array(upper.utf8)), as: UTF8.self)
        #expect(first.count == upper.count && first.hasPrefix("{") && first.hasSuffix("}"))
        #expect(first != upper)
        #expect(first.filter { $0 == "-" }.count == 4)
        #expect(first.allSatisfy { "{}-0123456789ABCDEF".contains($0) })
        let second = String(decoding: pseudonymizer.guid(Array(lower.utf8)), as: UTF8.self)
        #expect(second.allSatisfy { "-0123456789abcdef".contains($0) })
        #expect(first.dropFirst().dropLast().lowercased() == second)
        #expect(first == String(decoding: pseudonymizer.guid(Array(upper.utf8)), as: UTF8.self))
    }

    @Test(arguments: [
        "", "abc", "{3F2504E0-4F89-11D3-9A0C-0305E82C3301", "3F2504E0-4F89-11D3-9A0C-0305E82C33G1",
        "3F2504E04F8911D39A0C0305E82C3301",
    ])
    func whatIsNotAGuidIsNotRecognised(_ text: String) {
        #expect(!Pseudonymizer.isGUID(Array(text.utf8)))
    }

    // MARK: Names of sheets

    @Test func theNamesOfSheetsAreUniqueAndDoNotLookLikeReferences() throws {
        let names = [
            "Лист1", "Итого", "ИТОГО2", "Sheet1", "Sheet2", "A", "B", "R", "C", "History", "Q1", "RC5", "2024",
            "Клиенты",
        ]
        let table = try SheetNameTable(pseudonymizer, names: names)
        var seen: Set<String> = []
        for name in names {
            let replacement = table.replacement(for: name)
            #expect(replacement.utf8.count == name.utf8.count && replacement.count == name.count)
            #expect(replacement.lowercased() != name.lowercased())
            // a name that is a reference itself ("Q1") cannot get a replacement of its form that is not one
            if !SheetNameTable.looksLikeReference(name) { #expect(!SheetNameTable.looksLikeReference(replacement)) }
            #expect(replacement.lowercased() != "history")
            #expect(seen.insert(replacement.lowercased()).inserted)
            #expect(!replacement.contains(where: { "[]:*?/\\".contains($0) }))
        }
    }

    @Test func aNameIsReplacedTheSameWayWithoutRegardToCase() throws {
        let table = try SheetNameTable(pseudonymizer, names: ["Итого", "Данные"])
        #expect(table.replacement(for: "Итого") == table.replacement(for: "итого"))
        // a name that is not in the table gets the plain replacement, of the same length
        let outside = table.replacement(for: "Другой")
        #expect(outside.utf8.count == "Другой".utf8.count)
        #expect(outside == pseudonymizer.text("Другой"))
    }

    @Test func aCollisionGivesAnotherReplacementAndNeverTwoEqualNames() throws {
        // 10 one-letter names: the letters that are not names leave room, so every name gets its own
        let names = (0..<10).map { String(UnicodeScalar(UInt8(0x61 + $0))) }
        let table = try SheetNameTable(pseudonymizer, names: names)
        let replacements = Set(names.map { table.replacement(for: $0).lowercased() })
        #expect(replacements.count == 10)
        #expect(!replacements.contains("r") && !replacements.contains("c"))
    }

    @Test func aNewNameIsNeverTheOldNameOfAnotherSheet() throws {
        // T7 note: audit A-2 refuses a book where a new name equals another sheet's old name
        let names = (0..<10).map { String(UnicodeScalar(UInt8(0x61 + $0))) } + ["Итого", "Данные", "Клиенты"]
        let table = try SheetNameTable(pseudonymizer, names: names)
        let old = Set(names.map { $0.lowercased() })
        for name in names {
            let replacement = table.replacement(for: name).lowercased()
            #expect(!old.contains(replacement), "\(name)")
        }
        // with 24 one-letter names (r and c cannot be used either) no name is left: refused, not repeated
        let crowded = (0..<24).map { String(UnicodeScalar(UInt8(0x61 + $0))) }
        #expect(throws: SheetNameTable.Exhausted.self) { try SheetNameTable(pseudonymizer, names: crowded) }
    }

    @Test func noRoomLeftIsRefusedWithoutValues() {
        // 26 one-letter names but "c" and "r" are references: 24 are left
        let names = (0..<26).map { String(UnicodeScalar(UInt8(0x61 + $0))) }
        #expect(throws: SheetNameTable.Exhausted.self) { try SheetNameTable(pseudonymizer, names: names) }
    }

    @Test func theReservedPrefixIsNotReplaced() throws {
        let table = try SheetNameTable(pseudonymizer, names: ["_xlnm.Print_Area", "_xlnm._FilterDatabase"])
        #expect(table.replacement(for: "_xlnm.Print_Area").hasPrefix("_xlnm."))
        #expect(table.replacement(for: "_xlnm.Print_Area") != "_xlnm.Print_Area")
        #expect(table.replacement(for: "_xlnm._FilterDatabase").hasPrefix("_xlnm._"))
    }

    @Test func aNameWithNothingToChangeStays() throws {
        let table = try SheetNameTable(pseudonymizer, names: ["000", "(0)"])
        #expect(table.replacement(for: "000") == "000" && table.replacement(for: "(0)") == "(0)")
    }

    @Test func aNameAsXMLWritesItIsReplacedByteForByte() throws {
        let table = try SheetNameTable(pseudonymizer, names: ["Продажи & Закупки", "Иван", "Q&A"])
        let raw = Array("Продажи &amp; Закупки".utf8)
        let result = try #require(table.replacement(forXML: raw))
        #expect(result.count == raw.count)
        let string = String(decoding: result, as: UTF8.self)
        #expect(string.contains(" &amp; ") && !string.contains("Продажи"))
        // a character reference is written as a character reference of the same length
        let withReference = try #require(table.replacement(forXML: Array("&#1048;ван".utf8)))
        #expect(withReference.count == "&#1048;ван".utf8.count)
        #expect(String(decoding: withReference, as: UTF8.self).hasPrefix("&#"))
        // the same name written out and with a reference is replaced to the same name
        let decoded = table.replacement(for: "Иван")
        #expect(String(decoding: withReference, as: UTF8.self).hasSuffix(String(decoded.dropFirst())))
    }

    @Test(arguments: [
        ("A1", true), ("XFD1048576", true), ("$A$1", true), ("R", true), ("c", true), ("R1C1", true), ("rc5", true),
        ("R5C", true), ("r5", true), ("AB12", true), ("Лист1", false), ("ABCD1", false), ("Sheet1", false),
        ("RR", false),
        ("A", false), ("1", false), ("Rc1x", false), ("", false), ("A1B", false),
    ])
    func theReferenceCheck(_ name: String, _ expected: Bool) {
        #expect(SheetNameTable.looksLikeReference(name) == expected)
    }
}
