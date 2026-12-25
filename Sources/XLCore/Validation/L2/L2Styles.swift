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
    /// By `cellXfs` index.
    private let lines: [Line]
    /// By line: what makes the height of the font, 0 is "raises nothing".
    let fonts: [LineFont]
    /// By line: the number of its face, and what stands for the face.
    private let faces: [Int]
    private let faceDigests: [[UInt8]]

    /// The font of a style as the height of a row sees it: Excel measures rows by the fonts of their cells when it
    /// opens a book (RANGE-001 §2.3a). 0: the base font, or a smaller one of its face. Below 0: unknown.
    typealias Line = Int

    /// By `cellXfs` index: the size of a font of the base face, cut to that of the base font; nil: another font, or
    /// one that does not hold up a row.
    private let baseSizes: [UInt32?]
    /// The base font: the smaller one of the Normal style and `cellXfs[0]`, if they differ in nothing else.
    let baseSize: UInt32?
    /// They are the same.
    let baseIsCertain: Bool

    func baseSize(_ index: Int) -> UInt32? {
        baseSizes.indices.contains(index) ? baseSizes[index] : nil
    }

    struct LineFont: Hashable {
        /// 16 bytes for the name, bold and italic and the like; empty for 0.
        var face: [UInt8]
        /// In hundredths of a point, rounded up like the sizes of `SheetBasis.fonts`.
        var size: UInt32
        /// Not empty: turned, wrapped or stretched text, or something unknown in the format. Such a cell may leave the
        /// row lower than the font asks.
        var manner = ""
    }

    func line(_ index: Int) -> Line {
        lines.indices.contains(index) ? lines[index] : -1 - index
    }

    /// Equal for the sizes of one face; that of an unknown font is its own.
    func face(of line: Line) -> Int {
        faces.indices.contains(line) ? faces[line] : line
    }

    func size(of line: Line) -> UInt32 {
        fonts.indices.contains(line) ? fonts[line].size : 0
    }

    func holds(_ line: Line) -> Bool {
        fonts.indices.contains(line) ? fonts[line].manner.isEmpty : true
    }

    func manner(_ line: Line) -> [UInt8] {
        fonts.indices.contains(line) ? Array(fonts[line].manner.utf8) : []
    }

    /// Of a fixed length and equal for equal texts.
    fileprivate static func shortened(_ text: String) -> String {
        "other " + SHA256.hash(data: Array(text.utf8)).prefix(16).map { String($0, radix: 16) }.joined(separator: ".")
    }

    func digest(ofFace face: Int) -> [UInt8] {
        if faceDigests.indices.contains(face) { return faceDigests[face] }
        var bytes = [UInt8](repeating: 0xFF, count: 8)
        withUnsafeBytes(of: Int64(face).littleEndian) { bytes.append(contentsOf: $0) }
        return bytes
    }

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

    /// The styles part of the main part. Two of them, or a relationship to nothing, cannot be decided; two
    /// relationships to one part can.
    static func part(graph: PackageGraph, mainPart: PartName) throws(PartReadError) -> PartName? {
        let found = graph.relationships(from: mainPart).filter { $0.kind.rawValue == "styles" }
        guard let first = found.first else { return nil }
        guard case .part(let part) = first.target,
            found.allSatisfy({ $0.target.partName?.asciiLowercased == part.asciiLowercased })
        else { throw .missing }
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
        // Windows is said to measure an empty row by the Normal style (font 0 without such a style); Excel for Mac
        // was seen to take cellXfs[0]: a font raises nothing if it is no larger than both
        func font(_ index: Int?) -> LineFont? {
            guard let index, !tables.fontsAreUnknown else { return nil }
            if tables.fonts.isEmpty, index == 0 { return LineFont(face: [], size: 0) }
            return tables.fonts.indices.contains(index) ? tables.fonts[index] : nil
        }
        let normal = Set(tables.normalRecords)
        let ofNormal: LineFont? =
            switch normal.count {
            case 0: font(0)
            case 1:
                normal.first.flatMap { $0 }.flatMap {
                    tables.records.indices.contains($0) ? font(tables.records[$0]) : nil
                }
            default: nil
            }
        var base: LineFont?
        var isCertain = false
        if let ofNormal, let ofFirst = tables.formats.first.flatMap({ font($0.font) }), ofFirst.face == ofNormal.face {
            base = ofFirst.size < ofNormal.size ? ofFirst : ofNormal
            isCertain = ofFirst.size == ofNormal.size
        }
        baseSize = base?.size
        baseIsCertain = isCertain
        baseSizes = tables.formats.map { format in
            guard let base, let own = font(format.font), own.face == base.face, format.rotation == 0,
                format.alignments <= 1
            else { return nil }
            if own.size <= base.size { return own.size }
            return format.isKnown && format.stretch.isEmpty ? base.size : nil
        }
        var fonts = [LineFont(face: [], size: 0)]
        var known: [LineFont: Line] = [:]
        lines = tables.formats.enumerated().map { index, format in
            guard var font = font(format.font), let rotation = format.rotation, format.alignments <= 1 else {
                return -1 - index
            }
            if rotation != 0 {
                // a face apart: what the turned text of a font takes is no measure for another cell
                font.face = Array(SHA256.hash(data: font.face + Array("turned \(rotation)".utf8)).prefix(16))
                font.manner = "turned"
            } else if let base, font.face == base.face, font.size <= base.size {
                return 0
            } else {
                font.manner = format.isKnown ? format.stretch : "unknown \(index)"
            }
            if let line = known[font] { return line }
            known[font] = fonts.count
            fonts.append(font)
            return fonts.count - 1
        }
        self.fonts = fonts
        var faceNumbers: [[UInt8]: Int] = [:]
        var faceDigests: [[UInt8]] = []
        faces = fonts.map { font in
            if let number = faceNumbers[font.face] { return number }
            faceNumbers[font.face] = faceDigests.count
            faceDigests.append(font.face)
            return faceDigests.count - 1
        }
        self.faceDigests = faceDigests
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
        /// nil: something in the font is not known.
        var fonts: [L2Styles.LineFont?] = []
        /// `cellStyleXfs`: the number of the font.
        var records: [Int?] = []
        /// `xfId` of every built-in style 0.
        var normalRecords: [Int?] = []
        var fontsAreUnknown = false
    }

    /// nil: a value that means nothing here, so the whole format is unknown.
    struct Format {
        var fill: Int? = 0
        var border: Int? = 0
        var font: Int? = 0
        /// 1 and 2 for the two alignments that take the text of a cell on over empty cells to its right, if these
        /// are aligned alike (ECMA-376 Part 1, §18.18.40): an empty cell of another alignment ends it.
        var spread: UInt8? = 0
        var rotation: Int? = 0
        /// Wrapped, justified or distributed: Excel was not asked how high such a row is. Empty: nothing of this.
        var stretch = ""
        var alignments = 0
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

    private enum Section { case fills, borders, formats, differential, fonts, records, names }

    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let elements = [
        "styleSheet", "fills", "fill", "borders", "border", "cellXfs", "xf", "dxfs", "dxf", "alignment", "protection",
        "patternFill",
        "extLst", "fonts", "font", "cellStyleXfs", "cellStyles", "cellStyle",
    ].map(main)
    private static let attributes = [
        "fillId", "borderId", "pivotButton", "horizontal", "textRotation", "locked", "hidden", "patternType", "style",
        "fontId", "xfId", "builtinId", "wrapText", "vertical",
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
    private let wrapText = attributeID("wrapText")
    private let vertical = attributeID("vertical")
    private let locked = attributeID("locked")
    private let hidden = attributeID("hidden")
    private let patternType = attributeID("patternType")
    private let lineStyle = attributeID("style")
    private let fonts = id("fonts")
    private let font = id("font")
    private let records = id("cellStyleXfs")
    private let styleNames = id("cellStyles")
    private let styleName = id("cellStyle")
    private let fontID = attributeID("fontId")
    private let recordID = attributeID("xfId")
    private let builtinID = attributeID("builtinId")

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
    /// The parts of the open font by name; nil: one of them is not known.
    private var fontParts: [String: String]?

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch element.depth {
        case 0:
            sawRoot = element.name != nil && element.name == root
            return sawRoot ? .proceed : .stop
        case 1:
            section = nil
            // lists inside `mc:AlternateContent` depend on the reader
            if element.namespace == .markupCompatibility { tables.fontsAreUnknown = true }
            guard let name = element.name else { return .skipChildren }
            switch name {
            case fills: section = .fills
            case borders: section = .borders
            case formats: section = .formats
            case differentials: section = .differential
            case fonts: section = .fonts
            case records: section = .records
            case styleNames: section = .names
            default: return .skipChildren
            }
            // a second list would shift every index
            if seen.insert(name.rawValue).inserted { return .proceed }
            guard name == fonts || name == records || name == styleNames else { return .stop }
            tables.fontsAreUnknown = true
            section = nil
            return .skipChildren
        default: break
        }
        guard let section else { return .skipChildren }
        switch section {
        case .fonts: return readFont(element, tag, window)
        case .records:
            tables.records.append(element.name == format ? fontID.flatMap { Self.index(element.integer($0)) } : nil)
            return tables.records.count <= Self.itemLimit ? .skipChildren : .stop
        case .names:
            if element.name == styleName, let builtinID, let recordID, element.attribute(builtinID) == "0" {
                tables.normalRecords.append(Self.index(element.integer(recordID)))
            }
            return tables.normalRecords.count <= Self.itemLimit ? .skipChildren : .stop
        default: break
        }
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
        case .differential, .fonts, .records, .names: return .skipChildren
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
        if section == .records || section == .names { return .proceed }
        if section == .fonts {
            if element.depth == 2 { endFont() }
            return tables.fonts.count <= Self.itemLimit ? .proceed : .stop
        }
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
        case .differential, .fonts, .records, .names: break
        }
        textBytes += isVisible ? text.count : 0
        let count = max(tables.fills.count, tables.borders.count, tables.formats.count)
        return count <= Self.itemLimit && textBytes <= Self.textLimit ? .proceed : .stop
    }

    private func startItem(
        _ element: borrowing XMLStartElement, _ section: Section, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> XMLDirective {
        let expected: XMLNameID? =
            switch section {
            case .fills: fill
            case .borders: border
            case .formats: format
            case .differential: differential
            case .fonts, .records, .names: nil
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
            current.font = fontID.flatMap { Self.index(element.integer($0)) }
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

    // MARK: fonts

    /// What may change the height of a line, and what may not: colours, the family and the character set.
    private static let heightParts: Set<String> = [
        "name", "b", "i", "outline", "shadow", "condense", "extend", "u", "vertAlign", "sz", "scheme",
    ]
    /// No name is so long; the text of a longer value is not kept.
    private static let valueLimit = 255
    private static let otherParts: Set<String> = ["color", "family", "charset", "strike"]

    private func readFont(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> XMLDirective {
        let isMain = element.namespace == .spreadsheetML
        let read = window.withBytes(tag.range) { bytes -> (name: String, value: String?)? in
            guard L2Tag.scan(bytes, into: &tagAttributes) else { return nil }
            func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
            var value: String?
            for attribute in tagAttributes {
                let name = text(attribute.name)
                if name.contains(":"), !name.hasPrefix("xmlns:") { return nil }
                if name == "val" { value = text(attribute.value) }
            }
            return (text(L2Tag.local(L2Tag.name(bytes), in: bytes)), value)
        }
        guard element.depth > 2 else {
            fontParts = isMain && element.name == font && read ?? nil != nil ? [:] : nil
            return .proceed
        }
        guard fontParts != nil else { return .skipChildren }
        guard element.depth == 3, isMain, let (name, value) = read ?? nil,
            Self.heightParts.contains(name) || Self.otherParts.contains(name), fontParts?[name] == nil,
            value.map({ $0.utf8.count <= Self.valueLimit || Self.otherParts.contains(name) }) ?? true
        else {
            fontParts = nil
            return .skipChildren
        }
        // without `val` a flag is on, a line is single
        let missing = ["u", "sz", "name", "vertAlign", "scheme"].contains(name) ? "" : "1"
        fontParts?[name] = Self.otherParts.contains(name) ? "" : value ?? missing
        return .proceed
    }

    private func endFont() {
        tables.fonts.append(fontParts.flatMap(Self.lineFont))
        fontParts = nil
    }

    private static func lineFont(_ parts: [String: String]) -> L2Styles.LineFont? {
        var face: [String] = []
        for name in heightParts.sorted() {
            guard let value = parts[name] else {
                if name == "sz" { face.append("no size") }
                continue
            }
            switch name {
            case "sz": break
            case "name", "vertAlign", "scheme": face.append("\(name)=\(value)")
            case "u": if value.hasSuffix("Accounting") { face.append("u=\(value)") }
            default:
                guard let isOn = boolean(value, default: true) else { return nil }
                if isOn { face.append(name) }
            }
        }
        var size: UInt32 = 0
        if let text = parts["sz"] {
            guard let value = Double(text), value >= 0, value <= 10_000 else { return nil }
            size = UInt32((value * 100).rounded(.up))
        }
        return L2Styles.LineFont(
            face: Array(SHA256.hash(data: Array(face.joined(separator: "\u{1}").utf8)).prefix(16)), size: size)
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
            current.alignments += 1
            let isWrapped = wrapText.map { Self.boolean(element.attribute($0), default: false) != false } ?? true
            let across = element.attribute(horizontal)
            let down = vertical.flatMap { element.attribute($0) } ?? "bottom"
            let isWide = across == "justify" || across == "distributed"
            let isUsual = down == "top" || down == "center" || down == "bottom"
            // every row says it again: no longer than a word, whatever the file has here
            let isWord = isUsual || down == "justify" || down == "distributed"
            let manner = isWord ? down : L2Styles.shortened(down)
            current.stretch =
                isUsual && !isWide && !isWrapped
                ? "" : "\(isWrapped ? "wrapped" : "") \(isWide ? across ?? "" : "") \(isUsual ? "" : manner)"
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
