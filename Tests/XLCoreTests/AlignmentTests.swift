import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

#if canImport(FoundationXML)
    import FoundationXML
#endif

// What has changed in a pair of versions (design 7.1, section 4, step 4). Every test also makes the changes found in
// the source, by code of its own on a tree read by the XML reader of Foundation, and compares the result with the copy.

private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

// MARK: - a second reader and a writer of changes

private final class Tree {
    var uri: String
    let local: String
    var attributes: [String: String]
    var children: [Tree] = []
    var text = ""

    init(_ uri: String, _ local: String, _ attributes: [String: String]) {
        (self.uri, self.local, self.attributes) = (uri, local, attributes)
    }

    convenience init(_ element: ObservedElement) {
        self.init(
            element.uri, element.name,
            Dictionary(uniqueKeysWithValues: element.attributes.map { (Self.key($0.name), $0.value) }))
        text = element.text
        children = element.children.map { Tree($0) }
    }

    static func key(_ name: ObservedName) -> String { "\(name.uri) \(name.local)" }

    /// Blanks between elements say nothing.
    var shown: String {
        let text = children.isEmpty ? text : text.filter { !$0.isWhitespace }
        let list = attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "¦")
        return "<\(uri)|\(local)|\(list)|\(text)|\(children.map(\.shown).joined())>"
    }
}

/// Resolves the prefixes itself: the parser of Foundation loses those of attributes.
private final class TreeReader: NSObject, XMLParserDelegate {
    private var open: [(tree: Tree, prefixes: [String: String])] = []
    private(set) var root: Tree?

    static func read(_ bytes: [UInt8]) throws -> Tree {
        let reader = TreeReader()
        let parser = XMLParser(data: Data(bytes))
        parser.delegate = reader
        #expect(parser.parse())
        return try #require(reader.root)
    }

    func parser(
        _: XMLParser, didStartElement name: String, namespaceURI _: String?, qualifiedName _: String?,
        attributes: [String: String]
    ) {
        var prefixes = open.last?.prefixes ?? ["xml": "http://www.w3.org/XML/1998/namespace"]
        for (name, value) in attributes {
            if name == "xmlns" { prefixes[""] = value }
            if name.hasPrefix("xmlns:") { prefixes[String(name.dropFirst(6))] = value }
        }
        func split(_ name: String) -> (String, String) {
            let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : ("", name)
        }
        var plain: [String: String] = [:]
        for (name, value) in attributes where name != "xmlns" && !name.hasPrefix("xmlns:") {
            let (prefix, local) = split(name)
            plain["\(prefix.isEmpty ? "" : prefixes[prefix] ?? "?") \(local)"] = value
        }
        let (prefix, local) = split(name)
        let tree = Tree(prefixes[prefix] ?? "", local, plain)
        open.last?.tree.children.append(tree)
        if open.isEmpty { root = tree }
        open.append((tree, prefixes))
    }

    func parser(_: XMLParser, didEndElement _: String, namespaceURI _: String?, qualifiedName _: String?) {
        open.removeLast()
    }

    func parser(_: XMLParser, foundCharacters text: String) { open.last?.tree.text += text }
    func parser(_: XMLParser, foundCDATA block: Data) { open.last?.tree.text += String(decoding: block, as: UTF8.self) }
}

private struct Writer {
    private struct Children {
        let tree: Tree
        let old: [Tree]
        var gone: Set<Int> = []
        var new: [(Int, Tree)] = []
        var order: [Int]?
    }

    let root: Tree

    private func at(_ path: [NodeStep]) throws -> Tree {
        var tree = root
        for step in path {
            tree = try #require(tree.children.indices.contains(step.index) ? tree.children[step.index] : nil)
            #expect(tree.local == step.name)
        }
        return tree
    }

    private static func cell(_ row: Tree, _ address: CellAddress) -> Tree? {
        var column = 0
        for cell in row.children {
            let letters = (cell.attributes[" r"] ?? "").utf8.prefix { $0 >= 65 }
            column = letters.isEmpty ? column + 1 : letters.reduce(0) { $0 * 26 + Int($1) - 64 }
            if column == address.column { return cell }
        }
        return nil
    }

    private static func write(_ form: ObservedCell, to cell: Tree) {
        // only what the form tells
        cell.attributes[" t"] = form.type
        let kept = cell.children.filter { !["f", "v", "is"].contains($0.local) }
        cell.children = []
        if let formula = form.formula {
            let tree = Tree(main, "f", Dictionary(uniqueKeysWithValues: formula.attributes.map { (" \($0)", $1) }))
            tree.text = formula.text
            cell.children.append(tree)
        }
        if let value = form.value {
            let tree = Tree(main, "v", [:])
            tree.text = value
            cell.children.append(tree)
        }
        if let inline = form.inline { cell.children.append(Tree(inline)) }
        cell.children += kept
    }

    func make(_ changes: [ObservedChange]) throws {
        // the places are those of the source, so all of them are looked up first
        let targets = try changes.map { try at($0.path) }
        var lists: [ObjectIdentifier: Children] = [:]
        func list(_ tree: Tree) -> ObjectIdentifier {
            let id = ObjectIdentifier(tree)
            if lists[id] == nil { lists[id] = Children(tree: tree, old: tree.children) }
            return id
        }
        // before any cell goes
        for (change, tree) in zip(changes, targets) {
            if case .removed(let element) = change.what {
                #expect(Tree(element).shown == tree.shown)
                lists[list(try at(change.path.dropLast()))]?.gone.insert(try #require(change.path.last).index)
            }
            if case .reordered(let order) = change.what { lists[list(tree)]?.order = order }
        }
        var row: Tree?
        var goneCells: [(Tree, Tree)] = []
        for (change, tree) in zip(changes, targets) {
            switch change.what {
            case .attribute(let name, let old, let new):
                #expect(tree.attributes[Tree.key(name)] == old)
                tree.attributes[Tree.key(name)] = new
            case .text(let old, let new):
                #expect(tree.text == old)
                tree.text = new
            case .namespace(let old, let new):
                #expect(tree.uri == old)
                tree.uri = new
            case .inserted(let element, let before):
                lists[list(tree)]?.new.append((before.upperBound, Tree(element)))
            case .row(let number, let isPlain):
                #expect(isPlain)
                let new = Tree(main, "row", [" r": "\(number)"])
                let place = tree.children.firstIndex { Int($0.attributes[" r"] ?? "") ?? 0 > number }
                lists[list(tree)]?.new.append((place ?? tree.children.count, new))
                row = new
            case .cell(let address, let change):
                let row = tree.local == "sheetData" ? try #require(row) : tree
                let old = Self.cell(row, address)
                #expect((old == nil) == (change.old == nil))
                if let old, let form = change.new {
                    Self.write(form, to: old)
                } else if let old {
                    goneCells.append((row, old))
                } else {
                    let new = Tree(try #require(change.new).element)
                    let place = row.children.firstIndex { cell in
                        let name = cell.attributes[" r"] ?? ""
                        return (name.count, name) > ("\(address)".count, "\(address)")
                    }
                    row.children.insert(new, at: place ?? row.children.count)
                }
            case .removed, .reordered, .declarations, .markup: break
            }
        }
        for list in lists.values {
            var result: [Tree] = []
            if let order = list.order {
                result = order.map { list.old[$0] }
                // told apart only in a part without new ones
                for (_, tree) in list.new { result.append(tree) }
            } else {
                for index in 0...list.old.count {
                    result += list.new.filter { $0.0 == index }.map(\.1)
                    if index < list.old.count, !list.gone.contains(index) { result.append(list.old[index]) }
                }
            }
            list.tree.children = result
        }
        for (row, cell) in goneCells { row.children.removeAll { $0 === cell } }
    }
}

// MARK: - helpers

private func observe(
    _ part: PartName, _ books: PairedBooks, allowsMore: Bool = false,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> [ObservedChange] {
    let pair = try await PairWalk.compare(part, in: books)
    var found: [ObservedChange] = []
    try Alignment.forEachChange(pair, in: books) { found += $0 }
    #expect(found.isEmpty == pair.isSame, sourceLocation: sourceLocation)
    let source = Writer(root: try TreeReader.read(try PairFiles.text(part, books.source)))
    try source.make(found)
    let copy = try TreeReader.read(try PairFiles.text(part, books.copy))
    // a new child among moved ones has no place in the words of a change
    let isLoose =
        found.contains { if case .reordered = $0.what { true } else { false } }
        && found.contains { if case .inserted = $0.what { true } else { false } }
    let isMore = found.contains { if case .cell(_, let change) = $0.what { change.isMore } else { false } }
    #expect(!isMore || allowsMore, sourceLocation: sourceLocation)
    let isRestored = source.root.shown == copy.shown || isLoose || isMore
    if !isRestored { print(found.map(\.shown), source.root.shown.prefix(700), copy.shown.prefix(700)) }
    #expect(isRestored, "\(part.rawValue)", sourceLocation: sourceLocation)
    return found
}

private func observe(
    _ old: String, _ new: String, sourceLocation: SourceLocation = #_sourceLocation
) async throws -> [String] {
    let rest = smallWorkbook().dropLast()
    let books = try PairFiles.books(
        rest + [PackagePart("xl/worksheets/sheet1.xml", old)], rest + [PackagePart("xl/worksheets/sheet1.xml", new)])
    return try await observe(sheetPart, books, sourceLocation: sourceLocation).map(\.shown)
}

/// Without the second opinion: for pairs that no list of changes can tell in full.
private func told(_ old: String, _ new: String) async throws -> [String] {
    let rest = smallWorkbook().dropLast()
    let books = try PairFiles.books(
        rest + [PackagePart("xl/worksheets/sheet1.xml", old)], rest + [PackagePart("xl/worksheets/sheet1.xml", new)])
    var found: [String] = []
    try Alignment.forEachChange(try await PairWalk.compare(sheetPart, in: books), in: books) {
        found += $0.map(\.shown)
    }
    return found
}

extension ObservedChange {
    /// "sheetData.4/row.2 ~A2 f v" and the like.
    fileprivate var shown: String {
        func short(_ text: String?) -> String { text.map { $0.count > 40 ? "\($0.prefix(40))…" : $0 } ?? "nil" }
        let place = path.map { "\($0.name).\($0.index)" }.joined(separator: "/")
        let what =
            switch what {
            case .attribute(let name, let old, let new): "@\(name.local) \(short(old))→\(short(new))"
            case .text(let old, let new): "text \(short(old))→\(short(new))"
            case .namespace: "namespace"
            case .removed: "-"
            case .inserted(let element, let before): "+\(element.name) \(before.lowerBound)...\(before.upperBound)"
            case .reordered(let order): "order \(order)"
            case .cell(let address, let change): "~\(address) \(change.shown)"
            case .row(let number, let isPlain): "+row \(number)\(isPlain ? "" : " more")"
            case .declarations: "xmlns"
            case .markup: "markup"
            }
        return place.isEmpty ? what : "\(place) \(what)"
    }
}

extension CellChange {
    fileprivate var shown: String {
        guard let new else { return "gone" }
        var fields = old == nil ? ["new"] : []
        if new.type != old?.type { fields.append("t") }
        if new.formula?.text != old?.formula?.text || new.formula?.attributes != old?.formula?.attributes {
            fields.append("f")
        }
        if new.value != old?.value { fields.append("v") }
        if new.inline?.bytes != old?.inline?.bytes { fields.append("is") }
        if isMore { fields.append("more") }
        return fields.joined(separator: " ")
    }
}

private func sheet(_ data: String) -> String {
    "<worksheet xmlns=\"\(main)\"><sheetData>\(data)</sheetData></worksheet>"
}

// MARK: - cells

@Suite struct ObservedCellTests {
    private func row(_ cells: String) -> String { sheet("<row r=\"1\"/><row r=\"2\" spans=\"1:3\">\(cells)</row>") }

    @Test(arguments: [
        // a value, a type, a formula
        ("<c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v>2</v></c>", ["~A2 v"]),
        ("<c r=\"A2\"><v>NaN</v></c>", "<c r=\"A2\" t=\"e\"><v>#NUM!</v></c>", ["~A2 t v"]),
        ("<c r=\"A2\" t=\"e\"><f>A1</f><v>1</v></c>", "<c r=\"A2\"><f>A1</f></c>", ["~A2 t v"]),
        ("<c r=\"A2\"><f t=\"shared\" si=\"0\"/><v>1</v></c>", "<c r=\"A2\"><f>A1</f><v>1</v></c>", ["~A2 f"]),
        ("<c r=\"A2\" s=\"3\" t=\"s\"><v>9</v></c>", "<c r=\"A2\" s=\"3\"/>", ["~A2 t v"]),
        ("<c r=\"A2\"><v>1</v></c>", "<c r=\"A2\" t=\"inlineStr\"><is><t>a</t></is></c>", ["~A2 t v is"]),
        (
            "<c r=\"A2\" t=\"inlineStr\"><is><t>ab</t></is></c>", "<c r=\"A2\" t=\"inlineStr\"><is><t>a</t></is></c>",
            ["~A2 is"]
        ),
        // cells by address
        ("<c r=\"A2\"/><c r=\"C2\"/>", "<c r=\"A2\"/><c r=\"B2\"><v>1</v></c><c r=\"C2\"/>", ["~B2 new v"]),
        ("<c r=\"A2\"/><c r=\"B2\"/>", "<c r=\"B2\"/>", ["~A2 gone"]),
        ("<c r=\"B2\"/><c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v>1</v></c><c r=\"B2\"/>", ["order [1, 0]"]),
        ("<c r=\"B2\"/><c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v>2</v></c><c r=\"B2\"/>", ["~A2 v", "order [1, 0]"]),
        ("<c/><c><v>1</v></c>", "<c/><c><v>2</v></c>", ["~B2 v"]),
    ])
    func oneCell(_ old: String, _ new: String, _ expected: [String]) async throws {
        #expect(try await observe(row(old), row(new)) == expected.map { "sheetData.0/row.1 \($0)" })
    }

    /// What no edit of a cell does.
    @Test(arguments: [
        ("<c r=\"A2\" s=\"3\"/>", "<c r=\"A2\"/>", "~A2 more"),
        ("<c r=\"A2\"><v>1</v></c>", "<c r='A2'><v>1</v></c>", "~A2 more"),
        ("<c r=\"A2\"><v>1</v></c>", "<c><v>1</v></c>", "~A2 more"),
        ("<c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v><!--x-->1</v></c>", "~A2 more"),
        ("<c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v>1</v><v>2</v></c>", "~A2 more"),
        ("<c r=\"A2\"><v>1</v></c>", "<c r=\"A2\"><v>1</v><extLst/></c>", "~A2 more"),
        ("<c r=\"A2\"><f>A1</f><v>1</v></c>", "<c r=\"A2\"><v>1</v><f>A1</f></c>", "~A2 more"),
        ("<c r=\"C2\"/>", "<c r=\"C2\"/><c r=\"A2\"/>", "~A2 new more"),
    ])
    func moreThanACell(_ old: String, _ new: String, _ expected: String) async throws {
        #expect(try await told(row(old), row(new)) == ["sheetData.0/row.1 \(expected)"])
    }

    @Test func rows() async throws {
        // with two cells of one address there is no telling them apart, so they are nodes
        #expect(
            try await observe(
                row("<c r=\"A2\"/><c r=\"A2\"><v>1</v></c>"), row("<c r=\"A2\"/><c r=\"A2\"><v>2</v></c>"))
                == ["sheetData.0/row.1/c.1/v.0 text 1→2"])
        #expect(
            try await observe(row("<c r=\"A2\"/>"), row("<c r=\"A2\"/>").replacing("1:3", with: "1:4"))
                == ["sheetData.0/row.1 @spans 1:3→1:4"])
        let cell = "<c r=\"B2\" t=\"inlineStr\"><is><t>a</t></is></c>"
        let two = sheet("<row r=\"1\"/><row r=\"3\"/>")
        #expect(
            try await observe(two, sheet("<row r=\"1\"/><row r=\"2\">\(cell)</row><row r=\"3\"/>"))
                == ["sheetData.0 +row 2", "sheetData.0 ~B2 new t is"])
        #expect(try await observe(two, sheet("<row r=\"3\"/>")) == ["sheetData.0/row.0 -"])
        #expect(
            try await told(two, sheet("<row r=\"1\"/><row r=\"2\" ht=\"9\"/><row r=\"3\"/>"))
                == ["sheetData.0 +row 2 more"])
    }
}

// MARK: - elements

@Suite struct ObservedElementTests {
    private func list(_ items: String) -> String { "<a xmlns:x=\"u\"><l>\(items)</l><z/></a>" }

    @Test(arguments: [
        ("<i n=\"1\"/><i n=\"2\"/>", "<i n=\"1\"/><i n=\"3\"/>", ["/i.1 @n 2→3"]),
        ("<i n=\"1\" m=\"5\"/>", "<i m=\"5\"/>", ["/i.0 @n 1→nil"]),
        ("<i>a</i>", "<i>b</i>", ["/i.0 text a→b"]),
        ("<i> a</i>", "<i>a</i>", ["/i.0 text  a→a"]),
        ("<i/>", "<i>a</i>", ["/i.0 text →a"]),
        ("<i>a&amp;b</i>", "<i>a&#38;b</i>", ["/i.0 markup"]),
        ("<i a='1' b='2'/>", "<i b='2' a='1'/>", ["/i.0 markup"]),
        ("<i a='1'/>", "<i  a='1'/>", ["/i.0 markup"]),
        ("<i/>", "<i></i>", ["/i.0 markup"]),
        ("<i/><j/>", "<i/> <j/>", [" markup"]),
        ("<i/><j/>", "<i/><!-- --><j/>", [" markup"]),
        // gone and new
        ("<i/><j/><k/>", "<i/><k/>", ["/j.1 -"]),
        ("<i/> <j/> <k/>", "<i/>  <k/>", ["/j.1 -"]),
        ("<i/><k/>", "<i/><j/><k/>", [" +j 1...1"]),
        ("<i/><j/>", "<i/><k/>", ["/j.1 -", " +k 1...2"]),
        // of the same ones the first stay
        ("<i/><i/><j/>", "<i/><j/>", ["/i.1 -"]),
        ("<i/><j/><i/>", "<i/>", ["/j.1 -", "/i.2 -"]),
        // moved
        ("<i/><j/>", "<j/><i/>", [" order [1, 0]"]),
        ("<i/><j/><k/>", "<k/><i/><j/>", [" order [2, 0, 1]"]),
        ("<i n=\"1\"/><j/>", "<j/><i n=\"2\"/>", [" order [1, 0]", "/i.0 @n 1→2"]),
        // one name, several of them
        ("<i n=\"1\" m=\"1\"/><i n=\"2\" m=\"2\"/>", "<i n=\"2\" m=\"3\"/>", ["/i.0 -", "/i.1 @m 2→3"]),
        ("<i n=\"1\"/>", "<i n=\"1\" m=\"0\"/><i n=\"1\" m=\"1\"/>", [" +i 1...1", "/i.0 @m nil→0"]),
        // another namespace, all the way down
        ("<i><j><k/></j></i>", "<x:i><x:j><k/></x:j></x:i>", ["/i.0 namespace", "/i.0/j.0 namespace"]),
    ])
    func children(_ old: String, _ new: String, _ expected: [String]) async throws {
        // the children of an element of the second level, and those of one of the first: told by different code
        #expect(
            try await observe(list("<m>\(old)</m>"), list("<m>\(new)</m>")).sorted()
                == expected.map { "l.0/m.0\($0)" }.sorted())
        #expect(try await observe(list(old), list(new)).sorted() == expected.map { "l.0\($0)" }.sorted())
    }

    @Test func whole() async throws {
        func root(_ units: String) -> String { "<a>\(units)</a>" }
        let long = "<l><i/><j/></l>"
        #expect(try await observe(root("<k/>\(long)<z/>"), root("<k/><z/>")) == ["l.1 -"])
        #expect(try await observe(root("<k/>\(long)<z/>"), root("\(long)<k/><z/>")) == ["order [1, 0, 2]"])
        #expect(try await observe(root("<k/><z/>"), root("<k/>\(long)<z/>")) == ["+l 1...1"])
        // an empty element gets its first child, and the other way round
        #expect(try await observe(root("<l/><z/>"), root("\(long)<z/>")) == ["l.0 +i 0...0", "l.0 +j 0...0"])
        #expect(try await observe(root("\(long)<z/>"), root("<l/><z/>")) == ["l.0/i.0 -", "l.0/j.1 -"])
        #expect(try await observe("<a/>", root(long)) == ["+l 0...0"])
        #expect(
            try await observe(root("<l n=\"2\"><i/><j/></l>"), root("<l n=\"1\"><j/></l>")).sorted()
                == ["l.0 @n 2→1", "l.0/i.0 -"])
        // several of one name
        #expect(
            try await observe(
                root("<l n=\"1\"><i a=\"1\"/></l><l n=\"2\"/><l n=\"3\"><i a=\"3\"/></l>"),
                root("<l n=\"1\"><i a=\"4\"/></l><l n=\"3\"><i a=\"5\"/></l>")
            ).sorted() == ["l.0/i.0 @a 1→4", "l.1 -", "l.2/i.0 @a 3→5"])
    }

    @Test func outsideAndPrefixes() async throws {
        #expect(try await observe("<a><l/></a>", "<a><l/></a>\n") == ["markup"])
        #expect(try await observe("<a><l/></a>", "<?xml version=\"1.0\"?><a><l/></a>") == ["markup"])
        #expect(try await told("<a xmlns:p=\"u\"><p:l/></a>", "<a xmlns:p=\"w\"><p:l/></a>") == ["xmlns"])
    }

    /// Anything against anything: whatever is told, made in the source, gives the copy.
    @Test func everythingIsTold() async throws {
        var random = SplitMix(state: 7)
        func element(_ depth: Int) -> String {
            let name = ["i", "j", "k"][Int(random.next() % 3)]
            let attribute = random.next() % 2 == 0 ? " n=\"\(random.next() % 3)\"" : ""
            guard depth > 0 else { return "<\(name)\(attribute)/>" }
            let inside = (0..<(random.next() % 4)).map { _ in element(depth - 1) }.joined()
            return "<\(name)\(attribute)>\(inside)</\(name)>"
        }
        for _ in 0..<400 {
            let units = (0..<3).map { _ in element(2) }
            var other = units
            for _ in 0...(random.next() % 2) { other[Int(random.next() % 3)] = element(2) }
            if random.next() % 3 == 0 { other.swapAt(0, 1) }
            do {
                _ = try await observe("<a>\(units.joined())</a>", "<a>\(other.joined())</a>")
            } catch {
                Issue.record("\(error): \(units.joined()) → \(other.joined())")
            }
        }
    }
}

private struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - the copies of REPAIR-001

@Suite struct ObservedRepairTests {
    @Test func everyFixture() async throws {
        var lines: [String] = []
        for fixture in try RepairFixture.all() {
            let books = try fixture.books()
            for entry in try books.differences() where entry.content == .different {
                let part = try #require(entry.part)
                let found = try await observe(part, books)
                #expect(!found.contains { if case .markup = $0.what { true } else { false } }, "\(fixture.name)")
                lines.append("\(fixture.name) \(part.rawValue): \(found.map(\.shown))")
            }
        }
        if ProcessInfo.processInfo.environment["XLOPT_SHOW"] != nil { print(lines.joined(separator: "\n")) }
        #expect(lines.count > 60)
    }
}

// MARK: - books on disk

private let environment = ProcessInfo.processInfo.environment

/// Not in CI. Only numbers and the names of our own files are printed.
@Suite(.serialized) struct AlignmentCorpusTests {
    /// Every pair of a broken book and a repaired one in the folders of `XLOPT_REPAIR_RUNS`, separated by ":".
    @Test(.enabled(if: environment["XLOPT_REPAIR_RUNS"] != nil)) func repairedBooks() async throws {
        var (pairs, parts, total, more) = (0, 0, 0, 0)
        for folder in (environment["XLOPT_REPAIR_RUNS"] ?? "").split(separator: ":") {
            let files = try FileManager.default.contentsOfDirectory(
                at: URL(filePath: String(folder)), includingPropertiesForKeys: nil
            ).filter { $0.pathExtension.hasPrefix("xls") }.sorted { $0.path < $1.path }
            for source in files where source.path.contains("-before.") || source.path.contains("-00.") {
                let number = source.lastPathComponent.prefix { $0 != "-" } + "-"
                for copy in files where copy.lastPathComponent.hasPrefix(number) && copy != source {
                    pairs += 1
                    let books = try PairedBooks(
                        source: try PairFiles.open(source), copy: try ReadOnlyFile(url: copy), limits: ReadLimits())
                    for entry in try books.differences() where entry.content == .different {
                        let part = try #require(entry.part)
                        let found = try await observe(part, books, allowsMore: true)
                        parts += 1
                        total += found.count
                        // cells that got another style: no fix does that, and two of our experiments did
                        if found.contains(where: { $0.shown.hasSuffix("more") }) { more += 1 }
                        let kinds = found.map { $0.shown.prefix(150) }.joined(separator: " ‖ ").prefix(600)
                        print("PAIR", copy.lastPathComponent, part.rawValue, found.count, kinds)
                    }
                }
            }
        }
        print("pairs \(pairs), parts \(parts), changes \(total), with other changes of cells \(more)")
        #expect(pairs > 0)
    }

    /// `XLOPT_BIG_PAIR`: two files, separated by ":". Time and memory, without the second opinion.
    @Test(.enabled(if: environment["XLOPT_BIG_PAIR"] != nil)) func bigPair() async throws {
        let paths = (environment["XLOPT_BIG_PAIR"] ?? "").split(separator: ":").map(String.init)
        let books = try PairedBooks(
            source: try PairFiles.open(URL(filePath: paths[0])), copy: try ReadOnlyFile(url: URL(filePath: paths[1])),
            limits: ReadLimits())
        let clock = ContinuousClock()
        for entry in try books.differences() where entry.content == .different {
            let start = clock.now
            let pair = try await PairWalk.compare(try #require(entry.part), in: books)
            let compared = clock.now
            var count = 0
            try Alignment.forEachChange(pair, in: books) { count += $0.count }
            print(
                "changes \(count), stretches \(compared - start), changes in \(clock.now - compared), peak \(peak()) MB"
            )
        }
    }

    private func peak() -> Int {
        #if canImport(Darwin)
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Int(usage.ru_maxrss) / 1_048_576
        #else
            return 0
        #endif
    }
}
