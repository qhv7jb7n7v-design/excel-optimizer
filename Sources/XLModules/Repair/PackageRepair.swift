// Causes in the package itself: a sheet whose link leads nowhere (33), a lost theme or custom XML (32), parts without a
// content type (31, never corrected), two sheets of one name (34, never corrected).

import Foundation
import XLCore
import XLPackage

extension RepairRun {
    private static let worksheetType =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"
    /// Whether Excel refuses a workbook without these parts was not checked (card A-09, 2.2): they are no cause. The
    /// same list as in `WeightMapAnalyzer`.
    private static let kindsAboutFile: Set<String> = [
        "pkg:metadata/core-properties", "pkg:metadata/thumbnail", "extended-properties", "custom-properties",
    ]

    mutating func repairPackage() throws {
        let graph = context.graph
        for part in graph.partsWithoutContentType where !graph.trashItems.contains(part) {
            found.leave(FindingCode(rawValue: "A-01.noContentType"), .notSupported, [.part(part)])
        }
        let returned = try repairSheetLink()
        try repairLostTargets(except: returned)
        repeatedNames()
    }

    /// The same comparison as in A-02.
    private mutating func repeatedNames() {
        var seen: Set<[UInt8]> = []
        for entry in context.sheets.entries {
            guard case .value(let name) = entry.name else { continue }
            let folded = name.value.folding(options: .caseInsensitive, locale: nil)
            guard !seen.insert(Array(folded.utf8)).inserted else { continue }
            found.leave(
                FindingCode(rawValue: "A-02.duplicateSheetName"), .notSupported, [place(of: entry)])
        }
    }

    // MARK: 33

    /// One sheet without its part and one part without its sheet belong together. Returns the ids of the relationships
    /// of the workbook that are answered for here.
    private mutating func repairSheetLink() throws -> Set<String> {
        guard let main = context.format.mainPart, context.format.kind != .xlsb,
            context.sheets.source == .workbookXML
        else { return [] }
        let graph = context.graph
        let code = FindingCode(rawValue: "A-02.sheetPartMissing")
        // an empty link is no reason for Excel (card A-09, 2.2), and a link to a part of another kind is not lost
        let lost = context.sheets.entries.indices.filter { index in
            let entry = context.sheets.entries[index]
            guard entry.part == nil, let id = entry.relationshipId, !id.isEmpty else { return false }
            guard let relationship = graph.relationship(from: main, id: id) else {
                return !graph.hasRelationship(from: main, id: id)
            }
            if case .missingPart = relationship.target { return true }
            return false
        }
        let answered = Set(lost.compactMap { context.sheets.entries[$0].relationshipId })
        guard let position = lost.first else { return [] }
        let owned = Set(context.sheets.entries.compactMap(\.part))
        let orphans = context.index.parts.filter {
            graph.contentTypes.contentType(of: $0)?.lowercased() == Self.worksheetType && !owned.contains($0)
        }
        let entry = context.sheets.entries[position]
        let rels = context.index.entry(for: main.relationshipsPart)?.part
        guard lost.count == 1, orphans.count == 1, let part = orphans.first, let rels,
            !part.rawValue.contains(" "), let id = entry.relationshipId,
            let link = try sheetLink(to: part, from: entry, id: id, main: main, rels: rels)
        else {
            let reason: ContentLeftover.Reason = orphans.isEmpty || rels == nil ? .notSupported : .ambiguous
            found.leave(code, reason, lost.map { place(of: context.sheets.entries[$0]) })
            return answered
        }
        found.add(
            RepairDraft(
                kind: .lostSheetLink, place: place(of: entry), loss: .noticeable, edits: [link]))
        restore(part, at: position)
        return answered
    }

    private func sheetLink(
        to part: PartName, from entry: SheetEntry, id: String, main: PartName, rels: PartName
    ) throws -> ContentEdit? {
        let graph = context.graph
        let target = Self.target(of: part, from: main)
        guard PartName.resolve(target: target, from: main) == part else { return nil }
        let free = graph.relationships(from: main).filter { $0.target == .part(part) }
        if let relationship = graph.relationship(from: main, id: id) {
            // its target is not there; a second link to the part would leave two owners
            guard free.isEmpty, relationship.kind == .worksheet,
                let element = try relationships(in: rels).first(where: { $0.id == id })
            else { return nil }
            return ContentEdit(
                part: rels, site: .node(element.site), operation: .setAttribute(XMLName(nil, "Target"), target))
        }
        if let link = free.first {
            guard free.count == 1, link.kind == .worksheet, let site = try sheetElement(entry, id: id, in: main) else {
                return nil
            }
            return ContentEdit(
                part: main, site: .node(site), operation: .setAttribute(XMLName(.officeRelationships, "id"), link.id))
        }
        let elements = RelationshipPass()
        let worksheet = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
        guard try read(rels, elements),
            let element = SmallElement(
                XMLName(.packageRelationships, "Relationship"),
                [
                    .init(XMLName(nil, "Id"), id), .init(XMLName(nil, "Type"), worksheet),
                    .init(XMLName(nil, "Target"), target),
                ])
        else { return nil }
        return ContentEdit(part: rels, site: .node([]), operation: .insert(element, before: elements.childrenOfRoot))
    }

    /// Relative where the two folders allow it without steps up, else from the root of the package.
    private static func target(of part: PartName, from main: PartName) -> String {
        let folder = main.rawValue.lastIndex(of: "/").map { String(main.rawValue[...$0]) } ?? "/"
        return part.rawValue.hasPrefix(folder) ? String(part.rawValue.dropFirst(folder.count)) : part.rawValue
    }

    private func sheetElement(_ entry: SheetEntry, id: String, in main: PartName) throws -> [NodeStep]? {
        let pass = SheetElementPass()
        guard try read(main, pass) else { return nil }
        let sites = pass.sheets.filter { $0.id == id }
        return sites.count == 1 ? sites.first?.site : nil
    }

    /// The rest of the diagnosis has to see the sheet: it may bring causes of its own. The results of the caller's
    /// readings are of the workbook without it, so they are not used.
    private mutating func restore(_ part: PartName, at position: Int) {
        var entries = context.sheets.entries
        let old = entries[position]
        entries[position] = SheetEntry(
            index: old.index, name: old.name, sheetId: old.sheetId, relationshipId: old.relationshipId, part: part,
            kind: .worksheet, state: old.state)
        context = AnalysisContext(
            format: context.format, policy: context.policy, index: context.index, graph: context.graph,
            ownership: context.ownership,
            sheets: SheetDirectory(
                source: context.sheets.source, orderKnown: context.sheets.orderKnown, entries: entries),
            limits: context.limits, budget: context.budget, log: context.log)
    }

    // MARK: 32

    private mutating func repairLostTargets(except answered: Set<String>) throws {
        let main = context.format.mainPart
        let code = FindingCode(rawValue: "A-01.brokenRelationship")
        let broken = context.graph.brokenRelationships.filter {
            !($0.source == main && answered.contains($0.id)) && !Self.kindsAboutFile.contains($0.kind.rawValue)
        }
        guard !broken.isEmpty else { return }
        var elements: [PartName: [RelationshipPass.Element]] = [:]
        var overrides: [(name: String, site: [NodeStep])]?
        for relationship in broken {
            let rels = (relationship.source?.relationshipsPart ?? .rootRelationships)
            let kind: FixKind? =
                switch relationship.kind.rawValue {
                case "theme": .themeLost
                case "customXml": .customPartLost
                default: nil
                }
            guard let kind, let part = context.index.entry(for: rels)?.part,
                case .missingPart(let target) = relationship.target
            else {
                found.leave(code, .notSupported, [.part(rels)])
                continue
            }
            if elements[part] == nil { elements[part] = try relationships(in: part) }
            let own = (elements[part] ?? []).filter { $0.id == relationship.id }
            guard own.count == 1, let element = own.first else {
                found.leave(code, .ambiguous, [.part(part)])
                continue
            }
            var edits = [ContentEdit(part: part, site: .node(element.site), operation: .remove)]
            let types = context.index.entry(for: .contentTypes)?.part ?? .contentTypes
            if overrides == nil {
                let pass = OverridePass()
                overrides = try read(types, pass) ? pass.overrides : []
            }
            // two relationships may lead to one lost part: its declaration goes once
            func isOfTarget(_ name: String) -> Bool {
                PartName(rawValue: name).asciiLowercased == target.asciiLowercased
            }
            for override in overrides ?? [] where isOfTarget(override.name) {
                edits.append(ContentEdit(part: types, site: .node(override.site), operation: .remove))
            }
            overrides?.removeAll { isOfTarget($0.name) }
            found.add(
                RepairDraft(
                    kind: kind, place: .part(part), loss: .alreadyLost, edits: edits))
        }
    }

    /// Excel opens a workbook whose properties are lost, so that is no cause of its own. But no copy is written with a
    /// lost relationship in it: a person has to know why there is no repair.
    mutating func leaveLostProperties() {
        guard !found.drafts.isEmpty else { return }
        for relationship in context.graph.brokenRelationships
        where Self.kindsAboutFile.contains(relationship.kind.rawValue) {
            let rels = relationship.source?.relationshipsPart ?? .rootRelationships
            found.leave(FindingCode(rawValue: "A-01.brokenRelationship"), .notSupported, [.part(rels)])
        }
    }

    private func relationships(in part: PartName) throws -> [RelationshipPass.Element] {
        let pass = RelationshipPass()
        return try read(part, pass) ? pass.elements : []
    }
}

private final class RelationshipPass: RepairPass {
    struct Element {
        let id: String
        let site: [NodeStep]
    }

    private static let shared = RepairNames(["rel:Relationships", "rel:Relationship", "@Id"])
    private(set) var elements: [Element] = []
    private(set) var childrenOfRoot = 0

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 1, key == "rel:Relationship", let site = site() {
            elements.append(
                Element(
                    id: element.text(names.id("@Id")) ?? "", site: site))
        }
        return .proceed
    }

    override func closed(_ key: String, depth: Int) {
        if depth == 0 { childrenOfRoot = childCount }
    }
}

private final class OverridePass: RepairPass {
    private static let shared = RepairNames(["ct:Types", "ct:Override", "@PartName"])
    private(set) var overrides: [(name: String, site: [NodeStep])] = []

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 1, key == "ct:Override", let site = site() {
            overrides.append((element.text(names.id("@PartName")) ?? "", site))
        }
        return .proceed
    }
}

private final class SheetElementPass: RepairPass {
    private static let shared = RepairNames(["workbook", "sheets", "sheet", "@r:id"])
    private(set) var sheets: [(id: String, site: [NodeStep])] = []

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 2, key == "sheet", self.key(at: 1) == "sheets", let site = site() {
            sheets.append((element.text(names.id("@r:id")) ?? "", site))
        }
        return .proceed
    }
}
