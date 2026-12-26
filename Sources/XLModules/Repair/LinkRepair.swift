// Relationships whose `Id` is empty or stands twice. ECMA-376 Part 2 wants a unique `xsd:ID`; what Excel does with others
// was not checked, so they are no cause. But no copy is written with one in it, not even where we can tell who is
// meant: they get an `Id` of their own with the first other repair, or the whole list is refused.

import XLCore
import XLPackage

extension RepairRun {
    mutating func repairLinkIDs() throws {
        guard !found.drafts.isEmpty, context.format.kind != .xlsb else { return }
        let graph = context.graph
        for rels in context.index.parts {
            guard let owner = rels.relationshipsSource, !graph.hollowRelationshipParts.contains(rels) else { continue }
            try Task.checkCancellation()
            let elements = try relationships(in: rels)
            guard Set(elements.map(\.id)).count < elements.count || elements.contains(where: { $0.id.isEmpty }) else {
                continue
            }
            var source: PartName?
            if case .part(let part) = owner { source = context.index.entry(for: part)?.part }
            // of the package itself nobody speaks
            let mentions = try source.map { try self.mentions(in: $0) } ?? [:]
            repairLinkIDs(elements, in: rels, of: source, mentions)
        }
    }

    /// - Parameter mentions: nil: the owner cannot be read.
    private mutating func repairLinkIDs(
        _ elements: [RelationshipPass.Element], in rels: PartName, of source: PartName?, _ mentions: [String: Int]?
    ) {
        let place = ContentPlace.part(rels)
        // those that got one with a sheet
        let done = found.drafts.flatMap(\.edits).reduce(into: [[NodeStep]: String]()) { done, edit in
            guard edit.part == rels, case .node(let site) = edit.site,
                case .setAttribute(XMLName(nil, "Id"), let id?) = edit.operation
            else { return }
            done[site] = id
        }
        let removed = Set(
            found.drafts.flatMap(\.edits).compactMap { edit -> [NodeStep]? in
                guard edit.part == rels, edit.operation == .remove, case .node(let site) = edit.site else { return nil }
                return site
            })
        let elements = elements.filter { !removed.contains($0.site) }
        let ids = elements.map { done[$0.site] ?? $0.id }
        let groups = Dictionary(grouping: elements.indices) { ids[$0] }.filter { $0.key.isEmpty || $0.value.count > 1 }
        guard let mentions else {
            if !groups.isEmpty { found.leave(Self.brokenLink, .unreadable, [place]) }
            return
        }
        var taken = Set(ids).union(mentions.keys)
        var number = 0
        for index in groups.values.flatMap({ $0 }).sorted() {
            let (id, element) = (ids[index], elements[index])
            let group = groups[id, default: []]
            if !id.isEmpty, index == group.first { continue }
            let isCopy = !id.isEmpty && group.allSatisfy { elements[$0].isSame(as: element) }
            guard mentions[id] == nil || isCopy else {
                found.leave(Self.brokenLink, .ambiguous, [place])
                continue
            }
            var better: String
            repeat {
                number += 1
                better = "rId\(number)"
            } while !taken.insert(better).inserted
            found.add(
                RepairDraft(
                    kind: .emptyLinkID, place: place, loss: .none,
                    edits: [
                        ContentEdit(
                            part: rels, site: .node(element.site), operation: .setAttribute(XMLName(nil, "Id"), better))
                    ]))
        }
    }

    /// How often the part names each `Id`, a lost one too. nil: it cannot be read, or is no XML.
    func mentions(in part: PartName) throws -> [String: Int]? {
        let pass = LinkMentions()
        do {
            _ = try readXML(
                package.stream(part), vocabulary: LinkMentions.vocabulary, limits: context.limits, handler: pass)
            return pass.counts
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }

    // MARK: what else the copy may not have

    /// No rule looks for these, as nobody saw Excel refuse them alone. A copy with one of them is no repaired workbook.
    mutating func leaveUnfit() async throws {
        guard !found.drafts.isEmpty, context.format.kind != .xlsb else { return }
        let graph = context.graph
        for rels in context.index.parts where rels.relationshipsSource != nil && graph.isReachable(rels) {
            try Task.checkCancellation()
            let pass = RelationshipPass()
            guard try !read(rels, pass) || !pass.isList else { continue }
            found.leave(Self.brokenLink, .ambiguous, [.part(rels)])
        }
        let sheets = context.sheets.entries
        for entry in sheets {
            guard let id = entry.relationshipId, let main = context.format.mainPart,
                let link = graph.relationship(from: main, id: id)
            else { continue }
            switch link.target {
            // "#N/A" and the like: no part at all, so it was not among the lost ones
            case .fragment, .external:
                found.leave(FindingCode(rawValue: "A-02.sheetPartMissing"), .ambiguous, [place(of: entry)])
            default: if !link.kind.isSheet { found.leave(Self.brokenLink, .ambiguous, [place(of: entry)]) }
            }
        }
        for part in Set(sheets.filter { $0.kind == .worksheet }.compactMap(\.part)).sorted() {
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                guard scan.cellProblem == .cellAddress else { continue }
                found.leave(.opening("cellAddress"), .ambiguous, [place(of: part)])
            } catch let error as PartReadError {
                if case .io = error { throw error }
            } catch is AnalysisMemoError {
            }
        }
    }
}

extension RelationshipPass.Element {
    fileprivate func isSame(as other: Self) -> Bool {
        type == other.type && target == other.target && isExternal == other.isExternal
    }
}

/// Every attribute in the namespace of relationships, and `o:relid` of VML.
private final class LinkMentions: XMLEventHandler {
    static let vocabulary = XMLVocabulary([])
    private(set) var counts: [String: Int] = [:]

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        for (_, id) in element.attributes(in: .officeRelationships) { counts[id, default: 0] += 1 }
        for (name, id) in element.attributes(in: .vmlOffice) where name == "relid" { counts[id, default: 0] += 1 }
        return .proceed
    }
}
