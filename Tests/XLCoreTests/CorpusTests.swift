import Crypto
import Foundation
import Testing
import XLCore

// Local corpora of real books, never in the repository and absent in CI (design 1.4, 5.5). This is the
// Preflight level; the ZIP level is in XLPackageTests. Only file names and codes are printed: the private
// corpus is confidential.

private let environment = ProcessInfo.processInfo.environment
private let corpora = ["XLOPT_CORPUS_PRIVATE", "XLOPT_CORPUS_PUBLIC"].compactMap { environment[$0] }

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private final class Counter: XMLEventHandler {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }
}

/// One line of `f01_reference_detector.py`.
private struct ReferenceRow: Decodable {
    let file, verdict: String
    let kind: String?
    let strict, signed, zip64: Bool?
}

private struct Totals {
    var files = 0, analyzed = 0, parts = 0, parsed = 0, compared = 0, matched = 0
    var verdicts: [String: Int] = [:]
    var notes: [String: [String]] = [:]  // statistics, not failures
    var differences: [String: [String]] = [:]  // from the reference, explained by a stricter rule
    var violations: [String] = []
    var slowest = (seconds: 0.0, name: "")
}

private func files(in root: String) -> [URL] {
    let skipped: Set = ["json", "md", "png", "mpl", ""]
    let enumerator = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
    return (enumerator?.allObjects as? [URL] ?? [])
        .filter { !skipped.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        .sorted { $0.path < $1.path }
}

/// Rows by file name; names that repeat in one corpus with different answers are not compared.
private func reference() throws -> [String: [ReferenceRow]] {
    guard let path = environment["XLOPT_F01_REFERENCE"] else { return [:] }
    var rows: [String: [ReferenceRow]] = [:]
    for line in String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self).split(separator: "\n") {
        let row = try JSONDecoder().decode(ReferenceRow.self, from: Data(line.utf8))
        rows[row.file, default: []].append(row)
    }
    return rows
}

/// The table of design 1.4 §5.3: how the Swift result differs from a reference row.
private func differences(_ result: PreflightResult, from row: ReferenceRow) -> [String] {
    let format = result.format
    let expected: String =
        switch result.policy.displayVerdict {
        case .supported: "supported"
        case .packageOnly: "package_only"
        case .analysisOnly:
            result.policy.writeBlockers.contains(.extensionMismatch) ? "extension_mismatch" : "analysis_only"
        case .encrypted: "encrypted"
        case .legacyXls: "legacy_xls"
        case .notSpreadsheet: "not_spreadsheet"
        case .corrupted: "corrupted"
        case .unsupported: "unsupported"
        }
    var found: [String] = []
    if expected != row.verdict {
        let why = result.policy.writeBlockers.map(\.rawValue) + format.diagnostics.map { "\($0.key)=\($0.value)" }
        found.append("verdict \(row.verdict) → \(expected) [\(why.joined(separator: " "))]")
    }
    guard format.verdict == .spreadsheet else { return found }
    if let kind = row.kind, format.kind?.rawValue != kind { found.append("kind \(kind)") }
    if let strict = row.strict, (format.conformance == .strict) != strict { found.append("strict \(strict)") }
    if let signed = row.signed, format.isSigned != signed { found.append("signed \(signed)") }
    if let zip64 = row.zip64, format.isZip64 != zip64 { found.append("zip64 \(zip64)") }
    return found
}

private func fingerprint(_ url: URL) throws -> String {
    let digest = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).description
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return "\(digest) \(String(describing: attributes[.modificationDate]))"
}

/// Every part is read to its end (CRC) and every XML part is parsed.
private func readAll(_ context: AnalysisContext, package: any ReadOnlyPackage, name: String, totals: inout Totals) {
    let limits = context.limits
    let reader = XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    for part in context.index.parts {
        totals.parts += 1
        let type = context.graph.contentTypes.contentType(of: part) ?? ""
        do {
            let stream = try package.stream(part)
            while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
            guard type.hasSuffix("xml") || ["rels", "xml", "vml"].contains(part.opcExtension) else { continue }
            _ = try reader.parse(try package.stream(part), handler: Counter())
            totals.parsed += 1
        } catch {
            var code = "\(error)"
            if case PartReadError.xml = error { code = "xml" }
            totals.notes["part .\(part.opcExtension) \(code)", default: []].append(name)
        }
    }
}

private func check(_ url: URL, rows: [ReferenceRow], totals: inout Totals) async throws {
    let name = url.lastPathComponent
    let limits = ReadLimits()
    let before = try fingerprint(url)
    let result = await preflight(url, limits: limits, log: SilentLog())
    let again = await preflight(url, limits: limits, log: SilentLog())
    if result.findings != again.findings || result.format.diagnostics != again.format.diagnostics
        || result.policy.displayVerdict != again.policy.displayVerdict
        || result.context?.sheets.entries != again.context?.sheets.entries
    {
        totals.violations.append("\(name): not deterministic")
    }
    totals.verdicts[result.policy.displayVerdict.rawValue, default: 0] += 1
    for finding in result.findings { totals.notes["finding \(finding.code.rawValue)", default: []].append(name) }

    if let context = result.context, let package = result.package {
        totals.analyzed += 1
        let index = context.index
        let accounted =
            index.entries.reduce(0) { $0 + $1.footprint }
            + index.archiveRecords.reduce(0) { $0 + $1.range.length }
            + index.unaccounted.reduce(0) { $0 + $1.length }
        if accounted != index.fileSize { totals.violations.append("\(name): balance") }
        if context.sheets.source == .partNamesOnly { totals.notes["sheets by part names", default: []].append(name) }
        if context.sheets.entries.contains(where: { $0.part == nil }) {
            totals.notes["sheet without a part", default: []].append(name)
        }
        if !context.graph.orphans.isEmpty { totals.notes["orphan parts", default: []].append(name) }
        if !context.graph.brokenRelationships.isEmpty { totals.notes["broken relationships", default: []].append(name) }
        readAll(context, package: package, name: name, totals: &totals)
    }
    if try fingerprint(url) != before { totals.violations.append("\(name): the source changed") }

    guard let row = rows.first, rows.allSatisfy({ $0.verdict == row.verdict && $0.kind == row.kind }) else { return }
    totals.compared += 1
    let found = differences(result, from: row)
    if found.isEmpty {
        totals.matched += 1
        return
    }
    // rules the reference does not have: unaccounted bytes (owner, A-01), CRC with a data descriptor (R-5),
    // a data descriptor that flag bit 3 promises but that is not there (design 4.2, rule 6),
    // parts without a content type, broken or unreadable relationships (design 2.2, П-1 and Р-3)
    let stricter =
        result.policy.writeBlockers.contains(.unaccountedBytes)
        || result.policy.writeBlockers.contains(.crcMismatchInSource)
        || result.policy.writeBlockers.contains(.partWithoutContentType)
        || result.policy.writeBlockers.contains(.brokenRelationship)
        || result.policy.writeBlockers.contains(.unreadableRelationships)
        || result.format.diagnostics.contains { $0.value == "zip.dataDescriptorMismatch" }
    for difference in found {
        if stricter, difference.hasPrefix("verdict") {
            totals.differences[difference, default: []].append(name)
        } else {
            totals.violations.append("\(name): \(difference)")
        }
    }
}

@Suite struct PreflightCorpusTests {
    @Test(.enabled(if: !corpora.isEmpty), arguments: corpora)
    func preflightOverTheCorpus(root: String) async throws {
        var totals = Totals()
        let rows = try reference()
        let clock = ContinuousClock()
        for url in files(in: root) {
            totals.files += 1
            let start = clock.now
            try await check(url, rows: rows[url.lastPathComponent] ?? [], totals: &totals)
            let seconds = (clock.now - start) / .seconds(1)
            if seconds > totals.slowest.seconds { totals.slowest = (seconds, url.lastPathComponent) }
            if seconds > 60 { totals.violations.append("\(url.lastPathComponent): \(Int(seconds)) s") }
        }
        let label = "PREFLIGHT \(URL(filePath: root).lastPathComponent)"
        var lines = [
            "\(label): files \(totals.files), analyzed \(totals.analyzed), parts \(totals.parts), "
                + "XML parsed \(totals.parsed), compared with the reference \(totals.compared), "
                + "equal \(totals.matched), slowest \(String(format: "%.1f", totals.slowest.seconds)) s "
                + totals.slowest.name,
            "\(label)   verdicts \(totals.verdicts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })",
        ]
        for (title, group) in [("note", totals.notes), ("differs", totals.differences)] {
            for (code, names) in group.sorted(by: { $0.key < $1.key }) {
                let unique = Set(names).sorted()
                lines.append(
                    "\(label)   \(title) \(code): \(names.count) in \(unique.count) files: "
                        + unique.prefix(30).joined(separator: ", "))
            }
        }
        print(lines.joined(separator: "\n"))
        #expect(totals.violations == [])
        #expect(totals.analyzed > 0)
    }
}
