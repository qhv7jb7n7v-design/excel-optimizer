/// Internal namespace: the Transitional and Strict URIs of one pair map to the same case
/// (F-01, table of pairs). Prefixes are never used.
public enum XMLNamespace: Hashable, Sendable {
    case spreadsheetML, officeRelationships, drawingML, spreadsheetDrawing, chart, picture
    case extendedProperties, customProperties, docPropsVTypes
    case contentTypes, packageRelationships, coreProperties, digitalSignature, markupCompatibility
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
        return result
    }()
}

/// The OOXML variant a namespace or relationship type belongs to (ADR-0007; used by the format layer).
public enum Conformance: String, Codable, Sendable { case transitional, strict }
