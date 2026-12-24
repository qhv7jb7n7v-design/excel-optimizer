// The defined names of a workbook in little memory (design 4.2, 4.1): the keys of all texts in one string of bytes,
// their offsets and a hash table; per name its text, scope, flags and kind. Bodies are not kept: the reader hands each
// definition on while the part is read.

import Foundation
import XLCore
import XLPackage

struct NameTable: Sendable {
    /// One `definedName` as written; `body` lives only as long as the call.
    struct Definition: Sendable {
        /// The position among `definedName`, the index of the name in the table.
        let index: Int
        let name: String
        let localSheetId: String?
        /// The attribute `xlm`: a value nobody can read counts as set.
        let isXLM: Bool
        let body: String
    }

    struct Flags: OptionSet, Sendable {
        let rawValue: UInt8
        static let hidden = Flags(rawValue: 1)
        /// Another name of the same scope differs at most by case: which one a formula means is not guessed.
        static let duplicate = Flags(rawValue: 2)
        /// A search by words would never find it.
        static let notOneWord = Flags(rawValue: 4)
    }

    static let workbookScope: Int32 = -1
    static let unreadableScope: Int32 = -2

    /// The keys of the texts, one after another: text `t` is `keys[offsets[t]..<offsets[t + 1]]`.
    private var keys: [UInt8] = []
    private var offsets: [UInt32] = [0]
    /// Open addressing: the number of a text plus one, 0 is free. The size is a power of two.
    private var slots: [UInt32] = [UInt32](repeating: 0, count: 8)

    /// By the first byte of a key, the lengths of the texts that start with it, all from 63 on as one: it turns down
    /// most words of a formula without a hash.
    private var lengths = [UInt64](repeating: 0, count: 256)

    /// Per name. Names of one text, on whatever sheet, share its number.
    private(set) var textOf: [UInt32] = []
    private(set) var scopes: [Int32] = []
    private(set) var flags: [Flags] = []
    private(set) var kinds: [NameBody.Kind] = []

    var count: Int { textOf.count }
    var textCount: Int { offsets.count - 1 }

    /// The bytes of the arrays, without their unused capacity.
    var byteCount: Int {
        keys.count + 4 * offsets.count + 4 * slots.count + 4 * textOf.count + 4 * scopes.count + flags.count
            + kinds.count + 8 * lengths.count
    }

    func key(ofText text: Int) -> ArraySlice<UInt8> {
        keys[Int(offsets[text])..<Int(offsets[text + 1])]
    }

    func listing(of name: Int) -> NameGroup {
        NameBody.listing(kinds[name], isHidden: flags[name].contains(.hidden))
    }

    /// The number of the text a word may mean. `scratch` is a buffer for its key, to be reused between calls.
    func text(ofWord word: UnsafeBufferPointer<UInt8>, scratch: inout [UInt8]) -> Int? {
        guard let first = word.first else { return nil }
        // the key of an ASCII word is as long as the word
        if first < 0x80, !mayHold(first &- 65 < 26 ? first | 0x20 : first, word.count),
            word.allSatisfy({ $0 < 0x80 })
        {
            return nil
        }
        scratch.removeAll(keepingCapacity: true)
        NameKey.append(word, to: &scratch)
        guard let first = scratch.first, mayHold(first, scratch.count) else { return nil }
        return scratch.withUnsafeBytes { find($0).text }
    }

    private func mayHold(_ first: UInt8, _ count: Int) -> Bool {
        lengths[Int(first)] >> UInt64(min(count, 63)) & 1 != 0
    }

    func text(of name: String) -> Int? {
        NameKey.of(name).withUnsafeBytes { find($0).text }
    }

    func text(ofKey key: UnsafeRawBufferPointer) -> Int? { find(key).text }

    // MARK: the hash table

    /// The text with this key, or the free slot where it belongs. Seeded per process: no file chooses its collisions.
    private func find(_ key: UnsafeRawBufferPointer) -> (text: Int?, slot: Int) {
        var hasher = Hasher()
        hasher.combine(bytes: key)
        var slot = hasher.finalize() & (slots.count - 1)
        while slots[slot] != 0 {
            let text = Int(slots[slot] - 1)
            let start = Int(offsets[text])
            let isSame =
                Int(offsets[text + 1]) - start == key.count
                && keys.withUnsafeBytes {
                    UnsafeRawBufferPointer(rebasing: $0[start..<start + key.count]).elementsEqual(key)
                }
            if isSame { return (text, slot) }
            slot = (slot + 1) & (slots.count - 1)
        }
        return (nil, slot)
    }

    private mutating func intern(_ key: [UInt8]) -> Int {
        let found = key.withUnsafeBytes { find($0) }
        if let text = found.text { return text }
        let text = textCount
        keys.append(contentsOf: key)
        if let first = key.first { lengths[Int(first)] |= 1 << UInt64(min(key.count, 63)) }
        offsets.append(UInt32(keys.count))
        slots[found.slot] = UInt32(text + 1)
        if 2 * textCount > slots.count { rehash() }
        return text
    }

    private mutating func rehash() {
        let count = 2 * slots.count
        slots = []
        slots = [UInt32](repeating: 0, count: count)
        for text in 0..<textCount {
            let slot = keys.withUnsafeBytes {
                find(UnsafeRawBufferPointer(rebasing: $0[Int(offsets[text])..<Int(offsets[text + 1])])).slot
            }
            slots[slot] = UInt32(text + 1)
        }
    }

    // MARK: building

    /// What is needed only while names are added: who is defined twice.
    struct Builder {
        private struct Definition: Hashable {
            let scope: Int32
            let text: UInt32
            /// 0: the name in lower case is its key; else the number of its spelling.
            let variant: UInt32
        }

        private(set) var table = NameTable()
        private var first: [Definition: UInt32] = [:]
        private var variants: [[UInt8]: UInt32] = [:]

        /// - Parameters:
        ///   - localSheetId: the attribute as written; nil: a name of the workbook.
        ///   - isMacro: `function`, `vbProcedure` or `xlm` is set, or there is a key or a group of a macro.
        mutating func add(_ name: String, localSheetId: String?, isHidden: Bool, isMacro: Bool, body: String) {
            let key = NameKey.of(name)
            let text = table.intern(key)
            var scope = NameTable.workbookScope
            if let localSheetId {
                scope = XMLValues.uint32(localSheetId).flatMap { Int32(exactly: $0) } ?? NameTable.unreadableScope
            }
            var flags: Flags = isHidden ? .hidden : []
            if !NameBody.isOneWord(name) { flags.insert(.notOneWord) }

            if scope != NameTable.unreadableScope {
                // two names are one for Excel by their lower case, not by the wider key
                let lower = Array(name.lowercased().utf8)
                var variant: UInt32 = 0
                if lower != key {
                    variant = variants[lower] ?? UInt32(variants.count + 1)
                    variants[lower] = variant
                }
                let definition = Definition(scope: scope, text: UInt32(text), variant: variant)
                if let other = first[definition] {
                    table.flags[Int(other)].insert(.duplicate)
                    flags.insert(.duplicate)
                } else {
                    first[definition] = UInt32(table.count)
                }
            }

            table.textOf.append(UInt32(text))
            table.scopes.append(scope)
            table.flags.append(flags)
            table.kinds.append(NameBody.kind(of: body, isMacro: isMacro))
        }

        /// The table without the room its arrays grew into.
        func finished() -> NameTable {
            var table = table
            table.keys = Self.exact(table.keys)
            table.offsets = Self.exact(table.offsets)
            table.textOf = Self.exact(table.textOf)
            table.scopes = Self.exact(table.scopes)
            table.flags = Self.exact(table.flags)
            table.kinds = Self.exact(table.kinds)
            return table
        }

        private static func exact<Element>(_ array: [Element]) -> [Element] {
            Array(unsafeUninitializedCapacity: array.count) { buffer, count in
                count = buffer.initialize(from: array).index
            }
        }
    }

    /// Reads the names of the main part; `each` sees every definition in the order of the part, `link` the `r:id` of
    /// every `externalReference`, `root` the namespaces the root declares.
    ///
    /// - Throws: `PartReadError`, also when the names are past `KeptLimits.definedNames`.
    static func read(
        _ source: some ByteSource, limits: ReadLimits, link: @escaping (String?) -> Void = { _ in },
        root: @escaping ([String]) -> Void = { _ in }, each: @escaping (Definition) -> Void = { _ in }
    ) throws -> NameTable {
        let handler = DefinedNamesHandler(each: each, link: link, root: root)
        _ = try readXML(source, vocabulary: DefinedNamesHandler.vocabulary, limits: limits, handler: handler)
        if handler.isOverLimit { throw PartReadError.limitExceeded(.items) }
        return handler.builder.finished()
    }
}

private final class DefinedNamesHandler: XMLEventHandler {
    private static let definedName = XMLName(.spreadsheetML, "definedName")
    private static let externalReference = XMLName(.spreadsheetML, "externalReference")
    private static let relationshipID = XMLName(.officeRelationships, "id")
    private static let name = XMLName(nil, "name")
    private static let localSheetId = XMLName(nil, "localSheetId")
    private static let hidden = XMLName(nil, "hidden")
    private static let function = XMLName(nil, "function")
    private static let vbProcedure = XMLName(nil, "vbProcedure")
    private static let xlm = XMLName(nil, "xlm")
    /// Only a macro has them, whatever their value (ECMA-376 Part 1, §18.2.5).
    private static let macroMarks = ["shortcutKey", "functionGroupId"].map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary(
        [
            definedName, externalReference, relationshipID, name, localSheetId, hidden, function, vbProcedure, xlm,
        ] + macroMarks)

    private struct Open {
        let name: String
        let localSheetId: String?
        let isHidden: Bool
        let isMacro: Bool
        let isXLM: Bool
    }

    private(set) var builder = NameTable.Builder()
    private(set) var isOverLimit = false
    private var open: Open?
    private var held = Kept()
    private let each: (NameTable.Definition) -> Void
    private let link: (String?) -> Void
    private let root: ([String]) -> Void

    init(
        each: @escaping (NameTable.Definition) -> Void, link: @escaping (String?) -> Void,
        root: @escaping ([String]) -> Void
    ) {
        self.each = each
        self.root = root
        self.link = link
    }

    private func attribute(_ name: XMLName, of element: borrowing XMLStartElement) -> String? {
        Self.vocabulary.id(of: name).flatMap { element.attribute($0) }
    }

    private func flag(_ name: XMLName, of element: borrowing XMLStartElement, unreadable: Bool) -> Bool {
        attribute(name, of: element).map { XMLValues.boolean($0) ?? unreadable } ?? false
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 0 { root(element.rootNamespaces) }
        guard let found = element.name else { return .proceed }
        if found == Self.vocabulary.id(of: Self.externalReference) { link(attribute(Self.relationshipID, of: element)) }
        guard found == Self.vocabulary.id(of: Self.definedName) else { return .proceed }
        // a value nobody can read keeps the name: it counts as a macro, not as hidden
        let isXLM = flag(Self.xlm, of: element, unreadable: true)
        open = Open(
            name: attribute(Self.name, of: element) ?? "", localSheetId: attribute(Self.localSheetId, of: element),
            isHidden: flag(Self.hidden, of: element, unreadable: false),
            isMacro: isXLM || flag(Self.function, of: element, unreadable: true)
                || flag(Self.vbProcedure, of: element, unreadable: true)
                || Self.macroMarks.contains { attribute($0, of: element) != nil },
            isXLM: isXLM)
        return .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let definition = open else { return .proceed }
        open = nil
        held.add(definition.name)
        held.add(value)
        guard !held.exceeds(KeptLimits.definedNames) else {
            isOverLimit = true
            return .stop
        }
        let index = builder.table.count
        builder.add(
            definition.name, localSheetId: definition.localSheetId, isHidden: definition.isHidden,
            isMacro: definition.isMacro, body: value)
        each(
            NameTable.Definition(
                index: index, name: definition.name, localSheetId: definition.localSheetId, isXLM: definition.isXLM,
                body: value))
        return .proceed
    }
}
