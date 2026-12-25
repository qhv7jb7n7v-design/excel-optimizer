// Causes in drawings: an anchor with nothing in it (5), and a group whose properties are in a foreign namespace (27).

import XLCore
import XLPackage

extension RepairRun {
    /// - Parameter sheet: nil: no sheet shows the drawing.
    mutating func repairDrawing(_ part: PartName, on sheet: PartName?) throws {
        let taken = take(["emptyAnchor", "shapeGroup"], of: part)
        guard !taken.isEmpty else { return }
        let pass = DrawingPass(part: part, place: sheet.map { place(of: $0) } ?? .part(part))
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        found.add(pass.drafts)
        for (rule, place) in pass.leftovers { found.leave(.opening(rule), .ambiguous, [place]) }
        settle(taken, seen: pass.seen)
    }
}

private final class DrawingPass: RepairPass {
    private static let anchors = ["xdr:twoCellAnchor", "xdr:oneCellAnchor", "xdr:absoluteAnchor"]
    private static let fillers = ["xdr:from", "xdr:to", "xdr:ext", "xdr:pos", "xdr:clientData"]
    private static let shared = RepairNames(
        ["xdr:wsDr"] + anchors + fillers
            + ["xdr:grpSp", "xdr:nvGrpSpPr", "a:grpSpPr", "a:nvGrpSpPr", "a:cNvPr", "a:cNvGrpSpPr"])
    /// As the root of a drawing declares it (ECMA-376 Part 1, 20.5).
    private static let namespace = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"

    private struct Group {
        let depth: Int
        var edits: [ContentEdit] = []
        /// Has something we cannot correct.
        var isUnclear = false
    }

    private let part: PartName
    private let place: ContentPlace
    private var isAnchorEmpty = true
    private var isAnchor = false
    private var groups: [Group] = []

    private(set) var drafts: [RepairDraft] = []
    private(set) var leftovers: [(rule: String, place: ContentPlace)] = []
    private(set) var seen: [String: Int] = [:]

    init(part: PartName, place: ContentPlace) {
        self.part = part
        self.place = place
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        let depth = element.depth
        if depth == 1 {
            isAnchor = Self.anchors.contains(key)
            isAnchorEmpty = true
        }
        guard isAnchor else { return .proceed }
        if depth == 2, !Self.fillers.contains(key) { isAnchorEmpty = false }
        if let group = groups.last { check(key, depth: depth, in: group) }
        if key == "xdr:grpSp" { groups.append(Group(depth: depth)) }
        return .proceed
    }

    private func check(_ key: String, depth: Int, in group: Group) {
        let isChild = depth == group.depth + 1 && (key == "a:grpSpPr" || key == "a:nvGrpSpPr")
        let head = self.key(at: depth - 1)
        let isInHead =
            depth == group.depth + 2 && (head == "xdr:nvGrpSpPr" || head == "a:nvGrpSpPr")
            && (key == "a:cNvPr" || key == "a:cNvGrpSpPr")
        guard isChild || isInHead else { return }
        guard let site = site() else {
            groups[groups.count - 1].isUnclear = true
            return
        }
        groups[groups.count - 1].edits.append(
            ContentEdit(part: part, site: .node(site), operation: .setNamespace(Self.namespace)))
    }

    override func closed(_ key: String, depth: Int) {
        if let group = groups.last, group.depth == depth {
            groups.removeLast()
            if group.isUnclear {
                count("shapeGroup")
                leftovers.append(("shapeGroup", place))
            } else if !group.edits.isEmpty {
                count("shapeGroup")
                drafts.append(RepairDraft(kind: .shapeGroup, place: place, loss: .none, edits: group.edits))
            }
        }
        guard depth == 1, isAnchor else { return }
        isAnchor = false
        guard isAnchorEmpty else { return }
        count("emptyAnchor")
        guard let site = site() else { return leftovers.append(("emptyAnchor", place)) }
        drafts.append(
            RepairDraft(
                kind: .emptyAnchor, place: place, loss: .alreadyLost,
                edits: [ContentEdit(part: part, site: .node(site), operation: .remove)]))
    }

    private func count(_ rule: String) { seen[rule, default: 0] += 1 }
}
