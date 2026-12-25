// Pass 0 of A-05 (design 3.2, 3): `styles.xml` as the range operations see it. One read gives the visible keys of
// `cellXfs` (RANGE-001, 2.3) and the contents of `dxfs` (RANGE-003, 2.2). Anything unknown counts as visible, and
// as equal to itself only.

import XLCore
import XLPackage

/// What an EMPTY cell of one `cellXfs` entry shows, or how it behaves (RANGE-001, 2.3).
struct VisibleStyleKey: Hashable, Sendable {
    /// Canonical text of the fill when it is visible; nil: nothing to see.
    let fill: String?
    /// Canonical text of the borders when one of the sides is visible.
    let border: String?
    let spread: Spread
    /// `textRotation` when the fill or a border is visible, else 0: Excel slants the sides of a rotated cell.
    let rotation: UInt32
    let locked: Bool
    let hidden: Bool
    /// The cell is drawn with the button of a pivot table (§18.8.45).
    let pivotButton: Bool

    /// `alignment/@horizontal` that carries the text of a cell over the empty ones to its right, as long as they
    /// have the same value (ECMA-376 Part 1, §18.18.40).
    enum Spread: Sendable {
        case none, centerContinuous, fill
    }

    /// The key of the default format: nothing visible, locked.
    static let plain = VisibleStyleKey(
        fill: nil, border: nil, spread: .none, rotation: 0, locked: true, hidden: false, pivotButton: false)
}

/// The visible keys of `cellXfs` and their classes.
struct VisibleStyles: Sendable {
    static let unknownClass = UInt32.max

    /// By `cellXfs` index; nil: the key cannot be told, the cell stays.
    let keys: [VisibleStyleKey?]
    /// `SheetBasis.styleClasses`: equal keys, equal class, numbered in the order of `cellXfs`;
    /// `unknownClass` for an unknown key. An index past the end is unknown too.
    let classes: [UInt32]
    /// `SheetBasis.fonts`.
    let fonts: [StyleFont]

    init(keys: [VisibleStyleKey?], fonts: [StyleFont]) {
        self.keys = keys
        self.fonts = fonts
        var numbers: [VisibleStyleKey: UInt32] = [:]
        classes = keys.map { key in
            guard let key else { return Self.unknownClass }
            if let number = numbers[key] { return number }
            let number = UInt32(numbers.count)
            numbers[key] = number
            return number
        }
    }

    /// A workbook without a styles part, or with an empty `cellXfs`: index 0 is the default format.
    static let byDefault = VisibleStyles(keys: [.plain], fonts: [.quiet])

    func key(_ index: Int) -> VisibleStyleKey? {
        keys.indices.contains(index) ? keys[index] : nil
    }

    /// Why a cell of style `style` would not look the same with `fallback` in its place (RANGE-001, 2.4); nil:
    /// it would. What an unknown format shows is not known of a missing cell either, so it is never the same.
    ///
    /// Two unknown classes are NOT equal: a caller that compares `classes` must treat `unknownClass` so.
    func whyKept(style: Int, insteadOf fallback: Int) -> KeptReason? {
        guard let own = key(style), let other = key(fallback) else { return .unknownStyle }
        if own.fill != other.fill { return .fill }
        if own.border != other.border { return .border }
        if own.spread != other.spread || own.rotation != other.rotation { return .alignment }
        if own.locked != other.locked || own.hidden != other.hidden { return .protection }
        return own == other ? nil : .pivot
    }
}

/// A `font` with what may change the height of a line of text; colours, the family and the character set do not.
private struct LineFont {
    struct Face: Hashable {
        let name: String
        let underline: String
        let position: String
        /// The name may stand for the font of the theme.
        let scheme: String?
        let flags: [Bool]
        let hasSize: Bool
    }

    let face: Face
    /// In hundredths of a point.
    let size: UInt32

    /// The font of a book without any.
    static let missing = LineFont(
        face: Face(name: "", underline: "", position: "", scheme: nil, flags: [], hasSize: false), size: 0)

    private init(face: Face, size: UInt32) {
        self.face = face
        self.size = size
    }

    /// No name is so long; a font with a longer value is not known.
    private static let valueLimit = 255
    private static let flags = ["b", "i", "outline", "shadow", "condense", "extend"]
    private static let parts = Set(
        flags + ["name", "sz", "color", "family", "charset", "scheme", "strike", "u", "vertAlign"])

    private static let named: Set<String> = ["name", "u", "vertAlign", "scheme"]

    /// nil: something in it is not known, or a value cannot be read.
    init?(_ font: StyleElement) {
        func isPlain(_ element: StyleElement) -> Bool {
            !element.hasText
                && element.attributes.allSatisfy { !$0.name.contains(":") || $0.name.hasPrefix("xmlns:") }
        }
        var parts: [String: StyleElement] = [:]
        guard isPlain(font) else { return nil }
        for child in font.children {
            guard let name = child.name, Self.parts.contains(name), child.children.isEmpty, isPlain(child),
                parts.updateValue(child, forKey: name) == nil,
                !Self.named.contains(name) || child.attribute("val").map { $0.utf8.count <= Self.valueLimit } ?? true
            else { return nil }
        }
        var flags: [Bool] = []
        for name in Self.flags {
            guard let part = parts[name] else {
                flags.append(false)
                continue
            }
            guard let value = part.attribute("val").map(XMLValues.boolean) ?? true else { return nil }
            flags.append(value)
        }
        // the accounting lines stand lower than the ordinary ones
        let underline = parts["u"]?.attribute("val") ?? ""
        var size: UInt32 = 0
        if let part = parts["sz"] {
            guard let points = part.attribute("val").flatMap({ Double($0) }), points >= 0, points <= 10_000 else {
                return nil
            }
            size = UInt32((points * 100).rounded(.up))
        }
        face = Face(
            name: parts["name"]?.attribute("val") ?? "", underline: underline.hasSuffix("Accounting") ? underline : "",
            position: parts["vertAlign"].map { $0.attribute("val") ?? "" } ?? "baseline",
            scheme: parts["scheme"].map { $0.attribute("val") ?? "" }, flags: flags,
            hasSize: parts["sz"] != nil)
        self.size = size
    }
}

/// What pass 0 takes from `styles.xml`.
struct RangeStyles: Sendable {
    let visible: VisibleStyles
    let formats: DifferentialFormats

    static let absent = RangeStyles(visible: .byDefault, formats: DifferentialFormats(contents: []))

    /// The limit of the part (RANGE-001, 3).
    static let maxPartBytes: Int64 = 64 << 20
    /// Elements kept from the four collections; real workbooks stay far below.
    static let maxElements = 2_000_000

    static let memoKey = MemoKey<RangeStyles>("RANGE.styles")

    /// The styles of the workbook, read once per `context`.
    ///
    /// - Throws: `PartReadError` when the part cannot be read: the range operations are not offered then.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> RangeStyles {
        try await context.memo.value(for: memoKey) {
            let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
            guard case .part(let workbook) = main?.target else { throw PartReadError.missing }
            var parts: Set<PartName> = []
            for relationship in context.graph.relationships(from: workbook)
            where relationship.kind.rawValue == "styles" {
                guard case .part(let part) = relationship.target else { throw PartReadError.missing }
                parts.insert(part)
            }
            // which of two style parts Excel takes is not guessed
            guard parts.count <= 1 else { throw PartReadError.missing }
            guard let part = parts.first else { return .absent }
            if let entry = context.index.entry(for: part), entry.uncompressedSize > maxPartBytes {
                throw PartReadError.limitExceeded(.partSize)
            }
            return try read(package.stream(part), limits: context.limits)
        }
    }

    static func read(_ source: some ByteSource, limits: ReadLimits) throws -> RangeStyles {
        var delegate = StyleSheetDelegate()
        do throws(XMLRewriteError) {
            // the one walk of the format layer that shows every attribute; nothing is written
            _ = try XMLRewrite.run(&delegate, from: source, to: DiscardingSink(), limits: limits)
        } catch {
            switch error {
            case .read(let read): throw read
            case .cancelled: throw CancellationError()
            case .textTooLong: throw PartReadError.limitExceeded(.text)
            default: throw PartReadError.xml(line: 0, column: 0, offset: 0)
            }
        }
        delegate.close(toDepth: 2)
        if delegate.isOverLimit { throw PartReadError.limitExceeded(.items) }
        guard delegate.isStyleSheet else { throw PartReadError.xml(line: 0, column: 0, offset: 0) }
        return delegate.styles
    }
}

private final class DiscardingSink: ByteSink {
    private(set) var bytesWritten: Int64 = 0

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        bytesWritten += Int64(bytes.count)
    }
}

/// One element under a collection of `styles.xml`.
struct StyleElement: Sendable {
    /// Local name; nil: an element the rules do not know (or another namespace).
    let name: String?
    /// Raw values, the name with its prefix.
    var attributes: [(name: String, value: String)] = []
    var children: [StyleElement] = []
    /// Character data: no element of the four collections has any, so what holds some is unknown.
    var hasText = false

    /// Something below is unknown: its attributes are not read, so the text of the element says too little.
    var isOpaque: Bool {
        name == nil || hasText || children.contains { $0.isOpaque }
    }

    /// What ECMA-376 Part 1 has for an `xf`, a `fill` and a `border` (§18.8.45, §18.8.20, §18.8.4): the attributes of
    /// each element and what may stand in it. `extLst` is left out: what an extension shows is not known, a check
    /// box for one ([MS-XLSX] 2.3.9.4).
    private static let known: [String: (attributes: Set<String>, children: Set<String>)] = {
        let sides: Set<String> = [
            "left", "right", "top", "bottom", "diagonal", "vertical", "horizontal", "start", "end",
        ]
        let color: (Set<String>, Set<String>) = (["auto", "indexed", "rgb", "theme", "tint"], [])
        var known: [String: (attributes: Set<String>, children: Set<String>)] = [
            "xf": (
                [
                    "numFmtId", "fontId", "fillId", "borderId", "xfId", "quotePrefix", "pivotButton",
                    "applyNumberFormat",
                    "applyFont", "applyFill", "applyBorder", "applyAlignment", "applyProtection",
                ], ["alignment", "protection"]
            ),
            "alignment": (
                [
                    "horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent", "justifyLastLine",
                    "shrinkToFit", "readingOrder",
                ], []
            ),
            "protection": (["locked", "hidden"], []),
            "fill": ([], ["patternFill", "gradientFill"]),
            "patternFill": (["patternType"], ["fgColor", "bgColor"]),
            "gradientFill": (["type", "degree", "left", "right", "top", "bottom"], ["stop"]),
            "stop": (["position"], ["color"]),
            "border": (["diagonalUp", "diagonalDown", "outline"], sides),
            "fgColor": color, "bgColor": color, "color": color,
        ]
        for side in sides { known[side] = (["style"], ["color"]) }
        return known
    }()

    /// Nothing in it but what the standard names: only then does its text say all it shows.
    var isKnown: Bool {
        guard !hasText, let name, let (names, parts) = Self.known[name] else { return false }
        return attributes.allSatisfy { names.contains($0.name) || $0.name == "xmlns" || $0.name.hasPrefix("xmlns:") }
            && children.allSatisfy { child in child.name.map(parts.contains) == true && child.isKnown }
    }

    func attribute(_ name: String) -> String? {
        attributes.first { $0.name == name }?.value
    }

    /// Attributes sorted by name, children in their order. Control characters do not occur in XML 1.0, and a raw
    /// value holds no "<", so two different elements never give one text.
    var canonical: String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        out += "<"
        out += name ?? "?"
        for attribute in attributes.sorted(by: { $0.name < $1.name }) {
            out += "\u{1}"
            out += attribute.name
            out += "\u{2}"
            out += attribute.value
        }
        out += ">"
        for child in children { child.write(into: &out) }
        out += "</>"
    }
}

private struct StyleSheetDelegate: XMLRewriteDelegate {
    private static let locals = [
        "styleSheet", "fills", "fill", "borders", "border", "cellXfs", "xf", "dxfs", "dxf",
        "patternFill", "gradientFill", "stop", "fgColor", "bgColor", "color",
        "left", "right", "top", "bottom", "diagonal", "vertical", "horizontal", "start", "end",
        "alignment", "protection", "extLst", "numFmt", "font", "b", "i", "strike", "condense", "extend",
        "outline", "shadow", "u", "vertAlign", "sz", "name", "family", "charset", "scheme",
        "fonts", "cellStyleXfs", "cellStyles", "cellStyle",
    ]
    private static let collections = [
        "fills": "fill", "borders": "border", "cellXfs": "xf", "dxfs": "dxf", "fonts": "font", "cellStyleXfs": "xf",
        "cellStyles": "cellStyle",
    ]

    let vocabulary = XMLVocabulary(locals.map { XMLName(.spreadsheetML, $0) })
    let attributeElements = locals
    private let localByID: [XMLNameID: String]

    private(set) var isStyleSheet = false
    private(set) var isOverLimit = false
    /// The open elements of an item of a collection, the item (at depth 2) first.
    private var open: [StyleElement] = []
    private var collection: String?
    private var seen: Set<String> = []
    private var untrusted: Set<String> = []
    /// Collections the file has twice: which one Excel takes is not known, and the numbers of fonts with it.
    private var repeated: Set<String> = []
    private var items: [String: [StyleElement]] = [:]
    /// What is kept of a sample, by its `fontId`.
    private var samples: [String?: StyleElement] = [:]
    private var elements = 0

    init() {
        var names: [XMLNameID: String] = [:]
        for local in Self.locals {
            if let id = vocabulary.id(of: XMLName(.spreadsheetML, local)) { names[id] = local }
        }
        localByID = names
    }

    mutating func start(_ element: borrowing XMLStartElement) -> Bool {
        let local = element.name.flatMap { localByID[$0] }
        let depth = element.depth
        // an element is closed by the next one that is not below it: `<x/>` has no end event of its own
        close(toDepth: depth)
        switch depth {
        case 0:
            isStyleSheet = local == "styleSheet"
        case 1:
            // a collection inside `mc:AlternateContent` is not where the indices are counted
            if element.namespace == .markupCompatibility { untrusted.formUnion(Self.collections.keys) }
            collection = local.flatMap { Self.collections[$0] == nil ? nil : $0 }
            if let collection, !seen.insert(collection).inserted {
                untrusted.insert(collection)
                repeated.insert(collection)
            }
        default:
            guard let collection else { break }
            if depth == 2, local != Self.collections[collection] {
                untrusted.insert(collection)
                break
            }
            // nothing under an item that was not taken
            guard open.count == depth - 2 else { break }
            elements += 1
            if elements > RangeStyles.maxElements {
                isOverLimit = true
                open = []
                self.collection = nil
                break
            }
            open.append(StyleElement(name: local))
        }
        return local != nil
    }

    /// Of the named styles and their samples there may be tens of thousands. `normalFont` asks for the font of a
    /// sample and for the style of number 0: nothing else is kept.
    private mutating func keep(_ item: StyleElement, in collection: String) {
        switch collection {
        case "cellStyles":
            if item.attribute("builtinId") != "0" { return }
        case "cellStyleXfs":
            let font = item.attribute("fontId")
            let sample =
                samples[font]
                ?? StyleElement(name: item.name, attributes: item.attributes.filter { $0.name == "fontId" })
            samples[font] = sample
            items[collection, default: []].append(sample)
            return
        default: break
        }
        items[collection, default: []].append(item)
    }

    /// Ends the open elements at `depth` and below.
    mutating func close(toDepth depth: Int) {
        while !open.isEmpty, open.count + 1 >= depth, let finished = open.popLast() {
            if !open.isEmpty {
                open[open.count - 1].children.append(finished)
            } else if let collection {
                keep(finished, in: collection)
            }
        }
    }

    mutating func rewriteAttribute(
        of element: XMLLexedName, _ attribute: XMLLexedName, raw: UnsafeBufferPointer<UInt8>
    ) -> [UInt8]? {
        guard !open.isEmpty else { return nil }
        var name = String(decoding: attribute.local, as: UTF8.self)
        if !attribute.prefix.isEmpty { name = String(decoding: attribute.prefix, as: UTF8.self) + ":" + name }
        open[open.count - 1].attributes.append((name, String(decoding: raw, as: UTF8.self)))
        return nil
    }

    /// Not called for `<x/>`, so it cannot close the elements: `close(toDepth:)` does.
    mutating func end() {}

    mutating func rewriteText(_ kind: XMLNodeKind, raw: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        if kind != .comment, !open.isEmpty { open[open.count - 1].hasText = true }
        return nil
    }

    // MARK: the result

    var styles: RangeStyles {
        let dxfs = untrusted.contains("dxfs") ? [] : items["dxfs"] ?? []
        return RangeStyles(
            visible: visible,
            formats: DifferentialFormats(contents: dxfs.map { $0.isOpaque ? nil : $0.canonical }))
    }

    private var visible: VisibleStyles {
        if untrusted.contains("cellXfs") { return VisibleStyles(keys: [nil], fonts: [.unknown]) }
        let xfs = items["cellXfs"] ?? []
        if xfs.isEmpty { return .byDefault }
        let fills = untrusted.contains("fills") ? nil : Self.parts(items["fills"] ?? [], Self.isVisibleFill)
        let borders = untrusted.contains("borders") ? nil : Self.parts(items["borders"] ?? [], Self.isVisibleBorder)
        return VisibleStyles(
            keys: xfs.map { Self.key($0, fills: fills, borders: borders) }, fonts: styleFonts(of: xfs))
    }

    /// The font of each format as a row sees it (RANGE-001, 2.3a).
    private func styleFonts(of formats: [StyleElement]) -> [StyleFont] {
        if untrusted.contains("fonts") || !repeated.isDisjoint(with: ["cellStyles", "cellStyleXfs"]) {
            return formats.map { _ in .unknown }
        }
        let fonts = (items["fonts"] ?? []).map(LineFont.init)
        let base = baseFont(of: formats, fonts)
        // 0 is the face that raises nothing
        var faces: [LineFont.Face: UInt32] = [:]
        if let base { faces[base.font.face] = 0 }
        var turned: [TurnedFace: UInt32] = [:]
        var manners: [[String]: UInt32] = [:]
        return formats.enumerated().map { index, format in
            guard let font = Self.font(of: format, in: fonts), let manner = Self.manner(of: format, at: index) else {
                return .unknown
            }
            if case .turned(let angle) = manner {
                let face = TurnedFace(face: font.face, angle: angle)
                let number = turned[face] ?? UInt32.max - 1 - UInt32(turned.count)
                turned[face] = number
                return StyleFont(face: number, size: font.size, manner: 1)
            }
            if let base, font.face == base.font.face, font.size <= base.font.size {
                return base.isCertain && font.size == base.font.size ? .quiet : .lower(font.size)
            }
            let number = faces[font.face] ?? UInt32(faces.count + 1)
            faces[font.face] = number
            guard case .unsure(let alignment) = manner else { return StyleFont(face: number, size: font.size) }
            let kind = manners[alignment] ?? UInt32(manners.count + 1)
            manners[alignment] = kind
            return StyleFont(face: number, size: font.size, manner: kind)
        }
    }

    private struct TurnedFace: Hashable {
        let face: LineFont.Face
        let angle: UInt32
    }

    /// How a format places the text of a cell, for the height of its row.
    private enum Manner: Equatable {
        /// Checked in Excel: the row is as high as the font asks.
        case plain
        /// Not checked: wrapped or stretched text, something unknown in the format.
        case unsure([String])
        /// `textRotation`: the row is lower, also with text in the cell.
        case turned(UInt32)
    }

    /// nil: cannot be told.
    private static func manner(of format: StyleElement, at index: Int) -> Manner? {
        let alignments = format.children.filter { $0.name == "alignment" }
        guard alignments.count <= 1 else { return nil }
        guard let alignment = alignments.first else { return format.isKnown ? .plain : .unsure(["\(index)"]) }
        guard let angle = alignment.attribute("textRotation").map(XMLValues.uint32) ?? 0 else { return nil }
        if angle != 0 { return .turned(angle) }
        guard format.isKnown else { return .unsure(["\(index)"]) }
        let across = alignment.attribute("horizontal") ?? ""
        let down = alignment.attribute("vertical") ?? "bottom"
        let isWrapped = flag(alignment.attribute("wrapText"), otherwise: false) != false
        let isStretched = across == "justify" || across == "distributed"
        if !isWrapped, !isStretched, ["top", "center", "bottom"].contains(down) { return .plain }
        return .unsure([
            isWrapped ? "wrap" : "", isStretched ? across : "",
            ["top", "center", "bottom"].contains(down) ? "" : down,
        ])
    }

    /// Excel for Mac measures a row by `cellXfs[0]`, not by the Normal style (RANGE-001, 2.3a). A font raises nothing
    /// only if it is no larger than both; `isCertain`: they are the same. nil: they differ in more than the size, or
    /// one cannot be told.
    private func baseFont(of formats: [StyleElement], _ fonts: [LineFont?]) -> (font: LineFont, isCertain: Bool)? {
        guard let normal = normalFont(fonts), let first = formats.first.flatMap({ Self.font(of: $0, in: fonts) }),
            normal.face == first.face
        else { return nil }
        return (normal.size < first.size ? normal : first, normal.size == first.size)
    }

    /// The font of the Normal style, and font 0 without one. nil: cannot be told.
    private func normalFont(_ fonts: [LineFont?]) -> LineFont? {
        guard !untrusted.contains("cellStyles"), !untrusted.contains("cellStyleXfs") else { return nil }
        let normal = Set(
            (items["cellStyles"] ?? []).filter { $0.attribute("builtinId") == "0" }
                .map { $0.attribute("xfId") ?? "0" })
        guard let id = normal.first else { return fonts.isEmpty ? LineFont.missing : fonts[0] }
        let records = items["cellStyleXfs"] ?? []
        guard normal.count == 1, let index = XMLValues.uint32(id).map({ Int($0) }), records.indices.contains(index)
        else { return nil }
        return Self.font(of: records[index], in: fonts)
    }

    private static func font(of format: StyleElement, in fonts: [LineFont?]) -> LineFont? {
        guard let index = format.attribute("fontId").map({ XMLValues.uint32($0).map { Int($0) } }) ?? 0 else {
            return nil
        }
        if fonts.isEmpty, index == 0 { return LineFont.missing }
        return fonts.indices.contains(index) ? fonts[index] : nil
    }

    /// The text of every fill or border when it is visible, nil when it is not.
    private static func parts(_ items: [StyleElement], _ isVisible: (StyleElement) -> Bool) -> [String?] {
        items.enumerated().map { index, item in
            // one with something unknown is equal to itself only
            guard item.isKnown else { return "?\(index)" }
            if item.name == "fill", isUnusual(item, at: index) { return "#\(index)" }
            return isVisible(item) ? item.canonical : nil
        }
    }

    /// Excel has fills 0 and 1 of its own, nothing and `gray125`, and does not respect other contents in the file
    /// ([MS-OI29500] 2.1, Part 1 Section 18.8.21, b; not checked in Excel). Which of the two shows is not decided here:
    /// such a fill is visible and equal to its own number only, not to another fill with the same text.
    private static func isUnusual(_ fill: StyleElement, at index: Int) -> Bool {
        switch index {
        case 0: return isVisibleFill(fill)
        case 1:
            guard fill.children.count == 1, let pattern = fill.children.first, pattern.name == "patternFill" else {
                return true
            }
            return pattern.attribute("patternType") != "gray125" || !pattern.children.isEmpty
        default: return false
        }
    }

    private static func isVisibleFill(_ fill: StyleElement) -> Bool {
        fill.children.contains { child in
            guard child.name == "patternFill" else { return true }  // gradient or anything else
            if let pattern = child.attribute("patternType") { return pattern != "none" }
            // colours without a pattern type: taken as visible
            return !child.children.isEmpty || !child.attributes.isEmpty
        }
    }

    private static let sides: Set<String> = [
        "left", "right", "top", "bottom", "diagonal", "vertical", "horizontal", "start", "end",
    ]

    private static func isVisibleBorder(_ border: StyleElement) -> Bool {
        border.children.contains { side in
            guard let name = side.name, sides.contains(name) else { return true }
            return (side.attribute("style") ?? "none") != "none"
        }
    }

    /// nil: something the key is made of cannot be read.
    private static func key(_ xf: StyleElement, fills: [String?]?, borders: [String?]?) -> VisibleStyleKey? {
        guard let fills, let borders, let fill = part(xf.attribute("fillId"), of: fills),
            let border = part(xf.attribute("borderId"), of: borders), xf.isKnown
        else { return nil }
        let alignments = xf.children.filter { $0.name == "alignment" }
        let protections = xf.children.filter { $0.name == "protection" }
        guard alignments.count <= 1, protections.count <= 1,
            let locked = flag(protections.first?.attribute("locked"), otherwise: true),
            let hidden = flag(protections.first?.attribute("hidden"), otherwise: false),
            let spread = spread(alignments.first?.attribute("horizontal")),
            let pivotButton = flag(xf.attribute("pivotButton"), otherwise: false),
            let rotation = alignments.first?.attribute("textRotation").map(XMLValues.uint32) ?? 0
        else { return nil }
        return VisibleStyleKey(
            fill: fill, border: border,
            spread: spread, rotation: fill == nil && border == nil ? 0 : rotation,
            locked: locked, hidden: hidden, pivotButton: pivotButton)
    }

    /// nil: no value of `ST_HorizontalAlignment`.
    private static func spread(_ horizontal: String?) -> VisibleStyleKey.Spread? {
        switch horizontal {
        case nil, "general", "left", "center", "right", "justify", "distributed": VisibleStyleKey.Spread.none
        case "centerContinuous": .centerContinuous
        case "fill": .fill
        default: nil
        }
    }

    /// The entry an id names; the outer nil: it names none. A missing id is 0, and 0 of an empty list is nothing.
    private static func part(_ id: String?, of list: [String?]) -> String?? {
        guard let index = id.map({ XMLValues.uint32($0).map { Int($0) } }) ?? 0 else { return nil }
        if list.isEmpty, index == 0 { return .some(nil) }
        return list.indices.contains(index) ? .some(list[index]) : nil
    }

    private static func flag(_ value: String?, otherwise: Bool) -> Bool? {
        value.map(XMLValues.boolean) ?? otherwise
    }
}
