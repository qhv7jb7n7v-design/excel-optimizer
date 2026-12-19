/// Which parts `[Content_Types].xml` names in an `<Override>`: the optimizer must remove exactly that element
/// and never a `<Default>` (PKG-003 §7). `ContentTypes` of the graph does not tell the two apart.
enum ContentTypeOverrides {
    private static let override = XMLName(.contentTypes, "Override")
    private static let partName = XMLName(nil, "PartName")
    private static let names = Names([override, partName])

    /// `PartName` values compared as OPC does: ASCII letters in lower case. The part is small (limit 8 MiB).
    static func read(_ package: any ReadOnlyPackage, limits: ReadLimits) throws -> Set<String>? {
        do {
            let stream = try package.stream(PartName.contentTypes)
            var found: Set<String> = []
            let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
                guard depth == 1, element.name == names[override] else { return depth == 0 ? .proceed : .skipChildren }
                if let name = names.attribute(partName, of: element) {
                    found.insert(PartName(rawValue: name).asciiLowercased)
                }
                return .skipChildren
            }
            _ = try readXML(stream, vocabulary: names.vocabulary, limits: limits, handler: handler)
            return found
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }
}
