// What Excel does not accept in the text of a formula (card A-09, rules 13–15, 17, 29, 30). One pass over the bytes,
// without `FormulaLexer`: most formulas of a workbook go through here, and nearly all of them end at `mayTell`.

/// Quoted names count as one letter of a word, strings and what stands in square brackets are stepped over.
struct OpeningFormula: Equatable {
    /// A word with `$` that is no reference: `$f5a$5`, `$#REF!.$A$1`.
    private(set) var hasBadAddress = false
    /// FLOOR or CEILING with anything but two arguments.
    private(set) var hasWrongArguments = false
    /// ROUND, IFERROR, INDEX and others with one argument: Google lets the second one be left out, Excel does not.
    private(set) var lacksArgument = false
    /// A reference that names a sheet: `Data!A1`, `'My data'!A:B`, `First:Last!$A$1`. A name (`Book!Rate`) is none, and
    /// neither is what is left of a lost reference.
    private(set) var hasSheetReference = false
    /// The address of a cell without a sheet in front.
    private(set) var hasBareCell = false
    /// `;` outside array constants.
    private(set) var hasSemicolon = false
    /// `Table1[…]`.
    private(set) var hasTableReference = false
    /// `#REF!!`: the sheet of the reference is gone.
    private(set) var hasLostSheet = false

    init(_ text: String) {
        var text = text
        text.withUTF8 { scan($0) }
    }

    /// For the formulas of cells, where only the first three of the above can come out: false when they cannot. Most
    /// `$` stand in plain addresses, and most calls have their commas; both are recognized right here.
    static func mayTell(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            var index = 0
            var open = CallsInDoubt()
            while index < bytes.count {
                // capital letters, digits and signs without a meaning here: nearly all of a formula
                if 0x2D...0x5A ~= bytes[index] {
                    index += 1
                    continue
                }
                switch bytes[index] {
                case UInt8(ascii: "$"):
                    guard let end = endOfPlainAddress(at: index, bytes) else { return true }
                    index = end
                    continue
                case UInt8(ascii: "("):
                    // FLOOR( and CEILING(
                    if endsLikeRounding(before: index, bytes) || !open.push(mayLackArgument(before: index, bytes)) {
                        return true
                    }
                case UInt8(ascii: ")"): if open.pop() { return true }
                case UInt8(ascii: ","): open.comma()
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    guard let end = end(ofQuote: bytes[index], from: index, bytes) else { return true }
                    index = end
                case UInt8(ascii: "["):
                    guard let end = endOfBrackets(from: index, bytes) else { return true }
                    index = end
                case UInt8(ascii: "{"):
                    guard let end = endOfConstant(from: index, bytes) else { return true }
                    index = end
                default: break
                }
                index += 1
            }
            return false
        }
    }

    /// The open parentheses of a formula, one bit each: which are calls that need a second argument and have none yet.
    private struct CallsInDoubt {
        private var bits: UInt64 = 0
        private var depth = 0

        /// False: deeper than this can tell.
        @inline(__always)
        mutating func push(_ needsArgument: Bool) -> Bool {
            guard depth < 64 else { return false }
            if needsArgument { bits |= 1 << UInt64(depth) }
            depth += 1
            return true
        }

        @inline(__always)
        mutating func comma() {
            if depth > 0 { bits &= ~(1 << UInt64(depth - 1)) }
        }

        /// Whether a call ends in doubt.
        @inline(__always)
        mutating func pop() -> Bool {
            guard depth > 0 else { return false }
            depth -= 1
            let bit: UInt64 = 1 << UInt64(depth)
            defer { bits &= ~bit }
            return bits & bit != 0
        }
    }

    /// `ROUND(`, `ROUNDUP(`, `ROUNDDOWN(`, `IFERROR(`, `INDEX(`, `.IFNA(`, `.DIST(`, or a longer name that ends so.
    @inline(__always)
    private static func mayLackArgument(before index: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard index >= 5 else { return false }
        let ending: StaticString
        switch bytes[index - 1] & 0xDF {
        case UInt8(ascii: "D"): ending = "ROUND"
        case UInt8(ascii: "R"): ending = "ERROR"
        case UInt8(ascii: "X"): ending = "INDEX"
        case UInt8(ascii: "P"): ending = "UNDUP"
        case UInt8(ascii: "N"): ending = "DDOWN"
        case UInt8(ascii: "A"): ending = ".IFNA"
        case UInt8(ascii: "T"): ending = ".DIST"
        default: return false
        }
        for offset in 0..<5 where (bytes[index - 5 + offset] ^ ending.utf8Start[offset]) & 0xDF != 0 {
            return false
        }
        return true
    }

    private static func endsLikeRounding(before index: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard index >= 5 else { return false }
        return switch bytes[index - 1] & 0xDF {
        case UInt8(ascii: "R"):
            bytes[index - 2] & 0xDF == UInt8(ascii: "O") && bytes[index - 3] & 0xDF == UInt8(ascii: "O")
        case UInt8(ascii: "G"):
            bytes[index - 2] & 0xDF == UInt8(ascii: "N") && bytes[index - 3] & 0xDF == UInt8(ascii: "I")
        default: false
        }
    }

    /// `$A$1`, `$A1`, `A$1`, `$A` or `$1` between plain signs; `start` is its first `$`.
    private static func endOfPlainAddress(at start: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        func isLetter(_ index: Int) -> Bool {
            index < bytes.count && UInt8(ascii: "A")...UInt8(ascii: "Z") ~= bytes[index] & 0xDF
        }
        func isDigit(_ index: Int) -> Bool {
            index < bytes.count && UInt8(ascii: "0")...UInt8(ascii: "9") ~= bytes[index]
        }
        var first = start
        while first > 0, start - first < 4, isLetter(first - 1) { first -= 1 }
        guard start - first < 4, first == 0 || isPlainSign(bytes[first - 1]) else { return nil }
        var end = start + 1
        if first == start {
            while end - start <= 3, isLetter(end) { end += 1 }
            if end > start + 1, end < bytes.count, bytes[end] == UInt8(ascii: "$") {
                end += 1
                guard isDigit(end) else { return nil }
            }
        }
        let digits = end
        while end - digits < 7, isDigit(end) { end += 1 }
        guard end > start + 1, end == bytes.count || isPlainSign(bytes[end]) else { return nil }
        return end
    }

    private static func isPlainSign(_ byte: UInt8) -> Bool {
        switch byte {
        // space % & ( ) * + , - / : ; < = > ^
        case 0x20, 0x25, 0x26, 0x28...0x2D, 0x2F, 0x3A...0x3E, 0x5E: true
        case UInt8(ascii: "!"): true
        default: false
        }
    }

    /// The word being read: letters, digits and `_ . $ \ ?`.
    private struct Word {
        enum Shape { case start, dollar, letters, middleDollar, digits, other }

        var shape = Shape.start
        var letters = 0
        var digits = 0
        var column = 0
        var row = 0
        var hasDollar = false
        var isUpperCase = true
        /// Of the run of letters, digits, `_` and `.` it ends with: whether something but digits and dots is in it.
        var runHasLetter = false
        /// The bytes of that run, if they stand together.
        var runStart: Int?
        /// What stands in front: `Sheet!`, `A1:`, a bracket.
        var isAfterPrefix = false
        /// `Sheet!` stands in front.
        var isAfterSheet = false
        /// `#` stands in front: `#REF!`.
        var isError = false
        /// It has a character nobody knows the meaning of in a formula: nothing is said of such a word.
        var isUnknown = false

        var isEmpty: Bool { shape == .start }
        var isReference: Bool { shape == .letters || shape == .digits }

        var isCell: Bool { isUpperCase && isPlace }

        /// The address of a cell in either case.
        var isPlace: Bool {
            shape == .digits && letters > 0 && column <= XMLCellAddress.maxColumn && 1...XMLCellAddress.maxRow ~= row
        }

        mutating func addLetter(_ byte: UInt8) {
            runHasLetter = true
            if byte & 0x20 != 0 { isUpperCase = false }
            switch shape {
            case .start, .dollar,
                .letters where letters < 3:
                shape = .letters
                letters += 1
                column = column * 26 + Int(byte & 0x1F)
            default: shape = .other
            }
        }

        mutating func addDigit(_ byte: UInt8) {
            guard shape != .other, digits < 7 else {
                shape = .other
                return
            }
            shape = .digits
            digits += 1
            row = row * 10 + Int(byte - UInt8(ascii: "0"))
        }

        mutating func addDollar() {
            hasDollar = true
            (runHasLetter, runStart) = (false, nil)
            switch shape {
            case .start: shape = .dollar
            case .letters: shape = .middleDollar
            default: shape = .other
            }
        }

        mutating func addOther(endsRun: Bool = false, isLetter: Bool = false) {
            shape = .other
            if isLetter { runHasLetter = true }
            if endsRun { (runHasLetter, runStart) = (false, nil) }
        }
    }

    /// An open parenthesis.
    private struct Call {
        enum Need { case none, exactlyTwo, second }

        let need: Need
        var arguments = 1
    }

    private mutating func scan(_ bytes: UnsafeBufferPointer<UInt8>) {
        var index = 0
        var word = Word()
        var calls: [Call] = []
        var braces = 0
        while index < bytes.count {
            let byte = bytes[index]
            if word.runStart == nil { word.runStart = index }
            switch byte {
            case 0x41...0x5A, 0x61...0x7A: word.addLetter(byte)
            case 0x30...0x39: word.addDigit(byte)
            case UInt8(ascii: "$"): word.addDollar()
            case UInt8(ascii: "_"): word.addOther(isLetter: true)
            case UInt8(ascii: "."): word.addOther()
            case UInt8(ascii: "\\"), UInt8(ascii: "?"): word.addOther(endsRun: true)
            case UInt8(ascii: "'"):
                guard let end = Self.end(ofQuote: byte, from: index, bytes) else { return }
                word.addOther(isLetter: true)
                word.runStart = -1  // no name of a function
                index = end
            case UInt8(ascii: "["):
                if word.runHasLetter, !word.isUnknown { hasTableReference = true }
                guard let end = Self.endOfBrackets(from: index, bytes) else {
                    // what follows is not read, as in a reference that is not closed
                    finish(word, before: byte)
                    return
                }
                if (index..<end).contains(where: { Self.isLostSheet(at: $0, bytes) }) { hasLostSheet = true }
                index = end
                if word.isEmpty { word.isAfterPrefix = true }
                word.runStart = -1
            case 0x80...:
                let (scalar, length) = Self.scalar(at: index, bytes)
                switch Self.role(of: scalar) {
                case .letter: word.addOther(isLetter: true)
                case .space:
                    finish(word, before: byte)
                    word = Word()
                case .unknown:
                    word.addOther(endsRun: true)
                    word.isUnknown = true
                }
                index += length - 1
            default:
                finish(word, before: byte)
                switch byte {
                case UInt8(ascii: "\""):
                    guard let end = Self.end(ofQuote: byte, from: index, bytes) else { return }
                    index = end
                case UInt8(ascii: "("):
                    let name = word.isUnknown ? nil : word.runStart.flatMap { $0 >= 0 ? bytes[$0..<index] : nil }
                    calls.append(Call(need: name.map(Self.need(of:)) ?? .none))
                case UInt8(ascii: ")"):
                    if let call = calls.popLast(), call.arguments != 2 {
                        if call.need == .exactlyTwo { hasWrongArguments = true }
                        if call.need == .second, call.arguments < 2 { lacksArgument = true }
                    }
                case UInt8(ascii: "{"): braces += 1
                case UInt8(ascii: "}"): braces = max(0, braces - 1)
                case UInt8(ascii: ","):
                    if braces == 0, !calls.isEmpty { calls[calls.count - 1].arguments += 1 }
                case UInt8(ascii: ";"): if braces == 0 { hasSemicolon = true }
                case UInt8(ascii: "#"): if Self.isLostSheet(at: index, bytes) { hasLostSheet = true }
                default: break
                }
                let namesSheet = byte == UInt8(ascii: "!") && !word.isEmpty && !word.isError && !word.isUnknown
                word = Word()
                word.isAfterSheet = namesSheet
                word.isError = byte == UInt8(ascii: "#")
                word.isAfterPrefix = byte == UInt8(ascii: "!") || byte == UInt8(ascii: ":")
            }
            index += 1
        }
        finish(word, before: 0)
    }

    private mutating func finish(_ word: Word, before next: UInt8) {
        guard !word.isEmpty, !word.isUnknown else { return }
        if word.hasDollar, !word.isReference { hasBadAddress = true }
        if word.isAfterSheet, word.isPlace || word.isReference && next == UInt8(ascii: ":") { hasSheetReference = true }
        if word.isCell, !word.isAfterPrefix, next != UInt8(ascii: "("), next != UInt8(ascii: "!") { hasBareCell = true }
    }

    /// The last byte of a quoted text; the quote itself is written twice inside. nil: it does not end.
    private static func end(ofQuote quote: UInt8, from start: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var index = start + 1
        while index < bytes.count {
            if bytes[index] == quote {
                guard index + 1 < bytes.count, bytes[index + 1] == quote else { return index }
                index += 1
            }
            index += 1
        }
        return nil
    }

    /// The bracket that closes the one at `start`. An apostrophe inside makes the next character an ordinary one.
    private static func endOfBrackets(from start: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var depth = 0
        var index = start
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "'"): index += 1
            case UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
            index += 1
        }
        return nil
    }

    /// The end of an array constant. nil: it has none, or brackets, which no constant has.
    private static func endOfConstant(from start: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "}"): return index
            case UInt8(ascii: "\""):
                guard let end = end(ofQuote: bytes[index], from: index, bytes) else { return nil }
                index = end
            case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "{"), UInt8(ascii: "["), UInt8(ascii: "'"),
                UInt8(ascii: "$"):
                return nil
            default: break
            }
            index += 1
        }
        return nil
    }

    private static func isLostSheet(at index: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes[index...].starts(with: "#REF!!".utf8)
    }

    /// The functions as they are written in a file, in either case; `FLOOR.MATH` is another one.
    private static func need(of name: Slice<UnsafeBufferPointer<UInt8>>) -> Call.Need {
        func matches(_ word: StaticString) -> Bool {
            name.count == word.utf8CodeUnitCount
                && zip(name, UnsafeBufferPointer(start: word.utf8Start, count: word.utf8CodeUnitCount))
                    .allSatisfy { ($0 ^ $1) & 0xDF == 0 }
        }
        if matches("FLOOR") || matches("CEILING") { return .exactlyTwo }
        // with the prefix only: what Excel does with these names without it was not checked (card A-09)
        let others: [StaticString] = [
            "ROUND", "IFERROR", "INDEX", "ROUNDUP", "ROUNDDOWN", "_xlfn.IFNA", "_xlfn.NORM.S.DIST",
        ]
        return others.contains(where: matches) ? .second : .none
    }

    /// The text comes from a `String`, so the bytes are UTF-8.
    private static func scalar(at index: Int, _ bytes: UnsafeBufferPointer<UInt8>) -> (Unicode.Scalar, Int) {
        var decoder = UTF8()
        var rest = bytes[index...].makeIterator()
        guard case .scalarValue(let scalar) = decoder.decode(&rest) else { return ("\u{FFFD}", 1) }
        return (scalar, UTF8.width(scalar))
    }

    private enum Role { case letter, space, unknown }

    /// Of a character outside ASCII. A mark belongs to the letter before it.
    private static func role(of scalar: Unicode.Scalar) -> Role {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber,
            .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
            .letter
        case .spaceSeparator, .lineSeparator, .paragraphSeparator, .control: .space
        default: .unknown
        }
    }
}
