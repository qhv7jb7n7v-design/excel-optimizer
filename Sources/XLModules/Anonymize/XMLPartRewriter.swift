import XLCore
import XLPackage

/// Sees the values the XML rules decide on: the audit A-1 (design 2.6, section 6; T7 `AuditDictionary`) builds its
/// dictionary from it. Called from the threads of the rewrite, possibly for several parts at once. Raw bytes as the
/// part writes them. Kept attribute values are not reported: the audit finds them itself.
protocol AnonymizerObserver: Sendable {
    /// A text node or an attribute value that was replaced.
    func replaced(_ original: [UInt8], with replacement: [UInt8])
    /// Text that stays: a text node kept by a rule (structure), the result of a formula (its functions and names
    /// stay).
    func kept(_ raw: [UInt8])
}

extension AuditDictionary: AnonymizerObserver {
    func replaced(_ original: [UInt8], with replacement: [UInt8]) {
        replaced(xml: original, with: replacement)
    }

    func kept(_ raw: [UInt8]) {
        kept(xml: raw)
    }
}

/// How one XML part is rewritten: its family and the elements whose attributes the lexer keeps.
struct XMLPartPlan: Sendable {
    let family: PartFamily
    /// Local names (design 2.6 T2: `XMLRewriteDelegate.attributeElements`).
    let attributeElements: [String]
}

/// The XML side of the anonymizer: the rules of F-07 over `XMLRewrite` (design 2.6, 4.2).
struct XMLPartRewriter: Sendable {
    let pseudonymizer: Pseudonymizer
    let sheets: SheetNameTable
    /// The sheets of the book, lower-cased: `TitlesOfParts` tells them from named ranges.
    let sheetNames: Set<String>
    /// Names of the built-in cell styles of the book (`BuiltinCellStyles`): references to them stay.
    var builtinCellStyles: Set<String> = []
    let limits: ReadLimits
    let observer: (any AnonymizerObserver)?
    /// The counts of replaced values (T10), recorded once a part is rewritten whole.
    var counts: ReplacedValuesOutcome? = nil

    func rewrite(_ part: PartName, plan: XMLPartPlan, from source: some ByteSource, to sink: some ByteSink)
        throws(RewriteError)
    {
        var delegate = RulesDelegate(
            part: part, plan: plan, pseudonymizer: pseudonymizer, sheets: sheets, sheetNames: sheetNames,
            observer: observer)
        delegate.builtinCellStyles = builtinCellStyles
        do throws(XMLRewriteError) {
            _ = try XMLRewrite.run(&delegate, from: source, to: sink, limits: limits)
        } catch {
            throw Self.map(error)
        }
        if delegate.failed { throw .unparseable }
        counts?.record(part, delegate.replaced)
    }

    /// T1: a sink that refused is `.cancelled`; nothing of the part's content goes into an error.
    static func map(_ error: XMLRewriteError) -> RewriteError {
        switch error {
        case .read(let read): .read(read)
        case .unsupportedEncoding: .unsupportedEncoding
        case .desync: .desync(tag: 0)
        case .textTooLong: .textTooLong(tag: 0)
        case .replacementLength, .invalidReplacement: .unparseable
        case .sink, .cancelled: .cancelled
        }
    }
}

/// The rules as an `XMLRewriteDelegate`: a stack of open elements, the text rule of each, the data attributes.
struct RulesDelegate: XMLRewriteDelegate {
    let part: PartName
    let family: PartFamily
    let pseudonymizer: Pseudonymizer
    let sheets: SheetNameTable
    let sheetNames: Set<String>
    var builtinCellStyles: Set<String> = []
    let observer: (any AnonymizerObserver)?
    let vocabulary: XMLVocabulary
    let attributeElements: [String]
    private let names: [XMLName]
    private let dataAttributes: [String: [String: AttributeRule]]
    private let typeID: XMLNameID?
    private let targetModeID: XMLNameID?
    private let builtinID: XMLNameID?

    private var top: Frame?
    /// The rules of the attributes of the element just started.
    private var current: [String: AttributeRule] = [:]
    private var currentUnknown = false
    private var currentLocal: String?
    private var external = false
    /// A value the rules could not write back: the part is refused (fail closed).
    private(set) var failed = false
    /// What this part replaced, by kind.
    private(set) var replaced = ReplacedValues()

    init(
        part: PartName, plan: XMLPartPlan, pseudonymizer: Pseudonymizer, sheets: SheetNameTable,
        sheetNames: Set<String>, observer: (any AnonymizerObserver)?
    ) {
        self.part = part
        self.sheetNames = sheetNames
        family = plan.family
        self.pseudonymizer = pseudonymizer
        self.sheets = sheets
        self.observer = observer
        names = Rules.vocabulary(plan.family)
        vocabulary = XMLVocabulary(names)
        attributeElements = plan.attributeElements
        dataAttributes = Rules.attributes(plan.family)
        typeID = vocabulary.id(of: Rules.typeAttribute)
        targetModeID = vocabulary.id(of: Rules.targetModeAttribute)
        builtinID = vocabulary.id(of: Rules.builtinIdAttribute)
    }

    // MARK: XMLRewriteDelegate

    mutating func start(_ element: borrowing XMLStartElement) -> Bool {
        // `XMLRewrite` ends only elements with an end tag: frames of empty elements (`<c r="A1"/>`,
        // `<f t="shared" si="0"/>`) stay until a start at their depth or above drops them. Without this the stack
        // grew by every empty element (23 million frames, 2.2 GB on a sheet of 704 MB — 21.12.2026) and an
        // element took an empty sibling for its parent (`<v>` after `<f/>` lost the type of its cell)
        while let frame = top, frame.depth >= element.depth { top = frame.parent }
        let local = element.name.flatMap { id in
            names.indices.contains(Int(id.rawValue)) ? names[Int(id.rawValue)].localName : nil
        }
        let known = Rules.isKnown(element.namespace, in: family)
        var cellType: String?
        if local == "c" || local == "cell", let typeID { cellType = element.attribute(typeID) }
        let text: TextRule =
            known
            ? Rules.text(family, namespace: element.namespace, local: local, parent: top)
            : (family == .customXML ? .everything : .unknown)
        top = Frame(
            parent: top, depth: element.depth, local: local, namespace: element.namespace, known: known, text: text,
            cellType: cellType)

        currentLocal = local
        currentUnknown = !known
        if known {
            current = local.flatMap { dataAttributes[$0] } ?? dataAttributes["*"] ?? [:]
            // a built-in cell style keeps its name (`Normal`, `Обычный`: Excel finds it by `builtinId`)
            if local == "cellStyle", let builtinID, element.attribute(builtinID) != nil { current = [:] }
            if family == .relationships {
                external = targetModeID.flatMap { element.attribute($0) } == "External"
                if !external { current = [:] }
            }
            return !current.isEmpty
        }
        current = [:]
        return true
    }

    /// The end tag of the innermost element with one; frames of empty elements inside it may still be on top (no
    /// `end()` for them), and the next start drops them by depth. Text between this end and the next start (mixed
    /// content, VML `<div>a<br/>b</div>`) may so get the rule of an empty sibling: the same family, by the rules
    /// of VML and DrawingML the same rule.
    mutating func end() {
        top = top?.parent
    }

    /// Open frames, for the tests.
    var stackDepth: Int {
        var count = 0
        var frame = top
        while let current = frame {
            count += 1
            frame = current.parent
        }
        return count
    }

    mutating func rewriteAttribute(of element: XMLLexedName, _ attribute: XMLLexedName, raw: UnsafeBufferPointer<UInt8>)
        -> [UInt8]?
    {
        let prefix = String(decoding: attribute.prefix, as: UTF8.self)
        let local = String(decoding: attribute.local, as: UTF8.self)
        // namespace declarations and the attributes of XML itself are never data
        if prefix == "xmlns" || (prefix.isEmpty && local == "xmlns") || prefix == "xml" { return nil }
        var rule: AttributeRule?
        if currentUnknown {
            if ["mc", "xsi", "r"].contains(prefix) { return nil }
            rule = family == .customXML ? .everything : .unknown
        } else {
            // known elements: unprefixed attributes only (VML: `o:title` too)
            rule = (prefix.isEmpty || family == .vml) ? current[local] : nil
        }
        let bytes = Array(raw)
        // base64 data under a name the rules do not list (`EncodedData.looksEncoded`) is data, not structure
        if rule == nil, raw.count >= EncodedData.minimumCharacters, EncodedData.looksEncoded(bytes) { rule = .encoded }
        guard let rule, !bytes.isEmpty else { return nil }
        let result = attributeValue(bytes, rule: rule, element: currentLocal)
        // a placeholder of base64 is made from the key: its letters are no words of the book (the audit skips it)
        if rule != .encoded { record(bytes, result) }
        if result != nil { replaced.add(ReplacedValues.kind(rule, element: currentLocal)) }
        return result
    }

    mutating func rewriteText(_ kind: XMLNodeKind, raw: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        let bytes = Array(raw)
        let rule = top?.text ?? .text
        let result: [UInt8]?
        switch kind {
        case .comment:
            // comments are text for nobody but people: always replaced
            result = changed(bytes, pseudonymizer.text(bytes))
        case .cdata:
            // no references inside CDATA: the bytes are the text
            result = changed(bytes, cdata(bytes, rule: rule))
        case .text:
            result = textValue(bytes, rule: rule)
        }
        record(bytes, result)
        if result == nil {
            observer?.kept(bytes)
        } else {
            replaced.add(kind == .comment ? .text : ReplacedValues.kind(rule))
        }
        return result
    }

    // MARK: values

    private func record(_ bytes: [UInt8], _ result: [UInt8]?) {
        if let result { observer?.replaced(bytes, with: result) }
    }

    /// nil when the replacement is the value itself.
    private func changed(_ old: [UInt8], _ new: [UInt8]?) -> [UInt8]? {
        guard let new, new != old else { return nil }
        return new
    }

    private mutating func fail() -> [UInt8]? {
        failed = true
        return nil
    }

    private mutating func textValue(_ bytes: [UInt8], rule: TextRule) -> [UInt8]? {
        switch rule {
        case .keep:
            return nil
        case .text:
            return Pseudonymizer.isGUID(bytes) ? nil : changed(bytes, pseudonymizer.text(bytes))
        case .cellText:
            return changed(bytes, cellText(bytes))
        case .cell(let type):
            switch type {
            case nil, "n": return changed(bytes, pseudonymizer.number(bytes))
            case "d": return changed(bytes, pseudonymizer.isoDate(bytes) ?? pseudonymizer.text(bytes))
            case "s", "b", "e": return nil
            default: return changed(bytes, cellText(bytes))
            }
        case .number:
            return changed(bytes, pseudonymizer.number(bytes))
        case .formula:
            return formula(bytes)
        case .header:
            let pseudonymizer = pseudonymizer
            return rewritten(bytes) { HeaderCodes.rewrite($0) { pseudonymizer.text($0) } }
        case .location:
            return changed(bytes, pseudonymizer.location(bytes))
        case .titleOfPart:
            return titleOfPart(bytes)
        case .author:
            let text = String(decoding: bytes, as: UTF8.self)
            if text.hasPrefix("tc="), Pseudonymizer.isGUID(Array(text.utf8.dropFirst(3))) { return nil }
            return changed(bytes, pseudonymizer.text(bytes))
        case .customValue(let type):
            return customValue(bytes, type: type)
        case .vmlSetting:
            return formula(bytes, numbers: false)
        case .formatCode:
            return formatCode(bytes)
        case .unknown:
            return unknown(bytes, qualifiedNames: false)
        case .everything:
            return everything(bytes)
        }
    }

    private func cdata(_ bytes: [UInt8], rule: TextRule) -> [UInt8] {
        switch rule {
        case .keep, .vmlSetting, .formatCode: return bytes
        case .everything: return pseudonymizer.text(bytes)
        case .unknown where StructuralForm.matches(bytes, qualifiedNames: false): return bytes
        default:
            // `<` and `&` are literal inside CDATA; read without references
            return Array(pseudonymizer.text(String(decoding: bytes, as: UTF8.self)).utf8)
        }
    }

    private mutating func attributeValue(_ bytes: [UInt8], rule: AttributeRule, element: String?) -> [UInt8]? {
        switch rule {
        case .text:
            return Pseudonymizer.isGUID(bytes) ? nil : changed(bytes, pseudonymizer.text(bytes))
        case .formula:
            return formula(bytes)
        case .fieldFormula:
            return formula(bytes, fieldNames: true)
        case .location:
            return changed(bytes, pseudonymizer.location(bytes))
        case .sheetName:
            // T3: no replacement of the same length → the part is refused
            guard let new = sheets.replacement(forXML: bytes) else { return fail() }
            return changed(bytes, new)
        case .number:
            return changed(bytes, pseudonymizer.number(bytes))
        case .date:
            return changed(bytes, pseudonymizer.isoDate(bytes) ?? pseudonymizer.text(bytes))
        case .bound(let upper):
            return changed(bytes, Pseudonymizer.bound(bytes, upper: upper) ?? pseudonymizer.number(bytes))
        case .dateBound(let upper):
            let bound = Pseudonymizer.dateBound(bytes, upper: upper)
            return changed(bytes, bound ?? pseudonymizer.isoDate(bytes) ?? pseudonymizer.text(bytes))
        case .cacheValue:
            switch element {
            case "n": return changed(bytes, pseudonymizer.number(bytes))
            case "d": return changed(bytes, pseudonymizer.isoDate(bytes) ?? pseudonymizer.text(bytes))
            default: return changed(bytes, cellText(bytes))
            }
        case .unknown:
            if StructuralForm.isRelationshipID(bytes) { return nil }
            return unknown(bytes, qualifiedNames: true)
        case .everything:
            return everything(bytes)
        case .encoded:
            return changed(
                bytes, EncodedData.placeholder(bytes, pseudonymizer: pseudonymizer) ?? pseudonymizer.text(bytes))
        case .formatCode:
            return formatCode(bytes)
        case .cellStyleName:
            if let units = RawXMLText.units(bytes), builtinCellStyles.contains(RawXMLText.decoded(units)) {
                return nil
            }
            if BuiltinStyle.isBuiltin(bytes) { return nil }
            return Pseudonymizer.isGUID(bytes) ? nil : changed(bytes, pseudonymizer.text(bytes))
        case .hex:
            return changed(bytes, pseudonymizer.guid(bytes))
        case .propertyName:
            return changed(bytes, PropertyName.rewrite(bytes, pseudonymizer))
        case .styleName:
            if BuiltinStyle.isBuiltin(bytes) { return nil }
            return Pseudonymizer.isGUID(bytes) ? nil : changed(bytes, pseudonymizer.text(bytes))
        }
    }

    /// The value of a cell or of a cache item: a GUID by a GUID (В-4), anything else as text.
    private func cellText(_ bytes: [UInt8]) -> [UInt8] {
        Pseudonymizer.isGUID(bytes) ? pseudonymizer.guid(bytes) : pseudonymizer.text(bytes)
    }

    /// A number format: its literal text is replaced, its codes stay (`FormatCode`).
    private mutating func formatCode(_ bytes: [UInt8]) -> [UInt8]? {
        let pseudonymizer = pseudonymizer
        return rewritten(bytes) { FormatCode.rewrite($0) { pseudonymizer.text($0) } }
    }

    /// The policy of unknown XML: structure stays, a formula keeps its references, a location keeps its form.
    private mutating func unknown(_ bytes: [UInt8], qualifiedNames: Bool) -> [UInt8]? {
        if StructuralForm.matches(bytes, qualifiedNames: qualifiedNames) { return nil }
        // `INV2024` in a text node is a word that happens to be a cell (review 0.2, М-4)
        let isBareCell = !qualifiedNames && StructuralForm.isReferenceList(String(decoding: bytes, as: UTF8.self))
        if !isBareCell, looksLikeFormula(bytes) { return formula(bytes) }
        if StructuralForm.looksLikeLocation(bytes) { return changed(bytes, pseudonymizer.location(bytes)) }
        return changed(bytes, pseudonymizer.text(bytes))
    }

    /// `customXml`: GUIDs keep their form, dates stay dates, numbers stay numbers, the rest is text.
    private func everything(_ bytes: [UInt8]) -> [UInt8]? {
        if Pseudonymizer.isGUID(bytes) { return changed(bytes, pseudonymizer.guid(bytes)) }
        if let date = pseudonymizer.isoDate(bytes) { return changed(bytes, date) }
        if StructuralForm.isNumberList(bytes) { return changed(bytes, pseudonymizer.number(bytes)) }
        return changed(bytes, pseudonymizer.text(bytes))
    }

    private func customValue(_ bytes: [UInt8], type: String) -> [UInt8]? {
        switch type {
        case "bool", "error": return nil
        case "i1", "i2", "i4", "i8", "int", "ui1", "ui2", "ui4", "ui8", "uint", "r4", "r8", "decimal", "cy":
            return changed(bytes, pseudonymizer.number(bytes))
        case "filetime", "date":
            return changed(bytes, pseudonymizer.isoDate(bytes) ?? pseudonymizer.text(bytes))
        default:
            if Pseudonymizer.isGUID(bytes) { return changed(bytes, pseudonymizer.guid(bytes)) }
            return changed(bytes, pseudonymizer.text(bytes))
        }
    }

    /// A sheet name in the table, else a named range whose sheet is replaced (АН-1 = Б: the name stays).
    private mutating func titleOfPart(_ bytes: [UInt8]) -> [UInt8]? {
        guard let units = RawXMLText.units(bytes) else { return fail() }
        let name = RawXMLText.decoded(units)
        if sheetNames.contains(name.lowercased()) {
            guard let new = sheets.replacement(forXML: bytes) else { return fail() }
            return changed(bytes, new)
        }
        return formula(bytes)
    }

    /// A formula: strings, numbers, sheet names, columns and paths are replaced; references, functions and names
    /// stay. A formula the lexer cannot write back with the same bytes is replaced as text (no value survives).
    private mutating func formula(_ bytes: [UInt8], numbers: Bool = true, fieldNames: Bool = false) -> [UInt8]? {
        let pseudonymizer = pseudonymizer
        let sheets = sheets
        let replacements = FormulaReplacements(
            string: { pseudonymizer.text($0) }, number: numbers ? { pseudonymizer.number($0) } : nil,
            sheetName: { sheets.replacement(for: $0) }, column: { pseudonymizer.text($0) },
            externalPath: { pseudonymizer.location($0) })
        let transform: (String) throws -> String = { formula in
            let rewritten = try FormulaLexer.rewrite(formula, replacements)
            return fieldNames ? Self.replacingNames(rewritten, pseudonymizer) : rewritten
        }
        if let new = RawXMLText.rewrite(bytes, transform) {
            // functions and names of the formula stay
            observer?.kept(new)
            return changed(bytes, new)
        }
        return changed(bytes, textKeepingErrors(bytes))
    }

    /// The error values of the formula language (ECMA-376 Part 1, 18.17.2.4 and `#GETTING_DATA`).
    private static let errorValues = [
        "#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A", "#GETTING_DATA",
    ].map { Array($0.utf8) }

    /// A formula that cannot be written back token by token is replaced as text, but its error values stay: they
    /// are not data, and `analyze` counts names that hold `#REF!` (T10: a private book lost three).
    private func textKeepingErrors(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var start = 0
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "#"),
                let error = Self.errorValues.first(where: { bytes[index...].starts(with: $0) })
            {
                result += pseudonymizer.text(Array(bytes[start..<index]))
                result += error
                observer?.kept(error)
                index += error.count
                start = index
            } else {
                index += 1
            }
        }
        result += pseudonymizer.text(Array(bytes[start...]))
        return result
    }

    /// The names of a formula (in a pivot cache: the fields) replaced as text; the rest as it is.
    private static func replacingNames(_ formula: String, _ pseudonymizer: Pseudonymizer) -> String {
        var bytes = Array(formula.utf8)
        for token in FormulaLexer.tokens(of: formula) where token.kind == .definedName {
            let name = String(decoding: bytes[token.range], as: UTF8.self)
            let new = Array(pseudonymizer.text(name).utf8)
            guard new.count == token.range.count else { continue }
            bytes.replaceSubrange(token.range, with: new)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A transform of the decoded text, written back over the raw bytes.
    private mutating func rewritten(_ bytes: [UInt8], _ transform: (String) -> String) -> [UInt8]? {
        guard let new = RawXMLText.rewrite(bytes, transform) else { return fail() }
        return changed(bytes, new)
    }

    /// Text of unknown XML that is a formula with references to cells or error values: `Sheet1!$A$1`, `SUM(A1:B2)`,
    /// `Sheet1!#REF!`. Words alone are
    /// not (a formula keeps defined names, so `Secret` would stay).
    private func looksLikeFormula(_ bytes: [UInt8]) -> Bool {
        guard let units = RawXMLText.units(bytes) else { return false }
        let text = RawXMLText.decoded(units)
        let tokens = FormulaLexer.tokens(of: text)
        // `Model!#REF!`: a reference whose cells were deleted (p102 of L3 0.2) is a formula too
        guard
            tokens.contains(where: {
                switch $0.kind {
                case .reference, .error: true
                default: false
                }
            })
        else { return false }
        return tokens.allSatisfy { token in
            switch token.kind {
            case .reference, .sheetName, .op, .syntax, .whitespace, .externalIndex, .number, .string, .error,
                .boolean, .function:
                true
            default: false
            }
        }
    }
}

extension StructuralForm {
    /// `rId7`: a relationship id, by its usual spelling.
    static func isRelationshipID(_ bytes: [UInt8]) -> Bool {
        guard bytes.count > 3, bytes.starts(with: Array("rId".utf8)) else { return false }
        return bytes.dropFirst(3).allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }
}
