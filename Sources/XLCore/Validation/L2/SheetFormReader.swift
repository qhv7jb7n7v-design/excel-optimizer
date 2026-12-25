import XLPackage

enum SheetFormError: Error, Sendable, Equatable {
    case cancelled
    /// Not readable, or not a sheet this reader can say something certain about.
    case unreadable(row: Int?)
}

/// The edit of a plan as L2 reads it: the rule applies to the source while it is read, and what is left must be
/// the copy byte for byte. The rule is stated here a second time on purpose, from the techcards RANGE-001 §2 and
/// RANGE-002 §2; `SheetCutter` and the modules are not used.
struct DeclaredEdit: Sendable {
    var removesCells = false
    /// `CellTrim.clearsSheetWithoutData`.
    var clearsSheetWithoutData = false
    var stripsLines = false
    var boundary = DataBoundary(maxRow: 0, maxColumn: 0)
    /// `SheetBasis.styleClasses`: what the plan claims to look the same. The claim itself is checked by the form.
    var styleClasses: [UInt32] = []
    /// `SheetBasis.fonts`: which fonts the plan claims to leave a row as high as it is. Checked by the form too.
    var fonts: [StyleFont] = []
    var keep: [CellArea] = []
    /// `keep` and the areas that keep only a line style.
    var keepLines: [CellArea] = []
    /// `pageSetup/@r:id` values that go (META-001).
    var pageSetupIDs: [String] = []
    /// The blocks of conditional formatting are compared apart from the other bytes.
    var editsFormatting = false

    func styleClass(_ index: Int) -> UInt32 {
        styleClasses.indices.contains(index) ? styleClasses[index] : .max
    }

    func font(_ index: Int) -> StyleFont {
        fonts.indices.contains(index) ? fonts[index] : .unknown
    }
}

/// Reads one sheet once, in the memory of one row, and gives its `SheetForm`.
enum SheetFormReader {
    struct Options: Sendable {
        /// The edit to leave out of the declared bytes; nil for the copy and without a plan.
        var edit: DeclaredEdit?
        /// False: only the normal form, for two books without a plan.
        var readsDeclared = true
        /// The copy of an edit leaves out the same places the source does: `dimension/@ref`, formatting blocks.
        var excludesDimension = false
        var excludesFormatting = false
        /// Only these blocks of rows, and a group for every row.
        var detailedBlocks: Set<Int>?
        var collectsFormatting = false
        /// The merges of more than one row. They stand behind the rows, so the reader is told; `DeclaredChanges` compares them
        /// with `SheetForm.merges`.
        var merged: [CellArea] = []
        /// Of the copy: its formulas are read with the numbers their links had in the source.
        var targets: LinkTargets?
    }

    static func read(
        _ source: any ByteSource, styles: L2Styles, options: Options, limits: ReadLimits
    ) throws(SheetFormError) -> SheetForm {
        let tap = L2SourceTap(source)
        let handler = try SheetFormHandler(styles: styles, options: options, tap: tap)
        let readsFormulas = handler.targets != nil
        let summary: XMLParseSummary
        do throws(SpliceError) {
            summary = try XMLTagWalk.run(
                handler, over: tap, vocabulary: readsFormulas ? SheetNames.formulaVocabulary : SheetNames.vocabulary,
                tracked: readsFormulas ? SheetNames.formulaElements : SheetNames.elements, limits: limits)
        } catch {
            if error == .cancelled { throw .cancelled }
            throw .unreadable(row: handler.currentRow)
        }
        guard !summary.stoppedEarly, let form = handler.finish() else {
            throw .unreadable(row: handler.currentRow)
        }
        return form
    }
}

/// Keeps the bytes that belong to no tag: before the root element and after it.
final class L2SourceTap: ByteSource {
    private static let headLimit = 64 << 10
    private static let tailLimit = 4 << 10
    private let source: any ByteSource
    private(set) var head: [UInt8] = []
    private(set) var tail: [UInt8] = []
    private(set) var total: Int64 = 0

    init(_ source: any ByteSource) {
        self.source = source
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        guard count > 0 else { return count }
        total += Int64(count)
        if head.count < Self.headLimit {
            head.append(contentsOf: buffer[..<min(count, Self.headLimit - head.count)])
        }
        if count >= Self.tailLimit {
            tail.removeAll(keepingCapacity: true)
            tail.append(contentsOf: buffer[(count - Self.tailLimit)..<count])
        } else {
            tail.append(contentsOf: buffer[..<count])
            if tail.count > Self.tailLimit { tail.removeFirst(tail.count - Self.tailLimit) }
        }
        return count
    }

    /// The bytes from `offset` to the end; nil: more than are kept.
    func rest(from offset: Int64) -> ArraySlice<UInt8>? {
        let count = total - offset
        guard count >= 0, count <= Int64(tail.count) else { return nil }
        return tail.suffix(Int(count))
    }
}

@available(*, unavailable)
extension L2SourceTap: Sendable {}

/// The names the reader decides on, each with its id: a name without one would never match, and an element of the
/// sheet would pass unseen.
private struct SheetNames {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let extendedValidationName = XMLName(.spreadsheetML2009, "dataValidation")
    private static let relationshipName = XMLName(.officeRelationships, "id")
    static let elements =
        [
            "worksheet", "sheetData", "row", "c", "v", "f", "is", "cols", "col", "dimension", "sheetFormatPr",
            "conditionalFormatting", "cfRule", "mergeCell", "hyperlink", "dataValidation", "pageSetup", "extLst",
        ].map(main) + [extendedValidationName]
    private static let known =
        elements + ["r", "s", "t", "cm", "vm", "ref", "sqref"].map { XMLName(nil, $0) } + [relationshipName]
    static let vocabulary = XMLVocabulary(known)
    /// With the places of formulas: only a sheet whose numbers may have changed pays for them.
    static let formulaElements = elements + L2Places.texts.filter { !elements.contains($0) }
    static let formulaVocabulary = XMLVocabulary(
        known + (L2Places.texts + L2Places.attributes).filter { !known.contains($0) })

    let worksheet, sheetData, row, cell, value, formula, inlineText: XMLNameID
    let columns, column, dimension, sheetFormat, formatBlock, formatRule: XMLNameID
    let merge, hyperlink, validation, extendedValidation, pageSetup, extensions: XMLNameID
    let address, style, type, cellMetadata, valueMetadata, reference, ranges, relationship: XMLNameID

    init() throws(SheetFormError) {
        func id(_ name: XMLName) throws(SheetFormError) -> XMLNameID {
            guard let id = Self.vocabulary.id(of: name) else { throw .unreadable(row: nil) }
            return id
        }
        worksheet = try id(Self.main("worksheet"))
        sheetData = try id(Self.main("sheetData"))
        row = try id(Self.main("row"))
        cell = try id(Self.main("c"))
        value = try id(Self.main("v"))
        formula = try id(Self.main("f"))
        inlineText = try id(Self.main("is"))
        columns = try id(Self.main("cols"))
        column = try id(Self.main("col"))
        dimension = try id(Self.main("dimension"))
        sheetFormat = try id(Self.main("sheetFormatPr"))
        formatBlock = try id(Self.main("conditionalFormatting"))
        formatRule = try id(Self.main("cfRule"))
        merge = try id(Self.main("mergeCell"))
        hyperlink = try id(Self.main("hyperlink"))
        validation = try id(Self.main("dataValidation"))
        extendedValidation = try id(Self.extendedValidationName)
        pageSetup = try id(Self.main("pageSetup"))
        extensions = try id(Self.main("extLst"))
        address = try id(XMLName(nil, "r"))
        style = try id(XMLName(nil, "s"))
        type = try id(XMLName(nil, "t"))
        cellMetadata = try id(XMLName(nil, "cm"))
        valueMetadata = try id(XMLName(nil, "vm"))
        reference = try id(XMLName(nil, "ref"))
        ranges = try id(XMLName(nil, "sqref"))
        relationship = try id(Self.relationshipName)
    }
}

private final class SheetFormHandler: XMLTagHandler {
    // MARK: state

    private let names: SheetNames
    private let styles: L2Styles
    private let options: SheetFormReader.Options
    private let edit: DeclaredEdit
    private let tap: L2SourceTap
    private var form = SheetForm()
    private var isFinished = false
    /// The row being read or the last one read: for the report of a sheet that cannot be read.
    private(set) var currentRow: Int?

    private var other = L2Digest()
    private var outside = L2Digest()
    private var content = L2Digest()
    private var visible = L2Digest()
    private var rowForm = L2Digest()
    private var declared = L2Digest()
    private var group: Int?
    private var writesGroup = true

    /// Bytes before this offset are in `outside` (or in a row, or left out).
    private var outsideEnd: Int64 = 0
    /// Inside a child of the root that belongs to `other`: bytes before this offset are in it.
    private var otherEnd: Int64?
    /// Start of an element whose bytes are needed at its end.
    private var captureStart: Int64?
    private var tagAttributes: [L2Attribute] = []

    /// nil: every number leads where it led, and the bytes are taken as they are.
    let targets: LinkTargets?
    private let places: L2Places.Lookup?
    /// Formulas read with the numbers of the source, in order: of the row, the block or the element being read.
    private var patches: [Patch] = []
    /// The depth of an open element whose text is a formula, outside the rows.
    private var formulaDepth: Int?
    private struct Patch {
        let range: Range<Int64>
        let bytes: [UInt8]
    }

    private enum Section { case plain, sheetData, columns, dimension, formatting }
    private var section = Section.plain
    private var hasSheetData = false
    private var hasColumns = false
    private var rootTag: [UInt8] = []
    private var rootName: [UInt8] = []
    private var formattingBytes: [UInt8] = []

    // sheet defaults
    private var spacingPrefixes: [[UInt8]] = []
    private var defaultSpacing: [UInt8]?
    private var defaultWidth: [UInt8]?
    /// False: a row takes something visible from the sheet when its element is missing.
    private var rowsAreRedundant = true
    private var hasDefaults = false
    /// Excel shows a row without cells as high as the sheet says and measures one that has a cell (RANGE-001 §2.3a).
    private var emptyRowsTakeSheetHeight = false

    // columns
    private struct ColumnItem {
        let first, last: Int
        let style: Int?
        let hasOnlyDefaults: Bool
        /// Without `width` Excel shows no column at all.
        let hasWidth: Bool
        let attributes: [UInt8]
        let styleRange: Range<Int64>?
    }
    private struct ColumnSegment {
        let first, last: Int
        let look: L2Styles.Look
        let styleClass: UInt32
        let font: StyleFont
        /// Of `L2RowHeights`; nil: its font raises nothing.
        let slot: Int?
    }
    private var columnItems: [ColumnItem] = []
    private var columnCuts: [Range<Int64>] = []
    private var segments: [ColumnSegment] = []
    /// The one class every place of a row without a style falls back to; nil: they differ or are unknown.
    private var rowFallback: UInt32?
    /// The same for the font.
    private var rowFallbackFont: StyleFont?

    // the height of the row being read
    private var heightIsFixed = false
    private var heights: L2RowHeights
    /// What the row has of the base font: as it is, and as the edit leaves it.
    private var baseFont: L2BaseFont
    /// By the fonts of the plan: what holds the row up so far.
    private var heldFonts: [StyleFont] = []
    /// Fonts of empty places that hold up the row only for empty cells of the very same font and alignment.
    private var heldAlike: Set<StyleFont> = []

    // the row being read
    private var rowNumber = 0
    private var rowStart: Int64 = 0
    private var rowTagEnd: Int64 = 0
    private var rowStyle: Int?
    private var rowClass: UInt32 = .max
    private var rowLook: L2Styles.Look?
    private var rowText: [UInt8] = []
    private var rowHasStyleAttributes = false
    private var rowIsStripped = false
    private var rowCuts: [Range<Int64>] = []
    private var cellsInRow = 0
    private var cutsInRow = 0
    private var cutColumns = 0...0
    private var foreignInRow = false
    /// The cut cell that comes back if the row would have none.
    private var returning: ReturningCell?
    /// The first of those cut with the largest size of the base font.
    private var returningBase: ReturningCell?

    private struct ReturningCell {
        let cell: Range<Int64>
        let column, style: Int
        let isAside, holdsRow: Bool
        let size: UInt32
    }
    private var keepCells: L2AreaCursor
    private var merges: L2AreaCursor
    private var cellIsAside = false
    private var keepLines: L2AreaCursor
    private let keptColumns: [ClosedRange<Int>]

    // the cell being read
    private var cellColumn = 0
    private var isNumbered = true
    private var cellStyle = 0
    private enum CellKind { case plain, other, content }
    private var cellKind = CellKind.plain

    // walk along the row: areas, column segments, runs of a look
    private var segment = 0
    private var nextColumn = 1
    private var run: (first: Int, last: Int, look: L2Styles.Look)?
    private var rowHasRuns = false

    // formatting and validation
    private var blockRanges: [UInt8] = []
    private var blockRules = 0
    private var validationDepth: Int?
    private var validationHasRanges = false
    private var rangesStart: (depth: Int, tag: Int64, content: Int64)?

    private static let itemLimit = 2_000_000
    private static let blockLimit = 200_000
    /// Past so many different fonts a row has no memory for more: its cells stay.
    private static let heldFontLimit = 64
    private static let formattingLimit = 64 << 20

    init(styles: L2Styles, options: SheetFormReader.Options, tap: L2SourceTap) throws(SheetFormError) {
        names = try SheetNames()
        self.styles = styles
        heights = L2RowHeights(styles)
        baseFont = L2BaseFont(styles)
        self.options = options
        self.tap = tap
        targets = options.targets.flatMap { $0.isIdentity ? nil : $0 }
        places = targets == nil ? nil : L2Places.Lookup(SheetNames.formulaVocabulary)
        edit = options.edit ?? DeclaredEdit()
        keepCells = L2AreaCursor(edit.keep)
        merges = L2AreaCursor(options.merged)
        keepLines = L2AreaCursor(edit.keepLines)
        keptColumns = L2AreaCursor.columns(of: edit.keepLines)
        form.areas = []
        form.merges = []
        form.inputAreas = []
    }

    /// nil unless the whole sheet was read.
    func finish() -> SheetForm? {
        guard isFinished, let rest = tap.rest(from: outsideEnd) else { return nil }
        if options.readsDeclared { outside.append(Array(rest)) }
        form.declaredOutside = outside.finish() ?? []
        form.otherElements = other.finish() ?? []
        if options.collectsFormatting {
            form.formatting = rootTag + formattingBytes + Array("</".utf8) + rootName + [UInt8(ascii: ">")]
        }
        return form
    }

    // MARK: events

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch section {
        case .sheetData:
            switch element.depth {
            case 2:
                guard element.name == names.row else { return .skipChildren }
                return startRow(tag, window) ? .proceed : .stop
            case 3:
                guard element.name == names.cell else {
                    foreignInRow = true
                    return .skipChildren
                }
                return startCell(element) ? .proceed : .stop
            default:
                if element.name == names.formula { collectRange(of: element) }
                if element.name == names.value || element.name == names.formula || element.name == names.inlineText {
                    cellKind = .content
                } else if cellKind == .plain {
                    cellKind = .other
                }
                return .skipChildren
            }
        case .columns:
            guard element.depth == 2, element.name == names.column else { return .stop }
            return startColumn(tag, window) ? .skipChildren : .stop
        case .formatting:
            if element.depth == 2, element.name == names.formatRule { blockRules += 1 }
            guard places != nil else { return .skipChildren }
            return startFormula(element, tag, window) ? .skipChildren : .proceed
        case .dimension: return .stop
        case .plain: break
        }
        if element.depth == 0 { return startRoot(element, tag, window) ? .proceed : .stop }
        if element.depth == 1 {
            guard let directive = startChild(element, tag, window) else { return .stop }
            if section != .plain { return directive }
        }
        return startPlain(element, tag, window) ? .proceed : .stop
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch section {
        case .sheetData:
            switch element.depth {
            case 1:
                enter(group: nil)
                section = .plain
                takeOutside(to: element.end, window)
            case 2:
                if name == names.row { return endRow(element, window) ? .proceed : .stop }
                // not a row: nobody knows what it shows
                window.withBytes(element.range) { other.append($0) }
            case 3:
                if name == names.cell {
                    endCell(element, window)
                } else {
                    window.withBytes(element.range) { appendContent(column: 0, $0) }
                }
            case 4:
                if let name, name == names.formula { translate(element.content, window) }
            default: break
            }
            return .proceed
        case .columns:
            if element.depth == 2 { return endColumn(element, window) ? .proceed : .stop }
            section = .plain
            guard endColumns(element, window) else { return .stop }
        case .formatting:
            endFormula(element, window)
            guard element.depth == 1 else { return .proceed }
            section = .plain
            guard endFormatBlock(element, window) else { return .stop }
        case .dimension:
            section = .plain
            takeOutside(to: element.end, window)
        case .plain:
            guard endPlain(element, window) else { return .stop }
        }
        updateHold(window)
        return .proceed
    }

    // MARK: outside the rows

    private func updateHold(_ window: XMLTagWindow) {
        window.hold(from: min(outsideEnd, otherEnd ?? .max, captureStart ?? .max, rangesStart?.tag ?? .max))
    }

    private func takeOutside(to offset: Int64, _ window: XMLTagWindow) {
        guard offset > outsideEnd else { return }
        if options.readsDeclared { withFormulas(outsideEnd..<offset, window) { outside.append($0) } }
        outsideEnd = offset
    }

    // MARK: numbers of links

    /// An attribute that is a formula; true: so is the text of the element, and `endFormula` reads it.
    private func startFormula(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        guard let targets, let places, formulaDepth == nil else { return false }
        if places.hasFormula(element),
            let changed = window.withBytes(tag.range, { L2Places.translated(tag: $0, targets, &tagAttributes) }) ?? nil
        {
            patches.append(Patch(range: tag.range, bytes: changed))
        }
        guard places.isText(element.name) else { return false }
        formulaDepth = element.depth
        return true
    }

    private func endFormula(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        guard formulaDepth == element.depth else { return }
        formulaDepth = nil
        translate(element.content, window)
    }

    private func translate(_ content: Range<Int64>, _ window: XMLTagWindow) {
        guard let targets, !content.isEmpty, let changed = window.withBytes(content, targets.translated) ?? nil else {
            return
        }
        patches.append(Patch(range: content, bytes: changed))
    }

    /// The bytes of `range` with the formulas of `patches` in it. A patch lies in the range or outside.
    private func withFormulas(
        _ range: Range<Int64>, _ window: XMLTagWindow, _ body: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        // almost always the last ones, if any
        var first = patches.endIndex
        while first > 0, patches[first - 1].range.lowerBound >= range.lowerBound { first -= 1 }
        let inside = patches[first...].prefix { $0.range.upperBound <= range.upperBound }
        guard !inside.isEmpty else {
            window.withBytes(range, body)
            return
        }
        var bytes: [UInt8] = []
        var from = range.lowerBound
        for patch in inside {
            window.withBytes(from..<patch.range.lowerBound) { bytes.append(contentsOf: $0) }
            bytes += patch.bytes
            from = patch.range.upperBound
        }
        window.withBytes(from..<range.upperBound) { bytes.append(contentsOf: $0) }
        bytes.withUnsafeBufferPointer(body)
    }

    private func takeOther(to offset: Int64, _ window: XMLTagWindow) {
        guard let from = otherEnd, offset > from else { return }
        withFormulas(from..<offset, window) { other.append($0) }
        otherEnd = offset
    }

    /// `range` without `cuts`, which are sorted and inside it.
    private static func take(
        _ range: Range<Int64>, without cuts: [Range<Int64>], _ window: XMLTagWindow, into digest: inout L2Digest
    ) {
        window.withBytes(range) { bytes in
            var from = 0
            for cut in cuts {
                let lower = Int(cut.lowerBound - range.lowerBound)
                if lower > from { digest.append(UnsafeBufferPointer(rebasing: bytes[from..<lower])) }
                from = max(from, Int(cut.upperBound - range.lowerBound))
            }
            if from < bytes.count { digest.append(UnsafeBufferPointer(rebasing: bytes[from...])) }
        }
    }

    /// Scans the start tag; false: its bytes are not what this scanner knows.
    private func scan(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        window.withBytes(tag.range) { L2Tag.scan($0, into: &tagAttributes) } ?? false
    }

    private static func offsets(_ range: Range<Int>, in tag: XMLTagSpan) -> Range<Int64> {
        (tag.start + Int64(range.lowerBound))..<(tag.start + Int64(range.upperBound))
    }

    private func startRoot(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        guard element.name == names.worksheet, tag.start <= Int64(tap.head.count), scan(tag, window) else {
            return false
        }
        if options.readsDeclared { outside.append(Array(tap.head[..<Int(tag.start)])) }
        outsideEnd = tag.start
        window.withBytes(tag.range) { bytes in
            other.append(bytes)
            rootTag = Array(bytes)
            rootName = Array(bytes[L2Tag.name(bytes)])
            for attribute in tagAttributes
            where L2Tag.equals(attribute.value, in: bytes, Self.spacingNamespace)
                && bytes[attribute.name].starts(with: "xmlns:".utf8)
            { spacingPrefixes.append(Array(bytes[attribute.local])) }
        }
        takeOutside(to: tag.end, window)
        updateHold(window)
        return true
    }

    /// The namespace of `x14ac:dyDescent` ([MS-XLSX] 2.3.2).
    private static let spacingNamespace: StaticString =
        "http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac"

    /// A child of the root. nil: refuse. Sets `section` for the children that are read in their own way.
    private func startChild(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> XMLDirective? {
        guard let name = element.name else { return .proceed }
        switch name {
        case names.sheetData:
            guard !hasSheetData, scan(tag, window) else { return nil }
            hasSheetData = true
            section = .sheetData
            forgetSpacingIfRedeclared(window, tag)
            window.withBytes(tag.range) { other.append($0) }
            takeOutside(to: tag.end, window)
            window.hold(from: tag.end)
            if !hasColumns { finishColumns() }
            // Excel shows a missing row 16 points high then, and measures one that is there by its fonts (§2.6)
            if !hasDefaults { rowsAreRedundant = false }
        case names.columns:
            guard !hasColumns, !hasSheetData else { return nil }
            hasColumns = true
            section = .columns
            takeOutside(to: tag.start, window)
            window.hold(from: tag.start)
        case names.dimension:
            guard form.dimension == nil, scan(tag, window), readDimension(tag, window) else { return nil }
            section = .dimension
        case names.formatBlock:
            guard form.formatBlocks.count < Self.blockLimit, scan(tag, window) else { return nil }
            section = .formatting
            takeOutside(to: tag.start, window)
            window.hold(from: tag.start)
            blockRules = 0
            blockRanges = []
            window.withBytes(tag.range) { bytes in
                for attribute in tagAttributes where L2Tag.equals(attribute.name, in: bytes, "sqref") {
                    blockRanges = Array(bytes[attribute.value])
                }
            }
        case names.sheetFormat:
            guard !hasSheetData, !hasColumns, scan(tag, window), readDefaults(tag, window) else { return nil }
        case names.extensions:
            if options.collectsFormatting { captureStart = tag.start }
        default: break
        }
        return .proceed
    }

    private func readDimension(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        guard
            let value = window.withBytes(
                tag.range,
                { bytes in
                    tagAttributes.first { L2Tag.equals($0.name, in: bytes, "ref") }.map {
                        (offsets: Self.offsets($0.value, in: tag), text: Array(bytes[$0.value]))
                    }
                }) ?? nil
        else { return false }
        form.dimension = value.text
        if options.excludesDimension {
            takeOutside(to: value.offsets.lowerBound, window)
            outsideEnd = value.offsets.upperBound
        }
        takeOutside(to: tag.end, window)
        window.hold(from: tag.end)
        return true
    }

    private func readDefaults(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        forgetSpacingIfRedeclared(window, tag)
        hasDefaults = true
        return window.withBytes(tag.range) { bytes in
            for attribute in tagAttributes {
                if isSpacing(attribute, in: bytes) {
                    defaultSpacing = Array(bytes[attribute.value])
                } else if L2Tag.equals(attribute.name, in: bytes, "defaultColWidth") {
                    defaultWidth = Array(bytes[attribute.value])
                } else if L2Tag.equals(attribute.name, in: bytes, "customHeight") {
                    // the height of the rows without cells: Excel measures the others by their fonts
                    if L2Tag.boolean(attribute.value, in: bytes) != false {
                        rowsAreRedundant = false
                        emptyRowsTakeSheetHeight = true
                    }
                } else if L2Tag.equals(attribute.name, in: bytes, "zeroHeight")
                    || L2Tag.equals(attribute.name, in: bytes, "thickTop")
                    || L2Tag.equals(attribute.name, in: bytes, "thickBottom")
                {
                    guard let isOn = L2Tag.boolean(attribute.value, in: bytes) else { return false }
                    if isOn { rowsAreRedundant = false }
                }
            }
            return true
        } ?? false
    }

    private func isSpacing(_ attribute: L2Attribute, in bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard attribute.hasPrefix, L2Tag.equals(attribute.local, in: bytes, "dyDescent") else { return false }
        let prefix = bytes[attribute.name.lowerBound..<(attribute.local.lowerBound - 1)]
        return spacingPrefixes.contains { prefix.elementsEqual($0) }
    }

    /// A namespace declared again below the root could give the prefix another meaning.
    private func forgetSpacingIfRedeclared(_ window: XMLTagWindow, _ tag: XMLTagSpan) {
        window.withBytes(tag.range) { bytes in
            if tagAttributes.contains(where: { bytes[$0.name].starts(with: "xmlns".utf8) }) {
                spacingPrefixes = []
                defaultSpacing = nil
            }
        }
    }

    /// Any element outside the sections: its bytes go to `other`, except the printer settings of `pageSetup`.
    private func startPlain(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        if element.depth == 1 { otherEnd = tag.start }
        _ = startFormula(element, tag, window)
        if let name = element.name {
            switch name {
            case names.pageSetup: return startPageSetup(element, tag, window)
            case names.formatBlock: form.hasNestedFormatting = true
            case names.merge:
                collect(element.attribute(names.reference), into: \.areas)
                collect(element.attribute(names.reference), into: \.merges)
            case names.hyperlink:
                collect(element.attribute(names.reference), into: \.areas)
            case names.validation:
                collect(element.attribute(names.ranges), into: \.inputAreas)
            case names.extendedValidation:
                validationDepth = element.depth
                validationHasRanges = false
            default: break
            }
        } else if validationDepth != nil, rangesStart == nil {
            // `xm:sqref`: its namespace has no name in the format layer
            let isRanges = window.withBytes(tag.range) { bytes in
                L2Tag.equals(L2Tag.local(L2Tag.name(bytes), in: bytes), in: bytes, "sqref")
            }
            if isRanges == true {
                rangesStart = (element.depth, tag.start, tag.end)
            }
        }
        takeOutside(to: tag.end, window)
        takeOther(to: tag.end, window)
        updateHold(window)
        return true
    }

    private func collect(_ text: String?, into list: WritableKeyPath<SheetForm, [CellArea]?>) {
        collect(text.map { Array($0.utf8) }, into: list)
    }

    private func collect(_ text: [UInt8]?, into list: WritableKeyPath<SheetForm, [CellArea]?>) {
        guard let text, let found = L2Reference.areas(text), !found.isEmpty,
            (form[keyPath: list]?.count ?? 0) + found.count <= Self.itemLimit
        else {
            form[keyPath: list] = nil
            return
        }
        form[keyPath: list]?.append(contentsOf: found)
    }

    /// An array formula and a data table are written in one cell and calculated for all of `ref` (ECMA-376 Part 1,
    /// §18.3.1.40): its empty cells are taken for protected, and a formula of a type nobody knows for the same.
    /// Cells of a shared formula have an `f` each, so its `ref` says nothing of the empty ones.
    private func collectRange(of formula: borrowing XMLStartElement) {
        guard formula.attributeCount > 0, let type = formula.attribute(names.type), type != "normal", type != "shared"
        else { return }
        guard let text = formula.attribute(names.reference), let found = L2Reference.areas(Array(text.utf8)),
            found.count == 1, let area = found.first
        else {
            form.areas = nil
            return
        }
        // its own cell has the formula and is content anyway
        let isOwnCell =
            area.firstRow == rowNumber && area.lastRow == rowNumber && area.firstColumn == cellColumn
            && area.lastColumn == cellColumn
        if !isOwnCell { collect(text, into: \.areas) }
    }

    private func startPageSetup(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> Bool {
        takeOutside(to: tag.start, window)
        takeOther(to: tag.start, window)
        var cut: [Range<Int64>] = []
        if let id = element.attribute(names.relationship) {
            guard scan(tag, window) else { return false }
            let ranges =
                window.withBytes(tag.range) { bytes in
                    tagAttributes.filter {
                        $0.hasPrefix && L2Tag.equals($0.local, in: bytes, "id")
                            && bytes[$0.value].elementsEqual(id.utf8)
                    }.map { Self.offsets($0.range, in: tag) }
                } ?? []
            // none: the value is written with references; two: which one is meant is not guessed
            guard ranges.count == 1 else { return false }
            cut = ranges
            form.pageSetupIDs.append(id)
        }
        Self.take(tag.range, without: cut, window, into: &other)
        let isDeclared = form.pageSetupIDs.last.map { id in
            !cut.isEmpty && edit.pageSetupIDs.contains { $0.utf8.elementsEqual(id.utf8) }
        }
        if options.readsDeclared {
            Self.take(tag.range, without: isDeclared == true ? cut : [], window, into: &outside)
        }
        outsideEnd = tag.end
        if otherEnd != nil { otherEnd = tag.end }
        updateHold(window)
        return true
    }

    private func endPlain(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        endFormula(element, window)
        if let ranges = rangesStart, element.depth == ranges.depth {
            rangesStart = nil
            validationHasRanges = true
            collect(window.bytes(ranges.content..<element.contentEnd), into: \.inputAreas)
        }
        if let depth = validationDepth, element.depth == depth {
            validationDepth = nil
            if !validationHasRanges { form.inputAreas = nil }
        }
        takeOutside(to: element.end, window)
        takeOther(to: element.end, window)
        if element.depth == 1 {
            otherEnd = nil
            if captureStart != nil {
                captureStart = nil
                var bytes: [UInt8] = []
                withFormulas(element.range, window) { bytes.append(contentsOf: $0) }
                guard appendFormatting(bytes) else { return false }
            }
        }
        // both digests are past them
        if captureStart == nil { patches.removeAll(keepingCapacity: true) }
        if element.depth == 0 {
            isFinished = hasSheetData
            return hasSheetData
        }
        return true
    }

    private func appendFormatting(_ bytes: [UInt8]) -> Bool {
        guard formattingBytes.count + bytes.count <= Self.formattingLimit else { return false }
        formattingBytes += bytes
        return true
    }

    private func endFormatBlock(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        var digest = L2Digest()
        withFormulas(element.range, window) { digest.append($0) }
        form.formatBlocks.append(
            SheetForm.FormatBlock(digest: digest.finish() ?? [], sqref: blockRanges, rules: blockRules))
        if options.collectsFormatting {
            var bytes: [UInt8] = []
            withFormulas(element.range, window) { bytes.append(contentsOf: $0) }
            guard appendFormatting(bytes) else { return false }
        }
        if options.excludesFormatting { outsideEnd = element.end } else { takeOutside(to: element.end, window) }
        patches.removeAll(keepingCapacity: true)
        return true
    }

    // MARK: columns

    private func startColumn(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        guard scan(tag, window), columnItems.count < L2Reference.lastColumn else { return false }
        return window.withBytes(tag.range) { bytes in
            var first: Int?
            var last: Int?
            var style: Int?
            var styleRange: Range<Int64>?
            var rest: [L2Attribute] = []
            for attribute in tagAttributes {
                if L2Tag.equals(attribute.name, in: bytes, "min") {
                    first = L2Tag.integer(attribute.value, in: bytes)
                } else if L2Tag.equals(attribute.name, in: bytes, "max") {
                    last = L2Tag.integer(attribute.value, in: bytes)
                } else if L2Tag.equals(attribute.name, in: bytes, "style") {
                    guard let index = L2Tag.integer(attribute.value, in: bytes) else { return false }
                    style = index
                    styleRange = Self.offsets(attribute.range, in: tag)
                } else {
                    rest.append(attribute)
                }
            }
            guard let first, let last, first >= 1, first <= last, last <= L2Reference.lastColumn else { return false }
            // overlapping columns have no one style
            if let previous = columnItems.last, previous.last >= first { return false }
            let isDefaultWidth =
                rest.count == 1
                && rest.allSatisfy { attribute in
                    L2Tag.equals(attribute.name, in: bytes, "width")
                        && defaultWidth.map { bytes[attribute.value].elementsEqual($0) } == true
                }
            let hasWidth = rest.contains { L2Tag.equals($0.name, in: bytes, "width") }
            // a column of no width is unlike one without a `col`
            var text: [UInt8] = hasWidth ? [] : [UInt8(ascii: "-")]
            if !isDefaultWidth {
                rest.sort { bytes[$0.name].lexicographicallyPrecedes(bytes[$1.name]) }
                for attribute in rest {
                    text += bytes[attribute.name]
                    text.append(UInt8(ascii: "\""))
                    text += bytes[attribute.value]
                    text.append(UInt8(ascii: "\""))
                }
            }
            columnItems.append(
                ColumnItem(
                    first: first, last: last, style: style, hasOnlyDefaults: text.isEmpty, hasWidth: hasWidth,
                    attributes: text, styleRange: styleRange))
            return true
        } ?? false
    }

    /// RANGE-002 §2.1–2.4 for one `col`.
    private func endColumn(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        guard let item = columnItems.last else { return false }
        guard edit.stripsLines, item.hasWidth, let style = item.style, let styleRange = item.styleRange,
            edit.boundary.maxColumn > 0, item.first > edit.boundary.maxColumn,
            !keptColumns.contains(where: { $0.lowerBound <= item.last && item.first <= $0.upperBound }),
            isBlank(element.content, window)
        else { return true }
        let own = edit.styleClass(style)
        guard own != .max, own == edit.styleClass(0) else { return true }
        // the font of a column raises every row
        guard edit.font(style) != .unknown, edit.font(style) == edit.font(0), styles.baseIsCertain || style == 0
        else { return true }
        form.tally.columns += 1
        if item.hasOnlyDefaults {
            form.tally.removedColumns += 1
            columnCuts.append(element.range)
        } else {
            columnCuts.append(styleRange)
        }
        return true
    }

    private func endColumns(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        // `cols` must not be empty: it goes with its last `col`
        let isEmptied = !columnItems.isEmpty && form.tally.removedColumns == Int64(columnItems.count)
        if !isEmptied, options.readsDeclared { Self.take(element.range, without: columnCuts, window, into: &outside) }
        outsideEnd = element.end
        finishColumns()
        return true
    }

    /// The looks of all columns and their attributes, equal neighbours as one.
    private func finishColumns() {
        var next = 1
        var classes: Set<UInt32> = []
        var fonts: Set<StyleFont> = []
        func add(_ first: Int, _ last: Int, _ style: Int) {
            guard first <= last else { return }
            classes.insert(edit.styleClass(style))
            fonts.insert(edit.font(style))
            let slot = heights.add(columns: last - first + 1, line: styles.line(style))
            baseFont.add(columns: first...last, style: style)
            segments.append(
                ColumnSegment(
                    first: first, last: last, look: styles.look(style), styleClass: edit.styleClass(style),
                    font: edit.font(style), slot: slot))
        }
        for item in columnItems {
            add(next, item.first - 1, 0)
            add(item.first, item.last, item.style ?? 0)
            next = item.last + 1
        }
        add(next, L2Reference.lastColumn, 0)
        rowFallback = classes.count == 1 ? classes.first.flatMap { $0 == .max ? nil : $0 } : nil
        rowFallbackFont = fonts.count == 1 ? fonts.first.flatMap { $0 == .unknown ? nil : $0 } : nil
        let bareHeight = heights.finishColumns() + baseFont.finishColumns()

        var looks = L2Digest()
        var bytes: [UInt8] = []
        for (index, segment) in segments.enumerated()
        where index + 1 == segments.count || segments[index + 1].look != segment.look {
            bytes.removeAll(keepingCapacity: true)
            styles.append(segment.look, to: &bytes)
            looks.append(segment.last)
            looks.append(bytes)
        }
        form.columnLooks = looks.finish() ?? []

        var attributes = L2Digest()
        var index = 0
        while index < columnItems.count {
            let item = columnItems[index]
            var last = item.last
            index += 1
            while index < columnItems.count, columnItems[index].first == last + 1,
                columnItems[index].attributes == item.attributes
            {
                last = columnItems[index].last
                index += 1
            }
            guard !item.attributes.isEmpty else { continue }
            attributes.append(item.first)
            attributes.append(last)
            attributes.append(item.attributes.count)
            attributes.append(item.attributes)
        }
        if !styles.baseIsCertain {
            // the places of a style may be measured by one of the two fonts, those without by the other
            for item in columnItems where item.style ?? 0 != 0 {
                attributes.append(-2)
                attributes.append(item.first)
                attributes.append(item.last)
            }
        }
        if !bareHeight.isEmpty {
            attributes.append(-1)
            attributes.append(bareHeight)
        }
        form.columnAttributes = attributes.finish() ?? []
    }

    // MARK: rows

    private func isBlank(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        range.isEmpty || window.withBytes(range) { $0.allSatisfy(L2Tag.isSpace) } == true
    }

    private func enter(group next: Int?) {
        guard next != group else { return }
        if let group, writesGroup {
            let done = SheetForm.Group(
                content: content.finish(), visibleStyle: visible.finish(), rowAttributes: rowForm.finish(),
                declared: declared.finish())
            if done != SheetForm.Group() { form.groups[group] = done }
        }
        group = next
    }

    private func startRow(_ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        takeOutside(to: tag.start, window)
        window.hold(from: tag.start)
        rowStart = tag.start
        rowTagEnd = tag.end
        rowCuts.removeAll(keepingCapacity: true)
        rowText.removeAll(keepingCapacity: true)
        rowHasStyleAttributes = false
        cellsInRow = 0
        cutsInRow = 0
        foreignInRow = false
        returning = nil
        returningBase = nil
        cellColumn = 0
        var number: Int?
        var style: Int?
        var isCustom = false
        var hasHeight = false
        var isCustomHeight = false
        let isReadable = window.withBytes(tag.range) { bytes in
            guard L2Tag.scan(bytes, into: &tagAttributes) else { return false }
            for attribute in tagAttributes {
                if L2Tag.equals(attribute.name, in: bytes, "r") {
                    number = L2Tag.integer(attribute.value, in: bytes)
                    if number == nil { return false }
                } else if L2Tag.equals(attribute.name, in: bytes, "spans") {
                    continue
                } else if L2Tag.equals(attribute.name, in: bytes, "s") {
                    style = L2Tag.integer(attribute.value, in: bytes)
                    if style == nil { return false }
                    rowHasStyleAttributes = true
                    rowCuts.append(Self.offsets(attribute.range, in: tag))
                } else if L2Tag.equals(attribute.name, in: bytes, "customFormat") {
                    guard let value = L2Tag.boolean(attribute.value, in: bytes) else { return false }
                    isCustom = value
                    rowHasStyleAttributes = true
                    rowCuts.append(Self.offsets(attribute.range, in: tag))
                } else if isSpacing(attribute, in: bytes), let defaultSpacing,
                    bytes[attribute.value].elementsEqual(defaultSpacing)
                {
                    continue
                } else {
                    if L2Tag.equals(attribute.name, in: bytes, "ht") {
                        hasHeight = true
                    } else if L2Tag.equals(attribute.name, in: bytes, "customHeight") {
                        isCustomHeight = L2Tag.boolean(attribute.value, in: bytes) == true
                    }
                    rowText += bytes[attribute.name]
                    rowText.append(UInt8(ascii: "\""))
                    rowText += bytes[attribute.value]
                    rowText.append(UInt8(ascii: "\""))
                }
            }
            return true
        }
        guard isReadable == true else { return false }
        let position = number ?? rowNumber + 1
        guard position > rowNumber, position <= L2Reference.lastRow else { return false }
        rowNumber = position
        currentRow = position
        let block = (position - 1) / SheetForm.blockRows
        if let detailed = options.detailedBlocks {
            enter(group: position)
            writesGroup = detailed.contains(block)
        } else {
            enter(group: block)
        }

        rowStyle = isCustom ? style ?? 0 : nil
        rowLook = rowStyle.map(styles.look)
        rowClass = rowStyle.map(edit.styleClass) ?? .max
        heightIsFixed = hasHeight && isCustomHeight
        heights.startRow(isFixed: heightIsFixed, line: rowStyle.map(styles.line))
        baseFont.startRow(style: rowStyle)
        heldFonts.removeAll(keepingCapacity: true)
        heldAlike.removeAll(keepingCapacity: true)
        if let rowStyle { hold(edit.font(rowStyle), isEmpty: true) }
        if edit.removesCells { keepCells.move(to: position) }
        merges.move(to: position)
        // RANGE-002 §2.1–2.3
        rowIsStripped = false
        if edit.stripsLines, edit.boundary.maxRow > 0, position > edit.boundary.maxRow {
            keepLines.move(to: position)
            rowIsStripped =
                rowStyle != nil && rowClass != .max && rowClass == rowFallback && keepLines.isEmpty
                && (heightIsFixed || rowStyle.map(edit.font) == rowFallbackFont && styles.baseIsCertain)
        }
        if rowIsStripped { form.tally.styledRows += 1 } else { rowCuts.removeAll(keepingCapacity: true) }

        segment = 0
        nextColumn = 1
        run = nil
        rowHasRuns = false
        return true
    }

    private func startCell(_ element: borrowing XMLStartElement) -> Bool {
        var known = 0
        isNumbered = true
        switch element.cellAddress(names.address) {
        case .absent:
            cellColumn += 1
            isNumbered = false
        case .invalid: return false
        case .value(let address):
            guard address.row == rowNumber, address.column > cellColumn else { return false }
            cellColumn = address.column
            known += 1
        }
        guard cellColumn <= L2Reference.lastColumn else { return false }
        switch element.integer(names.style) {
        case .absent: cellStyle = 0
        case .invalid: return false
        case .value(let index):
            cellStyle = index
            known += 1
        }
        cellKind = .plain
        if element.attributeCount > known {
            if element.hasAttribute(names.type) { known += 1 }
            if element.attributeCount > known {
                cellKind =
                    element.hasAttribute(names.cellMetadata) || element.hasAttribute(names.valueMetadata)
                    ? .content : .other
            }
        }
        return true
    }

    private func appendContent(column: Int, _ bytes: UnsafeBufferPointer<UInt8>) {
        guard writesGroup else { return }
        content.append(rowNumber)
        content.append(column)
        content.append(bytes.count)
        content.append(bytes)
    }

    private func endCell(_ element: XMLElementSpan, _ window: XMLTagWindow) {
        cellsInRow += 1
        if cellKind == .plain, !isBlank(element.content, window) { cellKind = .other }
        show(cellColumn, look: styles.look(cellStyle))
        cellIsAside = !heightIsFixed && isLeftOut()
        heights.add(
            cell: styles.line(cellStyle), isAside: cellIsAside, isEmpty: cellKind == .plain,
            slot: segments[segment].slot)
        if cellKind == .content {
            form.boundary = DataBoundary(
                maxRow: rowNumber, maxColumn: max(form.boundary.maxColumn, cellColumn))
        }
        if cellKind != .plain {
            withFormulas(element.range, window) { appendContent(column: cellColumn, $0) }
        } else if edit.removesCells, goes() {
            form.tally.cells += 1
            baseFont.add(cell: cellStyle, in: cellColumn, isMeasured: !cellIsAside, isLeft: false)
            if cutsInRow == 0 { cutColumns = cellColumn...cellColumn }
            cutColumns = cutColumns.lowerBound...cellColumn
            considerReturning(element.range, isNumbered: isNumbered)
            if !heightIsFixed, !cellIsAside, isNumbered || cutsInRow == 0, case let size = baseFont.size(cellStyle),
                size > returningBase.map({ baseFont.size($0.style) }) ?? -1
            {
                returningBase = ReturningCell(
                    cell: element.range, column: cellColumn, style: cellStyle, isAside: false, holdsRow: true, size: 0)
            }
            cutsInRow += 1
            if let last = rowCuts.last, last.upperBound == element.start {
                rowCuts[rowCuts.count - 1] = last.lowerBound..<element.end
            } else {
                rowCuts.append(element.range)
            }
            return
        }
        baseFont.add(cell: cellStyle, in: cellColumn, isMeasured: !cellIsAside, isLeft: true)
        if !heightIsFixed, !cellIsAside, edit.removesCells {
            // as the plan does: the cells inside the data are not looked at
            let isPast = rowNumber > edit.boundary.maxRow || cellColumn > edit.boundary.maxColumn
            hold(edit.font(cellStyle), isEmpty: isPast && cellKind == .plain)
        }
        stay(in: cellColumn)
    }

    /// The copy has a cell of the current row there.
    private func stay(in column: Int) {
        let old = form.cells
        form.cells = CellArea(
            firstRow: old?.firstRow ?? rowNumber, firstColumn: min(old?.firstColumn ?? column, column),
            lastRow: rowNumber, lastColumn: max(old?.lastColumn ?? column, column))
    }

    /// §2.3a: Excel does not measure the row by a cell merged with one of another row. `L2Styles.holds` says the same
    /// of a style.
    private func isLeftOut() -> Bool { merges.covers(cellColumn) }

    /// RANGE-001 §2.2 for an empty plain cell; `show` has moved `segment` to its column.
    private func goes() -> Bool {
        // §2.1: a sheet without data is cleared by an operation of its own, and by nothing else
        guard edit.clearsSheetWithoutData == (edit.boundary.maxRow == 0) else { return false }
        guard rowNumber > edit.boundary.maxRow || cellColumn > edit.boundary.maxColumn else { return false }
        if keepCells.covers(cellColumn) { return false }
        let fallback = rowStyle != nil ? rowClass : segments[segment].styleClass
        guard fallback != .max, edit.styleClass(cellStyle) == fallback else { return false }
        // §2.3a: the row stays as high
        if heightIsFixed { return true }
        let own = edit.font(cellStyle)
        let behind = rowStyle.map(edit.font) ?? segments[segment].font
        return own != .unknown && own == behind || holds(own) && holds(behind)
    }

    private func hold(_ font: StyleFont, isEmpty: Bool) {
        guard font != .unknown, !holds(font) else { return }
        if font.manner != 0 {
            if isEmpty, heldAlike.count < Self.heldFontLimit { heldAlike.insert(font) }
            return
        }
        heldFonts.removeAll { $0.face == font.face }
        if heldFonts.count < Self.heldFontLimit { heldFonts.append(font) }
    }

    private func holds(_ font: StyleFont) -> Bool {
        font == .quiet || font.isLower || heldAlike.contains(font)
            || heldFonts.contains { $0.face == font.face && $0.size >= font.size && font != .unknown }
    }

    /// §2.3a: the first of the cells with the largest font among those the row is measured by. One without an address
    /// would change its place, but for the first.
    private func considerReturning(_ cell: Range<Int64>, isNumbered: Bool) {
        guard emptyRowsTakeSheetHeight, !heightIsFixed, isNumbered || cellsInRow == 1 else { return }
        let font = edit.font(cellStyle)
        let holdsRow = !cellIsAside && font.manner == 0
        let size = holdsRow && !font.isLower ? font.size : 0
        if let old = returning, old.holdsRow || !holdsRow, old.holdsRow != holdsRow || old.size >= size { return }
        returning = ReturningCell(
            cell: cell, column: cellColumn, style: cellStyle, isAside: cellIsAside, holdsRow: holdsRow, size: size)
    }

    /// §2.3a: the height of a row nobody has set depends on whether it has cells; without them the style of the row
    /// may count.
    private func keepMeasuredRow() {
        guard emptyRowsTakeSheetHeight, !heightIsFixed else { return }
        if writesGroup, cellsInRow > 0 || rowStyle != nil {
            rowForm.append(-2)
            rowForm.append(rowNumber)
            rowForm.append(cellsInRow > 0 ? 1 : 2)
        }
        if cellsInRow == 0 {
            if rowIsStripped { form.tally.styledRows -= 1 }
            rowIsStripped = false
            rowCuts.removeAll(keepingCapacity: true)
        } else if cutsInRow == cellsInRow, let returning {
            leave(returning)
            if returning.cell == returningBase?.cell { returningBase = nil }
        }
    }

    private func leave(_ one: ReturningCell) {
        cutsInRow -= 1
        form.tally.cells -= 1
        if let index = rowCuts.firstIndex(where: { $0.contains(one.cell.lowerBound) }) {
            let cut = rowCuts[index]
            let rest = [cut.lowerBound..<one.cell.lowerBound, one.cell.upperBound..<cut.upperBound]
            rowCuts.replaceSubrange(index...index, with: rest.filter { !$0.isEmpty })
        }
        baseFont.leave(cell: one.style, in: one.column, isMeasured: !one.isAside)
        stay(in: one.column)
    }

    /// §2.3a: a row all of whose places have fonts below the base font, or others, is as high as they are. If without
    /// its cells the edit would leave it another height, it leaves one that makes up for them, or if none does, all.
    private func keepBaseFont() {
        guard cutsInRow > 0, !heightIsFixed, !baseFont.isLeftAsItIs else { return }
        if let returningBase {
            leave(returningBase)
            if baseFont.isLeftAsItIs { return }
        }
        form.tally.cells -= Int64(cutsInRow)
        cutsInRow = 0
        // what is cut of the tag stands before the cells
        rowCuts.removeAll { $0.lowerBound >= rowTagEnd }
        stay(in: cutColumns.lowerBound)
        stay(in: cutColumns.upperBound)
    }

    /// The fonts Excel measures the row by, if they are not those of a row without an element.
    private func writeHeight() {
        guard writesGroup, !heightIsFixed else { return }
        if rowStyle != nil, !styles.baseIsCertain {
            // the row may be measured by the Normal style without it, and by `cellXfs[0]` with it
            rowForm.append(-3)
            rowForm.append(rowNumber)
        }
        let height = heights.endRow() + baseFont.endRow()
        guard !height.isEmpty else { return }
        rowForm.append(-1)
        rowForm.append(rowNumber)
        rowForm.append(height.count)
        rowForm.append(height)
    }

    // MARK: what a row shows

    private func show(_ column: Int, look: L2Styles.Look) {
        showGap(to: column - 1)
        while segments[segment].last < column { segment += 1 }
        if segments[segment].look != look { extendRun(column, column, look) }
        nextColumn = column + 1
    }

    /// The places from `nextColumn` to `last` have no cell: the row's look, or the columns' own.
    private func showGap(to last: Int) {
        guard let rowLook, nextColumn <= last else { return }
        while true {
            while segments[segment].last < nextColumn { segment += 1 }
            let end = min(last, segments[segment].last)
            if segments[segment].look != rowLook { extendRun(nextColumn, end, rowLook) }
            nextColumn = end + 1
            if nextColumn > last { return }
        }
    }

    private func extendRun(_ first: Int, _ last: Int, _ look: L2Styles.Look) {
        if let run, run.look == look, run.last + 1 == first {
            self.run = (run.first, last, look)
            return
        }
        writeRun()
        run = (first, last, look)
    }

    private func writeRun() {
        guard let run, writesGroup else { return }
        if !rowHasRuns {
            rowHasRuns = true
            visible.append(0)
            visible.append(rowNumber)
        }
        var bytes: [UInt8] = []
        styles.append(run.look, to: &bytes)
        visible.append(run.first)
        visible.append(run.last)
        visible.append(bytes)
    }

    private func endRow(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        showGap(to: L2Reference.lastColumn)
        writeRun()
        if writesGroup, !rowText.isEmpty || !rowsAreRedundant {
            rowForm.append(rowNumber)
            rowForm.append(rowText.count)
            rowForm.append(rowText)
        }
        writeHeight()
        keepMeasuredRow()
        keepBaseFont()
        var isRemoved = false
        if cutsInRow > 0 || rowIsStripped, cutsInRow == cellsInRow, !foreignInRow, rowText.isEmpty, rowsAreRedundant,
            isBlankBetweenCuts(element.content, window)
        {
            // RANGE-001 §2.6, RANGE-002 §2.4: what is left of the row says nothing
            isRemoved = rowIsStripped || !rowHasStyleAttributes
            if cutsInRow > 0, !rowHasStyleAttributes { form.tally.rowsOfCells += 1 }
            if rowIsStripped, cellsInRow == 0 { form.tally.rowsOfStyles += 1 }
            if isRemoved { form.tally.rowsOfBoth += 1 }
        }
        if !isRemoved, writesGroup, options.readsDeclared {
            // only a sheet of the plan has cuts, and only the copy has other numbers
            if rowCuts.isEmpty {
                withFormulas(element.range, window) { declared.append($0) }
            } else {
                Self.take(element.range, without: rowCuts, window, into: &declared)
            }
        }
        patches.removeAll(keepingCapacity: true)
        outsideEnd = element.end
        window.hold(from: element.end)
        return true
    }

    /// No comment or text stays where the cells were.
    private func isBlankBetweenCuts(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        var from = range.lowerBound
        for cut in rowCuts where cut.lowerBound >= range.lowerBound {
            guard isBlank(from..<cut.lowerBound, window) else { return false }
            from = cut.upperBound
        }
        return isBlank(from..<range.upperBound, window)
    }
}
