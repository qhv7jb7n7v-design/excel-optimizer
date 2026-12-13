/// Exact duplicates: two parts are in one group exactly when the SHA-256 of their unpacked bytes agree
/// (techcard A-03, 2.7). Orphans and thumbnails are never in a group.
enum ImageDuplicates {
    /// Fills `sameBytesAs` of the orphans and returns the groups with their findings. `images` is sorted by part.
    static func mark(
        _ images: inout [ImageInfo], thumbnails: Set<PartName>, findings factory: FindingFactory
    ) -> (groups: [DuplicateGroup], findings: [Finding]) {
        var byHash: [String: [ImageInfo]] = [:]
        for image in images where !image.isOrphan && !thumbnails.contains(image.part) {
            if case .value(let hash) = image.sha256 { byHash[hash, default: []].append(image) }
        }
        var groups: [DuplicateGroup] = []
        var findings: [Finding] = []
        // `images` is sorted, so each group is too, and the first parts order the groups
        for (hash, members) in byHash.sorted(by: {
            ($0.value.first?.part.rawValue ?? "") < ($1.value.first?.part.rawValue ?? "")
        })
        where members.count >= 2 {
            let footprints = members.map(\.footprint)
            let redundant = footprints.reduce(0, +) - (footprints.max() ?? 0)
            let parts = members.map(\.part)
            groups.append(
                DuplicateGroup(
                    sha256: hash, parts: parts, redundantFootprint: redundant,
                    sameContentType: Set(members.map(\.contentType)).count == 1,
                    involvesSvgPair: members.contains { member in
                        member.usages.contains { $0.kind == .svgPrimary || $0.kind == .svgFallback }
                    }))
            findings.append(
                factory.finding(
                    "exactDuplicates", .info,
                    arguments: [.integer(Int64(parts.count)), .byteCount(redundant)],
                    subjects: parts.map { .part($0) }))
        }
        for index in images.indices where images[index].isOrphan {
            guard case .value(let hash) = images[index].sha256, let twin = byHash[hash]?.first?.part else { continue }
            images[index].sameBytesAs = twin
            findings.append(
                factory.finding(
                    "sameBytesAsOrphan", .info, arguments: [.part(images[index].part), .part(twin)],
                    subjects: [.part(images[index].part)]))
        }
        return (groups, findings)
    }
}
