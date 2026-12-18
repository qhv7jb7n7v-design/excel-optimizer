import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

enum Damage: CaseIterable {
    case crc, size, inflate, badXML

    func apply(to part: inout PackagePart) {
        switch self {
        case .crc: part.crc = 1
        case .size:  // a stored deflate block that gives one byte less than declared
            let count = part.data.count
            part.method = 8
            part.declaredSize = count + 1
            let length = [UInt8(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 8)]
            part.data = [0x01] + length + length.map { ~$0 } + part.data
        case .inflate:  // block type 3 does not exist
            part.method = 8
            part.data = [0x07, 0, 0, 0]
        case .badXML: part.data = Array("<Relationships".utf8)
        }
    }
}

@Suite struct PreflightDamageTests {
    /// Damaged data in a metadata part reaches the policy: a raw copy would carry it on (ADR-0001).
    /// Bad XML blocks the write too since design 2.2, R-3: its relationships are unknown (`unreadableRelationships`).
    @Test(arguments: Damage.allCases)
    func aDamagedRelationshipPart(damage: Damage) async throws {
        var parts = smallWorkbook()
        damage.apply(to: &parts[3])
        let result = try await withFile(zip(parts), extension: "xlsx") {
            await preflight($0, limits: ReadLimits(), log: SilentLog())
        }
        let part = ObjectRef.part(PartName(rawValue: "/xl/_rels/workbook.xml.rels"))
        let blocked = damage != .badXML
        let blockers: [WriteBlocker] =
            blocked ? [.crcMismatchInSource, .unreadableRelationships] : [.unreadableRelationships]
        #expect(result.context != nil)
        #expect(result.policy.displayVerdict == .analysisOnly)
        #expect(result.policy.writeBlockers == blockers)
        let codes = result.findings.map(\.code.rawValue)
        #expect(codes == (blocked ? ["F-02.crcMismatch"] : []) + ["F-03.relationshipPartUnreadable"])
        #expect(result.findings.allSatisfy { $0.subjects == [part] })
    }

    @Test func theUndamagedPackageHasNothingToReport() async throws {
        let result = try await withFile(zip(smallWorkbook()), extension: "xlsx") {
            await preflight($0, limits: ReadLimits(), log: SilentLog())
        }
        #expect(result.policy.displayVerdict == .supported)
        #expect(result.findings == [])
        #expect(result.context?.sheets.entries.map(\.part?.rawValue) == ["/xl/worksheets/sheet1.xml"])
    }
}
