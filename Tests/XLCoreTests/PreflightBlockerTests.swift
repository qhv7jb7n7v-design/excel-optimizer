import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let opcBlockers: Set<WriteBlocker> = [.partWithoutContentType, .brokenRelationship, .unreadableRelationships]

@Suite struct PreflightBlockerTests {
    private func blockers(_ url: URL) async -> [WriteBlocker] {
        await preflight(url, limits: ReadLimits(), log: SilentLog()).policy.writeBlockers
    }

    /// The Python references decide (PKG-001, П-1): Preflight and `SourceIntegrity` together give their list.
    @Test(arguments: ["PKG-001", "PKG-003", "META-001"])
    func fixturesFollowTheReferences(folder: String) async throws {
        let data = try Data(contentsOf: Fixtures.url("\(folder)/expected.json"))
        let expected = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        var checked = 0
        for file in try Fixtures.files(folder) {
            guard let entry = expected[file.lastPathComponent] else { continue }
            let result = await preflight(file, limits: ReadLimits(), log: SilentLog())
            guard result.context != nil else { continue }
            let wanted = Set((entry["writeBlockers"] as? [String] ?? []).compactMap(WriteBlocker.init(rawValue:)))
            let tracked = opcBlockers.union([.crcMismatchInSource])
            let integrity = try SourceIntegrity.verify(result).writeBlockers
            let actual = Set(result.policy.writeBlockers + integrity).intersection(tracked)
            #expect(actual == wanted.intersection(tracked), "\(folder)/\(file.lastPathComponent)")
            checked += 1
        }
        #expect(checked > 0)
    }

    @Test func aPartWithoutContentTypeBlocksTheWrite() async {
        let url = Fixtures.url("PKG-001/excel_image_without_content_type.xlsx")
        #expect(await blockers(url) == [.partWithoutContentType])
        let orphan = Fixtures.url("A-01/pos_no_content_type.xlsx")
        #expect(await blockers(orphan) == [.partWithoutContentType])
    }

    @Test func aTrashItemDoesNotBlockTheWrite() async {
        #expect(await blockers(Fixtures.url("A-09/neg_trash_items.xlsx")) == [])
    }

    @Test func aRelationshipToAMissingPartBlocksTheWrite() async {
        #expect(await blockers(Fixtures.url("PKG-001/excel_dangling_printer_settings.xlsx")) == [.brokenRelationship])
        #expect(await blockers(Fixtures.url("A-01/pos_broken_relationship.xlsx")) == [.brokenRelationship])
    }

    /// "%20" in the archive too: Excel opens it (O-7).
    @Test func anEscapedNameBlocksNothing() async {
        #expect(await blockers(Fixtures.url("A-09/neg_part_name_escaped.xlsx")) == [])
    }

    /// A target that is a fragment (`#Sheet!A1`) is not a part, so it is not a broken relationship.
    @Test func aFragmentTargetBlocksNothing() async {
        #expect(await blockers(Fixtures.url("A-01/pos_hyperlink_fragment.xlsx")) == [])
    }

    @Test func aCleanBookBlocksNothing() async {
        #expect(await blockers(Fixtures.url("A-01/pos_minimal.xlsx")) == [])
    }

    @Test func blockersFollowCrcMismatchInTheOrderOfThePlan() {
        let all = WriteBlocker.allCases
        let crc = all.firstIndex(of: .crcMismatchInSource)
        #expect(crc != nil)
        #expect(all.firstIndex(of: .partWithoutContentType) == crc.map { $0 + 1 })
        #expect(all.firstIndex(of: .brokenRelationship) == crc.map { $0 + 2 })
    }

    /// Any non-root `.rels` that does not read blocks the write, bad XML as well (Р-3); an unreadable one is
    /// also an `analysisOnly` book.
    @Test func anUnreadableRelationshipPartBlocksTheWrite() async throws {
        var parts = smallWorkbook()
        parts[3].data = Array("<Relationships".utf8)
        let result = try await withFile(zip(parts), extension: "xlsx") {
            await preflight($0, limits: ReadLimits(), log: SilentLog())
        }
        #expect(result.policy.writeBlockers == [.unreadableRelationships])
        #expect(result.policy.displayVerdict == .analysisOnly)
        #expect(result.findings.map(\.code.rawValue) == ["F-03.relationshipPartUnreadable"])
    }
}
