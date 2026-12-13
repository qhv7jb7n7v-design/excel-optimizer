/// Attribute values of the XML parts. Anything outside the lexical form is nil, never a guess.
enum XMLValues {
    /// `xsd:boolean`, the type behind `ST_Boolean`.
    static func boolean(_ text: String) -> Bool? {
        switch text {
        case "1", "true": true
        case "0", "false": false
        default: nil
        }
    }

    /// Digits only, as the references read numbers: no sign, no spaces.
    static func uint32(_ text: String) -> UInt32? {
        isDigits(text[...]) ? UInt32(text) : nil
    }

    /// Digits with an optional leading minus.
    static func int(_ text: String) -> Int? {
        isDigits(text.hasPrefix("-") ? text.dropFirst() : text[...]) ? Int(text) : nil
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }
}

/// The one way a module parses a part. Throws `PartReadError`, or `CancellationError` when the task was
/// cancelled between chunks: a part read halfway must not be judged.
func readXML(
    _ source: some ByteSource, vocabulary: XMLVocabulary, limits: ReadLimits, handler: some XMLEventHandler
) throws -> XMLParseSummary {
    let reader = XMLReader(vocabulary: vocabulary, limits: limits, stopsOnCancellation: true)
    let summary = try reader.parse(source, handler: handler)
    if summary.cancelled { throw CancellationError() }
    return summary
}
