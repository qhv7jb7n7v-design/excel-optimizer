/// A-03: which pictures the workbook holds, what they weigh, where they are used, which are copies and
/// which are larger than their place needs. Reads only; external targets are never opened.
public struct ImagesAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-03")
    private let maxReferences: Kept  // of all parts together

    public init() {
        self.init(maxReferences: KeptLimits.allImageReferences)
    }

    init(maxReferences: Kept) {
        self.maxReferences = maxReferences
    }

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<ImagesReport> {
        var run = ImagesRun(
            package: package, context: context, factory: FindingFactory(module: id), maxReferences: maxReferences)
        return try await run.output()
    }
}

/// The state of one analysis.
private struct ImagesRun {
    private static let imageKinds: Set<RelationshipKind> = [
        RelationshipKind(rawValue: "image"), RelationshipKind(rawValue: "ms:hdphoto"),
    ]
    private static let thumbnailKind = RelationshipKind(rawValue: "pkg:metadata/thumbnail")
    private static let vmlKind = RelationshipKind(rawValue: "vmlDrawing")
    private static let headerShapeIDs: Set<String> = Set(
        ["", "EVEN", "FIRST"].flatMap { suffix in ["LH", "CH", "RH", "LF", "CF", "RF"].map { $0 + suffix } })
    private static let root = PartName(rawValue: "/")

    /// One part that may refer to pictures, with its relationships by id (the first of repeated ids).
    private struct Source: Sendable {
        let part: PartName
        let kind: ImageSourceKind
        let relationships: [Relationship]
        let imageIds: [String]
        /// False for a sheet read only to tell which VML is its header and footer.
        let reportsReferences: Bool

        var isBinary: Bool { part.rawValue.lowercased().hasSuffix(".bin") }
    }

    private enum Outcome: Sendable {
        case scanned(ImageScan)
        case notRead  // binary or unreadable: the relationships are all there is to know
    }

    private struct ExternalKey: Hashable {
        let source: PartName
        let id: [UInt8]

        init(source: PartName, id: String) {
            self.source = source
            self.id = Array(id.utf8)
        }
    }

    let package: any ReadOnlyPackage
    let context: AnalysisContext
    let factory: FindingFactory
    let maxReferences: Kept

    private var findings: [Finding] = []
    private var images: [ImageInfo] = []
    private var indexOfImage: [PartName: Int] = [:]
    private var external: [(source: PartName, id: String, target: String, kinds: [ImageUsageKind])] = []
    private var indexOfExternal: [ExternalKey: Int] = [:]
    private var thumbnails: [PartName: (source: PartName, id: String)] = [:]
    private var linked: Set<PartName> = []

    init(package: any ReadOnlyPackage, context: AnalysisContext, factory: FindingFactory, maxReferences: Kept) {
        self.maxReferences = maxReferences
        self.package = package
        self.context = context
        self.factory = factory
    }

    mutating func output() async throws -> AnalyzerOutput<ImagesReport> {
        for unreadable in context.graph.unreadableRelationshipParts {
            findings.append(unparsed(unreadable.part))
        }
        try collectRelationships()
        try await examineParts()
        for (part, origin) in thumbnails.sorted(by: { $0.key < $1.key }) {
            add(usage(.thumbnail, origin.source, origin.id), to: part)
        }
        try await collectUsages()
        for reference in external {
            findings.append(relationshipFinding("externalImage", .info, reference.source, reference.id))
        }
        judgeResolution()
        let thumbnailOnly = Set(thumbnails.keys).subtracting(linked)
        let duplicates = ImageDuplicates.mark(&images, thumbnails: thumbnailOnly, findings: factory)
        findings += duplicates.findings

        let externalImages = external.map {
            ExternalImageRef(
                sourcePart: $0.source, relationshipId: $0.id,
                target: SensitiveText(value: $0.target, sensitivity: .address), kinds: $0.kinds)
        }
        return AnalyzerOutput(
            report: ImagesReport(images: images, externalImages: externalImages, duplicateGroups: duplicates.groups),
            findings: findings)
    }

    // MARK: the set of pictures

    private mutating func collectRelationships() throws {
        for relationship in context.graph.relationships {
            try Task.checkCancellation()
            let isImage = Self.imageKinds.contains(relationship.kind)
            let isLive = relationship.source.map { context.graph.isReachable($0) } ?? true
            switch relationship.target {
            case .external(let target):
                guard isImage else { continue }
                let key = ExternalKey(source: relationship.source ?? Self.root, id: relationship.id)
                guard indexOfExternal[key] == nil else { continue }
                indexOfExternal[key] = external.count
                external.append((relationship.source ?? Self.root, relationship.id, target, []))
            case .part(let target):
                guard isLive else { continue }
                if isImage {
                    linked.insert(target)
                } else if relationship.kind == Self.thumbnailKind {
                    thumbnails[target] = (relationship.source ?? Self.root, relationship.id)
                }
            case .missingPart, .fragment:
                continue
            }
        }
    }

    private mutating func examineParts() async throws {
        let package = self.package
        let context = self.context
        let factory = self.factory
        let width = context.limits.maxConcurrentPartReads
        let listed = linked.union(thumbnails.keys)
        let orphans = Set(context.graph.orphans)

        // an orphan is a picture by its content type or by its first bytes; SVG has no signature to trust
        let unlisted = orphans.subtracting(listed).filter { $0.relationshipsSource == nil }.sorted()
        let strays = try await forEachPart(unlisted, width: width) { part -> PartName? in
            let type = context.graph.contentTypes.contentType(of: part)
            if type?.lowercased().hasPrefix("image/") == true { return part }
            let format = ImageSignature.format(of: try ImagePartReader.head(part, of: package))
            return format == .unknown || format == .svg ? nil : part
        }

        let candidates = listed.union(strays.compactMap { $0 }).sorted()
        let examined = try await forEachPart(candidates, width: width) { part in
            let type = context.graph.contentTypes.contentType(of: part)
            let facts = try ImagePartFacts.examine(
                part, contentType: type, package: package, findings: factory)
            return (part, type, facts)
        }
        for (part, type, facts) in examined {
            guard let entry = context.index.entry(for: part) else { continue }
            let isOrphan = orphans.contains(part)
            indexOfImage[part] = images.count
            images.append(
                ImageInfo(
                    part: part, contentType: type.map(XMLValues.clipped), formatBySignature: facts.formatBySignature,
                    formatByContentType: facts.formatByContentType, compressedSize: entry.compressedSize,
                    uncompressedSize: entry.uncompressedSize, footprint: entry.footprint, sha256: facts.sha256,
                    pixelSize: facts.pixelSize, vectorFrameMM: facts.vectorFrameMM, dpi: facts.dpi,
                    owner: isOrphan ? .unreachable : context.ownership.owner(of: part), isOrphan: isOrphan,
                    sameBytesAs: nil, usages: [], effectivePPI: .absent))
            findings += facts.findings
        }
    }

    // MARK: usages

    private func sources() throws -> [Source] {
        var bySource: [PartName: [Relationship]] = [:]
        for relationship in context.graph.relationships {
            guard let source = relationship.source else { continue }
            bySource[source, default: []].append(relationship)
        }
        var withPictures: Set<PartName> = []
        for (part, relationships) in bySource where relationships.contains(where: { Self.imageKinds.contains($0.kind) })
        {
            withPictures.insert(part)
        }
        return try bySource.keys.sorted().compactMap { part in
            try Task.checkCancellation()
            var seen: Set<[UInt8]> = []
            let relationships = (bySource[part] ?? []).filter { seen.insert(Array($0.id.utf8)).inserted }
            let kind = sourceKind(part)
            let imageIds = relationships.filter { Self.imageKinds.contains($0.kind) }.map(\.id)
            let reports = !imageIds.isEmpty || kind == .drawing || kind == .chart || kind == .vml
            // decision D-14: a sheet is read for its pictures, or to find the header VML that has some
            let readsHeader =
                kind == .sheet
                && relationships.contains { relationship in
                    guard relationship.kind == Self.vmlKind, case .part(let target) = relationship.target else {
                        return false
                    }
                    return withPictures.contains(target)
                }
            guard reports || readsHeader else { return nil }
            return Source(
                part: part, kind: kind, relationships: relationships, imageIds: imageIds, reportsReferences: reports)
        }
    }

    private func sourceKind(_ part: PartName) -> ImageSourceKind {
        let incoming = context.graph.incoming(to: part).map(\.kind.rawValue)
        let type = context.graph.contentTypes.contentType(of: part)?.lowercased() ?? ""
        let name = part.rawValue.lowercased()
        if context.graph.incoming(to: part).contains(where: \.kind.isSheet) { return .sheet }
        if incoming.contains("drawing") { return .drawing }
        if incoming.contains("chart") || incoming.contains("chartUserShapes") { return .chart }
        if incoming.contains("vmlDrawing") || name.hasSuffix(".vml") { return .vml }
        if name.contains("richvaluerel") { return .richValueRel }
        return type.contains("drawing+xml") ? .drawing : .other
    }

    private mutating func collectUsages() async throws {
        let all = try sources()
        let package = self.package
        let limits = context.limits
        let factory = self.factory
        let width = max(limits.maxConcurrentPartReads, 1)
        var scanned: [(source: Source, outcome: Outcome)] = []
        var total = Kept()
        var isFull = false

        // in batches: what is over the total limit is dropped before more is read
        var start = 0
        while start < all.count {
            let batch = Array(all[start..<min(start + width, all.count)])
            start += batch.count
            let wasFull = isFull
            let results = try await forEachPart(batch, width: width) { source -> (Outcome, Finding?) in
                if source.isBinary { return (.notRead, nil) }
                if wasFull { return (.notRead, factory.partUnreadable(source.part, reason: .limitExceeded)) }
                return try Self.scan(source, of: package, limits: limits, findings: factory)
            }
            for (source, result) in zip(batch, results) {
                var (outcome, finding) = result
                if case .scanned(let scan) = outcome {
                    total.add(scan.kept)
                    isFull = isFull || total.exceeds(maxReferences)
                }
                // the cut is at one part, whatever the width of the batch: all after it are not read
                if isFull, !source.isBinary {
                    (outcome, finding) = (.notRead, factory.partUnreadable(source.part, reason: .limitExceeded))
                }
                if let finding { findings.append(finding) }
                scanned.append((source, outcome))
            }
        }

        var headerVML: Set<PartName> = []
        var binaryVML: Set<PartName> = []
        for (source, outcome) in scanned {
            try Task.checkCancellation()
            let ids: Set<[UInt8]>
            if case .scanned(let scan) = outcome { ids = scan.headerFooterIds } else { ids = [] }
            for relationship in source.relationships {
                guard case .part(let target) = relationship.target else { continue }
                if !ids.isEmpty, ids.contains(Array(relationship.id.utf8)) { headerVML.insert(target) }
                if source.isBinary, relationship.kind == Self.vmlKind { binaryVML.insert(target) }
            }
        }
        for (source, outcome) in scanned where source.reportsReferences {
            try record(
                source, outcome, isHeader: headerVML.contains(source.part),
                isBinaryHeader: binaryVML.contains(source.part))
        }
    }

    private static func scan(
        _ source: Source, of package: any ReadOnlyPackage, limits: ReadLimits, findings factory: FindingFactory
    ) throws -> (Outcome, Finding?) {
        let handler = ImageUsageScanner(
            kind: source.kind, imageIds: source.imageIds, allIds: source.relationships.map(\.id))
        do {
            let stream = try package.stream(source.part)
            _ = try readXML(stream, vocabulary: ImageUsageScanner.vocabulary, limits: limits, handler: handler)
        } catch let error as PartReadError {
            switch error {
            case .xml, .dtdForbidden:
                return (
                    .notRead,
                    factory.finding(
                        "unparsedSource", .warning, arguments: [.part(source.part)], subjects: [.part(source.part)])
                )
            case .missing, .limitExceeded, .crcMismatch, .sizeMismatch, .inflate, .io:
                return (.notRead, factory.partUnreadable(source.part, error))
            }
        }
        let scan = handler.result()
        if scan.isOverLimit { return (.notRead, factory.partUnreadable(source.part, reason: .limitExceeded)) }
        return (.scanned(scan), nil)
    }

    private mutating func record(_ source: Source, _ outcome: Outcome, isHeader: Bool, isBinaryHeader: Bool) throws {
        var byId: [[UInt8]: Relationship] = [:]
        for relationship in source.relationships { byId[Array(relationship.id.utf8)] = relationship }
        var used: Set<[UInt8]> = []

        if case .scanned(let scan) = outcome {
            for reference in scan.references {
                try Task.checkCancellation()
                guard let relationship = byId[Array(reference.relationshipId.utf8)] else { continue }
                var kind = reference.kind
                if kind == .vmlShape,
                    isHeader || (isBinaryHeader && Self.headerShapeIDs.contains(reference.shapeID))
                {
                    kind = .headerFooter
                }
                used.insert(Array(relationship.id.utf8))
                switch relationship.target {
                case .external:
                    addExternal(kind, source.part, relationship.id)
                case .part(let target):
                    add(
                        ImageUsage(
                            kind: kind, sourcePart: source.part, relationshipId: relationship.id,
                            displaySizeEMU: reference.size, sizeSource: reference.sizeSource,
                            cropPer100k: reference.crop, countedByRelationshipOnly: false), to: target)
                case .missingPart, .fragment:
                    break
                }
            }
            for id in scan.brokenIds.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                let spelled = String(decoding: id, as: UTF8.self)
                findings.append(relationshipFinding("brokenImageReference", .warning, source.part, spelled))
            }
        }

        for relationship in source.relationships where Self.imageKinds.contains(relationship.kind) {
            let isUsed = used.contains(Array(relationship.id.utf8))
            let isMissing: Bool
            switch relationship.target {
            case .missingPart, .fragment: isMissing = true
            case .part, .external: isMissing = false
            }
            if case .notRead = outcome {
                let kind: ImageUsageKind = source.kind == .vml ? .vmlShape : .other
                switch relationship.target {
                case .external:
                    addExternal(kind, source.part, relationship.id)
                case .part(let target):
                    add(usage(kind, source.part, relationship.id, byRelationship: true), to: target)
                case .missingPart, .fragment:
                    findings.append(
                        relationshipFinding("brokenImageReference", .warning, source.part, relationship.id))
                }
            } else if isMissing, isUsed {
                findings.append(relationshipFinding("brokenImageReference", .warning, source.part, relationship.id))
            } else if !isUsed {
                findings.append(
                    relationshipFinding("unreferencedImageRelationship", .info, source.part, relationship.id))
            }
        }
    }

    private func usage(
        _ kind: ImageUsageKind, _ source: PartName, _ id: String, byRelationship: Bool = false
    ) -> ImageUsage {
        ImageUsage(
            kind: kind, sourcePart: source, relationshipId: id, displaySizeEMU: nil, sizeSource: .unknown,
            cropPer100k: nil, countedByRelationshipOnly: byRelationship)
    }

    private mutating func add(_ usage: ImageUsage, to part: PartName) {
        if let index = indexOfImage[part] { images[index].usages.append(usage) }
    }

    private mutating func addExternal(_ kind: ImageUsageKind, _ source: PartName, _ id: String) {
        if let index = indexOfExternal[ExternalKey(source: source, id: id)] { external[index].kinds.append(kind) }
    }

    // MARK: findings

    private mutating func judgeResolution() {
        for index in images.indices {
            let image = images[index]
            let resolution = DisplaySize.effectivePPI(pixels: image.pixelSize, usages: image.usages)
            images[index].effectivePPI = resolution.observed
            if let ppi = resolution.exact, ppi > DisplaySize.oversizedPPI,
                image.uncompressedSize > DisplaySize.oversizedBytes
            {
                findings.append(
                    factory.finding(
                        "oversizedResolution", .info, arguments: [.part(image.part)], subjects: [.part(image.part)]))
            }
        }
    }

    private func unparsed(_ part: PartName) -> Finding {
        factory.finding("unparsedSource", .warning, arguments: [.part(part)], subjects: [.part(part)])
    }

    private func relationshipFinding(_ name: String, _ severity: Severity, _ source: PartName, _ id: String) -> Finding
    {
        factory.finding(name, severity, arguments: [.part(source)], subjects: [.relationship(source: source, id: id)])
    }
}
