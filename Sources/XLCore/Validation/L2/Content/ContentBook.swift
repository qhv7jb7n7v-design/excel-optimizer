import XLPackage

/// What the source workbook has, read for the rules of the check: relationships, sheets, tables, single cells. It asks
/// the bytes and none of the readers of the analysis or the modules, whose mistake would be the module's too.
///
/// Small parts are kept, long ones are read as often as they are asked for.
final class ContentBook {
    struct Relationship {
        let id: String
        let type: String
        /// As it is written.
        let target: String
        let isExternal: Bool
        /// Of the archive, though it may be written there in another way: `sheet%201.xml`.
        let part: PartName?

        /// "worksheet": Transitional and Strict have different beginnings.
        var kind: Substring { type.split(separator: "/").last ?? "" }
    }

    struct Sheet {
        let name: String
        let relationship: String?
        /// nil: it leads nowhere.
        let part: PartName?
        /// The place in `sheets`, of all its children.
        let index: Int
    }

    struct Table {
        let part: PartName
        let sheet: PartName
        let element: ObservedElement
        let area: (first: CellAddress, last: CellAddress)
        let columns: [String]
    }

    private let package: L2Package
    let limits: ReadLimits
    /// Under the names as `key` has them.
    private let parts: [String: PartName]
    private var held: [ContentStrays.Kind: Bool] = [:]
    private var roots: [PartName: ObservedElement?] = [:]
    /// More than this is no styles or workbook part anyone has.
    private static let longest = 64 << 20

    init(_ package: L2Package, limits: ReadLimits) {
        self.package = package
        self.limits = limits
        let names = package.index.entries.compactMap(\.part)
        parts = Dictionary(names.map { (Self.key($0.rawValue), $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: parts

    /// `%20` and a space, "A" and "a" lead to one part (OPC, 6.2.2.3).
    static func key(_ path: String) -> String { decoded(path).lowercased() }

    static func decoded(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "%")) else { return text }
        let bytes = Array(text.utf8)
        var (decoded, index): ([UInt8], Int) = ([], 0)
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
                let code = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
            {
                decoded.append(code)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    /// The part a path of the archive leads to.
    func part(_ path: String) -> PartName? { parts[Self.key(path)] }

    /// The part a target leads to, from the part that has the relationship; nil: the package.
    func part(target: String, from source: PartName?) -> PartName? {
        Self.path(target, from: source).flatMap(part)
    }

    static func isSamePath(_ a: String?, _ b: String?) -> Bool { a.map(key) == b.map(key) }

    /// As a path of the archive, whether there is something or not.
    static func path(_ target: String, from source: PartName?) -> String? {
        let path = target.split(separator: "#", omittingEmptySubsequences: false).first ?? ""
        guard !path.isEmpty else { return nil }
        var steps: [Substring] = []
        if path.utf8.first != UInt8(ascii: "/"), let source {
            steps = source.rawValue.split(separator: "/").dropLast()
        }
        for step in path.replacing("\\", with: "/").split(separator: "/") where step != "." {
            if step == ".." { _ = steps.popLast() } else { steps.append(Substring(step)) }
        }
        return "/" + steps.joined(separator: "/")
    }

    func root(_ part: PartName) -> ObservedElement? {
        if let known = roots[part] { return known }
        let root = read(part)
        roots[part] = .some(root)
        return root
    }

    private func read(_ part: PartName) -> ObservedElement? {
        guard let entry = package.index.entry(for: part), entry.uncompressedSize <= Self.longest,
            let stream = try? package.stream(part)
        else { return nil }
        let view = XMLUTF8View(stream)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            guard let count = try? view.fill(&buffer) else { return nil }
            if count == 0 { break }
            bytes += buffer[..<count]
        }
        // many programs end a part with a new line
        while let last = bytes.last, XMLText.isBlank(last) { bytes.removeLast() }
        guard let tree = ElementTree(bytes, around: []), let top = tree.tops.first else { return nil }
        return ObservedElement(tree: tree, node: top)
    }

    // MARK: relationships and types

    static func relationships(of part: PartName?) -> PartName {
        guard let part else { return PartName(rawValue: "/_rels/.rels") }
        var steps = part.rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let name = steps.removeLast()
        return PartName(rawValue: (steps + ["_rels", name + ".rels"]).joined(separator: "/"))
    }

    /// Of which part this one has the relationships. nil: it is no such part; `.some(nil)`: of the package.
    static func owner(of relationships: PartName) -> PartName?? {
        var steps = relationships.rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard steps.count >= 3, let name = steps.popLast(), name.lowercased().hasSuffix(".rels"),
            steps.popLast()?.lowercased() == "_rels"
        else { return nil }
        if name.utf8.count == 5 { return .some(nil) }
        return PartName(rawValue: (steps + [String(name.dropLast(5))]).joined(separator: "/"))
    }

    /// The first part with relationships that was asked for and is not what it has to be.
    private(set) var damagedLinks: PartName?

    func relationships(of owner: PartName?) -> [Relationship] {
        guard let part = part(Self.relationships(of: owner).rawValue) else { return [] }
        let root = root(part)
        // another reader may find nothing in these, and then the two of us name different places
        if damagedLinks == nil, root.map(Self.areInOrder) != true { damagedLinks = part }
        guard let root else { return [] }
        return root.children.filter { $0.name == "Relationship" }.map { relationship($0, of: owner) }
    }

    private static func areInOrder(_ list: ObservedElement) -> Bool {
        let owners = [
            "http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/", "http://schemas.microsoft.com/",
        ]
        return list.isNamed(.packageRelationships, "Relationships")
            && list.children.allSatisfy { link in
                let type = link.attribute("Type") ?? ""
                return link.isNamed(.packageRelationships, "Relationship") && owners.contains { type.hasPrefix($0) }
            }
    }

    func relationship(_ element: ObservedElement, of owner: PartName?) -> Relationship {
        let target = element.attribute("Target") ?? ""
        let isExternal = element.attribute("TargetMode")?.lowercased() == "external"
        return Relationship(
            id: element.attribute("Id") ?? "", type: element.attribute("Type") ?? "", target: target,
            isExternal: isExternal, part: isExternal ? nil : part(target: target, from: owner))
    }

    func contentType(of part: PartName) -> String? {
        types.own[Self.key(part.rawValue)] ?? types.general[part.opcExtension]
    }

    /// `key`: whether the types name this very part.
    func hasType(_ key: String) -> Bool { types.own[key] != nil }

    private lazy var types: (own: [String: String], general: [String: String]) = {
        let list = part("/[Content_Types].xml").flatMap(root)?.children ?? []
        func types(_ name: String, by attribute: String, _ key: (String) -> String) -> [String: String] {
            let types = list.filter { $0.name == name }.map {
                (key($0.attribute(attribute) ?? ""), $0.attribute("ContentType") ?? "")
            }
            return Dictionary(types, uniquingKeysWith: { first, _ in first })
        }
        return (types("Override", by: "PartName", Self.key), types("Default", by: "Extension") { $0.lowercased() })
    }()

    // MARK: what is not there

    private lazy var strays = ContentStrays(package) { self.contentType(of: $0) }

    /// Whether the archive has such a part that nothing here has read, wherever it stands and whatever leads to it.
    /// Until it has not, nothing of the kind is lost.
    func mayHold(_ kind: ContentStrays.Kind) -> Bool {
        if let known = held[kind] { return known }
        let answer = strays.mayHold(kind, besides: known(kind))
        held[kind] = answer
        return answer
    }

    /// The same for what this target led to: the file may have moved.
    func mayHold(_ kind: ContentStrays.Kind, target: String) -> Bool {
        mayHold(kind) || strays.mayHold(fileOf: target, besides: known(kind))
    }

    private func known(_ kind: ContentStrays.Kind) -> Set<PartName> {
        func linked(_ kinds: Set<Substring>, by links: [Relationship]) -> [PartName] {
            links.filter { kinds.contains($0.kind) }.compactMap(\.part)
        }
        let parts: [PartName] =
            switch kind {
            // one alone is read, if it can be
            case .sharedStrings: sharedStrings == nil ? [] : [related("sharedStrings")].compactMap(\.self)
            case .styles: [related("styles")].compactMap(\.self).filter { root($0) != nil }
            case .theme: linked(["theme"], by: links)
            case .externalLink: listedLinks
            case .table: tables.map(\.part)
            case .worksheet: worksheets
            // whatever a relationship of any part leads to is told by it
            case .customXML:
                parts.values.compactMap(Self.owner(of:)).flatMap(relationships(of:)).compactMap(\.part)
            case .properties:
                linked(
                    ["core-properties", "extended-properties", "custom-properties", "thumbnail"],
                    by: relationships(of: nil))
            // nothing here reads any
            case .macros: []
            }
        return Set(parts)
    }

    /// nil: something in the archive cannot be read.
    var markup: [PartName]? { strays.markup }

    // MARK: the workbook

    private(set) lazy var workbook: PartName? = relationships(of: nil).first { $0.kind == "officeDocument" }?.part
    private lazy var links: [Relationship] = relationships(of: workbook)

    func related(_ kind: String) -> PartName? { links.first { $0.kind == kind }?.part }

    /// Whatever says of itself that it is the chain of calculation.
    private(set) lazy var calculationChains: [PartName] = {
        let linked = links.filter { $0.kind == "calcChain" }.compactMap(\.part)
        let typed = parts.values.filter { contentType(of: $0)?.lowercased().contains("calcchain") == true }
        return Set(linked + typed).sorted()
    }()

    private(set) lazy var sheets: [Sheet] = {
        let list = workbook.flatMap(root)?.children.first { $0.isNamed(.spreadsheetML, "sheets") }
        let byId = Dictionary(links.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (list?.children ?? []).enumerated().compactMap { index, element in
            guard element.name == "sheet" else { return nil }
            let id = Self.relationship(of: element)
            return Sheet(
                name: element.attribute("name") ?? "", relationship: id,
                // whatever we would find by an empty id, Excel need not
                part: id.flatMap { $0.isEmpty ? nil : byId[$0]?.part },
                index: index)
        }
    }()

    /// `r:id`.
    static func relationship(of element: ObservedElement) -> String? {
        element.attributes.first { $0.name.isName(XMLName(.officeRelationships, "id")) }?.value
    }

    /// Parts that are worksheets by their type.
    private(set) lazy var worksheets: [PartName] = parts.values.filter {
        contentType(of: $0)?.lowercased().hasSuffix("worksheet+xml") == true
    }.sorted()

    func stream(_ part: PartName) throws(PartReadError) -> any ByteSource { try package.stream(part) }

    private(set) lazy var externalLinks: Int = {
        let list = workbook.flatMap(root)?.children.first { $0.isNamed(.spreadsheetML, "externalReferences") }
        return list?.children.count ?? 0
    }()

    private var listedLinks: [PartName] {
        let list = workbook.flatMap(root)?.children.first { $0.isNamed(.spreadsheetML, "externalReferences") }
        let ids = Set((list?.children ?? []).compactMap(Self.relationship))
        return links.filter { ids.contains($0.id) }.compactMap(\.part)
    }

    /// Its value is there because Excel has to calculate everything on opening.
    private(set) lazy var asksForCalculation: Bool = {
        let properties = workbook.flatMap(root)?.children.first { $0.isNamed(.spreadsheetML, "calcPr") }
        return Self.isTrue(properties?.attribute("fullCalcOnLoad"))
    }()

    static func isTrue(_ value: String?) -> Bool { value == "1" || value == "true" }

    /// The number of the elements of this list of the styles; nil: there is no list.
    func styles(_ list: String) -> Int? {
        styleLists[list]
    }

    private lazy var styleLists: [String: Int] = {
        let lists = related("styles").flatMap(root)?.children.filter { $0.isNamed(.spreadsheetML, $0.name) } ?? []
        return Dictionary(lists.map { ($0.name, $0.children.count) }, uniquingKeysWith: { first, _ in first })
    }()

    /// The size of the font of the style "Normal".
    private(set) lazy var mainFontSize: String? = {
        guard let styles = related("styles").flatMap(root) else { return nil }
        func list(_ name: String) -> [ObservedElement] {
            styles.children.first { $0.isNamed(.spreadsheetML, name) }?.children ?? []
        }
        func number(_ text: String?) -> Int? { text.flatMap { Int($0) } }
        let normal = list("cellStyles").first { $0.attribute("builtinId") == "0" }
        let format = number(normal?.attribute("xfId")).flatMap { index in
            list("cellStyleXfs").indices.contains(index) ? list("cellStyleXfs")[index] : nil
        }
        let fonts = list("fonts")
        let font = number(format?.attribute("fontId")) ?? 0
        guard fonts.indices.contains(font) else { return nil }
        return fonts[font].children.first { $0.name == "sz" }?.attribute("val")
    }()

    /// nil: the list cannot be read, so nothing is known to be off it.
    private(set) lazy var sharedStrings: Int? = {
        guard let part = related("sharedStrings") else { return 0 }
        guard let stream = try? package.stream(part),
            let list = try? PartStretches.read(stream, limits: limits, longest: 32 << 20)
        else { return nil }
        return list.stretches.count { stretch in
            guard [.section, .sectionStart].contains(stretch.kind) else { return false }
            return ElementTree.split(list.names[stretch.detail][...]).local == "si"
        }
    }()

    /// The visible texts of these strings; what cannot be read is not there.
    func strings(_ numbers: Set<Int>) -> [Int: String] {
        guard !numbers.isEmpty, let part = related("sharedStrings"), let stream = try? package.stream(part),
            let list = try? PartStretches.read(stream, limits: limits, longest: 32 << 20),
            let again = try? package.stream(part)
        else { return [:] }
        let reader = StretchReader(again, .source, list)
        var texts: [Int: String] = [:]
        var (number, start) = (-1, 0)
        for (index, stretch) in list.stretches.enumerated() {
            if [.section, .sectionStart].contains(stretch.kind) { (number, start) = (number + 1, index) }
            guard [.section, .sectionEnd].contains(stretch.kind), numbers.contains(number),
                let pieces = try? reader.take(start..<(index + 1)), let first = pieces.first,
                let tree = ElementTree(pieces.flatMap(\.bytes), around: [first.rootTag]), let top = tree.tops.first
            else { continue }
            texts[number] = ContentRules.text(ObservedElement(tree: tree, node: top))
        }
        return texts
    }

    // MARK: tables and cells

    private(set) lazy var tables: [Table] = worksheets.flatMap { sheet in
        relationships(of: sheet).compactMap { link -> Table? in
            guard link.kind == "table", let part = link.part, let element = root(part),
                let area = element.attribute("ref").flatMap(Self.area)
            else { return nil }
            let columns = element.children.first { $0.name == "tableColumns" }?.children ?? []
            return Table(
                part: part, sheet: sheet, element: element, area: area,
                columns: columns.map { $0.attribute("name") ?? "" })
        }
    }

    static func address(_ text: Substring) -> CellAddress? {
        let bytes = Array(text.utf8).filter { $0 != UInt8(ascii: "$") }
        return bytes.withUnsafeBufferPointer { XMLCellAddress($0) }.flatMap {
            CellAddress(row: $0.row, column: $0.column)
        }
    }

    static func area(_ text: String) -> (first: CellAddress, last: CellAddress)? {
        let ends = text.split(separator: ":")
        guard let first = ends.first.flatMap(address), let last = ends.last.flatMap(address), ends.count <= 2 else {
            return nil
        }
        return (first, last)
    }

    /// The cells of an array formula, in whatever order the corners are written; nil: the cell with the formula is not
    /// the first of them, so the text says nothing of whose result it is.
    static func arrayArea(_ text: String?, at address: CellAddress) -> CellArea? {
        guard let (a, b) = text.flatMap(area) else { return nil }
        let area = CellArea(
            firstRow: min(a.row, b.row), firstColumn: min(a.column, b.column), lastRow: max(a.row, b.row),
            lastColumn: max(a.column, b.column))
        return area.firstRow == address.row && area.firstColumn == address.column ? area : nil
    }

    private var groups: [PartName: SharedFormulas?] = [:]

    /// The shared formula of this cell; nil: it has none, or the sheet cannot be read.
    func sharedFormula(at address: CellAddress, of sheet: PartName) -> SharedFormulas.Group? {
        if let known = groups[sheet] { return known?.group(of: address) }
        let own = SharedFormulas.read(sheet, self)
        groups[sheet] = .some(own)
        return own?.group(of: address)
    }

    private var arrays: [PartName: ArrayFormulas?] = [:]

    /// The saved result of the array formula in this cell; nil: there is none, or the sheet cannot be read.
    func array(at address: CellAddress, of sheet: PartName) -> ArrayFormulas.Result? {
        if let known = arrays[sheet] { return known?.results[address] }
        let own = ArrayFormulas.read(sheet, self)
        arrays[sheet] = .some(own)
        return own?.results[address]
    }

    /// The cell of the source; nil: there is none, or the sheet cannot be read.
    func cell(_ address: CellAddress, of sheet: PartName) -> ObservedCell? {
        guard let stream = try? package.stream(sheet),
            let stretches = try? PartStretches.read(stream, limits: limits, longest: 32 << 20),
            let index = stretches.stretches.firstIndex(where: { $0.kind == .row && $0.detail == address.row }),
            let again = try? package.stream(sheet),
            let row = try? StretchReader(again, .source, stretches).take(index..<(index + 1)).first,
            let tree = ElementTree(row.bytes, around: [row.rootTag, row.sectionTag]), let top = tree.tops.first
        else { return nil }
        return ElementComparison.cell(address, of: ObservedElement(tree: tree, node: top))
    }
}
