import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// The way of a workbook of Google Sheets through the program: the module, the write, the check of the copy, the
// diagnosis. The books of GSHEET-002 were written by hand, with the workbook that has to come out.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct NoAudit: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] { [] }
}

/// The catalog of the problems is above the modules; `AdaptCommandTests` ask with the real one.
private let audit = OpeningAudit { $0.code.rawValue.hasPrefix("A-09.") || $0.code.rawValue == "GSHEET-001.mayNotOpen" }

private struct Book {
    let url: URL
    let opened: PreflightResult
    var proposal: ContentProposal

    init(_ url: URL) async throws {
        self.url = url
        opened = await preflight(url, limits: ReadLimits(), log: SilentLog())
        proposal = try await Self.propose(opened)
    }

    init(_ name: String) async throws { try await self.init(Fixtures.url("GSHEET-002/\(name)")) }

    static func propose(_ opened: PreflightResult) async throws -> ContentProposal {
        try await GoogleContentFixer().propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
    }

    /// The report of the check; the bytes of the copy, if there is one.
    func write(
        _ check: any ContentChecking = ContentComparison(), audit: any ResultAudit = NoAudit(),
        _ body: (URL) async throws -> Void = { _ in }
    ) async throws -> ContentL2Report {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-google-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "copy").appendingPathExtension(url.pathExtension)
        let request = ContentWriteRequest(
            plan: try ContentPlanner(opened).plan(proposal, mode: .adapt), proposal: proposal, mode: .adapt,
            accepted: Set(ConsentKind.allCases), granted: Set(WriteConfirmation.allCases), source: url, file: file,
            audit: audit)
        let made: CorrectedFile
        do throws(ContentError) {
            made = try await Executor.applyContent(
                request, source: opened, check: check, progress: NoExecutionProgress(), hooks: Executor.Hooks())
        } catch {
            guard case .contentCheckFailed(let report) = error else { throw error }
            return report
        }
        try await body(file)
        return made.l2
    }
}

/// Every cell of the workbook with its type, formula and value.
private func cells(_ url: URL) async throws -> [String] {
    let opened = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let package = try #require(opened.package)
    var lines: [String] = []
    for sheet in try #require(opened.context).sheets.entries.compactMap(\.part) {
        let reader = CellLines()
        _ = try readXML(
            package.stream(sheet), vocabulary: CellLines.vocabulary, limits: ReadLimits(), handler: reader)
        lines += reader.lines.map { "\(sheet.rawValue) \($0)" }
    }
    return lines
}

private final class CellLines: XMLEventHandler {
    static let names = ["c", "f", "v"].map { XMLName(.spreadsheetML, $0) }
    static let attributes = ["r", "t", "s", "ref", "si"].map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary(names + attributes)
    private(set) var lines: [String] = []

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let index = Self.names.firstIndex(where: { Self.vocabulary.id(of: $0) == element.name }) else {
            return .proceed
        }
        let own = Self.attributes.compactMap { name in
            Self.vocabulary.id(of: name).flatMap { element.attribute($0) }.map { "\(name.localName)=\($0)" }
        }
        if index == 0 { lines.append("") }
        lines[lines.count - 1] += "<\(Self.names[index].localName) \(own.joined(separator: " "))>"
        return index == 0 ? .proceed : .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        lines[lines.count - 1] += value
        return .proceed
    }
}

@Suite struct GoogleWriteTests {
    private static func books() throws -> [(name: String, after: String?)] {
        let data = try Data(contentsOf: Fixtures.url("GSHEET-002/expected.json"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let books = try #require(json["books"] as? [String: [String: Any]])
        return books.map { ($0.key, $0.value["after"] as? String) }.sorted { $0.name < $1.name }
    }

    /// The copy is the workbook written by hand, the check agrees with every line, and the diagnosis is silent.
    @Test func theCopyIsTheOneThatWasExpected() async throws {
        var kinds: Set<FixKind> = []
        for (name, after) in try Self.books() {
            let book = try await Book(name)
            guard book.proposal.canStart, let after else { continue }
            kinds.formUnion(book.proposal.fixes.map(\.kind))
            let report = try await book.write(audit: audit) { copy in
                let wanted = try await cells(Fixtures.url("GSHEET-002/\(after)"))
                #expect(try await cells(copy) == wanted, "\(name)")
            }
            #expect(report.passed, "\(name): \(report.failures)")
        }
        #expect(kinds == Set(FixKind.allCases.filter { $0.mode == .adapt }))
    }

    /// The person was told something else than what was done: place, texts, loss, for every kind.
    @Test func noLieGoesThrough() async throws {
        let liar = Liar()
        for (name, _) in try Self.books() {
            let book = try await Book(name)
            guard book.proposal.canStart else { continue }
            #expect(try await book.write(liar).passed, "\(name)")
        }
        let believed = liar.believed.withLock { $0 }.sorted()
        #expect(believed.isEmpty, "\(believed)")
        #expect(liar.kinds.withLock { $0.count } == 8)
        #expect(liar.told.withLock { $0.count } >= 10)
        #expect(liar.told.withLock { $0.isSuperset(of: ["noConsequences", "otherValues"]) })
    }

    /// Each consequence kept back on its own, whatever the kind of the line.
    @Test func everyConsequenceHasToBeNamed() async throws {
        var met: Set<ContentConsequence> = []
        for (name, _) in try Self.books() {
            let book = try await Book(name)
            guard book.proposal.canStart else { continue }
            for (index, fix) in book.proposal.fixes.enumerated() {
                for one in fix.consequences where met.insert(one).inserted || fix.consequences.count > 1 {
                    var other = book
                    var list = book.proposal.fixes
                    list[index] = ContentFix(
                        id: fix.id, place: fix.place, before: fix.before, after: fix.after, loss: fix.loss,
                        consequences: fix.consequences.subtracting([one]), edits: fix.edits)
                    other.proposal = ContentProposal(fixes: list)
                    let report = try await other.write()
                    #expect(report.failures.map(\.reason) == [.heavierLoss], "\(name): \(fix.id), \(one)")
                    #expect(report.failures.first?.culprit == fix.id)
                }
            }
        }
        #expect(met == Set(ContentConsequence.allCases))
    }

    /// The module did not see that a cell of the array has nothing to keep.
    @Test func halfAnArrayIsRefused() async throws {
        func array(_ last: String) throws -> URL {
            try made(
                "<row r=\"1\"><c r=\"A1\"><f t=\"array\" ref=\"A1:B2\">FILTER(D1:E3,D1:D3)</f><v>1</v></c>"
                    + "<c r=\"B1\"><v>2</v></c></row><row r=\"2\"><c r=\"A2\"><v>3</v></c>\(last)</row>")
        }
        let honest = try await Book(array("<c r=\"B2\" t=\"str\"><v>x</v></c>"))
        #expect(
            honest.proposal.fixes.map(\.values) == [
                [.number("1"), .number("2"), .number("3"), .text(SensitiveText(value: "x", sensitivity: .content))]
            ])
        let liar = Liar()
        #expect(try await honest.write(liar).passed)
        #expect(liar.believed.withLock { $0.isEmpty } && liar.told.withLock { $0.contains("oneValueLess") })
        for last in ["", "<c r=\"B2\"/>", "<c r=\"B2\" t=\"e\"><v>#N/A</v></c>", "<c r=\"A2\"><v>4</v></c>"] {
            var book = try await Book(array(last))
            #expect(book.proposal.fixes.isEmpty && book.proposal.leftovers.map(\.reason) == [.noSavedValue], "\(last)")
            book.proposal = ContentProposal(
                fixes: honest.proposal.fixes.map {
                    ContentFix(
                        id: $0.id, place: $0.place, before: $0.before, after: $0.after, loss: $0.loss, edits: $0.edits)
                })
            #expect(try await book.write().failures.map(\.reason) == [.otherText], "\(last)")
        }
    }

    /// The corners in another order go through; a formula that stands outside of its cells does not, whatever is said.
    @Test func theAreaOfAnArray() async throws {
        func array(_ address: String, _ area: String) throws -> URL {
            try made(
                "<row r=\"1\"><c r=\"A1\"><f t=\"array\" ref=\"\(area)\">UNIQUE(D1:D3)</f><v>1</v></c></row>"
                    .replacing("A1\"><f", with: "\(address)\"><f").replacing(
                        "r=\"1\"", with: "r=\"\(address.dropFirst())\""))
        }
        let honest = try await Book(array("A1", "A3:A1"))
        #expect(try await honest.write().passed)
        var places: [ContentPlace] = []
        for (address, area) in [("A1", "A1"), ("A1", "A1:A2"), ("A2", "A2"), ("A2", "A3:A2")] {
            places += try await Book(array(address, area)).proposal.fixes.map(\.place)
        }
        #expect(places.count == 4)
        for area in ["A1", "A1:A2", "B2"] {
            var book = try await Book(array("A2", area))
            #expect(book.proposal.fixes.isEmpty)
            let address = try #require(CellAddress(row: 2, column: 1))
            for place in places {
                book.proposal = ContentProposal(
                    fixes: honest.proposal.fixes.map { fix in
                        ContentFix(
                            id: fix.id, place: place, before: fix.before, after: fix.after, loss: fix.loss,
                            consequences: fix.consequences,
                            edits: fix.edits.map {
                                ContentEdit(part: $0.part, site: .cell(address, .formula), operation: $0.operation)
                            })
                    })
                #expect(try await !book.write().passed, "\(area)")
            }
        }
    }

    /// The words of another checkbox: a formula that became a value was shown as a formula that was rewritten.
    @Test func theKindHasToBeTheRightOne() async throws {
        for (name, _) in try Self.books() {
            let book = try await Book(name)
            guard book.proposal.canStart else { continue }
            var seen: Set<FixKind> = []
            for (index, fix) in book.proposal.fixes.enumerated() where seen.insert(fix.kind).inserted {
                for kind in FixKind.allCases where kind.mode == .adapt && kind != fix.kind {
                    guard kind.consent(for: fix.loss) != nil else { continue }
                    var list = book.proposal.fixes
                    list[index] = changed(fix, id: FixID(kind, 9_999))
                    var other = book
                    other.proposal = ContentProposal(fixes: list)
                    #expect(try await !other.write().passed, "\(name): \(fix.id) as \(kind)")
                }
            }
        }
    }

    /// The module itself is wrong: the copy has exactly what the list says, and it is not the right thing.
    @Test func aWrongChangeIsRefused() async throws {
        var (checked, refused) = (0, 0)
        for (name, _) in try Self.books() {
            let book = try await Book(name)
            guard book.proposal.canStart else { continue }
            for (index, fix) in book.proposal.fixes.enumerated() {
                for (what, wrong) in damaged(fix) {
                    var list = book.proposal.fixes
                    list[index] = wrong
                    var other = book
                    other.proposal = ContentProposal(fixes: list)
                    do throws(any Error) {
                        let report = try await other.write()
                        #expect(!report.passed, "\(name): \(fix.id), \(what)")
                        checked += 1
                    } catch ContentError.invalidFix {
                        // the plan refuses it before
                        refused += 1
                    }
                }
            }
        }
        #expect(checked > 100 && refused < checked, "\(checked), \(refused)")
    }

    private func damaged(_ fix: ContentFix) -> [(String, ContentFix)] {
        guard let first = fix.edits.first, case .cell(let address, _) = first.site else { return [] }
        func value(_ field: CellField, _ operation: ContentOperation) -> ContentEdit {
            ContentEdit(part: first.part, site: .cell(address, field), operation: operation)
        }
        var found = [
            ("another value", changed(fix, edits: fix.edits + [value(.value, .setText("77"))])),
            ("no value", changed(fix, edits: fix.edits + [value(.value, .remove)])),
        ]
        if case .setText(let text) = first.operation {
            for (what, new) in [("one more", text + "+1"), ("another", "1+1"), ("lower", text.lowercased() + " ")] {
                let after = SensitiveText(value: new, sensitivity: .content)
                found.append((what, changed(fix, after: after, edits: [value(.formula, .setText(new))])))
            }
            // of an array of one cell it would be the same thing
            if !fix.consequences.contains(.fixedArea) {
                found.append(("an array", changed(fix, edits: [value(.formula, .setArrayFormula(text))])))
            }
        } else if case .setArrayFormula(let text) = first.operation {
            found.append(("no array", changed(fix, edits: [value(.formula, .setText(text))])))
            found.append(("no array, no attributes", changed(fix, edits: [value(.formula, .setFormula(text))])))
            for (what, new) in [("one more", text + "+1"), ("another", "1+1")] {
                let after = SensitiveText(value: new, sensitivity: .content)
                found.append((what, changed(fix, after: after, edits: [value(.formula, .setArrayFormula(new))])))
            }
        } else if fix.kind != .frozenError {
            let after = fix.after.map { _ in SensitiveText(value: "#N/A", sensitivity: .content) }
            found.append(("an error", changed(fix, after: after, edits: fix.edits + [value(.type, .setText("e"))])))
        } else {
            found.append(("a text", changed(fix, edits: Array(fix.edits.prefix(1)))))
        }
        if fix.edits.count > 1, fix.kind != .frozenError {
            found.append(("not all cells", changed(fix, edits: Array(fix.edits.dropLast()))))
        }
        return found
    }

    private func changed(
        _ fix: ContentFix, id: FixID? = nil, after: SensitiveText? = nil, loss: ContentLoss? = nil,
        edits: [ContentEdit]? = nil
    ) -> ContentFix {
        ContentFix(
            id: id ?? fix.id, place: fix.place, before: fix.before, after: after ?? fix.after, loss: loss ?? fix.loss,
            consequences: fix.consequences, values: fix.values, edits: edits ?? fix.edits)
    }

    // MARK: a formula nobody has to lose

    /// `SUM` is one Excel knows: no words make a value of it right.
    @Test func anOrdinaryFormulaDoesNotBecomeAValue() async throws {
        var book = try await Book(made(row("A1", "SUM(C1:C2)", "3")))
        let one = CellArea(firstRow: 1, firstColumn: 1, lastRow: 1, lastColumn: 1)
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let address = try #require(CellAddress(row: 1, column: 1))
        for kind in [FixKind.unsupportedFormula, .frozenFormula, .frozenResult, .frozenError] {
            let loss: ContentLoss = kind == .frozenError ? .data : kind == .frozenResult ? .none : .formula
            book.proposal = ContentProposal(fixes: [
                ContentFix(
                    id: FixID(kind, 1),
                    place: .cells(
                        sheet: .part(part), name: SensitiveText(value: "One", sensitivity: .userName), range: one,
                        count: 1),
                    before: kind == .frozenResult ? nil : SensitiveText(value: "SUM(C1:C2)", sensitivity: .content),
                    after: kind == .frozenResult ? nil : SensitiveText(value: "3", sensitivity: .content), loss: loss,
                    edits: [ContentEdit(part: part, site: .cell(address, .formula), operation: .remove)])
            ])
            #expect(try await !book.write().passed, "\(kind)")
        }
    }

    // MARK: stand-ins that are more than their constant

    /// The list is that of a workbook where nothing asks; the check looks for itself.
    @Test(arguments: [
        "ISFORMULA(A1)", "isformula(One!$A$1)", "_xlfn.FORMULATEXT(A1:B2)", "ISFORMULA('One'!A:A)", "ISFORMULA(1:1)",
        "ISFORMULA(INDIRECT(\"A1\"))", "SUM(1,ISFORMULA( A1 ))", "LAMBDA(x1,ISFORMULA(x1))(A1)",
    ])
    func somebodyAsks(formula: String) async throws {
        let frozen = row("A1", Self.frozen, "2")
        let honest = try await Book(made(frozen))
        let harmless = try await Book(made(frozen + row("E5", "ISFORMULA(C9)+ISFORMULA(Two!A1)", "0")))
        #expect(harmless.proposal.fixes.map(\.kind) == [.frozenFormula, .functionPrefix])
        #expect(try await harmless.write().passed)
        let text = formula.replacingOccurrences(of: "\"", with: "&quot;")
        try await isRefused(made(frozen + row("E5", text, "0")), like: honest)
    }

    @Test func somebodyAsksFromAnotherPlace() async throws {
        let frozen = row("A1", Self.frozen, "2")
        let honest = try await Book(made(frozen))
        // a sheet nothing leads to
        let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        let stray =
            "<worksheet \(main)><sheetData><row r=\"1\"><c r=\"A1\"><f>ISFORMULA(INDIRECT(\"One!A1\"))</f></c></row>"
            + "</sheetData></worksheet>"
        try await isRefused(made(frozen, more: [("xl/worksheets/sheet7.xml", stray)]), like: honest)
        let rule =
            "<conditionalFormatting sqref=\"C1\"><cfRule type=\"expression\" priority=\"1\">"
            + "<formula>ISFORMULA(D1)</formula></cfRule></conditionalFormatting>"
        try await isRefused(made(frozen, behind: rule), like: honest)
        let shared =
            "<row r=\"5\"><c r=\"E5\"><f t=\"shared\" si=\"0\" ref=\"E5:E6\">ISFORMULA(D1)</f><v>0</v></c></row>"
        try await isRefused(made(frozen + shared), like: honest)
        for name in [
            "<definedName name=\"asks\">ISFORMULA(One!$D$9)</definedName>",
            "<definedName name=\"asks\">get.cell(6,INDIRECT(\"rc[-1]\",0))</definedName>",
            "<definedName name=\"__xludf.DUMMYFUNCTION\">1</definedName>",
            "<definedName name=\"DummyFunction\" hidden=\"1\">1</definedName>",
        ] {
            try await isRefused(made(frozen, names: name), like: honest)
        }
    }

    /// Whatever leads to it, or nothing: a project of macros may have the function.
    @Test func macrosMayAnswer() async throws {
        let frozen = row("A1", Self.frozen, "2")
        let honest = try await Book(made(frozen))
        try await isRefused(made(frozen, more: [("odd/VBAProject.bin", "\u{1}\u{2}")]), like: honest)
        try await isRefused(
            made(frozen, more: [("xl/other.xml", "<macrosheet><sheetData/></macrosheet>")]), like: honest)
        // a picture is none, nor are the settings of a printer, whose type has "openxmlformats" in it
        let printer = "application/vnd.openxmlformats-officedocument.spreadsheetml.printerSettings"
        for bin in ["application/octet-stream", printer] {
            let book = try await Book(made(frozen, more: [("xl/media/a.bin", "\u{1}")], bin: bin))
            #expect(book.proposal.fixes == honest.proposal.fixes)
            #expect(try await book.write().passed)
        }
    }

    private static let frozen = "IFERROR(__xludf.DUMMYFUNCTION(&quot;FLATTEN(C1:D2)&quot;),2.0)"

    private func isRefused(_ bytes: URL, like honest: Book) async throws {
        var book = try await Book(bytes)
        // the module sees it itself; here it did not
        #expect(!book.proposal.fixes.contains { $0.kind == .frozenFormula })
        book.proposal = honest.proposal
        let report = try await book.write()
        #expect(report.failures.map(\.reason) == [.heavierLoss] && report.failures.first?.culprit != nil)
    }

    private func row(_ address: String, _ formula: String, _ value: String) -> String {
        "<row r=\"\(address.dropFirst())\"><c r=\"\(address)\"><f>\(formula)</f><v>\(value)</v></c></row>"
    }

    /// An export with one sheet, "One".
    private func made(
        _ rows: String, behind: String = "", names: String = "", more: [(String, String)] = [],
        bin: String = "application/octet-stream"
    ) throws -> URL {
        let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        let link = "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\""
        let marks =
            "xmlns:mv=\"urn:schemas-microsoft-com:mac:vml\" xmlns:mx=\"http://schemas.microsoft.com/office/mac/excel/2008/main\""
        let workbook =
            "<workbook \(main) \(link) \(marks)><sheets><sheet name=\"One\" sheetId=\"1\" r:id=\"r1\"/></sheets>"
            + (names.isEmpty ? "" : "<definedNames>\(names)</definedNames>") + "</workbook>"
        let entries = smallWorkbook(
            workbook: workbook, sheet: "<worksheet \(main)><sheetData>\(rows)</sheetData>\(behind)</worksheet>")
        let types = PackagePart(
            "[Content_Types].xml",
            String(decoding: entries[0].data, as: UTF8.self).replacingOccurrences(
                of: "</Types>", with: "<Default Extension=\"bin\" ContentType=\"\(bin)\"/></Types>"))
        let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-google-\(UUID().uuidString).xlsx")
        try Data(zip([types] + entries.dropFirst() + more.map { PackagePart($0.0, $0.1) })).write(to: url)
        return url
    }

    // MARK: real exports

    /// `XLOPT_GSHEETS=<folder>`: exports of Google Sheets, those of the corpus or others.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_GSHEETS"] != nil))
    func realExports() async throws {
        let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["XLOPT_GSHEETS"]))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "xlsx" }.sorted { $0.path < $1.path }
        #expect(!files.isEmpty)
        for file in files {
            let book = try await Book(file)
            guard book.proposal.canStart else {
                print(file.lastPathComponent, "fixes", book.proposal.fixes.count, "left", book.proposal.leftovers.count)
                continue
            }
            let report = try await book.write(audit: audit) { copy in
                let again = try await Book(copy)
                #expect(again.proposal.fixes.isEmpty && again.proposal.leftovers.isEmpty)
            }
            print(file.lastPathComponent, "edits", book.proposal.editCount, "L2", report.passed, report.differences)
            #expect(report.passed, "\(file.lastPathComponent): \(report.failures.prefix(5))")
        }
    }
}
