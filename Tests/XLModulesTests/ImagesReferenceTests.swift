import Crypto
import Foundation
import Testing

@testable import XLModules

// Design 1.6 §2.4: the A-03 report against the reference expectations, row by row. A key without a mapping fails.

private let rowKeys: Set<String> = [
    "images", "findings", "groups", "external", "externalKinds", "svgPair", "maxPeakMB", "sameAs",
]
private let imageKeys: Set<String> = [
    "sha256", "format", "contentFormat", "pixels", "ppi", "dpi", "usages", "owner", "role", "sameBytesAs",
    "vectorFrameMM",
]

private func usageKey(_ usage: ImageUsage) -> String {
    "\(usage.kind.rawValue):\(usage.sizeSource.rawValue)" + (usage.countedByRelationshipOnly ? ":byRelationship" : "")
}

private func fullDigest(_ text: SensitiveText) -> String {
    SHA256.hash(data: Data(text.value.utf8)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func ownerKey(_ owner: PartOwner, _ context: AnalysisContext) -> String {
    switch owner {
    case .workbook: "workbook"
    case .sharedBetweenSheets: "shared"
    case .unreachable: "orphan"
    case .sheet(let part):
        "sheet:" + (context.sheets.entries.first { $0.part == part }.flatMap(sheetName) ?? part.rawValue)
    }
}

/// What a Strict copy must share with its Transitional twin.
private func facts(_ report: ImagesReport) -> [String] {
    report.images.map {
        "\($0.part.rawValue) \($0.sha256) \($0.pixelSize) \($0.effectivePPI) \($0.usages.map(usageKey).sorted())"
    }
}

@Suite struct ImagesReferenceTests {
    @Test func reportsMatchTheReference() async throws {
        let rows = try expectations("A-03")
        #expect(rows.count == 17)
        for (fixture, row) in rows {
            let label: Comment = "\(fixture)"
            #expect(Set((row.object ?? [:]).keys).isSubset(of: rowKeys), label)
            let analyzed = try await analyze(Fixtures.url("A-03/\(fixture)"), with: ImagesAnalyzer())
            guard let output = analyzed.output, let context = analyzed.gate.context else {
                #expect(row["findings"]?.strings == ["formatRejected"], label)
                #expect(analyzed.gate.findings.contains { $0.code.rawValue == "F-01.formatRejected" }, label)
                continue
            }
            try compare(fixture, row, output.report, findingNames(output.findings, of: "A-03"), context)
            if let twin = row["sameAs"]?.string {
                let other = try await analyze(Fixtures.url("A-03/\(twin)"), with: ImagesAnalyzer())
                #expect(facts(output.report) == other.output.map { facts($0.report) }, label)
            }
        }
    }

    private func compare(
        _ fixture: String, _ row: JSONValue, _ report: ImagesReport, _ codes: [String], _ context: AnalysisContext
    ) throws {
        let label: Comment = "\(fixture)"
        #expect(codes == (row["findings"]?.strings ?? []), label)
        let images = try #require(row["images"]?.object, label)
        #expect(report.images.map(\.part.rawValue) == images.keys.sorted(), label)
        for image in report.images {
            let want = try #require(images[image.part.rawValue]?.object, label)
            let site: Comment = "\(fixture) \(image.part.rawValue)"
            #expect(Set(want.keys).isSubset(of: imageKeys), site)
            for (key, value) in want {
                switch key {
                case "sha256": #expect(image.sha256 == .value(value.string ?? ""), site)
                case "format": #expect(image.formatBySignature.rawValue == value.string, site)
                case "contentFormat": #expect(image.formatByContentType?.rawValue == value.string, site)
                case "pixels":
                    if let pixels = value.array?.compactMap(\.int), pixels.count == 2 {
                        #expect(image.pixelSize == .value(PixelSize(width: pixels[0], height: pixels[1])), site)
                    } else if image.formatBySignature == .svg || image.formatBySignature == .emf {
                        #expect(image.pixelSize == .absent, site)
                    } else {
                        #expect(image.pixelSize == .unavailable(.malformed), site)
                    }
                case "ppi":
                    if let ppi = value.double {
                        #expect(image.effectivePPI == .value(Fixed1(rounding: ppi)), site)
                    } else if case .value = image.effectivePPI {
                        Issue.record("\(site): unexpected ppi \(image.effectivePPI)")
                    }
                case "dpi":
                    let dpi = value.array?.compactMap(\.double) ?? []
                    #expect(image.dpi.map { [$0.x, $0.y] } == dpi.map { Fixed1(rounding: $0) }, site)
                case "usages": #expect(image.usages.map(usageKey).sorted() == value.strings, site)
                case "owner": #expect(ownerKey(image.owner, context) == value.string, site)
                case "role":
                    #expect((value.string == "thumbnail") == image.usages.contains { $0.kind == .thumbnail }, site)
                case "sameBytesAs": #expect(image.sameBytesAs?.rawValue == value.string, site)
                case "vectorFrameMM": #expect(image.vectorFrameMM == .unavailable(.notInThisVersion), site)
                default: Issue.record("\(site): no mapping for \(key)")
                }
            }
        }
        let groups = row["groups"]?.array?.map { $0.strings ?? [] } ?? []
        #expect(report.duplicateGroups.map { $0.parts.map(\.rawValue) } == groups, label)
        #expect(report.externalImages.map { fullDigest($0.target) }.sorted() == row["external"]?.strings, label)
        if let kinds = row["externalKinds"]?.strings {
            #expect(report.externalImages.flatMap(\.kinds).map(\.rawValue).sorted() == kinds, label)
        }
        if let pair = row["svgPair"]?.bool {
            #expect(report.duplicateGroups.contains(where: \.involvesSvgPair) == pair, label)
        }
    }

    @Test func imageFootprintsStayWithinTheMediaCategory() async throws {
        for url in try Fixtures.files("A-03") {
            let analyzed = try await analyze(url, with: ImagesAnalyzer())
            guard let images = analyzed.output?.report.images else { continue }
            let weight = try #require(try await analyze(url, with: WeightMapAnalyzer()).output)
            let media = weight.report.categories.filter { $0.category == .media }.map(\.footprint).reduce(0, +)
            let thumbnails = images.filter { $0.usages.contains { $0.kind == .thumbnail } && $0.usages.count == 1 }
            let total = images.map(\.footprint).reduce(0, +) - thumbnails.map(\.footprint).reduce(0, +)
            #expect(total <= media, "\(url.lastPathComponent)")
        }
    }
}
