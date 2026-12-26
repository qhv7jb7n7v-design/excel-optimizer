import Crypto
import Foundation
import Testing

@testable import XLCore

// The byte reference of REPAIR-001 (`expected.json`, `changed`) against the planner and the cutter, without the module:
// the new content of a part comes from the `splices`, a plain comparison of the two trees gives the edits, and what
// the cutter makes of them must be the reference again, by bytes or, where it says `xml`, as XML.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Expected: Decodable {
    struct Splice: Decodable {
        let offset, length: Int
        let new: New
    }
    /// A long text is told by its length and digest.
    enum New: Decodable {
        private struct Long: Decodable { let units: Int, sha256: String }
        case text(String)
        case long(units: Int, sha256: String)

        init(from decoder: any Decoder) throws {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                self = .text(text)
            } else {
                let long = try Long(from: decoder)
                self = .long(units: long.units, sha256: long.sha256)
            }
        }

        /// The long ones are the beginning of the old text, cut at a space.
        func bytes(insteadOf old: some Collection<UInt8>) throws -> [UInt8] {
            switch self {
            case .text(let text): return Array(text.utf8)
            case .long(let units, let sha256):
                let space = Array(" xml:space=\"preserve\"".utf8)
                let new = space + old.prefix(units - space.count)
                #expect(SHA256.hash(data: Data(new)).map { String(format: "%02x", $0) }.joined() == sha256)
                return new
            }
        }
    }
    struct Part: Decodable {
        let compare: String
        let size: Int
        let splices: [Splice]
    }
    let changed: [String: Part]
    let removed: [String]
    let recalculate: Bool

    static func all() throws -> [String: Expected] {
        let data = try Data(contentsOf: Fixtures.url("REPAIR-001/expected.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let books = object.filter { !$0.key.hasPrefix("_") }
        return try JSONDecoder().decode([String: Expected].self, from: JSONSerialization.data(withJSONObject: books))
    }
}

/// An element of a well-formed part, read by hand: the project's reader gives no names it was not asked for.
private struct Tree: Equatable {
    var name: String
    var attributes: [String: String] = [:]
    var children: [Tree] = []
    /// Around the children, unescaped: one more than children.
    var texts = [""]

    var local: String { String(name.split(separator: ":").last ?? "") }
    var prefix: String { name.contains(":") ? String(name.prefix { $0 != ":" }) : "" }
    var text: String { texts.joined() }

    static func read(_ bytes: [UInt8]) throws -> Tree {
        var open = [Tree(name: "")]
        var index = 0
        func until(_ end: String) throws -> String {
            let mark = Array(end.utf8)
            let start = index
            while index < bytes.count, !bytes[index...].starts(with: mark) { index += 1 }
            try #require(index < bytes.count)
            defer { index += mark.count }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
        while index < bytes.count {
            if bytes[index] != UInt8(ascii: "<") {
                let start = index
                while index < bytes.count, bytes[index] != UInt8(ascii: "<") { index += 1 }
                let last = open.count - 1
                open[last].texts[open[last].texts.count - 1] += plain(
                    String(decoding: bytes[start..<index], as: UTF8.self))
                continue
            }
            if bytes[index...].starts(with: "<?".utf8) {
                _ = try until("?>")
            } else if bytes[index...].starts(with: "<!--".utf8) {
                _ = try until("-->")
            } else if bytes[index...].starts(with: "</".utf8) {
                _ = try until(">")
                let closed = open.removeLast()
                open[open.count - 1].children.append(closed)
                open[open.count - 1].texts.append("")
            } else {
                index += 1
                let tag = try until(">")
                let isEmpty = tag.hasSuffix("/")
                let body = isEmpty ? tag.dropLast() : tag[...]
                var tree = Tree(name: String(body.prefix { !$0.isWhitespace }))
                for match in body.matches(of: /([^\s=]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/) {
                    tree.attributes[String(match.1)] = plain(String(match.2 ?? match.3 ?? ""))
                }
                if isEmpty {
                    open[open.count - 1].children.append(tree)
                    open[open.count - 1].texts.append("")
                } else {
                    open.append(tree)
                }
            }
        }
        return try #require(open.first?.children.first)
    }

    private static func plain(_ text: String) -> String {
        text.replacing(/&(?:#(\d+)|#x([0-9A-Fa-f]+)|(\w+));/) { match -> String in
            if let number = match.1.flatMap({ UInt32($0) }) ?? match.2.flatMap({ UInt32($0, radix: 16) }) {
                return Unicode.Scalar(number).map { String($0) } ?? "?"
            }
            return ["lt": "<", "gt": ">", "amp": "&", "quot": "\"", "apos": "'"][match.3 ?? ""] ?? "?"
        }
    }
}

/// The edits that lead from one tree to the other.
private struct Comparison {
    private struct Unknown: Error { let place: String }

    let part: PartName
    private var declared: [String: String] = [:]
    private(set) var edits: [ContentEdit] = []

    init(_ part: PartName) { self.part = part }

    private mutating func add(_ site: ContentSite, _ operation: ContentOperation) {
        edits.append(ContentEdit(part: part, site: site, operation: operation))
    }

    private func name(_ name: String, isAttribute: Bool) throws -> XMLName {
        let parts = name.split(separator: ":").map(String.init)
        guard parts.count == 2 || !isAttribute else { return XMLName(nil, name) }
        let uri = try #require(declared[parts.count == 2 ? parts[0] : ""])
        return XMLName(XMLNamespace.resolve(uri).0, parts.last ?? "")
    }

    private func element(_ tree: Tree) throws -> SmallElement {
        let attributes = try tree.attributes.sorted { $0.key < $1.key }.map {
            SmallElement.Attribute(try name($0.key, isAttribute: true), $0.value)
        }
        return try #require(
            SmallElement(
                try name(tree.name, isAttribute: false), attributes, text: tree.children.isEmpty ? tree.text : "",
                children: try tree.children.map(element)))
    }

    mutating func compare(_ old: Tree, _ new: Tree, _ path: [NodeStep] = []) throws {
        for (name, uri) in old.attributes where name.hasPrefix("xmlns") {
            declared[name == "xmlns" ? "" : String(name.dropFirst(6))] = uri
        }
        let site = ContentSite.node(path)
        guard old.name == new.name else {
            try #require(old.local == new.local)
            return add(site, .setNamespace(try #require(declared[new.prefix])))
        }
        for key in Set(old.attributes.keys).union(new.attributes.keys).sorted()
        // no module asks for `xml:space`: the core adds it itself
        where old.attributes[key] != new.attributes[key] && key != "xml:space" {
            add(site, .setAttribute(try name(key, isAttribute: true), new.attributes[key]))
        }
        if old.children.isEmpty, new.children.isEmpty {
            if old.text != new.text { add(site, .setText(new.text)) }
            return
        }
        func count(_ trees: [Tree]) -> [Int] { trees.map { tree in trees.count { $0 == tree } } }
        if old.children != new.children, old.children.count == new.children.count,
            old.children.allSatisfy({ tree in new.children.contains(tree) }),
            count(old.children).allSatisfy({ $0 == 1 })
        {
            return add(site, .reorder(new.children.compactMap { old.children.firstIndex(of: $0) }))
        }
        var first = 0
        while first < min(old.children.count, new.children.count), old.children[first] == new.children[first] {
            first += 1
        }
        var (oldEnd, newEnd) = (old.children.count, new.children.count)
        while oldEnd > first, newEnd > first, old.children[oldEnd - 1] == new.children[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        while first < oldEnd || first < newEnd {
            let left = first < oldEnd ? old.children[first] : nil
            let right = first < newEnd ? new.children[first] : nil
            // the one that is gone or new is told by what follows it
            if let left, oldEnd - first > newEnd - first {
                let step = path + [NodeStep(left.local, first)]
                if let right, Self.isSame(left, right) {
                    try pair(left, right, step)
                } else {
                    add(.node(step), .remove)
                    try removeOne(old, new, &first, &oldEnd, newEnd, path)
                    return
                }
            } else if let right, newEnd > oldEnd {
                if let left, Self.isSame(left, right) {
                    try pair(left, right, path + [NodeStep(left.local, first)])
                } else {
                    try insert(right, before: first, into: path)
                    var rest = new
                    rest.children.remove(at: first)
                    var inner = Comparison(part)
                    inner.declared = declared
                    // what is before it is done, and so are the attributes
                    rest.attributes = old.attributes
                    rest.children.replaceSubrange(..<first, with: old.children[..<first])
                    try inner.compare(old, rest, path)
                    edits += inner.edits
                    return
                }
            } else if let left, let right {
                try pair(left, right, path + [NodeStep(left.local, first)])
            }
            first += 1
        }
    }

    /// `old` without the child at `first`, whose removal is noted: the numbers after it are one less there.
    private mutating func removeOne(
        _ old: Tree, _ new: Tree, _ first: inout Int, _ oldEnd: inout Int, _ newEnd: Int, _ path: [NodeStep]
    ) throws {
        var rest = old
        rest.children.remove(at: first)
        rest.attributes = new.attributes
        rest.children.replaceSubrange(..<first, with: new.children[..<first])
        var inner = Comparison(part)
        inner.declared = declared
        try inner.compare(rest, new, path)
        for edit in inner.edits {
            guard case .node(var steps) = edit.site, steps.count > path.count else {
                if case .cell = edit.site { edits.append(edit) } else { throw Unknown(place: "\(edit.site)") }
                continue
            }
            let step = steps[path.count]
            if step.index >= first { steps[path.count] = NodeStep(step.name, step.index + 1) }
            add(.node(steps), edit.operation)
        }
    }

    private static func isSame(_ left: Tree, _ right: Tree) -> Bool {
        guard left.local == right.local else { return false }
        let keys = ["r", "name", "Id", "PartName"]
        return keys.allSatisfy { left.attributes[$0] == right.attributes[$0] }
    }

    private static func address(_ tree: Tree) -> CellAddress? {
        let bytes = Array((tree.attributes["r"] ?? "").utf8)
        return bytes.withUnsafeBufferPointer { XMLCellAddress($0) }.flatMap {
            CellAddress(row: $0.row, column: $0.column)
        }
    }

    private mutating func insert(_ tree: Tree, before: Int, into path: [NodeStep]) throws {
        if tree.local == "c", let address = Self.address(tree) {
            return add(
                .cell(address, .content), .setInlineString(try #require(tree.children.first?.children.first).text))
        }
        add(.node(path), .insert(try element(tree), before: before))
    }

    /// Cells are compared by their fields, as a module names them.
    private mutating func pair(_ old: Tree, _ new: Tree, _ path: [NodeStep]) throws {
        guard old.local == "c", new.local == "c", let address = Self.address(old) else {
            return try compare(old, new, path)
        }
        if new.children.first?.local == "is", old.children.first?.local != "is" {
            return add(
                .cell(address, .content), .setInlineString(try #require(new.children.first?.children.first).text))
        }
        if new.children.isEmpty, !old.children.isEmpty { return add(.cell(address, .content), .remove) }
        if old.children.first?.local == "is" { return try compare(old, new, path) }
        if old.attributes["t"] != new.attributes["t"] {
            add(.cell(address, .type), new.attributes["t"].map { .setText($0) } ?? .remove)
        }
        for (field, name) in [(CellField.formula, "f"), (.value, "v")] {
            let left = old.children.first { $0.local == name }
            let right = new.children.first { $0.local == name }
            if left == right { continue }
            add(.cell(address, field), right.map { .setText($0.text) } ?? .remove)
        }
    }
}

struct ContentCutterFixtureTests {
    @Test func theCutterMakesTheBytesOfTheReference() async throws {
        let books = try Expected.all().filter { !$0.value.changed.isEmpty }
        #expect(books.count == 88)
        var parts = 0
        for (name, expected) in books.sorted(by: { $0.key < $1.key }) {
            do {
                parts += try await check(name, expected)
            } catch {
                Issue.record("\(name): \(error)")
            }
        }
        #expect(parts == 116)
    }

    /// How many parts were compared.
    private func check(_ name: String, _ expected: Expected) async throws -> Int {
        let comment = Comment(rawValue: name)
        let url = Fixtures.url("REPAIR-001/\(name)").standardizedFileURL
        let source = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let package = try #require(source.package as? ZipPackage, comment)
        var wanted: [PartName: [UInt8]] = [:]
        var old: [PartName: [UInt8]] = [:]
        var edits: [ContentEdit] = []
        for (path, change) in expected.changed.sorted(by: { $0.key < $1.key }) {
            let part = PartName(rawValue: "/" + path)
            let bytes = try package.stream(part).readAll(maxBytes: 1 << 24)
            var new = bytes
            for splice in change.splices.sorted(by: { $0.offset > $1.offset }) {
                new.replaceSubrange(
                    splice.offset..<(splice.offset + splice.length),
                    with: try splice.new.bytes(insteadOf: bytes[splice.offset..<(splice.offset + splice.length)]))
            }
            #expect(new.count == change.size, comment)
            wanted[part] = new
            old[part] = bytes
            var comparison = Comparison(part)
            try comparison.compare(try Tree.read(bytes), try Tree.read(new))
            edits += comparison.edits
        }
        let fix = ContentFix(
            id: FixID(.badAddress, 1), place: .workbook, loss: .formula, recalculates: expected.recalculate,
            edits: edits)
        let plan = try ContentPlanner(source).plan(ContentProposal(fixes: [fix]), mode: .repair)
        #expect(plan.removedParts.map(\.rawValue) == expected.removed.map { "/" + $0 }, comment)
        let cuts = try ContentCutter.locate(plan, in: package, limits: ReadLimits())
        #expect(Set(cuts.parts.keys) == Set(wanted.keys), comment)
        for (part, bytes) in wanted {
            let stream = PatchedSource(
                MemoryByteSource(try #require(old[part])), patches: try #require(cuts.parts[part]))
            var made: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                made += buffer[..<count]
            }
            let isEqual = made == bytes
            if expected.changed[String(part.rawValue.dropFirst())]?.compare == "bytes" {
                #expect(isEqual, "\(name) \(part.rawValue)\n\(Self.difference(made, bytes))")
            } else if !isEqual {
                #expect(try Tree.read(made) == Tree.read(bytes), "\(name) \(part.rawValue)")
            }
        }
        return wanted.count
    }

    private static func difference(_ made: [UInt8], _ wanted: [UInt8]) -> String {
        let start = max((zip(made, wanted).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? 0) - 30, 0)
        func piece(_ bytes: [UInt8]) -> String { String(decoding: bytes.dropFirst(start).prefix(150), as: UTF8.self) }
        return piece(made) + "\n" + piece(wanted)
    }
}
