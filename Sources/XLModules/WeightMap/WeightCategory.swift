/// What a byte of the file belongs to (techcard A-01, "Категории"). The declaration order is the order of the
/// report.
public enum WeightCategory: String, Codable, Sendable, CaseIterable, Comparable {
    case sheets, sharedStrings, styles, calcChain, media, drawings, comments, tables, pivot, externalLinks, vba
    case embeddings, customXml, dataModel, metadata, printerSettings, signatures, workbook, packageStructure
    case zipOverhead, unknown, unaccounted

    public static func < (lhs: WeightCategory, rhs: WeightCategory) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        Self.allCases.firstIndex(of: self) ?? Self.allCases.count
    }
}

/// The category table, version 4 (decision D-2). The same content as `a01_reference_weightmap.py`.
enum CategoryTable {
    static let version = 4

    /// nil = the type says nothing about the category.
    static func category(of relationship: RelationshipKind) -> WeightCategory? {
        byRelationship[key(relationship)]
    }

    /// Microsoft types are matched by their last segment (techcard A-01). `RelationshipKind` does that only for
    /// ".../relationships/<type>" and leaves a deeper URI, as ".../relationships/ui/userCustomization", unknown.
    private static func key(_ relationship: RelationshipKind) -> String {
        let office = "unknown:http://schemas.microsoft.com/office/"
        guard relationship.rawValue.hasPrefix(office), let last = relationship.rawValue.split(separator: "/").last
        else { return relationship.rawValue }
        return "ms:" + last
    }

    /// The fallback for a part without a known incoming relationship: the first substring that occurs.
    static func category(ofContentType contentType: String) -> WeightCategory? {
        let type = contentType.lowercased()
        return byContentType.first { type.contains($0.fragment) }?.category
    }

    private static let byRelationship: [String: WeightCategory] = {
        let rows: [(WeightCategory, [String])] = [
            (
                .sheets,
                [
                    "worksheet", "chartsheet", "dialogsheet", "ms:xlMacrosheet", "ms:xlIntlMacrosheet",
                    "ms:namedSheetView", "ms:xlBinaryIndex", "customProperty",
                ]
            ),
            (.sharedStrings, ["sharedStrings"]),
            (.styles, ["styles", "theme"]),
            (.calcChain, ["calcChain"]),
            (.media, ["image", "ms:hdphoto", "ms:media", "video", "audio"]),
            (
                .drawings,
                [
                    "drawing", "vmlDrawing", "chart", "chartUserShapes", "ms:chartStyle", "ms:chartColorStyle",
                    "diagramData", "diagramLayout", "diagramQuickStyle", "diagramColors", "ms:diagramDrawing",
                    "themeOverride",
                ]
            ),
            (.comments, ["comments", "ms:threadedComment", "ms:person"]),
            (.tables, ["table", "queryTable", "tableSingleCells"]),
            (
                .pivot,
                [
                    "pivotTable", "pivotCacheDefinition", "pivotCacheRecords", "ms:slicer", "ms:slicerCache",
                    "ms:timeline", "ms:timelineCache",
                    "ms:Timeline", "ms:TimelineCache",  // spelling of [MS-XLSB] §2.1.7.53-54
                ]
            ),
            (.externalLinks, ["externalLink"]),
            (
                .vba,
                ["ms:vbaProject", "ms:vbaProjectSignature", "ms:vbaProjectSignatureAgile", "ms:vbaProjectSignatureV3"]
            ),
            (.embeddings, ["oleObject", "package", "control", "ctrlProp", "ms:activeXControlBinary"]),
            (.customXml, ["customXml", "customXmlProps"]),
            (.dataModel, ["powerPivotData"]),
            (
                .metadata,
                ["pkg:metadata/core-properties", "pkg:metadata/thumbnail", "extended-properties", "custom-properties"]
            ),
            (.printerSettings, ["printerSettings"]),
            (.signatures, ["pkg:digital-signature/origin", "pkg:digital-signature/signature"]),
            (
                .workbook,
                [
                    "officeDocument", "connections", "sheetMetadata", "volatileDependencies", "revisionHeaders",
                    "revisionLog", "usernames", "xmlMaps", "ms:wsSortMap", "ms:webextension",
                    "ms:webextensiontaskpanes", "ms:userCustomization", "ms:rdRichValue",
                    "ms:rdRichValueStructure", "ms:rdRichValueTypes", "ms:richValueRel", "ms:rdRichValueWebImage",
                    "ms:rdSupportingPropertyBag", "ms:rdSupportingPropertyBagStructure", "ms:rdArray",
                ]
            ),
        ]
        return Dictionary(
            rows.flatMap { category, types in types.map { ($0, category) } }, uniquingKeysWith: { first, _ in first })
    }()

    /// Lower-cased fragments, in the order of the reference: the first match wins.
    private static let byContentType: [(fragment: String, category: WeightCategory)] = [
        ("spreadsheetml.worksheet", .sheets), ("ms-excel.worksheet", .sheets),
        ("spreadsheetml.chartsheet", .sheets), ("sharedstrings", .sharedStrings), ("spreadsheetml.styles", .styles),
        ("ms-excel.styles", .styles), ("theme+xml", .styles), ("calcchain", .calcChain),
        ("image/", .media), ("drawing+xml", .drawings), ("vmldrawing", .drawings), ("drawingml.chart", .drawings),
        ("comments", .comments), ("threadedcomments", .comments), ("table+xml", .tables),
        ("pivot", .pivot), ("slicer", .pivot), ("externallink", .externalLinks),
        ("vbaproject", .vba), ("oleobject", .embeddings), ("activex", .embeddings),
        ("customxml", .customXml), ("core-properties", .metadata), ("extended-properties", .metadata),
        ("custom-properties", .metadata), ("printersettings", .printerSettings),
        ("relationships+xml", .packageStructure), ("digital-signature", .signatures),
        ("model+data", .dataModel), ("namedsheetviews", .sheets), ("binindexws", .sheets),
        ("themeoverride", .drawings), ("spreadsheetml.customproperty", .sheets),
    ]
}
