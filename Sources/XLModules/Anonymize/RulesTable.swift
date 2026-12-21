import XLPackage

// The rules of techcard F-07, section 2, for XML parts (design 2.6, 4.3). Text is replaced unless an element is
// listed as structure; attributes stay unless listed as data. Elements of namespaces the rules do not know
// (`extLst` content, `x15ac:absPath`, unknown parts) go by the policy of unknown XML: their text and attributes
// are replaced unless the value has a structural form (`StructuralForm`).

/// What a part is, for the rules: chosen by content type and relationship (`Anonymizer.plan`), never by path.
enum PartFamily: String, Sendable, CaseIterable {
    /// Workbook, sheets, shared strings, comments, threaded comments, persons, tables, pivots, slicers,
    /// connections, query tables, external links: SpreadsheetML and its Microsoft extensions.
    case spreadsheet
    /// Drawings and charts (DrawingML).
    case drawing
    /// Legacy VML of comments and form controls.
    case vml
    case coreProperties
    case appProperties
    case customProperties
    /// A `.rels` part with external targets.
    case relationships
    /// `customXml/item*.xml`: every text and every attribute value.
    case customXML
    /// XML of a type the rules do not know.
    case unknown
}

/// What to do with a text node.
enum TextRule: Sendable, Equatable {
    case keep
    /// Free text; a GUID stays (other parts refer to it).
    case text
    /// `<v>` of a cell: by the cell's `t` (`n`/none → number, `str` → text, `d` → date, `s`/`b`/`e` → keep).
    case cell(type: String?)
    case number
    case formula
    /// Headers and footers: codes stay.
    case header
    case location
    /// `TitlesOfParts/vt:lpstr`: a sheet name, or a named range (`Sheet1!Print_Area`).
    case titleOfPart
    /// `comments/authors/author`: `tc={GUID}` links a threaded comment and stays.
    case author
    /// `vt:*` of a custom property: by its type.
    case customValue(type: String)
    /// VML `x:ClientData` settings: they stay, except references to cells.
    case vmlSetting
    /// The policy of unknown XML.
    case unknown
    /// `customXml`: everything.
    case everything
}

/// What to do with the value of an attribute.
enum AttributeRule: Sendable, Equatable {
    case text
    case formula
    /// A formula of a pivot cache: its names are the names of cache fields, replaced as text like the fields.
    case fieldFormula
    case location
    case sheetName
    case number
    case date
    /// `s/@v`, `n/@v`, `d/@v` of pivot caches: by the element.
    case cacheValue
    /// The policy of unknown XML (the element is in a namespace the rules do not know).
    case unknown
    /// `customXml`: everything but namespace declarations.
    case everything
    /// Base64 data (`o:gfxdata` of VML): a placeholder of the same length (`EncodedData`).
    case encoded
}

enum Rules {
    static let knownNamespaces: Set<XMLNamespace> = [
        .spreadsheetML, .officeRelationships, .drawingML, .spreadsheetDrawing, .chart, .picture,
        .extendedProperties, .customProperties, .docPropsVTypes, .contentTypes, .packageRelationships,
        .coreProperties, .digitalSignature, .markupCompatibility, .vml, .vmlOffice, .svg2016, .drawing2010,
        .spreadsheetML2009, .spreadsheetML2010, .threadedComments,
    ]

    /// Whether elements in `namespace` are known to the rules of `family` (nil: no namespace).
    static func isKnown(_ namespace: XMLNamespace?, in family: PartFamily) -> Bool {
        switch family {
        case .customXML, .unknown: return false
        case .vml: return namespace.map { knownNamespaces.contains($0) } ?? true
        default: return namespace.map { knownNamespaces.contains($0) } ?? false
        }
    }

    // MARK: Data attributes, by element local name (F-07, 2.1–2.4)

    /// Attributes that are data, by the local name of the element and of the attribute (unprefixed attributes;
    /// VML: any prefix). An element of a known namespace that is not listed keeps all its attributes.
    static func attributes(_ family: PartFamily) -> [String: [String: AttributeRule]] {
        switch family {
        case .spreadsheet: spreadsheetAttributes
        case .drawing: drawingAttributes
        case .vml: vmlAttributes
        case .relationships: ["Relationship": ["Target": .location]]
        case .coreProperties, .appProperties, .customProperties, .customXML, .unknown: [:]
        }
    }

    private static let spreadsheetAttributes: [String: [String: AttributeRule]] = [
        // workbook
        "sheet": ["name": .sheetName],
        "definedName": [
            "comment": .text, "description": .text, "help": .text, "statusBar": .text, "customMenu": .text,
            "refersTo": .formula,
        ],
        "fileSharing": ["userName": .text],
        "webPublishObject": ["destinationFile": .location, "title": .text],
        "customWorkbookView": ["name": .text],
        // sheets
        "hyperlink": ["location": .formula, "display": .text, "tooltip": .text],
        "filter": ["val": .text],
        "customFilter": ["val": .text],
        "dataValidation": ["prompt": .text, "promptTitle": .text, "error": .text, "errorTitle": .text],
        "cfRule": ["text": .text],
        "scenario": ["name": .text, "user": .text, "comment": .text],
        "inputCells": ["val": .text],
        "protectedRange": ["name": .text, "securityDescriptor": .text],
        "control": ["name": .text],
        "oleObject": ["link": .location],
        "webPublishItem": ["destinationFile": .location, "title": .text],
        "dataRef": ["sheet": .sheetName],
        "customSheetView": [:],
        // tables
        "tableColumn": ["name": .text, "totalsRowLabel": .text],
        // external links
        "sheetName": ["val": .text],
        // connections, query tables
        "connection": [
            "name": .text, "description": .text, "sourceFile": .location, "odcFile": .location,
            "singleSignOnId": .text,
        ],
        "dbPr": ["connection": .text, "command": .text],
        "olapPr": [:],
        "webPr": ["url": .location, "post": .text, "editPage": .location],
        "textPr": ["sourceFile": .location],
        "parameter": ["name": .text, "prompt": .text, "string": .text],
        "queryTable": ["name": .text],
        "queryTableField": ["name": .text],
        // pivots
        "pivotCacheDefinition": ["refreshedBy": .text],
        "worksheetSource": ["sheet": .sheetName],
        "cacheField": ["name": .text, "caption": .text, "formula": .fieldFormula],
        "sharedItems": ["minValue": .number, "maxValue": .number, "minDate": .date, "maxDate": .date],
        "s": ["v": .cacheValue],
        "n": ["v": .cacheValue],
        "d": ["v": .cacheValue],
        "pivotTableDefinition": [
            "name": .text, "dataCaption": .text, "grandTotalCaption": .text, "errorCaption": .text,
            "missingCaption": .text, "rowHeaderCaption": .text, "colHeaderCaption": .text,
        ],
        "pivotField": ["name": .text],
        "item": ["n": .text],
        "dataField": ["name": .text],
        "pageField": ["name": .text],
        "calculatedItem": ["formula": .fieldFormula],
        "calculatedMember": ["name": .text, "mdx": .text],
        // slicers and timelines (the `name` is a defined name, АН-1 = Б); a pivot table named by the cache
        "slicerCacheDefinition": ["sourceName": .text],
        "timelineCacheDefinition": ["sourceName": .text],
        "slicer": ["caption": .text],
        "timeline": ["caption": .text],
        "pivotTable": ["name": .text],
        "i": ["n": .text],
        // threaded comments
        "person": ["displayName": .text, "userId": .location],
        // shared workbooks: revision headers and users (found by A-3 on the open corpus, 20.12.2026)
        "header": ["userName": .text],
        "userInfo": ["name": .text],
    ]

    private static let drawingAttributes: [String: [String: AttributeRule]] = [
        "cNvPr": ["name": .text, "descr": .text, "title": .text],
        "sp": ["textlink": .formula],
        "hlinkClick": ["tooltip": .text],
        "hlinkHover": ["tooltip": .text],
    ]

    private static let vmlAttributes: [String: [String: AttributeRule]] = [
        "*": [
            "title": .text, "alt": .text, "href": .location,
            // the DrawingML package of a shape, base64 (ECMA-376 Part 4, §19.1.2, `o:gfxdata`; section not checked)
            "gfxdata": .encoded,
            // WordArt text and a signature line's signer (ECMA-376 Part 4, `v:textpath`, `o:signatureline`; not
            // checked)
            "string": .text, "suggestedsigner": .text, "suggestedsigner2": .text, "suggestedsigneremail": .location,
            "signinginstructions": .text,
        ]
    ]

    /// Elements whose `t`/`TargetMode` the rules read through SAX2.
    static let typeAttribute = XMLName(nil, "t")
    static let targetModeAttribute = XMLName(nil, "TargetMode")

    // MARK: Text, by element

    /// The text rule of a known element, given the rules of its parent (the frame below it on the stack).
    static func text(_ family: PartFamily, namespace: XMLNamespace?, local: String?, parent: Frame?) -> TextRule {
        guard let local else { return parent.map { inherited($0.text) } ?? .text }
        switch family {
        case .spreadsheet:
            switch local {
            case "v": return parent?.local == "c" || parent?.local == "cell" ? .cell(type: parent?.cellType) : .text
            case "f", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula",
                "definedName":
                return .formula
            case "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter": return .header
            case "author": return .author
            default: return .text
            }
        case .drawing:
            switch local {
            // anchors
            case "col", "row", "colOff",
                "rowOff" where namespace == .spreadsheetDrawing:
                return .keep
            case "f": return .formula
            case "formatCode": return .keep
            case "v":
                return isNumericCache(parent) ? .number : .text
            default: return .text
            }
        case .appProperties:
            if parent?.text == .keep { return .keep }
            switch local {
            case "HeadingPairs", "Application", "AppVersion", "DocSecurity", "ScaleCrop", "LinksUpToDate",
                "SharedDoc", "HyperlinksChanged", "TotalTime", "Characters", "CharactersWithSpaces", "Lines",
                "Pages", "Paragraphs", "Words", "PresentationFormat", "Slides", "Notes", "HiddenSlides", "MMClips":
                return .keep
            case "HyperlinkBase": return .location
            case "TitlesOfParts": return .titleOfPart
            default: return parent?.text == .titleOfPart ? .titleOfPart : .text
            }
        case .coreProperties:
            return ["lastPrinted", "revision", "version"].contains(local) ? .keep : .text
        case .customProperties:
            return namespace == .docPropsVTypes ? .customValue(type: local) : .text
        case .vml, .relationships:
            return .text
        case .customXML: return .everything
        case .unknown: return .unknown
        }
    }

    /// Text of an element the vocabulary does not name, inside a known one.
    private static func inherited(_ rule: TextRule) -> TextRule {
        switch rule {
        case .keep, .titleOfPart, .everything, .unknown: rule
        default: .text
        }
    }

    /// `numCache`, `numLit` (and `numRef`): their points are numbers.
    private static func isNumericCache(_ parent: Frame?) -> Bool {
        var frame = parent
        while let current = frame {
            if current.local == "numCache" || current.local == "numLit" { return true }
            if current.local == "strCache" || current.local == "strLit" || current.local == "ser" { return false }
            frame = current.parent
        }
        return false
    }

    /// The names the vocabulary of `family` needs: every element of the text rules and of the attribute rules.
    static func vocabulary(_ family: PartFamily) -> [XMLName] {
        var names: [XMLName] = [typeAttribute, targetModeAttribute]
        let elementNamespaces: [XMLNamespace]
        let locals: [String]
        switch family {
        case .spreadsheet:
            elementNamespaces = [.spreadsheetML, .spreadsheetML2009, .spreadsheetML2010, .threadedComments]
            locals = spreadsheetTextElements + Array(spreadsheetAttributes.keys)
        case .drawing:
            elementNamespaces = [.drawingML, .spreadsheetDrawing, .chart]
            locals = drawingTextElements + Array(drawingAttributes.keys)
        case .appProperties:
            elementNamespaces = [.extendedProperties, .docPropsVTypes]
            locals = [
                "HeadingPairs", "Application", "AppVersion", "DocSecurity", "ScaleCrop", "LinksUpToDate", "SharedDoc",
                "HyperlinksChanged", "TotalTime", "Characters", "CharactersWithSpaces", "Lines", "Pages",
                "Paragraphs", "Words", "PresentationFormat", "Slides", "Notes", "HiddenSlides", "MMClips",
                "HyperlinkBase", "TitlesOfParts", "lpstr", "vector", "variant",
            ]
        case .coreProperties:
            elementNamespaces = [.coreProperties]
            locals = ["lastPrinted", "revision", "version"]
        case .customProperties:
            elementNamespaces = [.docPropsVTypes]
            locals = customValueTypes
        case .relationships:
            elementNamespaces = [.packageRelationships]
            locals = ["Relationship"]
        case .vml, .customXML, .unknown:
            elementNamespaces = []
            locals = []
        }
        for namespace in elementNamespaces {
            for local in Set(locals).sorted() { names.append(XMLName(namespace, local)) }
        }
        return names
    }

    private static let spreadsheetTextElements = [
        "c", "cell", "v", "f", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula",
        "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter", "author",
    ]

    private static let drawingTextElements = [
        "f", "formatCode", "v", "numCache", "numLit", "strCache", "strLit", "ser", "col", "row", "colOff", "rowOff",
    ]

    /// `vt:*` of custom properties (ECMA-376 Part 1, §22.4†).
    static let customValueTypes = [
        "bool", "i1", "i2", "i4", "i8", "int", "ui1", "ui2", "ui4", "ui8", "uint", "r4", "r8", "decimal", "filetime",
        "date", "lpstr", "lpwstr", "bstr", "cy", "error", "clsid",
    ]

    /// Elements of high frequency in sheets and caches whose attributes the rules never need: the lexer does not
    /// keep their attributes unless one of them is seen in a namespace prefix of its own.
    static let frequent: Set<String> = [
        "c", "row", "v", "f", "is", "t", "r", "rPr", "col", "x", "b", "e", "m", "mergeCell", "cfvo", "color", "brk",
        "rFont", "sz", "family", "scheme", "u", "vertAlign", "strike", "charset", "outline", "shadow", "condense",
        "extend", "selection", "pane", "pt", "idx",
    ]
}

/// One open element of the part, as the rules see it.
final class Frame {
    let parent: Frame?
    /// Depth of the element (root = 0): an empty element gets no `end()` from `XMLRewrite`, so the next start
    /// drops the frames at its depth and deeper (21.12.2026).
    let depth: Int
    let local: String?
    let namespace: XMLNamespace?
    let known: Bool
    let text: TextRule
    /// `c/@t`, `cell/@t`: the type of the value of a cell.
    let cellType: String?

    init(
        parent: Frame?, depth: Int, local: String?, namespace: XMLNamespace?, known: Bool, text: TextRule,
        cellType: String?
    ) {
        self.parent = parent
        self.depth = depth
        self.cellType = cellType
        self.local = local
        self.namespace = namespace
        self.known = known
        self.text = text
    }
}
