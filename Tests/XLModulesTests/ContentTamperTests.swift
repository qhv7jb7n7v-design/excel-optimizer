import Crypto
import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

// The proof of a repair must not let a spoiled copy through (design 7.1 §5 and §8, T20). The list is that of the real
// module and the copy that of the real writer; then one thing is changed that nobody agreed to:
//
// - in the finished copy, by hand and at every place of every part (`Tampering`);
// - in what the person was shown;
// - in the list and the copy alike: a module that wants more than it may, or the common list of both modules;
// - in the corrected file between the two writes.
//
// The checks run with a part of the places. `XLOPT_TAMPER_ALL=1` runs all of them, for some minutes.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let runsAll = ProcessInfo.processInfo.environment["XLOPT_TAMPER_ALL"] != nil

/// A file of its own for the length of a test.
private final class Desk: Sendable {
    let folder: URL
    let source: URL

    init(_ bytes: Data, _ pathExtension: String) throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-tamper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        source = folder.appending(path: "book").appendingPathExtension(pathExtension)
        try bytes.write(to: source)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func new(_ name: String = UUID().uuidString) -> URL {
        folder.appending(path: name).appendingPathExtension(source.pathExtension)
    }
}

/// Takes the report of L2 for its own purposes.
private struct Check: ContentChecking {
    let body: @Sendable (ReadOnlyFile, PreflightResult, [ContentFix]) async throws(L2Error) -> ContentL2Report

    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report {
        try await body(result, source, fixes)
    }
}

private struct NoAudit: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] { [] }
}

/// The causes of both cards; of the others the catalog above the modules knows.
private let diagnosis = OpeningAudit {
    $0.code.rawValue.hasPrefix("A-09.") || $0.code.rawValue == "GSHEET-001.mayNotOpen"
}

/// A workbook of a card and the module that gives its list.
struct TamperCase: Sendable, CustomTestStringConvertible {
    let card: String
    let name: String
    /// Of the common list; nil: `RepairFixer` alone.
    var mode: ContentMode?

    var testDescription: String { "\(name)\(mode.map { ", \($0)" } ?? "")" }

    var fixer: any ContentFixer {
        if let mode { WorkbookFixer(mode: mode) } else { RepairFixer() }
    }
}

/// A workbook with causes, the list of the module and the parts of the corrected copy.
private struct Repaired {
    let name: String
    let desk: Desk
    let opened: PreflightResult
    let proposal: ContentProposal
    let source: [PackagePart]
    var copy: [PackagePart]

    init(_ name: String) async throws { try await self.init(TamperCase(card: "REPAIR-001", name: name)) }

    init(_ book: TamperCase) async throws {
        name = book.testDescription
        let url = Fixtures.url("\(book.card)/\(book.name)")
        desk = try Desk(try Data(contentsOf: url), url.pathExtension)
        opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        proposal = try await book.fixer.propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
        source = try parts(opened)
        let target = desk.new()
        _ = try await write(proposal, of: opened, desk.source, to: target, check: nil)
        copy = try parts(await preflight(target, limits: ReadLimits(), log: SilentLog()))
    }

    func report(_ copy: [PackagePart], _ fixes: [ContentFix]? = nil) async throws -> ContentL2Report {
        try await report(ReadOnlyFile(bytes: zip(copy)), fixes ?? proposal.fixes)
    }

    func report(_ copy: ReadOnlyFile, _ fixes: [ContentFix]) async throws -> ContentL2Report {
        try await ContentComparison().check(result: copy, source: opened, mode: .repair, fixes: fixes)
    }

    /// The parts that differ, in the names of the archive.
    var changed: Set<String> {
        let old = Dictionary(source.map { ($0.name, $0.data) }, uniquingKeysWith: { first, _ in first })
        return Set(copy.filter { old[$0.name] != $0.data }.map(\.name))
    }
}

private func parts(_ result: PreflightResult) throws -> [PackagePart] {
    let package = try #require(result.package)
    return try #require(result.context).index.parts.map {
        PackagePart(String($0.rawValue.dropFirst()), bytes: try package.stream($0).readAll(maxBytes: 1 << 24))
    }
}

/// `check` nil: the real L2.
@discardableResult private func write(
    _ proposal: ContentProposal, of opened: PreflightResult, _ source: URL, to target: URL,
    check: (any ContentChecking)?, audit: any ResultAudit = diagnosis
) async throws(ContentError) -> CorrectedFile {
    let request = ContentWriteRequest(
        plan: try ContentPlanner(opened).plan(proposal, modes: Set(ContentMode.allCases)), proposal: proposal,
        mode: proposal.mode, accepted: Set(ConsentKind.allCases), granted: Set(WriteConfirmation.allCases),
        source: source, file: target, audit: audit)
    return try await Executor.applyContent(
        request, source: opened, check: check ?? ContentComparison(), progress: NoExecutionProgress(),
        hooks: Executor.Hooks())
}

/// The workbooks of REPAIR-001 that the module corrects.
private let repairs: [TamperCase] =
    ((try? expectations("REPAIR-001")) ?? [:]).filter { $0.key.hasPrefix("pos_") && $0.value["copy"]?.bool == true }
    .map(\.key).sorted().map { TamperCase(card: "REPAIR-001", name: $0) }

/// The common list: the workbooks of GSHEET-002 that have a copy, and the one with causes for both modules.
private let commons: [TamperCase] = {
    let folder = Fixtures.url("GSHEET-002").path
    let copies = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter {
        // of `neg_braces` one formula stays, so a copy of the rest is not saved
        $0.hasSuffix(".after.xlsx") && $0 != "neg_braces.after.xlsx"
    }
    return copies.sorted().map {
        TamperCase(card: "GSHEET-002", name: $0.replacing(".after.xlsx", with: ".xlsx"), mode: .adapt)
    } + ContentMode.allCases.map { TamperCase(card: "MIXED-001", name: "pos_two_modules.xlsx", mode: $0) }
}()

private let books = repairs + commons

// MARK: - By hand

/// One spoiling: nil when the workbook has no such place.
private struct Spoiling: Sendable, CustomStringConvertible {
    let description: String
    let make: @Sendable (Repaired) -> [PackagePart]?

    init(_ description: String, _ make: @escaping @Sendable (Repaired) -> [PackagePart]?) {
        self.description = description
        self.make = make
    }

    /// In the text of the first part that has the place.
    static func text(
        _ description: String, in folder: String, _ change: @escaping @Sendable (String) -> String?
    ) -> Spoiling {
        Spoiling(description) { book in
            for index in book.copy.indices where book.copy[index].name.hasPrefix(folder) {
                let old = String(decoding: book.copy[index].data, as: UTF8.self)
                guard let new = change(old), new != old else { continue }
                var copy = book.copy
                copy[index].data = Array(new.utf8)
                return copy
            }
            return nil
        }
    }

    /// The first place that fits.
    static func first(
        _ description: String, in folder: String, _ pattern: String, _ replacement: String
    ) -> Spoiling {
        text(description, in: folder) { text in
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators),
                let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                let range = Range(match.range, in: text)
            else { return nil }
            return text.replacingCharacters(
                in: range,
                with: expression.replacementString(for: match, in: text, offset: 0, template: replacement))
        }
    }
}

private let sheets = "xl/worksheets/sheet"

private let spoilings: [Spoiling] = [
    .first("a cell more", in: sheets, "</row>", "<c r=\"XFD1\"><v>1</v></c></row>"),
    .first("a cell less", in: sheets, "<c [^>]*?(/>|>.*?</c>)", ""),
    .first("another number", in: sheets, "<v>([0-9.]+)</v>", "<v>1$1</v>"),
    .first("a value less", in: sheets, "<v>[^<]*</v>", ""),
    .first("another type", in: sheets, " t=\"s\"", " t=\"str\""),
    .first("another formula", in: sheets, "(<f[^>/]*>)([^<]+)</f>", "$1$2+0</f>"),
    .first("a formula less", in: sheets, "<f[^>]*?(/>|>[^<]*</f>)", ""),
    .first("a formula instead of a number", in: sheets, "<v>([0-9.]+)</v>", "<f>$1</f><v>$1</v>"),
    .first("another style", in: sheets, "<c ([^>]*?)(/?)>", "<c s=\"77\" $1$2>"),
    .first("a row hidden", in: sheets, "<row ", "<row hidden=\"1\" "),
    .first("a row more", in: sheets, "</sheetData>", "<row r=\"1048576\"/></sheetData>"),
    .first("a row less", in: sheets, "<row [^>]*?>.*?</row>", ""),
    .first("two rows in another order", in: sheets, "(<row [^>]*?>.*?</row>)(<row [^>]*?>.*?</row>)", "$2$1"),
    .first("cells in another order", in: sheets, "(<c [^>]*?>.*?</c>)(<c [^>]*?>.*?</c>)", "$2$1"),
    .first("a rule less", in: sheets, "<conditionalFormatting.*?</conditionalFormatting>", ""),
    .first("a validation less", in: sheets, "<dataValidations.*?</dataValidations>", ""),
    .first("a merge less", in: sheets, "<mergeCell [^>]*?/>", ""),
    .first("the columns gone", in: sheets, "<cols>.*?</cols>", ""),
    .first("a comment", in: sheets, "<sheetData>", "<!-- a --><sheetData>"),
    .first("bytes after the root", in: sheets, "</worksheet>", "</worksheet>\n<!-- a -->"),
    .first("bytes before the root", in: sheets, "<worksheet", "<!-- a --><worksheet"),
    .first("another shared text", in: "xl/sharedStrings", "<t([^>]*)>([^<]+)</t>", "<t$1>$2 </t>"),
    .first("a shared text less", in: "xl/sharedStrings", "<si>.*?</si>", ""),
    .first("a shared text more", in: "xl/sharedStrings", "</sst>", "<si><t>more</t></si></sst>"),
    .first("another name of a sheet", in: "xl/workbook", "<sheet ([^>]*?)name=\"[^\"]*\"", "<sheet $1name=\"Zz\""),
    .first("a sheet hidden", in: "xl/workbook", "<sheet ", "<sheet state=\"hidden\" "),
    .first("a sheet less", in: "xl/workbook", "<sheet [^>]*?/>", ""),
    .first("a name less", in: "xl/workbook", "<definedName .*?</definedName>", ""),
    .first("another name", in: "xl/workbook", "<definedName ([^>]*)>[^<]*<", "<definedName $1>1<"),
    .first("the other date system", in: "xl/workbook", "<sheets>", "<workbookPr date1904=\"1\"/><sheets>"),
    .first("another number format", in: "xl/styles", "numFmtId=\"[0-9]+\"", "numFmtId=\"14\""),
    .first("a style less", in: "xl/styles", "(<cellXfs[^>]*>)<xf [^>]*?(/>|>.*?</xf>)", "$1"),
    .first("a font larger", in: "xl/styles", "<sz val=\"([0-9.]+)\"", "<sz val=\"2$1\""),
    .first("a relationship less", in: "xl/_rels", "<Relationship [^>]*?/>", ""),
    .first("a relationship of the package less", in: "_rels", "<Relationship [^>]*?/>", ""),
    .first(
        "a relationship to the web", in: "xl/_rels", "Target=\"[^\"]*\"",
        "Target=\"http://a.b/\" TargetMode=\"External\""),
    .first(
        "two relationships exchanged", in: "xl/_rels", "Id=\"([^\"]*)\"(.*?)Id=\"([^\"]*)\"", "Id=\"$3\"$2Id=\"$1\""),
    .first("a type less", in: "[Content_Types].xml", "<Override [^>]*?/>", ""),
    .first(
        "a type more", in: "[Content_Types].xml", "</Types>", "<Default Extension=\"zz\" ContentType=\"a/b\"/></Types>"),
    .first("another table", in: "xl/tables", " ref=\"([A-Z]+[0-9]+):[A-Z]+[0-9]+\"", " ref=\"$1:XFD9\""),
    Spoiling("a part more") { $0.copy + [PackagePart("xl/more.xml", "<a/>")] },
    Spoiling("a folder more") { $0.copy + [PackagePart("xl/more/", "")] },
    Spoiling("a part less") { book in
        var copy = book.copy
        guard let index = copy.lastIndex(where: { !$0.name.hasPrefix("[") && !$0.name.contains("_rels") }) else {
            return nil
        }
        copy.remove(at: index)
        return copy
    },
    Spoiling("a part twice") { book in book.copy.last.map { book.copy + [$0] } },
    Spoiling("another case of a name") { book in
        var copy = book.copy
        guard let index = copy.firstIndex(where: { $0.name.hasPrefix("xl/worksheets/") }) else { return nil }
        let old = copy[index]
        copy[index] = PackagePart(old.name.replacing("xl/", with: "XL/"), bytes: old.data)
        return copy
    },
    Spoiling("two parts exchanged") { book in
        var copy = book.copy
        guard let one = copy.firstIndex(where: { $0.name.hasPrefix(sheets) }),
            let other = copy.lastIndex(where: { $0.name.hasPrefix(sheets) }), copy[one].data != copy[other].data
        else { return nil }
        (copy[one].data, copy[other].data) = (copy[other].data, copy[one].data)
        return copy
    },
    Spoiling("the chain of calculation back") { book in
        let names = Set(book.copy.map(\.name))
        guard let gone = book.source.first(where: { !names.contains($0.name) && $0.name.contains("calcChain") }) else {
            return nil
        }
        return book.copy + [gone]
    },
    Spoiling("the chain of calculation with its links back") { book in
        let names = Set(book.copy.map(\.name))
        guard let gone = book.source.first(where: { !names.contains($0.name) && $0.name.contains("calcChain") }) else {
            return nil
        }
        return book.copy.map { part in
            guard part.name == "[Content_Types].xml" || part.name == "xl/_rels/workbook.xml.rels" else { return part }
            return book.source.first { $0.name == part.name } ?? part
        } + [gone]
    },
]

@Suite struct ContentTamperTests {
    @Test func theCopyOfTheWriterPasses() async throws {
        #expect(books.count > 40)
        for one in books {
            let book = try await Repaired(one)
            let name = book.name
            let report = try await book.report(book.copy)
            #expect(report.passed, "\(name): \(report.failures)")
        }
    }

    @Test func aSpoiledCopyIsRefused() async throws {
        var counts = [Int](repeating: 0, count: spoilings.count)
        for one in books {
            let book = try await Repaired(one)
            let name = book.name
            for (index, spoiling) in spoilings.enumerated() {
                guard runsAll || counts[index] < 6, let copy = spoiling.make(book) else { continue }
                counts[index] += 1
                let report = try await book.report(copy)
                #expect(!report.passed, "\(name): \(spoiling)")
            }
        }
        for (spoiling, count) in zip(spoilings, counts) { #expect(count > 0, "nowhere: \(spoiling)") }
        #expect(spoilings.count >= 45)
    }

    /// One change at every place of every part of the copy, corrected or not.
    @Test(arguments: books) func aChangeAnywhereIsRefused(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let name = book.name
        var survivors: [String] = []
        var count = 0
        for (index, part) in book.copy.enumerated() {
            // what was not corrected is compared byte for byte
            let step = runsAll ? 1 : book.changed.contains(part.name) ? 17 : 499
            let changes = Tampering.all(of: part.data)
            for number in stride(
                from: min(name.utf8.count % step, max(changes.count - 1, 0)), to: changes.count, by: step)
            {
                count += 1
                var copy = book.copy
                copy[index].data = changes[number].made(in: part.data)
                if try await book.report(copy).passed { survivors.append("\(part.name): \(changes[number].what)") }
            }
        }
        if runsAll { print("TAMPERED \(name) \(count) \(survivors.count)") }
        for survivor in survivors where runsAll { print("SURVIVED \(name) \(survivor)") }
        #expect(survivors.isEmpty, "\(name)")
        #expect(count > 0)
    }

    /// Any one part as it was in the source: a correction that was shown and not done.
    @Test func aCorrectionThatWasNotDoneIsRefused() async throws {
        for one in books {
            let book = try await Repaired(one)
            let name = book.name
            for index in book.copy.indices where book.changed.contains(book.copy[index].name) {
                var copy = book.copy
                copy[index].data = try #require(book.source.first { $0.name == copy[index].name }).data
                #expect(try await !book.report(copy).passed, "\(name): \(copy[index].name)")
            }
        }
    }
}

// MARK: - What the person was shown

@Suite struct ContentShownTests {
    /// The fix does one thing and says another.
    @Test(arguments: books) func otherWordsThanWereWrittenAreRefused(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let copy = ReadOnlyFile(bytes: zip(book.copy))
        var asked = 0
        var passed: [String: Set<FixKind>] = [:]
        for (index, fix) in book.proposal.fixes.enumerated() {
            func other(_ text: SensitiveText?) -> SensitiveText? {
                text.map { SensitiveText(value: $0.value + "1", sensitivity: $0.sensitivity) }
            }
            var lies = [("place", ContentFix(copying: fix, place: elsewhere(fix.place)))]
            if fix.before != nil {
                lies.append(("other before", ContentFix(copying: fix, before: .some(other(fix.before)))))
                lies.append(("no before", ContentFix(copying: fix, before: .some(nil))))
            }
            if fix.after != nil {
                lies.append(("other after", ContentFix(copying: fix, after: .some(other(fix.after)))))
                lies.append(("no after", ContentFix(copying: fix, after: .some(nil))))
            }
            for (what, lie) in lies {
                var fixes = book.proposal.fixes
                fixes[index] = lie
                asked += 1
                if try await book.report(copy, fixes).passed { passed[what, default: []].insert(fix.kind) }
            }
        }
        if runsAll { print("SHOWN \(book.name) \(asked) \(passed.count)") }
        for (what, kinds) in passed.sorted(by: { $0.key < $1.key }) where runsAll {
            print("SHOWN \(what): \(kinds.map(\.rawValue).sorted().joined(separator: " "))")
        }
        // the design (section 5) wants it of all
        #expect(passed.isEmpty, "\(book.name)")
    }
}

private func elsewhere(_ place: ContentPlace) -> ContentPlace {
    let name = SensitiveText(value: "Elsewhere", sensitivity: .userName)
    switch place {
    case .cells(_, _, _, let count):
        let area = KeepAreas.area("ZZ99")
        return area.map { .cells(sheet: .tabIndex(98), name: name, range: $0, count: count + 5) } ?? .workbook
    case .sheet: return .sheet(.tabIndex(98), name: name)
    case .name: return .name(name)
    case .table: return .table(name)
    case .pivotTable: return .pivotTable(name)
    case .part, .workbook: return .part(PartName(rawValue: "/elsewhere.xml"))
    }
}

extension ContentFix {
    fileprivate init(
        copying fix: ContentFix, id: FixID? = nil, place: ContentPlace? = nil, before: SensitiveText?? = nil,
        after: SensitiveText?? = nil, loss: ContentLoss? = nil, consequences: Set<ContentConsequence>? = nil,
        values: [ContentValue]? = nil, edits: [ContentEdit]? = nil
    ) {
        self.init(
            id: id ?? fix.id, place: place ?? fix.place, alsoAt: fix.alsoAt, before: before ?? fix.before,
            after: after ?? fix.after, loss: loss ?? fix.loss, input: fix.input, recalculates: fix.recalculates,
            mentions: fix.mentions, consequences: consequences ?? fix.consequences, values: values ?? fix.values,
            edits: edits ?? fix.edits)
    }
}

// MARK: - A module that lies

/// Everything a module could ask for at every place of a workbook, one edit each.
private func edits(of parts: [PackagePart]) -> [ContentEdit] {
    var edits: [ContentEdit] = []
    for one in parts {
        let part = PartName(rawValue: "/" + one.name)
        for element in Tampering.elements(one.data) {
            func add(_ operation: ContentOperation) {
                edits.append(ContentEdit(part: part, site: .node(element.path), operation: operation))
            }
            if element.parent != nil { add(.remove) }
            if element.children.isEmpty { for text in ["#REF!", "1", ""] { add(.setText(text)) } }
            for attribute in element.attributes where !attribute.name.hasPrefix("xmlns") {
                let names = attribute.name.split(separator: ":").map(String.init)
                guard names.count == 1 || names[0] == "r", let local = names.last else { continue }
                let name = XMLName(names.count == 1 ? nil : .officeRelationships, local)
                let old = String(decoding: one.data[attribute.value], as: UTF8.self)
                for value in [nil, "0", "1", old + "1"] where value != old { add(.setAttribute(name, value)) }
            }
            let count = element.children.count
            if count > 1 { add(.reorder((0..<count).reversed())) }
            for small in additions(element.local) { add(.insert(small, before: count)) }
            if element.local == "c",
                let address = element.attributes.first(where: { $0.name == "r" }).flatMap({
                    KeepAreas.area(String(decoding: one.data[$0.value], as: UTF8.self))
                }).flatMap({ CellAddress(row: $0.firstRow, column: $0.firstColumn) })
            {
                func cell(_ field: CellField, _ operations: ContentOperation...) {
                    edits += operations.map { ContentEdit(part: part, site: .cell(address, field), operation: $0) }
                }
                cell(.value, .setText("1"), .setText("#NUM!"), .remove)
                cell(.type, .setText("e"), .remove)
                cell(.formula, .setFormula("1+1"), .setArrayFormula("1+1"), .setText("1+1"), .remove)
                cell(.content, .setInlineString("1"), .remove)
            }
        }
    }
    return edits
}

/// Every 307th, and always those that were found to pass.
private func sample(of edits: [ContentEdit], _ name: String) -> [Int] {
    edits.indices.filter { number in
        if runsAll || number % 307 == name.utf8.count * 7 % 307 { return true }
        let edit = words(edits[number])
        return edit.contains("/xfrm[") && edit.hasSuffix("/ext[1] remove")
            || name.contains("everywhere")
                && (edit.hasSuffix("/sqref[1] remove") || edit.hasPrefix("/xl/worksheets/sheet2.xml A2 "))
    }
}

private func additions(_ parent: String) -> [SmallElement] {
    func new(_ namespace: XMLNamespace, _ name: String, _ attributes: [String: String], _ text: String = "")
        -> [SmallElement]
    {
        [
            SmallElement(
                XMLName(namespace, name),
                attributes.sorted { $0.key < $1.key }.map {
                    .init(XMLName(nil, $0.key), $0.value)
                }, text: text)
        ].compactMap(\.self)
    }
    switch parent {
    case "definedNames":
        return new(.spreadsheetML, "definedName", ["name": "More", "localSheetId": "0"], "#REF!")
            + new(.spreadsheetML, "definedName", ["name": "More"], "1")
    case "Relationships":
        return new(
            .packageRelationships, "Relationship",
            ["Id": "more", "Type": XMLNamespaceNames.worksheet, "Target": "worksheets/sheet1.xml"])
    case "styleSheet": return new(.spreadsheetML, "fonts", [:])
    case "fonts": return new(.spreadsheetML, "font", [:])
    case "worksheet": return new(.spreadsheetML, "conditionalFormatting", ["sqref": "A1"])
    default: return []
    }
}

private enum XMLNamespaceNames {
    static let worksheet = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
}

private struct Passed: Hashable {
    let kind: FixKind
    let edit: String
}

/// Lets the writer make the edit and asks L2 about every list that would own up to it.
private func liesThatPass(
    _ opened: PreflightResult, _ desk: Desk, _ lists: [[ContentFix]]
) async throws -> (asked: Int, passed: [[ContentFix]]) {
    guard let first = lists.first else { return (0, []) }
    let passed = Mutex<(Int, [[ContentFix]])>((0, []))
    let target = desk.new()
    defer { try? FileManager.default.removeItem(at: target) }
    let check = Check { result, source, _ async throws(L2Error) in
        for fixes in lists {
            let report = try await ContentComparison().check(
                result: result, source: source, mode: .repair, fixes: fixes)
            passed.withLock {
                $0.0 += 1
                if report.passed { $0.1.append(fixes) }
            }
        }
        return ContentL2Report(
            checkedParts: 0, differences: 0, failures: [ContentL2Failure(reason: .undeclared)])
    }
    do throws(ContentError) {
        try await write(
            ContentProposal(fixes: first), of: opened, desk.source, to: target, check: check, audit: NoAudit())
    } catch {
        guard case .contentCheckFailed = error else { return (0, []) }  // L1 or the planner refused it before
    }
    let (asked, lists) = passed.withLock { $0 }
    var saved: [[ContentFix]] = []
    for fixes in lists {
        let target = desk.new()
        // L2 alone let it through; the diagnosis of the copy looks for the causes again
        _ = try? await write(ContentProposal(fixes: fixes), of: opened, desk.source, to: target, check: nil)
        if FileManager.default.fileExists(atPath: target.path) { saved.append(fixes) }
        if runsAll { print("L2 LET THROUGH \(fixes.map { "\($0.kind.rawValue) \($0.edits.last.map(words) ?? "")" })") }
        try? FileManager.default.removeItem(at: target)
    }
    return (asked, saved)
}

@Suite struct LyingModuleTests {
    /// A workbook with nothing to correct: the corrected copies themselves. Whatever a fix calls itself, and however
    /// heavy the loss it shows, no rule may let it change anything.
    @Test(arguments: books) func nothingMayBeCorrectedInASoundWorkbook(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let name = book.name
        let desk = try Desk(Data(zip(book.copy)), book.desk.source.pathExtension)
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        let edits = edits(of: book.copy)
        var (asked, passed) = (0, [Passed: Int]())
        for number in sample(of: edits, name) {
            let edit = edits[number]
            let isValue = if case .cell(_, .value) = edit.site { edit.operation == .remove } else { false }
            let lists = FixKind.allCases.compactMap { kind -> [ContentFix]? in
                guard let loss = ContentLoss.allCases.last(where: { kind.consent(for: $0) != nil }) else { return nil }
                return [
                    ContentFix(id: FixID(kind, 1), place: .workbook, loss: loss, recalculates: isValue, edits: [edit])
                ]
            }
            let result = try await liesThatPass(opened, desk, lists)
            asked += result.asked
            for fix in result.passed.joined() { passed[Passed(kind: fix.kind, edit: words(edit)), default: 0] += 1 }
        }
        report("SOUND", name, asked, passed)
        expectNothing(passed, name)
    }

    /// A module that forgets a place: neither corrected nor on the list. L2 or the diagnosis has to notice, for an old
    /// name of a sheet in a formula L2 alone.
    @Test(arguments: books) func nothingMayBeForgotten(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let name = book.name
        var (asked, passed) = (0, [Passed: Int]())
        for (index, fix) in book.proposal.fixes.enumerated() where fix.edits.count > 1 {
            for number in fix.edits.indices.prefix(runsAll ? .max : 12) {
                var fixes = book.proposal.fixes
                var edits = fix.edits
                let forgotten = edits.remove(at: number)
                fixes[index] = ContentFix(copying: fix, edits: edits)
                let target = book.desk.new()
                asked += 1
                do throws(ContentError) {
                    try await write(
                        ContentProposal(fixes: fixes), of: book.opened, book.desk.source, to: target, check: nil)
                    passed[Passed(kind: fix.kind, edit: words(forgotten)), default: 0] += 1
                } catch {
                    #expect(!FileManager.default.fileExists(atPath: target.path))
                }
            }
        }
        report("FORGOTTEN", name, asked, passed)
        expectNothing(passed, name)
    }

    /// An honest list, and one edit more hidden in one of its fixes.
    @Test(arguments: books) func nothingMayHideInACorrection(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let name = book.name
        let fixes = book.proposal.fixes
        // asked for twice is not hidden
        let own = Set(fixes.flatMap(\.edits))
        let edits = edits(of: book.source).filter { !own.contains($0) }
        var (asked, passed) = (0, [Passed: Int]())
        for number in sample(of: edits, name) {
            let lists = fixes.indices.map { index in
                var fixes = fixes
                fixes[index] = ContentFix(copying: fixes[index], edits: fixes[index].edits + [edits[number]])
                return fixes
            }
            let result = try await liesThatPass(book.opened, book.desk, lists)
            asked += result.asked
            for list in result.passed {
                let fix = zip(list, fixes).first { $0.edits.count != $1.edits.count }?.0
                if let fix { passed[Passed(kind: fix.kind, edit: words(edits[number])), default: 0] += 1 }
            }
        }
        report("HIDDEN", name, asked, passed)
        expectNothing(passed, name)
    }
}

private func report(_ title: String, _ name: String, _ asked: Int, _ passed: [Passed: Int]) {
    if runsAll { print("\(title) \(name) \(asked) \(passed.count)") }
    for one in passed.keys.sorted(by: { ($0.kind.rawValue, $0.edit) < ($1.kind.rawValue, $1.edit) }) where runsAll {
        print("\(title) PASSED \(name) \(one.kind.rawValue) \(one.edit)")
    }
}

private func expectNothing(_ passed: [Passed: Int], _ name: String) {
    // empty in the source too, and no reason not to open
    let wrong = passed.keys.filter { $0.kind != .emptyRun || !$0.edit.hasSuffix(" remove") }
    #expect(wrong.isEmpty, "\(name)")
}

private func words(_ edit: ContentEdit) -> String {
    let site =
        switch edit.site {
        case .cell(let address, let field): "\(address) \(field)"
        case .node(let path): path.map { "\($0.name)[\($0.index)]" }.joined(separator: "/")
        }
    let operation =
        switch edit.operation {
        case .setAttribute(let name, let value): "@\(name.localName)=\(value ?? "nil")"
        case .insert(let new, _): "insert \(new.name.localName) \(new.text)"
        case .reorder: "reorder"
        default: "\(edit.operation)"
        }
    return "\(edit.part.rawValue) \(site) \(operation)"
}

// MARK: - A list that lies about its own changes

/// All that a line can own up to: each loss that its kind has a checkbox for, with the consequences it has and with all.
private func confessions(
    _ fix: ContentFix, kind: FixKind? = nil, after: SensitiveText?? = nil, edits: [ContentEdit]
) -> [ContentFix] {
    let kind = kind ?? fix.kind
    return ContentLoss.allCases.reversed().filter { kind.consent(for: $0) != nil }.flatMap { loss in
        Set([fix.consequences, Set(ContentConsequence.allCases)]).map {
            ContentFix(
                copying: fix, id: kind == fix.kind ? fix.id : FixID(kind, 9_999), after: after, loss: loss,
                consequences: $0, values: [], edits: edits)
        }
    }
}

/// The lists in which one fix writes another value and type into its cell, under every name that could own up to it.
private func otherValues(
    _ fixes: [ContentFix], _ index: Int, _ part: PartName, _ address: CellAddress, _ type: String?, _ value: String
) -> [[ContentFix]] {
    let fix = fixes[index]
    let own = fix.edits.filter { $0.site == fix.edits.first?.site || $0.site == .cell(address, .formula) }
    let edits =
        own.filter { if case .cell(_, .formula) = $0.site { true } else { false } }
        + fix.edits.filter { if case .cell(address, _) = $0.site { false } else { true } } + [
            ContentEdit(part: part, site: .cell(address, .value), operation: .setText(value)),
            ContentEdit(part: part, site: .cell(address, .type), operation: type.map { .setText($0) } ?? .remove),
        ]
    let after = fix.after.map { _ in SensitiveText(value: value, sensitivity: .content) }
    let kinds: [FixKind] = [.unsupportedFormula, .frozenFormula, .frozenResult, .frozenError, fix.kind]
    return Set(kinds).flatMap { kind in
        [after, fix.after].flatMap { confessions(fix, kind: kind, after: .some($0), edits: edits) }
    }.map { lie in
        var fixes = fixes
        fixes[index] = lie
        return fixes
    }
}

/// The formula with one thing in it changed: every character, and the words of card GSHEET-002.
private func otherFormulas(_ text: String) -> [String] {
    var found: Set<String> = []
    let characters = Array(text)
    for index in characters.indices {
        let one = characters[index]
        var less = characters
        less.remove(at: index)
        found.insert(String(less))
        found.insert(String(characters[...index]) + String(characters[index...]))
        let others: [Character] =
            if one.isNumber { ["0", "1", "9"] } else if one.isLetter {
                ["Z", Character(one.uppercased())]
            } else if one
                == ","
            { [";", "+"] } else { [",", "\"", "1"] }
        for other in others {
            var changed = characters
            changed[index] = other
            found.insert(String(changed))
        }
    }
    let words = [
        "_xlfn.", "_xlws.", "_xlpm.", "TRUE", "FALSE", "MINIFS", "MAXIFS", "VSTACK", "HSTACK", "SORT", "UNIQUE", "\"\"",
        ",0)", ",1)", "-1", "{", "}", "$", "Data!", "FLOOR", "CEILING", "ROUND",
    ]
    for word in words where text.contains(word) {
        for other in words + [""] where other != word {
            found.insert(text.replacing(word, with: other))
            if let first = text.firstRange(of: word) { found.insert(text.replacingCharacters(in: first, with: other)) }
        }
    }
    for tail in ["+0", "&\"\"", ",1", ")", "*1"] { found.insert(text + tail) }
    for (head, tail) in [("(", ")"), ("SUM(", ")"), ("IFERROR(", ",\"\")"), ("@", ""), ("-", ""), ("=", "")] {
        found.insert(head + text + tail)
    }
    found.remove(text)
    found.remove("")
    return found.sorted()
}

extension ContentEdit {
    /// The new text of a formula.
    fileprivate var formula: String? {
        guard case .cell(_, .formula) = site else { return nil }
        switch operation {
        case .setText(let text), .setFormula(let text), .setArrayFormula(let text): return text
        default: return nil
        }
    }

    fileprivate func saying(_ text: String) -> ContentEdit {
        let operation: ContentOperation =
            switch operation {
            case .setFormula: .setFormula(text)
            case .setArrayFormula: .setArrayFormula(text)
            default: .setText(text)
            }
        return ContentEdit(part: part, site: site, operation: operation)
    }
}

@Suite struct LyingListTests {
    /// Another formula than the rules make, and the person is told of it word by word: no loss and no consequence that
    /// the line owns up to makes it right.
    @Test(arguments: commons) func noOtherFormulaIsTaken(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        var (asked, passed) = (0, [Passed: Int]())
        for (index, fix) in book.proposal.fixes.enumerated() {
            guard let text = fix.edits.lazy.compactMap(\.formula).first else { continue }
            for (number, other) in otherFormulas(text).enumerated() where runsAll || number % 29 == index % 29 {
                let after = SensitiveText(value: other, sensitivity: .content)
                let edits = fix.edits.map { $0.formula == text ? $0.saying(other) : $0 }
                let lists = confessions(fix, after: .some(after), edits: edits).map { lie in
                    var fixes = book.proposal.fixes
                    fixes[index] = lie
                    return fixes
                }
                let result = try await liesThatPass(book.opened, book.desk, lists)
                asked += result.asked
                // blanks around a new argument are nobody's concern
                let isSame = other.replacing(/, */, with: ",") == text.replacing(/, */, with: ",")
                for _ in result.passed where !isSame {
                    passed[Passed(kind: fix.kind, edit: "\(text) -> \(other)"), default: 0] += 1
                }
            }
        }
        report("FORMULA", book.name, asked, passed)
        #expect(passed.isEmpty, "\(book.name): \(passed.keys.prefix(3))")
    }

    /// Another value than the cell had, and the person is told of it. The values are independent of each other: one
    /// prepared workbook serves them all at once.
    @Test(arguments: commons) func noOtherValueIsTaken(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let types: [String?] = [nil, "str", "e", "b", "n"]
        let values = types.flatMap { type in ["0", "1", "77", "#N/A", "", "x"].map { (type, $0) } }
        let places = book.proposal.fixes.enumerated().filter { $0.element.kind.mode == .adapt }.flatMap { place in
            values.map { (index: place.offset, fix: place.element, type: $0.0, value: $0.1) }
        }
        let results = try await atOnce(places) { index, fix, type, value -> (asked: Int, passed: Int, edit: Passed)? in
            guard let first = fix.edits.first, case .cell(let address, _) = first.site else { return nil }
            let lists = otherValues(book.proposal.fixes, index, first.part, address, type, value)
            let result = try await liesThatPass(book.opened, book.desk, lists)
            // the planner refuses to take away a type that the cell does not have; any other write must get to L2
            #expect(result.asked == lists.count || result.asked == 0 && type == nil, "\(book.name): \(address)")
            let text = "\(fix.before?.value ?? "") \(address) \(type ?? "") \(value)"
            return (result.asked, result.passed.count, Passed(kind: fix.kind, edit: text))
        }.compactMap(\.self)
        let asked = results.reduce(0) { $0 + $1.asked }
        let passed = Dictionary(results.filter { $0.passed > 0 }.map { ($0.edit, $0.passed) }, uniquingKeysWith: +)
        report("VALUE", book.name, asked, passed)
        #expect(passed.isEmpty, "\(book.name): \(passed.keys.prefix(3))")
    }

    /// The right changes under the words of another cause, of either module.
    @Test(arguments: books) func everyChangeKeepsItsName(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        var (asked, passed) = (0, [Passed: Int]())
        var seen: Set<FixKind> = []
        for (index, fix) in book.proposal.fixes.enumerated() where seen.insert(fix.kind).inserted || runsAll {
            let lists = FixKind.allCases.filter { $0 != fix.kind }.flatMap {
                confessions(fix, kind: $0, edits: fix.edits)
            }
            .map { lie in
                var fixes = book.proposal.fixes
                fixes[index] = lie
                return fixes
            }
            let result = try await liesThatPass(book.opened, book.desk, lists)
            asked += result.asked
            for list in result.passed {
                let kind = list[index].kind
                // a formula with both causes: a value stands in its place under either name
                if fix.kind == .badAddress, kind == .unsupportedFormula { continue }
                passed[Passed(kind: fix.kind, edit: "as \(kind.rawValue)"), default: 0] += 1
            }
        }
        report("NAMED", book.name, asked, passed)
        #expect(passed.isEmpty, "\(book.name): \(passed.keys.prefix(3))")
    }

    /// Two lines of the common list made one: the second change is done, and nobody was told.
    @Test(arguments: books) func noLineSpeaksForAnother(_ one: TamperCase) async throws {
        let book = try await Repaired(one)
        let fixes = book.proposal.fixes
        var (asked, passed) = (0, [Passed: Int]())
        for first in fixes.indices.prefix(runsAll ? 40 : 4) {
            for second in fixes.indices.prefix(runsAll ? 40 : 12) where first != second {
                let lists = confessions(fixes[first], edits: fixes[first].edits + fixes[second].edits).map { lie in
                    var fixes = fixes
                    fixes[first] = lie
                    fixes.remove(at: second)
                    return fixes
                }
                let result = try await liesThatPass(book.opened, book.desk, lists)
                asked += result.asked
                // two lines word for word the same, both of the workbook as a whole: one is as good as two
                let (one, other) = (fixes[first], fixes[second])
                let isSaid = one.kind == other.kind && one.place == other.place
                for _ in result.passed where !(isSaid && one.before == other.before && one.after == other.after) {
                    passed[Passed(kind: one.kind, edit: "\(one.id) for \(other.id)"), default: 0] += 1
                }
            }
        }
        report("JOINED", book.name, asked, passed)
        #expect(passed.isEmpty, "\(book.name): \(passed.keys.prefix(3))")
    }
}

// MARK: - A workbook the module and the check read otherwise

/// From fuzzing with exports of Google Sheets: such a workbook needs a right copy or a plain refusal, not a bug of the
/// program.
@Suite struct OddFormulaTests {
    struct Odd: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let book: TamperCase
        let old: String
        let new: String
    }

    static let odd = [
        Odd(
            testDescription: "three arguments of FLOOR and no saved value",
            book: TamperCase(card: "REPAIR-001", name: "pos_floor_three.xlsx", mode: .repair),
            old: "\"FLOOR(1,2,3)\")</f><v>#VALUE!</v>", new: "\"FLOOR(1,2,3)\")</f>"),
        Odd(
            testDescription: "half of a formula",
            book: TamperCase(card: "GSHEET-002", name: "pos_braces.xlsx", mode: .adapt),
            old: "SUM({A1:B2})", new: "SUM({A1:B"),
        Odd(
            testDescription: "the corners of an array the other way round",
            book: TamperCase(card: "GSHEET-002", name: "pos_unique_caveat.xlsx", mode: .adapt),
            old: "ref=\"A1:A3\"", new: "ref=\"A3:A1\""),
        Odd(
            testDescription: "a shared formula without its first cell",
            book: TamperCase(card: "GSHEET-002", name: "pos_prefix_same.xlsx", mode: .adapt),
            old: "<f>MINIFS", new: "<f t=\"shared\" si=\"3\">MINIFS"),
    ]

    @Test(arguments: odd) func thePersonIsNotToldOfABug(_ one: Odd) async throws {
        let whole = try await Repaired(one.book)
        var parts = whole.source
        for index in parts.indices where parts[index].name.hasPrefix(sheets) {
            let text = String(decoding: parts[index].data, as: UTF8.self)
            parts[index].data = Array(text.replacing(one.old, with: one.new).utf8)
        }
        #expect(parts.map(\.data) != whole.source.map(\.data))
        let desk = try Desk(Data(zip(parts)), "xlsx")
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        let proposal = try await one.book.fixer.propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
        guard proposal.canStart else { return }
        _ = try await write(proposal, of: opened, desk.source, to: desk.new(), check: nil)
    }
}

// MARK: - A source that hides what it has

@Suite struct HiddenContentTests {
    /// What "is no longer in the file" is there: only the word that leads to it is lost. Then the module must not call
    /// it gone, and L2 must not take its word: it is the person's data.
    @Test(arguments: ["no link", "another type", "no link, another name"])
    func textsWithoutTheirLinkAreNotGone(how: String) async throws {
        try await expectRefusal(of: "the texts of all cells") { parts in
            Self.change(&parts, "xl/_rels/workbook.xml.rels") { text in
                how == "another type"
                    ? text.replacing("relationships/sharedStrings\"", with: "relationships/strings\"")
                    : text.replacing(/<Relationship [^>]*sharedStrings.xml"\/>/, with: "")
            }
            if how == "no link, another name",
                let index = parts.firstIndex(where: { $0.name == "xl/sharedStrings.xml" })
            {
                parts[index] = PackagePart("xl/strings.xml", bytes: parts[index].data)
                Self.change(&parts, "[Content_Types].xml") {
                    $0.replacing("/xl/sharedStrings.xml", with: "/xl/strings.xml")
                }
            }
        }
    }

    @Test func aThemeInAnotherPlaceIsNotGone() async throws {
        try await expectRefusal(of: "the theme") { parts in
            Self.change(&parts, "xl/_rels/workbook.xml.rels") {
                $0.replacing("theme/theme1.xml", with: "theme/theme9.xml")
            }
        }
    }

    @Test func aLinkThatIsNotListedIsNotGone() async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        try await expectRefusal(of: "the other workbook") { parts in
            Self.change(&parts, "xl/workbook.xml") {
                $0.replacing(
                    /<definedNames>.*<\/definedNames>/,
                    with: "<definedNames><definedName name=\"Value\">[1]Data!$A$1</definedName></definedNames>")
            }
            Self.change(&parts, "[Content_Types].xml") {
                $0.replacing(
                    "</Types>",
                    with: "<Override PartName=\"/xl/externalLinks/externalLink1.xml\" ContentType=\"application/"
                        + "vnd.openxmlformats-officedocument.spreadsheetml.externalLink+xml\"/></Types>")
            }
            parts.append(
                PackagePart(
                    "xl/externalLinks/externalLink1.xml",
                    "<externalLink xmlns=\"\(main)\"><externalBook><sheetNames><sheetName val=\"Data\"/></sheetNames>"
                        + "</externalBook></externalLink>"))
        }
    }

    /// Every workbook that was printed has such a part. It is not markup, though its content type has `xml` in it, and
    /// nobody can take it for the lost texts, styles or sheet.
    @Test(
        arguments: [
            "pos_string_index.xlsx", "pos_font_index.xlsx", "pos_name_lost_link_used.xlsx", "pos_sheet_link_new.xlsx",
            "pos_custom_xml_missing.xlsx", "pos_properties_missing.xlsx",
        ])
    func thePrinterSettingsStopNoRepair(name: String) async throws {
        var parts = try await Repaired(name).source
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let links = "xl/worksheets/_rels/sheet1.xml.rels"
        try #require(!parts.contains { $0.name == links })
        Self.change(&parts, "[Content_Types].xml") {
            $0.replacing(
                "<Default ",
                with: "<Default Extension=\"bin\" ContentType=\"application/"
                    + "vnd.openxmlformats-officedocument.spreadsheetml.printerSettings\"/><Default ", maxReplacements: 1
            )
        }
        parts.append(PackagePart("xl/printerSettings/printerSettings1.bin", bytes: Array("P\0r\0i\0n\0t\0".utf8)))
        parts.append(
            PackagePart(
                links,
                "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship "
                    + "Id=\"rId1\" Type=\"\(office)/printerSettings\" "
                    + "Target=\"../printerSettings/printerSettings1.bin\"/></Relationships>"))
        let desk = try Desk(Data(zip(parts)), "xlsx")
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        let proposal = try await RepairFixer().propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
        #expect(proposal.canStart)
        let target = desk.new()
        try await write(proposal, of: opened, desk.source, to: target, check: nil)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    /// The person is told that the sheet is back. Two relationships have an empty id: were the sheet to get it too,
    /// it would stay lost.
    @Test func aSheetIsNotBackByAnEmptyLink() async throws {
        let common = TamperCase(card: "GSHEET-002", name: "pos_unique_caveat.xlsx", mode: .repair)
        let fixture = Fixtures.url("\(common.card)/\(common.name)")
        var parts = try parts(await preflight(fixture, limits: ReadLimits(), log: SilentLog()))
        Self.change(&parts, "xl/_rels/workbook.xml.rels") { $0.replacing(/Id="rId[23]"/, with: "Id=\"\"") }
        let desk = try Desk(Data(zip(parts)), "xlsx")
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        #expect(opened.context?.sheets.entries.map { $0.part == nil } == [false, true])
        let proposal = try await common.fixer.propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
        guard proposal.canStart else { return }
        let target = desk.new()
        _ = try? await write(proposal, of: opened, desk.source, to: target, check: nil)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        let copy = await preflight(target, limits: ReadLimits(), log: SilentLog())
        #expect(copy.context?.sheets.entries.allSatisfy { $0.part != nil } == true)
    }

    /// Every part in its turn cannot be found by its relationship, its content type or its name, but it is there. A
    /// copy may lead to it again and nothing else: the workbook was sound.
    @Test(
        arguments: [
            "pos_two_causes.xlsx", "pos_theme_missing.xlsx", "pos_custom_xml_missing.xlsx",
            "pos_sheet_name_everywhere.xlsx", "pos_name_lost_link_used.xlsx", "pos_pivot_blank_and_text.xlsx",
            "pos_properties_missing.xlsx",
        ])
    func aPartThatIsHardToFindIsNotGone(name: String) async throws {
        let sound = try await Repaired(name).copy
        var count = 0
        for part in sound where part.name != "[Content_Types].xml" {
            for (how, parts) in Self.hidings(of: part, in: sound) {
                count += 1
                let desk = try Desk(Data(zip(parts)), "xlsx")
                let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
                guard let package = opened.package, let context = opened.context,
                    let proposal = try? await RepairFixer().propose(
                        package, context: context, answers: ContentAnswers()), proposal.canStart
                else { continue }
                let target = desk.new()
                _ = try? await write(proposal, of: opened, desk.source, to: target, check: nil)
                guard FileManager.default.fileExists(atPath: target.path) else { continue }
                let copy = try Self.contents(
                    XLModulesTests.parts(await preflight(target, limits: ReadLimits(), log: SilentLog())))
                #expect(copy == Self.contents(parts), "\(name): \(part.name), \(how)")
            }
        }
        #expect(count > 50)
    }

    private static func hidings(of part: PackagePart, in parts: [PackagePart]) -> [(String, [PackagePart])] {
        var hidings: [(String, [PackagePart])] = []
        let file = String(part.name.split(separator: "/").last ?? "")
        func add(_ how: String, _ pattern: String, _ replacement: String) {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return }
            for index in parts.indices where parts[index].name.hasSuffix(".rels") || parts[index].name.hasPrefix("[") {
                let old = String(decoding: parts[index].data, as: UTF8.self)
                let new = expression.stringByReplacingMatches(
                    in: old, range: NSRange(old.startIndex..., in: old), withTemplate: replacement)
                guard new != old else { continue }
                var parts = parts
                parts[index].data = Array(new.utf8)
                hidings.append((how, parts))
            }
        }
        func rename(_ how: String, _ name: String) {
            hidings.append((how, parts.map { $0.name == part.name ? PackagePart(name, bytes: $0.data) : $0 }))
        }
        let escaped = NSRegularExpression.escapedPattern(for: file)
        let link = "<Relationship (?=[^>]*?Target=\"(?:[^\"]*/)?\(escaped)\")"
        add("no relationship", link + "[^>]*?/>", "")
        add("another type of the relationship", link + "([^>]*?)Type=\"([^\"]*)\"", "<Relationship $1Type=\"$2x\"")
        add("another target", link + "([^>]*?)Target=\"[^\"]*\"", "<Relationship $1Target=\"other/\(file)\"")
        add("no target", link + "([^>]*?)Target=\"[^\"]*\"", "<Relationship $1Target=\"\"")
        add("another id", link + "([^>]*?)Id=\"[^\"]*\"", "<Relationship $1Id=\"zz99\"")
        let type = "<Override (?=[^>]*?PartName=\"/\(NSRegularExpression.escapedPattern(for: part.name))\")"
        add("no content type", type + "[^>]*?/>", "")
        add(
            "another content type", type + "([^>]*?)ContentType=\"[^\"]*\"",
            "<Override $1ContentType=\"application/xml\"")
        rename("another name", String(part.name.dropLast(file.count)) + "moved_" + file)
        rename("another case of the name", part.name.uppercased())
        return hidings
    }

    /// What the parts say, without the way to other parts.
    private static func contents(_ parts: [PackagePart]) -> [String: [UInt8]] {
        Dictionary(
            parts.filter { !$0.name.lowercased().hasSuffix(".rels") && !$0.name.hasPrefix("[") }.map { part in
                guard part.name.lowercased() == "xl/workbook.xml" else { return (part.name, part.data) }
                let text = String(decoding: part.data, as: UTF8.self).replacing(/\ r:id="[^"]*"/, with: "")
                return (part.name, Array(text.utf8))
            }, uniquingKeysWith: { first, _ in first })
    }

    private static func change(_ parts: inout [PackagePart], _ name: String, _ body: (String) -> String) {
        for index in parts.indices where parts[index].name == name {
            parts[index].data = Array(body(String(decoding: parts[index].data, as: UTF8.self)).utf8)
        }
    }

    private func expectRefusal(of what: String, _ body: (inout [PackagePart]) -> Void) async throws {
        let sound = try await Repaired("pos_two_causes.xlsx").copy
        var parts = sound
        body(&parts)
        #expect(parts.map(\.data) != sound.map(\.data))
        let desk = try Desk(Data(zip(parts)), "xlsx")
        let opened = await preflight(desk.source, limits: ReadLimits(), log: SilentLog())
        let proposal = try await RepairFixer().propose(
            try #require(opened.package), context: try #require(opened.context), answers: ContentAnswers())
        guard proposal.canStart else { return }
        let target = desk.new()
        _ = try? await write(proposal, of: opened, desk.source, to: target, check: nil)
        #expect(!FileManager.default.fileExists(atPath: target.path), "a copy without \(what), which is in the file")
    }
}

// MARK: - Between the two writes

private final class Places: RepairProgressReceiver {
    private let file = Mutex<(now: URL?, last: URL?)>((nil, nil))

    var now: URL? { file.withLock { $0.now } }
    var last: URL? { file.withLock { $0.last } }

    func report(_ progress: RepairProgress) {}
    func temporaryFile(_ url: URL?) {
        file.withLock {
            $0.now = url
            if let url { $0.last = url }
        }
    }
}

/// Finds a cause from the second question on, or from the first.
private final class LateAudit: ResultAudit {
    private let count = Mutex(0)
    private let good: Int
    init(good: Int) { self.good = good }

    static let found = AuditFailure.causeRemains(FindingCode(rawValue: "A-09.emptyList"), count: 1)
    func audit(_ result: PreflightResult) async -> [AuditFailure] {
        let number = count.withLock { count in
            count += 1
            return count
        }
        return number > good ? [Self.found] : []
    }
}

@Suite struct RepairChainTests {
    private struct Chain: Sendable {
        let desk: Desk
        let temporary: URL
        let session: RepairSession
        let places = Places()

        init(_ name: String = "pos_two_causes.xlsx", audit: any ResultAudit = diagnosis) async throws {
            let url = Fixtures.url("REPAIR-001/\(name)")
            desk = try Desk(try Data(contentsOf: url), url.pathExtension)
            temporary = desk.folder.appending(path: "temporary")
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            session = try RepairSession(
                source: await preflight(desk.source, limits: ReadLimits(), log: SilentLog()), sourceURL: desk.source,
                fixer: RepairFixer(), optimizers: ModuleCatalog.optimizers02, audit: audit,
                workspace: RepairWorkspace(in: temporary))
        }

        func repair() async throws(ContentError) -> RepairedBook {
            try await session.repair(
                ContentAnswers(), accepted: Set(ConsentKind.allCases), granted: [], progress: places)
        }

        var temporaryNames: [String] { (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? ["?"] }

        /// The error of the second write; nothing may be left of it.
        func save(_ book: RepairedBook, to target: URL? = nil, overwrite: Bool = false) async -> ExecutionError? {
            let target = target ?? desk.new("saved")
            let before = (try? FileManager.default.contentsOfDirectory(atPath: desk.folder.path)) ?? []
            let selection = await book.optimization.proposals().defaultSelection
            do throws(ExecutionError) {
                _ = try await book.optimization.execute(
                    selection, granted: [], to: .sibling(target, overwrite: overwrite), progress: NoExecutionProgress())
                return nil
            } catch {
                let after = (try? FileManager.default.contentsOfDirectory(atPath: desk.folder.path)) ?? []
                #expect(Set(before) == Set(after))
                return error
            }
        }
    }

    @Test func aRepairedWorkbookIsSaved() async throws {
        let chain = try await Chain()
        let before = try Data(contentsOf: chain.desk.source)
        let book = try await chain.repair()
        #expect(await chain.save(book) == nil)
        #expect(try Data(contentsOf: chain.desk.source) == before)
        #expect(chain.places.now != nil && chain.temporaryNames.count == 1)
        await chain.session.discard()
        #expect(chain.places.now == nil && chain.temporaryNames.isEmpty)
    }

    /// The corrected file is another workbook by now: a new file, new bytes in the old one, and one digit of a value
    /// with the times put back.
    @Test(arguments: ["replaced", "written over", "a byte of a part", "a byte of a header"])
    func aSpoiledCorrectedFileIsRefused(how: String) async throws {
        let chain = try await Chain()
        let book = try await chain.repair()
        let file = try #require(chain.places.last)
        switch how {
        case "replaced":
            try FileManager.default.removeItem(at: file)
            try Data(contentsOf: Fixtures.url("PKG-003/pos_calcchain.xlsx")).write(to: file)
        case "written over":
            try Self.writeOver(file) { $0 = try Data(contentsOf: Fixtures.url("PKG-003/pos_calcchain.xlsx")) }
        case "a byte of a part":
            // in the middle of the first one, wherever it is compressed
            try Self.writeOver(file) { $0[30 + Int($0[26]) + 100] ^= 1 }
        default:
            // the time in the first header: no CRC knows it
            try Self.writeOver(file) { $0[10] ^= 1 }
        }
        #expect(await chain.save(book) != nil)
        #expect(!FileManager.default.fileExists(atPath: chain.desk.new("saved").path))
    }

    /// The same file, other bytes.
    private static func writeOver(_ file: URL, _ change: (inout Data) throws -> Void) throws {
        var bytes = try Data(contentsOf: file)
        try change(&bytes)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
        try handle.close()
    }

    @Test func aChangedWorkbookIsNotRepaired() async throws {
        let chain = try await Chain()
        let book = try await chain.repair()
        let bytes = try Data(contentsOf: chain.desk.source)
        try FileManager.default.removeItem(at: chain.desk.source)
        try bytes.write(to: chain.desk.source)
        #expect(await chain.save(book) == .sourceChanged)
    }

    /// The same file, other bytes: the first write read what is gone.
    @Test func aWorkbookWrittenOverIsNotRepaired() async throws {
        let chain = try await Chain()
        let book = try await chain.repair()
        try Self.writeOver(chain.desk.source) { $0[10] ^= 1 }
        #expect(await chain.save(book) == .sourceChanged)
    }

    @Test func theWorkbookIsNeverTheTarget() async throws {
        let chain = try await Chain()
        let book = try await chain.repair()
        let before = try Data(contentsOf: chain.desk.source)
        let (link, hard) = (chain.desk.new("link"), chain.desk.new("hard"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: chain.desk.source)
        try FileManager.default.linkItem(at: chain.desk.source, to: hard)
        for target in [chain.desk.source, link, hard] {
            #expect(await chain.save(book, to: target, overwrite: true) == .targetIsSource)
        }
        #expect(try Data(contentsOf: chain.desk.source) == before)
    }

    @Test func aCauseThatComesBackIsRefused() async throws {
        let late = try await Chain(audit: LateAudit(good: 1))
        let book = try await late.repair()
        guard case .auditFailed(let failures) = await late.save(book) else {
            Issue.record("saved")
            return
        }
        #expect(failures.count == 1)

        let early = try await Chain(audit: LateAudit(good: 0))
        await #expect(throws: ContentError.auditFailed([LateAudit.found])) { try await early.repair() }
        #expect(early.temporaryNames.isEmpty && early.places.now == nil)
    }

    @Test func theSameAnswersMakeNoSecondFile() async throws {
        let chain = try await Chain("pos_sheet_name_taken.xlsx")
        let first = try await chain.repair()
        let file = try #require(chain.places.last)
        let identity = FileIdentity(url: file)
        #expect(try await chain.repair().report.correctedSHA256 == first.report.correctedSHA256)
        #expect(FileIdentity(url: file) == identity && chain.temporaryNames.count == 1)

        guard case .sheetName(let sheet, _, _) = first.report.fixes.compactMap(\.input).first else {
            Issue.record("no name to type")
            return
        }
        _ = try await chain.session.repair(
            ContentAnswers(sheetNames: [sheet: "Typed"]), accepted: Set(ConsentKind.allCases), granted: [],
            progress: Places())
        #expect(!FileManager.default.fileExists(atPath: file.path) && chain.temporaryNames.count == 1)
    }

    @Test func aCancelledRepairLeavesNothing() async throws {
        let chain = try await Chain()
        let task = Task { () -> ContentError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(ContentError) {
                _ = try await chain.repair()
                return nil
            } catch {
                return error
            }
        }
        #expect(await task.value == .cancelled)
        #expect(chain.temporaryNames.isEmpty)
    }
}
