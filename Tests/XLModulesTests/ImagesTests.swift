import Darwin
import Foundation
import Testing

@testable import XLModules

// Design 1.6 T6: rules of the reference scan that no fixture shows, limits, and no network.

private let main = "http://schemas.openxmlformats.org/"
private let namespaces =
    "xmlns:xdr=\"\(main)drawingml/2006/spreadsheetDrawing\" xmlns:a=\"\(main)drawingml/2006/main\" "
    + "xmlns:r=\"\(main)officeDocument/2006/relationships\" "
    + "xmlns:mc=\"\(main)markup-compatibility/2006\""

private func scan(
    _ xml: String, kind: ImageSourceKind = .drawing, images: Set<String> = ["r1", "r2"],
    all: Set<String> = ["r1", "r2"]
) throws -> ImageScan {
    let handler = ImageUsageScanner(kind: kind, imageIds: images, allIds: all)
    _ = try readXML(
        MemoryByteSource(Array(xml.utf8)), vocabulary: ImageUsageScanner.vocabulary, limits: ReadLimits(),
        handler: handler)
    return handler.result()
}

private func picture(blip: String = "r:embed=\"r1\"", fill: String = "", spPr: String = "") -> String {
    "<xdr:pic><xdr:blipFill><a:blip \(blip)/>\(fill)</xdr:blipFill><xdr:spPr>\(spPr)</xdr:spPr></xdr:pic>"
}

private func drawing(_ body: String) -> String { "<xdr:wsDr \(namespaces)>\(body)</xdr:wsDr>" }

private let transform = "<a:xfrm><a:ext cx=\"914400\" cy=\"457200\"/></a:xfrm>"

@Suite struct ImagesTests {
    @Test func sizeComesFromTheTransformThenTheOneCellAnchor() throws {
        let anchored = "<xdr:oneCellAnchor><xdr:ext cx=\"5\" cy=\"6\"/>\(picture())</xdr:oneCellAnchor>"
        #expect(try scan(drawing(anchored)).references.first?.size == SizeEMU(cx: 5, cy: 6))
        #expect(try scan(drawing(anchored)).references.first?.sizeSource == .anchorExtent)
        let both = "<xdr:oneCellAnchor><xdr:ext cx=\"5\" cy=\"6\"/>\(picture(spPr: transform))</xdr:oneCellAnchor>"
        #expect(try scan(drawing(both)).references.first?.sizeSource == .shapeTransform)
        let twoCell = "<xdr:twoCellAnchor><xdr:ext cx=\"5\" cy=\"6\"/>\(picture())</xdr:twoCellAnchor>"
        #expect(try scan(drawing(twoCell)).references.first?.sizeSource == .unknown)
        let zero = picture(spPr: "<a:xfrm><a:ext cx=\"914400\" cy=\"0\"/></a:xfrm>")
        #expect(try scan(drawing(zero)).references.first?.size == nil)
    }

    @Test func groupsAndTiledFillsHaveNoSize() throws {
        let group = "<xdr:grpSp><xdr:grpSpPr/>\(picture(spPr: transform))</xdr:grpSp>"
        #expect(try scan(drawing(group)).references.first?.size == nil)
        #expect(try scan(drawing(group)).references.first?.kind == .picture)
        let tiled = picture(fill: "<a:tile/>", spPr: transform)
        #expect(try scan(drawing(tiled)).references.first?.size == nil)
    }

    @Test func cropIsReadInBothForms() throws {
        let transitional = picture(fill: "<a:srcRect l=\"12500\" b=\"-1000\"/>", spPr: transform)
        #expect(try scan(drawing(transitional)).references.first?.crop == CropRect(l: 12500, t: 0, r: 0, b: -1000))
        let strict = picture(fill: "<a:srcRect l=\"12.5%\"/>", spPr: transform)
        #expect(try scan(drawing(strict)).references.first?.crop == CropRect(l: 12500, t: 0, r: 0, b: 0))
        #expect(try scan(drawing(strict)).references.first?.size != nil)
        for hostile in ["nan%", "1e9%", "x", "999999999999999999%", ""] {
            let bad = picture(fill: "<a:srcRect l=\"\(hostile)\"/>", spPr: transform)
            #expect(try scan(drawing(bad)).references.first?.size == nil, "\(hostile)")
        }
        #expect(DisplaySize.percentage(nil) == 0)
    }

    @Test func oneReferenceOfBothBranchesOfAlternateContentCountsOnce() throws {
        let branch = picture(spPr: transform)
        let other = picture(blip: "r:embed=\"r2\"")
        let xml =
            "<mc:AlternateContent><mc:Choice Requires=\"x\">\(branch)\(branch)</mc:Choice>"
            + "<mc:Fallback>\(branch)\(other)</mc:Fallback></mc:AlternateContent>\(other)"
        let ids = try scan(drawing(xml)).references.map(\.relationshipId)
        // both of the first branch, the new id of the second one, and the one outside
        #expect(ids == ["r1", "r1", "r2", "r2"])
        let nested =
            "<mc:AlternateContent><mc:Choice Requires=\"x\">\(xml)</mc:Choice>"
            + "<mc:Fallback>\(other)</mc:Fallback></mc:AlternateContent>"
        #expect(try scan(drawing(nested)).references.count == 4)
    }

    @Test func brokenIdsAreOnlyThoseThatNameAPicture() throws {
        let xml = picture(blip: "r:embed=\"r9\"") + picture(blip: "r:embed=\"\"") + "<xdr:x r:id=\"r8\"/>"
        #expect(try scan(drawing(xml)).brokenIds == [Array("r9".utf8)])
        #expect(try scan(drawing(picture(blip: "r:embed=\"c1\"")), all: ["c1"]).brokenIds.isEmpty)
    }

    @Test func plainImageAttributeCountsOnlyOutsideTheKnownKinds() throws {
        let xml = "<ui><button image=\"r1\" id=\"r2\"/></ui>"
        #expect(try scan(xml, kind: .other).references.map(\.relationshipId) == ["r1"])
        #expect(try scan(xml, kind: .drawing).references.isEmpty)
    }

    @Test func referencesOfOnePartAreBounded() throws {
        let body = String(repeating: "<b r:embed=\"r1\"/>", count: ImageUsageScanner.maxReferences + 1)
        let result = try scan(drawing(body))
        #expect(result.isOverLimit)
        #expect(result.references.count == ImageUsageScanner.maxReferences)
    }

    @Test func effectivePPIIsHiddenByOneUnknownSize() {
        func usage(_ size: SizeEMU?, kind: ImageUsageKind = .picture) -> ImageUsage {
            ImageUsage(
                kind: kind, sourcePart: PartName(rawValue: "/d.xml"), relationshipId: "r1", displaySizeEMU: size,
                sizeSource: .unknown, cropPer100k: nil, countedByRelationshipOnly: false)
        }
        let pixels = Observed.value(PixelSize(width: 100, height: 100))
        let inch = SizeEMU(cx: 914_400, cy: 914_400)
        let half = SizeEMU(cx: 457_200, cy: 457_200)
        let known = DisplaySize.effectivePPI(pixels: pixels, usages: [usage(half), usage(inch)])
        #expect(known.observed == .value(Fixed1(rounding: 100)))
        #expect(
            DisplaySize.effectivePPI(pixels: pixels, usages: [usage(inch), usage(nil)]).observed
                == .unavailable(.unknownDisplaySize))
        #expect(DisplaySize.effectivePPI(pixels: pixels, usages: []).observed == .unavailable(.unknownDisplaySize))
        #expect(
            DisplaySize.effectivePPI(pixels: pixels, usages: [usage(inch), usage(nil, kind: .thumbnail)]).observed
                == .value(Fixed1(rounding: 100)))
        #expect(DisplaySize.effectivePPI(pixels: .absent, usages: []).observed == .absent)
    }

    /// A one-sheet workbook whose sheet refers to a drawing with the given XML and relationships.
    private func report(drawing xml: String, relationships: String) async throws -> AnalyzerOutput<ImagesReport> {
        func rels(_ items: String) -> String {
            "<Relationships xmlns=\"\(main)package/2006/relationships\">\(items)</Relationships>"
        }
        let type = "\(main)officeDocument/2006/relationships/"
        let parts =
            smallWorkbook() + [
                PackagePart(
                    "xl/worksheets/_rels/sheet1.xml.rels",
                    rels("<Relationship Id=\"d\" Type=\"\(type)drawing\" Target=\"../drawings/drawing1.xml\"/>")),
                PackagePart("xl/drawings/drawing1.xml", xml),
                PackagePart("xl/drawings/_rels/drawing1.xml.rels", rels(relationships)),
            ]
        return try await withFile(zip(parts), extension: "xlsx") { url in
            try #require(try await analyze(url, with: ImagesAnalyzer()).output)
        }
    }

    private func link(_ id: String, _ target: String, external: Bool = false) -> String {
        "<Relationship Id=\"\(id)\" Type=\"\(main)officeDocument/2006/relationships/image\" Target=\"\(target)\""
            + (external ? " TargetMode=\"External\"/>" : "/>")
    }

    @Test func unparsedSourceCountsItsPicturesByRelationship() async throws {
        let output = try await report(
            drawing: "<unclosed>", relationships: link("r1", "../media/none.png") + link("r2", "x", external: true))
        #expect(
            findingNames(output.findings, of: "A-03") == ["brokenImageReference", "externalImage", "unparsedSource"])
        #expect(output.report.externalImages.first?.kinds == [.other])
    }

    /// "é" composed and decomposed are canonically equal and are two different ids.
    @Test(arguments: [("\u{E9}", "e\u{301}"), ("e\u{301}", "\u{E9}")])
    func anIdSpelledWithOtherBytesIsBroken(named: String, held: String) async throws {
        let output = try await report(
            drawing: drawing(picture(blip: "r:embed=\"\(named)\"")),
            relationships: link(held, "../media/none.png", external: false))
        #expect(
            findingNames(output.findings, of: "A-03")
                == ["brokenImageReference", "unreferencedImageRelationship"])
    }

    /// An external picture of a part nothing leads to is not listed: the graph holds reachable sources only.
    @Test func anExternalPictureOfAnOrphanIsNotListed() async throws {
        let parts =
            smallWorkbook() + [
                PackagePart("xl/drawings/lost.xml", "<a/>"),
                PackagePart(
                    "xl/drawings/_rels/lost.xml.rels",
                    "<Relationships xmlns=\"\(main)package/2006/relationships\">"
                        + link("r1", "http://e.invalid/a.png", external: true) + "</Relationships>"),
            ]
        let output = try await withFile(zip(parts), extension: "xlsx") { url in
            try #require(try await analyze(url, with: ImagesAnalyzer()).output)
        }
        #expect(output.report.externalImages.isEmpty)
        #expect(!findingNames(output.findings, of: "A-03").contains("externalImage"))
    }

    @Test func nestedAndThreeBranchAlternateContent() throws {
        let one = picture(spPr: transform)
        let two = picture(blip: "r:embed=\"r2\"")
        let three =
            "<mc:AlternateContent><mc:Choice Requires=\"x\">\(one)</mc:Choice>"
            + "<mc:Choice Requires=\"y\">\(one)\(two)</mc:Choice><mc:Fallback>\(two)</mc:Fallback>"
            + "</mc:AlternateContent>"
        #expect(try scan(drawing(three)).references.map(\.relationshipId) == ["r1", "r2"])
        let onlyChoice =
            "<mc:AlternateContent><mc:Choice Requires=\"x\">\(one)</mc:Choice>"
            + "<mc:Fallback><xdr:sp/></mc:Fallback></mc:AlternateContent>"
        #expect(try scan(drawing(onlyChoice)).references.map(\.relationshipId) == ["r1"])
    }

    @Test func anSVGBlipOutsideABlipMarksNothing() throws {
        let namespace = "xmlns:s=\"http://schemas.microsoft.com/office/drawing/2016/SVG/main\""
        let xml = "<xdr:sp \(namespace)><s:svgBlip r:embed=\"r2\"/></xdr:sp>" + picture()
        let references = try scan(drawing(xml)).references
        #expect(references.map(\.kind).last == .picture)
        #expect(!references.map(\.kind).contains(.svgFallback))
    }

    /// A namespace that only looks like a Strict form of a Microsoft one is unknown.
    @Test func strictLookingMicrosoftNamespacesAreNotRecognised() throws {
        let namespace = "xmlns:p=\"http://purl.oclc.org/ooxml/drawingml/2010/main\""
        let xml = "<xdr:sp \(namespace)><p:imgLayer r:embed=\"r9\"/></xdr:sp>"
        #expect(try scan(drawing(xml)).brokenIds.isEmpty)
    }

    @Test func externalTargetsAreNeverOpened() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 4) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        try #require(isListening)
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)
        let port = UInt16(bigEndian: address.sin_port)

        let output = try await report(
            drawing: drawing(picture(blip: "r:link=\"r1\"")),
            relationships: link("r1", "http://127.0.0.1:\(port)/a.png", external: true))
        #expect(output.report.externalImages.map(\.kinds) == [[.picture]])
        #expect(accept(listener, nil, nil) == -1)
    }

    @Test func cancellationStopsTheAnalysis() async throws {
        let gate = await preflight(
            Fixtures.url("A-03/pos_basic_png_jpeg.xlsx"), limits: ReadLimits(), log: SilentLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ImagesAnalyzer().analyze(package, context: context)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}
