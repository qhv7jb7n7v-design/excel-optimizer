import Crypto
import Foundation
import Synchronization
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// REPAIR-001 against the reference of card REPAIR-001 (`Tools/fixtures/repair001_reference.py`): what is corrected,
// where, what a person loses, and what is left.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Remembers every part that was read.
private final class CountingPackage: ReadOnlyPackage {
    private let inner: any ReadOnlyPackage
    private let parts = Mutex<[PartName]>([])

    init(_ inner: any ReadOnlyPackage) { self.inner = inner }

    var read: [PartName] { parts.withLock { $0 } }

    func stream(_ part: PartName) throws(PartReadError) -> PartStream {
        parts.withLock { $0.append(part) }
        return try inner.stream(part)
    }

    func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream {
        try inner.prefix(part, upTo: bytes)
    }
}

private func proposal(_ url: URL) async throws -> (gate: PreflightResult, proposal: ContentProposal) {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return (gate, try await RepairFixer().propose(package, context: context, answers: ContentAnswers()))
}

private func proposal(_ book: [PackagePart]) async throws -> ContentProposal {
    try await withFile(zip(book), extension: "xlsx") { try await proposal($0).proposal }
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private func sheet(_ rows: String, before: String = "", after: String = "") -> [PackagePart] {
    smallWorkbook(sheet: "<worksheet xmlns=\"\(main)\">\(before)<sheetData>\(rows)</sheetData>\(after)</worksheet>")
}

/// The place in the words of the reference.
private func words(_ place: ContentPlace) -> String {
    switch place {
    case .cells(_, let name, let range, _):
        let isRow = range.firstColumn == 1 && range.lastColumn == XMLCellAddress.maxColumn
        let area = isRow ? "\(range.firstRow):\(range.lastRow)" : range.reference
        return "\(name.value)!\(area)"
    case .sheet(_, let name): return name.value
    case .name(let name): return "name \(name.value)"
    case .table(let name): return "table \(name.value)"
    case .pivotTable: return "pivot"
    case .part(let part): return part.rawValue
    case .workbook: return "workbook"
    }
}

private func words(at: String, part: String, cause: String) -> String {
    switch cause {
    case "5", "27": return "Data"
    case "6", "21": return "pivot"
    case "3", "9", "10", "24", "25", "32", "K4": return "/" + part
    default: break
    }
    // one row of the list for all cells of one text
    if cause == "12", let first = at.components(separatedBy: ", ").first, at.contains(", "),
        let last = at.components(separatedBy: "!").last
    {
        return "\(first):\(last)"
    }
    if at.hasPrefix("name ") { return at.components(separatedBy: " on ")[0] }
    return at.contains("!") ? at : at.components(separatedBy: ": ")[0]
}

/// nil: a cause that is never corrected.
private func kinds(_ cause: String, part: String, hasAfter: Bool) -> [FixKind]? {
    switch cause {
    case "1": [.missingRuleFormat]
    case "2": [.emptyName]
    case "3": [.numberFormat]
    case "4": hasAfter ? [.notNumber] : [.notNumberFormula]
    case "5": [.emptyAnchor]
    case "6": [.pivotTypes]
    case "7": [.emptyList]
    case "8": [.longSheetName]
    case "12": [.longText]
    case "13": [.nameWithoutSheet]
    case "14": [.argumentCount]
    case "9": [.longFontName]
    case "10": [.fontSize]
    case "11": [.longHeader]
    case "15": part == "xl/workbook.xml" ? [.nameLostSheet] : [.badAddress]
    case "16": [.frozenPane]
    case "17": [.validationTable]
    case "18": [.emptyFilterValue]
    case "19": [.filterOrder]
    case "20": [.totalsRow]
    case "21": [.pivotError]
    case "22": [.mergeOverlap]
    case "23", "25", "K3": [.elementOrder]
    case "24": [.emptyRun]
    case "26": [.emptyRules]
    case "27": [.shapeGroup]
    case "29": [.validationLostSheet]
    case "30": [.nameSeparator]
    case "32": [.customPartLost, .propertiesLost, .themeLost]
    case "33": [.lostSheetLink]
    case "35": [.cellOrder]
    case "37": [.nameLostLink]
    case "K1": [.missingString, .missingStringFormula]
    case "K2": [.emptyHeading, .otherHeading]
    case "K4": [.cellFont]
    default: nil
    }
}

private let codes: [String: String] = [
    "1": "A-09.missingRuleFormat", "3": "A-09.numberFormat", "4": "A-09.notNumber", "6": "A-09.pivotTypes",
    "8": "A-09.longSheetName",
    "12": "A-09.longText", "13": "A-09.nameWithoutSheet", "14": "A-09.argumentCount", "15": "A-09.badAddress",
    "17": "A-09.validationTable", "20": "A-09.totalsRow", "21": "A-09.pivotError", "22": "A-09.mergeOverlap",
    "29": "A-09.validationLostSheet", "31": "A-01.noContentType",
    "32": "A-01.brokenRelationship", "33": "A-02.sheetPartMissing", "34": "A-02.duplicateSheetName",
    "35": "A-09.cellOrder", "37": "A-08.lostLinks",
    "K1": "A-09.lostString", "K2": "A-09.emptyHeading", "K4": "A-09.lostFormatPart", "K5": "A-09.lostCellFormat",
    "K8": "A-09.calcChain",
    "K9": "A-09.tableName",
    "K10": "A-09.sharedFormula", "args": "A-09.missingArgument",
]

/// Rules of A-09 that the causes K1–K10 and "too few arguments" need.
private let rules = [
    "K1": "lostString", "K2": "emptyHeading", "K3": "sectionOrder", "K4": "lostFormatPart", "K5": "lostCellFormat",
    "K8": "calcChain", "K9": "tableName", "K10": "sharedFormula", "args": "missingArgument",
]

private func isFound(_ cause: String) -> Bool {
    rules[cause].map { OpeningRule(rawValue: $0) != nil } ?? true
}

private func expected() throws -> [String: JSONValue] {
    try expectations("REPAIR-001").filter { !$0.key.hasPrefix("_") }
}

@Test("A fixture is corrected where and how the reference corrects it", arguments: try expected().keys.sorted())
func repairMatchesReference(_ book: String) async throws {
    let row = try #require(try expected()[book])
    let (gate, proposal) = try await proposal(Fixtures.url("REPAIR-001/\(book)"))
    var wanted: [String] = []
    var texts: [String: Set<String>] = [:]
    var left: Set<String> = []
    // every place with the name of a sheet has a line there, and an edit of the one fix here
    var renamed: [String] = []
    for edit in try #require(row["edits"]?.array) {
        let cause = try #require(edit["cause"]?.string)
        let (part, at) = (try #require(edit["part"]?.string), try #require(edit["at"]?.string))
        let (before, after) = (edit["before"]?.string, edit["after"]?.string)
        guard isFound(cause) else { continue }
        guard let kinds = kinds(cause, part: part, hasAfter: after?.isEmpty == false) else {
            left.insert(try #require(codes[cause]))
            continue
        }
        if cause == "8" {
            renamed.append(try #require(after))
            guard part == "xl/workbook.xml", at == before else { continue }
        }
        // a line for each sheet that shows a long text, and all its cells there
        let place = ([at] + (edit["alsoAt"]?.array ?? []).compactMap(\.string)).map { at in
            let count = cause == "12" ? " \(at.components(separatedBy: ", ").count)" : ""
            return words(at: at, part: part, cause: cause) + count
        }.joined(separator: " + ")
        let kind: FixKind =
            switch cause {
            case "K2": before?.isEmpty == false ? FixKind.otherHeading : .emptyHeading
            // the formula stays, so nothing is lost
            case "K1": edit["loss"]?.string == "none" ? .missingStringFormula : .missingString
            case "32":
                before?.contains("docProps") == true
                    ? .propertiesLost : before?.contains("theme") == true ? .themeLost : .customPartLost
            default: kinds[0]
            }
        let loss = try #require(edit["loss"]?.string)
        let line = "\(kind.rawValue) \(place) \(loss)"
        // the reference has a line for every element of a group; a person has one place
        if ![.shapeGroup, .nameWithoutSheet].contains(kind) || !wanted.contains(line) { wanted.append(line) }
        // a long text is there as its hash
        for (side, value) in [("before", edit["before"]), ("after", edit["after"])] {
            if let hash = value?["sha256"]?.string { texts["\(kind.rawValue) \(side)", default: []].insert(hash) }
        }
        if let before { texts["\(kind.rawValue) before", default: []].insert(before) }
        if let after { texts["\(kind.rawValue) after", default: []].insert(after) }
    }
    let shown = proposal.fixes.map { fix in
        let place = ([fix.place] + fix.alsoAt).map { place in
            if fix.kind == .longText, case .cells(_, _, _, let count) = place {
                "\(words(place)) \(count)"
            } else {
                words(place)
            }
        }.joined(separator: " + ")
        return "\(fix.kind.rawValue) \(place) \(fix.loss)"
    }
    #expect(shown.sorted() == wanted.sorted())
    for fix in proposal.fixes where fix.kind != .totalsRow {
        // a name for each sheet has a line for each
        let lines = fix.kind == .nameWithoutSheet ? fix.after?.value.components(separatedBy: "\n") : nil
        let after = lines ?? [fix.after?.value].compactMap { $0 }
        for (side, text) in [("before", fix.before?.value)] + after.map({ ("after", $0) }) {
            guard let text else { continue }
            let shown = fix.kind == .longText ? sha256(text) : text
            #expect(texts["\(fix.kind.rawValue) \(side)"]?.contains(shown) == true)
        }
    }
    let renames = proposal.fixes.filter { $0.kind == .longSheetName }
    #expect(renames.flatMap(\.edits).compactMap(newText).sorted() == renamed.sorted())
    let mentioned = Set(renames.flatMap(\.mentions).map(\.kind)).subtracting([.documentProperties])
    let warnings: [String: ContentMention.Kind] = ["textInFormula": .formulaText, "macro": .macro, "query": .query]
    #expect(mentioned == Set(try #require(row["warnings"]?.array).compactMap { $0.string.flatMap { warnings[$0] } }))
    for item in try #require(row["left"]?.array) {
        let cause = try #require(item["cause"]?.string)
        guard isFound(cause) else { continue }
        // the fixtures have no empty formula in a heading
        let isFormula = cause == "K2" && item["why"]?.string == "formula"
        try left.insert(isFormula ? "A-09.otherHeading" : #require(codes[cause]))
    }
    #expect(Set(proposal.leftovers.map(\.cause.rawValue)) == left)
    let isElsewhere = try #require(row["left"]?.array).contains { $0["why"]?.string == "elsewhere" }
    #expect(proposal.leftovers.contains { $0.reason == .notLinked } == isElsewhere)
    if left.isEmpty, row["recalculate"]?.bool == false { #expect(proposal.fixes.filter(\.recalculates).isEmpty) }
    checkTexts(proposal)
    if left.isEmpty, !proposal.fixes.isEmpty {
        _ = try ContentPlanner(gate).plan(proposal, mode: .repair)
    }
}

private func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func newText(_ edit: ContentEdit) -> String? {
    switch edit.operation {
    case .setText(let text): text
    case .setAttribute(_, let value): value
    default: nil
    }
}

/// The screen has no words of its own for these kinds, so the proposal must bring both texts. The rest may have none.
private let kindsWithTexts: Set<FixKind> = [
    .numberFormat, .validationTable, .longHeader, .longFontName, .fontSize, .notNumber, .longSheetName,
    .nameWithoutSheet, .longText, .argumentCount, .badAddress, .otherHeading,
]

private func checkTexts(_ proposal: ContentProposal) {
    for fix in proposal.fixes {
        if kindsWithTexts.contains(fix.kind) { #expect(fix.before != nil, "\(fix.kind)") }
        if kindsWithTexts.contains(fix.kind) || fix.kind == .emptyHeading { #expect(fix.after != nil, "\(fix.kind)") }
        #expect(!fix.edits.isEmpty)
    }
}

@Test func everyKindWithTextsHasThem() async throws {
    var seen: Set<FixKind> = []
    for book in try expected().keys {
        let proposal = try await proposal(Fixtures.url("REPAIR-001/\(book)")).proposal
        checkTexts(proposal)
        seen.formUnion(proposal.fixes.map(\.kind))
    }
    var mustHave = kindsWithTexts
    if !isFound("K2") { mustHave.remove(.otherHeading) }
    #expect(mustHave.isSubset(of: seen))
}

@Test("Every cause that A-09 finds in its own fixtures is corrected or left", arguments: try Fixtures.files("A-09"))
func repairAnswersForEveryCause(_ url: URL) async throws {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    guard let context = gate.context, let package = gate.package else { return }
    let causes = try await OpeningAnalyzer().analyze(package, context: context).report.entries
    let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
    if causes.isEmpty, url.lastPathComponent.hasPrefix("neg_") {
        #expect(proposal.fixes.isEmpty && proposal.leftovers.isEmpty)
    }
    if !causes.isEmpty { #expect(!proposal.fixes.isEmpty || !proposal.leftovers.isEmpty) }
}

private func publicBooks() -> [URL] {
    let root = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects ?? []
    return files.compactMap { $0 as? URL }.filter { ["xlsx", "xlsm", "xlsb"].contains($0.pathExtension) }
        .sorted { $0.path < $1.path }
}

@Test(arguments: [
    ("pos_no_sheets", "A-09.noSheets"), ("pos_no_sheets_list", "A-09.noSheets"),
    ("pos_no_sheets_namespace", "A-09.noSheets"), ("pos_sheets_hidden", "A-02.noVisibleSheet"),
])
func workbookWithoutASheetToShowIsLeft(book: String, cause: String) async throws {
    let proposal = try await proposal(Fixtures.url("A-09/\(book).xlsx")).proposal
    #expect(proposal.fixes.isEmpty)
    #expect(proposal.leftovers.map { "\($0.cause.rawValue) \($0.reason.rawValue)" } == [cause + " notSupported"])
}

@Test("Open workbooks without a cause get no proposal", arguments: publicBooks())
func openWorkbookGetsNoProposal(_ url: URL) async throws {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    guard let context = gate.context, let package = gate.package else { return }
    let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
    // a file made to break readers: a text of more than a million characters and a row 0
    let isBroken = url.lastPathComponent == "poc-shared-strings.xlsx"
    #expect(proposal.leftovers.map(\.cause.rawValue) == (isBroken ? ["A-09.cellOrder"] : []))
    #expect(proposal.fixes.map(\.kind) == (isBroken ? [.longText] : []))
}

@Test func healthyWorkbookIsNotReadAgain() async throws {
    let url = Fixtures.url("A-09/neg_filter_both.xlsx")
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = CountingPackage(try #require(gate.package))
    _ = try await OpeningAnalyzer().analyze(package, context: context)
    _ = try await FormulaAnalyzer().analyze(package, context: context)
    _ = try await GoogleSheetsAnalyzer().analyze(package, context: context)
    let before = package.read
    let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
    #expect(proposal.fixes.isEmpty && proposal.leftovers.isEmpty)
    #expect(!before.isEmpty)
    #expect(package.read.dropFirst(before.count).isEmpty)
}

// MARK: what the fixtures do not have

@Test func formulaWithoutNumberLosesOnlyItsValue() async throws {
    let proposal = try await proposal(sheet("<row r=\"1\"><c r=\"A1\"><f>1/3</f><v>NaN</v></c></row>"))
    let fix = try #require(proposal.fixes.first)
    let at = try #require(CellAddress(row: 1, column: 1))
    #expect(proposal.fixes.count == 1 && proposal.leftovers.isEmpty)
    #expect(fix.kind == .notNumberFormula && fix.loss == .none && fix.recalculates)
    #expect(fix.edits.map(\.site) == [.cell(at, .value)])
    #expect(fix.edits.map(\.operation) == [.remove])
}

@Test func textInPlaceOfNumberIsLeft() async throws {
    let proposal = try await proposal(
        sheet("<row r=\"1\"><c r=\"A1\"><v>12 pcs</v></c><c r=\"B1\"><v>INF</v></c></row>"))
    #expect(proposal.fixes.map { $0.edits.count } == [2])
    #expect(proposal.leftovers.map { "\($0.cause.rawValue) \($0.reason.rawValue)" } == ["A-09.notNumber ambiguous"])
}

@Test func rowOutsideTheSheetIsLeftWithoutAPlaceOfItsOwn() async throws {
    let proposal = try await proposal(sheet("<row r=\"2\"/><row r=\"0\"/>"))
    #expect(proposal.fixes.isEmpty)
    for leftover in proposal.leftovers {
        guard case .sheet = leftover.place else {
            Issue.record("no such row in a sheet")
            continue
        }
    }
    #expect(proposal.leftovers.map(\.cause.rawValue) == ["A-09.cellOrder"])
}

@Test func moreMergesThanTheFirstFive() async throws {
    let twice = (1...8).map { "<mergeCell ref=\"A\($0):B\($0)\"/>" }.joined()
    let proposal = try await proposal(
        sheet("<row r=\"1\"/>", after: "<mergeCells count=\"16\">\(twice)\(twice)</mergeCells>"))
    #expect(proposal.leftovers.isEmpty)
    #expect(proposal.fixes.map(\.id.ordinal) == Array(1...8))
    #expect(proposal.fixes.flatMap(\.edits).filter { $0.operation == .remove }.count == 8)
    #expect(
        proposal.fixes.flatMap(\.edits).filter { $0.operation != .remove }.map(\.operation) == [
            .setAttribute(XMLName(nil, "count"), "8")
        ])
}

@Test func validationWithLostSheetInsideExpressionIsLeft() async throws {
    let rule =
        "<dataValidations count=\"1\"><dataValidation type=\"custom\" sqref=\"A1\">"
        + "<formula1>SUM(#REF!!$A$1:$A$2)&gt;1</formula1></dataValidation></dataValidations>"
    let proposal = try await proposal(sheet("", after: rule))
    #expect(proposal.fixes.isEmpty)
    #expect(proposal.leftovers.map(\.cause.rawValue) == ["A-09.validationLostSheet"])
}
