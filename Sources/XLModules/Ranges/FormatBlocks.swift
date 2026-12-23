// The range operations and the check of the copy (L2, V-03): a sheet L2 cannot read must not be offered, or the whole
// copy is refused. L2 reads raw bytes and is stricter than pass 1; what it asks for is written here a second time, from
// design 3.2, section 5, because the two must not share code. Being stricter than L2 is allowed, less strict is not.

import XLCore
import XLPackage

/// Whether the sheets RANGE-003 wants to edit can be written and then checked. Reads only.
enum FormatBlockCheck {
    /// Of L2 (`SheetFormReader`), and of its window over the source.
    fileprivate static let maxBytes: Int64 = 64 << 20
    fileprivate static let maxBlocks = 200_000
    fileprivate static let maxHead: Int64 = 64 << 10
    fileprivate static let maxTail: Int64 = 4 << 10

    /// - Throws: `CancellationError` only; a part that cannot be read does not pass.
    static func passes(
        _ part: PartName, edits: [FormatBlockEdit], related: KeepAreas, of package: any ReadOnlyPackage,
        context: AnalysisContext
    ) throws -> Bool {
        // the sign of a table, a pivot table or comments nobody could read
        guard !related.pivotPrioritiesUnknown, !related.areas.contains(where: { $0.area == KeepAreas.wholeSheet }),
            let size = context.index.entry(for: part)?.uncompressedSize
        else { return false }
        let limits = context.limits
        do {
            guard try pivotTablesPass(of: part, in: package, context: context),
                try SheetFrameCheck.passes(package.stream(part), limits: limits)
            else { return false }
            let handler = SheetMarkupHandler(size: size)
            let summary = try XMLTagWalk.run(
                handler, over: package.stream(part), vocabulary: SheetMarkupHandler.vocabulary,
                tracked: SheetMarkupHandler.elements, detailed: SheetMarkupHandler.detailed, limits: limits)
            guard !summary.stoppedEarly, handler.isComplete else { return false }
            // what the write itself refuses: a comment between rules that go, too much text
            let cut = try SheetCutter.locate(SheetEdit(formats: edits), in: package.stream(part), limits: limits)
            return handler.formattingBytes + max(0, cut.formats.sizeChange) <= maxBytes
        } catch SpliceError.cancelled, SheetCutError.splice(.cancelled) {
            throw CancellationError()
        } catch is SpliceError {
            return false
        } catch is SheetCutError {
            return false
        } catch is PartReadError {
            return false
        }
    }

    /// Every rule a pivot table of the sheet names has a priority: `KeepAreas` passes over one that has none.
    static func pivotTablesPass(
        of sheet: PartName, in package: any ReadOnlyPackage, context: AnalysisContext
    ) throws -> Bool {
        for relationship in context.graph.relationships(from: sheet) {
            guard case .part(let part) = relationship.target else {
                if relationship.kind.rawValue == "pivotTable" { return false }
                continue
            }
            guard try KeepAreas.isPivotTable(relationship, part, package, context.limits) else { continue }
            let handler = PivotPriorityHandler()
            _ = try readXML(
                package.stream(part), vocabulary: PivotPriorityHandler.vocabulary, limits: context.limits,
                handler: handler)
            if !handler.isSound { return false }
        }
        return true
    }

    /// Styles L2 cannot read, and why.
    struct UnreadableStyles: Sendable, Equatable {
        enum Reason: String, Sendable {
            /// Not UTF-8. The module reads such styles, L2 does not: it compares bytes.
            case unsupportedEncoding
            case malformed
            /// Several relationships of the workbook lead to styles, be it to the same part.
            case repeatedRelationship
            case partMissing
        }

        let part: PartName
        let reason: Reason

        /// The finding of A-05 for a part it could not read.
        var finding: Finding {
            FindingFactory(module: RangeAnalyzer().id).partUnreadable(part, literal: reason.rawValue)
        }
    }

    private static let stylesKey = MemoKey<UnreadableStyles?>("RANGE.unreadableStyles")

    /// The styles L2 cannot read leave it without an answer for every sheet of the workbook: no operation on ranges
    /// may be offered then. Worked out once per `context`.
    ///
    /// - Returns: nil: all is well, or there are no styles.
    /// - Throws: `CancellationError` only.
    static func unreadableStyles(
        of package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> UnreadableStyles? {
        do {
            return try await context.memo.value(for: stylesKey) {
                try readStyles(of: package, context: context)
            }
        } catch is AnalysisMemoError {
            // nothing is kept then, but the answer is still needed
            return try readStyles(of: package, context: context)
        }
    }

    private static func readStyles(
        of package: any ReadOnlyPackage, context: AnalysisContext
    ) throws -> UnreadableStyles? {
        guard let workbook = context.format.mainPart else { return nil }
        let found = context.graph.relationships(from: workbook).filter { $0.kind.rawValue == "styles" }
        guard let first = found.first else { return nil }
        let rels = context.index.entry(for: workbook.relationshipsPart)?.part ?? workbook.relationshipsPart
        guard found.count == 1 else { return UnreadableStyles(part: rels, reason: .repeatedRelationship) }
        guard case .part(let part) = first.target else { return UnreadableStyles(part: rels, reason: .partMissing) }
        let handler = StylesMarkupHandler()
        do {
            let summary = try XMLTagWalk.run(
                handler, over: package.stream(part), vocabulary: StylesMarkupHandler.vocabulary,
                tracked: StylesMarkupHandler.elements, limits: context.limits)
            return summary.stoppedEarly ? UnreadableStyles(part: part, reason: .malformed) : nil
        } catch SpliceError.cancelled {
            throw CancellationError()
        } catch SpliceError.unsupportedEncoding {
            return UnreadableStyles(part: part, reason: .unsupportedEncoding)
        } catch is SpliceError {
            return UnreadableStyles(part: part, reason: .malformed)
        } catch is PartReadError {
            return UnreadableStyles(part: part, reason: .malformed)
        }
    }

    /// As L2 reads a number, but without the spaces it lets pass.
    fileprivate static func isNumber(_ text: String) -> Bool {
        (1...10).contains(text.utf8.count) && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// A character reference: L2 compares and reads the bytes as they are written.
    fileprivate static func hasReference(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        window.withBytes(range) { $0.contains(UInt8(ascii: "&")) } ?? true
    }

    /// Tags and text only: "<" stands nowhere else, so "<!" and "<?" are a comment, CDATA or an instruction.
    fileprivate static func isPlain(_ range: Range<Int64>, _ window: XMLTagWindow) -> Bool {
        window.withBytes(range) { bytes in
            !zip(bytes, bytes.dropFirst()).contains {
                $0 == UInt8(ascii: "<") && ($1 == UInt8(ascii: "!") || $1 == UInt8(ascii: "?"))
            }
        } ?? false
    }
}

private final class PivotPriorityHandler: XMLEventHandler {
    private static let format = XMLName(.spreadsheetML, "conditionalFormat")
    private static let priority = XMLName(nil, "priority")
    static let vocabulary = XMLVocabulary([format, priority])

    private(set) var isSound = true

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, element.name == Self.vocabulary.id(of: Self.format) else { return .proceed }
        let text = Self.vocabulary.id(of: Self.priority).flatMap { element.attribute($0) }
        isSound = text.map(FormatBlockCheck.isNumber) ?? false
        return isSound ? .proceed : .stop
    }
}

/// The sheet itself. Stops at the first thing L2 refuses.
private final class SheetMarkupHandler: XMLTagHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let rowName = main("row")
    private static let ruleName = main("cfRule")
    private static let pageSetupName = main("pageSetup")
    private static let blockName = main("conditionalFormatting")
    private static let extendedBlockName = XMLName(.spreadsheetML2009, "conditionalFormatting")
    private static let extendedRuleName = XMLName(.spreadsheetML2009, "cfRule")
    static let elements =
        ["worksheet", "sheetData", "cols", "col", "dimension", "sheetFormatPr", "extLst", "formula"].map(main)
        + [rowName, ruleName, pageSetupName, blockName, extendedBlockName, extendedRuleName]
    static let detailed = [ruleName, pageSetupName, extendedRuleName]
    private static let relationshipName = XMLName(.officeRelationships, "id")
    static let vocabulary = XMLVocabulary(
        elements + ["r", "s", "min", "max", "style", "sqref", "priority"].map { XMLName(nil, $0) } + [relationshipName])

    private let worksheet = vocabulary.id(of: main("worksheet"))
    private let sheetData = vocabulary.id(of: main("sheetData"))
    private let columns = vocabulary.id(of: main("cols"))
    private let column = vocabulary.id(of: main("col"))
    private let dimension = vocabulary.id(of: main("dimension"))
    private let defaults = vocabulary.id(of: main("sheetFormatPr"))
    private let extensions = vocabulary.id(of: main("extLst"))
    private let formula = vocabulary.id(of: main("formula"))
    private let row = vocabulary.id(of: rowName)
    private let rule = vocabulary.id(of: ruleName)
    private let pageSetup = vocabulary.id(of: pageSetupName)
    private let block = vocabulary.id(of: blockName)
    private let extendedBlock = vocabulary.id(of: extendedBlockName)
    private let extendedRule = vocabulary.id(of: extendedRuleName)
    private let relationship = vocabulary.id(of: relationshipName)
    private let priority = vocabulary.id(of: XMLName(nil, "priority"))
    private let sqref = vocabulary.id(of: XMLName(nil, "sqref"))
    private let rowNumbers = ["r", "s"].map { vocabulary.id(of: XMLName(nil, $0)) }
    private let columnNumbers = ["min", "max", "style"].map { vocabulary.id(of: XMLName(nil, $0)) }

    private let size: Int64
    /// The children of the root that may be there once.
    private var seen: Set<XMLNameID> = []
    private var blocks = 0
    private enum Section { case plain, sheetData, columns, dimension, extensions }
    private var section = Section.plain
    /// The open `conditionalFormatting`.
    private var open: (depth: Int, isExtended: Bool, ranges: Int)?
    private(set) var formattingBytes: Int64 = 0
    private(set) var isComplete = false

    init(size: Int64) {
        self.size = size
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch section {
        case .sheetData:
            // pass 1 has read the rows and cells: only what it cannot see in decoded values is left
            guard element.depth == 2, element.name == row else { return .skipChildren }
            return numbersPass(rowNumbers, of: element) && !FormatBlockCheck.hasReference(tag.range, window)
                ? .skipChildren : .stop
        case .columns:
            guard element.depth == 2, element.name == column, numbersPass(columnNumbers, of: element),
                !FormatBlockCheck.hasReference(tag.range, window)
            else { return .stop }
            return .skipChildren
        case .dimension: return .stop
        case .plain, .extensions: break
        }
        if open != nil { return startInBlock(element, tag, window) }
        if element.depth == 0 {
            return element.name == worksheet && tag.start <= FormatBlockCheck.maxHead ? .proceed : .stop
        }
        guard let name = element.name else { return .proceed }
        if element.depth == 1, !startChild(name, tag, window) { return .stop }
        if name == block {
            // elsewhere pass 1 has refused it
            guard element.depth == 1, let sqref, let text = element.attribute(sqref),
                text.utf8.allSatisfy({ $0 < 0x80 }), SheetRangeText.areas(text) != nil,
                !FormatBlockCheck.hasReference(tag.range, window)
            else { return .stop }
            blocks += 1
            guard blocks <= FormatBlockCheck.maxBlocks else { return .stop }
            open = (element.depth, false, 1)
            window.hold(from: tag.start)
        } else if name == extendedBlock, section == .extensions {
            open = (element.depth, true, 0)
            window.hold(from: tag.start)
        } else if name == pageSetup, let relationship, element.hasAttribute(relationship) {
            // two attributes with this value fail the walk
            guard let id = window.attribute(relationship, of: element, tag),
                !FormatBlockCheck.hasReference(id.value, window)
            else { return .stop }
        }
        return .proceed
    }

    /// False: something is there twice, or not where it belongs.
    private func startChild(_ name: XMLNameID, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> Bool {
        func has(_ name: XMLNameID?) -> Bool { name.map(seen.contains) ?? false }
        switch name {
        case sheetData:
            section = .sheetData
            return seen.insert(name).inserted
        case columns:
            section = .columns
            return !has(sheetData) && seen.insert(name).inserted
        case dimension:
            section = .dimension
            return seen.insert(name).inserted
        case defaults:
            return !has(sheetData) && !has(columns) && !FormatBlockCheck.hasReference(tag.range, window)
        case extensions: section = .extensions
        default: break
        }
        return true
    }

    private func numbersPass(_ names: [XMLNameID?], of element: borrowing XMLStartElement) -> Bool {
        for name in names {
            if let name, let text = element.attribute(name), !FormatBlockCheck.isNumber(text) { return false }
        }
        return true
    }

    private func startInBlock(
        _ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow
    ) -> XMLDirective {
        guard let open, element.depth == open.depth + 1, let name = element.name,
            name == rule || name == extendedRule
        else { return .proceed }
        guard let priority, let text = element.attribute(priority) else { return open.isExtended ? .proceed : .stop }
        guard FormatBlockCheck.isNumber(text), let value = window.attribute(priority, of: element, tag),
            !FormatBlockCheck.hasReference(value.value, window)
        else { return .stop }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if let open {
            guard endInBlock(name, element, open, window) else { return .stop }
            guard element.depth == open.depth else { return .proceed }
        }
        switch element.depth {
        case 0:
            isComplete = seen.contains { $0 == sheetData } && size - element.end <= FormatBlockCheck.maxTail
        case 1:
            section = .plain
            if name == block || name == extensions { formattingBytes += element.end - element.start }
            guard formattingBytes <= FormatBlockCheck.maxBytes else { return .stop }
            if name == columns { return fits(element) }
        case 2 where section == .sheetData: return fits(element)
        default: break
        }
        return .proceed
    }

    /// L2 holds a row, and `cols`, whole; half of its window is left for what it reads ahead.
    private func fits(_ element: XMLElementSpan) -> XMLDirective {
        element.end - element.start <= FormatBlockCheck.maxBytes / 2 ? .proceed : .stop
    }

    private func endInBlock(
        _ name: XMLNameID?, _ element: XMLElementSpan, _ open: (depth: Int, isExtended: Bool, ranges: Int),
        _ window: XMLTagWindow
    ) -> Bool {
        switch element.depth {
        case open.depth:
            window.release()
            self.open = nil
            return open.ranges == 1
        case open.depth + 1:
            if let name, name == rule || name == extendedRule { return true }
            if open.isExtended, Self.isRanges(element, window) {
                self.open?.ranges += 1
                return window.withBytes(element.content) { bytes in
                    bytes.allSatisfy { $0 < 0x80 && $0 != UInt8(ascii: "&") }
                        && SheetRangeText.areas(String(decoding: bytes, as: UTF8.self)) != nil
                } ?? false
            }
            return FormatBlockCheck.isPlain(element.range, window)
        case open.depth + 2 where !open.isExtended && name != formula:
            return FormatBlockCheck.isPlain(element.range, window)
        default: return true
        }
    }

    /// `xm:sqref`: its namespace has no name in the format layer.
    private static func isRanges(_ element: XMLElementSpan, _ window: XMLTagWindow) -> Bool {
        window.withBytes(element.startTag) { bytes in
            let name = bytes.dropFirst().prefix { ![0x20, 0x09, 0x0A, 0x0D, 0x2F, 0x3E].contains($0) }
            let local = name.lastIndex(of: UInt8(ascii: ":")).map { name[($0 + 1)...] } ?? name
            return local.elementsEqual("sqref".utf8)
        } ?? false
    }
}

/// `styles.xml`: the collections once each and with nothing but their items, the formats of rules plain.
private final class StylesMarkupHandler: XMLTagHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let items = ["fills": "fill", "borders": "border", "cellXfs": "xf", "dxfs": "dxf"]
    static let elements = (["styleSheet"] + items.keys + items.values).map(main)
    static let vocabulary = XMLVocabulary(elements)
    private static let maxItems = 1_000_000

    private let root = vocabulary.id(of: main("styleSheet"))
    private let format = vocabulary.id(of: main("dxf"))
    private let itemOf: [XMLNameID: XMLNameID]
    private var seen: Set<XMLNameID> = []
    private var item: XMLNameID?
    private var count = 0

    init() {
        var found: [XMLNameID: XMLNameID] = [:]
        for (list, item) in Self.items {
            if let list = Self.vocabulary.id(of: Self.main(list)) {
                found[list] = Self.vocabulary.id(of: Self.main(item))
            }
        }
        itemOf = found
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        switch element.depth {
        case 0: return element.name == root ? .proceed : .stop
        case 1:
            guard let name = element.name, let item = itemOf[name] else { return .skipChildren }
            self.item = item
            count = 0
            return seen.insert(name).inserted ? .proceed : .stop
        default:
            count += 1
            guard element.name == item, count <= Self.maxItems else { return .stop }
            if item == format { window.hold(from: tag.start) }
            return .skipChildren
        }
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        guard element.depth == 2, item == format, name == format else { return .proceed }
        defer { window.release() }
        return FormatBlockCheck.isPlain(element.range, window) ? .proceed : .stop
    }
}
