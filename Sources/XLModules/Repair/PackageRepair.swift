// Causes in the package itself: a sheet whose link leads nowhere (33), a lost theme or custom XML (32), parts without a
// content type (31, never corrected), two sheets of one name (34, never corrected).

import Foundation
import XLCore
import XLPackage

extension RepairRun {
    static let worksheetType =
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
        // which of several relationships with one `Id` is meant is not guessed
        for entry in context.sheets.entries where entry.part == nil {
            guard let id = entry.relationshipId, graph.relationship(from: main, id: id) == nil,
                graph.hasRelationship(from: main, id: id)
            else { continue }
            found.leave(code, .ambiguous, [place(of: entry)])
        }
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
        // a sheet under another type may be the one as well
        let isOnly = try search.parts(like: .worksheet, besides: owned).parts == orphans
        guard isOnly, lost.count == 1, orphans.count == 1, let part = orphans.first, let rels,
            !part.rawValue.contains(" "), let id = entry.relationshipId,
            let link = try sheetLink(to: part, from: entry, id: id, main: main, rels: rels),
            let better = context.restoring(part, at: position, id: Self.newID(link) ?? id, in: package)
        else {
            let isNone = isOnly && orphans.isEmpty
            let reason: ContentLeftover.Reason = isNone || rels == nil ? .notSupported : .ambiguous
            found.leave(code, reason, lost.map { place(of: context.sheets.entries[$0]) })
            return answered
        }
        found.add(
            RepairDraft(
                kind: .lostSheetLink, place: place(of: entry), loss: .noticeable, edits: link))
        use(better)
        return answered
    }

    /// nil: which relationship is meant is not sure.
    private func sheetLink(
        to part: PartName, from entry: SheetEntry, id: String, main: PartName, rels: PartName
    ) throws -> [ContentEdit]? {
        let graph = context.graph
        let target = Self.target(of: part, from: main)
        guard PartName.resolve(target: target, from: main) == part else { return nil }
        let free = graph.relationships(from: main).filter { $0.target == .part(part) }
        if let relationship = graph.relationship(from: main, id: id) {
            // its target is not there; a second link to the part would leave two owners
            guard free.isEmpty, relationship.kind == .worksheet,
                let element = try relationships(in: rels).first(where: { $0.id == id })
            else { return nil }
            return [
                ContentEdit(
                    part: rels, site: .node(element.site), operation: .setAttribute(XMLName(nil, "Target"), target))
            ]
        }
        if let link = free.first {
            guard free.count == 1, link.kind == .worksheet else { return nil }
            if link.id.isEmpty || graph.relationship(from: main, id: link.id) == nil {
                return try takeName(id, for: part, instead: link.id, main: main, rels: rels)
            }
            guard let site = try sheetElement(entry, id: id, in: main) else { return nil }
            return [
                ContentEdit(
                    part: main, site: .node(site),
                    operation: .setAttribute(XMLName(.officeRelationships, "id"), link.id))
            ]
        }
        let elements = RelationshipPass()
        let worksheet = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
        // under a root of another namespace it would be no relationship
        guard try read(rels, elements), elements.isList,
            let element = SmallElement(
                XMLName(.packageRelationships, "Relationship"),
                [
                    .init(XMLName(nil, "Id"), id), .init(XMLName(nil, "Type"), worksheet),
                    .init(XMLName(nil, "Target"), target),
                ])
        else { return nil }
        return [ContentEdit(part: rels, site: .node([]), operation: .insert(element, before: elements.childrenOfRoot))]
    }

    /// The relationship to the sheet has no `Id`, or one that others have too: it gets the one the sheet asks for. The
    /// old one may not be named anywhere, and the new one only by the sheet.
    private func takeName(
        _ id: String, for part: PartName, instead old: String, main: PartName, rels: PartName
    ) throws -> [ContentEdit]? {
        guard let mentions = try mentions(in: main), mentions[old] == nil, mentions[id] == 1 else { return nil }
        let own = try relationships(in: rels).filter { element in
            element.id == old && !element.isExternal
                && PartName.resolve(target: element.target, from: main).asciiLowercased == part.asciiLowercased
        }
        guard own.count == 1, let element = own.first else { return nil }
        return [ContentEdit(part: rels, site: .node(element.site), operation: .setAttribute(XMLName(nil, "Id"), id))]
    }

    /// The `Id` the sheet itself will name from now on; nil: the one it names already.
    private static func newID(_ edits: [ContentEdit]) -> String? {
        edits.lazy.compactMap { edit -> String? in
            guard case .setAttribute(XMLName(.officeRelationships, "id"), let value) = edit.operation else {
                return nil
            }
            return value
        }.first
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

    // MARK: 32

    /// 32: a link that leads nowhere goes away, with the declaration of its target: to a theme, to custom XML, to the
    /// properties of the document. Any other one is a leftover.
    private mutating func repairLostTargets(except answered: Set<String>) throws {
        let main = context.format.mainPart
        let broken = context.graph.brokenRelationships.filter { !($0.source == main && answered.contains($0.id)) }
        guard !broken.isEmpty else { return }
        var removals: ArraySlice<[ContentEdit]?> = []
        do {
            removals = try ContentPackageEdits(package, context: context)
                .removal(of: broken.filter { Self.lostKind(of: $0) != nil })[...]
        } catch {
            // what cannot be read cannot be corrected: a leftover for each
            if case .io = error { throw error }
        }
        for relationship in broken {
            let rels = relationship.source?.relationshipsPart ?? .rootRelationships
            let place = ContentPlace.part(context.index.entry(for: rels)?.part ?? rels)
            guard let kind = Self.lostKind(of: relationship) else {
                found.leave(Self.brokenLink, .notSupported, [place])
                continue
            }
            let edits = removals.popFirst() ?? nil
            if let reason = try search.reason(for: relationship) {
                // properties alone are no cause, but they are data like any other
                if kind == .propertiesLost {
                    lostProperties.append((place, nil, reason))
                } else {
                    found.leave(Self.brokenLink, reason, [place])
                }
                continue
            }
            if kind == .propertiesLost {
                lostProperties.append((place, edits, .ambiguous))
            } else if let edits {
                found.add(RepairDraft(kind: kind, place: place, loss: .alreadyLost, edits: edits))
            } else {
                found.leave(Self.brokenLink, .ambiguous, [place])
            }
        }
    }

    static let brokenLink = FindingCode(rawValue: "A-01.brokenRelationship")

    private static func lostKind(of relationship: Relationship) -> FixKind? {
        switch relationship.kind.rawValue {
        case "theme": .themeLost
        case "customXml": .customPartLost
        case let kind: kindsAboutFile.contains(kind) ? .propertiesLost : nil
        }
    }

    /// No rule calls lost properties a cause, so alone they are no reason to repair. But no copy is written with a lost
    /// link in it: they go away with the first other repair, and nothing is lost by it.
    mutating func repairLostProperties() {
        guard !found.drafts.isEmpty else { return }
        for (place, edits, reason) in lostProperties {
            if let edits {
                found.add(RepairDraft(kind: .propertiesLost, place: place, loss: .none, edits: edits))
            } else {
                found.leave(Self.brokenLink, reason, [place])
            }
        }
    }

    func relationships(in part: PartName) throws -> [RelationshipPass.Element] {
        let pass = RelationshipPass()
        return try read(part, pass) ? pass.elements : []
    }
}

final class RelationshipPass: RepairPass {
    struct Element {
        let id: String
        let type: String
        let target: String
        let isExternal: Bool
        let site: [NodeStep]
    }

    private static let shared = RepairNames([
        "rel:Relationships", "rel:Relationship", "@Id", "@Type", "@Target", "@TargetMode",
    ])
    private(set) var elements: [Element] = []
    private(set) var childrenOfRoot = 0
    /// The root is what it has to be.
    private(set) var isList = false

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 1, key == "rel:Relationship", let site = site() {
            elements.append(
                Element(
                    id: element.text(names.id("@Id")) ?? "", type: element.text(names.id("@Type")) ?? "",
                    target: element.text(names.id("@Target")) ?? "",
                    isExternal: element.text(names.id("@TargetMode")) == "External", site: site))
        }
        return .proceed
    }

    override func closed(_ key: String, depth: Int) {
        guard depth == 0 else { return }
        childrenOfRoot = childCount
        isList = key == "rel:Relationships"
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
