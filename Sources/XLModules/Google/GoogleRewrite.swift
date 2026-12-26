// The rewriting of one formula: what stands where is read once, every rule puts its edits into one list, and the edits
// never overlap, so nested rules need no order.

import XLCore

struct GoogleRewrite {
    private struct Edit {
        let range: Range<Int>
        let text: String
    }

    private let formula: String
    private let bytes: [UInt8]
    private let outline: GoogleFormulaOutline?
    private var edits: [Edit] = []
    private var loss = GoogleLoss.none
    private var reasons: Set<GoogleReason> = []
    private var notices: Set<GoogleNotice> = []
    /// Excel does not open the workbook with this formula, and there is no other to put in its place.
    private var isStuck = false
    /// Excel does not open the workbook with this formula as it is.
    private var closes = false
    /// The formula is not certain in some place, but opens as it is: all of it stays.
    private var isUnsure = false
    /// The copy has to have an array formula.
    private var isArray = false
    private var isWide = false

    init(_ formula: String) {
        self.formula = formula
        bytes = Array(formula.utf8)
        outline = GoogleFormulaOutline(formula, bytes)
    }

    mutating func run() {
        guard let outline else {
            notices.insert(.unreadable)
            return
        }
        for call in outline.calls { add(call, outline) }
        for brace in outline.braces where !brace.isConstant { add(brace, outline) }
        addParameters(outline)
    }

    /// - Parameters:
    ///   - canBeArray: the formula stands in one cell and may get other attributes.
    ///   - isGroup: it is an array formula already.
    mutating func lookForArrays(canBeArray: Bool, isGroup: Bool) {
        guard let outline else { return }
        let use = GoogleArrayUse.answer(outline, isGroup: isGroup)
        switch use {
        case .ordinary: break
        case .precaution where edits.isEmpty: break
        case .array(let isWide) where canBeArray && !edits.isEmpty,
            .precaution(let isWide) where canBeArray:
            (isArray, self.isWide) = (true, isWide)
        case .array, .precaution, .unclear, .lost:
            // of a formula that needs no change this is all there is to say
            notices.insert(.unreadable)
            isUnsure = true
        }
    }

    func answer(saved: GoogleSaved?, policy: GooglePolicy) -> GoogleAnswer {
        // what stays because of a parameter must not stay when it also keeps the workbook closed
        let isStuck = isStuck || isUnsure && closes
        let byPolicy =
            policy.differing == .value && !reasons.isDisjoint(with: [.sort, .sortOrder, .unique])
            || policy.textFormats == .value && notices.contains(.textFormat)
        if isStuck || byPolicy {
            switch saved {
            case .number, .text, .boolean:
                return .change(
                    .init(
                        result: .savedValue, loss: .formula, reasons: [isStuck ? .noEquivalent : .byPolicy],
                        closes: isStuck || closes))
            case .error, nil:
                if isStuck { return .impossible }
            }
        }
        if isUnsure || edits.isEmpty { return .unchanged(notices) }
        return .change(
            .init(
                result: .formula(result), loss: loss, reasons: reasons, notices: notices, closes: closes,
                isArray: isArray, isWide: isWide))
    }

    private var result: String {
        var out: [UInt8] = []
        var from = 0
        // what is put in front of a token stands before what takes its place
        let order = edits.sorted {
            ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound)
        }
        for edit in order where edit.range.lowerBound >= from {
            out += bytes[from..<edit.range.lowerBound]
            out += Array(edit.text.utf8)
            from = edit.range.upperBound
        }
        return String(decoding: out + bytes[from...], as: UTF8.self)
    }

    private mutating func edit(_ range: Range<Int>, _ text: String, _ loss: GoogleLoss, _ reason: GoogleReason) {
        edits.append(Edit(range: range, text: text))
        self.loss = max(self.loss, loss)
        reasons.insert(reason)
    }

    private mutating func insert(_ text: String, at offset: Int, _ loss: GoogleLoss, _ reason: GoogleReason) {
        edit(offset..<offset, text, loss, reason)
    }

    // MARK: functions

    private mutating func add(_ call: GoogleFormulaOutline.Call, _ outline: GoogleFormulaOutline) {
        if call.name == "TEXT", call.arguments.count == 2, let format = outline.string(call.arguments[1]),
            GoogleForms.kind(ofFormat: format) != nil
        {
            notices.insert(.textFormat)
        }
        guard call.prefix.isEmpty else { return }
        let start = outline.tokens[call.token].range.lowerBound
        var missing = GoogleFormulaTable.defaults[call.name]
        if call.arguments.count != 1 || outline.isBlank(call.arguments[0]) { missing = nil }
        if let missing {
            let end = outline.tokens[call.close].range.lowerBound
            insert("," + missing.argument, at: end, missing.loss, missing.reason)
        }
        if let entry = GoogleFormulaTable.functions[call.name] {
            guard GoogleFormulaTable.takes(call.name, call.arguments.count + (missing == nil ? 0 : 1)) else {
                notices.insert(.arguments)
                isUnsure = true
                return
            }
            insert(entry.prefix, at: start, entry.loss, entry.reason)
        } else if missing != nil {
            closes = true
        } else {
            switch call.name {
            case "SORT": addSort(call, outline)
            case "FILTER": isStuck = true
            case "INDEX": if call.arguments.count == 1 { isStuck = true }
            case "__XLUDF.DUMMYFUNCTION": notices.insert(.unknownFrozen)
            case "IMAGE": notices.insert(.image)
            case let name where GoogleForms.googleOnly.contains(name): notices.insert(.googleFunction)
            case let name where GoogleForms.future.contains(name): notices.insert(.unknownFunction)
            default: break
            }
        }
    }

    /// `SORT(range, column, is ascending, …)` → `SORT(range, column, 1 or -1)`; several columns as two arrays.
    private mutating func addSort(_ call: GoogleFormulaOutline.Call, _ outline: GoogleFormulaOutline) {
        let start = outline.tokens[call.token].range.lowerBound
        let keys = call.arguments.dropFirst()
        guard keys.count % 2 == 0, !call.arguments.isEmpty else {
            isStuck = true
            return
        }
        var columns: [String] = []
        var orders: [(token: Int, isAscending: Bool)] = []
        for (index, argument) in keys.enumerated() {
            guard let token = outline.single(argument) else {
                isStuck = true
                return
            }
            let text = outline.text(token)
            if index % 2 == 0 {
                guard text.utf8.allSatisfy({ 48...57 ~= $0 }), let column = Int(text), 1...16_384 ~= column else {
                    isStuck = true
                    return
                }
                columns.append(text)
            } else {
                switch text.uppercased() {
                case "TRUE", "1": orders.append((token, true))
                case "FALSE", "0": orders.append((token, false))
                default:
                    isStuck = true
                    return
                }
            }
        }
        closes = true
        insert(GoogleFormulaTable.sortPrefix, at: start, .noticeable, .sort)
        if orders.count > 1, let first = outline.single(call.arguments[1]), let last = orders.last?.token {
            let range = outline.tokens[first].range.lowerBound..<outline.tokens[last].range.upperBound
            let signs = orders.map { $0.isAscending ? "1" : "-1" }
            edit(
                range, "{\(columns.joined(separator: ","))},{\(signs.joined(separator: ","))}", .formula, .sortOrder)
        } else if let order = orders.first, !order.isAscending {
            edit(outline.tokens[order.token].range, "-1", .formula, .sortOrder)
        }
    }

    // MARK: ranges in braces

    private mutating func add(_ brace: GoogleFormulaOutline.Brace, _ outline: GoogleFormulaOutline) {
        // rows of ranges; every row is as wide as the first, and all ranges of a row are as high as each other
        var widths: Set<Int> = []
        for row in brace.rows {
            let sizes = row.map(outline.size)
            guard let height = sizes.first??.height, sizes.allSatisfy({ $0?.height == height }) else {
                isStuck = true
                return
            }
            widths.insert(sizes.reduce(0) { $0 + ($1?.width ?? 0) })
        }
        guard widths.count == 1, let all = brace.rows.first else {
            isStuck = true
            return
        }
        closes = true
        let isStacked = brace.rows.count > 1
        let open = outline.tokens[brace.open].range
        let close = outline.tokens[brace.close].range
        guard isStacked || all.count > 1 else {
            edit(open, "", .formula, .braces)
            edit(close, "", .formula, .braces)
            return
        }
        edit(open, isStacked ? "_xlfn.VSTACK(" : "_xlfn.HSTACK(", .formula, .braces)
        edit(close, ")", .formula, .braces)
        guard isStacked else { return }
        for separator in brace.rowSeparators { edit(outline.tokens[separator].range, ",", .formula, .braces) }
        for row in brace.rows where row.count > 1 {
            guard let first = outline.trimmed(row[0]), let last = outline.trimmed(row[row.count - 1]) else { continue }
            insert("_xlfn.HSTACK(", at: outline.tokens[first.lowerBound].range.lowerBound, .formula, .braces)
            insert(")", at: outline.tokens[last.upperBound - 1].range.upperBound, .formula, .braces)
        }
    }

    // MARK: parameters of LAMBDA and LET

    private static let parameterPrefix = "_xlpm."

    private mutating func addParameters(_ outline: GoogleFormulaOutline) {
        var declared: Set<Int> = []
        /// By token: the names that begin and end to be seen there.
        var begins: [Int: [String]] = [:]
        var ends: [Int: [String]] = [:]
        /// A name that keeps Excel from opening the workbook when it has no prefix.
        var isClosed = false
        var isUnsure = false
        var hasNames = false
        for call in outline.calls where call.name == "LAMBDA" || call.name == "LET" {
            let isLet = call.name == "LET"
            guard !isLet || call.arguments.count % 2 == 1 && call.arguments.count >= 3 else {
                isUnsure = true
                continue
            }
            for index in stride(from: 0, to: call.arguments.count - 1, by: isLet ? 2 : 1) {
                let argument = call.arguments[index]
                guard let token = outline.single(argument) else {
                    isUnsure = true
                    if !call.prefix.isEmpty { isClosed = true }
                    continue
                }
                let name = outline.text(token)
                if name.lowercased().hasPrefix(Self.parameterPrefix) { continue }
                hasNames = true
                if !call.prefix.isEmpty || GoogleForms.isRowColumn(name) { isClosed = true }
                guard outline.tokens[token].kind == .definedName, Self.isPlain(name) else {
                    isUnsure = true
                    continue
                }
                declared.insert(token)
                // a name of LET is seen after its own value, a parameter of LAMBDA in the last argument
                let from =
                    isLet ? call.arguments[index + 1].upperBound : call.arguments[call.arguments.count - 1].lowerBound
                begins[from, default: []].append(name.lowercased())
                ends[call.close, default: []].append(name.lowercased())
            }
        }
        guard hasNames || isUnsure else { return }
        if isClosed { closes = true }

        var seen: [String: Int] = [:]
        var mentions = declared
        for (index, token) in outline.tokens.enumerated() {
            for name in ends[index] ?? [] { seen[name, default: 0] -= 1 }
            for name in begins[index] ?? [] { seen[name, default: 0] += 1 }
            guard !seen.isEmpty else { continue }
            switch token.kind {
            case .definedName where seen[outline.text(index).lowercased(), default: 0] > 0: mentions.insert(index)
            // a function kept in a name, `r:r`, `r[1]`: how Excel wants them is not checked
            case .function where seen[outline.text(index).lowercased(), default: 0] > 0,
                .reference where seen[outline.text(index).lowercased(), default: 0] > 0,
                .tableName where seen[outline.text(index).lowercased(), default: 0] > 0:
                isUnsure = true
            default: break
            }
        }
        if isUnsure {
            notices.insert(.parameters)
            if isClosed { isStuck = true } else { self.isUnsure = true }
            return
        }
        for index in mentions {
            insert(Self.parameterPrefix, at: outline.tokens[index].range.lowerBound, .none, .prefix)
        }
    }

    /// Letters, digits and `_`. Of the names that are addresses in the R1C1 style only `r` and `c` are certain.
    private static func isPlain(_ name: String) -> Bool {
        let isAddress = GoogleForms.isRowColumn(name) && name.count > 1
        return !isAddress && name.utf8.allSatisfy { FormulaLexer.isNameByte($0) && $0 != 46 && $0 != 92 }
    }
}
