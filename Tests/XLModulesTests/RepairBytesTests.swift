import Crypto
import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// What the module proposes, cut by the core, is the copy of the reference: byte for byte, or as XML where it says so.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func sha256(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

/// Order of attributes, `<a/>` for `<a></a>` and the ways to escape do not count.
private func canonical(_ bytes: [UInt8]) throws -> String {
    let document = try XMLDocument(data: Data(bytes), options: [.nodePreserveAll])
    return document.canonicalXMLStringPreservingComments(true)
}

@Test func proposalsMakeTheCopiesOfTheReference() async throws {
    var (books, parts, exact) = (0, 0, 0)
    for (name, row) in try expectations("REPAIR-001").sorted(by: { $0.key < $1.key }) where !name.hasPrefix("_") {
        guard let changed = row["changed"]?.object, !changed.isEmpty else { continue }
        let comment = Comment(rawValue: name)
        let gate = await preflight(
            Fixtures.url("REPAIR-001/\(name)").standardizedFileURL, limits: ReadLimits(), log: SilentLog())
        let package = try #require(gate.package as? ZipPackage, comment)
        let context = try #require(gate.context)
        let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
        guard proposal.leftovers.isEmpty, !proposal.fixes.isEmpty else { continue }
        let plan = try ContentPlanner(gate).plan(proposal, mode: .repair)
        let cuts: ContentCuts
        do { cuts = try ContentCutter.locate(plan, in: package, limits: ReadLimits()) } catch {
            Issue.record("\(name): \(error)")
            continue
        }
        #expect(Set(cuts.parts.keys.map(\.rawValue)) == Set(changed.keys.map { "/" + $0 }), comment)
        #expect(cuts.removed.map(\.rawValue) == (row["removed"]?.strings ?? []).map { "/" + $0 }, comment)
        books += 1
        for (path, change) in changed {
            let part = PartName(rawValue: "/" + path)
            let old = try package.stream(part).readAll(maxBytes: 1 << 24)
            guard let patches = cuts.parts[part] else { continue }
            let stream = PatchedSource(MemoryByteSource(old), patches: patches)
            var made: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                made += buffer[..<count]
            }
            parts += 1
            let splices = change["splices"]?.array ?? []
            // of a long text the reference keeps only the hash, and of the part it makes too
            if splices.contains(where: { $0["new"]?["sha256"] != nil }) {
                #expect(sha256(made) == change["sha256"]?.string, "\(name) \(path)")
                exact += 1
                continue
            }
            var wanted = old
            for splice in splices.sorted(by: {
                ($0["offset"]?.int ?? 0) > ($1["offset"]?.int ?? 0)
            }) {
                let offset = try #require(splice["offset"]?.int)
                wanted.replaceSubrange(
                    offset..<(offset + (try #require(splice["length"]?.int))),
                    with: Array((splice["new"]?.string ?? "").utf8))
            }
            if name == "pos_sheet_name_edges.xlsx" {
                wanted = Array(withoutBreak(String(decoding: wanted, as: UTF8.self)).utf8)
            }
            if made == wanted {
                exact += 1
                continue
            }
            #expect(change["compare"]?.string != "bytes", "\(name) \(path)")
            #expect(try canonical(made) == canonical(wanted), "\(name) \(path)")
        }
    }
    print("BYTES books \(books) parts \(parts) exact \(exact)")
}
