import XLPackage

/// A `.rels` with a relationship that lacks `Id`, `Type` or `Target`. The graph takes one form of it as harmless; the
/// checks of the copy read the parts themselves and do not ask the graph what it left out.
struct IncompleteRelationships: Equatable {
    let bytes: [UInt8]
    /// Nothing in the list but the one relationship Google Sheets writes: two attributes, `Type` and `TargetMode`.
    let isOfGoogle: Bool

    /// nil: every relationship is whole, or the part is not there or cannot be read, which other checks tell.
    static func read(_ rels: PartName, in package: ZipPackage, limits: ReadLimits) -> IncompleteRelationships? {
        guard let part = package.index.entry(for: rels)?.part,
            let bytes = try? package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes)
        else { return nil }
        let handler = Handler()
        let parsed = try? XMLReader(vocabulary: Handler.vocabulary, limits: limits)
            .parse(MemoryByteSource(bytes), handler: handler)
        guard parsed != nil, handler.isIncomplete else { return nil }
        return IncompleteRelationships(bytes: bytes, isOfGoogle: handler.elements == [Handler.google])
    }

    private final class Handler: XMLEventHandler {
        /// Attributes by name; a name with a prefix gets a blank in front.
        static let google = [
            "Type": "http://schemas.openxmlformats.org/officeDocument/2006/relationships/externalLinkPath",
            "TargetMode": "External",
        ]
        private static let relationship = XMLName(.packageRelationships, "Relationship")
        static let vocabulary = XMLVocabulary([relationship])
        private let relationshipID = vocabulary.id(of: relationship)
        /// Of the first two elements below the root: one more is enough to know that it is not the form of Google.
        private(set) var elements: [[String: String]] = []
        private(set) var isIncomplete = false

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard element.depth > 0 else { return .proceed }
            var found: [String: String] = [:]
            element.forEachNamedAttribute { name, namespace, value in
                found[namespace == nil ? name : " " + name] = value
            }
            let isRelationship = element.name == relationshipID
            if isRelationship, ["Id", "Type", "Target"].contains(where: { found[$0] == nil }) { isIncomplete = true }
            if elements.count < 2 { elements.append(isRelationship ? found : [:]) }
            return .proceed
        }
    }
}

extension L1Run {
    /// Such a list is in the copy as it was, byte for byte, and one that the workbook uses has the form Excel is seen to
    /// accept. A workbook with another form was blocked before the plan.
    func checkIncompleteRelationships(
        source: ZipPackage, result: ZipPackage, graph: PackageGraph?, limits: ReadLimits
    ) {
        func all(_ package: ZipPackage) -> [String: IncompleteRelationships] {
            var found: [String: IncompleteRelationships] = [:]
            for part in package.index.parts where part.asciiLowercased.hasSuffix(".rels") {
                found[part.asciiLowercased] = IncompleteRelationships.read(part, in: package, limits: limits)
            }
            return found
        }
        let (before, after) = (all(source), all(result))
        guard !before.isEmpty || !after.isEmpty else { return }
        for part in Set(before.keys).union(after.keys).sorted() where before[part] != after[part] {
            let name = PartName(rawValue: part)
            fail(.opcIntegrity, .declarationLost, [.part(source.index.entry(for: name)?.part ?? name)])
        }
        let witness = PartWitness(result, limits: limits)
        for (key, list) in after.sorted(by: { $0.key < $1.key }) {
            guard let part = result.index.entry(for: PartName(rawValue: key))?.part, graph?.isReachable(part) != false
            else { continue }
            guard list.isOfGoogle, case .part(let name)? = part.relationshipsSource,
                let owner = result.index.entry(for: name)?.part,
                witness.agrees(
                    owner, is: "pivotCacheDefinition",
                    contentType: "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotcachedefinition+xml"),
                case .success(let model) = XMLModel.read(owner, from: result, limits: limits),
                model.references.isEmpty
            else {
                fail(.packageReadable, .newWriteBlocker, [.part(part)])
                continue
            }
        }
    }
}
