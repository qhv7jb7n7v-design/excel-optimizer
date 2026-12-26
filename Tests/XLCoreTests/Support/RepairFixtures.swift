import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

/// The books of REPAIR-001 and what a right copy of each is (`expected.json`, made in Python). The copy is put together
/// here from the bytes of that file, never by our writer.
struct RepairFixture: Sendable, CustomTestStringConvertible {
    struct Splice: Decodable, Sendable {
        let offset, length: Int
        let new: New
    }

    enum New: Decodable, Sendable {
        case text(String)
        /// A long one: only its digest is written down.
        case digest(String)

        init(from decoder: any Decoder) throws {
            struct Long: Decodable { let sha256: String }
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                self = .text(text)
            } else {
                self = .digest(try Long(from: decoder).sha256)
            }
        }

        /// The only long pieces are texts cut behind a blank: ">" and the start of the text, with `xml:space` before it.
        func bytes(insteadOf old: ArraySlice<UInt8>) throws -> [UInt8] {
            switch self {
            case .text(let text): return Array(text.utf8)
            case .digest(let digest):
                let copies = (32_700...32_768).map { Array(" xml:space=\"preserve\"".utf8) + old.prefix($0) }
                return try #require(
                    copies.last { copy in
                        SHA256.hash(data: copy).map { String(format: "%02x", $0) }.joined() == digest
                    })
            }
        }
    }

    struct Edit: Decodable, Sendable {
        let at, cause, loss, part: String
        /// Empty for a long text: only its digest is written down.
        let before: String

        private enum CodingKeys: CodingKey { case at, cause, loss, part, before }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            at = try values.decode(String.self, forKey: .at)
            cause = try values.decode(String.self, forKey: .cause)
            loss = try values.decode(String.self, forKey: .loss)
            part = try values.decode(String.self, forKey: .part)
            before = (try? values.decode(String.self, forKey: .before)) ?? ""
        }
    }

    struct Extra: Decodable, Sendable {
        let book, kind, part, old, new, why: String
        let offset: Int
    }

    fileprivate struct Changed: Decodable {
        let splices: [Splice]
    }

    fileprivate struct Expected: Decodable {
        let changed: [String: Changed]
        let copy, recalculate: Bool
        let edits: [Edit]
        let removed: [String]
    }

    let name: String
    let splices: [String: [Splice]]
    let edits: [Edit]
    let removed: [String]
    let recalculates: Bool

    var testDescription: String { name }

    private static let folder = "REPAIR-001"

    static func all() throws -> [RepairFixture] {
        let books = try JSONSerialization.jsonObject(with: Data(contentsOf: Fixtures.url("\(folder)/expected.json")))
        var fixtures: [RepairFixture] = []
        for (name, value) in books as? [String: Any] ?? [:] where !name.hasPrefix("_") {
            let expected = try JSONDecoder().decode(
                Expected.self, from: JSONSerialization.data(withJSONObject: value))
            guard expected.copy else { continue }
            fixtures.append(
                RepairFixture(
                    name: name, splices: expected.changed.mapValues(\.splices), edits: expected.edits,
                    removed: expected.removed, recalculates: expected.recalculate))
        }
        return fixtures.sorted { $0.name < $1.name }
    }

    static func extras() throws -> [Extra] {
        struct File: Decodable { let _extraChanges: [Extra] }
        return try JSONDecoder().decode(
            File.self, from: Data(contentsOf: Fixtures.url("\(folder)/expected.json"))
        )._extraChanges
    }

    var source: [PackagePart] {
        get throws {
            let url = Fixtures.url(Self.folder).appending(path: name).standardized
            return try PairFiles.parts(of: url)
        }
    }

    /// `edit`: a last change of the parts, for a copy that must be refused.
    func books(_ edit: (inout [PackagePart]) throws -> Void = { _ in }) throws -> PairedBooks {
        let source = try source
        var copy: [PackagePart] = []
        for var part in source where !removed.contains(part.name) {
            for splice in (splices[part.name] ?? []).sorted(by: { $0.offset > $1.offset }) {
                let range = splice.offset..<(splice.offset + splice.length)
                part.data.replaceSubrange(range, with: try splice.new.bytes(insteadOf: part.data[range]))
            }
            copy.append(part)
        }
        try edit(&copy)
        return try PairFiles.books(source, copy)
    }
}

enum PairFiles {
    /// Every entry, unpacked.
    static func parts(of url: URL) throws -> [PackagePart] {
        let package = try open(url)
        return try package.index.entries.map { entry in
            var part = PackagePart(entry.entryName, "")
            if let name = entry.part, entry.uncompressedSize > 0 {
                part.data = [UInt8](repeating: 0, count: Int(entry.uncompressedSize))
                _ = try package.stream(name).fill(&part.data)
            }
            return part
        }
    }

    static func open(_ url: URL) throws -> ZipPackage { try open(try ReadOnlyFile(url: url)) }

    static func open(_ file: ReadOnlyFile) throws -> ZipPackage {
        let limits = ReadLimits()
        return ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    }

    static func books(_ old: [PackagePart], _ new: [PackagePart]) throws -> PairedBooks {
        try PairedBooks(
            source: try open(ReadOnlyFile(bytes: zip(old))), copy: ReadOnlyFile(bytes: zip(new)), limits: ReadLimits())
    }

    /// The text of a part in UTF-8, whatever it is written in.
    static func text(_ part: PartName, _ package: L2Package) throws -> [UInt8] {
        let view = XMLUTF8View(try package.stream(part))
        var (bytes, buffer): ([UInt8], [UInt8]) = ([], [UInt8](repeating: 0, count: 1 << 16))
        while true {
            let count = try view.fill(&buffer)
            if count == 0 { return bytes }
            bytes += buffer[..<count]
        }
    }
}
