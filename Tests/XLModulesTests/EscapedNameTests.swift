import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// O-7: Excel takes the name of a part as it is written, so "sheet 1.xml" and "sheet%201.xml" are two parts. Only the check
// of what a copy may lack takes them for one, and then it refuses more.

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// The fixture with `old` as `entry` in the names of the archive and as `written` in relationships and types.
private func respelled(
    _ fixture: String, _ old: String, entry: String, written: String,
    adding more: [PackagePart] = []
) async throws -> [UInt8] {
    let gate = await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: QuietLog())
    let package = try #require(gate.package)
    let parts = try #require(gate.context).index.parts
    try #require(parts.contains { $0.rawValue.hasSuffix("/" + old) })
    return zip(
        try parts.map { part in
            let bytes = try package.stream(part).readAll(maxBytes: 1 << 20)
            let isRels = part.rawValue.hasSuffix(".rels")
            let name = String(part.rawValue.dropFirst()).replacing(
                "/" + old, with: "/" + entry)
            guard isRels || part == .contentTypes else { return PackagePart(name, bytes: bytes) }
            let text = String(decoding: bytes, as: UTF8.self)
            return PackagePart(name, text.replacing(old, with: written))
        } + more)
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func names(_ url: URL) async throws -> [String] {
    let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
    return try #require(gate.context).index.entries.map(\.entryName)
}

@Suite struct EscapedNameTests {
    @Test func aBookWithAnEscapedNameIsWritten() async throws {
        let source = Fixtures.url("A-09/neg_part_name_escaped.xlsx")
        try await withFolder { folder in
            let target = folder.appending(path: "copy.xlsx")
            let run = try await runPackaging(source, target: target)
            #expect(try #require(run.report, "\(run.status)").l1.passed)
            #expect(try await names(target) == names(source))
        }
    }

    /// Excel does not open it: no copy, as before.
    @Test(arguments: [("calc Chain.xml", "calc%20Chain.xml"), ("calc%20Chain.xml", "calc Chain.xml")])
    func anotherSpellingIsAnotherPart(entry: String, written: String) async throws {
        let book = try await respelled(
            "PKG-003/pos_calcchain.xlsx", "calcChain.xml", entry: entry, written: written)
        try await withFile(book, extension: "xlsx") { source in
            try await withFolder { folder in
                let run = try await runPackaging(source, target: folder.appending(path: "copy.xlsx"))
                #expect(run.status == .blocked([.brokenRelationship]))
            }
        }
    }

    /// A worksheet, whether its links spell the space or "%20"; a space in the name of another part is allowed.
    @Test(arguments: [
        ("sheet1.xml", "sheet 1.xml", [WriteBlocker.spaceInSheetPartName]),
        ("sheet1.xml", "sheet%201.xml", [.brokenRelationship]), ("calcChain.xml", "calc Chain.xml", []),
    ])
    func aSpaceInTheNameOfASheet(old: String, written: String, blockers: [WriteBlocker]) async throws {
        let entry = written.replacing("%20", with: " ")
        let book = try await respelled("PKG-003/pos_calcchain.xlsx", old, entry: entry, written: written)
        try await withFile(book, extension: "xlsx") { source in
            let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
            #expect(gate.policy.writeBlockers.filter { $0 != .partWithoutContentType } == blockers)
            let codes = gate.findings.map(\.code.rawValue)
            #expect(codes.contains("F-01.spaceInSheetPartName") == blockers.contains(.spaceInSheetPartName))
        }
    }

    /// The part goes with its declarations; its namesake in another spelling is another part and stays.
    @Test func theNamesakeStays() async throws {
        let twin = PackagePart("xl/calc Chain.xml", "<other/>")
        let book = try await respelled(
            "PKG-003/pos_calcchain.xlsx", "calcChain.xml", entry: "calc%20Chain.xml", written: "calc%20Chain.xml",
            adding: [twin, stray("../calc Chain.xml", "styles")])
        try await withFile(book, extension: "xlsx") { source in
            try await withFolder { folder in
                let target = folder.appending(path: "copy.xlsx")
                let run = try await runPackaging(source, target: target)
                #expect(try #require(run.report, "\(run.status)").l1.passed)
                let gone = Set(try await names(source)).subtracting(try await names(target))
                #expect(gone == ["xl/calc%20Chain.xml"])
                let copy = await preflight(target, limits: ReadLimits(), log: QuietLog())
                let compared = try #require(try await BookComparison.compare(source: run.gate, copy: copy))
                #expect(compared.partDifferences.isEmpty && compared.expectedAbsenceCount == 1)
            }
        }
    }

    /// The module asks the graph who names the part; L1 reads every `.rels` itself, by a wider rule, and refuses.
    @Test(arguments: [
        ("../calcChain.xml", "calcChain", true), ("../calcChain.xml", "styles", false),
        ("../calc%43hain.xml", "styles", false), ("/xl%2FcalcChain.xml", "styles", false),
        ("%2E%2E/calcChain.xml", "styles", false), ("..\\calcChain.xml", "styles", false),
        ("../calc%2543hain.xml", "styles", true), ("../other.xml", "styles", true),
    ])
    func l1AsksEveryRelationship(target: String, type: String, isWritten: Bool) async throws {
        let more = [stray(target, type)]
        try await expectDeletion(isAllowed: isWritten, more)
    }

    /// What cannot be read may name the part.
    @Test func l1RefusesWithoutAnAnswer() async throws {
        try await expectDeletion(isAllowed: false, [PackagePart("xl/stray/_rels/none.xml.rels", "<Relationships")])
    }

    private func expectDeletion(isAllowed: Bool, _ more: [PackagePart]) async throws {
        let book = try await respelled(
            "PKG-003/pos_calcchain.xlsx", "calcChain.xml", entry: "calcChain.xml", written: "calcChain.xml",
            adding: more)
        try await withFile(book, extension: "xlsx") { source in
            let gate = await preflight(source, limits: ReadLimits(), log: QuietLog())
            let context = try #require(gate.context)
            let package = try #require(gate.package as? ZipPackage)
            let kind = RemovablePart.kind(
                of: PartName(rawValue: "/xl/calcChain.xml"), in: context.graph, package: package,
                witness: PartWitness(package, limits: ReadLimits()), limits: ReadLimits())
            #expect((kind == .calcChain) == isAllowed)
            guard gate.policy.writeBlockers.isEmpty else { return }
            try await withFolder { folder in
                let run = try await runPackaging(source, target: folder.appending(path: "copy.xlsx"))
                if isAllowed {
                    #expect(run.report?.l1.passed == true, "\(run.status)")
                } else if case .executionRefused(.validationFailed(let report)) = run.status {
                    let part = PartName(rawValue: "/xl/calcChain.xml")
                    #expect(report.failures == [L1Failure(.entrySet, .partNotRemovable, subjects: [.part(part)])])
                } else {
                    Issue.record("\(run.status)")
                }
            }
        }
    }

    /// The relationships of a part that is not there: the graph does not read them.
    private func stray(_ target: String, _ type: String) -> PackagePart {
        let schemas = "http://schemas.openxmlformats.org/"
        return PackagePart(
            "xl/stray/_rels/none.xml.rels",
            "<Relationships xmlns=\"\(schemas)package/2006/relationships\"><Relationship Id=\"r1\" "
                + "Type=\"\(schemas)officeDocument/2006/relationships/\(type)\" Target=\"\(target)\"/></Relationships>")
    }
}
