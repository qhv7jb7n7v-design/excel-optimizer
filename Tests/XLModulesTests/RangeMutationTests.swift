import Foundation
import Testing
import XLModules

@testable import XLCore

// Mutations of sheets (design 3.2, 8.1; task T34): a sheet of a RANGE fixture is damaged, then the whole path runs:
// analysis → the plan of every operation → the write with L1 and L2. Only two outcomes are allowed: a refusal, or a
// copy L1 and L2 accepted that holds every value and formula of the source. The second kind damages the written copy
// before it is checked (`Executor.Hooks.written`): the write must refuse it and create no target.
//
// The values are compared by the test itself, without the code under test: its own ZIP walk, the inflate and the XML
// parser of Foundation.
//
// Case `n` is made of the seed and `n` alone, so a failure repeats:
//   XLOPT_RANGE_MUTATION_CASE=<n>        that case only
//   XLOPT_RANGE_MUTATIONS=<count>        a long run of that many cases (release, one process)
//   XLOPT_RANGE_MUTATION_SEED=<number>   another seed
// A case that is running leaves a file named after it in $TMPDIR/xlopt-range-mutation-<process>: after a crash it
// names it. The long run prints the folder; a run that passes removes it.

private let environment = ProcessInfo.processInfo.environment
private let seed = environment["XLOPT_RANGE_MUTATION_SEED"].flatMap(UInt64.init) ?? 0x3_4A11
private let longCount = environment["XLOPT_RANGE_MUTATIONS"].flatMap(Int.init)
private let onlyCase = environment["XLOPT_RANGE_MUTATION_CASE"].flatMap(Int.init)
private let normalCount = 400
/// Far above what a case takes (milliseconds): only a hang reaches it.
private let hangSeconds = 120

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// SplitMix64.
private struct Generator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }
    mutating func pick<Element>(_ elements: [Element]) -> Element { elements[below(elements.count)] }
}

// MARK: - a ZIP of the test's own

/// One entry with its records as they are in the file. No ZIP64: the books here are small.
private struct Entry {
    let name: String
    var local: [UInt8]  // header, data and descriptor
    var central: [UInt8]
    let method: Int
    let data: [UInt8]  // as stored

    var content: [UInt8]? {
        if method == 0 { return data }
        if data.isEmpty { return [] }
        return (try? (Data(data) as NSData).decompressed(using: .zlib)).map { [UInt8]($0 as Data) }
    }
}

private func number(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> Int? {
    guard offset >= 0, offset + width <= bytes.count else { return nil }
    return (0..<width).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
}

private func little(_ value: Int, _ width: Int) -> [UInt8] {
    (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// nil when the file does not read.
private func unzip(_ bytes: [UInt8]) -> [Entry]? {
    var end = bytes.count - 22
    while end >= 0, number(bytes, end, 4) != 0x0605_4b50 { end -= 1 }
    guard end >= 0, let count = number(bytes, end + 10, 2), var at = number(bytes, end + 16, 4) else { return nil }
    let directory = at
    var records: [(central: [UInt8], offset: Int, name: String, method: Int, size: Int)] = []
    for _ in 0..<count {
        guard number(bytes, at, 4) == 0x0201_4b50, let method = number(bytes, at + 10, 2),
            let size = number(bytes, at + 20, 4), let n = number(bytes, at + 28, 2),
            let m = number(bytes, at + 30, 2), let k = number(bytes, at + 32, 2),
            let offset = number(bytes, at + 42, 4), at + 46 + n + m + k <= bytes.count
        else { return nil }
        let name = String(decoding: bytes[at + 46..<at + 46 + n], as: UTF8.self)
        records.append((Array(bytes[at..<at + 46 + n + m + k]), offset, name, method, size))
        at += 46 + n + m + k
    }
    let starts = records.map(\.offset).sorted() + [directory]
    var entries: [Entry] = []
    for record in records {
        guard number(bytes, record.offset, 4) == 0x0403_4b50, let n = number(bytes, record.offset + 26, 2),
            let m = number(bytes, record.offset + 28, 2),
            let next = starts.first(where: { $0 > record.offset }), next <= bytes.count
        else { return nil }
        let from = record.offset + 30 + n + m
        guard from + record.size <= next else { return nil }
        entries.append(
            Entry(
                name: record.name, local: Array(bytes[record.offset..<next]), central: record.central,
                method: record.method, data: Array(bytes[from..<from + record.size])))
    }
    return entries
}

/// The archive again with the content of one entry replaced, under its right CRC and sizes. The method and every
/// other field of its two records stay, so only that content differs: the control of the test sees to it that an
/// unchanged content passes L1. nil when the content does not compress.
private func rezip(_ entries: [Entry], replacing name: String, with content: [UInt8]) -> [UInt8]? {
    var out: [UInt8] = []
    var directory: [UInt8] = []
    for entry in entries {
        var local = entry.local
        var central = entry.central
        if entry.name == name {
            var data = content
            if entry.method != 0 {
                guard let deflated = try? (Data(content) as NSData).compressed(using: .zlib) else { return nil }
                data = [UInt8](deflated as Data)
            }
            // the builder of the tests computes the CRC: it stands at offset 14 of its local header
            let fields =
                Array(zip([PackagePart(name, bytes: content)])[14..<18]) + little(data.count, 4)
                + little(content.count, 4)
            let from = 30 + (number(local, 26, 2) ?? 0) + (number(local, 28, 2) ?? 0)
            var descriptor = Array(local[(from + entry.data.count)...])
            central.replaceSubrange(16..<28, with: fields)
            if (number(local, 6, 2) ?? 0) & 8 == 0 {
                local.replaceSubrange(14..<26, with: fields)
            } else if descriptor.count >= 12 {
                let start = descriptor.count >= 16 ? 4 : 0  // after its signature
                descriptor.replaceSubrange(start..<start + 12, with: fields)
            }
            local = Array(local[..<from]) + data + descriptor
        }
        central.replaceSubrange(42..<46, with: little(out.count, 4))
        out += local
        directory += central
    }
    let offset = out.count
    out += directory
    out += little(0x0605_4b50, 4) + little(0, 4) + little(entries.count, 2) + little(entries.count, 2)
    out += little(directory.count, 4) + little(offset, 4) + little(0, 2)
    return out
}

// MARK: - the values and formulas of a sheet, read apart from the product

/// Every cell that holds something (a value, a formula, an inline string, metadata) with its address, type, style
/// and content, and the formulas of data validation.
private final class CellReader: NSObject, XMLParserDelegate {
    static let namespaces: Set<String> = [
        "http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main",
    ]
    private(set) var cells: [String] = []
    private var row = 0
    private var column = 0
    private var open: (head: String, meta: Bool, content: String)?
    private var path: [String] = []

    func parser(
        _ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        // an element of another namespace is no row and no cell: its content still belongs to the cell around it
        let ours = namespaceURI.map(Self.namespaces.contains) ?? false
        path.append(element)
        switch ours ? element : "" {
        case "row" where open == nil:
            row = attributes["r"].flatMap(Int.init) ?? row + 1
            column = 0
        case "c" where open == nil && path.contains("sheetData"):
            let reference: String
            if let given = attributes["r"] {
                reference = given
                column = given.unicodeScalars.prefix { ("A"..."Z").contains($0) }.prefix(4)
                    .reduce(0) { $0 * 26 + Int($1.value) - 64 }
            } else {
                column += 1
                reference = "R\(row)C\(column)"
            }
            let meta = attributes["cm"] != nil || attributes["vm"] != nil
            let head = "\(reference) t=\(attributes["t"] ?? "n") s=\(attributes["s"] ?? "0")"
            open = (head, meta, "")
        default:
            let inValidation = path.contains("dataValidations") && element.hasPrefix("formula")
            if inValidation { open = ("validation", true, "") }
            if open != nil {
                let attributes = attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                open?.content += "<\(element) \(attributes.joined(separator: " "))>"
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // the text of a value, a formula or a string; blanks between elements are no content
        guard let element = path.last, ["v", "f", "t"].contains(element) || element.hasPrefix("formula") else { return }
        open?.content += string
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        path.removeLast()
        let ours = namespaceURI.map(Self.namespaces.contains) ?? false
        guard let cell = open, ours && element == "c" || (cell.head == "validation" && element.hasPrefix("formula"))
        else {
            return
        }
        if cell.meta || !cell.content.isEmpty { cells.append("\(cell.head) \(cell.content)") }
        open = nil
    }

    static func read(_ bytes: [UInt8]) -> [String]? {
        let reader = CellReader()
        let parser = XMLParser(data: Data(bytes))
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        return parser.parse() ? reader.cells.sorted() : nil
    }
}

private func isSheet(_ name: String) -> Bool {
    name.hasPrefix("xl/worksheets/") && name.hasSuffix(".xml")
}

/// What the copy lost or changed of the source; nil when nothing. `actions` are those of the plan, by part name.
private func difference(source: [UInt8], copy: [UInt8], actions: [String: PartAction]) -> String? {
    guard let before = unzip(source), let after = unzip(copy) else { return "a ZIP the test cannot read" }
    var copies: [String: Entry] = [:]
    for entry in after { copies[entry.name] = entry }
    for entry in before {
        let action = actions["/" + entry.name.lowercased()]
        guard let other = copies[entry.name] else {
            if action == .delete { continue }
            return "\(entry.name) is gone"
        }
        guard let content = entry.content, let result = other.content else { return "\(entry.name) does not inflate" }
        if content == result { continue }
        if isSheet(entry.name) {
            guard let cells = CellReader.read(content) else {
                return "\(entry.name) was changed although the source does not parse"
            }
            guard let kept = CellReader.read(result) else { return "\(entry.name) of the copy does not parse" }
            if cells != kept {
                let lost = Set(cells).subtracting(kept).sorted().prefix(3)
                let new = Set(kept).subtracting(cells).sorted().prefix(3)
                return "\(entry.name): \(cells.count) → \(kept.count) cells, lost \(lost), new \(new)"
            }
        } else if case .edit? = action {
            continue  // relationships and content types of a deleted part
        } else {
            return "\(entry.name) differs"
        }
    }
    return nil
}

// MARK: - mutations of the XML of a sheet

private let alphabet = Array("<>\"'/=&;:# \n0123456789ABCXZabcrstvf!?[]-".utf8) + [0x00, 0xC3, 0xFF]

private let bigNumbers = [
    "0", "-1", "1", "16384", "16385", "1048576", "1048577", "2147483648", "4294967296", "99999999999999999999",
    "1e309", "007", "",
]

private let alienNames = ["zz:r", "zz:a", "x14ac:q", "mc:Ignorable", "xml:space", "r", "s", "c", "row", "v", "f"]

private let insertions = [
    "<v>77</v>", "<f>A1+1</f>", "<f t=\"shared\" si=\"0\"/>", "<is><t>kept</t></is>", "<c r=\"XFD1048576\"/>",
    "<c><v>5</v></c>", "<row r=\"1048576\" s=\"1\" customFormat=\"1\"/>", "<extLst><ext uri=\"u\"/></extLst>",
    "<zz:a xmlns:zz=\"urn:zz\"/>", "<!-- c -->", "<![CDATA[<c>]]>", "<?pi?>",
]

/// The ranges of the tags `<…>`.
private func tags(_ bytes: [UInt8]) -> [Range<Int>] {
    var found: [Range<Int>] = []
    var start: Int?
    for (index, byte) in bytes.enumerated() {
        if byte == UInt8(ascii: "<") {
            start = index
        } else if byte == UInt8(ascii: ">"), let from = start {
            found.append(from..<index + 1)
            start = nil
        }
    }
    return found
}

/// The ranges of `name="value"` in one tag, and of the value inside.
private func attributes(_ bytes: [UInt8], in tag: Range<Int>) -> [(whole: Range<Int>, value: Range<Int>)] {
    var found: [(Range<Int>, Range<Int>)] = []
    var index = tag.lowerBound
    while index < tag.upperBound {
        guard bytes[index] == UInt8(ascii: "="), index + 1 < tag.upperBound, bytes[index + 1] == UInt8(ascii: "\"")
        else {
            index += 1
            continue
        }
        var name = index
        while name > tag.lowerBound, bytes[name - 1] != 0x20 { name -= 1 }
        var close = index + 2
        while close < tag.upperBound, bytes[close] != UInt8(ascii: "\"") { close += 1 }
        guard close < tag.upperBound else { break }
        found.append((name..<close + 1, index + 2..<close))
        index = close + 1
    }
    return found
}

private func digitRuns(_ bytes: [UInt8]) -> [Range<Int>] {
    var found: [Range<Int>] = []
    var start: Int?
    for (index, byte) in bytes.enumerated() {
        if byte >= 48 && byte <= 57 {
            if start == nil { start = index }
        } else if let from = start {
            found.append(from..<index)
            start = nil
        }
    }
    return found
}

/// One mutation; returns what it did, for the message of a failure.
private func mutate(_ bytes: inout [UInt8], _ random: inout Generator) -> String {
    let all = tags(bytes)
    let position = random.below(bytes.count)
    // the order of the cases is the order of the kinds: a failure repeats only while it stays
    switch random.below(16) {
    case 0:
        let byte = random.pick(alphabet)
        bytes[position] = byte
        return "byte \(byte) at \(position)"
    case 1:
        let byte = random.pick(alphabet)
        bytes.insert(byte, at: position)
        return "insert \(byte) at \(position)"
    case 2:
        bytes.remove(at: position)
        return "delete the byte at \(position)"
    case 3:
        bytes.removeSubrange(position...)
        return "cut at \(position)"
    case 4 where !all.isEmpty:
        let tag = random.pick(all)
        bytes.insert(contentsOf: bytes[tag], at: tag.lowerBound)
        return "repeat the tag at \(tag)"
    case 5 where all.count > 1:
        let one = random.below(all.count)
        let other = random.below(all.count)
        let (first, second) = (all[min(one, other)], all[max(one, other)])
        guard first != second else { return "nothing" }
        let (a, b) = (Array(bytes[first]), Array(bytes[second]))
        bytes.replaceSubrange(second, with: a)
        bytes.replaceSubrange(first, with: b)
        return "swap the tags at \(first) and \(second)"
    case 6, 7:
        let tag = all.isEmpty ? 0..<0 : random.pick(all)
        let found = attributes(bytes, in: tag)
        guard !found.isEmpty else { return "nothing" }
        if random.below(2) == 0 || found.count == 1 {
            let attribute = random.pick(found)
            bytes.insert(contentsOf: [0x20] + bytes[attribute.whole], at: attribute.whole.upperBound)
            return "repeat the attribute at \(attribute.whole)"
        }
        let (first, second) = (found[0], found[found.count - 1])
        let (a, b) = (Array(bytes[first.whole]), Array(bytes[second.whole]))
        bytes.replaceSubrange(second.whole, with: a)
        bytes.replaceSubrange(first.whole, with: b)
        return "swap the attributes at \(first.whole) and \(second.whole)"
    case 8, 9:
        let runs = digitRuns(bytes)
        guard !runs.isEmpty else { return "nothing" }
        let run = random.pick(runs)
        let value = random.pick(bigNumbers)
        bytes.replaceSubrange(run, with: Array(value.utf8))
        return "number \(value) at \(run)"
    case 10 where !all.isEmpty:
        // the name of a tag or of an attribute becomes another one
        let tag = random.pick(all)
        let name = random.pick(alienNames)
        let found = attributes(bytes, in: tag)
        if let attribute = found.isEmpty || random.below(2) == 0 ? nil : random.pick(found) {
            let equals = attribute.value.lowerBound - 2
            bytes.replaceSubrange(attribute.whole.lowerBound..<equals, with: Array(name.utf8))
            return "attribute name \(name) at \(attribute.whole.lowerBound)"
        }
        var from = tag.lowerBound + 1
        if from < tag.upperBound, bytes[from] == UInt8(ascii: "/") { from += 1 }
        var to = from
        while to < tag.upperBound - 1, bytes[to] != 0x20, bytes[to] != UInt8(ascii: "/") { to += 1 }
        bytes.replaceSubrange(from..<to, with: Array(name.utf8))
        return "tag name \(name) at \(from)"
    case 11 where !all.isEmpty, 12 where !all.isEmpty:
        // well-formed additions: these reach the write more often than damaged bytes
        let tag = random.pick(all)
        var text = random.pick(insertions)
        var at = tag.upperBound
        // `<c …/>` gets a child: an empty cell past the data becomes one with data
        if random.below(2) == 0, bytes[tag].starts(with: Array("<c ".utf8)), bytes[tag].dropLast().last == 0x2F {
            bytes.remove(at: tag.upperBound - 2)
            at -= 1
            text = random.pick(["<v>7</v>", "<f>1+1</f>"]) + "</c>"
        }
        bytes.insert(contentsOf: Array(text.utf8), at: at)
        return "insert \(text) at \(at)"
    case 13 where !all.isEmpty:
        let tag = random.pick(all)
        let added = random.pick([
            " s=\"1\"", " cm=\"1\"", " ph=\"1\"", " t=\"s\"", " customFormat=\"1\"", " hidden=\"1\"", " zz=\"1\"",
            " r=\"A1\"", " r=\"ZZ9999\"", " spans=\"1:16385\"",
        ])
        var at = tag.upperBound - 1
        if at > tag.lowerBound, bytes[at - 1] == 0x2F { at -= 1 }
        bytes.insert(contentsOf: Array(added.utf8), at: at)
        return "attribute\(added) at \(at)"
    case 14 where all.count > 1:
        // a run of tags leaves, or comes again elsewhere
        let from = random.below(all.count)
        let to = min(all.count - 1, from + random.below(6))
        let range = all[from].lowerBound..<all[to].upperBound
        if random.below(2) == 0 {
            bytes.removeSubrange(range)
            return "remove \(range)"
        }
        let copy = Array(bytes[range])
        let at = random.pick(all).upperBound
        bytes.insert(contentsOf: copy, at: at)
        return "copy \(range) to \(at)"
    default:
        // an element comes wrapped in an alternative
        guard !all.isEmpty else { return "nothing" }
        let tag = random.pick(all)
        let open =
            "<mc:AlternateContent xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\">"
            + "<mc:Fallback>"
        bytes.insert(contentsOf: Array("</mc:Fallback></mc:AlternateContent>".utf8), at: tag.upperBound)
        bytes.insert(contentsOf: Array(open.utf8), at: tag.lowerBound)
        return "wrap the tag at \(tag)"
    }
}

// MARK: - the path

private let optimizers: [any Optimizer] =
    ModuleCatalog.optimizers02 + [RangeTrimOptimizer(), LineStyleOptimizer(), RuleMergeOptimizer()]

private struct Outcome {
    /// For the counts: what happened.
    var kind: String
    var edited = false
    /// Why the case fails.
    var failure: String?
    /// Accepted damage that changed no content: counted and shown.
    var note: String?
    /// What a refusal of the write said: shown by the long run.
    var detail: String?
}

/// Analysis, every operation, every confirmation, the write. `damage` gets the written temporary file.
private func path(
    _ bytes: [UInt8], extension pathExtension: String, damage: (@Sendable (URL) -> Void)? = nil,
    check: (_ plan: ExecutionPlan, _ result: [UInt8]) -> Outcome
) async throws -> Outcome {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-mutation-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(path: "source.\(pathExtension)")
    let target = folder.appending(path: "target.\(pathExtension)")
    try Data(bytes).write(to: source)

    let analysis = try await AnalysisRunner(
        analyzers: [RangeAnalyzer()], limits: ReadLimits(), log: SilentLog()
    ).run(source)
    if let failed = analysis.snapshot.modules.first(where: { $0.status != .completed }) {
        return Outcome(kind: "moduleFailed", failure: "analysis: \(failed.module.rawValue) failed")
    }
    guard let gate = analysis.preflight, let context = gate.context, let package = gate.package,
        gate.policy.writeScope != .none
    else { return Outcome(kind: "refused: not writable") }
    if !gate.policy.writeBlockers.isEmpty { return Outcome(kind: "refused: blocked") }
    var opportunities: [OptimizationOpportunity] = []
    for optimizer in optimizers {
        do {
            opportunities += try await optimizer.propose(package, context: context).opportunities
        } catch {
            return Outcome(kind: "proposeThrew", failure: "\(optimizer.id.rawValue) threw \(type(of: error))")
        }
    }
    if opportunities.isEmpty { return Outcome(kind: "refused: nothing offered") }
    let plan: ExecutionPlan
    do {
        plan = try Planner(policy: gate.policy, opportunities: opportunities)
            .plan(selection: Set(opportunities.map(\.id)))
    } catch {
        return Outcome(kind: "refused: plan \("\(error)".prefix { $0 != "(" })")
    }
    let request = ExecutionRequest(
        plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
        source: source)
    var hooks = Executor.Hooks()
    if let damage { hooks.written = damage }
    do {
        _ = try await Executor.execute(
            request, source: gate, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
    } catch {
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        var outcome = Outcome(kind: "refused: \("\(error)".prefix { $0 != "(" })")
        outcome.detail = "\(error)"
        if left != [source.lastPathComponent] { outcome.failure = "after \(outcome.kind) the folder holds \(left)" }
        return outcome
    }
    if try [UInt8](Data(contentsOf: source)) != bytes { return Outcome(kind: "written", failure: "source changed") }
    var outcome = check(plan, [UInt8](try Data(contentsOf: target)))
    outcome.edited = plan.changes.contains { if case .editSheet = $0.action { true } else { false } }
    return outcome
}

private struct Fixture: Sendable {
    let name: String
    let pathExtension: String
    let entries: [PackagePart]
}

private func loadFixtures() throws -> [Fixture] {
    try ["RANGE-001", "RANGE-002", "RANGE-003"].flatMap { card in
        try Fixtures.files(card).filter { ["xlsx", "xlsm"].contains($0.pathExtension) }.map { url in
            let entries = try #require(unzip([UInt8](Data(contentsOf: url))), "\(url.lastPathComponent)")
            return Fixture(
                name: "\(card)/\(url.lastPathComponent)", pathExtension: url.pathExtension,
                entries: try entries.map { PackagePart($0.name, bytes: try #require($0.content)) })
        }
    }
}

/// Case `n`: the fixtures of the pool in turn; every fifth case damages the written copy instead of the source.
private func run(_ n: Int, _ fixtures: [Fixture]) async throws -> (text: String, outcome: Outcome) {
    var random = Generator(state: seed &+ UInt64(n) &* 0xD1B5_4A32_D192_ED03)
    let fixture = fixtures[n % fixtures.count]
    if n % 5 == 4 { return try await damagedCopy(fixture, &random, n) }

    var entries = fixture.entries
    let sheets = entries.indices.filter { isSheet(entries[$0].name) && !entries[$0].data.isEmpty }
    guard !sheets.isEmpty else { return ("\(fixture.name): no sheet", Outcome(kind: "no sheet")) }
    let sheet = random.pick(sheets)
    var done: [String] = []
    for _ in 0..<random.pick([1, 1, 1, 2, 3]) where !entries[sheet].data.isEmpty {
        done.append(mutate(&entries[sheet].data, &random))
    }
    let bytes = zip(entries)
    let outcome = try await path(bytes, extension: fixture.pathExtension) { plan, result in
        var outcome = Outcome(kind: "written")
        var actions: [String: PartAction] = [:]
        for change in plan.changes { actions[change.part.asciiLowercased] = change.action }
        outcome.failure = difference(source: bytes, copy: result, actions: actions)
        return outcome
    }
    return ("\(fixture.name) \(entries[sheet].name): \(done.joined(separator: "; "))", outcome)
}

/// The second kind: the source is the fixture as it is, the written copy is damaged before L1 reads it.
private func damagedCopy(
    _ fixture: Fixture, _ random: inout Generator, _ n: Int
) async throws -> (text: String, outcome: Outcome) {
    let bytes = zip(fixture.entries)
    let kind = random.below(3)
    let choice = random.next()
    let box = Box()
    let damage: @Sendable (URL) -> Void = { url in
        guard let data = try? Data(contentsOf: url) else { return }
        var copy = [UInt8](data)
        box.good = copy
        var random = Generator(state: choice)
        if kind == 0, let entries = unzip(copy) {
            // the content of a sheet, with the right CRC: an edited one if the plan made any
            let sheets = entries.filter { isSheet($0.name) }
            guard !sheets.isEmpty else { return }
            let edited = sheets.filter { entry in
                fixture.entries.first { $0.name == entry.name }?.data != entry.content
            }
            let target = random.pick(edited.isEmpty ? sheets : edited)
            guard var content = target.content, !content.isEmpty else { return }
            let before = content
            box.text = "content of \(target.name): \(mutate(&content, &random))"
            guard content != before, let again = rezip(entries, replacing: target.name, with: content) else { return }
            copy = again
        } else {
            let position = random.below(copy.count)
            switch random.below(4) {
            case 0:
                copy[position] ^= 1 << random.below(8)
                box.text = "a bit of the file at \(position)"
            case 1:
                copy.insert(random.pick(alphabet), at: position)
                box.text = "a byte inserted into the file at \(position)"
            case 2:
                copy.remove(at: position)
                box.text = "a byte of the file removed at \(position)"
            default:
                copy.removeSubrange(position...)
                box.text = "the file cut at \(position)"
            }
        }
        box.damaged = copy != box.good
        try? Data(copy).write(to: url)
    }
    let outcome = try await path(bytes, extension: fixture.pathExtension, damage: damage) { _, result in
        guard box.damaged else { return Outcome(kind: "copy left as it was") }
        // accepted damage: only bytes of the ZIP records that change no part may pass
        let same: ([Entry]?) -> [String: [UInt8]?]? = { entries in
            entries.map { Dictionary($0.map { ($0.name, $0.content) }) { first, _ in first } }
        }
        guard let good = same(unzip(box.good)), let kept = same(unzip(result)), good == kept else {
            return Outcome(kind: "damaged copy accepted", failure: "a damaged copy was committed")
        }
        return Outcome(kind: "damaged copy accepted", note: "the parts are the same")
    }
    return ("\(fixture.name), copy: \(box.text)", outcome)
}

/// What the hook tells the case; the hook and the case never run at once.
private final class Box: @unchecked Sendable {
    var good: [UInt8] = []
    var text = "the write did not reach the copy"
    var damaged = false
}

/// Of this process alone: two runs at once do not touch each other's markers.
private let running = FileManager.default.temporaryDirectory
    .appending(path: "xlopt-range-mutation-\(ProcessInfo.processInfo.processIdentifier)")

/// The case under a watchdog, named by a file while it runs.
private func guarded(_ n: Int, _ fixtures: [Fixture]) async throws -> (n: Int, text: String, outcome: Outcome) {
    let marker = running.appending(path: "case-\(n)")
    try Data("\(fixtures[n % fixtures.count].name) seed \(seed)\n".utf8).write(to: marker)
    let watchdog = DispatchWorkItem {
        FileHandle.standardError.write(
            Data("HANG: case \(n) of seed \(seed), \(fixtures[n % fixtures.count].name)\n".utf8))
        abort()
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(hangSeconds), execute: watchdog)
    defer {
        watchdog.cancel()
        try? FileManager.default.removeItem(at: marker)
    }
    let result = try await run(n, fixtures)
    return (n, result.text, result.outcome)
}

@Suite("Mutations of the sheets of the RANGE fixtures")
struct RangeMutationTests {
    /// The check of the values can see a loss at all.
    @Test func theReaderOfTheTestSeesValuesAndFormulas() throws {
        func sheet(_ cells: String) -> [String]? {
            let open = "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
            return CellReader.read(Array("\(open)<row r=\"2\">\(cells)</row></sheetData></worksheet>".utf8))
        }
        let full = try #require(sheet("<c r=\"A2\" t=\"s\"><v>1</v></c><c><f>A1+1</f></c><c r=\"C2\" s=\"3\"/>"))
        #expect(full == ["A2 t=s s=0 <v >1", "R2C2 t=n s=0 <f >A1+1"])
        #expect(sheet("<c r=\"A2\" t=\"s\"><v>1</v></c><c><f>A1+2</f></c>") != full)
        #expect(sheet("<c r=\"A2\" t=\"s\"><v>1</v></c>") != full)
        #expect(sheet("<c") == nil)
        #expect(sheet("<c xmlns=\"\"><v>1</v></c>") == [])
        func book(_ cells: String) -> [UInt8] {
            let open = "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
            return zip([PackagePart("xl/worksheets/sheet1.xml", "\(open)\(cells)</sheetData></worksheet>")])
        }
        let source = book("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>")
        #expect(difference(source: source, copy: source, actions: [:]) == nil)
        #expect(
            difference(source: source, copy: book("<row r=\"1\"><c r=\"A1\"><v>2</v></c></row>"), actions: [:]) != nil)
        #expect(difference(source: source, copy: book(""), actions: [:]) != nil)
    }

    /// Without this the refusals of damaged content would say nothing: the repacking alone could be what L1 refuses.
    @Test func aCopyRepackedWithTheSameContentIsAccepted() async throws {
        let repack: @Sendable (URL) -> Void = { url in
            guard let data = try? Data(contentsOf: url), var entries = unzip([UInt8](data)) else { return }
            for name in entries.map(\.name).filter(isSheet) {
                guard let content = entries.first(where: { $0.name == name })?.content,
                    let again = rezip(entries, replacing: name, with: content), let read = unzip(again)
                else { return }
                entries = read
                try? Data(again).write(to: url)
            }
        }
        var written = 0
        // every third one: enough for the control, and the set stays short
        for (index, fixture) in try loadFixtures().enumerated() where index % 3 == 0 {
            let outcome = try await path(
                zip(fixture.entries), extension: fixture.pathExtension,
                damage: repack
            ) { _, _ in Outcome(kind: "written") }
            if outcome.kind == "written" { written += 1 }
            #expect(["written", "refused: nothing offered"].contains(outcome.kind), "\(fixture.name)")
        }
        #expect(written >= 12)
    }

    @Test func aRefusalOrACopyWithEveryValue() async throws {
        let fixtures = try loadFixtures()
        #expect(fixtures.count >= 70)
        try FileManager.default.createDirectory(at: running, withIntermediateDirectories: true)
        // Without a mutation the path writes most fixtures: the test is not about a path that always refuses. A
        // fixture that writes is taken three times as often, so that more cases reach the write.
        var pool: [Fixture] = []
        var writable = 0
        for fixture in fixtures {
            let outcome = try await path(zip(fixture.entries), extension: fixture.pathExtension) { _, _ in
                Outcome(kind: "written")
            }
            #expect(outcome.failure == nil, "\(fixture.name)")
            if outcome.kind == "written" { writable += 1 }
            pool += Array(repeating: fixture, count: outcome.kind == "written" ? 3 : 1)
        }
        #expect(writable >= 40)

        if longCount != nil {
            print("MUTATIONS markers in \(running.path)")
            fflush(stdout)
        }
        let cases = onlyCase.map { [$0] } ?? Array(0..<(longCount ?? normalCount))
        var counts: [String: Int] = [:]
        var failures: [String] = []
        var notes: [String] = []
        var edited = 0
        var details: [String: [String]] = [:]
        try await withThrowingTaskGroup(of: (n: Int, text: String, outcome: Outcome).self) { group in
            var next = cases.makeIterator()
            func start() {
                guard let n = next.next() else { return }
                group.addTask { [pool] in try await guarded(n, pool) }
            }
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount { start() }
            for try await (n, text, outcome) in group {
                let copy = n % 5 == 4 ? "copy " : "source "
                counts[copy + outcome.kind, default: 0] += 1
                if let detail = outcome.detail, n % 5 != 4 {
                    details[outcome.kind, default: []].append("case \(n) \(text) — \(detail.prefix(600))")
                }
                if outcome.edited { edited += 1 }
                if let failure = outcome.failure { failures.append("case \(n) (seed \(seed)) \(text) — \(failure)") }
                if let note = outcome.note { notes.append("case \(n) \(text) — \(note)") }
                if onlyCase != nil { print(text, outcome) }
                start()
            }
        }
        if longCount != nil || onlyCase != nil {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print(
                "MUTATIONS \(cases.count), writable fixtures \(writable) of \(fixtures.count), seed \(seed), with an edited sheet \(edited), peak \(usage.ru_maxrss)"
            )
            for (kind, count) in counts.sorted(by: { $0.key < $1.key }) { print("MUTATIONS   \(count) \(kind)") }
            for (_, examples) in details.sorted(by: { $0.key < $1.key }) {
                for example in examples.sorted().prefix(30) { print("MUTATIONS detail \(example)") }
            }
            for note in notes.sorted().prefix(20) { print("MUTATIONS note \(note)") }
            print("MUTATIONS notes \(notes.count), failures \(failures.count)")
        }
        // a folder that is already gone is no failure; after a failed run it stays to be looked at
        if failures.isEmpty { try? FileManager.default.removeItem(at: running) }
        #expect(failures.isEmpty, "\(failures.count):\n\(failures.sorted().prefix(40).joined(separator: "\n"))")
    }
}
