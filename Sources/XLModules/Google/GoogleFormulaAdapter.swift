// From a formula Google Sheets wrote to one Excel understands (card GSHEET-002, section 2).

import XLCore

enum GoogleFormulaAdapter {
    /// - Parameters:
    ///   - formula: the text of `<f>` of a cell in an export of Google, unescaped.
    ///   - saved: the value of the cell; nil: there is none.
    ///   - isGroup: a shared or an array formula. A frozen one is not touched then: Google writes none.
    ///   - isShared: a shared one, which cannot become an array formula.
    static func answer(
        to formula: String, saved: GoogleSaved?, isGroup: Bool = false, isShared: Bool = false,
        policy: GooglePolicy = GooglePolicy()
    ) -> GoogleAnswer {
        if formula.contains("DUMMYFUNCTION"), let frozen = GoogleFrozenFormula(formula) {
            return frozen.answer(saved: saved, isGroup: isGroup, policy: policy)
        }
        var rewrite = GoogleRewrite(formula)
        rewrite.run()
        rewrite.lookForArrays(canBeArray: !isGroup, isGroup: isGroup && !isShared)
        return rewrite.answer(saved: saved, policy: policy)
    }
}

/// `IFERROR(__xludf.DUMMYFUNCTION("source"),constant)`: what Google writes for a formula Excel has no function for.
struct GoogleFrozenFormula: Equatable {
    /// The formula as it was in Google, or `"COMPUTED_VALUE"` with its quotes in the other cells of a result.
    let source: String
    let constant: GoogleSaved

    var isRest: Bool { source == "\"COMPUTED_VALUE\"" }

    /// nil: anything but exactly this form.
    init?(_ formula: String) {
        let tokens = FormulaLexer.tokens(of: formula)
        let bytes = Array(formula.utf8)
        func text(_ index: Int) -> String { String(decoding: bytes[tokens[index].range], as: UTF8.self) }
        // IFERROR ( __xludf.DUMMYFUNCTION ( " source " ) , … )
        guard (11...13).contains(tokens.count), tokens[0].kind == .function, text(0).uppercased() == "IFERROR",
            text(1) == "(", tokens[2].kind == .function, text(2) == "__xludf.DUMMYFUNCTION", text(3) == "(",
            text(4) == "\"", tokens[5].kind == .string, text(6) == "\"", text(7) == ")", text(8) == ",",
            text(tokens.count - 1) == ")"
        else { return nil }
        source = text(5).replacing("\"\"", with: "\"")
        let rest = 9..<(tokens.count - 1)
        switch rest.count {
        case 1 where tokens[9].kind == .number: constant = .number(text(9))
        case 1 where tokens[9].kind == .boolean: constant = .boolean(text(9).uppercased() == "TRUE")
        case 2 where text(9) == "-" && tokens[10].kind == .number: constant = .number("-" + text(10))
        case 2 where text(9) == "\"" && text(10) == "\"": constant = .text("")
        case 3 where tokens[10].kind == .string && text(11) == "\"":
            constant = .text(text(10).replacing("\"\"", with: "\""))
        default: return nil
        }
    }

    /// IFERROR of a function Excel does not have is always the constant, so the constant may stand alone - as long as
    /// it is what the cell shows.
    func answer(saved: GoogleSaved?, isGroup: Bool, policy: GooglePolicy) -> GoogleAnswer {
        guard !isGroup, let saved, saved.isSame(as: constant) else { return .unchanged([.unknownFrozen]) }
        guard policy.frozen == .value else { return .unchanged([.frozenKept]) }
        let reason = isRest ? GoogleReason.frozenRest : .frozen
        if case .text(let text) = saved, GoogleFormulaTable.errors.contains(text) {
            return .change(.init(result: .savedError(text), loss: .data, reasons: [reason, .frozenError]))
        }
        return .change(.init(result: .savedValue, loss: isRest ? .none : .formula, reasons: [reason]))
    }
}

extension GoogleSaved {
    /// `1.0` in a formula and `1` in the cell are one number.
    func isSame(as other: GoogleSaved) -> Bool {
        if case .number(let a) = self, case .number(let b) = other {
            guard let a = Double(a), let b = Double(b), a.isFinite else { return false }
            return a == b
        }
        return self == other
    }
}
