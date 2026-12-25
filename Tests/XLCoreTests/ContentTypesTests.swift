import Foundation
import Testing
import XLCore

/// The common types of repairing and adapting (design 7.1, Т1).
struct ContentTypesTests {
    private static func fix(
        _ kind: FixKind, _ ordinal: Int = 1, _ loss: ContentLoss, recalculates: Bool = false, edits: [ContentEdit] = []
    ) -> ContentFix {
        ContentFix(
            id: FixID(kind, ordinal), place: .workbook, loss: loss, recalculates: recalculates, edits: edits)
    }

    // MARK: checkboxes

    @Test func everyFixStandsUnderExactlyOneCheckbox() throws {
        var fixes: [ContentFix] = []
        for kind in FixKind.allCases {
            for loss in ContentLoss.allCases where kind.consent(for: loss) != nil {
                fixes.append(Self.fix(kind, loss.rawValue + 1, loss))
            }
        }
        let consents = try ContentConsent.group(fixes)
        #expect(consents.flatMap(\.fixes).count == fixes.count)
        #expect(Set(consents.flatMap(\.fixes)) == Set(fixes.map(\.id)))
        #expect(consents.map(\.kind) == ConsentKind.allCases)
    }

    @Test(arguments: FixKind.allCases)
    func everyKindHasACheckbox(kind: FixKind) {
        #expect(ContentLoss.allCases.contains { kind.consent(for: $0) != nil })
    }

    @Test func aCheckboxNeverHidesAHeavierLoss() {
        for kind in FixKind.allCases {
            for loss in ContentLoss.allCases {
                guard let consent = kind.consent(for: loss) else { continue }
                #expect(loss <= consent.heaviestLoss, "\(kind) \(loss)")
                if consent == .record { #expect(loss == .none, "\(kind)") }
            }
        }
        #expect(throws: ContentError.invalidFix(FixID(.elementOrder, 1), .lossNotShown)) {
            try ContentConsent.group([Self.fix(.elementOrder, 1, .noticeable)])
        }
    }

    @Test func groupsKeepTheOrderAndTheHeaviestLoss() throws {
        let consents = try ContentConsent.group([
            Self.fix(.longText, 1, .data), Self.fix(.emptyRules, 1, .alreadyLost), Self.fix(.cellOrder, 1, .none),
            Self.fix(.argumentCount, 1, .formula, recalculates: true), Self.fix(.emptyName, 1, .alreadyLost),
        ])
        #expect(consents.map(\.kind) == [.record, .lost, .longText, .rounding])
        #expect(consents.map(\.loss) == [.none, .alreadyLost, .data, .formula])
        #expect(consents.map(\.recalculates) == [false, false, false, true])
        #expect(consents[1].fixes == [FixID(.emptyRules, 1), FixID(.emptyName, 1)])
    }

    @Test func twoFixesOfOneIDAreABug() {
        #expect(throws: ContentError.invalidFix(FixID(.emptyName, 1), .repeatedID)) {
            try ContentConsent.group([Self.fix(.emptyName, 1, .alreadyLost), Self.fix(.emptyName, 1, .alreadyLost)])
        }
    }

    @Test func aPrefixOfGoogleIsJudgedByItsFunction() {
        #expect(FixKind.functionPrefix.consent(for: .none) == .record)
        #expect(FixKind.functionPrefix.consent(for: .noticeable) == .googleDifference)
        #expect(FixKind.missingArgument.consent(for: .formula) == .formulaRewritten)
        #expect(FixKind.allCases.filter { $0.mode == .adapt }.count == 8)
    }

    @Test func lossesOfFormulasAndDataAreHigh() {
        #expect(ContentLoss.allCases.filter { $0.risk == .high } == [.formula, .data])
        #expect(ContentLoss.allCases.sorted() == ContentLoss.allCases)
    }

    // MARK: proposal

    @Test func aLeftoverClosesTheRepair() {
        let fixes = [Self.fix(.emptyName, 1, .alreadyLost)]
        #expect(ContentProposal(fixes: fixes).canStart)
        #expect(!ContentProposal(fixes: []).canStart)
        let leftover = ContentLeftover(
            cause: FindingCode(rawValue: "A-09.badAddress"), reason: .noSavedValue, place: .workbook)
        #expect(!ContentProposal(fixes: fixes, leftovers: [leftover]).canStart)
    }

    @Test func pastTheLimitNothingStarts() throws {
        let address = try #require(CellAddress(row: 1, column: 1))
        let edit = ContentEdit(
            part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), site: .cell(address, .value), operation: .remove)
        let most = Array(repeating: edit, count: ContentEdit.maximumCount)
        #expect(ContentProposal(fixes: [Self.fix(.longSheetName, 1, .noticeable, edits: most)]).canStart)
        let over = ContentProposal(fixes: [
            Self.fix(.longSheetName, 1, .noticeable, edits: most), Self.fix(.emptyName, 1, .alreadyLost, edits: [edit]),
        ])
        #expect(over.hasTooManyEdits && !over.canStart)
    }

    /// 500 000 edits in 150 MB: each a fix of its own, as in a workbook of Google, with an array of one edit
    /// (32 bytes of header). Texts of more than 15 bytes come on top.
    @Test func halfAMillionFixesFitInMemory() {
        let perFix = MemoryLayout<ContentFix>.stride + 32 + MemoryLayout<ContentEdit>.stride
        #expect(perFix * ContentEdit.maximumCount <= 150_000_000, "\(perFix) bytes for a fix")
    }

    // MARK: edits

    @Test(arguments: [(1, 1, "A1"), (12, 2, "B12"), (3, 26, "Z3"), (3, 27, "AA3"), (1_048_576, 16_384, "XFD1048576")])
    func addresses(row: Int, column: Int, text: String) {
        #expect(CellAddress(row: row, column: column)?.description == text)
    }

    @Test(arguments: [(0, 1), (1, 0), (1_048_577, 1), (1, 16_385), (.max, 1), (-1, -1)])
    func noAddressOffTheSheet(row: Int, column: Int) {
        #expect(CellAddress(row: row, column: column) == nil)
    }

    @Test func aSmallElementIsSmall() throws {
        let name = XMLName(.spreadsheetML, "font")
        let leaf = try #require(SmallElement(XMLName(.spreadsheetML, "sz"), [.init(XMLName(nil, "val"), "11")]))
        #expect(SmallElement(name, children: Array(repeating: leaf, count: 15))?.elementCount == 16)
        #expect(SmallElement(name, children: Array(repeating: leaf, count: 16)) == nil)
        #expect(SmallElement(name, [.init(XMLName(nil, "a"), "1"), .init(XMLName(nil, "a"), "2")]) == nil)
        #expect(SmallElement(name, text: "x", children: [leaf]) == nil)
    }

    // MARK: sheet name

    @Test(
        arguments: [
            ("Report", nil), ("Отчёт 2026", nil), ("O'Brien", nil), ("a_x00_b", nil),
            (String(repeating: "я", count: 31), nil),
            ("", .empty), ("  ", .empty),
            (String(repeating: "a", count: 32), .tooLong(32)),
            (String(repeating: "😀", count: 16), .tooLong(32)),  // two units each, as Excel counts
            ("a:b", .forbiddenCharacters), ("a\\b", .forbiddenCharacters), ("a/b", .forbiddenCharacters),
            ("a?", .forbiddenCharacters), ("*", .forbiddenCharacters), ("[1]", .forbiddenCharacters),
            ("a\nb", .forbiddenCharacters), ("a\u{0}", .forbiddenCharacters), ("a\u{FFFF}", .forbiddenCharacters),
            ("a_x0041_", .forbiddenCharacters),
            ("'a", .edgeApostrophe), ("a'", .edgeApostrophe),
            ("ИТОГИ", .taken), ("data", .taken), ("STRAẞE", .taken),
        ] as [(String, SheetNameProblem?)])
    func sheetNames(name: String, problem: SheetNameProblem?) {
        #expect(SheetNameRule.check(name, taken: ["Итоги", "Data", "Straße"]) == problem)
    }

    // MARK: export

    @Test(arguments: [(ExportProfile.interface, false), (.userJSON, true), (.corpus, true)])
    func contentLeavesOnlyWithTheListOfChanges(profile: ExportProfile, hidden: Bool) throws {
        let secret = SensitiveText(value: "=SUM(Salaries)", sensitivity: .content)
        #expect(try Redaction.random(profile: profile).exported(secret).contains("Salaries") != hidden)
    }

    @Test func progressStaysWithinTheWay() {
        #expect(RepairProgress(phase: .fixing, fraction: -1).fraction == 0)
        #expect(RepairProgress(phase: .measuring, fraction: 2).fraction == 1)
    }
}
