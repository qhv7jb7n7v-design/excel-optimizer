import Foundation
import Testing
import XLModules

// Task 2.9 (Q-02) and the automatic part of 2.8 (V-01, V-02) on the open workbooks of Tests/Corpus/public, pinned
// from the night corpus run of 21.12.2026 (`Tools/corpus.py roundtrip` and `noop`). Every writable book:
// - an empty plan copies every part raw: names, order, method, CRC, sizes and the compressed bytes are the source's;
// - every operation with every confirmation (`xlopt optimize --confirm …`) changes only what it must: a part that
//   is neither edited nor recompressed keeps its compressed bytes, a recompressed one its content, the deleted parts
//   are the targets of calcChain, printerSettings and thumbnail relationships, an edited sheet only loses the r:id
//   of those relationships, an edited .rels or [Content_Types].xml only loses whole entries;
// - the same input gives the same bytes twice, and the result has nothing left to gain.
// The ZIP records are read here by their own bytes, not by the package reader of the program.

private let corpus = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")

/// What the whole path gives each open workbook: `nil` means it is not written (rejected or blocked).
private let writable: [String: Bool] = [
    "calamine/chart_sheet_range.xlsx": true,
    "calamine/errors.xlsx": true,
    "calamine/issues.xlsb": true,
    "calamine/macro_sheets.xlsb": true,
    "calamine/picture_richdata.xlsx": true,
    "calamine/pivots.xlsx": true,
    "calamine/vba.xlsm": true,
    "closedxml/Other/Cubes/CubeFromRange-Input.xlsx": true,
    "closedxml/Other/GoogleSheets/file1.xlsx": true,
    "closedxml/TryToLoad/AllShapes.xlsx": true,
    "closedxml/TryToLoad/DialogSheet.xlsx": true,
    "closedxml/TryToLoad/FileWithButton.xlsm": true,
    "poi/SampleSS.strict.xlsx": true,
    "poi/Simple.xlsb": true,
    "poi/SimpleStrict.xlsx": true,
    "poi/poc-shared-strings.xlsx": true,
    "poi/poc-xmlbomb.xlsx": true,
    "poi/test.xltx": true,
    "poi/xmldsign/hello-world-signed.xlsx": true,
    "calamine/cfb_difat_oom.xls": false,
    "calamine/password_protected.xlsx": false,
    "calamine/too_small.xls": false,
    "calamine/zip_local_header_mismatch.xlsx": false,
    "poi/duplicate-filename.xlsx": false,
]

private let writableBooks = writable.filter(\.value).map(\.key).sorted()

/// One ZIP entry as its central record and local header say, with the compressed bytes.
private struct Record: Equatable {
    let name: String
    let method: UInt16
    let crc: UInt32
    let compressed: [UInt8]
    let size: UInt32
}

private func u16(_ data: [UInt8], _ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
private func u32(_ data: [UInt8], _ at: Int) -> Int { u16(data, at) | u16(data, at + 2) << 16 }

/// The entries in central directory order. The open books are small and not ZIP64.
private func records(_ url: URL) throws -> [Record] {
    let data = [UInt8](try Data(contentsOf: url))
    var end = data.count - 22
    while end >= 0, !(data[end] == 0x50 && data[end + 1] == 0x4B && data[end + 2] == 5 && data[end + 3] == 6) {
        end -= 1
    }
    try #require(end >= 0, "no end of central directory")
    let count = u16(data, end + 10)
    var at = u32(data, end + 16)
    var result: [Record] = []
    for _ in 0..<count {
        try #require(u32(data, at) == 0x0201_4B50, "central record without signature")
        let nameLength = u16(data, at + 28)
        let name = String(decoding: data[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)
        let compressed = u32(data, at + 20)
        let local = u32(data, at + 42)
        try #require(compressed != 0xFFFF_FFFF && local != 0xFFFF_FFFF, "ZIP64 is not expected here")
        let start = local + 30 + u16(data, local + 26) + u16(data, local + 28)
        result.append(
            Record(
                name: name, method: UInt16(u16(data, at + 10)), crc: UInt32(u32(data, at + 16)),
                compressed: Array(data[start..<(start + compressed)]), size: UInt32(u32(data, at + 24))))
        at += 46 + nameLength + u16(data, at + 30) + u16(data, at + 32)
    }
    return result
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "roundtrip-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// The elements of one kind in an XML text, as written (`<Relationship …/>`, `<Override …/>`).
private func elements(_ name: String, in text: String) -> [String] {
    let pattern = try? Regex("<(?:\\w+:)?\(name)\\b[^>]*>")
    guard let pattern else { return [] }
    return text.matches(of: pattern).map { String(text[$0.range]) }
}

private func attribute(_ name: String, of element: String) -> String? {
    guard let pattern = try? Regex("\\b\(name)\\s*=\\s*\"([^\"]*)\"") else { return nil }
    return element.firstMatch(of: pattern).flatMap { $0.output[1].substring.map(String.init) }
}

/// Does `after` come from `before` by removing attributes `prefix:id="<one of ids>"`, and nothing else?
private func onlyRelationshipIdRemoved(_ before: [UInt8], _ after: [UInt8], ids: Set<String>) -> Bool {
    var text = String(decoding: before, as: UTF8.self)
    for id in ids {
        guard let pattern = try? Regex("\\s+[\\w.\\-]+:id=\"\(NSRegularExpression.escapedPattern(for: id))\"")
        else { return false }
        text = text.replacing(pattern, with: "")
    }
    return Array(text.utf8) == after
}

/// The uncompressed content of every part, read with the program's package reader.
private func contents(_ url: URL) async throws -> [String: [UInt8]] {
    let gate = await preflight(url, limits: ReadLimits(), log: QuietRoundTripLog())
    let package = try #require(gate.package)
    let context = try #require(gate.context)
    var result: [String: [UInt8]] = [:]
    for entry in context.index.entries {
        guard let part = entry.part else { continue }
        let stream = try package.stream(part)
        var all: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { break }
            all += buffer[0..<count]
        }
        result[entry.entryName] = all
    }
    return result
}

private struct QuietRoundTripLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Relationship types whose targets 0.2 may delete (PKG-003, META-001).
private let deletableTypes = ["/calcChain", "/printerSettings", "/metadata/thumbnail"]

@Suite("Optimization round trip on the open workbooks (2.8 V-01/V-02, 2.9 Q-02)", .serialized)
struct OptimizationRoundTripTests {
    @Test func everyOpenWorkbookHasAnExpectation() throws {
        let walker = FileManager.default.enumerator(at: corpus, includingPropertiesForKeys: nil)
        var found: [String] = []
        let base = corpus.standardizedFileURL.path(percentEncoded: false)
        while let url = walker?.nextObject() as? URL {
            guard ["xlsx", "xlsm", "xlsb", "xltx", "xls"].contains(url.pathExtension.lowercased()) else { continue }
            let path = url.standardizedFileURL.path(percentEncoded: false)
            found.append(String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        #expect(found.sorted() == writable.keys.sorted())
    }

    @Test(arguments: writable.keys.sorted())
    func writableAsPinned(_ path: String) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let row = await runNoop(
            corpus.appending(path: path), target: folder.appending(path: "noop." + (path as NSString).pathExtension))
        #expect((row["status"] as? String == "written") == writable[path], "\(row["status"] ?? "")")
    }

    /// V-01: an empty plan copies every part raw, in the same order; twice, byte for byte the same file.
    @Test(arguments: writableBooks)
    func emptyPlanCopiesEveryPartRaw(_ path: String) async throws {
        let source = corpus.appending(path: path)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appending(path: "first." + source.pathExtension)
        let second = folder.appending(path: "second." + source.pathExtension)
        let row = await runNoop(source, target: first)
        try #require(row["status"] as? String == "written", "\(row)")
        #expect(row["l1Passed"] as? Bool == true)
        #expect(try records(first) == records(source))
        _ = await runNoop(source, target: second)
        #expect(try Data(contentsOf: first) == Data(contentsOf: second), "not deterministic")
    }

    /// A trash item is no part of the workbook: the copy is allowed, passes L1 and has its bytes as they were.
    @Test func aTrashItemIsCopiedAsItIs() async throws {
        let source = Fixtures.url("A-09/neg_trash_items.xlsx")
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "result.xlsx")
        let run = try await runPackaging(source, target: target)
        let report = try #require(run.report, "\(run.status)")
        #expect(report.l1.passed)
        let (before, after) = (try records(source), try records(target))
        #expect(before.map(\.name) == after.map(\.name) && before != after)
        func trash(_ records: [Record]) -> [Record] { records.filter { $0.name.hasPrefix("[trash]/") } }
        #expect(trash(before).count == 1 && trash(before) == trash(after))
        // not only because this one cannot get smaller
        let context = try #require(await preflight(source, limits: ReadLimits(), log: QuietRoundTripLog()).context)
        let offered = RecompressionCandidates(
            index: context.index, trash: context.graph.trashItems, limits: ReadLimits())
        #expect(!offered.candidates.isEmpty && !offered.candidates.contains { $0.rawValue.hasPrefix("/[trash]") })
    }

    /// V-02, Q-02: every operation with every confirmation changes only what it must.
    @Test(arguments: writableBooks)
    func everyOperationChangesOnlyWhatItMust(_ path: String) async throws {
        let source = corpus.appending(path: path)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "result." + source.pathExtension)
        let run = try await runPackaging(source, target: target)
        let report = try #require(run.report, "\(run.status)")
        #expect(report.l1.passed)
        #expect(run.result?.policy.writeBlockers.isEmpty == true)

        let before = try records(source)
        let after = try records(target)
        let kinds = Dictionary(uniqueKeysWithValues: report.parts.map { (bareName($0.part), $0.kind) })
        let kept = Set(after.map(\.name))
        let deleted = Set(before.map(\.name)).subtracting(kept)
        #expect(Set(after.map(\.name)).isSubset(of: Set(before.map(\.name))), "a part was added")
        #expect(before.map(\.name).filter(kept.contains) == after.map(\.name), "the order changed")
        #expect(deleted == Set(kinds.filter { $0.value == .deleted }.keys), "deleted parts are not the reported ones")

        let old = try await contents(source)
        let new = try await contents(target)
        // what each .rels part loses: the relationships to deleted parts, which must be of the deletable types
        var lostIds: [String: Set<String>] = [:]  // owner part -> Ids
        var deletable: Set<String> = []
        for (name, bytes) in old where name.hasSuffix(".rels") {
            let folderOfOwner = (name as NSString).deletingLastPathComponent.replacingOccurrences(of: "_rels", with: "")
            let owner = folderOfOwner + ((name as NSString).lastPathComponent as NSString).deletingPathExtension
            for element in elements("Relationship", in: String(decoding: bytes, as: UTF8.self)) {
                guard let target = attribute("Target", of: element), attribute("TargetMode", of: element) == nil
                else { continue }
                let resolved =
                    target.hasPrefix("/")
                    ? String(target.dropFirst())
                    : (URL(filePath: "/" + folderOfOwner).appending(path: target).standardized.path(
                        percentEncoded: false))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let type = attribute("Type", of: element) ?? ""
                if deletableTypes.contains(where: type.hasSuffix) { deletable.insert(resolved) }
                if deleted.contains(resolved), let id = attribute("Id", of: element) {
                    lostIds[owner.trimmingCharacters(in: CharacterSet(charactersIn: "/")), default: []].insert(id)
                }
            }
        }
        for name in deleted where !name.hasSuffix(".rels") {
            #expect(deletable.contains(name), "deleted \(name), not a target of calcChain, printerSettings, thumbnail")
        }

        let byName = Dictionary(uniqueKeysWithValues: before.map { ($0.name, $0) })
        for record in after {
            let original = try #require(byName[record.name])
            switch kinds[record.name] {
            case nil, .notSmaller:
                #expect(record == original, "\(record.name): untouched, but its compressed bytes changed")
            case .recompressed:
                #expect(new[record.name] == old[record.name], "\(record.name): recompressed, but its content changed")
                #expect(record.compressed.count < original.compressed.count, "\(record.name): not smaller")
            case .edited:
                let was = try #require(old[record.name])
                let now = try #require(new[record.name])
                #expect(was != now, "\(record.name): edited, but the same")
                if record.name == "[Content_Types].xml" || record.name.hasSuffix(".rels") {
                    let kind = record.name.hasSuffix(".rels") ? "Relationship" : "Override"
                    let wasElements = elements(kind, in: String(decoding: was, as: UTF8.self))
                    let nowElements = elements(kind, in: String(decoding: now, as: UTF8.self))
                    #expect(Set(nowElements).isSubset(of: Set(wasElements)), "\(record.name): an entry changed")
                    for gone in Set(wasElements).subtracting(nowElements) {
                        let target = attribute(kind == "Override" ? "PartName" : "Id", of: gone) ?? ""
                        let ownerIds = lostIds[
                            ((record.name as NSString).deletingLastPathComponent
                                .replacingOccurrences(of: "_rels", with: "")
                                + ((record.name as NSString).lastPathComponent as NSString).deletingPathExtension)
                                .trimmingCharacters(in: CharacterSet(charactersIn: "/")), default: []]
                        let expected =
                            kind == "Override"
                            ? deleted.contains(String(target.dropFirst())) : ownerIds.contains(target)
                        #expect(expected, "\(record.name): lost an entry that does not point to a deleted part")
                    }
                } else {
                    let ids = lostIds[record.name, default: []]
                    #expect(!ids.isEmpty, "\(record.name): edited, but none of its relationships was deleted")
                    #expect(onlyRelationshipIdRemoved(was, now, ids: ids), "\(record.name): more than an r:id changed")
                }
            case .deleted:
                Issue.record("\(record.name): reported deleted, but present")
            }
        }

        // the same input, the same bytes; and the result has nothing left to gain
        let again = folder.appending(path: "again." + source.pathExtension)
        _ = try await runPackaging(source, target: again)
        #expect(try Data(contentsOf: target) == Data(contentsOf: again), "not deterministic")
        let second = try await runPackaging(target, target: folder.appending(path: "second." + source.pathExtension))
        #expect(second.opportunities.map(\.id.rawValue) == ["PKG-001"], "the result still offers more")
        if let saved = second.report?.savings.first(where: { $0.id.rawValue == "PKG-001" }) {
            #expect(saved.verdict != .saves, "PKG-001 saves again on its own result")
        }
    }
}
