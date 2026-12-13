import Foundation
import Testing

@testable import XLModules

// Whatever a collector holds of the text of a file is bounded: past the limit the part is `limitExceeded`,
// and the cut does not depend on the number of parts read at once.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/"
private let office = "\(main)officeDocument/2006/relationships/"
private let spreadsheet = "\(main)spreadsheetml/2006/main"
private let threadedNamespace = "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"
private let two = Kept(items: 2, bytes: 1_000)

private func source(_ xml: String) -> MemoryByteSource { MemoryByteSource(Array(xml.utf8)) }

private func workbookXML(_ body: String) -> String {
    "<workbook xmlns=\"\(spreadsheet)\" xmlns:r=\"\(office.dropLast())\">\(body)</workbook>"
}

private func relationships(_ items: [String]) -> String {
    "<Relationships xmlns=\"\(main)package/2006/relationships\">\(items.joined())</Relationships>"
}

private func relationship(_ id: String, _ type: String, _ target: String) -> String {
    "<Relationship Id=\"\(id)\" Type=\"\(office)\(type)\" Target=\"\(target)\"/>"
}

private func open<Value>(
    _ parts: [PackagePart], _ body: (AnalysisContext, any ReadOnlyPackage) async throws -> Value
) async throws -> Value {
    try await withFile(zip(parts), extension: "xlsx") { url in
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        return try await body(try #require(gate.context), try #require(gate.package))
    }
}

private func replacing(_ parts: [PackagePart], _ added: [PackagePart]) -> [PackagePart] {
    parts.filter { part in !added.contains { $0.name == part.name } } + added
}

@Suite struct AnalyzerLimitTests {
    private let over = PartReadError.limitExceeded(.items)

    @Test(arguments: [
        "<pivotCaches>\(String(repeating: "<pivotCache cacheId=\"1\" r:id=\"x\"/>", count: 3))</pivotCaches>",
        "<externalReferences>\(String(repeating: "<externalReference r:id=\"x\"/>", count: 3))</externalReferences>",
        "<definedNames>\((1...3).map { "<definedName name=\"n\($0)\">1</definedName>" }.joined())</definedNames>",
    ])
    func theWorkbookListsAreBounded(body: String) throws {
        #expect(throws: over) {
            _ = try WorkbookScanner.scan(
                source(workbookXML(body)), sheetCount: 1, limits: ReadLimits(), maxList: two, maxNames: two)
        }
        _ = try WorkbookScanner.scan(source(workbookXML(body)), sheetCount: 1, limits: ReadLimits())
    }

    @Test func theBytesOfTheStringsAreBoundedToo() throws {
        let long = String(repeating: "A", count: 2_000)
        let body = "<externalReferences><externalReference r:id=\"\(long)\"/></externalReferences>"
        #expect(throws: over) {
            _ = try WorkbookScanner.scan(
                source(workbookXML(body)), sheetCount: 1, limits: ReadLimits(), maxList: two)
        }
    }

    @Test func theRefsOfCommentsAndTheCacheIdsAreBounded() throws {
        let comments =
            "<comments xmlns=\"\(spreadsheet)\"><commentList>"
            + String(repeating: "<comment ref=\"A1\"/>", count: 3) + "</commentList></comments>"
        let threads =
            "<ThreadedComments xmlns=\"\(threadedNamespace)\">"
            + String(repeating: "<threadedComment ref=\"A1\"/>", count: 3) + "</ThreadedComments>"
        let caches =
            "<a>" + String(repeating: "<b pivotCacheId=\"1\"/>", count: 3) + "</a>"
        #expect(throws: over) {
            _ = try ElementCounters.comments(source(comments), limits: ReadLimits(), maxRefs: two)
        }
        #expect(throws: over) {
            _ = try ElementCounters.threads(source(threads), limits: ReadLimits(), maxRefs: two)
        }
        #expect(throws: over) {
            _ = try ElementCounters.pivotCacheIds(source(caches), limits: ReadLimits(), maxIds: two)
        }
        #expect(try ElementCounters.comments(source(comments), limits: ReadLimits()).value.count == 3)
        #expect(try ElementCounters.threads(source(threads), limits: ReadLimits()).value.rootRefs.count == 3)
    }

    /// The first part by name over the ceiling and every later one, for any number of parts read at once.
    @Test(arguments: [1, 4])
    func theTotalOfSeveralPartsIsCutAtOnePart(width: Int) async throws {
        let parts = (1...9).map { PackagePart("xl/c\($0).xml", "<a/>") }
        try await open(smallWorkbook() + parts) { context, package in
            var limits = context.limits
            limits.maxConcurrentPartReads = width
            let narrow = AnalysisContext(
                format: context.format, policy: context.policy, index: context.index, graph: context.graph,
                ownership: context.ownership, sheets: context.sheets, limits: limits, budget: context.budget,
                log: context.log)
            var reads = StructureReads(package: package, context: narrow)
            let names = (1...9).map { PartName(rawValue: "/xl/c\($0).xml") }
            let outcomes = try await reads.read(
                names, ceiling: StructureReads.Ceiling(limit: Kept(items: 3, bytes: 100)) { _ in Kept(items: 1) }
            ) { _, _ in Scanned(value: true, conformance: nil) }
            #expect(names.filter { outcomes[$0]?.value == true } == Array(names.prefix(3)))
            #expect(names.dropFirst(3).allSatisfy { reads.unreadable[$0] == .limitExceeded })
        }
    }

    @Test func tooManyReferencesMakeTheWorkbookUnreadable() async throws {
        let body =
            "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets><externalReferences>"
            + String(repeating: "<externalReference r:id=\"x\"/>", count: KeptLimits.workbookList.items + 1)
            + "</externalReferences>"
        let parts = replacing(smallWorkbook(), [PackagePart("xl/workbook.xml", workbookXML(body))])
        try await open(parts) { context, package in
            let output = try await StructureAnalyzer().analyze(package, context: context)
            #expect(findingNames(output.findings, of: "A-02").contains("partUnreadable"))
            #expect(output.report.definedNames == .unavailable(.limitExceeded))
        }
    }

    @Test func aDefinedNameOverTheTextLimitMakesTheWorkbookUnreadable() async throws {
        let sheets = "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets>"
        let long = String(repeating: "A", count: ReadLimits().maxTextAccumulationBytes + 1)
        for (names, isRead) in [
            ("<definedName name=\"x\">\(long)</definedName>", false), ("<definedName name=\"x\"/>", true),
        ] {
            let body = sheets + "<definedNames>\(names)</definedNames>"
            let parts = replacing(smallWorkbook(), [PackagePart("xl/workbook.xml", workbookXML(body))])
            try await open(parts) { context, package in
                let output = try await StructureAnalyzer().analyze(package, context: context)
                if isRead {
                    #expect(
                        output.report.definedNames
                            == .value(
                                DefinedNameCounts(
                                    total: 1, builtIn: 0, hidden: 0, local: 0, textContainsRefError: 0, duplicates: 0))
                    )
                } else {
                    #expect(output.report.definedNames == .unavailable(.limitExceeded))
                    #expect(findingNames(output.findings, of: "A-02").contains("partUnreadable"))
                }
            }
        }
    }

    @Test func longFreeStringsAreCutBetweenCharacters() {
        let text = String(repeating: "я", count: 1_000)
        let cut = XMLValues.clipped(text)
        #expect(cut == String(repeating: "я", count: 512) + "…")
        #expect(XMLValues.clipped("A" + text).utf8.count == 1_023 + "…".utf8.count)
        #expect(XMLValues.clipped("name") == "name")
    }

    private func sheet(_ body: String) -> String {
        "<worksheet xmlns=\"\(spreadsheet)\" xmlns:r=\"\(office.dropLast())\">\(body)</worksheet>"
    }

    @Test func tooManyHeaderIdsMakeTheSheetUnreadable() async throws {
        let ids = (0...KeptLimits.headerFooterIds.items).map { "<legacyDrawingHF r:id=\"h\($0)\"/>" }.joined()
        let parts = replacing(
            smallWorkbook(sheet: sheet(ids)),
            [
                PackagePart(
                    "xl/worksheets/_rels/sheet1.xml.rels",
                    relationships([relationship("h0", "image", "../media/none.png")]))
            ])
        try await open(parts) { context, package in
            let output = try await ImagesAnalyzer().analyze(package, context: context)
            #expect(findingNames(output.findings, of: "A-03").contains("partUnreadable"))
        }
    }

    @Test func theTotalOfImageReferencesIsCutAtOnePart() async throws {
        let namespaces =
            "xmlns:xdr=\"\(main)drawingml/2006/spreadsheetDrawing\" xmlns:a=\"\(main)drawingml/2006/main\" "
            + "xmlns:r=\"\(office.dropLast())\""
        let picture = "<xdr:pic><xdr:blipFill><a:blip r:embed=\"i\"/></xdr:blipFill></xdr:pic>"
        let drawing = "<xdr:wsDr \(namespaces)>\(picture)\(picture)</xdr:wsDr>"
        let numbers = 1...9
        let drawings = numbers.flatMap { number in
            [
                PackagePart("xl/drawings/drawing\(number).xml", drawing),
                PackagePart(
                    "xl/drawings/_rels/drawing\(number).xml.rels",
                    relationships([relationship("i", "image", "../media/none.png")])),
            ]
        }
        let links = numbers.map { relationship("d\($0)", "drawing", "../drawings/drawing\($0).xml") }
        let parts =
            smallWorkbook() + drawings
            + [PackagePart("xl/worksheets/_rels/sheet1.xml.rels", relationships(links))]
        try await open(parts) { context, package in
            var results: [[String]] = []
            for width in [1, 4] {
                var limits = context.limits
                limits.maxConcurrentPartReads = width
                let narrow = AnalysisContext(
                    format: context.format, policy: context.policy, index: context.index, graph: context.graph,
                    ownership: context.ownership, sheets: context.sheets, limits: limits, budget: context.budget,
                    log: context.log)
                let output = try await ImagesAnalyzer(maxReferences: Kept(items: 5, bytes: 1_000))
                    .analyze(package, context: narrow)
                results.append(
                    output.findings.filter { $0.code.rawValue == "A-03.partUnreadable" }
                        .flatMap(\.subjects).map { "\($0)" })
            }
            #expect(results.first == results.last)
            #expect(results.first?.count == 7)  // two parts fit under five references
        }
    }
}
