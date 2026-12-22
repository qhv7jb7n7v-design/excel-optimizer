import Crypto
import XLPackage

/// What an empty place of a sheet shows (RANGE-001 §2.3), read from `styles.xml` by code of its own: the module
/// has another reader, and one mistake must not hide the other. Everything unclear makes two styles different.
struct L2Styles: Sendable, Equatable {
    /// A visible key. 0 and up: a known key, equal numbers mean equal looks within one `L2Styles`. Below 0: a style
    /// that cannot be resolved; it equals only itself.
    typealias Look = Int

    /// By `cellXfs` index.
    private let looks: [Look]
    /// By look: 16 bytes of the key's digest, so that two books can be compared.
    private let digests: [[UInt8]]
    /// By `dxfId`.
    private let differential: [[UInt8]]

    /// 16 bytes for the content of `dxfs/dxf[index]`; nil: there is no such format.
    func differentialFormat(_ index: Int) -> [UInt8]? {
        differential.indices.contains(index) ? differential[index] : nil
    }

    static func unknown(_ index: Int) -> Look { -1 - index }

    /// `index` of a cell, row or column; an absent attribute is 0.
    func look(_ index: Int) -> Look {
        looks.indices.contains(index) ? looks[index] : Self.unknown(index)
    }

    /// Bytes that stand for the look in the normal form.
    func append(_ look: Look, to bytes: inout [UInt8]) {
        if digests.indices.contains(look) {
            bytes.append(1)
            bytes.append(contentsOf: digests[look])
        } else {
            bytes.append(0)
            withUnsafeBytes(of: Int64(look).littleEndian) { bytes.append(contentsOf: $0) }
        }
    }

    /// A book without `styles.xml`: index 0 is the default and shows nothing.
    static let none = L2Styles(L2StylesHandler.Tables(fills: [], borders: [], formats: [.init()]))

    /// - Parameter part: nil if the workbook has no styles part.
    static func read(_ source: (any ByteSource)?, limits: ReadLimits) throws(PartReadError) -> L2Styles {
        guard let source else { return none }
        let handler = L2StylesHandler()
        let summary: XMLParseSummary
        do throws(SpliceError) {
            summary = try XMLTagWalk.run(
                handler, over: source, vocabulary: L2StylesHandler.vocabulary, tracked: L2StylesHandler.tracked,
                limits: limits)
        } catch {
            if case .read(let reason) = error { throw reason }
            throw .xml(line: 0, column: 0, offset: 0)
        }
        guard !summary.stoppedEarly, handler.sawRoot else { throw .xml(line: 0, column: 0, offset: 0) }
        return L2Styles(handler.tables)
    }

    /// The styles part of the main part. Two of them, or a relationship to nothing, cannot be decided.
    static func part(graph: PackageGraph, mainPart: PartName) throws(PartReadError) -> PartName? {
        let found = graph.relationships(from: mainPart).filter { $0.kind.rawValue == "styles" }
        guard let first = found.first else { return nil }
        guard found.count == 1, case .part(let part) = first.target else { throw .missing }
        return part
    }

    private struct Key: Hashable {
        let fill: Int
        let border: Int
        let spread: UInt8
        let rotation: Int
        let isLocked: Bool
        let isHidden: Bool
        let hasButton: Bool
    }

    fileprivate init(_ tables: L2StylesHandler.Tables) {
        // number 0 is "nothing to see"; equal descriptions get equal numbers
        func numbers(_ items: [[UInt8]?]) -> (byIndex: [Int], texts: [[UInt8]]) {
            var known: [[UInt8]: Int] = [:]
            var texts: [[UInt8]] = [[]]
            let byIndex = items.map { item -> Int in
                guard let item else { return 0 }
                if let number = known[item] { return number }
                known[item] = texts.count
                texts.append(item)
                return texts.count - 1
            }
            return (byIndex, texts)
        }
        let fills = numbers(tables.fills)
        let borders = numbers(tables.borders)
        func number(_ index: Int, in list: [Int]) -> Int? {
            if list.isEmpty, index == 0 { return 0 }
            return list.indices.contains(index) ? list[index] : nil
        }
        var classes: [Key: Look] = [:]
        var digests: [[UInt8]] = []
        var looks: [Look] = []
        for (index, format) in tables.formats.enumerated() {
            guard format.isKnown, let fillID = format.fill, let borderID = format.border, let spread = format.spread,
                let rotation = format.rotation,
                let isLocked = format.isLocked, let isHidden = format.isHidden, let hasButton = format.hasButton,
                let fill = number(fillID, in: fills.byIndex), let border = number(borderID, in: borders.byIndex)
            else {
                looks.append(Self.unknown(index))
                continue
            }
            // rotation slants the sides and the fill of a cell; without either there is nothing to slant
            let key = Key(
                fill: fill, border: border, spread: spread, rotation: fill == 0 && border == 0 ? 0 : rotation,
                isLocked: isLocked, isHidden: isHidden, hasButton: hasButton)
            if let known = classes[key] {
                looks.append(known)
                continue
            }
            var hasher = SHA256()
            let lengths = [fills.texts[fill].count, borders.texts[border].count]
            for length in lengths {
                withUnsafeBytes(of: Int64(length).littleEndian) { hasher.update(bufferPointer: $0) }
            }
            hasher.update(data: fills.texts[fill])
            hasher.update(data: borders.texts[border])
            hasher.update(data: [spread, isLocked ? 1 : 0, isHidden ? 1 : 0, hasButton ? 1 : 0] as [UInt8])
            withUnsafeBytes(of: Int64(key.rotation).littleEndian) { hasher.update(bufferPointer: $0) }
            classes[key] = digests.count
            looks.append(digests.count)
            digests.append(Array(hasher.finalize().prefix(16)))
        }
        differential = tables.differential
        self.looks = looks
        self.digests = digests
    }
}

private final class L2StylesHandler: XMLTagHandler {
    struct Tables {
        /// The canonical text of a fill or border that is seen; nil for one that is not.
        var fills: [[UInt8]?] = []
        var borders: [[UInt8]?] = []
        var formats: [Format] = []
        var differential: [[UInt8]] = []
    }

    /// nil: a value that means nothing here, so the whole format is unknown.
    struct Format {
        var fill: Int? = 0
        var border: Int? = 0
        /// 1 and 2 for the two alignments that take the text of a cell on over empty cells to its right, if these
        /// are aligned alike (ECMA-376 Part 1, §18.18.40): an empty cell of another alignment ends it.
        var spread: UInt8? = 0
        var rotation: Int? = 0
        var isLocked: Bool? = true
        var isHidden: Bool? = false
        /// The rendering of the cell includes the button of a pivot table (ECMA-376 Part 1, §18.8.45).
        var hasButton: Bool? = false
        /// Nothing in it but what the standard names for an `xf`.
        var isKnown = true
    }

    /// The attributes of an element of the standard and the elements that may stand in it (ECMA-376 Part 1, §18.8).
    /// Anything else, `extLst` first of all, may show what nobody here can tell.
    private struct Rule {
        let attributes: Set<String>
        var children: Set<String> = []
    }

    private static let lineRule = Rule(attributes: ["style"], children: ["color"])
    private static let colorRule = Rule(attributes: ["auto", "indexed", "rgb", "theme", "tint"])
    private static let rules: [String: Rule] = [
        "xf": Rule(
            attributes: [
                "numFmtId", "fontId", "fillId", "borderId", "xfId", "quotePrefix", "pivotButton", "applyNumberFormat",
                "applyFont", "applyFill", "applyBorder", "applyAlignment", "applyProtection",
            ], children: ["alignment", "protection"]),
        "alignment": Rule(attributes: [
            "horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent", "justifyLastLine",
            "shrinkToFit", "readingOrder",
        ]),
        "protection": Rule(attributes: ["locked", "hidden"]),
        "fill": Rule(attributes: [], children: ["patternFill", "gradientFill"]),
        "patternFill": Rule(attributes: ["patternType"], children: ["fgColor", "bgColor"]),
        "gradientFill": Rule(
            attributes: ["type", "degree", "left", "right", "top", "bottom"], children: ["stop"]),
        "stop": Rule(attributes: ["position"], children: ["color"]),
        "border": Rule(
            attributes: ["diagonalUp", "diagonalDown", "outline"],
            children: ["left", "right", "top", "bottom", "diagonal", "vertical", "horizontal", "start", "end"]),
        "left": lineRule, "right": lineRule, "top": lineRule, "bottom": lineRule, "diagonal": lineRule,
        "vertical": lineRule, "horizontal": lineRule, "start": lineRule, "end": lineRule,
        "fgColor": colorRule, "bgColor": colorRule, "color": colorRule,
    ]

    private enum Section { case fills, borders, formats, differential }

    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let elements = [
        "styleSheet", "fills", "fill", "borders", "border", "cellXfs", "xf", "dxfs", "dxf", "alignment", "protection",
        "patternFill",
        "extLst",
    ].map(main)
    private static let attributes = [
        "fillId", "borderId", "pivotButton", "horizontal", "textRotation", "locked", "hidden", "patternType", "style",
    ].map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary(elements + attributes)
    static let tracked = elements

    private static func id(_ name: String) -> XMLNameID? { vocabulary.id(of: main(name)) }
    private static func attributeID(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(nil, name)) }
    private let root = id("styleSheet")
    private let fills = id("fills")
    private let fill = id("fill")
    private let borders = id("borders")
    private let border = id("border")
    private let formats = id("cellXfs")
    private let format = id("xf")
    private let differentials = id("dxfs")
    private let differential = id("dxf")
    private let alignment = id("alignment")
    private let protection = id("protection")
    private let patternFill = id("patternFill")
    private let extensions = id("extLst")
    private let fillID = attributeID("fillId")
    private let borderID = attributeID("borderId")
    private let pivotButton = attributeID("pivotButton")
    private let horizontal = attributeID("horizontal")
    private let textRotation = attributeID("textRotation")
    private let locked = attributeID("locked")
    private let hidden = attributeID("hidden")
    private let patternType = attributeID("patternType")
    private let lineStyle = attributeID("style")

    /// A style of Excel takes far less than a kilobyte.
    private static let itemLimit = 1_000_000
    private static let textLimit = 64 << 20

    private(set) var tables = Tables()
    private(set) var sawRoot = false
    private var section: Section?
    private var seen: Set<Int32> = []
    private var text: [UInt8] = []
    private var textBytes = 0
    private var isVisible = false
    /// A `patternFill` without a type shows only if it has colours: decided by its first child.
    private var untypedPattern = false
    private var current = Format()
    /// Local names of the open elements from depth 2 on; nil: not of the main namespace.
    private var path: [String?] = []
    /// The open fill or border holds something the rules do not name.
    private var isForeign = false
    /// The open fill is `gray125` and nothing else, no colours either.
    private var isPlainGray = false
    private var childrenOfFill = 0
    private var tagAttributes: [L2Attribute] = []

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch element.depth {
        case 0:
            sawRoot = element.name != nil && element.name == root
            return sawRoot ? .proceed : .stop
        case 1:
            section = nil
            guard let name = element.name else { return .skipChildren }
            switch name {
            case fills: section = .fills
            case borders: section = .borders
            case formats: section = .formats
            case differentials: section = .differential
            default: return .skipChildren
            }
            // a second list would shift every index
            return seen.insert(name.rawValue).inserted ? .proceed : .stop
        default: break
        }
        guard let section else { return .skipChildren }
        if section != .differential {
            guard let isNamed = follow(element, tag, window) else { return .stop }
            if element.depth == 2 { isForeign = false }
            if !isNamed { isForeign = true }
        }
        if element.depth == 2 { return startItem(element, section, tag, window) }
        switch section {
        case .formats:
            // an extension may be as large as it likes: that it is there is enough
            if isForeign { return .skipChildren }
            if element.depth == 3 { readFormatChild(element) }
            return .proceed
        case .differential: return .skipChildren
        case .fills:
            isPlainGray = false
            if element.depth == 3 {
                childrenOfFill += 1
                if childrenOfFill == 1, element.name != nil, element.name == patternFill, let patternType {
                    isPlainGray = element.attribute(patternType) == "gray125"
                }
                untypedPattern = false
                if element.name != nil, element.name == patternFill, let patternType {
                    if let type = element.attribute(patternType) {
                        if type != "none" { isVisible = true }
                    } else {
                        untypedPattern = true
                    }
                } else {
                    isVisible = true  // a gradient, or something nobody knows
                }
            } else if untypedPattern {
                isVisible = true
            }
        case .borders:
            if element.depth == 3, element.name == nil || element.name != extensions, let lineStyle,
                let style = element.attribute(lineStyle), style != "none"
            {
                isVisible = true
            }
        }
        return describe(element, tag, window) ? .proceed : .stop
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard let section, element.depth >= 2 else { return .proceed }
        if section == .differential {
            // everything a rule may show, whatever it is
            guard element.depth == 2 else { return .proceed }
            text.removeAll(keepingCapacity: true)
            let isReadable = window.withBytes(element.range) { L2Canonical.append($0, to: &text) }
            window.release()
            tables.differential.append(Array(SHA256.hash(data: text).prefix(16)))
            return isReadable == true && tables.differential.count <= Self.itemLimit ? .proceed : .stop
        }
        if section != .formats { text.append(UInt8(ascii: ">")) }
        guard element.depth == 2 else { return .proceed }
        // [MS-OI29500], Part 1 Section 18.8.21, b: Excel takes fills 0 (nothing) and 1 (`gray125`) for its own whatever
        // the file says. With other contents the file and Excel differ, so such a fill is no fill but itself.
        let isReplaced =
            section == .fills
            && (tables.fills.isEmpty ? isVisible : tables.fills.count == 1 && !isPlainGray)
        if isReplaced || (isForeign && section != .formats) {
            // equal to itself only
            isVisible = true
            text += Array("#\(section == .fills ? tables.fills.count : tables.borders.count)".utf8)
        }
        switch section {
        case .fills: tables.fills.append(isVisible ? text : nil)
        case .borders: tables.borders.append(isVisible ? text : nil)
        case .formats:
            current.isKnown = !isForeign
            tables.formats.append(current)
        case .differential: break
        }
        textBytes += isVisible ? text.count : 0
        let count = max(tables.fills.count, tables.borders.count, tables.formats.count)
        return count <= Self.itemLimit && textBytes <= Self.textLimit ? .proceed : .stop
    }

    private func startItem(
        _ element: borrowing XMLStartElement, _ section: Section, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> XMLDirective {
        let expected =
            switch section {
            case .fills: fill
            case .borders: border
            case .formats: format
            case .differential: differential
            }
        // any other child would leave the numbers of the ones after it to a guess
        guard element.name != nil, element.name == expected else { return .stop }
        if section == .formats {
            current = Format()
            if let fillID, let borderID, let pivotButton {
                current.hasButton = Self.boolean(element.attribute(pivotButton), default: false)
                current.fill = Self.index(element.integer(fillID))
                current.border = Self.index(element.integer(borderID))
            }
            return .proceed
        }
        if section == .differential {
            window.hold(from: tag.start)
            return .skipChildren
        }
        text.removeAll(keepingCapacity: true)
        isVisible = false
        untypedPattern = false
        isPlainGray = false
        childrenOfFill = 0
        return describe(element, tag, window) ? .proceed : .stop
    }

    /// Whether the rules name the element at its place, and all its attributes; nil: its tag cannot be read.
    private func follow(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool? {
        path.removeLast(max(path.count - (element.depth - 2), 0))
        let isMain = element.namespace == .spreadsheetML
        let read = window.withBytes(tag.range) { bytes -> (name: String, attributes: [String])? in
            guard L2Tag.scan(bytes, into: &tagAttributes) else { return nil }
            func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
            return (text(L2Tag.local(L2Tag.name(bytes), in: bytes)), tagAttributes.map { text($0.name) })
        }
        guard let (name, attributes) = read ?? nil else { return nil }
        let parent = path.last
        path.append(isMain ? name : nil)
        guard isMain, let rule = Self.rules[name] else { return false }
        if let parent {
            guard let parent, Self.rules[parent]?.children.contains(name) == true else { return false }
        }
        return attributes.allSatisfy { rule.attributes.contains($0) || $0 == "xmlns" || $0.hasPrefix("xmlns:") }
    }

    private static func index(_ value: XMLAttributeValueOf<Int>) -> Int? {
        switch value {
        case .absent: 0
        case .invalid: nil
        case .value(let index): index
        }
    }

    private static func boolean(_ value: String?, default standard: Bool) -> Bool? {
        switch value {
        case nil: standard
        case "1", "true": true
        case "0", "false": false
        default: nil
        }
    }

    private func readFormatChild(_ element: borrowing XMLStartElement) {
        guard let name = element.name else { return }
        if name == alignment, let horizontal, let textRotation {
            current.spread =
                switch element.attribute(horizontal) {
                case "centerContinuous": 1
                case "fill": 2
                case nil, "general", "left", "center", "right", "justify", "distributed": 0
                default: nil
                }
            current.rotation = Self.index(element.integer(textRotation))
        } else if name == protection, let locked, let hidden {
            current.isLocked = Self.boolean(element.attribute(locked), default: true)
            current.isHidden = Self.boolean(element.attribute(hidden), default: false)
        }
    }

    /// Name and attributes in the order of their names: quotes, white space and the order in the file say nothing.
    private func describe(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        let isMain = element.namespace == .spreadsheetML
        return window.withBytes(tag.range) { bytes in
            guard L2Tag.scan(bytes, into: &tagAttributes) else { return false }
            let name = L2Tag.name(bytes)
            text.append(UInt8(ascii: "<"))
            if !isMain { text.append(UInt8(ascii: "?")) }
            text.append(contentsOf: bytes[isMain ? L2Tag.local(name, in: bytes) : name])
            tagAttributes.sort { bytes[$0.name].lexicographicallyPrecedes(bytes[$1.name]) }
            for attribute in tagAttributes {
                text.append(0x20)
                text.append(contentsOf: bytes[attribute.name])
                text.append(UInt8(ascii: "\""))
                text.append(contentsOf: bytes[attribute.value])
                text.append(UInt8(ascii: "\""))
            }
            text.append(UInt8(ascii: "/"))
            return true
        } ?? false
    }
}
