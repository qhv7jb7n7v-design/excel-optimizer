import XLPackage

// Content fixes as bytes: the places of a `ContentPlan` → the patches of each part (ADR-0015, design 7.1, Т9).
//
// One pass over a part finds everything; the source is compared with what the plan says of it on the way: the name and
// the number of every step, the cell, its fields, the children a new order names. Whatever differs refuses the plan
// before a byte is written, and names the fix. Bytes outside the edited tags and texts are copied as they are.
//
// A changed start tag is written anew from its own bytes: attributes that stay keep their quotes and white space, a new
// one goes to the end. Texts are escaped for XML only: what Excel itself escapes (`_x000D_`) is the module's.
//
// Children in a new order: as many bytes as possible stay where they are, the others are cut and put in elsewhere, with
// the edits below them applied. Only then is the part read a second time, to pick up the moved bytes.

/// The patches of every edited part, found before the write.
struct ContentCuts: Sendable {
    let parts: [PartName: SplicePatchList]
    /// Go as a whole: the calculation chain.
    let removed: [PartName]
}

enum ContentCutError: Error, Sendable, Equatable {
    case splice(SpliceError)
    /// nil: an edit of the core's own.
    case fix(FixID?, ContentError.FixProblem)
    /// More to move than may be held in memory, or too many patches.
    case tooLarge
}

enum ContentCutter {
    /// How many bytes a new order of children may move within one part.
    static let maximumMove: Int64 = 64 << 20

    /// Refuses the plan as a whole; nothing is written yet.
    static func locate(
        _ plan: ContentPlan, in package: ZipPackage, limits: ReadLimits
    ) throws(ContentError) -> ContentCuts {
        var parts: [PartName: SplicePatchList] = [:]
        for part in plan.parts {
            do throws(ContentCutError) {
                parts[part.part] = try locate(part.edits, limits: limits) { () throws(PartReadError) in
                    try package.stream(part.part)
                }
            } catch {
                switch error {
                case .splice(.cancelled): throw .cancelled
                case .splice(let splice): throw .execution(PartTransformer.map(splice, part: part.part))
                case .fix(let fix?, let problem): throw .invalidFix(fix, problem)
                case .fix(nil, _), .tooLarge: throw .proposalFailed(part.part)
                }
            }
        }
        return ContentCuts(parts: parts, removed: plan.removedParts)
    }

    /// `edits` as `ContentPartPlan` keeps them. `open` gives the part from its beginning, twice at most.
    static func locate(
        _ edits: [PlannedContentEdit], limits: ReadLimits, maximumMove: Int64 = Self.maximumMove,
        open: () throws(PartReadError) -> any ByteSource
    ) throws(ContentCutError) -> SplicePatchList {
        let locator = ContentLocator(edits)
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                locator, over: try opened(open), vocabulary: ContentLocator.vocabulary, limits: limits)
        } catch {
            throw .splice(error)
        }
        if let failure = locator.failure { throw failure }
        try locator.finish()

        var moves = ContentMoves(patches: locator.patches, orders: locator.orders)
        let ranges = try moves.rangesToRead(maximum: maximumMove)
        if !ranges.isEmpty {
            do throws(SpliceError) {
                moves.moved = try ContentMoves.read(ranges, from: try opened(open))
            } catch {
                throw .splice(error)
            }
        }
        var list = SplicePatchList()
        for patch in try moves.resolved() {
            do throws(SplicePatchError) {
                try list.add(patch)
            } catch {
                throw error == .tooMany ? .tooLarge : .splice(.overlap)
            }
        }
        return list
    }

    private static func opened(
        _ open: () throws(PartReadError) -> any ByteSource
    ) throws(SpliceError) -> any ByteSource {
        do throws(PartReadError) {
            return try open()
        } catch {
            throw .read(error)
        }
    }
}

// MARK: - A start tag

/// The bytes of a start tag, taken apart. libxml2 has read the tag already, so only its form is assumed here.
private struct SourceTag {
    struct Attribute {
        let prefix, local: ArraySlice<UInt8>
        /// With the white space before the name.
        let all: Range<Int>
        let value: Range<Int>
    }

    let bytes: [UInt8]
    let name, prefix, local: ArraySlice<UInt8>
    let attributes: [Attribute]
    /// Where the last attribute, or the name, ends; then white space and the ">" or "/>".
    let headEnd: Int

    init?(_ bytes: [UInt8]) {
        func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }
        func split(_ name: ArraySlice<UInt8>) -> (ArraySlice<UInt8>, ArraySlice<UInt8>) {
            guard let colon = name.firstIndex(of: UInt8(ascii: ":")) else { return ([], name) }
            return (name[..<colon], name[(colon + 1)...])
        }
        guard bytes.first == UInt8(ascii: "<"), bytes.last == UInt8(ascii: ">") else { return nil }
        var index = 1
        func nextName() -> ArraySlice<UInt8> {
            let start = index
            while index < bytes.count, !isSpace(bytes[index]), !"=/>".utf8.contains(bytes[index]) { index += 1 }
            return bytes[start..<index]
        }
        func skipSpace() { while index < bytes.count, isSpace(bytes[index]) { index += 1 } }
        self.name = nextName()
        (prefix, local) = split(self.name)
        guard !local.isEmpty else { return nil }
        var attributes: [Attribute] = []
        var headEnd = index
        while true {
            skipSpace()
            guard index < bytes.count else { return nil }
            if bytes[index] == UInt8(ascii: "/") || bytes[index] == UInt8(ascii: ">") { break }
            let (prefix, local) = split(nextName())
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { return nil }
            index += 1
            skipSpace()
            guard index < bytes.count, let end = bytes[(index + 1)...].firstIndex(of: bytes[index]) else { return nil }
            attributes.append(
                Attribute(prefix: prefix, local: local, all: headEnd..<(end + 1), value: (index + 1)..<end))
            index = end + 1
            headEnd = index
        }
        self.bytes = bytes
        self.attributes = attributes
        self.headEnd = headEnd
    }

    /// The namespaces declared here; the empty prefix is the default one.
    var declarations: [(prefix: [UInt8], uri: String)] {
        attributes.compactMap { attribute in
            let uri = String(decoding: bytes[attribute.value], as: UTF8.self)
            if attribute.prefix.isEmpty, attribute.local.elementsEqual("xmlns".utf8) { return ([], uri) }
            return attribute.prefix.elementsEqual("xmlns".utf8) ? (Array(attribute.local), uri) : nil
        }
    }

    var endTag: [UInt8] { Array("</".utf8) + name + Array(">".utf8) }
}

// MARK: - The edits by place

/// The node edits of a part as a tree. Not Sendable: of one pass.
private final class NodePlan {
    var name = ""
    var edits: [PlannedContentEdit] = []
    var children: [Int: NodePlan] = [:]

    func add(_ edit: PlannedContentEdit, path: [NodeStep]) {
        var node = self
        for step in path {
            let next = node.children[step.index] ?? NodePlan()
            next.name = step.name
            node.children[step.index] = next
            node = next
        }
        node.edits.append(edit)
    }

    /// For the refusal: one of the fixes that lead here.
    var anyFix: FixID? {
        if let edit = edits.first { return edit.fix }
        return children.min { $0.key < $1.key }?.value.anyFix
    }
}

/// What becomes of one element, found at its start and written at its end.
private struct ElementWork {
    enum Content {
        case keep
        case text([UInt8])
        case markup([UInt8])  // in place of all there is
    }

    var isRemoved = false
    /// The element as a whole gives way to this.
    var whole: [UInt8]?
    /// The start tag without its end, when an attribute changes.
    var head: [UInt8]?
    var content = Content.keep
    var inserts: [(before: Int, bytes: [UInt8], fix: FixID?)] = []
    var order: (numbers: [Int], fix: FixID?)?

    /// Whether the children have no say any more.
    var isClosed: Bool {
        if case .keep = content { return isRemoved || whole != nil }
        return true
    }
}

/// Children of one element in a new order.
private struct ChildOrder {
    /// After the start tag of the parent.
    let start: Int64
    let end: Int64
    let children: [Range<Int64>]
    /// The old numbers.
    let order: [Int]
}

private typealias Declarations = [(prefix: [UInt8], uri: String)]

// MARK: - The pass

private final class ContentLocator: XMLTagHandler {
    private static let worksheet = XMLName(.spreadsheetML, "worksheet")
    private static let sheetData = XMLName(.spreadsheetML, "sheetData")
    private static let row = XMLName(.spreadsheetML, "row")
    private static let cell = XMLName(.spreadsheetML, "c")
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let value = XMLName(.spreadsheetML, "v")
    private static let reference = XMLName(nil, "r")
    static let vocabulary = XMLVocabulary([worksheet, sheetData, row, cell, formula, value, reference])

    private let worksheetID = vocabulary.id(of: worksheet)
    private let sheetDataID = vocabulary.id(of: sheetData)
    private let rowID = vocabulary.id(of: row)
    private let cellID = vocabulary.id(of: cell)
    private let formulaID = vocabulary.id(of: formula)
    private let valueID = vocabulary.id(of: value)
    private let referenceID = vocabulary.id(of: reference)

    private enum Role {
        case other
        case worksheet, sheetData
        case row(Int)
        case cell
    }

    private struct TagEdit {
        /// By the number of the attribute; nil: it goes.
        var values: [Int: [UInt8]?] = [:]
        var added: [UInt8] = []
    }

    /// An open element that something is asked of, or something inside it.
    private struct Frame {
        var role = Role.other
        var plan: NodePlan?
        var work = ElementWork()
        var tagEdit = TagEdit()
        let tag: SourceTag
        let declarations: Declarations
        /// Nothing below can be edited: the element, or one around it, goes.
        var isClosed = false
        /// The new name, with its prefix, in both tags.
        var newName: [UInt8]?

        var childCount = 0
        /// Of the children so far, when `inserts` or `order` need them.
        var children: [Range<Int64>] = []
        var keepsChildren = false
        /// Numbers of the rows or columns, one for each child, and whether a new one has a certain place there.
        var numbers: [Int] = []
        var isRegular = true
        /// The cells of the row still to be met; the fields of the cell.
        var cells: [Int: [PlannedContentEdit]] = [:]
        var metCells: [Int: FixID?] = [:]
        var fields: [CellField: PlannedContentEdit] = [:]
    }

    private(set) var failure: ContentCutError?
    private(set) var patches: [SplicePatch] = []
    private(set) var orders: [ChildOrder] = []

    private let root = NodePlan()
    /// By row and column; a row is taken out when it is met.
    private var rows: [Int: [Int: [PlannedContentEdit]]] = [:]
    private var metRows: [Int: FixID?] = [:]
    private var metSheetData = false
    private var frames: [Frame] = []

    init(_ edits: [PlannedContentEdit]) {
        for edit in edits {
            switch edit.site {
            case .cell(let address, _): rows[address.row, default: [:]][address.column, default: []].append(edit)
            case .node(let path): root.add(edit, path: path)
            }
        }
    }

    /// Cells of a part that is no worksheet, or of rows that were never placed.
    func finish() throws(ContentCutError) {
        if let left = rows.min(by: { $0.key < $1.key }) { throw .fix(Self.anyFix(left.value), .sourceDiffers) }
    }

    private static func anyFix(_ cells: [Int: [PlannedContentEdit]]) -> FixID? {
        cells.min { $0.key < $1.key }?.value.first?.fix
    }

    private func refuse(_ fix: FixID?, _ problem: ContentError.FixProblem) -> XMLDirective {
        if failure == nil { failure = .fix(fix, problem) }
        return .stop
    }

    // MARK: start

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let depth = tag.depth
        var plan: NodePlan?
        var role = Role.other
        var cells: [Int: [PlannedContentEdit]] = [:]
        var fields: [PlannedContentEdit] = []
        var fieldEdit: PlannedContentEdit?
        if depth == 0 {
            plan = root
            if element.name == worksheetID, !rows.isEmpty { role = .worksheet }
        } else {
            let parent = depth - 1
            let index = frames[parent].childCount
            frames[parent].childCount += 1
            plan = frames[parent].plan?.children[index]
            switch frames[parent].role {
            case .worksheet where element.name == sheetDataID:
                guard !metSheetData else { return refuse(rows.values.first.flatMap(Self.anyFix), .sourceDiffers) }
                metSheetData = true
                role = .sheetData
            case .sheetData:
                let number = rowNumber(of: element, isRow: element.name == rowID, in: parent)
                if element.name == rowID {
                    if let fix = metRows[number] { return refuse(fix, .sourceDiffers) }  // which of the two is meant?
                    if let found = rows.removeValue(forKey: number) {
                        cells = found
                        metRows[number] = .some(Self.anyFix(found))
                        role = .row(number)
                    }
                }
            case .row(let row):
                let isCell = element.name == cellID
                let address = isCell ? referenceID.flatMap { element.cellAddress($0).value } : nil
                let last = frames[parent].numbers.last ?? 0
                let column = isCell ? address?.column ?? last + 1 : last
                frames[parent].numbers.append(column)
                if address?.row != row || column <= last { frames[parent].isRegular = false }
                if isCell, let fix = frames[parent].metCells[column] { return refuse(fix, .sourceDiffers) }
                if isCell, address == nil || address?.row == row,
                    let found = frames[parent].cells.removeValue(forKey: column)
                {
                    frames[parent].metCells[column] = .some(found.first?.fix)
                    role = .cell
                    fields = found
                }
            case .cell:
                let field: CellField? = element.name == formulaID ? .formula : element.name == valueID ? .value : nil
                if let field { fieldEdit = frames[parent].fields.removeValue(forKey: field) }
            case .worksheet, .other: break
            }
        }
        let outer = frames.last
        var isWanted = plan != nil || fieldEdit != nil
        if case .other = role {} else { isWanted = true }
        guard isWanted else { return .skipChildren }

        guard let bytes = window.bytes(tag.range), let raw = SourceTag(bytes) else {
            if failure == nil { failure = .splice(.desync) }
            return .stop
        }
        if let plan, depth > 0, !raw.local.elementsEqual(plan.name.utf8) {
            return refuse(plan.anyFix, .sourceDiffers)
        }
        var frame = Frame(role: role, plan: plan, tag: raw, declarations: raw.declarations)
        frame.cells = cells
        frame.isClosed = outer?.isClosed ?? false
        frames.append(frame)

        do throws(ContentCutError) {
            if case .cell = role {
                // the planner cannot see that a node is this very cell
                if frame.isClosed || plan != nil { throw .fix(fields.first?.fix, .sameSite) }
                try setCell(fields)
            }
            if let fieldEdit { try apply(fieldEdit, isField: true) }
            for edit in plan?.edits ?? [] { try apply(edit, isField: false) }
            keepOuterSpace()
        } catch {
            if failure == nil { failure = error }
            return .stop
        }
        let work = frames[depth].work
        frames[depth].isClosed = frames[depth].isClosed || work.isClosed
        frames[depth].keepsChildren = !work.inserts.isEmpty || work.order != nil || takesNewChildren(role)
        if case .text = work.content { window.hold(from: tag.start) }
        if case .other = role, work.isClosed { return .skipChildren }
        return .proceed
    }

    private func takesNewChildren(_ role: Role) -> Bool {
        switch role {
        case .sheetData, .row: true
        case .other, .worksheet, .cell: false
        }
    }

    /// A row without a number follows the one before it. Other elements repeat the last number to keep the places.
    private func rowNumber(of element: borrowing XMLStartElement, isRow: Bool, in parent: Int) -> Int {
        let last = frames[parent].numbers.last ?? 0
        let own = isRow ? referenceID.flatMap { element.integer($0).value } : nil
        let number = isRow ? own ?? last + 1 : last
        if own == nil || number <= last { frames[parent].isRegular = false }
        frames[parent].numbers.append(number)
        return number
    }

    // MARK: what the edits mean

    /// All edits of one cell that is there.
    private func setCell(_ edits: [PlannedContentEdit]) throws(ContentCutError) {
        let top = frames.count - 1
        for edit in edits {
            guard case .cell(_, let field) = edit.site else { continue }
            let type = XMLName(nil, "t")
            switch (field, edit.operation) {
            case (.formula, _), (.value, _): frames[top].fields[field] = edit
            case (.type, .setText(let text)): try setAttribute(type, text, fix: edit.fix)
            case (.type, .remove): try setAttribute(type, nil, fix: edit.fix)
            case (.content, .remove):
                if attribute(type) != nil { try setAttribute(type, nil, fix: edit.fix) }
                frames[top].work.content = .markup([])
            case (.content, .setInlineString(let text)):
                try setAttribute(type, "inlineStr", fix: edit.fix)
                frames[top].work.content = .markup(try inline(text, prefix: frames[top].tag.prefix, fix: edit.fix))
            default: throw .fix(edit.fix, .unfitOperation)
            }
        }
    }

    private func inline(
        _ text: String, prefix: ArraySlice<UInt8>, fix: FixID?
    ) throws(ContentCutError) -> [UInt8] {
        guard let escaped = XMLEscape.text(text) else { throw .fix(fix, .unfitOperation) }
        let space = Self.hasOuterSpace(escaped) ? Self.preserve : ""
        let name = { (local: String) in Self.qualified(prefix, local) }
        return Array("<".utf8) + name("is") + Array("><".utf8) + name("t") + Array("\(space)>".utf8) + escaped
            + Array("</".utf8) + name("t") + Array("></".utf8) + name("is") + Array(">".utf8)
    }

    private static func qualified(_ prefix: some Collection<UInt8>, _ local: String) -> [UInt8] {
        (prefix.isEmpty ? [] : Array(prefix) + [UInt8(ascii: ":")]) + Array(local.utf8)
    }

    /// One edit of the element just started: a node, or `f` or `v` of a cell.
    private func apply(_ edit: PlannedContentEdit, isField: Bool) throws(ContentCutError) {
        let top = frames.count - 1
        switch edit.operation {
        case .setFormula(let text) where isField:
            let tag = frames[top].tag
            frames[top].work.whole =
                Array("<".utf8) + tag.name + Array(">".utf8) + (try escaped(text, edit.fix)) + tag.endTag
        case .setArrayFormula(let text) where isField:
            guard case .cell(let address, _) = edit.site else { throw .fix(edit.fix, .unfitOperation) }
            let tag = frames[top].tag
            frames[top].work.whole =
                Array("<".utf8) + tag.name + Array(" t=\"array\" ref=\"\(address)\">".utf8)
                + (try escaped(text, edit.fix)) + tag.endTag
        case .setText(let text): frames[top].work.content = .text(try escaped(text, edit.fix))
        case .remove: frames[top].work.isRemoved = true
        case .setAttribute(let name, let value): try setAttribute(name, value, fix: edit.fix)
        case .insert(let element, let before):
            let bytes = try written(element, fix: edit.fix)
            frames[top].work.inserts.append((before, bytes, edit.fix))
        case .reorder(let numbers): frames[top].work.order = (numbers, edit.fix)
        case .setNamespace(let uri):
            let tag = frames[top].tag
            guard let old = uriInScope(tag.prefix), !old.utf8.elementsEqual(uri.utf8), let prefix = prefix(of: uri)
            else { throw .fix(edit.fix, .sourceDiffers) }
            frames[top].newName = Self.qualified(prefix, String(decoding: tag.local, as: UTF8.self))
        case .setFormula, .setArrayFormula, .setInlineString: throw .fix(edit.fix, .unfitOperation)
        }
    }

    private func escaped(_ text: String, _ fix: FixID?) throws(ContentCutError) -> [UInt8] {
        guard let bytes = XMLEscape.text(text) else { throw .fix(fix, .unfitOperation) }
        return bytes
    }

    // MARK: attributes

    private func attribute(_ name: XMLName) -> Int? {
        let tag = frames[frames.count - 1].tag
        return tag.attributes.firstIndex { attribute in
            guard attribute.local.elementsEqual(name.localName.utf8) else { return false }
            guard let namespace = name.namespace else { return attribute.prefix.isEmpty }
            return !attribute.prefix.isEmpty && self.namespace(attribute.prefix) == namespace
        }
    }

    private func setAttribute(_ name: XMLName, _ value: String?, fix: FixID?) throws(ContentCutError) {
        let top = frames.count - 1
        let tag = frames[top].tag
        var edit = frames[top].tagEdit
        if let index = attribute(name) {
            if let value {
                let quote = tag.bytes[tag.attributes[index].value.upperBound]
                guard let bytes = XMLEscape.attribute(value, quote: quote) else { throw .fix(fix, .unfitOperation) }
                edit.values[index] = .some(bytes)
            } else {
                edit.values[index] = .some(nil)
            }
        } else {
            guard let value else { throw .fix(fix, .sourceDiffers) }
            edit.added += try written(name, value, fix: fix)
        }
        rewriteTag(edit)
    }

    /// Excel drops the white space at the ends of a `t` that does not say `xml:space="preserve"`; here the core says it,
    /// so that no module has to. An attribute that is there stays as it is.
    private func keepOuterSpace() {
        let top = frames.count - 1
        let tag = frames[top].tag
        guard case .text(let text) = frames[top].work.content, tag.local.elementsEqual("t".utf8),
            namespace(tag.prefix) == .spreadsheetML, Self.hasOuterSpace(text)
        else { return }
        let name = Array("space".utf8)
        let isSaid = tag.attributes.contains {
            $0.prefix.elementsEqual("xml".utf8) && $0.local.elementsEqual(name)
        }
        guard !isSaid else { return }
        var edit = frames[top].tagEdit
        edit.added += Array(Self.preserve.utf8)
        rewriteTag(edit)
    }

    private static let preserve = " xml:space=\"preserve\""

    /// Of an escaped text; CR is written as `&#13;`.
    private static func hasOuterSpace(_ text: [UInt8]) -> Bool {
        let blanks: [[UInt8]] = [[0x20], [0x09], [0x0A], Array("&#13;".utf8)]
        return blanks.contains { text.starts(with: $0) || text.suffix($0.count).elementsEqual($0) }
    }

    private func rewriteTag(_ edit: TagEdit) {
        let top = frames.count - 1
        let tag = frames[top].tag
        frames[top].tagEdit = edit
        var head = Array(tag.bytes[..<(tag.attributes.first?.all.lowerBound ?? tag.headEnd)])
        for (index, attribute) in tag.attributes.enumerated() {
            guard let new = edit.values[index] else {
                head += tag.bytes[attribute.all]
                continue
            }
            guard let new else { continue }
            head += tag.bytes[attribute.all.lowerBound..<attribute.value.lowerBound]
            head += new
            head += tag.bytes[attribute.value.upperBound..<attribute.all.upperBound]
        }
        frames[top].work.head = head + edit.added
    }

    /// ` name="value"`.
    private func written(_ name: XMLName, _ value: String, fix: FixID?) throws(ContentCutError) -> [UInt8] {
        guard let bytes = XMLEscape.attribute(value), Self.isName(name.localName) else {
            throw .fix(fix, .unfitOperation)
        }
        var prefix: [UInt8] = []
        if let namespace = name.namespace {
            guard let found = prefixes(of: namespace).first(where: { !$0.isEmpty }) else {
                throw .fix(fix, .sourceDiffers)
            }
            prefix = found
        }
        return [0x20] + Self.qualified(prefix, name.localName) + Array("=\"".utf8) + bytes + Array("\"".utf8)
    }

    /// A new child of the element just started. Its names take prefixes in force there; nothing is declared anew.
    private func written(_ element: SmallElement, fix: FixID?) throws(ContentCutError) -> [UInt8] {
        guard let text = XMLEscape.text(element.text), let namespace = element.name.namespace,
            Self.isName(element.name.localName)
        else { throw .fix(fix, .unfitOperation) }
        let own = Array(frames[frames.count - 1].tag.prefix)
        let known = prefixes(of: namespace)
        guard let prefix = known.contains(own) ? own : known.first else { throw .fix(fix, .sourceDiffers) }
        let name = Self.qualified(prefix, element.name.localName)
        var bytes = Array("<".utf8) + name
        for attribute in element.attributes { bytes += try written(attribute.name, attribute.value, fix: fix) }
        if text.isEmpty, element.children.isEmpty { return bytes + Array("/>".utf8) }
        bytes += Array(">".utf8) + text
        for child in element.children { bytes += try written(child, fix: fix) }
        return bytes + Array("</".utf8) + name + Array(">".utf8)
    }

    private static func isName(_ name: String) -> Bool {
        guard let first = name.utf8.first, first > UInt8(ascii: "9") else { return false }
        return name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"): true
            case UInt8(ascii: "0")...UInt8(ascii: "9"): true
            default: "_-.".utf8.contains(byte)
            }
        }
    }

    // MARK: namespaces

    private func uriInScope(_ prefix: some Collection<UInt8>) -> String? {
        for frame in frames.reversed() {
            if let found = frame.declarations.first(where: { $0.prefix.elementsEqual(prefix) }) { return found.uri }
        }
        return nil
    }

    private func namespace(_ prefix: some Collection<UInt8>) -> XMLNamespace? {
        guard let uri = uriInScope(prefix) else { return nil }
        let namespace = XMLNamespace.resolve(uri).0
        if case .other = namespace { return nil }
        return namespace
    }

    /// The default one first, then from the inside; a prefix declared again further in counts by its last meaning.
    private func prefixes(where matches: (String) -> Bool) -> [[UInt8]] {
        var found: [[UInt8]] = []
        for frame in frames.reversed() {
            for (prefix, _) in frame.declarations where !found.contains(prefix) {
                if let uri = uriInScope(prefix), matches(uri) { found.append(prefix) }
            }
        }
        return found.filter(\.isEmpty) + found.filter { !$0.isEmpty }
    }

    private func prefixes(of namespace: XMLNamespace) -> [[UInt8]] {
        prefixes { XMLNamespace.resolve($0).0 == namespace }
    }

    private func prefix(of uri: String) -> [UInt8]? {
        prefixes { $0.utf8.elementsEqual(uri.utf8) }.first
    }

    // MARK: end

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        // an element without a frame was skipped as a whole
        if element.depth < frames.count, let frame = frames.popLast() {
            do throws(ContentCutError) {
                try close(frame, element, window)
            } catch {
                if failure == nil { failure = error }
                return .stop
            }
        }
        if let parent = frames.indices.last, frames[parent].keepsChildren {
            frames[parent].children.append(element.range)
        }
        return .proceed
    }

    private func close(
        _ frame: Frame, _ element: XMLElementSpan, _ window: XMLTagWindow
    ) throws(ContentCutError) {
        var work = frame.work
        if let missing = frame.plan?.children.filter({ $0.key >= frame.childCount }).min(by: { $0.key < $1.key }) {
            throw .fix(missing.value.anyFix, .sourceDiffers)
        }
        if let field = frame.fields.min(by: { $0.key.rawValue < $1.key.rawValue }) {
            throw .fix(field.value.fix, .sourceDiffers)
        }
        switch frame.role {
        case .row: work.inserts += try newCells(frame)
        case .sheetData: work.inserts += try newRows(frame)
        case .other, .worksheet, .cell: break
        }
        let isEmpty = element.contentStart == element.end
        if let name = frame.newName {
            let length = Int64(frame.tag.name.count)
            for start in [element.start + 1] + (isEmpty ? [] : [element.contentEnd + 2]) {
                patches.append(SplicePatch(.name, start..<(start + length), replacement: name))
            }
        }
        if work.isRemoved {
            patches.append(SplicePatch(.element, element.range))
            return
        }
        if let whole = work.whole {
            patches.append(SplicePatch(.element, element.range, replacement: whole))
            return
        }
        let head = work.head ?? Array(frame.tag.bytes[..<frame.tag.headEnd])
        func whole(_ content: [UInt8]) {
            let bytes = content.isEmpty ? Array("/>".utf8) : Array(">".utf8) + content + frame.tag.endTag
            patches.append(SplicePatch(.element, element.range, replacement: head + bytes))
        }
        func startTag() {
            guard work.head != nil else { return }
            let bytes = head + frame.tag.bytes[frame.tag.headEnd...]
            patches.append(SplicePatch(.element, element.startTag, replacement: bytes))
        }
        switch work.content {
        case .markup(let bytes): return whole(bytes)
        case .text(let text):
            defer { window.release() }
            if isEmpty { return text.isEmpty ? startTag() : whole(text) }
            // children, a comment or a CDATA section go with the old text
            guard let hasMarkup = window.withBytes(element.content, { $0.contains(UInt8(ascii: "<")) }) else { return }
            if hasMarkup { return whole(text) }
            startTag()
            patches.append(SplicePatch(.text, element.content, replacement: text))
            return
        case .keep: break
        }
        if let order = work.order {
            guard order.numbers.count == frame.childCount else { throw .fix(order.fix, .sourceDiffers) }
            orders.append(
                ChildOrder(
                    start: element.contentStart, end: element.contentEnd, children: frame.children,
                    order: order.numbers))
        }
        guard !work.inserts.isEmpty else { return startTag() }
        let inserts = work.inserts.enumerated().sorted {
            ($0.element.before, $0.offset) < ($1.element.before, $1.offset)
        }.map(\.element)
        if let late = inserts.first(where: { $0.before > frame.childCount }) { throw .fix(late.fix, .sourceDiffers) }
        if isEmpty { return whole(inserts.flatMap(\.bytes)) }
        startTag()
        var index = 0
        while index < inserts.count {
            let before = inserts[index].before
            var bytes: [UInt8] = []
            while index < inserts.count, inserts[index].before == before {
                bytes += inserts[index].bytes
                index += 1
            }
            let place = before == 0 ? element.contentStart : frame.children[before - 1].upperBound
            patches.append(SplicePatch(.insertion, place..<place, replacement: bytes))
        }
    }

    // MARK: cells that are not there

    private typealias Insert = (before: Int, bytes: [UInt8], fix: FixID?)

    private func newCells(_ frame: Frame) throws(ContentCutError) -> [Insert] {
        guard case .row(let row) = frame.role, !frame.cells.isEmpty else { return [] }
        var inserts: [Insert] = []
        for (column, edits) in frame.cells.sorted(by: { $0.key < $1.key }) {
            let bytes = try newCell(row: row, column: column, edits, prefix: frame.tag.prefix)
            inserts.append((try place(of: column, in: frame, fix: edits.first?.fix), bytes, edits.first?.fix))
        }
        return inserts
    }

    private func newRows(_ frame: Frame) throws(ContentCutError) -> [Insert] {
        var inserts: [Insert] = []
        for (row, cells) in rows.sorted(by: { $0.key < $1.key }) {
            let name = Self.qualified(frame.tag.prefix, "row")
            var bytes = Array("<".utf8) + name + Array(" r=\"\(row)\">".utf8)
            for (column, edits) in cells.sorted(by: { $0.key < $1.key }) {
                bytes += try newCell(row: row, column: column, edits, prefix: frame.tag.prefix)
            }
            bytes += Array("</".utf8) + name + Array(">".utf8)
            let fix = Self.anyFix(cells)
            inserts.append((try place(of: row, in: frame, fix: fix), bytes, fix))
        }
        rows = [:]
        return inserts
    }

    /// Before the first child with a greater number. A gap is certain only when every number is written and they grow.
    private func place(of number: Int, in frame: Frame, fix: FixID?) throws(ContentCutError) -> Int {
        // a node edit of the same children would leave the order to a guess
        guard !frame.isClosed, frame.work.inserts.isEmpty, frame.work.order == nil else { throw .fix(fix, .sameSite) }
        guard frame.isRegular else { throw .fix(fix, .sourceDiffers) }
        var low = 0
        var high = frame.numbers.count
        while low < high {
            let middle = (low + high) / 2
            if frame.numbers[middle] < number { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func newCell(
        row: Int, column: Int, _ edits: [PlannedContentEdit], prefix: ArraySlice<UInt8>
    ) throws(ContentCutError) -> [UInt8] {
        let fix = edits.first?.fix
        // any other edit is of a cell that must be there
        guard edits.count == 1, case .setInlineString(let text)? = edits.first?.operation,
            let address = CellAddress(row: row, column: column)
        else { throw .fix(fix, .sourceDiffers) }
        let name = Self.qualified(prefix, "c")
        return Array("<".utf8) + name + Array(" r=\"\(address)\" t=\"inlineStr\">".utf8)
            + (try inline(text, prefix: prefix, fix: fix)) + Array("</".utf8) + name + Array(">".utf8)
    }
}

// MARK: - A new order

/// Turns new orders into cuts and insertions, with the patches below a moved child applied to its bytes.
private struct ContentMoves {
    private let patches: [SplicePatch]
    /// By the place of the parent, so an outer one comes before those inside it.
    private let orders: [(order: ChildOrder, kept: Set<Int>)]
    var moved: [(range: Range<Int64>, bytes: [UInt8])] = []

    private var nextPatch = 0
    private var nextOrder = 0

    init(patches: [SplicePatch], orders: [ChildOrder]) {
        self.patches = Self.sorted(patches)
        self.orders = orders.sorted { $0.start < $1.start }.map { ($0, Self.heaviestRun($0)) }
    }

    private static func sorted(_ patches: [SplicePatch]) -> [SplicePatch] {
        patches.sorted {
            ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound)
        }
    }

    /// The children that may stay: a run of growing old numbers in the new order that holds the most bytes.
    private static func heaviestRun(_ order: ChildOrder) -> Set<Int> {
        struct Best {
            var weight: Int64 = 0
            var last = -1
        }
        let count = order.children.count
        var tree = [Best](repeating: Best(), count: count + 1)  // the greatest of a prefix (Fenwick)
        var previous = [Int](repeating: -1, count: count)
        var best = Best()
        for number in order.order {
            var before = Best()
            var index = number  // the numbers below this one
            while index > 0 {
                if tree[index].weight > before.weight { before = tree[index] }
                index -= index & -index
            }
            previous[number] = before.last
            let range = order.children[number]
            let own = Best(weight: before.weight + range.upperBound - range.lowerBound, last: number)
            if own.weight > best.weight { best = own }
            index = number + 1
            while index <= count {
                if own.weight > tree[index].weight { tree[index] = own }
                index += index & -index
            }
        }
        var kept: Set<Int> = []
        var number = best.last
        while number >= 0 {
            kept.insert(number)
            number = previous[number]
        }
        return kept
    }

    /// Sorted and apart from each other: a move inside a move is read with it.
    func rangesToRead(maximum: Int64) throws(ContentCutError) -> [Range<Int64>] {
        var ranges: [Range<Int64>] = []
        for (order, kept) in orders {
            ranges += order.children.indices.filter { !kept.contains($0) }.map { order.children[$0] }
        }
        ranges.sort { ($0.lowerBound, $1.upperBound) < ($1.lowerBound, $0.upperBound) }
        var result: [Range<Int64>] = []
        var size: Int64 = 0
        for range in ranges where range.lowerBound >= result.last?.upperBound ?? 0 {
            result.append(range)
            size += range.upperBound - range.lowerBound
        }
        guard size <= maximum else { throw .tooLarge }
        return result
    }

    static func read(
        _ ranges: [Range<Int64>], from source: some ByteSource
    ) throws(SpliceError) -> [(range: Range<Int64>, bytes: [UInt8])] {
        var result: [(range: Range<Int64>, bytes: [UInt8])] = ranges.map { ($0, []) }
        var next = 0
        var position: Int64 = 0
        var chunk = [UInt8](repeating: 0, count: 256 << 10)
        while next < result.count {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count: Int
            switch outcome {
            case .success(let read): count = read
            case .failure(let error): throw .read(error)
            }
            guard count > 0 else { throw .desync }
            let end = position + Int64(count)
            while next < result.count, result[next].range.lowerBound < end {
                let range = result[next].range
                let first = Int(max(range.lowerBound - position, 0))
                let last = Int(min(range.upperBound, end) - position)
                result[next].bytes += chunk[first..<last]
                guard range.upperBound <= end else { break }
                next += 1
            }
            position = end
        }
        return result
    }

    private func bytes(of range: Range<Int64>) throws(ContentCutError) -> [UInt8] {
        var low = 0
        var high = moved.count
        while low < high {
            let middle = (low + high) / 2
            if moved[middle].range.upperBound <= range.lowerBound { low = middle + 1 } else { high = middle }
        }
        guard low < moved.count, moved[low].range.lowerBound <= range.lowerBound,
            range.upperBound <= moved[low].range.upperBound
        else { throw .splice(.desync) }
        let base = moved[low].range.lowerBound
        return Array(moved[low].bytes[Int(range.lowerBound - base)..<Int(range.upperBound - base)])
    }

    /// All patches of the part, in order.
    mutating func resolved() throws(ContentCutError) -> [SplicePatch] {
        orders.isEmpty ? patches : try patches(before: .max)
    }

    /// Those that begin before `end` and are not handed out yet.
    private mutating func patches(before end: Int64) throws(ContentCutError) -> [SplicePatch] {
        var result: [SplicePatch] = []
        while true {
            let patch = nextPatch < patches.count ? patches[nextPatch].range.lowerBound : .max
            let order = nextOrder < orders.count ? orders[nextOrder].order.start : .max
            guard min(patch, order) < end else { return Self.sorted(result) }
            if patch < order {
                result.append(patches[nextPatch])
                nextPatch += 1
            } else {
                result += try reordered()
            }
        }
    }

    private mutating func reordered() throws(ContentCutError) -> [SplicePatch] {
        let (order, kept) = orders[nextOrder]
        nextOrder += 1
        var result: [SplicePatch] = []
        var contents: [Int: [UInt8]] = [:]
        for (number, range) in order.children.enumerated() {
            let inner = try patches(before: range.upperBound)
            if kept.contains(number) {
                result += inner
            } else {
                result.append(SplicePatch(.element, range))
                contents[number] = try Self.apply(inner, to: try bytes(of: range), from: range.lowerBound)
            }
        }
        var place = order.start
        var waiting: [UInt8] = []
        func insert() {
            if !waiting.isEmpty { result.append(SplicePatch(.insertion, place..<place, replacement: waiting)) }
            waiting = []
        }
        for number in order.order {
            if let bytes = contents[number] {
                waiting += bytes
            } else {
                insert()
                place = order.children[number].upperBound
            }
        }
        insert()
        return result
    }

    private static func apply(
        _ patches: [SplicePatch], to bytes: [UInt8], from base: Int64
    ) throws(ContentCutError) -> [UInt8] {
        guard !patches.isEmpty else { return bytes }
        let shifted = patches.map {
            SplicePatch(
                $0.kind, ($0.range.lowerBound - base)..<($0.range.upperBound - base), replacement: $0.replacement)
        }
        let source = PatchedSource(MemoryByteSource(bytes), sorted: shifted)
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            switch outcome {
            case .success(0): return result
            case .success(let count): result += chunk[..<count]
            case .failure(let error): throw .splice(source.spliceFailure ?? .read(error))
            }
        }
    }
}
