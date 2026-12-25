import Crypto
import Foundation
import Testing
import XLModules
import XLReport

@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let worksheet = """
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>
    """

private let sections = ReportSections.release01

/// A book analyzed with the whole catalog, with its two exports.
private struct ReportedBook {
    let names: NameReport
    let links: LinkReport
    let findings: [Finding]
    let policy: FormatPolicy
    let exports: [String]
    /// The targets of external relationships of the link parts.
    let addresses: [String]

    init(_ url: URL, language: ReportLanguage = .en) async throws {
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
        let result = try await runner.run(url)
        let modules = result.snapshot.modules
        names = try #require(modules.compactMap { $0.report as? NameReport }.first)
        links = try #require(modules.compactMap { $0.report as? LinkReport }.first)
        findings = modules.filter { ["A-06", "A-07"].contains($0.module.rawValue) }.flatMap(\.findings)
        policy = result.snapshot.policy

        let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: "00000000",
            xloptVersion: "0.0.0-test")
        let json = try ReportExport.encode(report, redaction: redaction)
        exports = [
            String(decoding: json, as: UTF8.self),
            MarkdownRenderer(language: language, sections: sections).render(report, redaction: redaction),
        ]

        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let graph = try #require(gate.context).graph
        addresses = graph.relationships.compactMap { relationship in
            guard relationship.kind.rawValue.hasPrefix("externalLink") || relationship.kind.rawValue.hasPrefix("xl"),
                case .external(let address) = relationship.target
            else { return nil }
            return address
        }
    }

    func expectNoAddress(_ name: String, _ more: [String] = []) {
        for export in exports {
            for address in addresses + more {
                for spelling in [address, address.replacingOccurrences(of: "/", with: "\\/")] {
                    #expect(!export.contains(spelling), "\(name): an address in an export")
                }
            }
        }
        // nor through the arguments of the findings, which the app and the CLI put into words
        for finding in findings {
            for argument in finding.message.arguments {
                if case .sensitive = argument { Issue.record("\(name): \(finding.code.rawValue) carries a value") }
            }
        }
    }
}

@Suite struct NameReportTests {
    @Test func fixturesAgreeWithTheReference() async throws {
        var compared = 0
        var withAddresses = 0
        for card in ["NAME-001", "LINK-001"] {
            for (file, expected) in try expectations(card) {
                let name = "\(card)/\(file)"
                let expected = try #require(expected.object)
                func strings(_ key: String) -> [String] { expected[key]?.array?.compactMap(\.string) ?? [] }
                compared += 1

                let book = try await ReportedBook(Fixtures.url(name))
                book.expectNoAddress(name)
                if !book.addresses.isEmpty { withAddresses += 1 }

                let state = book.names.state
                let blockers = state.obstacles.map(\.rawValue) + book.policy.writeBlockers.map(\.rawValue)
                #expect(blockers.sorted() == strings("blockers").sorted(), "\(name)")
                #expect(book.links.state == state, "\(name)")
                guard strings("blockers").isEmpty else {
                    #expect(book.names.unused.isEmpty && book.links.freeNow == nil, "\(name)")
                    continue
                }
                let warnings =
                    state.warnings.map(\.rawValue) + (book.links.isRefused ? ["linkNumberInUnknownPlace"] : [])
                // the reference plans with its ticked groups; with all of them the report says the same
                guard expected["groups"] == nil else { continue }
                #expect(warnings.sorted() == strings("warnings").sorted(), "\(name)")

                let removed = strings("removedNames")
                #expect(book.names.unusedCount == removed.count, "\(name)")
                #expect(book.names.total == removed.count + strings("keptNames").count, "\(name)")
                #expect(book.names.kept.reduce(0) { $0 + $1.count } == strings("keptNames").count, "\(name)")
                // `2!Name` is a name of the third sheet
                let spelled = removed.map { $0.split(separator: "!", maxSplits: 1).last.map(String.init) ?? $0 }
                #expect(book.names.listed.map(\.name.value).sorted() == spelled.sorted(), "\(name)")

                let free = expected["removedLinks"]?.array?.compactMap(\.int) ?? []
                if !book.links.isRefused {
                    #expect(book.links.freeAfterNames?.count == free.count, "\(name)")
                    #expect(book.links.links.filter { $0.status != .used }.compactMap(\.number) == free, "\(name)")
                }
            }
        }
        #expect(compared == 87)
        #expect(withAddresses > 10)
    }

    /// An address written into the body of a name as text goes nowhere: bodies are not reported.
    @Test func anAddressInABodyIsNotExported() async throws {
        let address = "C:\\Users\\secret\\Budget.xlsx"
        let workbook = """
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
            <sheets><sheet name="S" sheetId="1" r:id="r1"/></sheets>\
            <definedNames><definedName name="Path">"\(address)"</definedName></definedNames></workbook>
            """
        try await withFile(zip(smallWorkbook(workbook: workbook, sheet: worksheet)), extension: "xlsx") { url in
            let book = try await ReportedBook(url)
            #expect(book.names.total == 1)
            #expect(book.names.unusedCount == 1)
            #expect(book.names.listed.map(\.name.value) == ["Path"])
            #expect(book.findings.map(\.code.rawValue) == ["A-06.unusedNames"])
            book.expectNoAddress("synthetic", ["secret", "Budget.xlsx"])
        }
    }

    @Test func theListStopsAtItsLimit() async throws {
        let names = (0..<205).map { "<definedName name=\"n_\($0)\">1</definedName>" }.joined()
        let workbook = """
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
            <sheets><sheet name="S" sheetId="1" r:id="r1"/></sheets><definedNames>\(names)</definedNames></workbook>
            """
        try await withFile(zip(smallWorkbook(workbook: workbook, sheet: worksheet)), extension: "xlsx") { url in
            let book = try await ReportedBook(url, language: .ru)
            #expect(book.names.listed.count == NameReport.listLimit)
            #expect(book.names.unlisted == 5)
            #expect(book.names.unusedCount == 205)
            #expect(book.exports[1].contains("И ещё неиспользуемых имён: 5."))
        }
    }

    @Test func aWorkbookWithoutNamesAndLinksHasNoSection() async throws {
        try await withFile(zip(smallWorkbook()), extension: "xlsx") { url in
            let book = try await ReportedBook(url)
            #expect(book.names.total == 0 && book.links.total == 0 && book.findings.isEmpty)
            let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
            let localizer = Localizer(language: .en)
            #expect(NameSection().lines(for: book.names, localizer: localizer, redaction: redaction) == [])
            #expect(LinkSection().lines(for: book.links, localizer: localizer, redaction: redaction) == [])
        }
    }

    /// The findings of the two operations (the table of T11), with the arguments they are given.
    @Test func theFindingsOfTheOperationsHaveWords() {
        let part = TextArgument.part(.contentTypes)
        let number = TextArgument.integer(2)
        var findings: [(String, [TextArgument])] = []
        for module in ["NAME-001", "LINK-001"] {
            let own: [(String, [TextArgument])] = [
                ("nothingUnused", [number]), ("sharedWorkbookHistory", []), ("linkListBroken", []),
                ("unreadablePart", [part, number]), ("tooManyNames", [number]), ("tooManyLinks", [number]),
                ("tooManyMentions", [number]), ("partUnreadable", [part, .literal("malformed")]), ("vba", []),
                ("vbaUnreadable", []), ("activeXBinary", []),
            ]
            findings += own.map { ("finding.\(module).\($0.0)", $0.1) }
        }
        findings += [
            ("finding.NAME-001.indirect", []), ("finding.NAME-001.powerQuery", []),
            ("finding.LINK-001.linkNumberInUnknownPlace", [number]), ("finding.LINK-001.notExternalLink", [part]),
            ("finding.LINK-001.relationshipUsed", [part]), ("finding.LINK-001.linkHasParts", [part, number]),
        ]
        for language in [ReportLanguage.en, .ru] {
            let localizer = Localizer(language: language)
            for (key, arguments) in findings {
                let text = localizer.string(key, arguments)
                // a code left as it is means `ArgumentWording` does not know the key
                if text == key || text.contains("malformed") { Issue.record("no words for \(key)") }
            }
        }
    }

    /// Every finding and every value of the enums the sections name has its words in both languages.
    @Test func everyKeyHasWords() {
        let plain: [String] =
            BookObstacle.allCases.map { "md.obstacle.\($0.rawValue)" }
            + BookWarning.allCases.flatMap { ["md.warning.\($0.rawValue)", "finding.A-06.\($0.rawValue)"] }
            + BookObstacle.allCases.filter { $0 != .unreadablePart }.map { "finding.A-06.\($0.rawValue)" }
            + NameKeepReason.allCases.map { "md.keep.\($0.rawValue)" }
            + LinkStatus.allCases.map { "md.linkStatus.\($0.rawValue)" }
            + ReportedGroup.allCases.map(\.rawValue).map { "md.group.\($0)" }
            + ["finding.A-07.linkNumberInUnknownPlace"]
        let number = TextArgument.integer(2)
        let filled: [(String, [TextArgument])] = [
            ("finding.A-06.unreadablePart", [.part(.contentTypes)]),
            ("finding.A-06.unusedNames", [number, number]),
            ("finding.A-07.unusedLinks", [number, number, .byteCount(3)]),
            ("finding.A-07.heldByNames", [number]),
        ]
        for language in [ReportLanguage.en, .ru] {
            let localizer = Localizer(language: language)
            for (key, arguments) in plain.map({ ($0, []) }) + filled
            where localizer.string(key, arguments) == key {
                Issue.record("no words for \(key)")
            }
        }
    }
}
