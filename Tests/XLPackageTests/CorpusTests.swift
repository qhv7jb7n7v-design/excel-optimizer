import Foundation
import Testing

@testable import XLPackage

// Local corpora of real books, never in the repository and absent in CI (design 5.5). This is the ZIP and
// XML level; the Preflight level arrives with task T13. Only file names and codes are printed: the private
// corpus is confidential.

private let corpora = ["XLOPT_CORPUS_PRIVATE", "XLOPT_CORPUS_PUBLIC"]
    .compactMap { ProcessInfo.processInfo.environment[$0] }

private final class Counter: XMLEventHandler {
    var elements = 0

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        elements += 1
        return .proceed
    }
}

private struct CorpusTotals {
    var files = 0, notZip = 0, opened = 0, parts = 0, parsed = 0
    var rejected: [String: [String]] = [:]
    var partErrors: [String: [String]] = [:]
    var violations: [String] = []
    var slowest = (seconds: 0.0, name: "")
}

private func files(in root: String) -> [URL] {
    let skipped: Set = ["json", "md", "png", "mpl", ""]
    let enumerator = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
    return (enumerator?.allObjects as? [URL] ?? [])
        .filter { !skipped.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
        .sorted { $0.path < $1.path }
}

private func check(_ url: URL, _ totals: inout CorpusTotals) throws {
    let name = url.lastPathComponent
    let file = try ReadOnlyFile(url: url)
    guard file.size >= 2, try file.bytes(at: 0, count: 2) == [0x50, 0x4B] else {
        totals.notZip += 1
        return
    }
    let limits = ReadLimits()
    let index: PackageIndex
    do throws(ZipStructureError) {
        index = try ZipArchiveReader.read(file, limits: limits)
    } catch {
        totals.rejected["\(error)", default: []].append(name)
        return
    }
    totals.opened += 1
    if !isBalanced(index) { totals.violations.append("\(name): balance") }
    if !index.unaccounted.isEmpty { totals.partErrors["unaccounted bytes", default: []].append(name) }

    let package = ZipPackage(
        file: file, index: index, limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    let reader = XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    for part in index.parts {
        totals.parts += 1
        do {
            let stream = try package.stream(part)
            while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
        } catch let error as PartReadError {
            totals.partErrors["read \(error)", default: []].append(name)
            continue
        }
        guard ["xml", "rels", "vml"].contains(part.rawValue.split(separator: ".").last?.lowercased() ?? "")
        else { continue }
        do {
            _ = try reader.parse(try package.stream(part), handler: Counter())
            totals.parsed += 1
        } catch let error as PartReadError {
            var code = "\(error)"
            if case .xml = error { code = "xml" }
            let kind = part.rawValue.split(separator: ".").last?.lowercased() ?? ""
            totals.partErrors["parse .\(kind) \(code)", default: []].append(name)
        }
    }
}

@Suite struct CorpusTests {
    @Test(.enabled(if: !corpora.isEmpty), arguments: corpora)
    func zipAndXMLOverTheCorpus(root: String) throws {
        var totals = CorpusTotals()
        let clock = ContinuousClock()
        for url in files(in: root) {
            totals.files += 1
            var failure: (any Error)?
            let elapsed = clock.measure {
                do { try check(url, &totals) } catch { failure = error }
            }
            // only expected error types are caught inside `check`; anything else is a failure
            if let failure { totals.violations.append("\(url.lastPathComponent): \(failure)") }
            let seconds = elapsed / .seconds(1)
            if seconds > totals.slowest.seconds { totals.slowest = (seconds, url.lastPathComponent) }
            if seconds > 60 { totals.violations.append("\(url.lastPathComponent): \(Int(seconds)) s") }
        }
        var lines = [
            "CORPUS \(URL(filePath: root).lastPathComponent): files \(totals.files), not ZIP \(totals.notZip), "
                + "opened \(totals.opened), parts \(totals.parts), XML parsed \(totals.parsed), "
                + "slowest \(String(format: "%.1f", totals.slowest.seconds)) s \(totals.slowest.name)"
        ]
        for (title, group) in [("rejected", totals.rejected), ("part", totals.partErrors)] {
            for (code, names) in group.sorted(by: { $0.key < $1.key }) {
                let unique = Set(names).sorted()
                lines.append(
                    "CORPUS   \(title) \(code): \(names.count) in \(unique.count) files: "
                        + unique.prefix(30).joined(separator: ", "))
            }
        }
        print(lines.joined(separator: "\n"))
        #expect(totals.violations == [])
        #expect(totals.opened > 0)
    }
}
