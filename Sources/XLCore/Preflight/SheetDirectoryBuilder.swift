/// The sheet list of a workbook, read once for all modules (architect review, B-1).
enum SheetDirectoryBuilder {
    /// One `<sheet>` element or `BrtBundleSh` record, before it is matched with a relationship.
    fileprivate struct Listed {
        let name: Observed<SensitiveText>
        let sheetId: Observed<UInt32>
        let relationshipId: String?
        let state: Observed<SheetState>
    }

    /// Throws only `io`: any other failure of the sheet list leaves the sheets listed by their parts.
    static func directory(
        _ package: ZipPackage, format: FormatInfo, graph: PackageGraph, limits: ReadLimits
    ) throws(PartReadError) -> SheetDirectory {
        guard let mainPart = format.mainPart else {
            return SheetDirectory(source: .partNamesOnly, orderKnown: false, entries: [])
        }
        let binary = format.kind == .xlsb
        do throws(PartReadError) {
            let stream = try package.prefix(mainPart, upTo: limits.defaultPrefixBytes)
            let listed = binary ? try bundleSheets(stream, limits: limits) : try sheetElements(stream, limits: limits)
            return SheetDirectory(
                source: binary ? .bundleSh : .workbookXML, orderKnown: true,
                entries: entries(listed, graph: graph, mainPart: mainPart))
        } catch {
            if case .io = error { throw error }
            return SheetDirectory(
                source: .partNamesOnly, orderKnown: false,
                entries: fallback(graph, mainPart: mainPart, reason: error.unavailableReason))
        }
    }

    /// Each sheet relationship belongs to one entry: a second use, or a relationship of another type, gives
    /// no part (as the A-02 reference).
    private static func entries(_ listed: [Listed], graph: PackageGraph, mainPart: PartName) -> [SheetEntry] {
        var byID: [[UInt8]: [Relationship]] = [:]
        for relationship in graph.relationships(from: mainPart) {
            byID[Array(relationship.id.utf8), default: []].append(relationship)
        }
        var used: Set<[UInt8]> = []
        return listed.enumerated().map { index, sheet in
            var part: PartName?
            var kind: SheetKind?
            if let id = sheet.relationshipId.map({ Array($0.utf8) }), let found = byID[id], found.count == 1,
                let relationship = found.first, let sheetKind = sheetKind(relationship.kind),
                used.insert(id).inserted, case .part(let target) = relationship.target
            {
                part = target
                kind = sheetKind
            }
            return SheetEntry(
                index: index, name: sheet.name, sheetId: sheet.sheetId, relationshipId: sheet.relationshipId,
                part: part, kind: kind, state: sheet.state)
        }
    }

    private static func fallback(
        _ graph: PackageGraph, mainPart: PartName, reason: UnavailableReason
    ) -> [SheetEntry] {
        let sheets: [(part: PartName?, order: PartName, relationship: Relationship, kind: SheetKind)] =
            graph.relationships(from: mainPart).compactMap { relationship in
                guard let kind = sheetKind(relationship.kind) else { return nil }
                switch relationship.target {
                case .part(let name): return (name, name, relationship, kind)
                case .missingPart(let name): return (nil, name, relationship, kind)
                case .external, .fragment: return nil
                }
            }
        return sheets.sorted { ($0.order, $0.relationship.id) < ($1.order, $1.relationship.id) }.map {
            SheetEntry(
                index: nil, name: .unavailable(reason), sheetId: .unavailable(reason),
                relationshipId: $0.relationship.id, part: $0.part, kind: $0.kind, state: .unavailable(reason))
        }
    }

    private static func sheetKind(_ kind: RelationshipKind) -> SheetKind? {
        switch kind {
        case .worksheet: .worksheet
        case .chartsheet: .chartsheet
        case .dialogsheet: .dialogsheet
        case .xlMacrosheet: .macrosheet
        case .xlIntlMacrosheet: .intlMacrosheet
        default: nil
        }
    }

    fileprivate static func name(_ value: String) -> Observed<SensitiveText> {
        .value(SensitiveText(value: value, sensitivity: .userName))
    }

    // MARK: .xlsx

    /// `<sheets>` sits near the start of the part: parsing stops at `</sheets>`.
    private static func sheetElements(_ stream: PartStream, limits: ReadLimits) throws(PartReadError) -> [Listed] {
        let handler = SheetsHandler()
        let reader = XMLReader(vocabulary: SheetsHandler.vocabulary, limits: limits, stopsOnCancellation: false)
        _ = try reader.parse(stream, handler: handler)
        // a whole part without <sheets>: not a workbook as we know it
        guard handler.isComplete else { throw PartReadError.xml(line: 0, column: 0, offset: 0) }
        return handler.sheets
    }

    // MARK: .xlsb

    private static let bundleSheet: UInt16 = 156  // BrtBundleSh
    private static let endOfBundleSheets: UInt16 = 144  // BrtEndBundleShs

    private static func bundleSheets(_ stream: PartStream, limits: ReadLimits) throws(PartReadError) -> [Listed] {
        var reader = XLSBRecordReader(stream, maxRecordBytes: Int(clamping: limits.maxMetadataPartBytes))
        var sheets: [Listed] = []
        while let record = try reader.next() {
            if record.type == endOfBundleSheets { return sheets }
            if record.type == bundleSheet { sheets.append(try parseBundleSheet(record.payload)) }
        }
        throw PartReadError.sizeMismatch
    }

    /// [MS-XLSB] §2.4.316: hsState (4), iTabID (4), strRelID, strName. One public-corpus book (AppVersion
    /// 12.0) has 4 more bytes before iTabID, not described in [MS-XLSB]; that layout is accepted only if
    /// the strings end exactly at the end of the record.
    private static func parseBundleSheet(_ data: [UInt8]) throws(PartReadError) -> Listed {
        guard data.count >= 8 else { throw PartReadError.sizeMismatch }
        var at = 8
        var strings = strings(data, at: at)
        if strings?.end != data.count {
            let other = self.strings(data, at: 12)
            if let other, other.end == data.count {
                at = 12
                strings = other
            }
        }
        guard let strings else { throw PartReadError.sizeMismatch }
        let state: Observed<SheetState> =
            switch number(data, at: 0) {
            case 0: .value(.visible)
            case 1: .value(.hidden)
            case 2: .value(.veryHidden)
            default: .unavailable(.malformed)
            }
        return Listed(
            name: strings.name.map(name) ?? .unavailable(.malformed),
            sheetId: number(data, at: at - 4).map { .value($0) } ?? .absent,
            relationshipId: strings.relationshipId, state: state)
    }

    private static func strings(
        _ data: [UInt8], at start: Int
    ) -> (relationshipId: String?, name: String?, end: Int)? {
        guard let first = wideString(data, at: start), let second = wideString(data, at: first.end) else { return nil }
        return (first.value, second.value, second.end)
    }

    /// XLWideString / XLNullableWideString: u32 count of characters, then UTF-16LE.
    private static func wideString(_ data: [UInt8], at position: Int) -> (value: String?, end: Int)? {
        guard let count = number(data, at: position) else { return nil }
        let start = position + 4
        if count == .max { return (nil, start) }  // a null string
        guard Int(count) <= (data.count - start) / 2 else { return nil }
        let units = stride(from: start, to: start + 2 * Int(count), by: 2).map {
            UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8
        }
        return (String(decoding: units, as: UTF16.self), start + 2 * Int(count))
    }

    private static func number(_ data: [UInt8], at position: Int) -> UInt32? {
        guard position >= 0, data.count - position >= 4 else { return nil }
        return (0..<4).reduce(0) { $0 | UInt32(data[position + $1]) << (8 * $1) }
    }
}

private final class SheetsHandler: XMLEventHandler {
    private static let sheetsElement = XMLName(.spreadsheetML, "sheets")
    private static let sheetElement = XMLName(.spreadsheetML, "sheet")
    private static let nameAttribute = XMLName(nil, "name")
    private static let sheetIdAttribute = XMLName(nil, "sheetId")
    private static let stateAttribute = XMLName(nil, "state")
    private static let relationshipAttribute = XMLName(.officeRelationships, "id")
    static let vocabulary = XMLVocabulary([
        sheetsElement, sheetElement, nameAttribute, sheetIdAttribute, stateAttribute, relationshipAttribute,
    ])

    private let sheetsID = vocabulary.id(of: sheetsElement)
    private let sheetID = vocabulary.id(of: sheetElement)
    private let nameID = vocabulary.id(of: nameAttribute)
    private let sheetNumberID = vocabulary.id(of: sheetIdAttribute)
    private let stateID = vocabulary.id(of: stateAttribute)
    private let relationshipID = vocabulary.id(of: relationshipAttribute)

    private var isInside = false
    private(set) var isComplete = false
    private(set) var sheets: [SheetDirectoryBuilder.Listed] = []

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 0 { return .proceed }
        if element.depth == 1 {
            isInside = element.name == sheetsID
            return isInside ? .proceed : .skipChildren
        }
        guard isInside, element.depth == 2, element.name == sheetID, let nameID, let sheetNumberID, let stateID,
            let relationshipID
        else { return .skipChildren }

        let name = element.attribute(nameID).map(SheetDirectoryBuilder.name) ?? .absent
        var sheetId = Observed<UInt32>.absent
        if let text = element.attribute(sheetNumberID) {
            let digits = !text.isEmpty && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
            sheetId = digits ? UInt32(text).map { .value($0) } ?? .unavailable(.malformed) : .unavailable(.malformed)
        }
        let state: Observed<SheetState> =
            if let text = element.attribute(stateID) {
                SheetState(rawValue: text).map { .value($0) } ?? .unavailable(.malformed)
            } else {
                .value(.visible)
            }
        sheets.append(
            SheetDirectoryBuilder.Listed(
                name: name, sheetId: sheetId, relationshipId: element.attribute(relationshipID), state: state))
        return .skipChildren
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard depth == 1, isInside else { return .proceed }
        isInside = false
        isComplete = true
        return .stop
    }
}
