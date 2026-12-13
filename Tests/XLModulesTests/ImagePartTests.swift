import Darwin
import Testing

@testable import XLModules

// Design 1.6 T5: the facts read from the bytes of each image part against the A-03 reference.

private let partFindings: Set<String> = [
    "formatMismatch", "unreadableImageHeader", "hugePixelCount", "imageTooLarge", "uncompressedBitmap",
    "partUnreadable",
]

private let factory = FindingFactory(module: ModuleID(rawValue: "A-03"))

private struct Log: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func open(_ fixture: String) async throws -> (AnalysisContext, any ReadOnlyPackage)? {
    let gate = await preflight(Fixtures.url("A-03/\(fixture)"), limits: ReadLimits(), log: Log())
    guard let context = gate.context, let package = gate.package else { return nil }
    return (context, package)
}

private func examine(
    _ name: String, _ context: AnalysisContext, _ package: any ReadOnlyPackage
) throws -> ImagePartFacts {
    let part = PartName(rawValue: name)
    return try ImagePartFacts.examine(
        part, contentType: context.graph.contentTypes.contentType(of: part), package: package, findings: factory)
}

private func footprint() -> Int64 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return status == 0 ? Int64(info.ri_phys_footprint) : 0
}

@Suite struct ImagePartTests {
    @Test func partFactsMatchTheReference() async throws {
        var checked = 0
        for (fixture, expected) in try expectations("A-03") {
            guard let images = expected["images"]?.object, !images.isEmpty else { continue }
            let (context, package) = try #require(try await open(fixture), "\(fixture)")
            var codes: [String] = []
            for (part, want) in images {
                let facts = try examine(part, context, package)
                codes += findingNames(facts.findings, of: "A-03")
                checked += 1
                let label: Comment = "\(fixture) \(part)"
                #expect(facts.sha256 == .value(want["sha256"]?.string ?? ""), label)
                #expect(facts.formatBySignature.rawValue == want["format"]?.string, label)
                if let byType = want["contentFormat"]?.string {
                    #expect(facts.formatByContentType?.rawValue == byType, label)
                }
                if let pixels = want["pixels"]?.array?.compactMap(\.int) {
                    #expect(facts.pixelSize == .value(PixelSize(width: pixels[0], height: pixels[1])), label)
                } else if ImageSignature.rasterFormats.contains(facts.formatBySignature) {
                    #expect(facts.pixelSize == .unavailable(.malformed), label)
                } else {
                    #expect(facts.pixelSize == .absent, label)
                }
                if let dpi = want["dpi"]?.array?.compactMap(\.double) {
                    #expect(facts.dpi == DPI(x: Fixed1(rounding: dpi[0]), y: Fixed1(rounding: dpi[1])), label)
                }
                if want["vectorFrameMM"] != nil {
                    #expect(facts.vectorFrameMM == .unavailable(.notInThisVersion), label)
                }
            }
            let wanted = (expected["findings"]?.strings ?? []).filter(partFindings.contains)
            #expect(Set(codes) == Set(wanted), "\(fixture)")
        }
        #expect(checked > 20)
    }

    @Test func bombIsMeasuredWithoutAllocatingItsPixels() async throws {
        let (context, package) = try #require(try await open("neg_image_bomb.xlsx"))
        let before = footprint()
        let facts = try examine("/xl/media/image1.png", context, package)
        #expect(footprint() - before < 50 << 20)
        #expect(findingNames(facts.findings, of: "A-03") == ["hugePixelCount"])
    }

    private func synthetic(_ parts: [PackagePart]) async throws -> ImagePartFacts {
        try await withFile(zip(smallWorkbook() + parts), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: Log())
            let context = try #require(gate.context)
            let package = try #require(gate.package)
            return try examine("/xl/media/image1.png", context, package)
        }
    }

    @Test func damagedPartIsReportedAsUnreadable() async throws {
        var part = PackagePart("xl/media/image1.png", bytes: [0x89, 0x50, 0x4E, 0x47])
        part.crc = 1
        let facts = try await synthetic([part])
        #expect(facts.sha256 == .unavailable(.malformed))
        #expect(facts.pixelSize == .unavailable(.malformed))
        #expect(findingNames(facts.findings, of: "A-03") == ["partUnreadable"])
    }

    @Test func truncatedPictureHasAHashButNoSize() async throws {
        let facts = try await synthetic([
            PackagePart("xl/media/image1.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0])
        ])
        #expect(facts.pixelSize == .unavailable(.malformed))
        guard case .value(let hash) = facts.sha256 else {
            Issue.record("no hash")
            return
        }
        #expect(hash.count == 64)
    }

    @Test func overLimitIsImageTooLarge() async throws {
        var limits = ReadLimits()
        limits.maxPartUncompressedBytes = 4_096
        let parts = smallWorkbook() + [PackagePart("xl/media/image1.png", bytes: [UInt8](repeating: 0, count: 4_097))]
        try await withFile(zip(parts), extension: "xlsx") { url in
            let gate = await preflight(url, limits: limits, log: Log())
            let context = try #require(gate.context)
            let package = try #require(gate.package)
            let facts = try examine("/xl/media/image1.png", context, package)
            #expect(facts.sha256 == .unavailable(.limitExceeded))
            #expect(findingNames(facts.findings, of: "A-03") == ["imageTooLarge"])
        }
    }

    private func image(_ name: String, hash: String, footprint: Int64 = 10, orphan: Bool = false) -> ImageInfo {
        ImageInfo(
            part: PartName(rawValue: name), contentType: "image/png", formatBySignature: .png,
            formatByContentType: .png, compressedSize: footprint, uncompressedSize: footprint, footprint: footprint,
            sha256: .value(hash), pixelSize: .absent, vectorFrameMM: .absent, dpi: nil,
            owner: orphan ? .unreachable : .workbook, isOrphan: orphan, sameBytesAs: nil, usages: [],
            effectivePPI: .absent)
    }

    @Test func groupsLeaveOutOrphansAndThumbnails() {
        var images = [
            image("/a", hash: "1", footprint: 30), image("/b", hash: "1", footprint: 20),
            image("/c", hash: "1", orphan: true), image("/d", hash: "2"), image("/e", hash: "2"),
            image("/f", hash: "3"), image("/g", hash: "1"),
        ]
        let result = ImageDuplicates.mark(&images, thumbnails: [PartName(rawValue: "/e")], findings: factory)
        #expect(result.groups.map { $0.parts.map(\.rawValue) } == [["/a", "/b", "/g"]])
        #expect(result.groups.first?.redundantFootprint == 30)
        #expect(images[2].sameBytesAs == PartName(rawValue: "/a"))
        #expect(findingNames(result.findings, of: "A-03") == ["exactDuplicates", "sameBytesAsOrphan"])
    }
}
