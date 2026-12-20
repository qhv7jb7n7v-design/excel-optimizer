// UTF-16 XML parts for the rewrite and the checks around it (design 2.6, 4.2; owner's decision of 20.12.2026:
// UTF-16 custom XML is rewritten as UTF-8 custom XML is). The lexers of the project read UTF-8: a UTF-16 part
// is transcoded for them, losslessly, and written back in its own byte order. libxml2 reads the raw bytes.

/// The encoding of an XML part's bytes as the rewrite sees it (XML 1.0 §4.3.3 and appendix F).
package enum XMLByteEncoding: Sendable, Equatable {
    case utf8
    /// `bom`: the part starts with a byte order mark (2 bytes, not part of the text).
    case utf16(bigEndian: Bool, bom: Bool)
    /// UTF-32, EBCDIC, UTF-16 that starts with no byte order mark and no XML declaration.
    case unsupported

    /// From the first four bytes (fewer only when the part is shorter).
    package static func sniff(_ head: some Collection<UInt8>) -> XMLByteEncoding {
        let bytes = Array(head.prefix(4))
        func starts(_ prefix: [UInt8]) -> Bool { bytes.starts(with: prefix) }
        // UTF-32 in either byte order (with and without a mark), EBCDIC; FF FE 00 00 is UTF-32LE or a NUL
        if starts([0x00, 0x00]) || starts([0xFF, 0xFE, 0x00, 0x00]) || starts([0x3C, 0x00, 0x00, 0x00])
            || starts([0x4C, 0x6F, 0xA7, 0x94])
        {
            return .unsupported
        }
        if starts([0xFE, 0xFF]) { return .utf16(bigEndian: true, bom: true) }
        if starts([0xFF, 0xFE]) { return .utf16(bigEndian: false, bom: true) }
        // no mark: only `<?` tells the byte order (libxml2 detects the same four bytes)
        if starts([0x3C, 0x00, 0x3F, 0x00]) { return .utf16(bigEndian: false, bom: false) }
        if starts([0x00, 0x3C, 0x00, 0x3F]) { return .utf16(bigEndian: true, bom: false) }
        if starts([0x3C, 0x00]) || starts([0x00]) { return .unsupported }
        return .utf8
    }

    /// The byte order mark as the part writes it; empty for none.
    package var bom: [UInt8] {
        switch self {
        case .utf16(let bigEndian, true): bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
        default: []
        }
    }

    /// The XML declaration agrees with the bytes. UTF-8: no `encoding`, or UTF-8. UTF-16: `UTF-16`, or the byte
    /// order of the part; a part without a byte order mark must name it (so the encoding is never a guess).
    /// `declaration` is the declaration's content as the UTF-8 lexer kept it (`xml version="1.0" …`), nil if none.
    package func accepts(declaration: [UInt8]?) -> Bool {
        let named = declaration.map(Self.declaredEncoding) ?? .absent
        switch self {
        case .utf8:
            if case .named(let name) = named { return name == "utf-8" || name == "utf8" }
            return named == .absent
        case .utf16(let bigEndian, let bom):
            switch named {
            case .absent: return bom
            case .malformed: return false
            case .named(let name):
                return name == "utf-16" || name == "utf16" || name == (bigEndian ? "utf-16be" : "utf-16le")
            }
        case .unsupported:
            return false
        }
    }

    enum Declared: Equatable {
        case absent
        case named(String)
        case malformed
    }

    /// The `encoding` of an XML declaration's content, lower-cased.
    static func declaredEncoding(_ declaration: [UInt8]) -> Declared {
        let text = String(decoding: declaration, as: UTF8.self)
        func isSpace(_ c: Character) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\r\n" }
        guard text.hasPrefix("xml"), let key = text.range(of: "encoding") else { return .absent }
        let rest = text[key.upperBound...].drop(while: isSpace)
        guard rest.first == "=" else { return .malformed }
        let quoted = rest.dropFirst().drop(while: isSpace)
        guard let quote = quoted.first, quote == "\"" || quote == "'" else { return .malformed }
        let value = quoted.dropFirst()
        guard let end = value.firstIndex(of: quote) else { return .malformed }
        return .named(value[..<end].lowercased())
    }

    /// UTF-16 units of valid UTF-8; nil if it is not.
    package static func utf16Count(_ utf8: some Collection<UInt8>) -> Int? {
        var count = 0
        var decoder = UTF8ToUTF16(bigEndian: false)
        var ok = true
        decoder.scalars(utf8) { scalar in
            count += scalar > 0xFFFF ? 2 : 1
        } invalid: {
            ok = false
        }
        return ok && decoder.isAtBoundary ? count : nil
    }
}

/// UTF-16 to UTF-8, streaming: a unit or a surrogate pair split between chunks waits for the next one. An
/// unpaired surrogate fails (libxml2 refuses it too).
package struct UTF16ToUTF8: Sendable {
    let bigEndian: Bool
    /// Bytes still to drop at the start (the byte order mark).
    private var skip: Int
    private var odd: UInt8?
    private var high: UInt16?
    private(set) var failed = false

    package init(_ encoding: XMLByteEncoding) {
        if case .utf16(let bigEndian, let bom) = encoding {
            self.bigEndian = bigEndian
            skip = bom ? 2 : 0
        } else {
            bigEndian = false
            skip = 0
        }
    }

    package mutating func decode(_ bytes: UnsafeRawBufferPointer, into out: inout [UInt8]) {
        out.reserveCapacity(out.count + bytes.count + bytes.count / 2)
        for byte in bytes {
            if skip > 0 {
                skip -= 1
                continue
            }
            guard let first = odd else {
                odd = byte
                continue
            }
            odd = nil
            let unit = bigEndian ? UInt16(first) << 8 | UInt16(byte) : UInt16(byte) << 8 | UInt16(first)
            unitDecoded(unit, &out)
            if failed { return }
        }
    }

    private mutating func unitDecoded(_ unit: UInt16, _ out: inout [UInt8]) {
        if let leading = high {
            high = nil
            guard (0xDC00...0xDFFF).contains(unit) else {
                failed = true
                return
            }
            let scalar = 0x1_0000 + (UInt32(leading - 0xD800) << 10 | UInt32(unit - 0xDC00))
            Self.append(scalar, &out)
            return
        }
        switch unit {
        case 0xD800...0xDBFF: high = unit
        case 0xDC00...0xDFFF: failed = true
        default: Self.append(UInt32(unit), &out)
        }
    }

    static func append(_ scalar: UInt32, _ out: inout [UInt8]) {
        switch scalar {
        case ..<0x80:
            out.append(UInt8(scalar))
        case ..<0x800:
            out.append(0xC0 | UInt8(scalar >> 6))
            out.append(0x80 | UInt8(scalar & 0x3F))
        case ..<0x1_0000:
            out.append(0xE0 | UInt8(scalar >> 12))
            out.append(0x80 | UInt8(scalar >> 6 & 0x3F))
            out.append(0x80 | UInt8(scalar & 0x3F))
        default:
            out.append(0xF0 | UInt8(scalar >> 18))
            out.append(0x80 | UInt8(scalar >> 12 & 0x3F))
            out.append(0x80 | UInt8(scalar >> 6 & 0x3F))
            out.append(0x80 | UInt8(scalar & 0x3F))
        }
    }

    /// The input ended between whole characters.
    package var isAtBoundary: Bool { !failed && odd == nil && high == nil && skip == 0 }
}

/// UTF-8 to UTF-16 in a byte order, streaming: a character split between chunks waits for the next one. Invalid
/// UTF-8 (overlong forms, surrogates, more than U+10FFFF) fails.
package struct UTF8ToUTF16: Sendable {
    let bigEndian: Bool
    private var scalar: UInt32 = 0
    private var needed = 0
    private var minimum: UInt32 = 0
    private(set) var failed = false

    package init(bigEndian: Bool) {
        self.bigEndian = bigEndian
    }

    package mutating func encode(_ bytes: some Collection<UInt8>, into out: inout [UInt8]) {
        out.reserveCapacity(out.count + 2 * bytes.count)
        let bigEndian = bigEndian
        func unit(_ value: UInt16) {
            if bigEndian {
                out.append(UInt8(value >> 8))
                out.append(UInt8(value & 0xFF))
            } else {
                out.append(UInt8(value & 0xFF))
                out.append(UInt8(value >> 8))
            }
        }
        scalars(bytes) { scalar in
            if scalar > 0xFFFF {
                let value = scalar - 0x1_0000
                unit(0xD800 | UInt16(value >> 10))
                unit(0xDC00 | UInt16(value & 0x3FF))
            } else {
                unit(UInt16(scalar))
            }
        } invalid: {
            // `failed` is set: the caller sees it
        }
    }

    mutating func scalars(_ bytes: some Collection<UInt8>, _ body: (UInt32) -> Void, invalid: () -> Void) {
        for byte in bytes {
            if failed { return }
            if needed > 0 {
                guard byte & 0xC0 == 0x80 else { return fail(invalid) }
                scalar = scalar << 6 | UInt32(byte & 0x3F)
                needed -= 1
                if needed == 0 {
                    guard scalar >= minimum, scalar <= 0x10_FFFF, !(0xD800...0xDFFF).contains(scalar) else {
                        return fail(invalid)
                    }
                    body(scalar)
                }
                continue
            }
            switch byte {
            case 0x00..<0x80: body(UInt32(byte))
            case 0xC0..<0xE0: start(UInt32(byte & 0x1F), 1, 0x80)
            case 0xE0..<0xF0: start(UInt32(byte & 0x0F), 2, 0x800)
            case 0xF0..<0xF8: start(UInt32(byte & 0x07), 3, 0x1_0000)
            default: return fail(invalid)
            }
        }
    }

    private mutating func start(_ bits: UInt32, _ count: Int, _ least: UInt32) {
        scalar = bits
        needed = count
        minimum = least
    }

    private mutating func fail(_ invalid: () -> Void) {
        failed = true
        invalid()
    }

    /// The input ended between whole characters.
    package var isAtBoundary: Bool { !failed && needed == 0 }
}

/// An XML part as UTF-8 for the lexers of the checks (L1-R2 does not use it; the audit, the tag scan do): a UTF-16
/// part is transcoded without its byte order mark, any other is passed through as it is. `encoding` is known after
/// the first read. A UTF-16 part that is not valid UTF-16 is `PartReadError.xml`.
package final class XMLUTF8View: ByteSource {
    private let source: any ByteSource
    private(set) package var encoding: XMLByteEncoding?
    private var decoder = UTF16ToUTF8(.utf8)
    private var raw = [UInt8](repeating: 0, count: 64 << 10)
    private var out: [UInt8] = []
    private var outStart = 0
    private var ended = false

    package init(_ source: any ByteSource) {
        self.source = source
    }

    package func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        while outStart == out.count {
            if ended { return 0 }
            out.removeAll(keepingCapacity: true)
            outStart = 0
            try refill()
        }
        let count = min(buffer.count, out.count - outStart)
        out.withUnsafeBytes { bytes in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[outStart..<outStart + count]))
        }
        outStart += count
        return count
    }

    private func refill() throws(PartReadError) {
        var filled = 0
        // the first four bytes decide the encoding
        repeat {
            let got = try pull(at: filled)
            if got == 0 {
                ended = true
                break
            }
            filled += got
        } while encoding == nil && filled < 4
        let chunk = raw[0..<filled]
        if encoding == nil {
            let sniffed = XMLByteEncoding.sniff(chunk)
            encoding = sniffed
            decoder = UTF16ToUTF8(sniffed)
        }
        if case .utf16 = encoding {
            raw.withUnsafeBytes { decoder.decode(UnsafeRawBufferPointer(rebasing: $0[0..<filled]), into: &out) }
            if decoder.failed || (ended && !decoder.isAtBoundary) { throw .xml(line: 0, column: 0, offset: 0) }
        } else {
            out.append(contentsOf: chunk)
        }
    }

    private func pull(at offset: Int) throws(PartReadError) -> Int {
        var outcome: Result<Int, PartReadError> = .success(0)
        raw.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[offset...])))
            } catch {
                outcome = .failure(error)
            }
        }
        return try outcome.get()
    }
}

@available(*, unavailable)
extension XMLUTF8View: Sendable {}
