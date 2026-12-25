public struct XMLName: Hashable, Sendable {
    public let namespace: XMLNamespace?  // nil = no namespace (plain attributes)
    public let localName: String

    public init(_ namespace: XMLNamespace?, _ localName: String) {
        self.namespace = namespace
        self.localName = localName
    }
}

public struct XMLNameID: Hashable, Sendable {
    public let rawValue: Int32
}

/// Names a handler cares about; interned once per parse with `xmlDictLookup` (ADR-0003, rule 8).
/// Names in an `.other` namespace never match.
public struct XMLVocabulary: Sendable {
    let names: [XMLName]
    private let ids: [XMLName: XMLNameID]

    public init(_ names: [XMLName]) {
        self.names = names
        var ids: [XMLName: XMLNameID] = [:]
        for (index, name) in names.enumerated() where ids[name] == nil {
            ids[name] = XMLNameID(rawValue: Int32(index))
        }
        self.ids = ids
    }

    public func id(of name: XMLName) -> XMLNameID? {
        ids[name]
    }
}

public enum XMLDirective: Sendable { case proceed, collectText, skipChildren, stop }

/// The text between tags, for a handler that must not miss a word wherever it stands. Off unless asked for.
public protocol XMLTextRunHandler: AnyObject {
    /// Whether the handler wants `textRun` now. Asked while a text is read, so the answer may change at any tag.
    var wantsTextRuns: Bool { get }
    /// The whole text between two neighbouring tags, before the event of the second one; never empty. References are
    /// replaced; a CDATA section, a comment or a processing instruction does not split it. `depth` is the element it
    /// stands in. Independent of `.collectText`, with the same limit; of the directives only `.stop` counts.
    func textRun(_ value: String, depth: Int) -> XMLDirective

    /// Whether `textPiece` is called at all. Asked once, before the parse.
    var takesTextPieces: Bool { get }
    /// Every piece of text as the parser has it, for a handler that counts or checks the bytes of long or very many
    /// texts without a string for each. A text may come in several pieces, and a character may be cut in two between
    /// them. The bytes are valid only inside the call. No limit but those of the part.
    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>)
}

extension XMLTextRunHandler {
    public var takesTextPieces: Bool { false }
    public func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {}
    public var wantsTextRuns: Bool { false }
    public func textRun(_ value: String, depth: Int) -> XMLDirective { .proceed }
}

public protocol XMLEventHandler: XMLTextRunHandler {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective
    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective
    /// The whole text content of an element started with `.collectText`, delivered at its end;
    /// at most `maxTextAccumulationBytes` long. A nested `.collectText` inside it has no effect.
    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective
}

extension XMLEventHandler {
    public func end(_ name: XMLNameID?, depth: Int) -> XMLDirective { .proceed }
    public func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective { .proceed }
}

public struct XMLParseSummary: Sendable, Equatable {
    public let rootName: XMLName?
    public let rootConformance: Conformance?  // the part's variant (F-01, Strict requirement 3)
    public let stoppedEarly: Bool  // a handler returned .stop
    public let cancelled: Bool  // Task.isCancelled between chunks; the caller calls checkCancellation()
    public let bytesConsumed: Int64  // pulled from the source
}

/// A number read straight from the bytes of an attribute. `invalid` is never taken for `absent`: a caller that
/// cannot read a value refuses the part instead of guessing.
package enum XMLAttributeValueOf<Value: Sendable & Equatable>: Sendable, Equatable {
    case absent, invalid
    case value(Value)

    package var value: Value? {
        if case .value(let value) = self { value } else { nil }
    }
}

/// The address of one cell, both numbers from 1, within the limits of a worksheet (1 048 576 rows, 16 384 columns).
package struct XMLCellAddress: Sendable, Hashable {
    package static let maxRow = 1_048_576
    package static let maxColumn = 16_384

    package let row: Int
    package let column: Int

    package init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    /// `A1` form: one to three letters of either case, then the row without leading zeros; `$` may stand before
    /// each part, as the reference prototype of RANGE-001 reads it. nil: anything else, or off the sheet.
    package init?(_ bytes: UnsafeBufferPointer<UInt8>) {
        var index = 0
        let dollar = UInt8(ascii: "$")
        if index < bytes.count, bytes[index] == dollar { index += 1 }
        var column = 0
        while index < bytes.count {
            let letter = bytes[index] & 0xDF  // upper case
            guard letter >= UInt8(ascii: "A"), letter <= UInt8(ascii: "Z") else { break }
            column = column * 26 + Int(letter - UInt8(ascii: "A")) + 1
            guard column <= Self.maxColumn else { return nil }
            index += 1
        }
        guard column > 0 else { return nil }
        if index < bytes.count, bytes[index] == dollar { index += 1 }
        guard index < bytes.count, bytes[index] != UInt8(ascii: "0") else { return nil }
        var row = 0
        while index < bytes.count {
            let digit = bytes[index] &- UInt8(ascii: "0")
            guard digit <= 9 else { return nil }
            row = row * 10 + Int(digit)
            guard row <= Self.maxRow else { return nil }
            index += 1
        }
        self.init(row: row, column: column)
    }
}

enum XMLNumber {
    /// `xsd:unsignedInt` and the like as Office writes them: decimal digits only, spaces around allowed
    /// (white space collapses, XML Schema Part 2, §4.3.6). A sign, a fraction or a number past `Int` give nil.
    static func integer(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var first = 0
        var last = bytes.count
        while first < last, bytes[first] == 0x20 { first += 1 }
        while last > first, bytes[last - 1] == 0x20 { last -= 1 }
        guard first < last else { return nil }
        var value = 0
        while first < last {
            let digit = bytes[first] &- UInt8(ascii: "0")
            guard digit <= 9 else { return nil }
            let (product, tooLarge) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflow) = product.addingReportingOverflow(Int(digit))
            guard !tooLarge, !overflow else { return nil }
            value = sum
            first += 1
        }
        return value
    }
}
