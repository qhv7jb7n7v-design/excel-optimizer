import Foundation
import Testing

@testable import XLModules

// META-001 against the reference (`Tests/Fixtures/META-001/expected.json`): the two opportunities of the module,
// their ChangeSets, the findings. A key the test has no mapping for fails it (design 1.6 §2).

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Proposed {
    let context: AnalysisContext
    let output: OptimizerOutput

    func opportunity(_ name: String) -> OptimizationOpportunity? {
        output.opportunities.first { $0.id.rawValue == "META-001.\(name)" }
    }
}

private func propose(
    _ fixture: String, declined: Set<WriteConfirmation> = []
) async throws -> Proposed {
    let gate = await preflight(Fixtures.url("META-001/\(fixture)"), limits: ReadLimits(), log: QuietLog())
    let context = try #require(gate.context, "\(fixture)")
    let package = try #require(gate.package, "\(fixture)")
    return Proposed(
        context: context, output: try await MetadataOptimizer(declined: declined).propose(package, context: context))
}

/// Part names as the reference writes them: no leading "/".
private func bare(_ part: PartName) -> String { String(part.rawValue.dropFirst()) }

private func deleted(_ opportunity: OptimizationOpportunity?) -> [String] {
    (opportunity?.changeSet.changes ?? []).compactMap {
        if case .delete = $0.action { bare($0.part) } else { nil }
    }.sorted()
}

/// `Override` elements the opportunity removes, lower-cased as the reference lists them.
private func overrides(_ opportunity: OptimizationOpportunity?) -> [String] {
    (opportunity?.changeSet.changes ?? []).flatMap { change -> [String] in
        guard case .edit(let edits) = change.action else { return [] }
        return edits.compactMap {
            if case .contentTypeOverride(let part) = $0.selector { bare(part).lowercased() } else { nil }
        }
    }.sorted()
}

private let allowedKeys: Set<String> = [
    "confirmations", "delete", "note", "notOffered", "offered", "overrides", "printerSettings",
    "printerSettingsReportOnly", "risk", "whenDeclined", "writeBlockers",
]

@Suite struct META001ThumbnailTests {
    @Test func thumbnailMatchesTheReference() async throws {
        let rows = try expectations("META-001")
        #expect(rows.count == 21)
        var checked = 0
        for (fixture, row) in rows.sorted(by: { $0.key < $1.key }) where fixture.contains("thumbnail") {
            let label: Comment = "\(fixture)"
            #expect(Set((row.object ?? [:]).keys).isSubset(of: allowedKeys), label)
            let proposed = try await propose(fixture)
            let thumbnail = proposed.opportunity("thumbnail")
            if row["offered"]?.bool == true {
                let opportunity = try #require(thumbnail, label)
                #expect(opportunity.risk == .low, label)
                #expect(opportunity.selectedByDefault, label)
                #expect(deleted(opportunity) == (row["delete"]?.strings ?? []), label)
                #expect(overrides(opportunity) == (row["overrides"]?.strings ?? []), label)
                // `signedPackage` comes from the policy of the format, not from the opportunity
                let wanted = Set(row["confirmations"]?.strings ?? [])
                let given = Set(
                    (opportunity.confirmations + proposed.context.policy.writeConfirmations).map(\.rawValue))
                #expect(given == wanted, label)
                #expect(opportunity.confirmations.isEmpty, label)
                #expect(opportunity.changeSet.scope == .packageOnly, label)
                try expectRelationshipCuts(opportunity, proposed.context, label)
            } else {
                #expect(proposed.output.opportunities.isEmpty, label)
                let names = proposed.output.findings.map {
                    (
                        $0.code.rawValue,
                        $0.subjects.compactMap { if case .part(let part) = $0 { bare(part) } else { nil } }
                    )
                }
                for note in row["notOffered"]?.strings ?? [] {
                    let parts = note.split(separator: ":", maxSplits: 1).map(String.init)
                    #expect(
                        names.contains { $0.0 == "META-001.\(parts[0])" && $0.1 == [parts[1]] }, "\(label) \(note)")
                }
                let blockers = proposed.context.policy.writeBlockers.map(\.rawValue)
                #expect(blockers == (row["writeBlockers"]?.strings ?? []), label)
            }
            checked += 1
        }
        #expect(checked == 9)
    }

    /// One `Relationship` of the package root is cut per deleted part, and nothing else is edited.
    private func expectRelationshipCuts(
        _ opportunity: OptimizationOpportunity, _ context: AnalysisContext, _ label: Comment
    ) throws {
        let edited = opportunity.changeSet.changes.filter {
            if case .edit = $0.action { true } else { false }
        }
        let rels = edited.filter { $0.part == PartName.rootRelationships }
        #expect(rels.count == 1, label)
        guard case .edit(let edits)? = rels.first?.action else { return }
        #expect(edits.count == deleted(opportunity).count, label)
        for edit in edits {
            guard case .relationship(let id) = edit.selector else {
                Issue.record("a selector that is not a relationship")
                continue
            }
            let relationship = try #require(context.graph.relationship(from: nil, id: id), label)
            #expect(relationship.kind == .thumbnail, label)
            #expect(edit.removal == .element && edit.expectedMatches == 1, label)
        }
        // `Default` elements stay: only `.rels` and, with an Override, `[Content_Types].xml` are edited
        #expect(edited.allSatisfy { $0.part == .contentTypes || $0.part == .rootRelationships }, label)
    }

    @Test func docPropsAreNeverTouched() async throws {
        let rows = try expectations("META-001")
        #expect(rows["neg_docprops.xlsx"]?["offered"]?.bool == false)
        let proposed = try await propose("neg_docprops.xlsx")
        #expect(proposed.output.opportunities.isEmpty)
        for change in proposed.output.opportunities.flatMap(\.changeSet.changes) {
            #expect(!change.part.rawValue.hasPrefix("/docProps/"))
        }
        // core, app and custom are in the package, with their relationships: that is what is left alone
        let kinds = Set(proposed.context.graph.relationships(from: nil).map(\.kind.rawValue))
        #expect(kinds.contains("pkg:metadata/core-properties") && kinds.contains("extended-properties"))
    }
}

// MARK: - printer settings

private func pageSetupCuts(_ opportunity: OptimizationOpportunity) -> [String: [String]] {
    var cuts: [String: [String]] = [:]
    for change in opportunity.changeSet.changes {
        guard case .edit(let edits) = change.action else { continue }
        for edit in edits {
            if case .pageSetup(let ids) = edit.selector { cuts[bare(change.part), default: []] += ids }
        }
    }
    return cuts.mapValues { $0.sorted() }
}

/// The reasons the findings give: `printerSettingsPresent(part, reason)`.
private func keptReasons(_ output: OptimizerOutput) -> [String: String] {
    var reasons: [String: String] = [:]
    for finding in output.findings where finding.code.rawValue == "META-001.printerSettingsPresent" {
        guard case .part(let part) = finding.message.arguments[0],
            case .literal(let reason) = finding.message.arguments[1]
        else { continue }
        reasons[bare(part)] = reason
    }
    return reasons
}

private func stringMap(_ value: JSONValue?) -> [String: String] {
    (value?.object ?? [:]).compactMapValues(\.string)
}

@Suite struct META001PrinterSettingsTests {
    /// Both the type and the relationship call the part printer settings; its first bytes do not.
    @Test(arguments: disguises.indices) func dataUnderTheNameOfPrinterSettings(index: Int) async throws {
        #expect(try await isOffered(startingWith: disguises[index].start) == false, "\(disguises[index].name)")
    }

    /// `DEVMODEW` starts with the name of the printer in UTF-16; a Mac may write a property list.
    @Test func settingsOfAnyDriver() async throws {
        for name in ["PK", "BM", "GIF8", "II*"] {
            let wide = name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            #expect(try await isOffered(startingWith: wide), "\(name)")
        }
        for start in [Array("bplist00".utf8), Array("<?xml?><plist>".utf8), [0, 0], [1, 0, 0, 0]] {
            #expect(try await isOffered(startingWith: start), "\(start)")
        }
    }

    private func isOffered(startingWith start: [UInt8]) async throws -> Bool {
        let settings = "xl/printerSettings/printerSettings1.bin"
        let source = Fixtures.url("META-001/pos_printer_settings.xlsx")
        let book = try await rebuilt(source, part: settings) { _ in start + [UInt8](repeating: 0, count: 600) }
        return try await withFile(book, extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
            let context = try #require(gate.context)
            let output = try await MetadataOptimizer().propose(try #require(gate.package), context: context)
            let isOffered = output.opportunities.contains { $0.id.rawValue == "META-001.printerSettings" }
            #expect(keptReasons(output) == (isOffered ? [:] : [settings: "notPrinterSettings"]))
            return isOffered
        }
    }

    @Test func printerSettingsMatchTheReference() async throws {
        let rows = try expectations("META-001")
        var checked = 0
        for (fixture, row) in rows.sorted(by: { $0.key < $1.key }) where fixture.contains("printer_settings") {
            let label: Comment = "\(fixture)"
            #expect(Set((row.object ?? [:]).keys).isSubset(of: allowedKeys), label)
            let proposed = try await propose(fixture)
            let printer = proposed.opportunity("printerSettings")
            #expect(deleted(proposed.opportunity("thumbnail")) == (row["delete"]?.strings ?? []), label)
            #expect(proposed.opportunity("thumbnail") == nil, label)

            if let want = row["printerSettings"] {
                let opportunity = try #require(printer, label)
                #expect(opportunity.risk == .medium && !opportunity.selectedByDefault, label)
                #expect(opportunity.confirmations == [.printerSettingsReset], label)
                #expect(opportunity.changeSet.scope == .full, label)
                #expect(deleted(opportunity) == (want["delete"]?.strings ?? []), label)
                #expect(overrides(opportunity) == (row["overrides"]?.strings ?? []), label)
                let given = Set(
                    (opportunity.confirmations + proposed.context.policy.writeConfirmations).map(\.rawValue))
                #expect(given == Set(want["confirmations"]?.strings ?? []), label)
                let sheets = (want["pageSetup"]?.object ?? [:]).mapValues { $0.strings ?? [] }
                #expect(pageSetupCuts(opportunity) == sheets, label)
                #expect(keptReasons(proposed.output).isEmpty, label)

                // the user refuses the confirmation: nothing is offered, every part is a finding
                let refused = try await propose(fixture, declined: [.printerSettingsReset])
                #expect(refused.output.opportunities.isEmpty, label)
                #expect(keptReasons(refused.output) == stringMap(row["whenDeclined"]), label)
            } else {
                #expect(printer == nil, label)
                #expect(keptReasons(proposed.output) == stringMap(row["printerSettingsReportOnly"]), label)
                #expect(proposed.output.opportunities.isEmpty, label)
            }
            checked += 1
        }
        #expect(checked == 11)
    }

    @Test func everyPageSetupEditHasItsMatches() async throws {
        // pos_printer_settings: one pageSetup; layout: two start tags of one sheet (the second in a custom view)
        let one = try #require(try await propose("pos_printer_settings.xlsx").opportunity("printerSettings"))
        let two = try #require(try await propose("pos_printer_settings_layout.xlsx").opportunity("printerSettings"))
        func matches(_ opportunity: OptimizationOpportunity) -> [Int] {
            opportunity.changeSet.changes.flatMap { change -> [Int] in
                guard case .edit(let edits) = change.action else { return [] }
                return edits.compactMap {
                    guard case .pageSetup = $0.selector else { return nil }
                    #expect($0.removal == .attribute(XMLName(.officeRelationships, "id")))
                    return $0.expectedMatches
                }
            }
        }
        #expect(matches(one) == [1])
        #expect(matches(two) == [2])
    }

    /// The whole way: proposal → plan → Execution → L1, then the result is opened again.
    @Test(arguments: [
        "pos_printer_settings.xlsx", "pos_printer_settings_layout.xlsx", "pos_printer_settings_signed.xlsx",
    ])
    func theResultIsValidAndHasNoPrinterSettings(_ fixture: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-meta001-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source.xlsx")
        try FileManager.default.copyItem(at: Fixtures.url("META-001/\(fixture)"), to: source)

        let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let output = try await MetadataOptimizer().propose(package, context: context)
        let opportunity = try #require(output.opportunities.first)
        let plan = try Planner(policy: gate.policy, opportunities: output.opportunities)
            .plan(selection: [opportunity.id])
        let target = folder.appending(path: "result.xlsx")
        let report = try await Executor.execute(
            ExecutionRequest(
                plan: plan, granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
                source: source),
            source: gate, progress: NoExecutionProgress())
        #expect(report.l1.passed, "\(report.l1.failures)")
        #expect(report.parts.filter { $0.kind == .deleted }.count == deleted(opportunity).count)

        let result = await preflight(target, limits: ReadLimits(), log: QuietLog())
        let resultContext = try #require(result.context)
        #expect(result.policy.writeBlockers.isEmpty)
        #expect(resultContext.graph.relationships.allSatisfy { $0.kind != .printerSettings })
        #expect(resultContext.graph.brokenRelationships.isEmpty)
        #expect(resultContext.index.parts.allSatisfy { !$0.rawValue.lowercased().contains("printersettings") })
        // nothing is left of the cut attribute, and what else the sheet says stays
        let sheet = try #require(resultContext.index.parts.first { $0.rawValue == "/xl/worksheets/sheet1.xml" })
        let stream = try #require(result.package).stream(sheet)
        var text = Data()
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = try chunk.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
            text.append(contentsOf: chunk[..<count])
        }
        let xml = String(decoding: text, as: UTF8.self)
        #expect(xml.contains("<pageSetup"))
        #expect(!xml.contains("rId1\"") && !xml.contains("rId1'"))
        if fixture.contains("layout") { #expect(xml.contains("rId2")) }
    }
}

/// The module reads the relationships namespace as a whole: a use under a name nobody listed (`r:foo`), under
/// another prefix, or in the Strict namespace forbids the deletion; only `pageSetup/@r:id` may be cut.
@Suite struct PrinterSettingsReferencesTests {
    private func scan(_ xml: String) throws -> PrinterSettingsReferences {
        let handler = PrinterSettingsReferences(wanted: ["rIdP"])
        _ = try XMLReader(vocabulary: PrinterSettingsReferences.vocabulary, limits: ReadLimits())
            .parse(MemoryByteSource(Array(xml.utf8)), handler: handler)
        return handler
    }

    private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private let rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    @Test func pageSetupIdIsTheOnlyCuttableUse() throws {
        let handler = try scan(
            "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(rel)\"><pageSetup r:id=\"rIdP\"/></worksheet>")
        #expect(handler.pageSetupMatches == ["rIdP": 1])
        #expect(handler.usedElsewhere.isEmpty)
    }

    @Test func anUnknownNameInTheNamespaceIsAUseElsewhere() throws {
        let handler = try scan(
            "<worksheet xmlns=\"\(main)\" xmlns:q=\"\(rel)\"><pageSetup q:id=\"rIdP\"/>"
                + "<extLst><ext q:foo=\"rIdP\"/></extLst></worksheet>")
        #expect(handler.usedElsewhere == ["rIdP"])
    }

    @Test func anotherAttributeOfThePageSetupItselfIsAUseElsewhere() throws {
        let handler = try scan(
            "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(rel)\"><pageSetup r:foo=\"rIdP\"/></worksheet>")
        #expect(handler.usedElsewhere == ["rIdP"])
        #expect(handler.pageSetupMatches.isEmpty)
    }

    /// The edit leaves the cells alone, so nothing in there may lose its relationship.
    @Test func aPageSetupAmongTheCellsIsAUseElsewhere() throws {
        let page = "<pageSetup r:id=\"rIdP\"/>"
        let open = "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(rel)\">"
        let inside = try scan("\(open)<sheetData><row><c>\(page)</c></row></sheetData></worksheet>")
        #expect(inside.usedElsewhere == ["rIdP"])
        #expect(inside.pageSetupMatches.isEmpty)
        let both = try scan("\(open)<sheetData><row><c>\(page)</c></row></sheetData>\(page)</worksheet>")
        #expect(both.usedElsewhere == ["rIdP"])
        #expect(both.pageSetupMatches == ["rIdP": 1])
        let empty = try scan("\(open)<sheetData/>\(page)</worksheet>")
        #expect(empty.usedElsewhere.isEmpty)
        #expect(empty.pageSetupMatches == ["rIdP": 1])
    }

    @Test func aPlainAttributeOutsideTheNamespaceIsNotAUse() throws {
        let handler = try scan("<worksheet xmlns=\"\(main)\"><ext foo=\"rIdP\" id=\"rIdP\"/></worksheet>")
        #expect(handler.usedElsewhere.isEmpty)
    }
}

/// A copy of a fixture whose `.rels` part has the `Relationship` elements of one `kind` written twice.
private func withRepeatedIds(_ fixture: String, part relsPart: String, kind: String) throws -> URL {
    let target = FileManager.default.temporaryDirectory.appending(path: "xlopt-repeat-\(UUID().uuidString).xlsx")
    let script = """
        import re, sys, zipfile
        source, target, part, kind = sys.argv[1:5]
        with zipfile.ZipFile(source) as zin, zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as zout:
            for item in zin.infolist():
                data = zin.read(item.filename)
                if item.filename == part:
                    text = data.decode("utf-8")
                    text = re.sub(r"<Relationship [^>]*/>", lambda m: m.group(0) * (2 if kind in m.group(0) else 1), text)
                    data = text.encode("utf-8")
                zout.writestr(item, data)
        """
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = [
        "python3", "-I", "-c", script, Fixtures.url("META-001/\(fixture)").path, target.path, relsPart, kind,
    ]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return target
}

@Suite struct META001RepeatedIdTests {
    /// Review 0.2, M-14: a repeated id is named as such, not as a shared target.
    @Test func aRepeatedRelationshipIdIsNamedForWhatItIs() async throws {
        let thumbnail = try withRepeatedIds("pos_thumbnail.xlsx", part: "_rels/.rels", kind: "thumbnail")
        defer { try? FileManager.default.removeItem(at: thumbnail) }
        let gate = await preflight(thumbnail, limits: ReadLimits(), log: QuietLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let output = try await MetadataOptimizer().propose(package, context: context)
        #expect(output.opportunities.isEmpty)
        let codes = output.findings.map(\.code.rawValue)
        #expect(codes.contains("META-001.relationshipIdRepeated"))
        #expect(!codes.contains("META-001.sharedTarget"))

        let printer = try withRepeatedIds(
            "pos_printer_settings.xlsx", part: "xl/worksheets/_rels/sheet1.xml.rels", kind: "printerSettings")
        defer { try? FileManager.default.removeItem(at: printer) }
        let printed = await preflight(printer, limits: ReadLimits(), log: QuietLog())
        let printedContext = try #require(printed.context)
        let printedOutput = try await MetadataOptimizer().propose(
            try #require(printed.package), context: printedContext)
        #expect(!printedOutput.opportunities.contains { $0.id.rawValue == "META-001.printerSettings" })
        #expect(Set(keptReasons(printedOutput).values) == ["relationshipIdRepeated"])
    }
}
