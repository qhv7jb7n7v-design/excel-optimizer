/// Who a part belongs to (A-01 §2.7). The reference removes one sheet at a time and walks the graph again;
/// the same answer comes from one walk that stops at sheets plus at most two sheet labels per part, so the
/// time does not grow with the number of sheets times the number of parts.
enum OwnershipBuilder {
    static func ownership(_ graph: PackageGraph, parts: [PartName]) -> PartOwnership {
        var edges: [PartName?: [(target: PartName, isSheet: Bool)]] = [:]
        var sheets: [PartName] = []
        var isSheet: Set<PartName> = []
        for relationship in graph.relationships {
            guard case .part(let target) = relationship.target else { continue }
            edges[relationship.source, default: []].append((target, relationship.kind.isSheet))
            if relationship.kind.isSheet, isSheet.insert(target).inserted { sheets.append(target) }
        }

        // reachable from the root without entering any sheet
        var workbook: Set<PartName> = []
        var queue: [PartName?] = [nil]
        var next = 0
        while next < queue.count {
            // by the type of the relationship only, as the reference
            for edge in edges[queue[next]] ?? [] where !edge.isSheet {
                if workbook.insert(edge.target).inserted { queue.append(edge.target) }
            }
            next += 1
        }

        // the sheets that reach a part; the second one already makes it shared, so no more are kept
        var labels: [PartName: [PartName]] = [:]
        var pending: [(part: PartName, sheet: PartName)] = sheets.map { ($0, $0) }
        for sheet in sheets { labels[sheet] = [sheet] }
        while let (part, sheet) = pending.popLast() {
            for edge in edges[part] ?? [] where !isSheet.contains(edge.target) {
                let known = labels[edge.target] ?? []
                if known.count < 2, !known.contains(sheet) {
                    labels[edge.target] = known + [sheet]
                    pending.append((edge.target, sheet))
                }
            }
        }

        var owners: [PartName: PartOwner] = [:]
        for part in workbook { owners[part] = .workbook }
        for (part, reaching) in labels where !workbook.contains(part) {
            if reaching.count == 1, let only = reaching.first {
                owners[part] = .sheet(only)
            } else {
                owners[part] = .sharedBetweenSheets
            }
        }
        let spelled = Dictionary(parts.map { ($0.asciiLowercased, $0) }, uniquingKeysWith: { first, _ in first })
        for part in parts {
            switch part.relationshipsSource {
            case .packageRoot: owners[part] = .workbook
            case .part(let source):
                // the .rels name may differ in case from its source part
                let owner = spelled[source.asciiLowercased].flatMap { owners[$0] }
                owners[part] = graph.isReachable(part) ? owner : nil
            case nil: break
            }
        }
        if let types = spelled[PartName.contentTypes.asciiLowercased] { owners[types] = .workbook }
        return PartOwnership(owners: owners)
    }
}
