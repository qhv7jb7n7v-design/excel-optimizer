import Foundation

// The text of a VBA project: `vbaProject.bin` is a compound file ([MS-CFB]); its stream `VBA/dir` names the code page
// and the modules ([MS-OVBA] 2.3.4.2), and each module holds its source compressed (2.4.1). Forms keep the names they
// use (RowSource, ControlSource) in the binary stream `f` of their storage ([MS-OFORMS]). The compiled code (before the
// source of a module, in `_VBA_PROJECT` and in `__SRP_*`) may differ from the source; it is searched as bytes, like
// the forms. Macros are never run.

/// Why a project cannot be read. Codes only: nothing of the macros gets into a message.
package enum VBADefect: String, Sendable, Equatable {
    case part  // the part itself: missing, a wrong CRC, broken deflate
    case container  // not a compound file, or a damaged one
    case directory  // `VBA/dir`: missing, damaged, or not in agreement with the streams
    case codePage  // unknown, or the text is not in it
    case compression
    case noSource  // a module without its source text, or with compiled code only
    case limit
    case io
    case cancelled  // the task was cancelled: the caller calls checkCancellation()
}

package enum VBAReading: Sendable {
    case project(VBAProject)
    /// The whole project counts as not read, whatever part of it is damaged.
    case unreadable(VBADefect)
}

/// What the macros of a book say. It is private data of the book: printing or dumping the value does not show it.
package struct VBAProject: Sendable {
    /// The source text of every module, comments and string constants included.
    package let modules: [String]
    /// The streams `f` of forms and of frames inside them.
    let forms: [[UInt8]]
    /// Compiled code and the other streams of the storage `VBA`: all that is no source text.
    let compiled: [[UInt8]]
    let codePage: VBACodePage
    /// What `mentionedInForms` may spend, in bytes passed: some seconds.
    var searchBudget = 1 << 30

    /// Whether there are bytes to search: forms or compiled code.
    package var hasForms: Bool { !forms.isEmpty || !compiled.isEmpty }
}

extension VBAProject: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "VBAProject(\(modules.count) modules, \(forms.count) forms)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(self, children: ["modules": modules.count, "forms": forms.count])
    }
}

package enum VBAReader {
    package static func read(
        _ part: PartName, in package: some ReadOnlyPackage, limits: ReadLimits
    ) -> VBAReading {
        do throws(Failure) {
            return .project(try project(try bytes(of: part, in: package, limits: limits), limits: limits))
        } catch {
            return .unreadable(error.defect)
        }
    }

    struct Failure: Error {
        let defect: VBADefect

        init(_ defect: VBADefect) {
            self.defect = defect
        }

        init(_ error: CompoundFileError) {
            if case .io = error { defect = .io } else { defect = .container }
        }
    }

    /// Takes memory for what has come out, not for the size the header declares.
    private static func bytes(
        of part: PartName, in package: some ReadOnlyPackage, limits: ReadLimits
    ) throws(Failure) -> [UInt8] {
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        do throws(PartReadError) {
            let stream = try package.stream(part)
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
                if count == 0 { return result }
                guard Int64(result.count + count) <= limits.maxVBAProjectBytes else { throw .limitExceeded(.partSize) }
                result += chunk[0..<count]
            }
        } catch {
            switch error {
            case .limitExceeded: throw Failure(.limit)
            case .io: throw Failure(.io)
            default: throw Failure(.part)
            }
        }
    }

    // MARK: the project

    static func project(_ bytes: [UInt8], limits: ReadLimits) throws(Failure) -> VBAProject {
        let container: CompoundFile
        let entries: [CompoundFile.Entry]
        do throws(CompoundFileError) {
            container = try CompoundFile.open(ReadOnlyFile(bytes: bytes), maxStreamBytes: limits.maxMetadataPartBytes)
            entries = try container.allStreams()
        } catch {
            throw Failure(error)
        }
        var sources: [String: CompoundFile.Entry] = [:]
        var storage: UInt32?
        for entry in entries where entry.depth == 1 && entry.storage == "VBA" {
            // two streams or two storages of one name: readers would disagree which one runs
            guard sources.updateValue(entry, forKey: entry.name) == nil,
                storage ?? entry.storageIndex == entry.storageIndex
            else { throw Failure(.directory) }
            storage = entry.storageIndex
        }
        var left = Int64(bytes.count)
        func contents(_ entry: CompoundFile.Entry) throws(Failure) -> [UInt8] {
            do throws(CompoundFileError) {
                return try container.contents(of: entry, left: &left)
            } catch {
                throw Failure(error)
            }
        }

        guard let directoryEntry = sources["DIR"] else { throw Failure(.directory) }
        var textLeft = limits.maxVBATextBytes
        let directory = try VBADirectory(
            try decompress(try contents(directoryEntry)[...], left: &textLeft), maxModules: limits.maxVBAModules)
        guard let codePage = VBACodePage(directory.codePage) else { throw Failure(.codePage) }

        var modules: [String] = []
        var compiled: [[UInt8]] = []
        var others = sources
        others["DIR"] = nil
        for module in directory.modules {
            if Task.isCancelled { throw Failure(.cancelled) }
            guard let entry = sources[CompoundFile.upperCased(module.stream)] else { throw Failure(.directory) }
            others[entry.name] = nil
            let stream = try contents(entry)
            guard module.offset < stream.count, stream[module.offset] == 1 else { throw Failure(.noSource) }
            guard let text = codePage.decode(try decompress(stream[module.offset...], left: &textLeft)) else {
                throw Failure(.codePage)
            }
            let code = stream[..<module.offset]
            guard !isCompiledOnly(text, code) else { throw Failure(.noSource) }
            modules.append(text)
            if !code.isEmpty { compiled.append(Array(code)) }
        }
        for name in others.keys.sorted() {
            guard let entry = others[name] else { continue }
            let stream = try contents(entry)
            if !stream.isEmpty { compiled.append(stream) }
        }

        var forms: [[UInt8]] = []
        var formBytes = 0
        for entry in entries where entry.name == "F" && entry.depth > 0 {
            guard modules.count + forms.count < limits.maxVBAModules else { throw Failure(.limit) }
            let form = try contents(entry)
            formBytes += form.count
            guard formBytes <= limits.maxVBAFormBytes else { throw Failure(.limit) }
            forms.append(form)
        }
        return VBAProject(modules: modules, forms: forms, compiled: compiled, codePage: codePage)
    }

    /// Whether the source holds `Attribute` lines only while `code`, the bytes before it, holds more lines of a
    /// program than the source has blank ones. Excel writes such bytes for an empty module too. Their format is not
    /// published; in all books of Excel seen so far the table of lines starts with 0xCAFE, a version of 1 and the
    /// number of lines. Bytes without a table count as code, unless they are too few to hold one.
    static func isCompiledOnly(_ source: String, _ code: ArraySlice<UInt8>) -> Bool {
        guard code.count >= 64 else { return false }
        var blank = 0
        for line in source.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let text = line.drop { [0x20, 0x09, 0x0D].contains($0) }
            if text.isEmpty { blank += 1 } else if !text.starts(with: "Attribute ".utf8) { return false }
        }
        var hasTable = false
        let mark: [UInt8] = [0xFE, 0xCA, 0x01, 0x00]
        for index in code.indices.dropLast(5) where code[index] == mark[0] && code[index...].starts(with: mark) {
            guard Int(code[index + 4]) | Int(code[index + 5]) << 8 <= blank else { return true }
            hasTable = true
        }
        return !hasTable
    }

    // MARK: compression

    /// [MS-OVBA] 2.4.1.3. A chunk gives at most 4096 bytes and copies only from itself. `left`: what all containers
    /// of the project may still give.
    static func decompress(_ data: ArraySlice<UInt8>, left: inout Int) throws(Failure) -> [UInt8] {
        let chunkBytes = 4096
        guard data.first == 1 else { throw Failure(.compression) }
        var out: [UInt8] = []
        var index = data.startIndex + 1
        while index < data.endIndex {
            guard data.endIndex - index >= 2 else { throw Failure(.compression) }
            let header = Int(data[index]) | Int(data[index + 1]) << 8
            let end = index + (header & 0x0FFF) + 3
            index += 2
            guard header & 0x7000 == 0x3000, end <= data.endIndex else { throw Failure(.compression) }
            let start = out.count
            if header & 0x8000 == 0 {
                guard end - index == chunkBytes else { throw Failure(.compression) }
                out += data[index..<end]
                index = end
            }
            while index < end {
                let flags = data[index]
                index += 1
                for bit in 0..<8 where index < end {
                    let produced = out.count - start
                    if flags >> bit & 1 == 0 {
                        guard produced < chunkBytes else { throw Failure(.compression) }
                        out.append(data[index])
                        index += 1
                        continue
                    }
                    guard end - index >= 2, produced > 0 else { throw Failure(.compression) }
                    let token = Int(data[index]) | Int(data[index + 1]) << 8
                    index += 2
                    // ceil(log2(produced)), at least 4 (2.4.1.3.19.1)
                    let offsetBits = max(4, Int.bitWidth - (produced - 1).leadingZeroBitCount)
                    let distance = token >> (16 - offsetBits) + 1
                    let length = token & (0xFFFF >> offsetBits) + 3
                    guard distance <= produced, length <= chunkBytes - produced else { throw Failure(.compression) }
                    for _ in 0..<length { out.append(out[out.count - distance]) }
                }
            }
            left -= out.count - start
            guard left >= 0 else { throw Failure(.limit) }
        }
        return out
    }
}

/// The records of `VBA/dir` that a search needs ([MS-OVBA] 2.3.4.2): the code page and, for every module, its stream
/// and where the source starts in it. Every record is an id, a size and that many bytes, but for PROJECTVERSION.
struct VBADirectory {
    struct Module {
        let stream: String
        let offset: Int
    }

    private(set) var codePage = 0
    private(set) var modules: [Module] = []

    init(_ data: [UInt8], maxModules: Int) throws(VBAReader.Failure) {
        do throws(ZipStructureError) {
            try self.init(records: data, maxModules: maxModules)
        } catch {
            throw VBAReader.Failure(error == .unsupported(.tooManyEntries) ? .limit : .directory)
        }
    }

    private init(records data: [UInt8], maxModules: Int) throws(ZipStructureError) {
        let damaged = ZipStructureError.corrupted(.truncatedRecord)
        var reader = LittleEndianReader(data)
        var page: Int?
        var declared: Int?
        var stream: String?
        var offset: Int?
        var ended = false
        while !ended {
            let kind = try reader.u16()
            let size = Int(try reader.u32())
            // the size field of PROJECTVERSION is reserved, its two numbers take 6 bytes
            var record = LittleEndianReader(try reader.take(kind == 0x0009 ? 6 : size))
            switch kind {
            case 0x0003:  // PROJECTCODEPAGE
                guard page == nil, size == 2 else { throw damaged }
                page = Int(try record.u16())
            case 0x000F:  // PROJECTMODULES
                guard declared == nil, size == 2 else { throw damaged }
                declared = Int(try record.u16())
            case 0x0032:  // MODULESTREAMNAME, the Unicode form
                guard stream == nil, size > 0, size.isMultiple(of: 2) else { throw damaged }
                var units: [UInt16] = []
                while record.remaining > 0 { units.append(try record.u16()) }
                stream = String(decoding: units, as: UTF16.self)
            case 0x0031:  // MODULEOFFSET
                guard offset == nil, size == 4 else { throw damaged }
                offset = Int(try record.u32())
            case 0x002B:  // the end of a module
                guard let name = stream, let start = offset else { throw damaged }
                guard modules.count < maxModules else { throw .unsupported(.tooManyEntries) }
                modules.append(Module(stream: name, offset: start))
                (stream, offset) = (nil, nil)
            case 0x0010:  // the end of the records
                ended = true
            default: break
            }
        }
        // every project has at least the module of the workbook
        guard reader.remaining == 0, stream == nil, offset == nil, let page, modules.count == declared,
            !modules.isEmpty
        else { throw damaged }
        codePage = page
    }
}

/// The code page of a project. Windows and Mac pages both occur: Excel for Mac writes the latter.
struct VBACodePage: Sendable {
    private enum Kind: Sendable {
        case utf8
        case singleByte([[UInt8]])  // UTF-8 of every byte
        case multiByte(String.Encoding)
    }

    private let kind: Kind

    /// nil: a page not listed here, or not known to Foundation on this system.
    init?(_ page: Int) {
        // Windows page → `CFStringEncoding`; Foundation takes one as a raw value with the high bit set
        let singleByte: [Int: UInt] = [
            874: 0x041D, 1250: 0x0501, 1251: 0x0502, 1252: 0x0500, 1253: 0x0503, 1254: 0x0504, 1255: 0x0505,
            1256: 0x0506, 1257: 0x0507, 1258: 0x0508, 10000: 0, 10006: 6, 10007: 7, 10029: 29, 10081: 35,
        ]
        let multiByte: [Int: UInt] = [932: 0x0420, 936: 0x0421, 949: 0x0422, 950: 0x0423]
        func encoding(_ code: UInt) -> String.Encoding { String.Encoding(rawValue: 0x8000_0000 | code) }

        if page == 65001 {
            kind = .utf8
        } else if let code = multiByte[page] {
            guard String(bytes: [0x41], encoding: encoding(code)) == "A" else { return nil }
            kind = .multiByte(encoding(code))
        } else if let code = singleByte[page] {
            // byte by byte, so that a byte without a meaning does not fail the whole text
            let table = (UInt8.min...UInt8.max).map { byte -> Unicode.Scalar in
                let scalar = String(bytes: [byte], encoding: encoding(code))?.unicodeScalars.first ?? "\u{FFFD}"
                // Foundation on Linux gives an undefined byte as a C1 control, not as no text
                return byte >= 0x80 && (0x80..<0xA0).contains(scalar.value) ? "\u{FFFD}" : scalar
            }
            // ASCII must come out as it is and the upper half must have a meaning
            guard table[..<0x80].enumerated().allSatisfy({ $0.offset == Int($0.element.value) }),
                table[0x80...].contains(where: { $0 != "\u{FFFD}" })
            else { return nil }
            kind = .singleByte(table.map { Array(String(Character($0)).utf8) })
        } else {
            return nil
        }
    }

    /// nil: the text is not in UTF-8 or in a multi-byte page.
    func decode(_ bytes: [UInt8]) -> String? {
        switch kind {
        case .utf8: return String(validating: bytes, as: UTF8.self)
        case .multiByte(let encoding): return String(bytes: bytes, encoding: encoding)
        case .singleByte(let table):
            var text: [UInt8] = []
            for byte in bytes {
                if byte < 0x80 { text.append(byte) } else { text += table[Int(byte)] }
            }
            return String(decoding: text, as: UTF8.self)
        }
    }

    /// Text among other bytes: what is no character is replaced, and the next byte starts anew.
    func decodeLoosely(_ bytes: [UInt8]) -> String {
        switch kind {
        case .utf8: return String(decoding: bytes, as: UTF8.self)
        case .singleByte: return decode(bytes) ?? ""
        case .multiByte(let encoding):
            var known: [UInt16: [UInt8]] = [:]
            func character(_ pair: ArraySlice<UInt8>) -> [UInt8] {
                let key = pair.reduce(0) { $0 << 8 | UInt16($1) }
                if let seen = known[key] { return seen }
                let text = String(bytes: pair, encoding: encoding) ?? ""
                let found = text.unicodeScalars.count == 1 ? Array(text.utf8) : []
                known[key] = found
                return found
            }
            var text: [UInt8] = []
            var index = 0
            while index < bytes.count {
                if bytes[index] < 0x80 {
                    text.append(bytes[index])
                    index += 1
                    continue
                }
                let pair = character(bytes[index..<min(index + 2, bytes.count)])
                if !pair.isEmpty {
                    text += pair
                    index += 2
                    continue
                }
                let single = character(bytes[index...index])  // half-width kana
                text += single.isEmpty ? [0xEF, 0xBF, 0xBD] : single
                index += 1
            }
            return String(decoding: text, as: UTF8.self)
        }
    }
}

// MARK: names in forms and in compiled code

extension VBAProject {
    /// Which of `keys` stand anywhere in a form or in compiled code, inside a longer word too: the streams are binary
    /// and have no words. `keys` are names already passed through `fold`, the key of comparison; the streams go
    /// through it here. A stream is read as single bytes (Latin-1 and the code page of the project) and as UTF-16 from
    /// both offsets.
    /// The answer is parallel to `keys`; nil if the task was cancelled. When the search would take longer than
    /// `searchBudget`, it is not made, and every name counts as mentioned.
    package func mentionedInForms(_ keys: [String], fold: (String) -> String) -> [Bool]? {
        guard hasForms else { return [Bool](repeating: false, count: keys.count) }
        var search = SubstringSearch(keys)
        // four readings, each made (about as much work as 32 passes) and passed once per length of a name; the small
        // addition is for streams of no size
        let bytes = (forms + compiled).reduce(0) { $0 + $1.count + 64 }
        guard bytes <= searchBudget / 4 / (search.passes + 32) else { return keys.map { !$0.isEmpty } }
        for stream in forms + compiled {
            var seen: [[UInt8]] = []
            func look(_ reading: String) -> Bool {
                let text = Array(fold(reading).utf8)
                if seen.contains(text) { return true }
                defer { seen.append(text) }
                return search.look(in: text)
            }
            guard look(String(String.UnicodeScalarView(stream.map { Unicode.Scalar($0) }))),
                look(codePage.decodeLoosely(stream))
            else { return nil }
            for start in 0...1 {
                let units = stride(from: start, to: stream.count - 1, by: 2).map {
                    UInt16(stream[$0]) | UInt16(stream[$0 + 1]) << 8
                }
                guard look(String(decoding: units, as: UTF16.self)) else { return nil }
            }
        }
        return search.found
    }
}

/// Finds many needles in a text with a rolling hash, one pass per length of a needle: the time does not depend on how
/// many needles there are. Equal hashes are checked by the bytes. Of a long needle only the beginning is looked for:
/// whoever asks keeps what is found, and there are no more passes than `maxLength`.
package struct SubstringSearch {
    /// In bytes. Hardly a name that somebody uses is longer.
    package static let maxLength = 128
    private static let base: UInt64 = 0x9E37_79B9_7F4A_7C15

    /// The needles of one length.
    private struct Group {
        let length: Int
        let top: UInt64  // the weight of the byte that leaves the window
        var byHash: [UInt64: [Int]] = [:]
        /// Set for the high bits of every hash: most positions of a text stop here.
        var filter: [Bool] = []
        var shift: UInt64 = 0

        init(length: Int) {
            self.length = length
            top = (1..<length).reduce(1) { weight, _ in weight &* base }
        }

        mutating func makeFilter() {
            var bits: UInt64 = 8
            while bits < 22, 1 << bits < byHash.count * 16 { bits += 1 }
            shift = 64 - bits
            filter = [Bool](repeating: false, count: 1 << bits)
            for hash in byHash.keys { filter[Int(hash >> shift)] = true }
        }
    }

    private let needles: [[UInt8]]
    private var groups: [Group]
    package private(set) var found: [Bool]

    /// How many times a text is passed: the lengths with a needle still to find.
    var passes: Int { groups.count { !$0.byHash.isEmpty } }

    /// An empty needle is never found. One longer than `maxLength` is found where its beginning stands.
    package init(_ keys: [String]) {
        needles = keys.map { Array($0.utf8.prefix(Self.maxLength)) }
        found = [Bool](repeating: false, count: keys.count)
        var byLength: [Int: Group] = [:]
        for (index, needle) in needles.enumerated() where !needle.isEmpty {
            let hash = needle.reduce(0) { $0 &* Self.base &+ UInt64($1) }
            byLength[needle.count, default: Group(length: needle.count)].byHash[hash, default: []].append(index)
        }
        groups = byLength.values.sorted { $0.length < $1.length }
        for position in groups.indices { groups[position].makeFilter() }
    }

    /// false: the task was cancelled.
    package mutating func look(in text: [UInt8]) -> Bool {
        for position in groups.indices where groups[position].length <= text.count && !groups[position].byHash.isEmpty {
            if Task.isCancelled { return false }
            let length = groups[position].length
            var hash = text[..<(length - 1)].reduce(0) { $0 &* Self.base &+ UInt64($1) }
            var start = 0
            while let candidate = Self.next(in: text, from: &start, hash: &hash, group: groups[position]) {
                guard groups[position].byHash[candidate.hash] != nil else { continue }
                check(text[candidate.start..<candidate.start + length], hash: candidate.hash, group: position)
                if groups[position].byHash.isEmpty { break }
            }
        }
        return true
    }

    /// The next position whose hash passes the filter. `hash` covers the bytes of the window but the last one.
    private static func next(
        in text: [UInt8], from start: inout Int, hash: inout UInt64, group: Group
    ) -> (start: Int, hash: UInt64)? {
        let last = group.length - 1
        let shift = group.shift
        let top = group.top
        let base = base
        var position = start
        var rolling = hash
        var full: UInt64 = 0
        var passed = false
        let end = text.count - last
        text.withUnsafeBufferPointer { text in
            group.filter.withUnsafeBufferPointer { filter in
                while position < end, !passed {
                    full = rolling &* base &+ UInt64(text[position + last])
                    passed = filter[Int(truncatingIfNeeded: full >> shift)]
                    rolling = full &- UInt64(text[position]) &* top
                    position += 1
                }
            }
        }
        start = position
        hash = rolling
        return passed ? (position - 1, full) : nil
    }

    /// A needle found once is not looked for again, however many names share it.
    private mutating func check(_ window: ArraySlice<UInt8>, hash: UInt64, group: Int) {
        guard let indices = groups[group].byHash[hash] else { return }
        let rest = indices.filter { !needles[$0].elementsEqual(window) }
        guard rest.count < indices.count else { return }
        for index in indices where needles[index].elementsEqual(window) { found[index] = true }
        groups[group].byHash[hash] = rest.isEmpty ? nil : rest
    }
}
