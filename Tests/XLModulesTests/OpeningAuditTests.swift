import Foundation
import Testing
import XLCore
import XLPackage
import XLReport

@testable import XLModules

// The diagnosis that has the last word on a repaired workbook, on the fixtures of the cards.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func isCause(_ finding: Finding) -> Bool { ProblemCatalog.topic(of: finding) == .opening }

private let audit = OpeningAudit(isCause: isCause)

private func open(_ path: String) async -> PreflightResult {
    await preflight(Fixtures.url(path), limits: ReadLimits(), log: SilentLog())
}

private func files(of folder: String, _ prefix: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: Fixtures.url(folder).path)
        .filter { $0.hasPrefix(prefix) && $0 != "expected.json" }.sorted().map { folder + "/" + $0 }
}

private struct Failing: Analyzer {
    let id = ModuleID(rawValue: "A-99")
    func analyze(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> AnalyzerOutput<OpeningReport>
    { throw PartReadError.io(errno: 5) }
}

@Suite struct OpeningAuditTests {
    /// A cause that joins the topic with an analyzer of its own must join the audit too.
    @Test func everyAnalyzerOfTheTopicTakesPart() {
        let mine = OpeningAudit.analyzers.map(\.id.rawValue)
        for kind in ProblemCatalog.kinds where kind.topic == .opening {
            // F-01: the findings of the opened file itself, which the audit always looks at
            #expect((mine + ["F-01"]).contains { kind.code.rawValue.hasPrefix($0 + ".") }, "\(kind.code.rawValue)")
        }
        #expect(
            Set(mine).isSubset(of: ModuleCatalog.release01.map(\.id.rawValue)), "\(mine)")
    }

    /// The same answer as the warning of "Problems", on every fixture of the repair and of the diagnosis.
    @Test(arguments: ["REPAIR-001", "A-09"]) func itSaysWhatProblemsSays(folder: String) async throws {
        var refused = 0
        for file in try files(of: folder, "") where !file.hasSuffix(".xlsb") {
            let book = await open(file)
            guard let package = book.package, let context = book.context else { continue }
            var findings = book.findings
            for analyzer in ModuleCatalog.release01 {
                findings += (try? await Self.findings(analyzer, package, context)) ?? []
            }
            let expected = Set(findings.filter(isCause).map(\.code))
            let found = await audit.audit(book).compactMap { failure -> FindingCode? in
                if case .causeRemains(let code, let count) = failure, count > 0 { code } else { nil }
            }
            #expect(Set(found) == expected && found.count == expected.count, "\(file)")
            if !expected.isEmpty { refused += 1 }
        }
        #expect(refused > 20)
    }

    private static func findings(
        _ analyzer: some Analyzer, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws -> [Finding] {
        try await analyzer.analyze(package, context: context).findings
    }

    @Test func anOrdinaryWorkbookPasses() async {
        #expect(await audit.audit(open("PKG-003/pos_calcchain.xlsx")).isEmpty)
        #expect(await audit.audit(open("RANGE-001/pos_cell_filename.xlsx")).isEmpty)
    }

    @Test func whatCannotBeReadIsNoPermission() async {
        let missing = await open("REPAIR-001/no such file.xlsx")
        #expect(await audit.audit(missing) == [.unreadable(nil)])
        let book = await open("PKG-003/pos_calcchain.xlsx")
        #expect(await OpeningAudit(analyzers: [Failing()], isCause: isCause).audit(book) == [.unreadable(nil)])
    }
}
