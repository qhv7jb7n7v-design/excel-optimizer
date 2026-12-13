/// What the source of references is; it decides the kind of a usage (techcard A-03, 2.5).
enum ImageSourceKind: Sendable {
    case sheet, drawing, chart, vml, richValueRel, other
}

/// The references of one XML part to its relationships.
struct ImageScan: Sendable {
    struct Reference: Sendable {
        let relationshipId: String
        var kind: ImageUsageKind
        var size: SizeEMU?
        var sizeSource = DisplaySizeSource.unknown
        var crop: CropRect?
        var shapeID = ""  // upper case, of the enclosing `v:shape`
    }

    var references: [Reference] = []
    /// Ids that a picture names and the part's relationships do not have.
    var brokenIds: Set<[UInt8]> = []
    var headerFooterIds: Set<[UInt8]> = []  // of `legacyDrawingHF`
    /// The part names more pictures than the analyzer keeps.
    var isOverLimit = false

    /// What the scan holds; a reference shares the text of its relationship.
    var kept: Kept {
        Kept(
            items: references.count + brokenIds.count + headerFooterIds.count,
            bytes: brokenIds.reduce(0) { $0 + $1.count } + headerFooterIds.reduce(0) { $0 + $1.count })
    }
}

/// One generic pass over any part that refers to pictures: only attributes are looked at. A reference
/// repeated in `mc:Choice` and `mc:Fallback` of one `mc:AlternateContent` counts once.
final class ImageUsageScanner: XMLEventHandler {
    static let maxReferences = 200_000  // of one part: a repeated reference costs more memory than its bytes
    private static let maxBrokenIds = 1_000
    private static let maxIdBytes = 1_024

    private enum Tag: Int, CaseIterable {
        case blip, aBlipFill, xdrBlipFill, srcRect, tile, xfrm, aExt, xdrExt, spPr, grpSpPr, pic, sp, cxnSp, grpSp
        case twoCellAnchor, oneCellAnchor, absoluteAnchor
        case picture, objectPr, controlPr, legacyDrawingHF, sheetData, alternateContent
        case shape, imagedata, fill, svgBlip, imgLayer

        var name: XMLName {
            switch self {
            case .blip: XMLName(.drawingML, "blip")
            case .aBlipFill: XMLName(.drawingML, "blipFill")
            case .xdrBlipFill: XMLName(.spreadsheetDrawing, "blipFill")
            case .srcRect: XMLName(.drawingML, "srcRect")
            case .tile: XMLName(.drawingML, "tile")
            case .xfrm: XMLName(.drawingML, "xfrm")
            case .aExt: XMLName(.drawingML, "ext")
            case .xdrExt: XMLName(.spreadsheetDrawing, "ext")
            case .spPr: XMLName(.spreadsheetDrawing, "spPr")
            case .grpSpPr: XMLName(.spreadsheetDrawing, "grpSpPr")
            case .pic: XMLName(.spreadsheetDrawing, "pic")
            case .sp: XMLName(.spreadsheetDrawing, "sp")
            case .cxnSp: XMLName(.spreadsheetDrawing, "cxnSp")
            case .grpSp: XMLName(.spreadsheetDrawing, "grpSp")
            case .twoCellAnchor: XMLName(.spreadsheetDrawing, "twoCellAnchor")
            case .oneCellAnchor: XMLName(.spreadsheetDrawing, "oneCellAnchor")
            case .absoluteAnchor: XMLName(.spreadsheetDrawing, "absoluteAnchor")
            case .picture: XMLName(.spreadsheetML, "picture")
            case .objectPr: XMLName(.spreadsheetML, "objectPr")
            case .controlPr: XMLName(.spreadsheetML, "controlPr")
            case .legacyDrawingHF: XMLName(.spreadsheetML, "legacyDrawingHF")
            case .sheetData: XMLName(.spreadsheetML, "sheetData")
            case .alternateContent: XMLName(.markupCompatibility, "AlternateContent")
            case .shape: XMLName(.vml, "shape")
            case .imagedata: XMLName(.vml, "imagedata")
            case .fill: XMLName(.vml, "fill")
            case .svgBlip: XMLName(.svg2016, "svgBlip")
            case .imgLayer: XMLName(.drawing2010, "imgLayer")
            }
        }
    }

    /// Attributes of the relationships namespaces, `o:relid`, and `image` of `customUI`.
    private static let relationshipAttributes: [XMLName] =
        ["embed", "link", "id", "pict", "dm", "lo", "qs", "cs", "blip", "href", "topLeft", "bottomRight"]
        .map { XMLName(.officeRelationships, $0) } + [XMLName(.vmlOffice, "relid")]
    private static let plainImage = XMLName(nil, "image")
    private static let plainNames = ["id", "cx", "cy", "l", "t", "r", "b"].map { XMLName(nil, $0) }

    static let vocabulary = XMLVocabulary(
        Tag.allCases.map(\.name) + relationshipAttributes + [plainImage] + plainNames)

    private static let tags: [XMLNameID: Tag] = Dictionary(
        Tag.allCases.compactMap { tag in vocabulary.id(of: tag.name).map { ($0, tag) } },
        uniquingKeysWith: { first, _ in first })

    private final class Holder {
        var hasShapeProperties = false
        var hasTransform = false
        var hasExtent = false
        var size: SizeEMU?
    }

    private final class Anchor {
        let isTwoCell: Bool
        var hasExtent = false
        var size: SizeEMU?

        init(isTwoCell: Bool) {
            self.isTwoCell = isTwoCell
        }
    }

    private final class Fill {
        var crop: CropRect?
        var hasCrop = false
        var isCropInvalid = false
        var isTiled = false
    }

    private final class Blip {
        var hasSVG = false
    }

    private struct Frame {
        var tag: Tag?
        var holder: Holder?  // of pic, sp, cxnSp, grpSp
        var shapeProperties: Holder?  // of the first spPr and of its first xfrm
        var transform: Holder?
        var anchor: Anchor?
        var fill: Fill?
        var blip: Blip?
        var shapeID: String?
    }

    private struct Pending {
        var reference: ImageScan.Reference
        var holder: Holder?
        var anchor: Anchor?
        var fill: Fill?
        var blip: Blip?  // set for `a:blip` in a fill of a drawing: it may turn out to be the SVG fallback
        var hasDisplaySize = false
    }

    private struct Alternative {
        let depth: Int
        var taken: Set<[UInt8]> = []  // ids of the earlier branches
        var accepted: [Int] = []
        var branch: [Int] = []
    }

    private let kind: ImageSourceKind
    /// Ids of picture relationships: by their bytes, to the one spelling every reference shares.
    private let imageIds: [[UInt8]: String]
    private let allIds: Set<[UInt8]>
    private let attributeIDs: [(id: XMLNameID, isRelationship: Bool)]
    private var frames: [Frame] = []
    private var pending: [Pending] = []
    private var kept: [Int] = []  // references outside any `mc:AlternateContent`, and the merged ones
    private var alternatives: [Alternative] = []
    private var scan = ImageScan()

    init(kind: ImageSourceKind, imageIds: some Sequence<String>, allIds: some Sequence<String>) {
        self.kind = kind
        self.imageIds = Dictionary(imageIds.map { (Array($0.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        self.allIds = Set(allIds.map { Array($0.utf8) })
        var ids = Self.relationshipAttributes.compactMap { Self.vocabulary.id(of: $0) }.map { ($0, true) }
        if kind == .other, let id = Self.vocabulary.id(of: Self.plainImage) { ids.append((id, false)) }
        attributeIDs = ids
    }

    /// Call after the parse.
    func result() -> ImageScan {
        var result = scan
        result.references = kept.sorted().map { index in
            var item = pending[index]
            if item.blip?.hasSVG == true { item.reference.kind = .svgFallback }
            item.reference.crop = item.fill?.crop
            guard item.hasDisplaySize, item.fill?.isTiled != true, item.fill?.isCropInvalid != true else {
                return item.reference
            }
            if let size = item.holder?.size {
                item.reference.size = size
                item.reference.sizeSource = .shapeTransform
            } else if let anchor = item.anchor, !anchor.isTwoCell, let size = anchor.size {
                item.reference.size = size
                item.reference.sizeSource = .anchorExtent
            }
            return item.reference
        }
        return result
    }

    private func value(_ element: borrowing XMLStartElement, _ name: String) -> String? {
        Self.vocabulary.id(of: XMLName(nil, name)).flatMap { element.attribute($0) }
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let tag = element.name.flatMap { Self.tags[$0] }
        var frame = Frame(tag: tag)
        if let tag { open(tag, element, &frame) }
        frames.append(frame)
        if tag == .alternateContent { alternatives.append(Alternative(depth: element.depth)) }
        for attribute in attributeIDs {
            guard let value = element.attribute(attribute.id), !value.isEmpty,
                value.utf8.count <= Self.maxIdBytes
            else { continue }
            if tag == .legacyDrawingHF, attribute.isRelationship {
                scan.headerFooterIds.insert(Array(value.utf8))
                if scan.headerFooterIds.count > KeptLimits.headerFooterIds.items { scan.isOverLimit = true }
            }
            refer(to: value, isRelationship: attribute.isRelationship, from: tag)
        }
        if scan.isOverLimit { return .stop }
        return tag == .sheetData ? .skipChildren : .proceed
    }

    /// The roles of the element: which of the later children describe the size of a picture.
    private func open(_ tag: Tag, _ element: borrowing XMLStartElement, _ frame: inout Frame) {
        let parent = frames.last
        switch tag {
        case .pic, .sp, .cxnSp, .grpSp:
            frame.holder = Holder()
        case .twoCellAnchor, .oneCellAnchor, .absoluteAnchor:
            frame.anchor = Anchor(isTwoCell: tag == .twoCellAnchor)
        case .aBlipFill, .xdrBlipFill:
            frame.fill = Fill()
        case .spPr:
            if let holder = parent?.holder, !holder.hasShapeProperties {
                holder.hasShapeProperties = true
                frame.shapeProperties = holder
            }
        case .xfrm:
            if let holder = parent?.shapeProperties, !holder.hasTransform {
                holder.hasTransform = true
                frame.transform = holder
            }
        case .aExt, .xdrExt:
            if let holder = parent?.transform, !holder.hasExtent {
                holder.hasExtent = true
                holder.size = DisplaySize.extent(cx: value(element, "cx"), cy: value(element, "cy"))
            } else if let anchor = parent?.anchor, !anchor.hasExtent {
                anchor.hasExtent = true
                anchor.size = DisplaySize.extent(cx: value(element, "cx"), cy: value(element, "cy"))
            }
        case .srcRect:
            if let fill = parent?.fill, !fill.hasCrop {
                fill.hasCrop = true
                let sides = ["l", "t", "r", "b"].map { DisplaySize.percentage(value(element, $0)) }
                if let l = sides[0], let t = sides[1], let r = sides[2], let b = sides[3] {
                    if l != 0 || t != 0 || r != 0 || b != 0 { fill.crop = CropRect(l: l, t: t, r: r, b: b) }
                } else {
                    fill.isCropInvalid = true
                }
            }
        case .tile:
            parent?.fill?.isTiled = true
        case .blip:
            frame.blip = Blip()
        case .svgBlip:
            for open in frames { open.blip?.hasSVG = true }
        case .shape:
            frame.shapeID = (value(element, "id") ?? "").uppercased()
        case .grpSpPr, .picture, .objectPr, .controlPr, .legacyDrawingHF, .sheetData, .alternateContent,
            .imagedata, .fill, .imgLayer:
            break
        }
    }

    private func refer(to id: String, isRelationship: Bool, from tag: Tag?) {
        let bytes = Array(id.utf8)
        guard let id = imageIds[bytes] else {
            let namesPicture =
                switch tag {
                case .blip, .svgBlip, .imgLayer, .imagedata, .objectPr, .controlPr: true
                case .picture: kind == .sheet
                default: false
                }
            if isRelationship, namesPicture, !allIds.contains(bytes), scan.brokenIds.count < Self.maxBrokenIds {
                scan.brokenIds.insert(bytes)
            }
            return
        }
        guard pending.count < Self.maxReferences else {
            scan.isOverLimit = true
            return
        }
        let index = pending.count
        pending.append(describe(id, from: tag))
        if alternatives.isEmpty {
            kept.append(index)
        } else {
            alternatives[alternatives.count - 1].branch.append(index)
        }
    }

    private func describe(_ id: String, from tag: Tag?) -> Pending {
        var item = Pending(reference: ImageScan.Reference(relationshipId: id, kind: .other))
        switch kind {
        case .sheet:
            if tag == .picture { item.reference.kind = .sheetBackground }
            if tag == .objectPr || tag == .controlPr { item.reference.kind = .olePreview }
        case .chart:
            item.reference.kind = .chartFill
        case .vml:
            item.reference.kind = .vmlShape
            item.reference.shapeID = frames.last { $0.tag == .shape }?.shapeID ?? ""
        case .richValueRel:
            item.reference.kind = .inCellPicture
        case .drawing:
            if tag == .blip || tag == .svgBlip || tag == .imgLayer { describeInDrawing(&item, tag) }
        case .other:
            break
        }
        return item
    }

    private func describeInDrawing(_ item: inout Pending, _ tag: Tag?) {
        if tag == .imgLayer {
            item.reference.kind = .hdPhotoLayer
            return
        }
        guard let fillIndex = frames.lastIndex(where: { $0.fill != nil }) else { return }
        let holderIndex = frames[..<fillIndex].lastIndex { $0.holder != nil }
        let holder = holderIndex.flatMap { frames[$0].holder }
        let isPicture =
            holderIndex.map { frames[$0].tag == .pic } == true && fillIndex > 0 && frames[fillIndex - 1].tag == .pic
        item.fill = frames[fillIndex].fill
        item.reference.kind = isPicture ? .picture : .shapeFill
        if tag == .svgBlip {
            item.reference.kind = .svgPrimary
        } else {
            item.blip = frames.last?.blip
        }
        // group scaling is 0.4
        guard let holder, !frames.contains(where: { $0.tag == .grpSp || $0.tag == .grpSpPr }) else { return }
        item.holder = holder
        item.anchor = frames.lazy.compactMap(\.anchor).first
        item.hasDisplaySize = true
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        _ = frames.popLast()
        guard var current = alternatives.last else { return .proceed }
        if depth == current.depth + 1 {
            // one branch is over: the first branch that names an id wins (Choice before Fallback)
            let named = { (index: Int) in Array(self.pending[index].reference.relationshipId.utf8) }
            let fresh = current.branch.filter { !current.taken.contains(named($0)) }
            current.accepted += fresh
            current.taken.formUnion(current.branch.map(named))
            current.branch = []
            alternatives[alternatives.count - 1] = current
        } else if depth == current.depth {
            alternatives.removeLast()
            if alternatives.isEmpty {
                kept += current.accepted
            } else {
                alternatives[alternatives.count - 1].branch += current.accepted
            }
        }
        return .proceed
    }
}
