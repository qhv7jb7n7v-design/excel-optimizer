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

    /// Any word L2 finds in a formula, a macro or a query the module finds too.
    @Test func everyWordOfL2IsAWordOfTheModule() async throws {
        let words = ["Rate", "Итог", "Größe", "İd", "x.y", "_a", "Q1_2", "имя\u{301}"]
        var builder = NameTable.Builder()
        for word in words { builder.add(word, localSheetId: nil, isHidden: false, isMacro: false, body: "1") }
        let table = builder.finished()
        let search = WordSearch(names: table, hasLinks: true)
        let pieces =
            words + words.map { $0.uppercased() } + words.map { $0.lowercased() } + [
                "[1]", "S!", "'S 1'!", "'", "\"", "(", ")", "[", "]", ":", "+", " ", ",", "#REF!", "@", "\n", "\t", ".",
                "%", "\u{A0}", "\u{2009}", "\u{3000}", "{", "\\", "?", "T[", "INDIRECT(", "1",
            ]
        var generator = SystemRandomNumberGenerator()
        var found = 0
        for _ in 0..<40_000 {
            let text = (0..<Int.random(in: 1...7, using: &generator)).map { _ in
                pieces.randomElement(using: &generator) ?? ""
            }.joined()
            let formula = WordCollector(search)
            formula.formula(text, .plain)
            let loose = WordCollector(search)
            loose.other(text)
            let (inFormula, inText) = (formula.finish().texts, loose.finish().texts)
            for word in words {
                let number = try #require(table.text(of: word))
                let names = RemovedNames([RemovedNames.hash(of: word)])
                var copy = text
                if copy.withUTF8(names.areCalled) {
                    found += 1
                    #expect(inFormula.contains(number), "\(word) in the formula \(text)")
                }
                if names.areMentioned(in: text) { #expect(inText.contains(number), "\(word) in \(text)") }
            }
        }
        #expect(found > 1_000)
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
