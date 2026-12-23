import Synchronization
import XLCore
import XLPackage

// The anonymizer's audit of its own result (design 2.6, section 6): A-1 residue of replaced words, A-2 old sheet
// names in formulas, A-3 kept attribute values that look like text. Runs after L1, before the commit, on the
// temporary file. It reports counts and places only: no value of the book leaves it, in a result or in an error.

// MARK: - The dictionary of A-1

/// The words the rules replaced, as 64-bit hashes (design 2.6, section 6, A-1). The rewriter notes every value it
/// replaces and every value it keeps on purpose; the audit then looks for the replaced words in the result.
///
/// A word is a run of at least `minimumLetters` letters of one script (case folded), read after decoding XML
/// references (`&amp;`, `&#1048;`), `_xHHHH_` and `%HH`. The dictionary is
/// *replaced − kept − produced*: a word that is also kept somewhere (a style name, a function in a formula) or
/// that some replacement happens to produce is not looked for. Notes come from any thread.
package final class AuditDictionary: Sendable {
    package static let defaultMinimumLetters = 4
    /// Design 2.6, section 6: more distinct words than this — check a sample, with a warning.
    package static let defaultCapacity = 1 << 23

    package let minimumLetters: Int
    package let capacity: Int

    private struct State {
        var replaced: Set<UInt64> = []
        var kept: Set<UInt64> = []
        var produced: Set<UInt64> = []
        /// A word is in the sample when `hash & mask == 0`; 0 keeps all.
        var mask: UInt64 = 0

        mutating func insert(_ words: [UInt64], into set: WritableKeyPath<State, Set<UInt64>>) {
            for word in words where word & mask == 0 { self[keyPath: set].insert(word) }
        }

        mutating func shrink(to capacity: Int) {
            while replaced.count > capacity, mask < UInt64.max >> 1 {
                mask = mask << 1 | 1
                let sample = mask
                replaced = replaced.filter { $0 & sample == 0 }
                kept = kept.filter { $0 & sample == 0 }
                produced = produced.filter { $0 & sample == 0 }
            }
        }
    }

    private let state = Mutex(State())

    package init(minimumLetters: Int = defaultMinimumLetters, capacity: Int = defaultCapacity) {
        self.minimumLetters = max(minimumLetters, 1)
        self.capacity = max(capacity, 1)
    }

    /// A value replaced in XML as it is written (`raw`, references not decoded), with what replaced it.
    package func replaced(xml original: some Sequence<UInt8>, with replacement: some Sequence<UInt8>) {
        note(AuditText.words(original, minimum: minimumLetters), AuditText.words(replacement, minimum: minimumLetters))
    }

    /// A decoded value (a formula's string, a name, a printer's name) replaced, with what replaced it.
    package func replaced(_ original: String, with replacement: String) {
        replaced(xml: original.utf8, with: replacement.utf8)
    }

    /// A value the rules keep on purpose in a rewritten part: structural text nodes (`c:formatCode`, VML anchors),
    /// the functions and defined names of a formula, fixed nodes of `app.xml`. Attributes need no note: the audit
    /// finds the kept ones itself by comparing the result with the source. Untouched parts need none either.
    package func kept(xml value: some Sequence<UInt8>) {
        let words = AuditText.words(value, minimum: minimumLetters)
        state.withLock { $0.insert(words, into: \.kept) }
    }

    package func kept(_ value: String) {
        kept(xml: value.utf8)
    }

    /// More distinct words than `capacity` were replaced: only a sample of them is looked for.
    package var isSampled: Bool {
        state.withLock { $0.mask != 0 }
    }

    private func note(_ original: [UInt64], _ replacement: [UInt64]) {
        state.withLock { state in
            state.insert(original, into: \.replaced)
            state.insert(replacement, into: \.produced)
            state.shrink(to: capacity)
        }
    }

    /// The words to look for.
    func snapshot() -> Set<UInt64> {
        state.withLock { $0.replaced.subtracting($0.kept).subtracting($0.produced) }
    }
}

// MARK: - The audit

/// What the audit found. `failures` refuse the result (A-1, A-2); `keptTextLike` and `sampled` are warnings.
package struct AnonymizationAuditResult: Sendable, Equatable {
    /// `residue` (A-1) and `oldSheetName` (A-2), one per part, sorted by code and part.
    package let failures: [RewriteAuditFailure]
    /// A-3, sorted by element and attribute.
    package let keptTextLike: [KeptTextLikeAttribute]
    /// The dictionary was too large: A-1 looked for a sample of the words.
    package let sampled: Bool
}

/// A-3: attribute values that look like text and were kept, counted by element and attribute as the part writes
/// them (with the prefix). Names of markup only, never the values.
package struct KeptTextLikeAttribute: Sendable, Hashable, Codable {
    package let element: String
    package let attribute: String
    package let count: Int
}

/// Why the audit could not finish; the caller fails closed (`auditError`). No values: a part and a code.
package enum AnonymizationAuditError: Error, Sendable, Equatable {
    case read(PartName, PartReadError)
    /// The audit's lexer could not follow the part (L1 parsed it, so this is not expected).
    case malformed(PartName)
    /// The source and the result of a rewritten XML part have a different number of attributes.
    case markupMismatch(PartName)
    /// A formula longer than the text limit: its sheet names cannot be checked (A-2).
    case formulaTooLong(PartName)
}

/// The audit A-1…A-3 of design 2.6, section 6, as a type of its own: it gets the source, the result, the plan's
/// parts and what the rules replaced, and knows nothing of the rules themselves.
///
/// - A-1: every part of the result is read. Untouched parts and the attribute values a rewritten XML part kept
///   (equal to the source's) are kept positions: their words leave the dictionary. Then every other text node,
///   comment, attribute value of a rewritten XML part (a UTF-16 one transcoded to UTF-8 first), and every
///   rewritten DEVMODE but its driver data (UTF-8 and UTF-16LE at both alignments) is searched for the remaining words: any hit is `residue(part, count)`.
///   Placeholder pictures, fillers and the driver data of a DEVMODE are made from the key alone and are not searched.
/// - A-2: no formula of a rewritten XML part (`f`, `formula`, `formula1/2`, `definedName`, table formulas,
///   `@refersTo`, `@location`, `@textlink`, `@formula`) names an old sheet, and no `sheet/@name` or
///   `worksheetSource/@sheet` is one: `oldSheetName(part, count)`. A sheet of another book (`[1]Sheet!`) is not
///   checked. Names whose replacement equals them (no letters or digits to change) are not looked for.
/// - A-3: kept attribute values with three letters outside ASCII, or with a space, `@` or `\` and a run of three
///   letters, counted by element and attribute. Namespace declarations and `mc:` processing attributes are left out.
/// - Encoded data (21.12.2026): a kept value of an attribute that holds base64 data (`o:gfxdata`, `EncodedData`), or
///   any kept attribute value that looks like base64 data (`EncodedData.looksEncoded`), refuses the result:
///   `encodedResidue(part, count)`. A replaced `o:gfxdata` is made from the key and is not searched (A-1).
///
/// Cancellation throws `CancellationError`.
package struct AnonymizationAudit: Sendable {
    package let dictionary: AuditDictionary
    /// Folded old names whose replacement differs from them.
    let oldSheetNames: Set<String>
    package let parts: [PartName]
    package let rewritten: [PartName: RewriteKind]
    package let limits: ReadLimits

    /// - Parameters:
    ///   - sheetNames: old name → new name, for every sheet of the book.
    ///   - parts: every part of the package (the result has the same).
    ///   - rewritten: the plan's parts (`RewritePlan.parts`).
    package init(
        dictionary: AuditDictionary, sheetNames: [String: String], parts: [PartName],
        rewritten: [PartName: RewriteKind], limits: ReadLimits = ReadLimits()
    ) {
        self.dictionary = dictionary
        var old: Set<String> = []
        for (name, replacement) in sheetNames where name.lowercased() != replacement.lowercased() {
            old.insert(name.lowercased())
        }
        oldSheetNames = old
        self.parts = parts
        self.rewritten = rewritten
        self.limits = limits
    }

    package func run(source: any ReadOnlyPackage, result: any ReadOnlyPackage) throws -> AnonymizationAuditResult {
        try run(
            source: { part throws(PartReadError) in try source.stream(part) },
            result: { part throws(PartReadError) in try result.stream(part) })
    }

    typealias Opener = (PartName) throws(PartReadError) -> any ByteSource

    func run(source: Opener, result: Opener) throws -> AnonymizationAuditResult {
        let words = dictionary.snapshot()
        let reader = ChunkReader()
        defer { reader.deallocate() }
        var kept: Set<UInt64> = []
        var hits: [PartName: [UInt64: Int]] = [:]
        var oldNames: [PartName: Int] = [:]
        var encoded: [PartName: Int] = [:]
        var textLike: [AttributeKey: Int] = [:]

        // a UTF-16 XML part (custom XML, 20.12.2026) is read by the lexer as UTF-8, as the rules saw it
        let sourceXML: Opener = { part throws(PartReadError) in XMLUTF8View(try source(part)) }
        let resultXML: Opener = { part throws(PartReadError) in XMLUTF8View(try result(part)) }

        // Kept positions first: untouched parts as they are
        for part in Set(parts).subtracting(rewritten.keys).sorted() {
            var scanner = RawScanner(minimum: dictionary.minimumLetters)
            try reader.drain(part, result) { chunk in
                scanner.feed(chunk)
                scanner.take { if words.contains($0) { kept.insert($0) } }
            }
            scanner.finish()
            scanner.take { if words.contains($0) { kept.insert($0) } }
        }

        // a placeholder picture and a filler are made from the key alone, no byte of the source is in them: words
        // found there are chance runs of compressed pixels (T10: a false residue on the private corpus). L1-R3
        // checks the pictures; DEVMODE keeps the source's bytes and is searched
        for (part, kind) in rewritten.sorted(by: { $0.key < $1.key }) where kind != .image && kind != .filler {
            var found: [UInt64: Int] = [:]
            if kind == .xml {
                // the source's attribute values worth comparing
                var index = SourceAttributes(words: words, minimum: dictionary.minimumLetters)
                var sourceLexer = AuditXMLLexer()
                try reader.drain(part, sourceXML) { chunk in
                    if !sourceLexer.feed(chunk, &index) { throw AnonymizationAuditError.malformed(part) }
                }
                guard sourceLexer.finish(&index) else { throw AnonymizationAuditError.malformed(part) }

                var visitor = ResultVisitor(
                    part: part, words: words, minimum: dictionary.minimumLetters, source: index,
                    oldSheetNames: oldSheetNames, formulaLimit: limits.maxTextAccumulationBytes)
                var lexer = AuditXMLLexer()
                try reader.drain(part, resultXML) { chunk in
                    if !lexer.feed(chunk, &visitor) { throw AnonymizationAuditError.malformed(part) }
                    if let failure = visitor.failure { throw failure }
                }
                guard lexer.finish(&visitor) else { throw AnonymizationAuditError.malformed(part) }
                if let failure = visitor.failure { throw failure }
                guard visitor.ordinal == index.ordinal else { throw AnonymizationAuditError.markupMismatch(part) }
                found = visitor.hits
                if visitor.oldSheetNames > 0 { oldNames[part] = visitor.oldSheetNames }
                if visitor.encodedResidue > 0 { encoded[part] = visitor.encodedResidue }
                textLike.merge(visitor.textLike, uniquingKeysWith: +)
            } else {
                // a DEVMODE: its driver data is filled from the key (Devmode.driverExtra) and is not searched,
                // as a filler is not; the name and the public fields are
                var whole: [UInt8] = []
                try reader.drain(part, result) { chunk in whole += chunk }
                if let extra = Devmode.driverExtra(whole) {
                    whole.replaceSubrange(extra, with: repeatElement(0, count: extra.count))
                }
                var scanner = RawScanner(minimum: dictionary.minimumLetters)
                whole.withUnsafeBytes { scanner.feed($0) }
                scanner.take { if words.contains($0) { found[$0, default: 0] += 1 } }
                scanner.finish()
                scanner.take { if words.contains($0) { found[$0, default: 0] += 1 } }
            }
            if !found.isEmpty { hits[part] = found }
        }

        var failures: [RewriteAuditFailure] = []
        for (part, found) in hits {
            let count = found.reduce(0) { $0 + (kept.contains($1.key) ? 0 : $1.value) }
            if count > 0 { failures.append(RewriteAuditFailure(code: "residue", part: part, count: count)) }
        }
        for (part, count) in oldNames {
            failures.append(RewriteAuditFailure(code: "oldSheetName", part: part, count: count))
        }
        for (part, count) in encoded {
            failures.append(RewriteAuditFailure(code: "encodedResidue", part: part, count: count))
        }
        failures.sort { ($0.code, $0.part?.rawValue ?? "") < ($1.code, $1.part?.rawValue ?? "") }
        let attributes = textLike.map {
            KeptTextLikeAttribute(element: $0.key.element, attribute: $0.key.attribute, count: $0.value)
        }
        .sorted { ($0.element, $0.attribute) < ($1.element, $1.attribute) }
        return AnonymizationAuditResult(
            failures: failures, keptTextLike: attributes, sampled: dictionary.isSampled)
    }
}

struct AttributeKey: Hashable {
    let element: String
    let attribute: String
}

/// One read buffer for all parts of a run.
private struct ChunkReader {
    static let size = 64 << 10
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.size, alignment: 1)

    func deallocate() { buffer.deallocate() }

    func drain(
        _ part: PartName, _ open: AnonymizationAudit.Opener, _ body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let stream: any ByteSource
        do throws(PartReadError) {
            stream = try open(part)
        } catch {
            throw AnonymizationAuditError.read(part, error)
        }
        while true {
            if Task.isCancelled { throw CancellationError() }
            let count: Int
            do throws(PartReadError) {
                count = try stream.read(into: buffer)
            } catch {
                throw AnonymizationAuditError.read(part, error)
            }
            if count == 0 { return }
            try body(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        }
    }
}

// MARK: - Text to words

/// Receives decoded characters.
protocol ScalarSink {
    mutating func scalar(_ value: UInt32)
    /// Something that is not a character (a byte that is not UTF-8, a broken sequence): ends a word.
    mutating func separator()
}

enum AuditText {
    /// The hashes of the words of a value, read as XML text.
    static func words(_ bytes: some Sequence<UInt8>, minimum: Int) -> [UInt64] {
        var decoder = TextDecoder()
        var sink = WordSink(minimum: minimum)
        for byte in bytes { decoder.feed(byte, &sink) }
        decoder.finish(&sink)
        return sink.words
    }

    /// The letter in lower case; nil if not a letter. Letters are those of the pseudonymizer: Unicode letters and
    /// digits outside ASCII (`PseudoText.kind`).
    @inline(__always)
    static func foldedLetter(_ value: UInt32) -> UInt32? {
        if value < 0x80 {
            let lower = value | 0x20
            return lower >= 0x61 && lower <= 0x7A ? lower : nil
        }
        switch value {
        case 0x410...0x42F: return value + 0x20  // А…Я
        case 0x430...0x44F, 0x450...0x45F: return value
        case 0x400...0x40F: return value + 0x50  // Ѐ…Џ
        default: break
        }
        guard let scalar = Unicode.Scalar(value) else { return nil }
        switch scalar.properties.generalCategory {
        case .lowercaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber:
            return value
        case .uppercaseLetter, .titlecaseLetter:
            let lower = scalar.properties.lowercaseMapping.unicodeScalars
            return lower.count == 1 ? lower.first?.value ?? value : value
        default:
            return nil
        }
    }

    /// A coarse script of a letter: Latin (with its extensions), CJK ideographs, Hangul syllables, otherwise the
    /// block of 256 characters.
    @inline(__always)
    static func script(_ value: UInt32) -> UInt32 {
        switch value {
        case 0..<0x250: 0
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x2_0000...0x3_FFFF: 0x10_0000
        case 0xAC00...0xD7AF: 0x10_0001
        default: value >> 8
        }
    }

    /// FNV-1a 64, for raw values.
    static let offset: UInt64 = 0xCBF2_9CE4_8422_2325
    static let prime: UInt64 = 0x0000_0100_0000_01B3

    @inline(__always)
    static func fnv(_ hash: UInt64, _ value: UInt64) -> UInt64 { (hash ^ value) &* prime }

    /// splitmix64's finalizer: the low bits of a word's hash are its sample.
    /// Separates a run of digits from a word with the same hash.
    static let digitSalt: UInt64 = 0x9E37_79B9_7F4A_7C15

    static func mix(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Collects the hashes of words of at least `minimum` letters.
struct WordSink: ScalarSink {
    let minimum: Int
    private var hash = AuditText.offset
    private var letters = 0
    var words: [UInt64] = []

    init(minimum: Int) { self.minimum = minimum }

    private var script: UInt32 = 0

    /// Review 0.2, В-6: runs of ASCII digits are words too, from this many digits (a number of a cell that stayed).
    static let minimumDigits = 5
    /// The script of a run of ASCII digits.
    private static let digits: UInt32 = 0xFFFF_FFFF

    mutating func scalar(_ value: UInt32) {
        if value >= 0x30 && value <= 0x39 {
            if letters > 0, script != Self.digits { separator() }
            script = Self.digits
            hash = AuditText.fnv(hash, UInt64(value))
            letters += 1
            return
        }
        guard let letter = AuditText.foldedLetter(value) else { return separator() }
        // a change of script ends a word: in a binary part, a stray byte pair read as UTF-16 is often a CJK
        // letter, and it must not glue onto the name next to it
        let block = AuditText.script(letter)
        if letters > 0, block != script { separator() }
        script = block
        hash = AuditText.fnv(hash, UInt64(letter))
        letters += 1
    }

    mutating func separator() {
        if letters >= (script == Self.digits ? max(minimum, Self.minimumDigits) : minimum) {
            words.append(AuditText.mix(hash ^ (script == Self.digits ? AuditText.digitSalt : 0)))
        }
        hash = AuditText.offset
        letters = 0
    }
}

/// Bytes to characters: UTF-8, XML references (`&amp;`, `&#1048;`, `&#x418;`), `_xHHHH_` and `%HH` (whose bytes
/// are UTF-8 again). Streaming: a reference may be cut by a chunk. Anything that does not decode is a separator,
/// or the bytes as they are where a would-be reference is not one.
struct TextDecoder {
    private var pending: [UInt8] = []
    private var value: UInt32 = 0
    private var needed = 0
    private var length = 0

    private static let ampersand = UInt8(ascii: "&")
    private static let underscore = UInt8(ascii: "_")
    private static let percent = UInt8(ascii: "%")
    private static let semicolon = UInt8(ascii: ";")

    mutating func feed<Sink: ScalarSink>(_ byte: UInt8, _ sink: inout Sink) {
        if !pending.isEmpty {
            pending.append(byte)
            resolve(byte, &sink)
        } else if byte == Self.ampersand || byte == Self.underscore || byte == Self.percent {
            pending.append(byte)
        } else {
            decode(byte, &sink)
        }
    }

    mutating func finish<Sink: ScalarSink>(_ sink: inout Sink) {
        while !pending.isEmpty { flush(&sink) }
        if needed > 0 {
            needed = 0
            sink.separator()
        }
        sink.separator()
    }

    private mutating func resolve<Sink: ScalarSink>(_ byte: UInt8, _ sink: inout Sink) {
        let position = pending.count - 1
        switch pending[0] {
        case Self.ampersand:
            if byte == Self.semicolon {
                if let decoded = Self.reference(pending) {
                    pending.removeAll(keepingCapacity: true)
                    character(decoded, &sink)
                } else {
                    flush(&sink)
                }
            } else if pending.count > 12 {
                flush(&sink)
            }
        case Self.underscore:
            let fits =
                switch position {
                case 1: byte == UInt8(ascii: "x")
                case 2...5: PseudoText.hexValue(byte) != nil
                default: byte == Self.underscore
                }
            if !fits {
                flush(&sink)
            } else if pending.count == 7 {
                let decoded = pending[2...5].reduce(UInt32(0)) { $0 << 4 | UInt32(PseudoText.hexValue($1) ?? 0) }
                pending.removeAll(keepingCapacity: true)
                character(decoded, &sink)
            }
        default:  // %
            if PseudoText.hexValue(byte) == nil {
                flush(&sink)
            } else if pending.count == 3 {
                let decoded = (PseudoText.hexValue(pending[1]) ?? 0) << 4 | (PseudoText.hexValue(pending[2]) ?? 0)
                pending.removeAll(keepingCapacity: true)
                decode(UInt8(truncatingIfNeeded: decoded), &sink)
            }
        }
    }

    /// The first pending byte is plain; the rest is read again.
    private mutating func flush<Sink: ScalarSink>(_ sink: inout Sink) {
        let bytes = pending
        pending.removeAll(keepingCapacity: true)
        guard let first = bytes.first else { return }
        decode(first, &sink)
        for byte in bytes.dropFirst() { feed(byte, &sink) }
    }

    /// A character from a reference: ends a broken UTF-8 sequence first.
    private mutating func character<Sink: ScalarSink>(_ decoded: UInt32, _ sink: inout Sink) {
        if needed > 0 {
            needed = 0
            sink.separator()
        }
        if Unicode.Scalar(decoded) != nil { sink.scalar(decoded) } else { sink.separator() }
    }

    private mutating func decode<Sink: ScalarSink>(_ byte: UInt8, _ sink: inout Sink) {
        if needed > 0 {
            if byte & 0xC0 == 0x80 {
                value = value << 6 | UInt32(byte & 0x3F)
                needed -= 1
                if needed == 0 {
                    if PseudoText.utf8Length(value) == length, Unicode.Scalar(value) != nil {
                        sink.scalar(value)
                    } else {
                        sink.separator()
                    }
                }
                return
            }
            needed = 0
            sink.separator()
        }
        switch byte {
        case 0..<0x80: sink.scalar(UInt32(byte))
        case 0xC2...0xDF: start(byte & 0x1F, 2)
        case 0xE0...0xEF: start(byte & 0x0F, 3)
        case 0xF0...0xF4: start(byte & 0x07, 4)
        default: sink.separator()
        }
    }

    private mutating func start(_ bits: UInt8, _ count: Int) {
        value = UInt32(bits)
        needed = count - 1
        length = count
    }

    /// `&amp;` … `&apos;`, `&#…;`, `&#x…;` (with the `&` and the `;`).
    static func reference(_ bytes: [UInt8]) -> UInt32? {
        let name = bytes.dropFirst().dropLast()
        switch Array(name) {
        case Array("amp".utf8): return 0x26
        case Array("lt".utf8): return 0x3C
        case Array("gt".utf8): return 0x3E
        case Array("quot".utf8): return 0x22
        case Array("apos".utf8): return 0x27
        default: break
        }
        guard name.first == UInt8(ascii: "#") else { return nil }
        let isHex = name.dropFirst().first.map { $0 == UInt8(ascii: "x") || $0 == UInt8(ascii: "X") } ?? false
        let digits = name.dropFirst(isHex ? 2 : 1)
        guard (1...8).contains(digits.count) else { return nil }
        var result: UInt32 = 0
        for byte in digits {
            guard let digit = PseudoText.hexValue(byte), isHex || digit < 10 else { return nil }
            result = result * (isHex ? 16 : 10) + UInt32(digit)
        }
        return result <= 0x10_FFFF ? result : nil
    }
}

/// UTF-16LE (and surrogate pairs) to characters; `skip` bytes first, for the odd alignment.
struct UTF16Decoder {
    private var skip: Int
    private var low: UInt8?
    private var high: UInt32?

    init(skip: Int) { self.skip = skip }

    mutating func feed<Sink: ScalarSink>(_ byte: UInt8, _ sink: inout Sink) {
        if skip > 0 {
            skip -= 1
            return
        }
        guard let first = low else {
            low = byte
            return
        }
        low = nil
        let unit = UInt32(first) | UInt32(byte) << 8
        switch unit {
        case 0xD800...0xDBFF:
            if high != nil { sink.separator() }
            high = unit
        case 0xDC00...0xDFFF:
            if let lead = high {
                sink.scalar(0x1_0000 + ((lead - 0xD800) << 10) + (unit - 0xDC00))
                high = nil
            } else {
                sink.separator()
            }
        default:
            if high != nil {
                high = nil
                sink.separator()
            }
            sink.scalar(unit)
        }
    }

    mutating func finish<Sink: ScalarSink>(_ sink: inout Sink) {
        low = nil
        high = nil
        sink.separator()
    }
}

/// A part read as bytes: UTF-8 (with the references of `TextDecoder`) and UTF-16LE at both alignments.
struct RawScanner {
    private var utf8 = TextDecoder()
    private var even = UTF16Decoder(skip: 0)
    private var odd = UTF16Decoder(skip: 1)
    private var utf8Words: WordSink
    private var evenWords: WordSink
    private var oddWords: WordSink

    init(minimum: Int) {
        utf8Words = WordSink(minimum: minimum)
        evenWords = WordSink(minimum: minimum)
        oddWords = WordSink(minimum: minimum)
    }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        for byte in bytes {
            utf8.feed(byte, &utf8Words)
            even.feed(byte, &evenWords)
            odd.feed(byte, &oddWords)
        }
    }

    mutating func finish() {
        utf8.finish(&utf8Words)
        even.finish(&evenWords)
        odd.finish(&oddWords)
    }

    /// Hands out the words found so far and forgets them.
    mutating func take(_ body: (UInt64) -> Void) {
        for words in [utf8Words.words, evenWords.words, oddWords.words] { words.forEach(body) }
        utf8Words.words.removeAll(keepingCapacity: true)
        evenWords.words.removeAll(keepingCapacity: true)
        oddWords.words.removeAll(keepingCapacity: true)
    }
}

/// Whether a value looks like text (A-3): three letters outside ASCII, or a space, `@` or `\` together with a
/// run of three letters (so that `A1 B2` and `x14ac xr` do not).
struct TextLikeProbe: ScalarSink {
    private var nonASCII = 0
    private var marker = false
    private var run = 0
    private var longest = 0

    var isTextLike: Bool { nonASCII >= 3 || (marker && longest >= 3) }

    mutating func scalar(_ value: UInt32) {
        switch value {
        case 0x20, 0x09, 0x0A, 0x0D, 0xA0, 0x40, 0x5C: marker = true
        default: break
        }
        guard AuditText.foldedLetter(value) != nil else { return separator() }
        if value >= 0x80 { nonASCII += 1 }
        run += 1
        longest = max(longest, run)
    }

    mutating func separator() { run = 0 }
}

/// Whether a decoded value is base64 data, by the test of the rules (`EncodedData.looksEncoded`).
struct EncodedProbe: ScalarSink {
    static let minimum = EncodedData.minimumCharacters
    static let line = EncodedData.minimumRun
    private(set) var characters = 0
    private(set) var other = false
    private var run = 0
    private var longest = 0
    /// Scalars of the value, of any kind.
    private(set) var length = 0

    var isEncoded: Bool { !other && characters >= Self.minimum && longest >= Self.line }

    mutating func scalar(_ value: UInt32) {
        length += 1
        if value < 0x80, EncodedData.isAlphabet(UInt8(value)) {
            characters += 1
            run += 1
            longest = max(longest, run)
        } else if value == 0x3D || value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D {
            run = 0
        } else {
            other = true
        }
    }

    mutating func separator() {}
}

/// Words, the A-3 probe and the probe of encoded data of one value.
struct ValueSink: ScalarSink {
    var words: WordSink
    var probe = TextLikeProbe()
    var encoded = EncodedProbe()

    init(minimum: Int) { words = WordSink(minimum: minimum) }

    mutating func scalar(_ value: UInt32) {
        words.scalar(value)
        probe.scalar(value)
        encoded.scalar(value)
    }

    mutating func separator() {
        words.separator()
        probe.separator()
    }
}

// MARK: - XML

enum AuditValue {
    /// A text node or a CDATA section of the element (the innermost open one).
    case text(element: [UInt8])
    case attribute(element: [UInt8], name: [UInt8])
    case comment
}

protocol AuditXMLVisitor {
    mutating func begin(_ value: AuditValue)
    mutating func byte(_ byte: UInt8)
    mutating func end()
}

/// A small lexer of well-formed XML (L1 has parsed the result with SAX2; there is no DTD): text nodes, CDATA,
/// comments and every attribute value, with the names of their elements. Independent of the rules' lexer, so
/// that a mistake there is not repeated here. False from `feed`: the lexer cannot follow the bytes.
struct AuditXMLLexer {
    private enum State {
        case text, open, endTag, processing, processingEnd, bang, comment, cdata, declaration
        case name, tag, attributeName, beforeEquals, beforeValue
        case value(UInt8)
        case selfClosing
    }

    private static let maxName = 1 << 10
    private var state = State.text
    private var inText = false
    private var stack: [[UInt8]] = []
    private var name: [UInt8] = []
    private var element: [UInt8] = []
    private var attribute: [UInt8] = []
    private var bang: [UInt8] = []
    private var run = 0  // `-` of a comment's end or `]` of a CDATA end seen so far

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

    mutating func feed<Visitor: AuditXMLVisitor>(_ bytes: UnsafeRawBufferPointer, _ visitor: inout Visitor) -> Bool {
        for byte in bytes where !step(byte, &visitor) { return false }
        return true
    }

    mutating func finish<Visitor: AuditXMLVisitor>(_ visitor: inout Visitor) -> Bool {
        if inText {
            inText = false
            visitor.end()
        }
        guard case .text = state else { return false }
        return stack.isEmpty
    }

    private mutating func step<Visitor: AuditXMLVisitor>(_ byte: UInt8, _ visitor: inout Visitor) -> Bool {
        switch state {
        case .text:
            if byte == UInt8(ascii: "<") {
                if inText {
                    inText = false
                    visitor.end()
                }
                state = .open
            } else {
                if !inText {
                    inText = true
                    visitor.begin(.text(element: stack.last ?? []))
                }
                visitor.byte(byte)
            }
        case .open:
            switch byte {
            case UInt8(ascii: "/"): state = .endTag
            case UInt8(ascii: "?"): state = .processing
            case UInt8(ascii: "!"):
                bang.removeAll(keepingCapacity: true)
                state = .bang
            default:
                guard !Self.isSpace(byte), byte != UInt8(ascii: ">") else { return false }
                name = [byte]
                state = .name
            }
        case .endTag:
            if byte == UInt8(ascii: ">") {
                guard stack.popLast() != nil else { return false }
                state = .text
            }
        case .processing:
            if byte == UInt8(ascii: "?") { state = .processingEnd }
        case .processingEnd:
            if byte == UInt8(ascii: ">") {
                state = .text
            } else if byte != UInt8(ascii: "?") {
                state = .processing
            }
        case .bang:
            bang.append(byte)
            if bang == Array("--".utf8) {
                run = 0
                visitor.begin(.comment)
                state = .comment
            } else if bang == Array("[CDATA[".utf8) {
                run = 0
                visitor.begin(.text(element: stack.last ?? []))
                state = .cdata
            } else if !Array("--".utf8).starts(with: bang) && !Array("[CDATA[".utf8).starts(with: bang) {
                state = byte == UInt8(ascii: ">") ? .text : .declaration
            }
        case .comment:
            closing(byte, UInt8(ascii: "-"), &visitor)
        case .cdata:
            closing(byte, UInt8(ascii: "]"), &visitor)
        case .declaration:
            if byte == UInt8(ascii: ">") { state = .text }
        case .name:
            if Self.isSpace(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: ">") {
                element = name
                if byte == UInt8(ascii: ">") {
                    stack.append(element)
                    state = .text
                } else {
                    state = byte == UInt8(ascii: "/") ? .selfClosing : .tag
                }
            } else {
                guard name.count < Self.maxName else { return false }
                name.append(byte)
            }
        case .tag:
            switch byte {
            case UInt8(ascii: "/"): state = .selfClosing
            case UInt8(ascii: ">"):
                stack.append(element)
                state = .text
            default:
                guard !Self.isSpace(byte) else { break }
                guard byte != UInt8(ascii: "="), byte != UInt8(ascii: "\""), byte != UInt8(ascii: "'") else {
                    return false
                }
                // the buffer is reused: the visitor holds the name only until the value ends
                attribute.removeAll(keepingCapacity: true)
                attribute.append(byte)
                state = .attributeName
            }
        case .attributeName:
            if byte == UInt8(ascii: "=") {
                state = .beforeValue
            } else if Self.isSpace(byte) {
                state = .beforeEquals
            } else {
                guard attribute.count < Self.maxName, byte != UInt8(ascii: ">"), byte != UInt8(ascii: "/") else {
                    return false
                }
                attribute.append(byte)
            }
        case .beforeEquals:
            guard Self.isSpace(byte) || byte == UInt8(ascii: "=") else { return false }
            if byte == UInt8(ascii: "=") { state = .beforeValue }
        case .beforeValue:
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                visitor.begin(.attribute(element: element, name: attribute))
                state = .value(byte)
            } else if !Self.isSpace(byte) {
                return false
            }
        case .value(let quote):
            if byte == quote {
                visitor.end()
                state = .tag
            } else {
                guard byte != UInt8(ascii: "<") else { return false }
                visitor.byte(byte)
            }
        case .selfClosing:
            guard byte == UInt8(ascii: ">") else { return false }
            state = .text
        }
        return true
    }

    /// The content of a comment (`-->`) or a CDATA section (`]]>`): the closing run is held back until it is
    /// known not to close.
    private mutating func closing<Visitor: AuditXMLVisitor>(_ byte: UInt8, _ mark: UInt8, _ visitor: inout Visitor) {
        if byte == mark {
            run += 1
            return
        }
        if byte == UInt8(ascii: ">"), run >= 2 {
            for _ in 0..<(run - 2) { visitor.byte(mark) }
            run = 0
            visitor.end()
            state = .text
            return
        }
        for _ in 0..<run { visitor.byte(mark) }
        run = 0
        visitor.byte(byte)
    }
}

enum AuditNames {
    static func local(_ name: [UInt8]) -> ArraySlice<UInt8> {
        guard let colon = name.lastIndex(of: UInt8(ascii: ":")) else { return name[...] }
        return name[(colon + 1)...]
    }

    private static let xmlns = Array("xmlns".utf8)
    private static let xmlnsPrefix = Array("xmlns:".utf8)

    static func isNamespaceDeclaration(_ name: [UInt8]) -> Bool {
        name == xmlns || name.starts(with: xmlnsPrefix)
    }

    /// Markup Compatibility's own attributes (ECMA-376 Part 3): prefixes and qualified names.
    static let compatibility: Set<[UInt8]> = Set(
        ["Ignorable", "ProcessContent", "MustUnderstand", "PreserveElements", "PreserveAttributes", "Requires"]
            .map { Array($0.utf8) })

    /// Elements whose text is a formula (design 2.6, section 6, A-2; F-07, section 2).
    static let formulaElements: Set<[UInt8]> = Set(
        ["f", "formula", "formula1", "formula2", "definedName", "calculatedColumnFormula", "totalsRowFormula"]
            .map { Array($0.utf8) })
    /// Attributes whose value is a formula or a reference with a sheet.
    static let formulaAttributes: Set<[UInt8]> = Set(
        ["refersTo", "location", "textlink", "formula"].map { Array($0.utf8) })

    /// Attributes of base64 data (`EncodedData.attributes`), by local name.
    static let encodedAttributes: [[UInt8]] = EncodedData.attributes.sorted().map { Array($0.utf8) }

    static func isEncoded(_ name: [UInt8]) -> Bool {
        contains(encodedAttributes, local(name))
    }

    /// Membership of a local name in a short list, without making an array of it: these run for every attribute
    /// and every text node of the audit (21.12.2026: an allocation each).
    static func contains(_ list: [[UInt8]], _ local: ArraySlice<UInt8>) -> Bool {
        list.contains { $0.elementsEqual(local) }
    }

    static func isFormulaElement(_ name: [UInt8]) -> Bool { contains(formulaElementList, local(name)) }
    static func isFormulaAttribute(_ name: [UInt8]) -> Bool { contains(formulaAttributeList, local(name)) }
    static func isCompatibility(_ local: ArraySlice<UInt8>) -> Bool { contains(compatibilityList, local) }

    private static let formulaElementList = formulaElements.sorted { $0.lexicographicallyPrecedes($1) }
    private static let formulaAttributeList = formulaAttributes.sorted { $0.lexicographicallyPrecedes($1) }
    private static let compatibilityList = compatibility.sorted { $0.lexicographicallyPrecedes($1) }

    /// `sheet/@name` (the book) and `worksheetSource/@sheet` (a pivot cache): a sheet name alone.
    static func isSheetName(element: [UInt8], attribute: [UInt8]) -> Bool {
        let element = local(element)
        let attribute = local(attribute)
        return (element.elementsEqual("sheet".utf8) && attribute.elementsEqual("name".utf8))
            || (element.elementsEqual("worksheetSource".utf8) && attribute.elementsEqual("sheet".utf8))
    }

    /// XML references of a raw value (`&amp;`, `&#…;`); everything else as it is (`%HH` and `_xHHHH_` belong
    /// to the formula).
    static func unescape(_ raw: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(raw.count)
        var index = 0
        while index < raw.count {
            if raw[index] == UInt8(ascii: "&"),
                let end = raw[(index + 1)..<min(raw.count, index + 13)].firstIndex(of: UInt8(ascii: ";")),
                let value = TextDecoder.reference(Array(raw[index...end])), let scalar = Unicode.Scalar(value)
            {
                out.append(contentsOf: Array(String(Character(scalar)).utf8))
                index = end + 1
            } else {
                out.append(raw[index])
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// How many sheets of this book (not `[1]Sheet!` of another) a formula names that are in `old` (folded).
    static func oldSheetNames(in formula: String, _ old: Set<String>) -> Int {
        var count = 0
        var external = false
        for token in FormulaLexer.tokens(of: formula) {
            switch token.kind {
            case .externalIndex, .externalPath:
                external = true
            case .sheetName(let quoted):
                guard !external else { continue }
                var name = FormulaLexer.text(of: token, in: formula)
                if quoted { name = name.replacingOccurrences(of: "''", with: "'") }
                if old.contains(name.lowercased()) { count += 1 }
            case .syntax, .op, .whitespace:
                break
            default:
                external = false
            }
        }
        return count
    }
}

/// Pass over a rewritten XML part of the source: the attribute values that hold a dictionary word or look like
/// text, by number in document order (namespace declarations not counted), with the hash of their bytes.
struct SourceAttributes: AuditXMLVisitor {
    let words: Set<UInt64>
    private let template: ValueSink
    private(set) var ordinal = 0
    private(set) var ordinals: [Int] = []
    private(set) var hashes: [UInt64] = []
    private var active = false
    private var encodedName = false
    private var decoder = TextDecoder()
    private var sink: ValueSink
    private var hash = AuditText.offset

    init(words: Set<UInt64>, minimum: Int) {
        self.words = words
        template = ValueSink(minimum: minimum)
        sink = template
    }

    mutating func begin(_ value: AuditValue) {
        active = false
        guard case .attribute(_, let name) = value, !AuditNames.isNamespaceDeclaration(name) else { return }
        active = true
        encodedName = AuditNames.isEncoded(name)
        decoder = TextDecoder()
        sink = template
        hash = AuditText.offset
    }

    mutating func byte(_ byte: UInt8) {
        guard active else { return }
        decoder.feed(byte, &sink)
        hash = AuditText.fnv(hash, UInt64(byte))
    }

    mutating func end() {
        guard active else { return }
        active = false
        decoder.finish(&sink)
        if encodedName || sink.encoded.isEncoded || sink.probe.isTextLike
            || sink.words.words.contains(where: words.contains)
        {
            ordinals.append(ordinal)
            hashes.append(hash)
        }
        ordinal += 1
    }
}

/// Pass over a rewritten XML part of the result: A-1 hits and kept words, A-2, A-3.
struct ResultVisitor: AuditXMLVisitor {
    private enum Kind {
        case skip
        case attribute(element: [UInt8], name: [UInt8])
        case text
    }

    let part: PartName
    let words: Set<UInt64>
    private let old: Set<String>
    private let formulaLimit: Int
    private let sourceOrdinals: [Int]
    private let sourceHashes: [UInt64]
    private let template: ValueSink
    private var cursor = 0

    private(set) var ordinal = 0
    /// Dictionary words met elsewhere, with how often.
    private(set) var hits: [UInt64: Int] = [:]
    private(set) var oldSheetNames = 0
    /// Kept values of encoded data.
    private(set) var encodedResidue = 0
    private(set) var textLike: [AttributeKey: Int] = [:]
    private(set) var failure: AnonymizationAuditError?

    private var kind = Kind.skip
    private var decoder = TextDecoder()
    private var sink: ValueSink
    private var hash = AuditText.offset
    /// The raw value of a formula context (A-2), nil elsewhere.
    private var formula: [UInt8]?
    private var bare = false
    private var overflow = false

    init(
        part: PartName, words: Set<UInt64>, minimum: Int, source: SourceAttributes, oldSheetNames: Set<String>,
        formulaLimit: Int
    ) {
        self.part = part
        self.words = words
        old = oldSheetNames
        self.formulaLimit = formulaLimit
        sourceOrdinals = source.ordinals
        sourceHashes = source.hashes
        template = ValueSink(minimum: minimum)
        sink = template
    }

    mutating func begin(_ value: AuditValue) {
        decoder = TextDecoder()
        sink = template
        hash = AuditText.offset
        formula = nil
        bare = false
        overflow = false
        switch value {
        case .attribute(let element, let name):
            if AuditNames.isNamespaceDeclaration(name) {
                kind = .skip
                return
            }
            kind = .attribute(element: element, name: name)
            bare = AuditNames.isSheetName(element: element, attribute: name)
            if bare || AuditNames.isFormulaAttribute(name) { formula = [] }
        case .text(let element):
            kind = .text
            if AuditNames.isFormulaElement(element) { formula = [] }
        case .comment:
            kind = .text
        }
    }

    mutating func byte(_ byte: UInt8) {
        if case .skip = kind { return }
        decoder.feed(byte, &sink)
        hash = AuditText.fnv(hash, UInt64(byte))
        if formula != nil {
            if formula?.count ?? 0 < formulaLimit { formula?.append(byte) } else { overflow = true }
        }
    }

    mutating func end() {
        let value = kind
        kind = .skip
        switch value {
        case .skip:
            return
        case .attribute(let element, let name):
            decoder.finish(&sink)
            while cursor < sourceOrdinals.count, sourceOrdinals[cursor] < ordinal { cursor += 1 }
            let isKept =
                cursor < sourceOrdinals.count && sourceOrdinals[cursor] == ordinal && sourceHashes[cursor] == hash
            ordinal += 1
            let encodedName = AuditNames.isEncoded(name)
            if isKept, (encodedName && sink.encoded.length > 0) || sink.encoded.isEncoded {
                encodedResidue += 1
            } else if isKept {
                // review 0.2, В-6: the words of a kept attribute no longer hide the same word elsewhere (they did
                // for the whole book, and so masked every miss of the rules). A word that equals a replaced one is
                // no warning here: kept values are enumerations and references (`shared`, `A10000`), which match
                // words of cells on the corpus by the hundred thousand
                let local = AuditNames.local(name)
                if sink.probe.isTextLike, !AuditNames.isCompatibility(local) {
                    let key = AttributeKey(
                        element: String(decoding: element, as: UTF8.self),
                        attribute: String(decoding: name, as: UTF8.self))
                    textLike[key, default: 0] += 1
                }
            } else if !encodedName {
                // a replaced `o:gfxdata` is made from the key: chance runs of letters, as in a filler
                count()
            }
        case .text:
            decoder.finish(&sink)
            count()
        }
        guard let raw = formula else { return }
        formula = nil
        if overflow {
            failure = failure ?? .formulaTooLong(part)
            return
        }
        let text = AuditNames.unescape(raw)
        if bare {
            if old.contains(text.lowercased()) { oldSheetNames += 1 }
        } else {
            oldSheetNames += AuditNames.oldSheetNames(in: text, old)
        }
    }

    private mutating func count() {
        for word in sink.words.words where words.contains(word) { hits[word, default: 0] += 1 }
    }
}
