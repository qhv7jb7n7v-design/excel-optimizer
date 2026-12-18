import Crypto
import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let sheet = ObjectRef.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))

private func run(_ parts: [PackagePart], budget: Int64? = nil) async throws -> (PreflightResult, SourceIntegrityReport)
{
    try await withFile(zip(parts), extension: "xlsx") { url in
        let result = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let report =
            try budget.map { try SourceIntegrity.verify(result, budgetBytes: $0) } ?? SourceIntegrity.verify(result)
        return (result, report)
    }
}

@Suite struct SourceIntegrityTests {
    @Test func anUndamagedBookHasNothingToReport() async throws {
        let bytes = zip(smallWorkbook())
        let (result, report) = try await withFile(bytes, extension: "xlsx") { url in
            let result = await preflight(url, limits: ReadLimits(), log: SilentLog())
            return (result, try SourceIntegrity.verify(result))
        }
        #expect(report.partsChecked == 5)
        #expect(report.damaged == [] && report.unverified == [] && report.findings == [])
        #expect(report.writeBlockers == [])
        let expected = SHA256.hash(data: Data(bytes)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        #expect(report.sha256 == expected)
        #expect(result.policy.writeBlockers == [])
    }

    /// The sheet is not read by Preflight: only the full check sees it (`neg_crc_mismatch`).
    @Test(arguments: [Damage.crc, .size, .inflate])
    func aDamagedSheetBlocksTheWrite(damage: Damage) async throws {
        var parts = smallWorkbook()
        damage.apply(to: &parts[4])
        let (result, report) = try await run(parts)
        #expect(result.policy.writeBlockers == [])
        #expect(report.damaged == [PartName(rawValue: "/xl/worksheets/sheet1.xml")])
        #expect(report.writeBlockers == [.crcMismatchInSource])
        #expect(report.findings.map(\.code.rawValue) == ["F-02.crcMismatch"])
        #expect(report.findings.first?.subjects == [sheet])
        #expect(report.findings.first?.severity == .warning)
    }

    /// Preflight reported this part already: the file gets one finding, not two.
    @Test func aPartReportedByPreflightIsNotReportedTwice() async throws {
        var parts = smallWorkbook()
        Damage.crc.apply(to: &parts[3])
        parts[4].crc = 1
        let (result, report) = try await run(parts)
        #expect(result.findings.map(\.code.rawValue).contains("F-02.crcMismatch"))
        #expect(report.damaged.count == 2)
        #expect(report.findings.count == 1)
        #expect(report.findings.first?.subjects == [sheet])
    }

    @Test func aBadBookStillGetsItsHash() async throws {
        var parts = smallWorkbook()
        parts[4].crc = 1
        let (_, report) = try await run(parts)
        #expect(report.sha256.count == 64)
    }

    /// What cannot be proven is not copied: the budget of the check is spent.
    @Test func partsPastTheBudgetAreUnverifiedAndBlock() async throws {
        let (_, report) = try await run(smallWorkbook(), budget: 10)
        #expect(!report.unverified.isEmpty)
        #expect(report.damaged == [])
        #expect(report.findings == [])
        #expect(report.writeBlockers == [.crcMismatchInSource])
    }

    @Test func aRejectedFileHasNoPackage() async throws {
        let result = try await withFile([1, 2, 3], extension: "xlsx") { url in
            await preflight(url, limits: ReadLimits(), log: SilentLog())
        }
        #expect(throws: SourceIntegrityError.notAnArchive) { try SourceIntegrity.verify(result) }
    }
}
