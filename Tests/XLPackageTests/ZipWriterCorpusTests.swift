import Foundation
import Testing

@testable import XLPackage

// The writer over the local corpora (never in the repository, absent in CI), as `CorpusTests`:
// XLOPT_CORPUS_PRIVATE / XLOPT_CORPUS_PUBLIC. Only file names and numbers are printed: the private corpus is
// confidential. With XLOPT_WRITER_RECOMPRESS=1 every part up to 256 MiB is also recompressed by libdeflate-9
// (replaced only if smaller), written to a file and checked by the own reader (CRC of every part), by the
// untouched raw bytes and by `zipfile` / `unzip -t`.

private let corpora = ["XLOPT_CORPUS_PRIVATE", "XLOPT_CORPUS_PUBLIC"]
    .compactMap { ProcessInfo.processInfo.environment[$0] }
private let recompress = ProcessInfo.processInfo.environment["XLOPT_WRITER_RECOMPRESS"] == "1"

private struct WriterTotals {
    var files = 0, rejected = 0, identical = 0, withoutGaps = 0
    var recompressed = 0, partsReplaced = 0, partsSkipped = 0, bytesBefore: Int64 = 0, bytesAfter: Int64 = 0
    var failures: [String] = []
}

private func books(in root: String) -> [URL] {
    let skipped: Set = ["json", "md", "png", "mpl", "txt", ""]
    let enumerator = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
    return (enumerator?.allObjects as? [URL] ?? [])
        .filter { !skipped.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
        .sorted { $0.path < $1.path }
}

private func check(_ url: URL, _ totals: inout WriterTotals) async throws {
    typealias W = WriterSupport
    let name = url.lastPathComponent
    guard let opened = try? W.open(url) else {
        totals.rejected += 1
        return
    }

    // no-op: byte for byte, or the source without its unaccounted bytes
    let sink = MemorySink()
    _ = try await opened.writer.write(to: sink, actions: [:]) { _ in .compressed([], crc32: 0, uncompressedSize: 0) }
    let gaps = opened.index.unaccounted.reduce(Int64(0)) { $0 + $1.length }
    if gaps == 0 {
        if sink.bytes == (try Array(Data(contentsOf: url))) {
            totals.identical += 1
        } else {
            totals.failures.append("\(name): no-op differs")
        }
    } else if sink.bytesWritten == opened.index.fileSize - gaps, (try? W.readBack(sink.bytes)) != nil {
        totals.withoutGaps += 1
    } else {
        totals.failures.append("\(name): no-op without gaps")
    }
    guard recompress, opened.index.unaccounted.isEmpty else { return }

    var actions: [Int: ZipEntryAction] = [:]
    for (position, entry) in opened.index.entries.enumerated()
    where entry.part != nil && entry.method == .deflated && entry.uncompressedSize <= Deflater.bufferLimit {
        actions[position] = .replace(onlyIfSmaller: true)
    }
    let outputURL = FileManager.default.temporaryDirectory.appending(path: "xlopt-corpus-\(UUID().uuidString).zip")
    defer { try? FileManager.default.removeItem(at: outputURL) }
    let output = try OutputFile(creating: outputURL)
    var skipped = 0
    let result = try await opened.writer.write(to: output, actions: actions) { position in
        do {
            return try W.libdeflate(W.content(opened, position))
        } catch {
            // unreadable or over the limits of 0.1: an empty buffer is never smaller, the entry stays raw
            skipped += 1
            return .compressed(
                [UInt8](repeating: 0, count: Int(opened.index.entries[position].compressedSize)),
                crc32: 0, uncompressedSize: 0)
        }
    }
    try output.synchronize()
    try output.close()
    totals.recompressed += 1
    totals.partsSkipped += skipped
    totals.partsReplaced += result.entries.filter { $0.outcome == .replaced }.count
    totals.bytesBefore += opened.index.fileSize
    totals.bytesAfter += result.size

    // A part already broken in the source (CRC) is copied raw and stays broken: such books are blocked by
    // `crcMismatchInSource` before any write. Here every part must check as it does in the source.
    let written = try W.open(outputURL)
    let budget = DecompressionBudget(limit: 1 << 36)
    var sourceBroken = false
    for (position, entry) in result.entries.enumerated() {
        var before: PartReadError?
        var after: PartReadError?
        do throws(PartReadError) {
            try opened.package.verify(entryAt: entry.sourceIndex, budget: budget)
        } catch { before = error }
        do throws(PartReadError) {
            try written.package.verify(entryAt: position, budget: budget)
        } catch { after = error }
        sourceBroken = sourceBroken || before != nil
        if before != after { totals.failures.append("\(name): part \(position) \(String(describing: after))") }
    }
    for (position, entry) in result.entries.enumerated() where entry.outcome != .replaced {
        let source = opened.index.raw.entries[entry.sourceIndex]
        let target = written.index.raw.entries[position]
        let length = Int(source.endOffset - source.localOffset)
        guard target.endOffset - target.localOffset == UInt64(length),
            try opened.file.bytes(at: source.localOffset, count: length)
                == written.file.bytes(at: target.localOffset, count: length)
        else {
            totals.failures.append("\(name): raw copy \(position)")
            continue
        }
    }
    if W.pythonAvailable, !sourceBroken, !W.oraclesAccept(outputURL) { totals.failures.append("\(name): oracles") }
}

@Suite struct ZipWriterCorpusTests {
    @Test(.enabled(if: !corpora.isEmpty), arguments: corpora)
    func writerOverTheCorpus(root: String) async throws {
        var totals = WriterTotals()
        for url in books(in: root) {
            totals.files += 1
            do {
                try await check(url, &totals)
            } catch {
                totals.failures.append("\(url.lastPathComponent): \(error)")
            }
        }
        var line =
            "WRITER CORPUS \(URL(filePath: root).lastPathComponent): files \(totals.files), rejected by the reader "
            + "\(totals.rejected), no-op identical \(totals.identical), without gaps \(totals.withoutGaps)"
        if recompress {
            let saved = totals.bytesBefore - totals.bytesAfter
            line +=
                "; recompressed \(totals.recompressed) books, parts replaced \(totals.partsReplaced), "
                + "skipped \(totals.partsSkipped), \(totals.bytesBefore) → \(totals.bytesAfter) bytes "
                + "(−\(totals.bytesBefore > 0 ? saved * 1000 / totals.bytesBefore : 0) ‰)"
        }
        print(([line] + totals.failures.prefix(30).map { "WRITER CORPUS   \($0)" }).joined(separator: "\n"))
        #expect(totals.failures == [])
        #expect(totals.identical > 0)
    }
}
