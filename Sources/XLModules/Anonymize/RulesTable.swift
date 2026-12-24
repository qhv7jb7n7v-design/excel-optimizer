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
    /// SmartArt (`dgm:`, `dsp:`; ECMA-376 Part 1, §21.4†): the rules of drawings, and every element is known, so its
    /// attributes (layouts, enumerations, ids) stay; the text of `a:t` is replaced (p037 of L3 0.2).
    case diagram
    /// Legacy VML of comments and form controls.
    case vml
    /// `styles.xml`: names of styles and the literal text of number formats (owner, 22.12.2026: F-07, 2.4).
    case styles
    /// Themes and theme overrides: the names of the theme and of its schemes.
    case theme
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
    /// The text of a cell (`si/t`, `is/t`, `<v>` of a string): a GUID is a value of the book, replaced by a GUID
    /// (review 0.2, В-4; the same GUID gives the same GUID everywhere).
    case cellText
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
    /// The formula of a VML control (`x:FmlaLink`, `x:FmlaRange`, …): references and numbers stay.
    case vmlSetting
    /// A number format (`c:formatCode`): only its literal text is replaced (`FormatCode`).
    case formatCode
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
    /// `sharedItems/@minValue`, `@maxValue` of a pivot cache: a bound of every replaced item (`Pseudonymizer.bound`).
    case bound(upper: Bool)
    /// `sharedItems/@minDate`, `@maxDate`: a bound of every replaced date (`Pseudonymizer.dateBound`).
    case dateBound(upper: Bool)
    /// `s/@v`, `n/@v`, `d/@v` of pivot caches: by the element.
    case cacheValue
    /// The policy of unknown XML (the element is in a namespace the rules do not know).
    case unknown
    /// `customXml`: everything but namespace declarations.
    case everything
    /// Base64 data (`o:gfxdata` of VML): a placeholder of the same length (`EncodedData`).
    case encoded
    /// A number format (`numFmt/@formatCode`): only its literal text is replaced (`FormatCode`).
    case formatCode
    /// The name of a style or a reference to one: a built-in name stays (`BuiltinStyle`), any other is replaced as
    /// text, the same everywhere, so that a table still finds its style.
    case styleName
    /// Hex digits (the legacy hash of a password, `sheetProtection/@password`): other hex digits, the same form.
    case hex
    /// `property/@name` of custom properties: text, a GUID inside the name (`MSIP_Label_<GUID>_Enabled`) by a GUID.
    case propertyName
    /// A reference to a cell style by name (`table/@dataCellStyle`): a built-in cell style of the book keeps its
    /// name (`BuiltinCellStyles`), any other is replaced as `styleName`.
    case cellStyleName
}

enum Rules {
    static let knownNamespaces: Set<XMLNamespace> = [
        .spreadsheetML, .officeRelationships, .drawingML, .spreadsheetDrawing, .chart, .picture,
        .extendedProperties, .customProperties, .docPropsVTypes, .contentTypes, .packageRelationships,
        .coreProperties, .digitalSignature, .markupCompatibility, .vml, .vmlOffice, .svg2016, .drawing2010,
        .spreadsheetML2009, .spreadsheetML2010, .threadedComments, .vmlExcel,
    ]

    /// Whether elements in `namespace` are known to the rules of `family` (nil: no namespace).
    static func isKnown(_ namespace: XMLNamespace?, in family: PartFamily) -> Bool {
        switch family {
        case .customXML, .unknown: return false
        case .vml: return namespace.map { knownNamespaces.contains($0) } ?? true
        case .diagram: return true
        default: return namespace.map { knownNamespaces.contains($0) } ?? false
        }
    }

    // MARK: Data attributes, by element local name (F-07, 2.1–2.4)

    /// Attributes that are data, by the local name of the element and of the attribute (unprefixed attributes;
    /// VML: any prefix). An element of a known namespace that is not listed keeps all its attributes.
    static func attributes(_ family: PartFamily) -> [String: [String: AttributeRule]] {
        switch family {
        case .spreadsheet: spreadsheetAttributes
        case .drawing, .diagram: drawingAttributes
        case .vml: vmlAttributes
        case .styles: stylesAttributes
        case .theme: themeAttributes
        case .relationships: ["Relationship": ["Target": .location]]
        // review 0.2, В-2: names of custom properties are data
        case .customProperties: ["property": ["name": .propertyName]]
        case .coreProperties, .appProperties, .customXML, .unknown: [:]
        }
    }

    private static let spreadsheetAttributes: [String: [String: AttributeRule]] = [
        // workbook
        "sheet": ["name": .sheetName],
        "definedName": [
            "comment": .text, "description": .text, "help": .text, "statusBar": .text, "customMenu": .text,
            "refersTo": .formula,
        ],
        // review 0.2, М-5: hashes and salts of passwords (a weak password is found offline): placeholders of the
        // same form; the protection stays, with a password nobody knows (ECMA-376 Part 1, §18.2.29†, §18.3.1.85†)
        "fileSharing": [
            "userName": .text, "reservationPassword": .hex, "hashValue": .encoded, "saltValue": .encoded,
        ],
        "workbookProtection": [
            "workbookPassword": .hex, "revisionsPassword": .hex, "workbookHashValue": .encoded,
            "workbookSaltValue": .encoded, "revisionsHashValue": .encoded, "revisionsSaltValue": .encoded,
        ],
        "sheetProtection": ["password": .hex, "hashValue": .encoded, "saltValue": .encoded],
        "webPublishObject": ["destinationFile": .location, "title": .text],
        "customWorkbookView": ["name": .text],
        // sheets
        "hyperlink": ["location": .formula, "display": .text, "tooltip": .text],
        "filter": ["val": .text],
        "customFilter": ["val": .text],
        // review 0.2, В-2: data in attributes
        "dynamicFilter": ["val": .number, "maxVal": .number],
        "sortCondition": ["customList": .text],
        "customPr": ["name": .text],
        "ddeLink": ["ddeTopic": .location],
        // form controls (`ctrlProps`, `x14:formControlPr`; [MS-XLSX] 2.6.?, not checked)
        "formControlPr": [
            "fmlaLink": .formula, "fmlaRange": .formula, "fmlaGroup": .formula, "fmlaTxbx": .formula,
            "fmlaPict": .formula,
        ],
        "dataValidation": ["prompt": .text, "promptTitle": .text, "error": .text, "errorTitle": .text],
        "cfRule": ["text": .text],
        "scenario": ["name": .text, "user": .text, "comment": .text],
        "inputCells": ["val": .text],
        "protectedRange": [
            "name": .text, "securityDescriptor": .text, "password": .hex, "hashValue": .encoded, "saltValue": .encoded,
        ],
        "control": ["name": .text],
        "oleObject": ["link": .location],
        "webPublishItem": ["destinationFile": .location, "title": .text],
        "dataRef": ["sheet": .sheetName],
        "customSheetView": [:],
        // tables
        "table": [
            "comment": .text, "headerRowCellStyle": .cellStyleName, "dataCellStyle": .cellStyleName,
            "totalsRowCellStyle": .cellStyleName,
        ],
        "tableColumn": [
            "name": .text, "totalsRowLabel": .text, "uniqueName": .text, "headerRowCellStyle": .cellStyleName,
            "dataCellStyle": .cellStyleName, "totalsRowCellStyle": .cellStyleName,
        ],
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
        // `queryTable/@name` stays: Excel ties it to a hidden defined name of the sheet (spaces as `_`), and defined
        // names stay (АН-1 = Б); a copy with the name replaced does not open (L3 0.2.1, p115)
        "queryTableField": ["name": .text],
        // pivots
        "pivotCacheDefinition": ["refreshedBy": .text],
        "worksheetSource": ["sheet": .sheetName],
        // consolidation caches (review 0.2, В-3): a sheet of the source and the names of page items
        "rangeSet": ["sheet": .sheetName],
        "pageItem": ["name": .text],
        "cacheField": ["name": .text, "caption": .text, "formula": .fieldFormula],
        // the bounds of the items, not values: replaced items must stay inside them (p059, p110 of L3 0.2)
        "sharedItems": [
            "minValue": .bound(upper: false), "maxValue": .bound(upper: true), "minDate": .dateBound(upper: false),
            "maxDate": .dateBound(upper: true),
        ],
        "s": ["v": .cacheValue],
        "n": ["v": .cacheValue],
        "d": ["v": .cacheValue],
        "pivotTableDefinition": [
            "name": .text, "dataCaption": .text, "grandTotalCaption": .text, "errorCaption": .text,
            "missingCaption": .text, "rowHeaderCaption": .text, "colHeaderCaption": .text,
        ],
        "pivotField": ["name": .text],
        // `n` of a pivot item; `val` of an item of the list of a form control (В-2)
        "item": ["n": .text, "val": .text],
        "dataField": ["name": .text],
        "pageField": ["name": .text],
        "calculatedItem": ["formula": .fieldFormula],
        "calculatedMember": ["name": .text, "mdx": .text],
        // slicers and timelines (the `name` is a defined name, АН-1 = Б); a pivot table named by the cache
        "slicerCacheDefinition": ["sourceName": .text],
        "timelineCacheDefinition": ["sourceName": .text],
        "slicer": ["caption": .text, "style": .styleName],
        "timeline": ["caption": .text, "style": .styleName],
        "pivotTable": ["name": .text],
        "i": ["n": .text],
        // references to styles by name (22.12.2026): tables, pivot tables, slicers, timelines
        "tableStyleInfo": ["name": .styleName],
        "pivotTableStyleInfo": ["name": .styleName],
        // threaded comments
        "person": ["displayName": .text, "userId": .location],
        // shared workbooks: revision headers and users (found by A-3 on the open corpus, 20.12.2026)
        "header": ["userName": .text],
        "userInfo": ["name": .text],
    ]

    /// `styles.xml` (ECMA-376 Part 1, §18.8†; `x14:slicerStyles` — [MS-XLSX] 2.6.?, `x15:timelineStyles` — not
    /// checked). `cellStyle` with `builtinId` keeps its name (`RulesDelegate.start`).
    private static let stylesAttributes: [String: [String: AttributeRule]] = [
        "cellStyle": ["name": .styleName],
        "tableStyles": ["defaultTableStyle": .styleName, "defaultPivotStyle": .styleName],
        "tableStyle": ["name": .styleName],
        "slicerStyles": ["defaultSlicerStyle": .styleName],
        "slicerStyle": ["name": .styleName],
        "timelineStyles": ["defaultTimelineStyle": .styleName],
        "timelineStyle": ["name": .styleName],
        "numFmt": ["formatCode": .formatCode],
    ]

    /// `a:theme`, `a:themeOverride` (ECMA-376 Part 1, §20.1.6†): names only; fonts and colours stay.
    private static let themeAttributes: [String: [String: AttributeRule]] = [
        "theme": ["name": .text],
        "clrScheme": ["name": .text],
        "fontScheme": ["name": .text],
        "fmtScheme": ["name": .text],
    ]

    private static let drawingAttributes: [String: [String: AttributeRule]] = [
        "cNvPr": ["name": .text, "descr": .text, "title": .text],
        "numFmt": ["formatCode": .formatCode],
        "sp": ["textlink": .formula, "macro": .location],
        // review 0.2, В-2: the macro of a shape (a path with the name of a book) and the range of a camera picture
        "pic": ["macro": .location],
        "graphicFrame": ["macro": .location],
        "cxnSp": ["macro": .location],
        "cameraTool": ["cellRange": .formula],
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
    /// `cellStyle/@builtinId`: a built-in style keeps its name.
    static let builtinIdAttribute = XMLName(nil, "builtinId")

    // MARK: Text, by element

    /// The text rule of a known element, given the rules of its parent (the frame below it on the stack).
    static func text(_ family: PartFamily, namespace: XMLNamespace?, local: String?, parent: Frame?) -> TextRule {
        guard let local else { return parent.map { inherited($0.text) } ?? .text }
        // anchors of drawings and of notes (`commentPr/anchor`, p082 of L3 0.2): cells and offsets
        if namespace == .spreadsheetDrawing, anchorElements.contains(local),
            family == .drawing || family == .diagram || family == .spreadsheet
        {
            return .keep
        }
        switch family {
        case .spreadsheet:
            switch local {
            case "v": return parent?.local == "c" || parent?.local == "cell" ? .cell(type: parent?.cellType) : .text
            case "f", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula",
                "definedName":
                return .formula
            case "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter": return .header
            case "author": return .author
            case "t" where isCellText(parent): return .cellText
            default: return .text
            }
        case .drawing, .diagram:
            switch local {
            case "f": return .formula
            case "formatCode": return .formatCode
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
        case .vml:
            guard namespace == .vmlExcel else { return .text }
            if vmlStructure.contains(local) { return .keep }
            return local.hasPrefix("Fmla") ? .vmlSetting : .text
        case .styles, .theme, .relationships:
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

    /// `si/t`, `is/t`, and `t` of their runs (`si/r/t`): the text of a cell.
    private static func isCellText(_ parent: Frame?) -> Bool {
        var frame = parent
        while let current = frame {
            if current.local == "si" || current.local == "is" { return true }
            if current.local != "r" { return false }
            frame = current.parent
        }
        return false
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
        var names: [XMLName] = [typeAttribute, targetModeAttribute, builtinIdAttribute]
        let elementNamespaces: [XMLNamespace]
        let locals: [String]
        switch family {
        case .spreadsheet:
            elementNamespaces = [.spreadsheetML, .spreadsheetML2009, .spreadsheetML2010, .threadedComments]
            locals = spreadsheetTextElements + Array(spreadsheetAttributes.keys)
            for local in anchorElements.sorted() { names.append(XMLName(.spreadsheetDrawing, local)) }
        case .drawing, .diagram:
            elementNamespaces = [.drawingML, .spreadsheetDrawing, .chart, .drawing2010]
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
            names.append(XMLName(.customProperties, "property"))
        case .styles:
            elementNamespaces = [.spreadsheetML, .spreadsheetML2009, .spreadsheetML2010]
            locals = Array(stylesAttributes.keys)
        case .theme:
            elementNamespaces = [.drawingML]
            locals = Array(themeAttributes.keys)
        case .vml:
            elementNamespaces = [.vmlExcel]
            locals = ["ClientData"] + Array(vmlStructure) + vmlFormulas + ["ListItem", "ScriptText"]
        case .relationships:
            elementNamespaces = [.packageRelationships]
            locals = ["Relationship"]
        case .customXML, .unknown:
            elementNamespaces = []
            locals = []
        }
        for namespace in elementNamespaces {
            for local in Set(locals).sorted() { names.append(XMLName(namespace, local)) }
        }
        return names
    }

    private static let spreadsheetTextElements = [
        "c", "cell", "v", "si", "is", "t", "r", "f", "formula", "formula1", "formula2", "calculatedColumnFormula",
        "totalsRowFormula",
        "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter", "author",
    ]

    private static let drawingTextElements = [
        "f", "formatCode", "v", "numCache", "numLit", "strCache", "strLit", "ser", "col", "row", "colOff", "rowOff",
    ]

    /// `xdr:col`, `xdr:row`, `xdr:colOff`, `xdr:rowOff` of an anchor (ECMA-376 Part 1, §20.5.2.15†, `CT_Marker`).
    static let anchorElements: Set<String> = ["col", "row", "colOff", "rowOff"]

    /// Settings of `x:ClientData` (ECMA-376 Part 4, VML, the namespace `urn:schemas-microsoft-com:office:excel`,
    /// `CT_ClientData`; the list is the schema's, section not checked): numbers, flags and enumerations of a note or
    /// a control, which stay. Not here, and so replaced as text: `x:ListItem` (an item of a list), `x:ScriptText` and
    /// any element the list does not name; `x:Fmla*` are formulas (`vmlSetting`).
    static let vmlStructure: Set<String> = [
        "MoveWithCells", "SizeWithCells", "Anchor", "Locked", "DefaultSize", "PrintObject", "Disabled", "AutoFill",
        "AutoLine", "AutoPict", "TextHAlign", "TextVAlign", "LockText", "JustLastX", "SecretEdit", "Default", "Help",
        "Cancel", "Dismiss", "Accel", "Accel2", "Row", "Column", "Visible", "RowHidden", "ColHidden", "VTEdit",
        "MultiLine", "VScroll", "ValidIds", "WidthMin", "Sel", "NoThreeD2", "SelType", "MultiSel", "LCT",
        "DropStyle", "Colored", "DropLines", "Checked", "NoThreeD", "FirstButton", "Val", "Min", "Max", "Inc", "Page",
        "Horiz", "Dx", "MapOCX", "CF", "Camera", "RecalcAlways", "AutoScale", "DDE", "UIObj", "ScriptExtended",
        "ScriptLanguage", "ScriptLocation",
    ]

    /// `x:FmlaMacro`, `x:FmlaLink`, …: formulas of a control.
    static let vmlFormulas = ["FmlaMacro", "FmlaRange", "FmlaLink", "FmlaPict", "FmlaGroup", "FmlaTxbx"]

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
