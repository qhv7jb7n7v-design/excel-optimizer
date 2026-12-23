import XLPackage

// The names and links a copy lacks, as a person reads them (techcard NAME-001, 11.1). `xlopt optimize` and the App take
// the positions from the plan, `xlopt validate` from the comparison of the two books; everything after that is one
// code, so two lists of one pair of books differ only if the positions do.

/// A name nothing in the copy mentions. Not a difference.
public struct RemovedName: Codable, Sendable, Hashable {
    /// Position among the `definedName` elements of the source.
    public let index: Int
    public let name: SensitiveText
    /// `localSheetId`: the position of a tab; nil: a name of the workbook.
    public let sheet: Int?
    public let group: NameGroup
    public let isHidden: Bool

    public init(index: Int, name: SensitiveText, sheet: Int?, group: NameGroup, isHidden: Bool) {
        self.index = index
        self.name = name
        self.sheet = sheet
        self.group = group
        self.isHidden = isHidden
    }
}

public struct RemovedLink: Codable, Sendable, Hashable {
    /// `N` of `[N]` in the source.
    public let number: Int
    public let part: PartName
    /// Packed bytes of the part and of its relationships.
    public let size: Int64
    /// nil: the link names no file (DDE). A hash in every export.
    public let address: SensitiveText?

    public init(number: Int, part: PartName, size: Int64, address: SensitiveText?) {
        self.number = number
        self.part = part
        self.size = size
        self.address = address
    }
}

public struct NameGroupCount: Codable, Sendable, Hashable {
    public let group: NameGroup
    public let count: Int

    public init(group: NameGroup, count: Int) {
        self.group = group
        self.count = count
    }
}

/// The body of a name in pieces: an address of a file written as text is one of its own, so that no export shows it.
public struct RemovedBody: Sendable, Equatable {
    public enum Piece: Sendable, Equatable {
        case text(String)
        case address(SensitiveText)
    }

    public let pieces: [Piece]
}

public struct RemovedList: Sendable, Equatable {
    /// Positions from 0, sorted.
    public let names: [UInt32]
    /// Numbers from 1, sorted.
    public let links: [UInt32]

    public init(names: [UInt32], links: [UInt32]) {
        self.names = names.sorted()
        self.links = links.sorted()
    }

    /// nil: the plan removes neither.
    public init?(_ plan: ExecutionPlan) {
        guard let book = plan.book, !book.removedNames.isEmpty || !book.removedLinks.isEmpty else { return nil }
        self.init(names: book.removedNames, links: book.removedLinks)
    }

    public enum Row: Sendable, Equatable {
        case name(RemovedName, RemovedBody)
        case link(RemovedLink)
    }

    /// Reads the rows from the source, the names in the order of the workbook, then the links. One at a time: nothing
    /// is kept here. A position the source does not have gives no row.
    public func read(from source: PreflightResult, each: (Row) -> Void) throws(PartReadError) {
        guard let opened = source.package as? ZipPackage, let context = source.context,
            let workbook = source.format.mainPart
        else { throw .missing }
        // what else has been read says nothing about this pass
        let package = ZipPackage(
            file: opened.file, index: opened.index, limits: context.limits,
            budget: DecompressionBudget(limit: context.limits.maxTotalUncompressedBytes))
        if !names.isEmpty {
            try Self.readNames(names, try package.stream(workbook), limits: context.limits) { each(.name($0, $1)) }
        }
        guard !links.isEmpty else { return }
        let parts: [PartName?]
        do throws(SheetFormError) {
            parts = try BookLinks.read(workbook, in: package, limits: context.limits)
        } catch {
            throw .missing
        }
        for number in links {
            guard number > 0, Int(number) <= parts.count, let part = parts[Int(number) - 1] else { continue }
            each(.link(Self.link(Int(number), part, in: package.index, context.graph)))
        }
    }

    static func readNames(
        _ positions: [UInt32], _ source: any ByteSource, limits: ReadLimits,
        each: (RemovedName, RemovedBody) -> Void
    ) throws(PartReadError) {
        var failure: PartReadError?
        withoutActuallyEscaping(each) { each in
            let handler = RemovedNamesHandler(positions, each)
            do throws(PartReadError) {
                _ = try XMLReader(vocabulary: RemovedNamesHandler.vocabulary, limits: limits)
                    .parse(source, handler: handler)
            } catch {
                failure = error
            }
            handler.finish()
        }
        if let failure { throw failure }
    }

    private static func link(_ number: Int, _ part: PartName, in index: PackageIndex, _ graph: PackageGraph)
        -> RemovedLink
    {
        let size = [part, part.relationshipsPart].compactMap { index.entry(for: $0)?.compressedSize }.reduce(0, +)
        let address = graph.relationships(from: part).lazy.compactMap { relationship -> String? in
            if case .external(let address) = relationship.target { address } else { nil }
        }.first
        return RemovedLink(
            number: number, part: part, size: size,
            address: address.map { SensitiveText(value: $0, sensitivity: .address) })
    }
}

private final class RemovedNamesHandler: XMLEventHandler {
    private static let definedName = XMLName(.spreadsheetML, "definedName")
    private static let attributes = ["name", "localSheetId", "hidden", "function", "vbProcedure", "xlm"]
        .map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary([definedName] + attributes)
    private static let itemID = vocabulary.id(of: definedName)

    private var waiting: ArraySlice<UInt32>
    private var each: ((RemovedName, RemovedBody) -> Void)?
    private var next: UInt32 = 0
    private var open: (index: Int, name: String, sheet: Int?, isHidden: Bool, isMacro: Bool)?

    init(_ positions: [UInt32], _ each: @escaping (RemovedName, RemovedBody) -> Void) {
        waiting = positions[...]
        self.each = each
    }

    func finish() { each = nil }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard !waiting.isEmpty else { return .stop }
        guard let name = element.name, name == Self.itemID else { return .proceed }
        defer { next += 1 }
        guard waiting.first == next else { return .proceed }
        waiting = waiting.drop { $0 == next }
        func value(_ index: Int) -> String? {
            Self.vocabulary.id(of: Self.attributes[index]).flatMap { element.attribute($0) }
        }
        // a value nobody can read is one of a macro, not of a hidden name (`NameTable`)
        func flag(_ index: Int, unreadable: Bool) -> Bool {
            switch value(index) {
            case nil, "0", "false": false
            case "1", "true": true
            default: unreadable
            }
        }
        open = (
            Int(next), value(0) ?? "", value(1).flatMap(Self.position),
            flag(2, unreadable: false), (3...5).contains { flag($0, unreadable: true) }
        )
        return .collectText
    }

    private static func position(_ text: String) -> Int? {
        text.utf8.allSatisfy { $0 &- 48 < 10 } ? UInt32(text).map { Int($0) } : nil
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let item = open else { return .proceed }
        open = nil
        each?(
            RemovedName(
                index: item.index,
                name: SensitiveText(value: item.name, sensitivity: .userName), sheet: item.sheet,
                group: NameBody.listing(NameBody.kind(of: value, isMacro: item.isMacro), isHidden: item.isHidden),
                isHidden: item.isHidden), RemovedBody(value))
        return waiting.isEmpty ? .stop : .proceed
    }
}

// MARK: addresses in a body

extension RemovedBody {
    /// Wider than it must be: a constant with a slash too many is hidden, an address never shown. `[N]` stays.
    init(_ body: String) {
        var reader = AddressReader(Array(body.utf8))
        pieces = reader.read()
    }
}

private struct AddressReader {
    private let bytes: [UInt8]
    private var index = 0
    private var pieces: [RemovedBody.Piece] = []
    /// Not yet in a piece.
    private var plain: [UInt8] = []

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func read() -> [RemovedBody.Piece] {
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\""): quoted(isTitle: false)
            case UInt8(ascii: "'"): quoted(isTitle: true)
            case UInt8(ascii: "["): bracket()
            case let byte where Self.isSeparator(byte):
                plain.append(byte)
                index += 1
            default: word()
            }
        }
        flush()
        return pieces
    }

    private mutating func flush() {
        guard !plain.isEmpty else { return }
        pieces.append(.text(String(decoding: plain, as: UTF8.self)))
        plain = []
    }

    private mutating func hide(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        flush()
        pieces.append(
            .address(SensitiveText(value: String(decoding: bytes[range], as: UTF8.self), sensitivity: .address)))
    }

    /// A text constant or a title in quotes; one nothing closes goes to the end.
    private mutating func quoted(isTitle: Bool) {
        let quote = bytes[index]
        let start = index + 1
        var end = start
        while end < bytes.count {
            if bytes[end] == quote {
                guard end + 1 < bytes.count, bytes[end + 1] == quote else { break }
                end += 1
            }
            end += 1
        }
        end = min(end, bytes.count)
        // `service|'topic'!item` of DDE
        let isTopic = isTitle && index > 0 && bytes[index - 1] == UInt8(ascii: "|")
        plain.append(quote)
        if let close = book(in: start..<end), isTitle {
            hide(start..<close)
            plain += bytes[close..<end]
        } else if isTopic || Self.isAddress(bytes[start..<end], isTitle: isTitle) || book(in: start..<end) != nil {
            hide(start..<end)
        } else {
            plain += bytes[start..<end]
        }
        if end < bytes.count { plain.append(quote) }
        index = min(end + 1, bytes.count)
    }

    /// Past the last `]` of `[Book]` when it is no number.
    private func book(in range: Range<Int>) -> Int? {
        guard let open = bytes[range].firstIndex(of: UInt8(ascii: "[")),
            let close = bytes[range].lastIndex(of: UInt8(ascii: "]")), open + 1 < close
        else { return nil }
        // `C:\folder\[3]Sheet` is an address too
        let isNumber = open == range.lowerBound && bytes[(open + 1)..<close].allSatisfy { $0 &- 48 < 10 }
        return isNumber ? nil : close + 1
    }

    /// `[3]`, `[Book.xlsx]` in front of a sheet, or the columns of a table.
    private mutating func bracket() {
        let isColumn = index > 0 && !Self.isSeparator(bytes[index - 1])
        var depth = 0
        var end = index
        while end < bytes.count {
            if bytes[end] == UInt8(ascii: "[") { depth += 1 }
            if bytes[end] == UInt8(ascii: "]") {
                depth -= 1
                if depth == 0 { break }
            }
            end += 1
        }
        let close = min(end, bytes.count)
        plain.append(bytes[index])
        let inside = (index + 1)..<max(close, index + 1)
        if isColumn && !Self.isAddress(bytes[inside], isTitle: false) || bytes[inside].allSatisfy({ $0 &- 48 < 10 }) {
            plain += bytes[inside]
        } else {
            hide(inside)
        }
        if close < bytes.count { plain.append(bytes[close]) }
        index = min(close + 1, bytes.count)
    }

    private mutating func word() {
        let start = index
        while index < bytes.count, !Self.isSeparator(bytes[index]), !"\"'[".utf8.contains(bytes[index]) { index += 1 }
        if Self.isAddress(bytes[start..<index], isTitle: false) {
            hide(start..<index)
        } else {
            plain += bytes[start..<index]
        }
    }

    /// Not `/`, `:`, `|` and `\`, which addresses are made of.
    private static func isSeparator(_ byte: UInt8) -> Bool {
        byte <= 32 || "(){},;+*^&=<>!".utf8.contains(byte)
    }

    private static let marks: [[UInt8]] =
        [
            "://", "mailto:", "www.", ".xl", ".ods", ".csv", ".txt", ".mdb", ".accdb", ".htm", ".xml", ".dbf", ".doc",
            ".ppt", ".pdf", ".odc",
        ]
        .map { Array($0.utf8) }

    private static func isAddress(_ text: ArraySlice<UInt8>, isTitle: Bool) -> Bool {
        let hasSlash = text.contains(UInt8(ascii: "/"))
        // no title of a sheet has a slash
        if text.contains(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "|") }) || isTitle && hasSlash {
            return true
        }
        guard hasSlash || text.contains(UInt8(ascii: ".")) || text.contains(UInt8(ascii: ":")) else { return false }
        let lower = text.map { $0 &- 65 < 26 ? $0 | 0x20 : $0 }
        return hasSlash && lower.contains(UInt8(ascii: ".")) || marks.contains { holds(lower, $0) }
    }

    /// A plain loop: `contains(_:)` of the standard library builds a table for every search, and a book may have
    /// tens of thousands of names, each word of which is searched for every mark.
    private static func holds(_ text: [UInt8], _ mark: [UInt8]) -> Bool {
        guard let first = mark.first, text.count >= mark.count else { return false }
        for start in 0...(text.count - mark.count) where text[start] == first {
            var length = 1
            while length < mark.count, text[start + length] == mark[length] { length += 1 }
            if length == mark.count { return true }
        }
        return false
    }
}
