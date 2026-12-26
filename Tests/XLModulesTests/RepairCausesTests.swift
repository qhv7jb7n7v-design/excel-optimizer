import Foundation
import Testing
import XLCore
import XLPackage
import XLReport

@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// "Can be repaired" of the report against the list of fixes the module really makes, book by book.
@Suite struct RepairCausesTests {
    @Test func theReportPromisesWhatTheRepairDoes() async throws {
        // the workbooks are independent; what they give together is checked after the last
        let books = try ["REPAIR-001", "A-09"].flatMap { set in try Fixtures.files(set).map { (set, $0) } }
        let causes = try await atOnce(books) { try await Self.causes($0, $1) }
        let fixed = Set(causes.flatMap(\.fixed))
        let promised = Set(causes.flatMap(\.promised))
        #expect(promised.subtracting(fixed).isEmpty, "\(promised.subtracting(fixed).map(\.rawValue).sorted())")
        // every cause that a kind of fix names is one of a book that was corrected
        let named = Set(FixKind.allCases.flatMap(\.causes))
        #expect(named.subtracting(fixed).isEmpty, "\(named.subtracting(fixed).map(\.rawValue).sorted())")
        #expect(fixed.isSubset(of: named), "\(fixed.subtracting(named).map(\.rawValue).sorted())")
    }

    /// The causes of one workbook: those of a list that can start, and those the report promises to repair.
    private static func causes(
        _ set: String, _ file: URL
    ) async throws -> (fixed: Set<FindingCode>, promised: Set<FindingCode>) {
        let gate = await preflight(file, limits: ReadLimits(), log: SilentLog())
        guard let package = gate.package, let context = gate.context, gate.format.kind != .xlsb else { return ([], []) }
        var findings = gate.findings
        for analyzer in ModuleCatalog.release01 {
            findings += (try? await Self.findings(analyzer, package, context)) ?? []
        }
        let causes = findings.filter { ProblemCatalog.topic(of: $0) == .opening }
        guard !causes.isEmpty, gate.policy.writeScope == .full else { return ([], []) }
        let list = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
        let isRepairable = ProblemCatalog.isRepairable(findings, policy: gate.policy, format: gate.format)
        let name = file.lastPathComponent
        if list.canStart { #expect(isRepairable, "\(set) \(name)") }
        if !isRepairable { #expect(!list.canStart, "\(set) \(name)") }
        // what has no fix at all is never promised, and either the list or the gate of a copy says so
        let isRefused = gate.policy.writeBlockers.contains { $0 != .brokenRelationship }
        for cause in causes where !RepairFixer.mayFix(cause, mainPart: gate.format.mainPart) {
            #expect(
                !isRepairable && (isRefused || !list.leftovers.isEmpty), "\(set) \(name) \(cause.code.rawValue)")
        }
        let codes = Set(causes.map(\.code))
        return (list.canStart ? codes : [], isRepairable ? codes : [])
    }

    private static func findings(
        _ analyzer: some Analyzer, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws -> [Finding] {
        try await analyzer.analyze(package, context: context).findings
    }

    @Test func whatForbidsACopyForbidsThePromise() async throws {
        let gate = await preflight(
            Fixtures.url("REPAIR-001/pos_theme_missing.xlsx"), limits: ReadLimits(), log: SilentLog())
        let main = try #require(gate.format.mainPart)
        func lost(_ source: PartName, _ form: String = "") -> Finding {
            Finding(
                code: FindingCode(rawValue: "A-01.brokenRelationship"), severity: .warning,
                message: LocalizedText(key: "finding.A-01.brokenRelationship\(form)", arguments: []),
                subjects: [.relationship(source: source, id: "rId9")])
        }
        func isRepairable(_ findings: [Finding], _ policy: FormatPolicy? = nil) -> Bool {
            ProblemCatalog.isRepairable(findings, policy: policy ?? gate.policy, format: gate.format)
        }
        #expect(isRepairable([lost(main)]) && !isRepairable([]))
        // the picture of a sheet; the properties go away with another repair, and alone they are no cause
        #expect(!isRepairable([lost(main), lost(PartName(rawValue: "/xl/worksheets/sheet1.xml"))]))
        let properties = lost(PartName(rawValue: "/"), "OfProperties")
        #expect(isRepairable([lost(main), properties]) && !isRepairable([properties]))
        let other = FormatPolicy(
            verdict: .spreadsheet, canAnalyze: true, writeScope: .full,
            writeBlockers: [.brokenRelationship, .extensionMismatch])
        #expect(!isRepairable([lost(main)], other))
    }
}
