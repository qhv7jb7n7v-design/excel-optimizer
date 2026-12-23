import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// L2 of names never finds what the search of the module does not (design 4.2, 7.2), or a right copy would be refused.
// The two share no code, so this is the only place where both are asked.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let schemas = "http://schemas.openxmlformats.org/"
private let main = schemas + "spreadsheetml/2006/main"
private let office = schemas + "officeDocument/2006/relationships"

/// SplitMix64: the same texts in every run, so that a failure can be repeated.
private struct Repeatable: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private let words = ["Rate", "Итог", "Größe", "İd", "x.y", "_a", "Q1_2", "имя\u{301}"]

/// `words` as names of a book: what the module and L2 find of them.
private struct BothSearches {
    let search: WordSearch
    let numbers: [Int]
    let removed: [RemovedNames]

    init() throws {
        var builder = NameTable.Builder()
        for word in words { builder.add(word, localSheetId: nil, isHidden: false, isMacro: false, body: "1") }
        let table = builder.finished()
        search = WordSearch(names: table, hasLinks: true)
        numbers = try words.map { try #require(table.text(of: $0)) }
        removed = words.map { RemovedNames([RemovedNames.hash(of: $0)]) }
    }

    func module(_ formula: String) -> WordUse {
        let collector = WordCollector(search)
        collector.formula(formula, .plain)
        return collector.finish()
    }

    func moduleInText(_ text: String) -> TextSet {
        let collector = WordCollector(search)
        collector.other(text)
        return collector.finish().texts
    }

    func l2(_ formula: String, calls word: Int) -> Bool {
        var formula = formula
        return formula.withUTF8(removed[word].areCalled)
    }
}

/// A formula by the grammar Excel writes, with headings of columns, titles of sheets and texts escaped as it does, and
/// with what is really in it.
private struct ValidFormula {
    private(set) var text = ""
    private(set) var called: Set<Int> = []
    /// Called in a spelling L2 does not compare: it folds case one letter to one, and `ß` has two capitals.
    private(set) var isSharpS = false
    private(set) var links = 0
    private var generator: Repeatable

    init(_ generator: inout Repeatable) {
        self.generator = generator
        text = expression(depth: 0)
        generator = self.generator
    }

    private mutating func pick<T>(_ items: [T]) -> T { items[Int.random(in: items.indices, using: &generator)] }

    private mutating func characters(_ count: ClosedRange<Int>) -> String {
        let all = [
            "'", "[", "]", "#", "\"", "!", "1", "0", " ", "a", "S", ":", ",", "(", "İ", "@", "Rate", "[1]", "'S'!",
            "x.y", "$", "&",
        ]
        return (0..<Int.random(in: count, using: &generator)).map { _ in pick(all) }.joined()
    }

    private mutating func column() -> String {
        characters(1...5).map { "[]#'@".contains($0) ? "'\($0)" : String($0) }.joined()
    }

    private mutating func title() -> String {
        var title = Substring(characters(1...5).filter { !"[]:*?/\\".contains($0) })
        while title.first == "'" { title.removeFirst() }
        while title.last == "'" { title.removeLast() }
        return title.isEmpty ? "S" : String(title).replacing("'", with: "''")
    }

    private mutating func table() -> String {
        switch Int.random(in: 0..<7, using: &generator) {
        case 0: "T[\(column())]"
        case 1: "T[[#This Row],[\(column())]]"
        case 2: "T[@[\(column())]]"
        case 3: "T[[\(column())]:[\(column())]]"
        case 4: "T[[#Headers],[#Data],[\(column())]]"
        case 5: "T[#All]"
        default: "[@[\(column())]]"
        }
    }

    private mutating func name(isOwn: Bool) -> String {
        let word = Int.random(in: words.indices, using: &generator)
        let isUpper = Bool.random(using: &generator)
        if isOwn {
            called.insert(word)
            if isUpper, words[word].contains("ß") { isSharpS = true }
        } else {
            links += 1
        }
        return isUpper ? words[word].uppercased() : words[word]
    }

    private mutating func operand(depth: Int) -> String {
        switch Int.random(in: 0..<15, using: &generator) {
        case 0, 1: return name(isOwn: true)
        case 2: return "S!" + name(isOwn: true)
        case 3, 4: return "'\(title())'!" + name(isOwn: true)
        case 5: return "[1]S!" + name(isOwn: false)
        case 6: return "'[1]\(title())'!" + name(isOwn: false)
        case 7: return "[1]!" + name(isOwn: false)
        case 8, 9, 10: return table()
        case 11: return "\"" + characters(0...4).replacing("\"", with: "\"\"") + "\""
        case 12:
            return pick([
                "#REF!", "#N/A", "S!#REF!", "#DIV/0!", "{1,\"a'\"}", "S:'S 1'!A1", "'S 1:S 2'!A1", "S:T!A1", "A1:B2",
                "$A$1",
            ])
        default:
            return depth > 2 ? "1" : "SUM(" + expression(depth: depth + 1) + "," + expression(depth: depth + 1) + ")"
        }
    }

    private mutating func expression(depth: Int) -> String {
        var text = operand(depth: depth)
        for _ in 0..<Int.random(in: 0...3, using: &generator) {
            text += pick(["+", "&", " ", ":", ",", "=", "\n", "%+", "<>", "-"]) + operand(depth: depth)
        }
        return text
    }
}

@Suite struct L2NestingTests {
    /// Every place L2 reads, each with a name of its own, in a part and in a sheet: the module offers none of them.
    @Test func everyPlaceOfL2HoldsAName() async throws {
        let uris = Dictionary(
            XMLNamespace.known.filter { $0.conformance != .strict }.map { ($0.namespace, $0.uri) },
            uniquingKeysWith: { first, _ in first })
        var places: [(XMLName, isText: Bool)] = L2Places.texts.map { ($0, true) }
        places += L2Places.attributes.map { ($0, false) }
        // the numbers of the names go on, so that each has one place
        var count = 0
        func body() throws -> String {
            try places.map { place, isText in
                count += 1
                guard isText else { return "<o:x xmlns:o=\"urn:o\" \(place.localName)=\"Used\(count)\"/>" }
                let uri = try #require(place.namespace.flatMap { uris[$0] })
                return "<o:\(place.localName) xmlns:o=\"\(uri)\">Used\(count)*2</o:\(place.localName)>"
            }.joined()
        }
        let part = "<x xmlns=\"urn:x\">\(try body())</x>"
        count += 1
        let pivot =
            "<pivotCacheDefinition xmlns=\"\(main)\"><worksheetSource name=\"Used\(count)\"/>"
            + "</pivotCacheDefinition>"
        let sheet = "<worksheet xmlns=\"\(main)\"><sheetData/>\(try body())</worksheet>"
        count += 1
        let address = "#%55sed\(count)"
        let names = (1...count).map { "Used\($0)" }

        let use = try await use(names: names + ["Free"], sheet: sheet, parts: [part, pivot], address: address)
        let basis = try #require(use.basis, "\(use.obstacles)")
        #expect(basis.candidates.map { Int($0.index) } == [count])

        // L2 does find them, each in its place
        func finds(_ name: String, in text: String) throws -> Bool {
            let reader = MentionReader(names: RemovedNames([RemovedNames.hash(of: name)]), targets: nil)
            try reader.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
            return reader.callsRemovedName
        }
        for name in names.dropLast() {
            #expect(try [part, pivot, sheet].contains { try finds(name, in: $0) }, "\(name)")
        }
        #expect(try ![part, pivot, sheet].contains { try finds("Free", in: $0) })
    }

    /// Texts where L2 finds a word and the module does not. They may stay so, for no formula holds them: a text in
    /// single quotes is the title of a sheet, never empty, and `!` follows it. `''` with a title right behind it is
    /// neither a title nor an operator. All such texts of up to 7 of these pieces have been looked at.
    static let broken = ["''Rate'!", "'1'Rate'!", "'['Rate'!", "'' Rate'!"]

    @Test(arguments: broken) func whereL2IsStricter(text: String) throws {
        let both = try BothSearches()
        #expect(both.l2(text, calls: 0) && !both.module(text).texts.contains(both.numbers[0]))
    }

    /// Any word L2 finds in a formula, a macro or a query the module finds too, in broken texts as well.
    @Test func everyWordOfL2IsAWordOfTheModule() throws {
        let both = try BothSearches()
        let pieces =
            words + words.map { $0.uppercased() } + words.map { $0.lowercased() } + [
                "[1]", "S!", "'S 1'!", "'", "\"", "(", ")", "[", "]", ":", "+", " ", ",", "#REF!", "@", "\n", "\t", ".",
                "%", "\u{A0}", "\u{2009}", "\u{3000}", "{", "\\", "?", "T[", "INDIRECT(", "1",
            ]
        var generator = Repeatable(state: 4)
        var found = 0
        // the first ones have failed before
        let known = ["['[1]'S 1'!İD", "T['#]+Rate+'!S'!A1", "T[5\"]&\"Rate!\"", "Rate:S!A1"]
        for index in 0..<40_000 {
            let text =
                index < known.count
                ? known[index]
                : (0..<Int.random(in: 1...7, using: &generator)).map { _ in
                    pieces.randomElement(using: &generator) ?? ""
                }.joined()
            if Self.broken.contains(text) { continue }
            let (inFormula, inText) = (both.module(text).texts, both.moduleInText(text))
            for (word, number) in both.numbers.enumerated() {
                if both.l2(text, calls: word) {
                    found += 1
                    #expect(inFormula.contains(number), "\(words[word]) in the formula \(text)")
                }
                if both.removed[word].areMentioned(in: text) {
                    #expect(inText.contains(number), "\(words[word]) in \(text)")
                }
            }
        }
        #expect(found > 1_000)
    }

    /// In formulas Excel may write neither search misses a name in use or a link, and the module has all L2 finds.
    @Test(arguments: 1...4) func validFormulasAreReadRight(seed: UInt64) throws {
        let both = try BothSearches()
        var generator = Repeatable(state: seed)
        var calls = 0
        for _ in 0..<5_000 {
            let formula = ValidFormula(&generator)
            var text = formula.text
            let use = both.module(text)
            for (word, number) in both.numbers.enumerated() {
                let isCalled = formula.called.contains(word)
                let isInL2 = both.l2(text, calls: word)
                let isInModule = use.texts.contains(number)
                calls += isCalled ? 1 : 0
                #expect(isInModule || !(isCalled || isInL2), "the module misses \(words[word]) in \(text)")
                let mayMiss = formula.isSharpS && words[word].contains("ß")
                #expect(isInL2 || !isCalled || mayMiss, "L2 misses \(words[word]) in \(text)")
            }
            var links = 0
            text.withUTF8 { L2Formula.scan($0, word: { _ in }, number: { number, _ in links += number == 1 ? 1 : 0 }) }
            #expect(links == formula.links, "L2 in \(formula.text)")
            let counted = use.links.counts.first { $0.number == 1 }.map { Int($0.count) } ?? 0
            #expect(counted == formula.links, "the module in \(formula.text)")
        }
        #expect(calls > 3_000)
    }

    /// Plans of the module itself: every fixture that may be cleaned gives a copy L2 passes.
    @Test(arguments: ["NAME-001", "LINK-001"]) func copiesOfTheModulePass(card: String) async throws {
        var written = 0
        for url in try Fixtures.files(card) where url.pathExtension.hasPrefix("xls") {
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            guard let context = gate.context, let package = gate.package,
                let basis = try await BookUse.load(from: package, context: context)?.basis
            else { continue }
            for groups in [NameGroup.allCases, [.broken, .external], []] {
                let all =
                    groups.map { offer("names\($0.rawValue)", basis, .names($0)) } + [offer("links", basis, .links)]
                let plan = try Planner(policy: gate.policy, opportunities: all).plan(selection: Set(all.map(\.id)))
                guard !plan.changes.isEmpty else { continue }
                let target = FileManager.default.temporaryDirectory.appending(
                    path: "\(UUID().uuidString).\(url.pathExtension)")
                defer { try? FileManager.default.removeItem(at: target) }
                let report = try await Executor.execute(
                    ExecutionRequest(
                        plan: plan, granted: Set(WriteConfirmation.allCases),
                        destination: .sibling(target, overwrite: false), source: url),
                    source: gate, progress: NoExecutionProgress())
                #expect(report.l2?.passed == true, "\(url.lastPathComponent)")
                written += 1
            }
        }
        #expect(written > 10)
    }

    // MARK: -

    private func offer(_ id: String, _ basis: BookBasis, _ part: BookChangePart) -> OptimizationOpportunity {
        OptimizationOpportunity(
            id: OpportunityID(rawValue: id), risk: .medium, confirmations: [.definedNameRemoval],
            changeSet: ChangeSet([], book: BookChange(basis: basis, part: part)))
    }

    private func use(names: [String], sheet: String, parts: [String], address: String) async throws -> BookUse {
        func relationship(_ id: String, _ type: String, _ target: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(office)/\(type)\" Target=\"\(target)\"/>"
        }
        func list(_ items: String) -> String {
            "<Relationships xmlns=\"\(schemas)package/2006/relationships\">\(items)</Relationships>"
        }
        var own = relationship("s1", "worksheet", "worksheets/sheet1.xml") + relationship("h", "hyperlink", address)
        for index in parts.indices { own += relationship("p\(index)", "chart", "part\(index).xml") }
        let files =
            [
                PackagePart(
                    "[Content_Types].xml",
                    "<Types xmlns=\"\(schemas)package/2006/content-types\">"
                        + "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Default Extension=\"rels\" "
                        + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                        + "<Override PartName=\"/xl/workbook.xml\" ContentType=\""
                        + "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/></Types>"),
                PackagePart("_rels/.rels", list(relationship("r1", "officeDocument", "xl/workbook.xml"))),
                PackagePart(
                    "xl/workbook.xml",
                    "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets>"
                        + "<sheet name=\"S\" sheetId=\"1\" r:id=\"s1\"/></sheets><definedNames>"
                        + names.map { "<definedName name=\"\($0)\">1</definedName>" }.joined()
                        + "</definedNames></workbook>"),
                PackagePart("xl/_rels/workbook.xml.rels", list(own)),
                PackagePart("xl/worksheets/sheet1.xml", sheet),
            ] + parts.enumerated().map { PackagePart("xl/part\($0.offset).xml", $0.element) }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        try Data(zip(files)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let use = try await BookUse.load(from: package, context: context)
        return try #require(use)
    }
}
