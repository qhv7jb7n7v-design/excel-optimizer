// META-001 — the pieces thumbnail and printerSettings share: the verdict on a relationship that points at a
// part to delete, and the ChangeSet of such a deletion (techcard META-001 §2, §7; design 2.2 §2.1).

/// What can be done with one internal relationship whose target would be deleted.
enum MetadataVerdict {
    case deletable(part: PartName, relationship: Relationship)
    case targetMissing(PartName)
    case sharedTarget(PartName)
    case targetHasRelationships(PartName)
}

enum MetadataDeletion {
    /// META-001 §2.1, §2.2: the part must be there, be reached by this relationship alone, and have none of its own.
    /// A repeated relationship id is refused as well: the splice would cut every element with that id.
    static func verdict(for relationship: Relationship, in context: AnalysisContext) -> MetadataVerdict? {
        switch relationship.target {
        case .external, .fragment: return nil
        case .missingPart(let part): return .targetMissing(part)
        case .part(let part):
            let reached = Set(context.graph.incoming(to: part).map { "\($0.source?.rawValue ?? "")\u{0}\($0.id)" })
            if reached.count > 1 { return .sharedTarget(part) }
            if context.index.entry(for: part.relationshipsPart) != nil { return .targetHasRelationships(part) }
            if context.graph.relationship(from: relationship.source, id: relationship.id) == nil {
                return .sharedTarget(part)
            }
            return .deletable(part: part, relationship: relationship)
        }
    }

    /// The `.rels` part of `source` as the package spells it.
    static func relationshipsPart(of source: PartName?, in context: AnalysisContext) -> PartName {
        let part = source?.relationshipsPart ?? PartName.rootRelationships
        return context.index.entry(for: part)?.part ?? part
    }

    /// Parts, relationship elements, `Override` elements and `pageSetup` attributes of one opportunity, collected
    /// and turned into one ChangeSet (at most one entry per part).
    struct Collector {
        private(set) var parts: [PartName] = []
        private var relationships: [PartName: [String]] = [:]
        private var overrides: [(part: PartName, matches: Int)] = []
        private var pageSetups: [PartName: (ids: [String], matches: Int)] = [:]
        private(set) var footprint: Int64 = 0

        var isEmpty: Bool { parts.isEmpty }

        mutating func delete(
            _ part: PartName, relationship: Relationship, overrides known: Set<String>, in context: AnalysisContext
        ) {
            parts.append(part)
            footprint += context.index.entry(for: part)?.footprint ?? 0
            relationships[relationshipsPart(of: relationship.source, in: context), default: []].append(relationship.id)
            if known.contains(part.asciiLowercased) { overrides.append((part, 1)) }
        }

        mutating func cutPageSetup(of sheet: PartName, ids: [String], matches: Int) {
            guard matches > 0 else { return }
            pageSetups[sheet] = (ids.sorted(), matches)
        }

        func changeSet() -> ChangeSet {
            var changes = parts.map { PartChange(part: $0, action: .delete) }
            for (part, ids) in relationships {
                let edits = ids.sorted().map {
                    XMLEdit(selector: .relationship(id: $0), removal: .element, expectedMatches: 1)
                }
                changes.append(PartChange(part: part, action: .edit(edits)))
            }
            if !overrides.isEmpty {
                let edits = overrides.sorted { $0.part < $1.part }.map {
                    XMLEdit(
                        selector: .contentTypeOverride(part: $0.part), removal: .element, expectedMatches: $0.matches)
                }
                changes.append(PartChange(part: .contentTypes, action: .edit(edits)))
            }
            for (sheet, cut) in pageSetups {
                let edit = XMLEdit(
                    selector: .pageSetup(relationshipIds: cut.ids),
                    removal: .attribute(XMLName(.officeRelationships, "id")), expectedMatches: cut.matches)
                changes.append(PartChange(part: sheet, action: .edit([edit])))
            }
            return ChangeSet(changes)
        }
    }
}

/// Which parts `[Content_Types].xml` names in an `<Override>`: the optimizer removes exactly that element and
/// never a `<Default>`. `ContentTypes` of the graph does not tell the two apart.
enum MetadataOverrides {
    private static let override = XMLName(.contentTypes, "Override")
    private static let partName = XMLName(nil, "PartName")
    private static let names = Names([override, partName])

    /// `PartName` values with ASCII letters in lower case (OPC); nil if the part cannot be read.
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
