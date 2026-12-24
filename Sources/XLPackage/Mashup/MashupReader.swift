// The queries of Power Query: a `DataMashup` element in a custom XML part holds base64 of a binary stream
// (MS-QDEFF 2.2), the stream holds an OPC package (2.3), and the package holds the text of the queries,
// `Formulas/Section1.m` (2.3.2). Only the text is read; no query is run, and packages inside the package stay shut.

/// Why the queries of a part cannot be read. Codes only: nothing of the queries gets into a message.
package enum MashupDefect: String, Sendable, Equatable {
    case xml  // the part itself: broken, a DTD, a wrong CRC, an element inside `DataMashup`
    case base64
    case stream  // the version or the lengths of the binary stream
    case archive  // the ZIP inside, or one of its parts
    case noSource  // no `Formulas/Section1.m`
    case encoding  // the text of the queries is not UTF-8
    case limit
    case io
    case cancelled  // the task was cancelled: the caller calls checkCancellation()
}

/// The text of the queries of one part. It is private data of the book: printing or dumping the value does not show it.
package struct MashupQueries: Sendable {
    package let text: String
    /// Some query may use a name that its text does not mention: it takes the list `Excel.CurrentWorkbook()` in any
    /// way but `{[Name="literal"]}`, or reaches functions by a computed name (`#shared`, `#sections`,
    /// `Expression.Evaluate`) or by one with an escape in it (`#"Excel.Current#(0057)orkbook"`).
    package let readsWholeNameList: Bool

    init(text: String) {
        self.text = text
        readsWholeNameList = Self.readsWholeNameList(Array(text.utf8))
    }
}

extension MashupQueries: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "MashupQueries(\(text.utf8.count) bytes)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["bytes": text.utf8.count]) }
}

package enum MashupReading: Sendable {
    /// The root of the part is not `DataMashup`.
    case absent
    case queries(MashupQueries)
    /// The part holds queries, or may hold them, and their text is not known.
    case unreadable(MashupDefect)
}

package enum MashupReader {
    /// Real queries take less than 1 MiB both ways. The reader keeps the whole text, hence a bound of its own.
    static let maxEncodedBytes = 32 << 20
    static let maxSourceBytes = 32 << 20

    /// Any XML part under `customXml` but the properties of an item. Excel keeps the queries in `item*.xml`, other
    /// programs need not. `read` accepts a part of any name.
    package static func isCandidate(_ part: PartName) -> Bool {
        let name = part.asciiLowercased
        guard name.hasPrefix("/customxml/"), name.hasSuffix(".xml") else { return false }
        return !name[(name.lastIndex(of: "/") ?? name.startIndex)...].hasPrefix("/itemprops")
    }

    /// Reads one part. A part with another root costs its first chunk only. `budget` is the one of `package`:
    /// what the ZIP inside expands to counts against the same total.
    package static func read(
        _ part: PartName, in package: some ReadOnlyPackage, limits: ReadLimits, budget: DecompressionBudget
    ) -> MashupReading {
        do throws(Failure) {
            guard let encoded = try encodedText(of: part, in: package, limits: limits) else { return .absent }
            let archive = try packageParts(of: try decodeBase64(encoded))
            return .queries(MashupQueries(text: try source(in: archive, limits: limits, budget: budget)))
        } catch {
            return .unreadable(error.defect)
        }
    }

    // MARK: the XML part

    private struct Failure: Error {
        let defect: MashupDefect

        init(_ defect: MashupDefect) {
            self.defect = defect
        }

        init(_ error: PartReadError, otherwise defect: MashupDefect) {
            switch error {
            case .limitExceeded: self.defect = .limit
            case .io: self.defect = .io
            default: self.defect = defect
            }
        }
    }

    private final class RootOnly: XMLEventHandler {
        func start(_ element: borrowing XMLStartElement) -> XMLDirective { .stop }
    }

    private final class RootText: XMLEventHandler {
        var value: String?
        var hasChildren = false

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard element.depth == 0 else {
                hasChildren = true
                return .stop
            }
            return .collectText
        }

        func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            self.value = value
            return .proceed
        }
    }

    private static func isEmpty(_ source: any ByteSource) throws(PartReadError) -> Bool {
        var outcome: Result<Int, PartReadError> = .success(0)
        withUnsafeTemporaryAllocation(byteCount: 1, alignment: 1) { buffer in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: buffer))
            } catch {
                outcome = .failure(error)
            }
        }
        return try outcome.get() == 0
    }

    /// nil: another root, or not a single byte. The namespace is not checked: with a foreign one the part is still read or refused,
    /// never passed over. Two passes, so that the text of a foreign part is never collected.
    private static func encodedText(
        of part: PartName, in package: some ReadOnlyPackage, limits: ReadLimits
    ) throws(Failure) -> String? {
        var limits = limits
        limits.maxTextAccumulationBytes = maxEncodedBytes
        let reader = XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
        do throws(PartReadError) {
            if try isEmpty(try package.prefix(part, upTo: 1)) { return nil }
            let root = try reader.parse(try package.stream(part), handler: RootOnly()).rootName
            if let root, root.localName != "DataMashup" { return nil }
        } catch {
            throw Failure(error, otherwise: .xml)
        }
        let handler = RootText()
        let summary: XMLParseSummary
        do throws(PartReadError) {
            summary = try reader.parse(try package.stream(part), handler: handler)
        } catch {
            throw Failure(error, otherwise: .xml)
        }
        if summary.cancelled { throw Failure(.cancelled) }
        guard !handler.hasChildren, let value = handler.value else { throw Failure(.xml) }
        return value
    }

    // MARK: the binary stream

    /// RFC 4648, section 4, with white space anywhere, as .NET reads it. Anything else is an error, a missing
    /// character at the end too.
    private static func decodeBase64(_ text: String) throws(Failure) -> [UInt8] {
        var out: [UInt8] = []
        var bits: UInt32 = 0
        var digits = 0
        var padding = 0
        for character in text.utf8 {
            let value: UInt8
            switch character {
            case 0x41...0x5A: value = character - 0x41  // A-Z
            case 0x61...0x7A: value = character - 0x61 + 26  // a-z
            case 0x30...0x39: value = character - 0x30 + 52  // 0-9
            case 0x2B: value = 62  // +
            case 0x2F: value = 63  // /
            case 0x20, 0x09, 0x0A, 0x0D: continue
            case 0x3D:
                padding += 1
                guard padding <= 2 else { throw Failure(.base64) }
                continue
            default: throw Failure(.base64)
            }
            guard padding == 0 else { throw Failure(.base64) }
            bits = bits << 6 | UInt32(value)
            digits += 1
            if digits == 4 {
                out.append(UInt8(truncatingIfNeeded: bits >> 16))
                out.append(UInt8(truncatingIfNeeded: bits >> 8))
                out.append(UInt8(truncatingIfNeeded: bits))
                bits = 0
                digits = 0
            }
        }
        switch (digits, padding) {
        case (0, 0): break
        case (2, 2): out.append(UInt8(truncatingIfNeeded: bits >> 4))
        case (3, 1):
            out.append(UInt8(truncatingIfNeeded: bits >> 10))
            out.append(UInt8(truncatingIfNeeded: bits >> 2))
        default: throw Failure(.base64)
        }
        return out
    }

    /// The field Package Parts. The other three fields (permissions, metadata, bindings) are only measured: the
    /// four must fill the stream exactly, so a cut stream is not taken for a whole one.
    private static func packageParts(of stream: [UInt8]) throws(Failure) -> [UInt8] {
        do throws(ZipStructureError) {
            var reader = LittleEndianReader(stream)
            guard try reader.u32() == 0 else { throw .corrupted(.truncatedRecord) }  // the version
            let archive = try reader.take(Int(try reader.u32()))
            for _ in 0..<3 { _ = try reader.take(Int(try reader.u32())) }
            guard reader.remaining == 0 else { throw .corrupted(.truncatedRecord) }
            return archive
        } catch {
            throw Failure(.stream)
        }
    }

    // MARK: the package inside

    /// The text of `Formulas/Section1.m` and of any other `.m` part: the format has no other one, so it is
    /// better searched than ignored.
    private static func source(
        in archive: [UInt8], limits: ReadLimits, budget: DecompressionBudget
    ) throws(Failure) -> String {
        let file = ReadOnlyFile(bytes: archive)
        let index: PackageIndex
        do throws(ZipStructureError) {
            index = try ZipArchiveReader.read(file, limits: limits)
        } catch {
            throw Failure(.archive)
        }
        let parts = index.parts.filter { $0.opcExtension == "m" }
        guard index.entry(for: PartName(rawValue: "/Formulas/Section1.m")) != nil else { throw Failure(.noSource) }
        let inner = ZipPackage(file: file, index: index, limits: limits, budget: budget)
        var bytes: [UInt8] = []
        for part in parts {
            if !bytes.isEmpty { bytes.append(0x0A) }
            do throws(PartReadError) {
                try append(try inner.stream(part), to: &bytes)
            } catch {
                throw Failure(error, otherwise: .archive)
            }
            if Task.isCancelled { throw Failure(.cancelled) }
        }
        guard let text = String(validating: bytes, as: UTF8.self) else { throw Failure(.encoding) }
        return text
    }

    /// Unlike `PartStream.readAll`, takes memory for what has come out, not for what the header declares.
    private static func append(_ stream: PartStream, to bytes: inout [UInt8]) throws(PartReadError) {
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try stream.read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count = try outcome.get()
            if count == 0 { return }
            guard count <= maxSourceBytes - bytes.count else { throw .limitExceeded(.text) }
            bytes += chunk[0..<count]
        }
    }
}

// MARK: the list of names

extension MashupQueries {
    /// Every mention counts, in a comment and in a string too, unless `()`, `{[Name="literal"]}` follows it. A
    /// literal with an escape (`#(0041)`) or a doubled quote is not the name as written, so it does not count as one.
    static func readsWholeNameList(_ text: [UInt8]) -> Bool {
        let list = Array("Excel.CurrentWorkbook".utf8)
        let computed = [Array("#shared".utf8), Array("#sections".utf8), Array("Expression.Evaluate".utf8)]
        for index in text.indices where text[index] == UInt8(ascii: "E") || text[index] == UInt8(ascii: "#") {
            let rest = text[index...]
            if computed.contains(where: { rest.starts(with: $0) }) { return true }
            if isDisguised(rest, [list] + computed) { return true }
            guard rest.starts(with: list) else { continue }
            var scanner = Scanner(text: text, index: index + list.count)
            guard scanner.takesOneName() else { return true }
        }
        return false
    }

    /// Whether `text` starts with a quoted identifier, `#"…"`, that an escape makes one of `names`. An escape that is
    /// not known may stand for anything.
    private static func isDisguised(_ text: ArraySlice<UInt8>, _ names: [[UInt8]]) -> Bool {
        let quote = UInt8(ascii: "\"")
        guard text.starts(with: [UInt8(ascii: "#"), quote]) else { return false }
        var name: [UInt8] = []
        var hasEscape = false
        var index = text.startIndex + 2
        while index < text.endIndex {
            if text[index] == quote {
                guard text[(index + 1)...].first == quote else { break }
                index += 1
            } else if text[index...].starts(with: "#(".utf8) {
                hasEscape = true
                guard let end = text[index...].prefix(100).firstIndex(of: UInt8(ascii: ")")),
                    let characters = unescaped(text[(index + 2)..<end])
                else { return true }
                name += characters
                index = end + 1
                continue
            }
            name.append(text[index])
            index += 1
        }
        return hasEscape && names.contains(name)
    }

    /// What stands between `#(` and `)`: `cr`, `lf`, `tab`, `#` or the four or eight digits of a character, or several
    /// of them with commas.
    private static func unescaped(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        var out: [UInt8] = []
        for item in text.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false) {
            let item = String(decoding: item, as: UTF8.self)
            switch item {
            case "cr": out.append(0x0D)
            case "lf": out.append(0x0A)
            case "tab": out.append(0x09)
            case "#": out.append(UInt8(ascii: "#"))
            default:
                guard [4, 8].contains(item.utf8.count), let code = UInt32(item, radix: 16),
                    let scalar = Unicode.Scalar(code)
                else { return nil }
                out += Array(String(Character(scalar)).utf8)
            }
        }
        return out
    }

    private struct Scanner {
        let text: [UInt8]
        var index: Int

        mutating func takesOneName() -> Bool {
            for token in ["(", ")", "{", "[", "Name", "="] where !take(token) { return false }
            guard take("\"") else { return false }
            while index < text.count, text[index] != UInt8(ascii: "\"") {
                if text[index] == UInt8(ascii: "#") { return false }
                index += 1
            }
            return take("\"") && take("]") && take("}")
        }

        /// White space, then the token.
        private mutating func take(_ token: String) -> Bool {
            while index < text.count, [0x20, 0x09, 0x0A, 0x0D].contains(text[index]) { index += 1 }
            let bytes = token.utf8
            guard bytes.count <= text.count - index, text[index..<index + bytes.count].elementsEqual(bytes) else {
                return false
            }
            index += bytes.count
            return true
        }
    }
}
