import Foundation
import Testing

@testable import XLCore
@testable import XLModules

/// One formula of `Tools/fixtures/make_gsheet002_fixtures.py` (written by hand) or of its reference.
private struct Expected {
    let formula: String
    let saved: GoogleSaved?
    let isGroup: Bool
    let isShared: Bool
    let answer: GoogleAnswer
    let consequences: Set<ContentConsequence>

    init(_ json: [String: Any], isGroup: Bool) throws {
        formula = try #require(json["f"] as? String)
        self.isGroup = isGroup
        isShared = json["kind"] as? String == "shared" || json["shared"] as? Bool == true
        saved = Self.saved(json["t"] as? String ?? "n", json["v"] as? String)
        let notices = Set(try (json["notices"] as? [String] ?? []).map { try #require(GoogleNotice(rawValue: $0)) })
        let reasons = Set(try (json["reasons"] as? [String] ?? []).map { try #require(GoogleReason(rawValue: $0)) })
        let closes = json["closes"] as? Bool ?? false
        consequences = Set(
            try (json["consequences"] as? [String] ?? []).map { try #require(ContentConsequence(rawValue: $0)) })
        let losses: [String: GoogleLoss] = [
            "none": .none, "noticeable": .noticeable, "formula": .formula, "data": .data,
        ]
        func change(_ result: GoogleAnswer.Change.Result) throws -> GoogleAnswer {
            let loss = try #require(losses[json["loss"] as? String ?? ""])
            return .change(
                .init(
                    result: result, loss: loss, reasons: reasons, notices: notices, closes: closes,
                    isArray: json["array"] as? Bool ?? false, isWide: json["wide"] as? Bool ?? false))
        }
        answer =
            switch json["result"] as? String {
            case "formula": try change(.formula(try #require(json["after"] as? String)))
            case "value": try change(.savedValue)
            case "error": try change(.savedError(try #require(json["v"] as? String)))
            case "impossible": .impossible
            default: .unchanged(notices)
            }
    }

    static func saved(_ type: String, _ value: String?) -> GoogleSaved? {
        guard let value else { return nil }
        return switch type {
        case "e": .error(value)
        case "b": .boolean(value == "1")
        case "n": .number(value)
        default: .text(value)
        }
    }

    /// What the check of the copy says of the answer, when it knows the cells only.
    var proof: ContentLoss? {
        guard case .change(let change) = answer else { return nil }
        return switch (change.result, saved) {
        case (.formula(let new), _): GoogleFormulaCheck.rewrite(from: formula, to: new)?.loss
        case (.savedValue, let saved?):
            GoogleFormulaCheck.loss(from: formula, saved: saved.checked, to: saved.checked)
        case (.savedError(let error), let saved?):
            GoogleFormulaCheck.loss(from: formula, saved: saved.checked, to: .error(error))
        default: nil
        }
    }
}

// the module and the check have types of their own
extension GoogleSaved {
    fileprivate var checked: GoogleFormulaCheck.Saved {
        switch self {
        case .number(let text): .number(text)
        case .text(let text): .text(text)
        case .boolean(let value): .boolean(value)
        case .error(let text): .error(text)
        }
    }
}

extension GoogleLoss {
    fileprivate var checked: ContentLoss {
        switch self {
        case .none: .none
        case .noticeable: .noticeable
        case .formula: .formula
        case .data: .data
        }
    }
}

private func fixtures() throws -> [String: Any] {
    let data = try Data(contentsOf: Fixtures.url("GSHEET-002/expected.json"))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite struct GoogleAdaptationTests {
    @Test func everyFormulaOfTheFixtures() throws {
        let books = try #require(try fixtures()["books"] as? [String: [String: Any]])
        #expect(books.count == 28)
        var count = 0
        for (name, book) in books where book["workbook"] == nil {
            for json in try #require(book["cells"] as? [[String: Any]]) {
                let want = try Expected(json, isGroup: json["kind"] as? String != "normal")
                let answer = GoogleFormulaAdapter.answer(
                    to: want.formula, saved: want.saved, isGroup: want.isGroup, isShared: want.isShared)
                #expect(answer == want.answer, "\(name): \(want.formula)")
                if case .change(let change) = want.answer {
                    #expect(want.proof == change.loss.checked, "\(name): \(want.formula)")
                    #expect(change.consequences == want.consequences, "\(name): \(want.formula)")
                    if case .formula(let new) = change.result {
                        let rewrite = GoogleFormulaCheck.rewrite(from: want.formula, to: new)
                        #expect(rewrite?.consequences == want.consequences, "\(name): \(want.formula)")
                        if !want.isGroup {
                            let need = GoogleArrayCheck.need(of: new)
                            #expect(
                                need == (change.isArray ? .array(isWide: change.isWide) : .none),
                                "\(name): \(want.formula)")
                        }
                    }
                }
                count += 1
            }
        }
        #expect(count > 90)
    }

    @Test func whatTheCheckRefuses() throws {
        let damaged = try #require(try fixtures()["damaged"] as? [[String: String]])
        #expect(damaged.count > 30)
        for pair in damaged {
            let before = try #require(pair["before"])
            let after = try #require(pair["after"])
            #expect(GoogleFormulaCheck.rewrite(from: before, to: after)?.loss == nil, "\(before) → \(after)")
        }
    }

    @Test func theOtherAnswersToTheQuestions() throws {
        let policies: [String: GooglePolicy] = [
            "frozenKept": GooglePolicy(frozen: .keep), "differingByValue": GooglePolicy(differing: .value),
            "textByValue": GooglePolicy(textFormats: .value),
        ]
        for json in try #require(try fixtures()["policies"] as? [[String: Any]]) {
            let want = try Expected(json, isGroup: false)
            let policy = try #require(policies[json["policy"] as? String ?? ""])
            let answer = GoogleFormulaAdapter.answer(to: want.formula, saved: want.saved, policy: policy)
            #expect(answer == want.answer, "\(want.formula)")
        }
    }

    /// The value in the copy is the saved one, and an error only where the text spelled it.
    @Test func valuesTheCheckRefuses() {
        let frozen = "IFERROR(__xludf.DUMMYFUNCTION(\"QUERY(A1)\"),2.0)"
        let rest = "IFERROR(__xludf.DUMMYFUNCTION(\"\"\"COMPUTED_VALUE\"\"\"),\"#N/A\")"
        func loss(
            _ formula: String, _ saved: GoogleFormulaCheck.Saved, _ new: GoogleFormulaCheck.Saved
        ) -> ContentLoss? {
            GoogleFormulaCheck.loss(from: formula, saved: saved, to: new)
        }
        #expect(loss(frozen, .number("2"), .number("2")) == .formula)
        #expect(loss(frozen, .number("3"), .number("3")) == nil)
        #expect(loss(frozen, .number("2"), .number("3")) == nil)
        #expect(loss(frozen, .text("2.0"), .text("2.0")) == nil)
        #expect(loss(rest, .text("#N/A"), .error("#N/A")) == .data)
        #expect(loss(rest, .text("#N/A"), .error("#REF!")) == nil)
        #expect(loss(rest, .text("#N/A"), .text("#N/A")) == ContentLoss.none)
        #expect(loss("INDEX(A1:A3)", .number("1"), .number("1")) == .formula)
        #expect(loss("INDEX(A1:A3)", .error("#REF!"), .error("#REF!")) == nil)
        #expect(loss("INDEX(A1:A3)", .text("#REF!"), .error("#REF!")) == nil)
        // Excel calculates it as it is
        for formula in ["SUM(A1:A3)", "INDEX(A1:A3,1)", "ROUND(A1,2)", "SUM({1,2})", "A1", "SUM("] {
            #expect(loss(formula, .number("1"), .number("1")) == nil, "\(formula)")
        }
    }

    /// Nothing in a workbook may end the app, or take long.
    @Test func brokenAndDeepFormulas() {
        let deep = String(repeating: "ROUND(", count: 50_000)
        let cases = [
            "", ")", "SORT(", "{A1;", "}{", "[", "ROUND(A1]", "LET(", "LAMBDA(,)", "SORT()", "ROUND()", "{}", "\"", "'",
            "{;}", "SUM({,})", "LAMBDA()", "LET(a)", deep, deep + "1" + String(repeating: ")", count: 50_000),
            String(repeating: "{", count: 50_000), String(repeating: "LET(a,1,", count: 60),
        ]
        for formula in cases {
            let answer = GoogleFormulaAdapter.answer(to: formula, saved: .number("1"))
            if case .change(let change) = answer, case .formula(let new) = change.result {
                #expect(
                    GoogleFormulaCheck.rewrite(from: formula, to: new)?.loss == change.loss.checked,
                    "\(formula.prefix(40))")
            }
            _ = GoogleFormulaCheck.rewrite(from: formula, to: formula)?.loss
        }
        let long = Array(repeating: "LAMBDA(a,a+ROUND(a))(1)", count: 5_000).joined(separator: "+")
        guard case .change(let change) = GoogleFormulaAdapter.answer(to: long, saved: nil),
            case .formula(let new) = change.result
        else {
            Issue.record("no formula")
            return
        }
        #expect(GoogleFormulaCheck.rewrite(from: long, to: new)?.loss == ContentLoss.none)
    }

    /// The two halves were written apart: they have to agree on formulas nobody chose, and the check has to notice a
    /// formula that is one token off.
    @Test func bothWaysAgreeOnRandomFormulas() {
        var random = Seeded(state: 20_251_225)
        var changed = 0
        var kept = 0
        var arrays = 0
        for _ in 0..<4_000 {
            let formula = expression(3, [], &random)
            let answer = GoogleFormulaAdapter.answer(to: formula, saved: .number("1"))
            let marks = GoogleForms.verdict(FormulaLexer.tokens(of: formula), Array(formula.utf8), isExport: true).marks
            guard case .change(let change) = answer, case .formula(let new) = change.result else {
                // what stays is nothing that keeps Excel from opening the workbook
                if case .unchanged = answer { #expect(marks.isDisjoint(with: .wontOpen), "\(formula)") }
                kept += 1
                continue
            }
            changed += 1
            if case .change(let change) = GoogleFormulaAdapter.answer(to: formula, saved: .number("1")) {
                if change.isArray { arrays += 1 }
                let need = GoogleArrayCheck.need(of: new)
                #expect(need == (change.isArray ? .array(isWide: change.isWide) : .none), "\(formula) → \(new)")
            }
            #expect(
                GoogleFormulaCheck.rewrite(from: formula, to: new)?.loss == change.loss.checked, "\(formula) → \(new)")
            let left = GoogleForms.verdict(FormulaLexer.tokens(of: new), Array(new.utf8), isExport: true).marks
            #expect(left.isDisjoint(with: .wontOpen), "\(new)")
            // a second run has nothing to do
            if case .change = GoogleFormulaAdapter.answer(to: new, saved: .number("1")) {
                Issue.record("again: \(new)")
            }

            let tokens = FormulaLexer.tokens(of: new).filter { $0.kind != .whitespace }
            guard let token = tokens.randomElement(using: &random) else { continue }
            var bytes = Array(new.utf8)
            bytes.removeSubrange(token.range)
            let damaged = String(decoding: bytes, as: UTF8.self)
            #expect(GoogleFormulaCheck.rewrite(from: formula, to: damaged)?.loss == nil, "\(formula) → \(damaged)")
        }
        #expect(changed > 1_000 && kept > 200 && arrays > 100)
    }

    private func expression(_ depth: Int, _ names: [String], _ random: inout Seeded) -> String {
        func pick(_ items: [String]) -> String { items.randomElement(using: &random) ?? "1" }
        let leaves = ["1", "A1", "$B$2:C4", "Data!A1", "'a b'!A1:B2", "\"SORT(r)\"", "TRUE", "tax", "2.5E-3"]
        let leaf = pick(leaves + names + names)
        guard depth > 0 else { return leaf }
        func inner(_ more: [String] = []) -> String { expression(depth - 1, names + more, &random) }
        let space = pick(["", "", " "])
        let range = pick(["A1:C6", "Data!A1:C6", "UNIQUE(A1:C6)"])
        switch Int.random(in: 0..<19, using: &random) {
        case 0: return "SUM(\(inner()),\(space)\(inner()))"
        case 1: return "\(inner())\(space)+\(inner())"
        case 2: return "MINIFS(\(inner()),\(inner()),1)"
        case 3: return pick(["ROUND", "CEILING", "IFERROR", "ROUNDUP"]) + "(\(inner())\(space))"
        case 4: return "SORT(\(range),\(space)2,\(pick(["TRUE", "FALSE", "0", "1"])))"
        case 5: return "SORT(\(range),2,\(pick(["TRUE", "FALSE"])),3,\(pick(["TRUE", "FALSE"]))\(space))"
        case 14: return pick(["ABS", "SUMPRODUCT", "COUNTA", "UNIQUE", "TRANSPOSE"]) + "(\(inner()))"
        case 15: return "INDEX(\(inner()),\(pick(["1", "2,1", "0", "A1", ",2"])))"
        case 16: return "BYROW(\(inner()),LAMBDA(k,\(inner(["k"]))))"
        case 17: return "SUM(REDUCE(\(leaf),\(inner()),LAMBDA(s,i,\(inner(["s", "i"])))))"
        case 18: return "SUM(IF(\(inner())>1,\(inner()),\(inner())))"
        case 6: return "SUM({A1:A2;\(space)B1:B2})"
        case 7: return "{A1,B1:C1;D1:E1\(space),F1}"
        case 8:
            let name = pick(["r", "c", "a", "Rate", "v_1"])
            return "LAMBDA(\(name),\(inner([name])))(\(inner()))"
        case 9:
            let first = pick(["r", "x", "acc"])
            let second = pick(["r", "y", "tax"])
            return "LET(\(first),\(inner()),\(space)\(second),\(inner([first])),\(inner([first, second])))"
        case 10: return "TEXTJOIN(\",\",TRUE,\(inner()))"
        case 11:
            return pick(["LAMBDA(x1,x1)(1)", "FILTER(A1:A2,B1:B2)", "INDEX(A1:B2)", "TEXT(A1,\"yyyy\")", "{1,2}"])
        case 12: return "IF(\(inner()),(\(inner())),\(inner()))"
        default: return leaf
        }
    }

    /// The formulas of real exports against the reference:
    /// `python3 -I Tools/fixtures/make_gsheet002_reference.py <books> > pairs.jsonl`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_GSHEET_PAIRS"] != nil))
    func realFormulasAgainstTheReference() throws {
        let path = try #require(ProcessInfo.processInfo.environment["XLOPT_GSHEET_PAIRS"])
        var count = 0
        var differences = 0
        for line in try Data(contentsOf: URL(fileURLWithPath: path)).split(separator: 10) {
            let json = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
            let want = try Expected(json, isGroup: json["group"] as? Bool ?? false)
            let answer = GoogleFormulaAdapter.answer(
                to: want.formula, saved: want.saved, isGroup: want.isGroup, isShared: want.isShared)
            var isRight = answer == want.answer
            if case .change(let change) = answer, want.proof != change.loss.checked { isRight = false }
            count += 1
            if !isRight { differences += 1 }
        }
        print("formulas \(count), differences \(differences)")
        #expect(count > 0 && differences == 0)
    }
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
