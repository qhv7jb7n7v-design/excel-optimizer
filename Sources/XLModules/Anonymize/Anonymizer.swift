import Crypto
import Synchronization
import XLCore
import XLPackage

/// Options of `xlopt anonymize` that change the plan.
package struct AnonymizeOptions: Sendable, Equatable {
    /// АН-2 = А: opaque content is refused unless this is set; then it is filled with a same-length filler.
    package var scrubOpaque: Bool

    package init(scrubOpaque: Bool = false) {
        self.scrubOpaque = scrubOpaque
    }
}

/// Why no anonymized copy is planned. Names of parts only, never their content. `code` is the JSON name of
/// `expected.json` of F-07 (`signedPackage` and `outputIsSource` come from Execution).
package enum AnonymizeRefusal: Error, Sendable, Equatable {
    /// `.xlsb` (АН-6 = А): save the copy as `.xlsx`.
    case unsupportedFormat
    /// F-01 allows no write of this workbook (`.xlam`, analysis only, a write blocker).
    case notWritable
    /// An XML part not in UTF-8 (design 2.6, 4.2).
    case unsupportedEncoding([PartName])
    /// АН-2 = А without `--scrub-opaque`: VBA, embeddings, Power Query, signatures, unreadable VML…
    case opaqueContent([PartName])
    /// No unique replacement of the same length is left for the sheet names (T3, `SheetNameTable.Exhausted`).
    case sheetNamesExhausted
    /// A part could not be read to plan its rewrite.
    case unreadable([PartName])
    /// Review 0.2, В-7: comments or unknown extra fields in the ZIP headers of these parts (`ArchiveMetadata`).
    case archiveMetadata([PartName])

    package var code: String {
        switch self {
        case .unsupportedFormat: "unsupportedFormat"
        case .notWritable: "notWritable"
        case .unsupportedEncoding: "unsupportedEncoding"
        case .opaqueContent: "opaqueContent"
        case .sheetNamesExhausted: "sheetNamesExhausted"
        case .unreadable: "unreadable"
        case .archiveMetadata: "archiveMetadata"
        }
    }

    package var parts: [PartName] {
        switch self {
        case .unsupportedEncoding(let parts), .opaqueContent(let parts), .unreadable(let parts),
            .archiveMetadata(let parts):
            parts
        default: []
        }
    }
}

/// A plan of anonymization: what Execution rewrites, and how many parts of each kind (for the report).
package struct AnonymizationPlan: Sendable {
    package let rewrite: RewritePlan
    /// What the audit found (A-1…A-3), once Execution has run it: `keptTextLike` and `sampled` go to the report.
    package let audit: AuditOutcome
    /// Parts by kind of rewrite.
    package let parts: [PartName: RewriteKind]
    /// XML parts by family (`PartFamily.rawValue`), for the report and the tests.
    package let families: [PartName: String]
    /// How many texts, numbers, formulas, names and locations were replaced, once Execution has run (T10).
    package let values: ReplacedValuesOutcome
}

/// Builds the plan of `xlopt anonymize` (design 2.6, 4.1, 4.3): every part goes to one group by content type and
/// relationship — untouched (raw copy), XML by the rules, picture, DEVMODE, opaque.
package enum Anonymizer {
    package static func plan(_ source: PreflightResult, key: SymmetricKey, options: AnonymizeOptions = .init())
        async throws(AnonymizeRefusal) -> AnonymizationPlan
    {
        try await plan(source, key: key, options: options, audits: true)
    }

    /// `audits`: false only for tests of the rules alone.
    static func plan(_ source: PreflightResult, key: SymmetricKey, options: AnonymizeOptions, audits: Bool)
        async throws(AnonymizeRefusal) -> AnonymizationPlan
    {
        if source.format.kind == .xlsb { throw .unsupportedFormat }
        guard let context = source.context, let package = source.package as? ZipPackage,
            source.policy.writeScope == .full, source.policy.writeBlockers.isEmpty
        else { throw .notWritable }

        let pseudonymizer = Pseudonymizer(key: key)
        let names = context.sheets.entries.compactMap { entry -> String? in
            if case .value(let name) = entry.name { name.value } else { nil }
        }
        let sheets: SheetNameTable
        do throws(SheetNameTable.Exhausted) {
            sheets = try SheetNameTable(pseudonymizer, names: names)
        } catch {
            throw .sheetNamesExhausted
        }

        // review 0.2, В-7: metadata of the ZIP headers would go into the copy as it is
        let metadata: [PartName]
        do {
            metadata = try ArchiveMetadata.check(package)
        } catch {
            throw .unreadable([])
        }
        if !metadata.isEmpty { throw .archiveMetadata(metadata) }

        // groups
        var groups: [PartName: PartGroup] = [:]
        let externalRels = Set(
            context.graph.relationships.compactMap { relationship -> PartName? in
                guard case .external = relationship.target else { return nil }
                return relationship.source?.relationshipsPart ?? .rootRelationships
            })
        for part in context.index.parts {
            groups[part] = classify(part, graph: context.graph, externalRels: externalRels)
        }

        // read the XML parts once: names of elements, encoding, roots that are opaque (design 2.6, 4.3)
        var unbounded = context.limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        let limits = unbounded
        let reader = ZipPackage(
            file: package.file, index: package.index, limits: limits,
            budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
        let xmlParts = groups.compactMap { part, group -> (PartName, PartFamily)? in
            if case .xml(let family) = group { (part, family) } else { nil }
        }.sorted { $0.0 < $1.0 }
        let scans: [(PartName, PartFamily, TagScan.Result)]
        do {
            scans = try await forEachPart(xmlParts, width: 4) { part, family in
                (part, family, TagScan.scan(part, in: reader, family: family, limits: limits))
            }
        } catch {
            throw .unreadable([])
        }

        var foreign: [PartName] = []
        var unreadable: [PartName] = []
        var opaque: [PartName] = []
        var plans: [PartName: XMLPartPlan] = [:]
        for (part, family, scan) in scans {
            switch scan {
            case .foreignEncoding: foreign.append(part)
            case .unreadable: unreadable.append(part)
            case .opaque:
                groups[part] = .opaque
            case .names(let names) where family == .spreadsheet && !names.all.isDisjoint(with: olapElements):
                // review 0.2, В-3: OLAP caches, their slicers and pivot tables name members of a cube (captions,
                // unique names, MDX) that must change together: opaque, as the data model is
                groups[part] = .opaque
            case .names(let names):
                plans[part] = XMLPartPlan(family: family, attributeElements: attributeElements(family, names))
            }
        }
        if !foreign.isEmpty { throw .unsupportedEncoding(foreign.sorted()) }
        if !unreadable.isEmpty { throw .unreadable(unreadable.sorted()) }
        for (part, group) in groups where group == .opaque { opaque.append(part) }
        if !opaque.isEmpty, !options.scrubOpaque { throw .opaqueContent(opaque.sorted()) }

        var kinds: [PartName: RewriteKind] = [:]
        for (part, group) in groups {
            switch group {
            case .untouched: continue
            case .xml: if plans[part] != nil { kinds[part] = .xml }
            case .image: kinds[part] = .image
            case .devmode: kinds[part] = .devmode
            case .opaque: kinds[part] = .filler
            }
        }
        // the audit (T7): the dictionary fills while the parts are rewritten, the check runs after L1
        let dictionary = AuditDictionary()
        let outcome = AuditOutcome()
        var renamed: [String: String] = [:]
        for name in names where renamed[name] == nil { renamed[name] = sheets.replacement(for: name) }
        let audit = AnonymizationAudit(
            dictionary: dictionary, sheetNames: renamed, parts: context.index.parts, rewritten: kinds, limits: limits)
        let imageKinds = kinds.filter { $0.value == .image }
        let auditor: @Sendable (any ReadOnlyPackage) async throws -> [RewriteAuditFailure] = { result in
            let found = try audit.run(source: reader, result: result)
            outcome.store(found)
            // L1-R3 (design 2.6, 6): a placeholder keeps the format, the pixel size and the length of the picture
            var failures = found.failures
            for (part, kind) in imageKinds.sorted(by: { $0.key < $1.key }) where kind == .image {
                let before = try RewriteIO.readAll(try reader.stream(part), limit: RewriteIO.maxImageBytes)
                let after = try RewriteIO.readAll(try result.stream(part), limit: RewriteIO.maxImageBytes)
                if !ImagePlaceholder.verify(original: before, result: after) {
                    failures.append(RewriteAuditFailure(code: "imageChanged", part: part, count: 1))
                }
            }
            return failures
        }
        let values = ReplacedValuesOutcome()
        var builtinCellStyles: Set<String> = []
        for (part, plan) in plans.sorted(by: { $0.key < $1.key }) where plan.family == .styles {
            builtinCellStyles.formUnion(BuiltinCellStyles.read(part, in: reader, limits: limits))
        }
        var xml = XMLPartRewriter(
            pseudonymizer: pseudonymizer, sheets: sheets, sheetNames: Set(names.map { $0.lowercased() }),
            limits: context.limits, observer: audits ? dictionary : nil, counts: values)
        xml.builtinCellStyles = builtinCellStyles
        let rewriter = AnonymizingRewriter(
            xml: xml,
            plans: plans, pseudonymizer: pseudonymizer, auditor: audits ? auditor : nil)
        return AnonymizationPlan(
            rewrite: RewritePlan(parts: kinds, rewriter: rewriter), audit: outcome, parts: kinds,
            families: plans.mapValues(\.family.rawValue), values: values)
    }

    // MARK: groups

    enum PartGroup: Equatable {
        case untouched
        case xml(PartFamily)
        case image
        case devmode
        case opaque
    }

    /// The group of a part by its content type and the relationships that reach it (F-07, 2.4: untouched parts).
    static func classify(_ part: PartName, graph: PackageGraph, externalRels: Set<PartName>) -> PartGroup {
        if part.asciiLowercased == PartName.contentTypes.asciiLowercased { return .untouched }
        let type = (graph.contentTypes.contentType(of: part) ?? "").lowercased()
        if part.asciiLowercased.hasSuffix(".rels") || type.hasSuffix("relationships+xml") {
            return externalRels.contains(part) ? .xml(.relationships) : .untouched
        }
        if type.contains("spreadsheetml.printersettings") { return .devmode }
        if type.hasPrefix("image/") {
            return rasterTypes.contains(type) ? .image : .opaque
        }
        // VML has a content type without "+xml" (ECMA-376 Part 1, §15.2.20†)
        if type.contains("vmldrawing") { return .xml(.vml) }
        let isXML = type.hasSuffix("+xml") || type.hasSuffix("/xml")
        guard isXML else { return .opaque }
        // names of styles and themes, literals of number formats (owner, 22.12.2026: F-07, 2.4 revised)
        if type.contains("spreadsheetml.styles+xml") { return .xml(.styles) }
        if type.contains("theme+xml") || type.contains("themeoverride+xml") { return .xml(.theme) }
        for keep in untouchedTypes where type.contains(keep) { return .untouched }
        if type.contains("xmlsignature") { return .opaque }
        // review 0.2, В-1 (the cheap way): charts of Office 2016 (`cx:`) and rich values (pictures in cells, linked
        // data types; p056 of L3 0.2) have enumerations the rules do not know, so they are opaque. Content types
        // `application/vnd.ms-office.chartex+xml`, `application/vnd.ms-excel.rd*+xml`,
        // `application/vnd.ms-excel.richvaluerel+xml` ([MS-XLSX] 2.1.?; not checked)
        if type.contains("ms-office.chartex") || type.contains("ms-excel.rd") || type.contains("ms-excel.richvalue") {
            return .opaque
        }
        // custom XML, and XML whose type says nothing of its schema: everything is data
        if graph.incoming(to: part).contains(where: { $0.kind.rawValue == "customXml" }) || type == "application/xml"
            || type == "text/xml"
        {
            return .xml(.customXML)
        }
        if type.contains("core-properties") { return .xml(.coreProperties) }
        if type.contains("extended-properties") { return .xml(.appProperties) }
        if type.contains("custom-properties") { return .xml(.customProperties) }
        // SmartArt: data, layout, style, colours and the drawing of a diagram
        if type.contains("drawingml.diagram") { return .xml(.diagram) }
        if type.contains("drawingml.") || type.contains("drawing+xml") {
            return .xml(.drawing)
        }
        if type.contains("spreadsheetml.") || type.contains("ms-excel.") { return .xml(.spreadsheet) }
        return .xml(.unknown)
    }

    /// Elements of OLAP pivot caches (`cacheHierarchy`), pivot tables (`pivotHierarchy`) and slicer caches
    /// (`x14:olap`) (ECMA-376 Part 1, §18.10.1.5†, §18.10.1.75†; [MS-XLSX] 2.6.?, not checked).
    static let olapElements: Set<String> = ["cacheHierarchy", "pivotHierarchy", "olap"]

    /// Pictures with a placeholder (АН-5 = А); other pictures are opaque.
    static let rasterTypes: Set<String> = [
        "image/png", "image/jpeg", "image/jpg", "image/pjpeg", "image/gif", "image/bmp", "image/x-bmp", "image/tiff",
    ]

    /// No data in them (F-07, 2.4): the calculation chain, metadata, properties of custom XML, styles of charts.
    static let untouchedTypes = [
        "spreadsheetml.calcchain+xml",
        "spreadsheetml.sheetmetadata+xml", "spreadsheetml.volatiledependencies+xml", "customxmlproperties+xml",
        "ms-office.chartstyle+xml", "ms-office.chartcolorstyle+xml", "digital-signature-origin",
    ]

    /// The lexer keeps the attributes of: the elements of the rules, every element of a namespace the rules do not
    /// know (extensions, `extLst`), every element that is not one of the frequent ones. Unknown parts and VML: every
    /// element. An element of an unknown namespace whose attributes were not kept is `desync`: refused, not leaked.
    static func attributeElements(_ family: PartFamily, _ names: TagScan.Names) -> [String] {
        var result = Set(Rules.attributes(family).keys.filter { $0 != "*" })
        switch family {
        case .vml, .customXML, .unknown:
            result.formUnion(names.all)
        default:
            result.formUnion(names.foreign)
            result.formUnion(names.all.subtracting(Rules.frequent))
        }
        return result.sorted()
    }
}

// MARK: - The rewriter

/// The result of the audit of the last run of a plan: Execution runs it, the report reads it.
package final class AuditOutcome: Sendable {
    private let value = Mutex<AnonymizationAuditResult?>(nil)

    package init() {}

    package var result: AnonymizationAuditResult? { value.withLock { $0 } }

    func store(_ result: AnonymizationAuditResult) {
        value.withLock { $0 = result }
    }
}

/// Holds the key (inside the pseudonymizer): never Codable, never logged.
struct AnonymizingRewriter: PartRewriter {
    let xml: XMLPartRewriter
    let plans: [PartName: XMLPartPlan]
    let pseudonymizer: Pseudonymizer
    let auditor: (@Sendable (any ReadOnlyPackage) async throws -> [RewriteAuditFailure])?

    func rewrite(_ part: PartName, kind: RewriteKind, from source: some ByteSource, to sink: some ByteSink)
        throws(RewriteError)
    {
        switch kind {
        case .xml:
            guard let plan = plans[part] else { throw .unparseable }
            try xml.rewrite(part, plan: plan, from: source, to: sink)
        case .image:
            try ImagePlaceholder.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        case .devmode:
            try Devmode.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        case .filler:
            try Opaque.rewrite(part, from: source, to: sink, pseudonymizer: pseudonymizer)
        }
    }

    func audit(result: any ReadOnlyPackage) async throws -> [RewriteAuditFailure] {
        try await auditor?(result) ?? []
    }
}

// MARK: - The scan of element names

/// One fast pass over an XML part before the plan: the names of its elements (the lexer of `XMLRewrite` keeps the
/// attributes of named elements only), whether it is UTF-8, and whether it is opaque (`DataMashup` of Power Query,
/// VML that is not well-formed XML).
enum TagScan {
    struct Names: Sendable, Equatable {
        /// Local names of all elements.
        var all: Set<String> = []
        /// Local names in a namespace the rules do not know, or whose prefix has no declaration in the part.
        var foreign: Set<String> = []
    }

    enum Result: Sendable {
        case names(Names)
        case foreignEncoding
        case opaque
        case unreadable
    }

    /// More different names than this is no document of the formats: the part is refused.
    static let maxNames = 4_096

    static func scan(_ part: PartName, in package: any ReadOnlyPackage, family: PartFamily, limits: ReadLimits)
        -> Result
    {
        guard let raw = try? package.stream(part) else { return .unreadable }
        // UTF-16 is read as UTF-8 (decision of 20.12.2026: UTF-16 custom XML is rewritten)
        let stream = XMLUTF8View(raw)
        var scanner = Scanner()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            var count = 0
            var failed = false
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    count = try stream.read(into: bytes)
                } catch {
                    failed = true
                }
            }
            if failed {
                // not UTF-16 after all: custom XML stays opaque, as it was before UTF-16 was read
                if family == .customXML, case .utf16 = stream.encoding { return .opaque }
                return .unreadable
            }
            if count == 0 { break }
            scanner.feed(buffer[0..<count])
            if scanner.distinctTags > maxNames { return .unreadable }
        }
        let names = scanner.finish()
        // a DTD (entities, the XML bomb) is refused by the reader of Execution (НФТ-10): refuse it here, by name
        if scanner.declaresDocumentType { return .unreadable }
        switch stream.encoding ?? .utf8 {
        case .utf8:
            if scanner.declaresForeignEncoding { return family == .customXML ? .opaque : .foreignEncoding }
        case .utf16(let bigEndian, let bom):
            // custom XML only (often UTF-16: SharePoint metadata); sheets and the rest stay UTF-8 only
            guard family == .customXML else { return .foreignEncoding }
            let encoding = XMLByteEncoding.utf16(bigEndian: bigEndian, bom: bom)
            if !encoding.accepts(declaration: scanner.declaration) { return .opaque }
        case .unsupported:
            // UTF-32, EBCDIC, UTF-16 without a mark or a declaration: opaque, as any content the rules cannot read
            return family == .customXML ? .opaque : .foreignEncoding
        }
        if family == .customXML, scanner.rootLocal == "DataMashup" { return .opaque }
        if scanner.hasInstructionData { return .opaque }
        if family == .vml, !isWellFormed(part, in: package, limits: limits) { return .opaque }
        return .names(names)
    }

    private final class Silent: XMLEventHandler {
        func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }
    }

    private static func isWellFormed(_ part: PartName, in package: any ReadOnlyPackage, limits: ReadLimits) -> Bool {
        guard let stream = try? package.stream(part) else { return false }
        do {
            _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits).parse(stream, handler: Silent())
            return true
        } catch {
            return false
        }
    }

    /// Tag names from raw bytes: `<name`, `<prefix:name`, and the namespace declarations of the tags; end tags,
    /// comments and processing instructions are skipped. Text inside comments or CDATA may add names that are not
    /// elements: harmless, the lexer keeps more than it needs. A prefix is resolved by the last declaration of it
    /// anywhere in the part (an approximation that errs towards keeping more).
    struct Scanner {
        private(set) var names = Names()
        private(set) var rootLocal: String?
        private(set) var declaresForeignEncoding = false
        /// `<!DOCTYPE` before the root element.
        private(set) var declaresDocumentType = false
        private var tags: Set<[UInt8]> = []
        private var bindings: [[UInt8]: [UInt8]] = [:]

        private enum State {
            case text, afterLess, bang, name, tag, attributeName, beforeValue, value, skip, declaration, instruction
        }
        private var state = State.text
        private var name: [UInt8] = []
        private var attribute: [UInt8] = []
        private var value: [UInt8] = []
        private var quote: UInt8 = 0
        /// The content of the first processing instruction before the root (the XML declaration), up to 256 bytes.
        private(set) var declaration: [UInt8]?
        /// A processing instruction other than the declaration with data after its target (`<?zq secret?>`;
        /// `<?mso-contentType ?>` has none): the rewrite copies instructions as they are (review 0.2, М-1).
        private(set) var hasInstructionData = false
        private var instruction: [UInt8] = []
        private var seenTag = false
        private var bang: [UInt8] = []

        mutating func feed(_ bytes: ArraySlice<UInt8>) {
            for byte in bytes { step(byte) }
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        private mutating func step(_ byte: UInt8) {
            switch state {
            case .text:
                if byte == UInt8(ascii: "<") { state = .afterLess }
            case .afterLess:
                if byte == UInt8(ascii: "?"), !seenTag, declaration == nil {
                    state = .declaration
                    declaration = []
                } else if byte == UInt8(ascii: "!"), !seenTag {
                    bang = []
                    state = .bang
                } else if byte == UInt8(ascii: "?") {
                    instruction = []
                    state = .instruction
                } else if byte == UInt8(ascii: "/") || byte == UInt8(ascii: "!") {
                    state = .skip
                } else if byte == UInt8(ascii: "<") {
                    state = .afterLess
                } else {
                    name = [byte]
                    state = .name
                }
            case .name:
                if Self.isSpace(byte) {
                    finishName()
                    state = .tag
                } else if byte == UInt8(ascii: ">") || byte == UInt8(ascii: "/") {
                    finishName()
                    state = byte == UInt8(ascii: ">") ? .text : .tag
                } else if name.count < 512 {
                    name.append(byte)
                }
            case .tag:
                if byte == UInt8(ascii: ">") {
                    state = .text
                } else if !Self.isSpace(byte), byte != UInt8(ascii: "/") {
                    attribute = [byte]
                    state = .attributeName
                }
            case .attributeName:
                if byte == UInt8(ascii: "=") {
                    state = .beforeValue
                } else if byte == UInt8(ascii: ">") {
                    state = .text
                } else if !Self.isSpace(byte), attribute.count < 512 {
                    attribute.append(byte)
                }
            case .beforeValue:
                if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                    quote = byte
                    value = []
                    state = .value
                } else if byte == UInt8(ascii: ">") {
                    state = .text
                }
            case .value:
                if byte == quote {
                    finishAttribute()
                    state = .tag
                } else if value.count < 1_024 {
                    value.append(byte)
                }
            case .bang:
                bang.append(byte)
                if byte == UInt8(ascii: ">") {
                    state = .text
                } else if bang.count == 7 {
                    if bang == Array("DOCTYPE".utf8) { declaresDocumentType = true }
                    state = .skip
                }
            case .instruction:
                if byte == UInt8(ascii: ">"), instruction.last == UInt8(ascii: "?") {
                    instruction.removeLast()
                    // the target, then white space, then data
                    if let space = instruction.firstIndex(where: Self.isSpace),
                        instruction[space...].contains(where: { !Self.isSpace($0) })
                    {
                        hasInstructionData = true
                    }
                    state = .text
                } else if instruction.count < 4_096 {
                    instruction.append(byte)
                } else {
                    hasInstructionData = true
                    state = .skip
                }
            case .skip:
                // end tags, comments, CDATA: a `<` inside them is text, `>` ends most of them
                if byte == UInt8(ascii: ">") { state = .text }
            case .declaration:
                if byte == UInt8(ascii: ">") {
                    declaresForeignEncoding = !Self.declaresUTF8(declaration ?? [])
                    state = .text
                } else if declaration?.count ?? 0 < 256 {
                    declaration?.append(byte)
                }
            }
        }

        private mutating func finishName() {
            seenTag = true
            if rootLocal == nil { rootLocal = String(decoding: Self.split(name).local, as: UTF8.self) }
            tags.insert(name)
        }

        private mutating func finishAttribute() {
            let xmlns = Array("xmlns".utf8)
            if attribute == xmlns {
                bindings[[], default: []] = value
            } else if attribute.starts(with: xmlns + [UInt8(ascii: ":")]) {
                bindings[Array(attribute.dropFirst(6))] = value
            }
        }

        private static func split(_ qname: [UInt8]) -> (prefix: [UInt8], local: [UInt8]) {
            guard let colon = qname.firstIndex(of: UInt8(ascii: ":")) else { return ([], qname) }
            return (Array(qname[..<colon]), Array(qname[(colon + 1)...]))
        }

        /// All local names, and those whose namespace the rules do not know (or cannot be told).
        mutating func finish() -> Names {
            var result = Names()
            for tag in tags {
                let (prefix, local) = Self.split(tag)
                let text = String(decoding: local, as: UTF8.self)
                result.all.insert(text)
                let uri = bindings[prefix].map { String(decoding: $0, as: UTF8.self) }
                let known = uri.map { Rules.knownNamespaces.contains(XMLNamespace.resolve($0).0) } ?? false
                if !known { result.foreign.insert(text) }
            }
            names = result
            return result
        }

        /// The `encoding` of an XML declaration is absent or names UTF-8 (XML 1.0 §4.3.3).
        static func declaresUTF8(_ declaration: [UInt8]) -> Bool {
            let text = String(decoding: declaration, as: UTF8.self).lowercased()
            guard let key = text.range(of: "encoding") else { return true }
            let rest = text[key.upperBound...].filter { $0 != " " && $0 != "=" && $0 != "\"" && $0 != "'" }
            return rest.hasPrefix("utf-8") || rest.hasPrefix("utf8")
        }

        var distinctTags: Int { tags.count }
    }
}
