/// The names of the sheets (design 2.6, 3.2): a table built once from the names of the book, so that the
/// same name has the same replacement in `workbook.xml`, in every formula, in the pivot sources and in the
/// properties — and so that no two sheets get one name and no name looks like a reference.
struct SheetNameTable: Sendable {
    /// No name of the right length is left for a sheet; carries no value from the book.
    struct Exhausted: Error {}

    static let attempts = 4_096
    private static let protectedPrefix = "_xlnm."

    private let replacements: [String: String]
    private let pseudonymizer: Pseudonymizer

    /// The names in the order of the book, each once (equal without regard to case count as one).
    init(_ pseudonymizer: Pseudonymizer, names: [String]) throws(Exhausted) {
        self.pseudonymizer = pseudonymizer
        var table: [String: String] = [:]
        var taken: Set<String> = []
        // A new name must not be the old name of another sheet: audit A-2 would take it for a left-over of that
        // sheet (T7 note). The sheet's own old name is excluded below, where a name that cannot change keeps it.
        let old = Set(names.map(Self.fold))
        for name in names where table[Self.fold(name)] == nil {
            let prefix = name.hasPrefix(Self.protectedPrefix) ? Self.protectedPrefix : ""
            let body = String(name.dropFirst(prefix.count))
            let canChange = body.unicodeScalars.contains {
                PseudoText.kind(of: $0.value) == .letter
                    || (PseudoText.kind(of: $0.value) == .digit && $0.value != 0x30)
            }
            var found: String?
            // A name that is a reference itself (`Q1`) gets a name of its own form in every attempt: the check
            // is dropped for it after the attempts with the check are used up.
            for strict in name.isEmpty || !Self.looksLikeReference(name) ? [true] : [true, false] where found == nil {
                for attempt in 0..<Self.attempts {
                    let candidate = prefix + pseudonymizer.text(body, attempt: attempt)
                    let folded = Self.fold(candidate)
                    if strict && Self.looksLikeReference(candidate) { continue }
                    if folded == "history" || taken.contains(folded) { continue }
                    if canChange && folded == Self.fold(name) { continue }
                    if old.contains(folded) && (canChange || folded != Self.fold(name)) { continue }
                    found = candidate
                    break
                }
            }
            guard let found else { throw Exhausted() }
            taken.insert(Self.fold(found))
            table[Self.fold(name)] = found
        }
        replacements = table
    }

    /// The replacement of the name; a name that is not in the table (a reference to a sheet that does not
    /// exist, a sheet of another book) gets the plain replacement of the text, with no checks.
    func replacement(for name: String) -> String {
        replacements[Self.fold(name)] ?? pseudonymizer.text(name)
    }

    /// The same for a name as XML writes it. Nil if a character reference of the name cannot be written for
    /// its replacement with the same number of bytes (the caller refuses the part).
    func replacement(forXML bytes: [UInt8]) -> [UInt8]? {
        let units = PseudoText.parse(bytes, entities: true, percent: false)
        var decoded = String.UnicodeScalarView()
        for unit in units { decoded.append(Unicode.Scalar(unit.scalar) ?? "\u{FFFD}") }
        // a name with a byte that is not UTF-8 or a reference to a control character is not a name to look up
        guard units.allSatisfy({ Unicode.Scalar($0.scalar) != nil }) else { return nil }
        let new = Array(replacement(for: String(decoded)).unicodeScalars)
        guard new.count == units.count else { return nil }

        var changes = [UInt32?](repeating: nil, count: units.count)
        for (position, unit) in units.enumerated() where new[position].value != unit.scalar {
            if let reference = unit.reference {
                let radix: UInt32 = reference.isHex ? 16 : 10
                guard PseudoText.digitCount(new[position].value, radix: radix) <= reference.digits else { return nil }
            } else if unit.range.count != PseudoText.utf8Length(new[position].value) {
                return nil
            }
            changes[position] = new[position].value
        }
        let result = PseudoText.emit(bytes, units, changes)
        return result.count == bytes.count ? result : nil
    }

    private static func fold(_ name: String) -> String { name.lowercased() }

    /// `A1`, `XFD1048576`, `$A$1`, `R`, `C`, `R1C1`, `RC5`: a name that a formula would read as a reference.
    static func looksLikeReference(_ name: String) -> Bool {
        let text = Array(name.lowercased().unicodeScalars.filter { $0 != "$" })
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII }) else { return false }
        func isLetter(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x61 && scalar.value <= 0x7A }
        func isDigit(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x30 && scalar.value <= 0x39 }

        // A1: one to three letters, then digits
        let letters = text.prefix { isLetter($0) }
        let digits = text.dropFirst(letters.count)
        if (1...3).contains(letters.count), !digits.isEmpty, digits.allSatisfy(isDigit) { return true }

        // R1C1: `r`, `c`, `r5`, `c5`, `rc`, `r5c`, `rc5`, `r5c5`
        guard text.first == "r" || text.first == "c" else { return false }
        var rest = text[...]
        var seen: [Unicode.Scalar] = []
        while let head = rest.first, head == "r" || head == "c" {
            seen.append(head)
            rest = rest.dropFirst()
            rest = rest.drop(while: isDigit)
        }
        return rest.isEmpty && (seen == ["r"] || seen == ["c"] || seen == ["r", "c"])
    }
}
