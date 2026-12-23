/// Internal namespace: the Transitional and Strict URIs of one pair map to the same case
/// (F-01, table of pairs). Prefixes are never used.
public enum XMLNamespace: Hashable, Sendable {
    case spreadsheetML, officeRelationships, drawingML, spreadsheetDrawing, chart, picture
    case extendedProperties, customProperties, docPropsVTypes
    case contentTypes, packageRelationships, coreProperties, digitalSignature, markupCompatibility
    case vml, vmlOffice, svg2016, drawing2010  // legacy VML and Microsoft extensions (A-03)
    case vmlExcel  // `x:` of VML: notes and form controls (`x:ClientData`)
    case spreadsheetML2009, spreadsheetML2010, threadedComments  // slicers, timelines, comment threads (A-02)
    case chart2012, chartEx, excel2006  // formulas of newer charts and of `extLst` of sheets (LINK-001)
    case chartDrawing  // shapes drawn on a chart (LINK-001)
    case other(UInt32)  // interned id of an unknown URI, stable within one parse

    /// Conformance is nil for package, Microsoft and unknown namespaces. An unknown URI resolves to `.other(0)`;
    /// the reader numbers unknown URIs itself.
    public static func resolve(_ uri: String) -> (XMLNamespace, Conformance?) {
        // byte comparison: String equality would accept canonically equivalent spellings
        for entry in known where entry.uri.utf8.elementsEqual(uri.utf8) {
            return (entry.namespace, entry.conformance)
        }
        return (.other(0), nil)
    }

    static let known: [(uri: String, namespace: XMLNamespace, conformance: Conformance?)] = {
        let transitional = "http://schemas.openxmlformats.org/"
        let strict = "http://purl.oclc.org/ooxml/"
        let pairs: [(XMLNamespace, String, String)] = [
            (.spreadsheetML, "spreadsheetml/2006/main", "spreadsheetml/main"),
            (.officeRelationships, "officeDocument/2006/relationships", "officeDocument/relationships"),
            (.drawingML, "drawingml/2006/main", "drawingml/main"),
            (.spreadsheetDrawing, "drawingml/2006/spreadsheetDrawing", "drawingml/spreadsheetDrawing"),
            (.chart, "drawingml/2006/chart", "drawingml/chart"),
            (.chartDrawing, "drawingml/2006/chartDrawing", "drawingml/chartDrawing"),
            (.picture, "drawingml/2006/picture", "drawingml/picture"),
            (.extendedProperties, "officeDocument/2006/extended-properties", "officeDocument/extendedProperties"),
            (.customProperties, "officeDocument/2006/custom-properties", "officeDocument/customProperties"),
            (.docPropsVTypes, "officeDocument/2006/docPropsVTypes", "officeDocument/docPropsVTypes"),
        ]
        let single: [(XMLNamespace, String)] = [
            (.contentTypes, "package/2006/content-types"),
            (.packageRelationships, "package/2006/relationships"),
            (.coreProperties, "package/2006/metadata/core-properties"),
            (.digitalSignature, "package/2006/digital-signature"),
            (.markupCompatibility, "markup-compatibility/2006"),
        ]
        var result: [(uri: String, namespace: XMLNamespace, conformance: Conformance?)] = []
        for (namespace, first, second) in pairs {
            result.append((transitional + first, namespace, .transitional))
            result.append((strict + second, namespace, .strict))
        }
        result += single.map { (transitional + $0.1, $0.0, nil) }
        // full URIs, outside the Transitional prefix
        let microsoft: [(XMLNamespace, String)] = [
            (.vml, "urn:schemas-microsoft-com:vml"),
            (.vmlOffice, "urn:schemas-microsoft-com:office:office"),
            (.vmlExcel, "urn:schemas-microsoft-com:office:excel"),
            (.svg2016, "http://schemas.microsoft.com/office/drawing/2016/SVG/main"),
            (.drawing2010, "http://schemas.microsoft.com/office/drawing/2010/main"),
            // target namespaces of the schemas of [MS-XLSX] 5.4 (slicers), 5.3 (timelines), 5.23
            (.spreadsheetML2009, "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"),
            (.spreadsheetML2010, "http://schemas.microsoft.com/office/spreadsheetml/2010/11/main"),
            (.threadedComments, "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"),
            // `c15`, `cx`, `xm`: target namespaces of the schemas of [MS-ODRAWXML] and [MS-XLSX]
            (.chart2012, "http://schemas.microsoft.com/office/drawing/2012/chart"),
            (.chartEx, "http://schemas.microsoft.com/office/drawing/2014/chartex"),
            (.excel2006, "http://schemas.microsoft.com/office/excel/2006/main"),
        ]
        result += microsoft.map { ($0.1, $0.0, nil) }
        return result
    }()
}

/// The OOXML variant a namespace or relationship type belongs to (ADR-0007; used by the format layer).
public enum Conformance: String, Codable, Sendable { case transitional, strict }
