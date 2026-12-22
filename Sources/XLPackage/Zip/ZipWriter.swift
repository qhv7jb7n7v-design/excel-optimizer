/// A sink whose bytes can be rewritten and cut: the output file (`OutputFile`). The writer uses it to fill in
/// the header of a streamed entry after its data, and to drop an entry that did not get smaller.
package protocol PositionalByteSink: ByteSink {
    /// Rewrites bytes already written; `offset + bytes.count <= bytesWritten`.
    func overwrite(_ bytes: [UInt8], at offset: Int64) throws
    /// Sets the length: bytes from `length` on are dropped (or, past the end, zeros are added).
    func truncate(to length: Int64) throws
}

/// What happens to one entry. Entries without an action are copied raw.
package enum ZipEntryAction: Sendable, Equatable {
    case delete
    /// New data from the replacement provider. With `onlyIfSmaller` (PKG-001) the entry is replaced only if the
    /// new compressed size is strictly smaller and still within the ratio limit, otherwise copied raw; an edited part is always replaced.
    case replace(onlyIfSmaller: Bool)
}

/// New compressed data of a replaced entry: raw deflate, method 8.
package enum ZipReplacementData {
    /// Ready buffer (libdeflate, parts up to 256 MiB).
    case compressed([UInt8], crc32: UInt32, uncompressedSize: UInt64)
    /// Streamed (zlib above 256 MiB): writes raw deflate into the sink and returns the CRC and size of the
    /// uncompressed data. On a sink that is not positional it is called twice — first into a counter — and
    /// must give the same bytes both times.
    case stream((any ByteSink) throws -> ZipStreamSummary)
}

package struct ZipStreamSummary: Sendable, Equatable {
    package let crc32: UInt32
    package let uncompressedSize: UInt64

    package init(crc32: UInt32, uncompressedSize: UInt64) {
        self.crc32 = crc32
        self.uncompressedSize = uncompressedSize
    }
}

package struct ZipWrittenEntry: Sendable, Equatable {
    package enum Outcome: String, Sendable { case copied, replaced, notSmaller }

    package let sourceIndex: Int  // central-directory index in the source
    package let outcome: Outcome
    package let localOffset: UInt64  // in the sink
    package let compressedSize, uncompressedSize: UInt64
    package let crc32: UInt32
}

package struct ZipWriteResult: Sendable, Equatable {
    /// Bytes the archive took in the sink.
    package let size: Int64
    /// Written entries in central-directory order (deleted ones left out).
    package let entries: [ZipWrittenEntry]
    /// A value no longer fitted in 32 bits and ZIP64 records or fields were added.
    package let becameZip64: Bool
}

/// Writes a package from the source archive and one action per entry (design 2.2, 3.1; ADR-0001).
///
/// Entries are written in the physical order of the source, the directory in the directory order of the source.
/// Untouched entries — local header, data, data descriptor — are copied raw, their directory records keep every
/// byte but the offset. Unaccounted bytes of the source are not carried. Offsets are positions in the sink:
/// the archive starts where the sink stands. Same input, actions and codec versions give the same bytes.
package struct ZipWriter {
    private static let chunkSize = 1 << 20

    package let source: ReadOnlyFile
    package let index: PackageIndex
    /// The limits the result is read with later: recompression must not take a part over the ratio.
    private let limits: ReadLimits

    package init(source: ReadOnlyFile, index: PackageIndex, limits: ReadLimits = ReadLimits()) {
        self.source = source
        self.index = index
        self.limits = limits
    }

    /// `replace(onlyIfSmaller: true)` with this outcome copies the entry raw: the new data is not smaller, or a
    /// reader that takes the source part would refuse the new one (ADR-0009, item 2).
    package func keepsSource(_ entry: Int, compressed: UInt64, uncompressed: UInt64) -> Bool {
        let raw = index.raw.entries[entry]
        if compressed >= raw.compressedSize { return true }
        return isReadable(entry)
            && !limits.acceptsRatio(
                uncompressed: Int64(clamping: uncompressed), compressed: Int64(clamping: compressed))
    }

    /// The source part is within the ratio limit.
    package func isReadable(_ entry: Int) -> Bool {
        let raw = index.raw.entries[entry]
        return limits.acceptsRatio(
            uncompressed: Int64(clamping: raw.uncompressedSize), compressed: Int64(clamping: raw.compressedSize))
    }

    /// Directory index of a part (ASCII case-insensitive), for building the actions.
    package func entry(of part: PartName) -> Int? {
        index.position(of: part)
    }

    /// - Parameters:
    ///   - actions: by central-directory index of the source.
    ///   - replacement: asked once per replaced entry, in physical order.
    ///   - progress: source bytes handled so far (entries copied or replaced), after each chunk and entry.
    package func write(
        to sink: some ByteSink,
        actions: [Int: ZipEntryAction],
        replacement: (Int) async throws -> ZipReplacementData,
        progress: (Int64) -> Void = { _ in }
    ) async throws -> ZipWriteResult {
        let raw = index.raw
        for (entry, action) in actions {
            guard raw.entries.indices.contains(entry) else { throw ZipWriterError.invalidAction(entry: entry) }
            if case .replace = action {
                guard index.entries[entry].part != nil else { throw ZipWriterError.invalidAction(entry: entry) }
                guard raw.entries[entry].uncompressedSize < UInt64(zipSentinel32) else {
                    throw ZipWriterError.partTooLargeToReplace(entry: entry)
                }
            }
        }

        let start = sink.bytesWritten
        var written: [Int: ZipWrittenEntry] = [:]
        var handled: Int64 = 0
        for entry in index.physicalOrder {
            try checkCancellation()
            let rawEntry = raw.entries[entry]
            switch actions[entry] {
            case .delete:
                continue
            case .replace(let onlyIfSmaller):
                let data = try await replacement(entry)
                written[entry] = try writeReplaced(
                    entry, data: data, onlyIfSmaller: onlyIfSmaller, to: sink, handled: handled, progress: progress)
            case nil:
                let offset = UInt64(sink.bytesWritten)
                try copyRaw(rawEntry, to: sink, handled: handled, progress: progress)
                written[entry] = ZipWrittenEntry(
                    sourceIndex: entry, outcome: .copied, localOffset: offset,
                    compressedSize: rawEntry.compressedSize, uncompressedSize: rawEntry.uncompressedSize,
                    crc32: rawEntry.central.crc32)
            }
            handled += Int64(rawEntry.endOffset - rawEntry.localOffset)
            progress(handled)
        }

        // Central directory in the source's directory order.
        let centralOffset = UInt64(sink.bytesWritten)
        var directory = ZipBytes()
        var becameZip64 = false
        var ordered: [ZipWrittenEntry] = []
        for (entry, rawEntry) in raw.entries.enumerated() {
            guard let item = written[entry] else { continue }
            var header = rawEntry.central
            var values = ZipWriterLayout.CentralValues(
                uncompressedSize: rawEntry.uncompressedSize, compressedSize: rawEntry.compressedSize,
                localOffset: item.localOffset)
            if item.outcome == .replaced {
                header.flags &= ~(0x8 | ZipWriterLayout.deflateOptionBits)
                header.versionNeeded = max(header.versionNeeded, ZipWriterLayout.deflateVersionNeeded)
                header.method = 8
                header.crc32 = item.crc32
                values.compressedSize = item.compressedSize
                values.uncompressedSize = item.uncompressedSize
            }
            let record = try ZipWriterLayout.centralRecord(header, entry: entry, values: values)
            becameZip64 = becameZip64 || record.becameZip64
            ZipWriterLayout.encode(record.header, into: &directory)
            ordered.append(item)
        }
        try sink.write(directory.bytes)

        let end = ZipWriterLayout.endRecords(
            source: raw, entries: UInt64(ordered.count), centralSize: UInt64(directory.bytes.count),
            centralOffset: centralOffset, forceZip64: becameZip64)
        try sink.write(end.bytes)
        return ZipWriteResult(
            size: sink.bytesWritten - start, entries: ordered, becameZip64: becameZip64 || end.becameZip64)
    }

    // MARK: Entries

    private func checkCancellation() throws(ZipWriterError) {
        if Task.isCancelled { throw .cancelled }
    }

    /// Local header + data + descriptor, in chunks of 1 MiB through `pread`.
    private func copyRaw(
        _ entry: RawZipEntry, to sink: some ByteSink, handled: Int64, progress: (Int64) -> Void
    ) throws {
        var offset = entry.localOffset
        let end = entry.endOffset
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 1)
        defer { buffer.deallocate() }
        while offset < end {
            try checkCancellation()
            let count = Int(min(UInt64(Self.chunkSize), end - offset))
            let chunk = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<count])
            do throws(ZipStructureError) {
                try source.read(at: offset, into: chunk)
            } catch {
                throw ZipWriterError.sourceRead(error)
            }
            try sink.write(UnsafeRawBufferPointer(chunk))
            offset += UInt64(count)
            progress(handled + Int64(offset - entry.localOffset))
        }
    }

    private func writeReplaced(
        _ entry: Int, data: ZipReplacementData, onlyIfSmaller: Bool, to sink: some ByteSink, handled: Int64,
        progress: (Int64) -> Void
    ) throws -> ZipWrittenEntry {
        let rawEntry = index.raw.entries[entry]
        let offset = UInt64(sink.bytesWritten)

        func keepRaw() throws -> ZipWrittenEntry {
            try copyRaw(rawEntry, to: sink, handled: handled, progress: progress)
            return ZipWrittenEntry(
                sourceIndex: entry, outcome: .notSmaller, localOffset: offset,
                compressedSize: rawEntry.compressedSize, uncompressedSize: rawEntry.uncompressedSize,
                crc32: rawEntry.central.crc32)
        }
        func header(crc32: UInt32, compressed: UInt64, uncompressed: UInt64) throws -> [UInt8] {
            ZipWriterLayout.encode(
                try ZipWriterLayout.replacedLocalHeader(
                    rawEntry.local,
                    directoryUsesZip64Sizes: rawEntry.central.compressedSize == zipSentinel32
                        || rawEntry.central.uncompressedSize == zipSentinel32,
                    entry: entry, crc32: crc32, compressedSize: compressed, uncompressedSize: uncompressed))
        }
        func replaced(_ crc32: UInt32, _ compressed: UInt64, _ uncompressed: UInt64) -> ZipWrittenEntry {
            ZipWrittenEntry(
                sourceIndex: entry, outcome: .replaced, localOffset: offset, compressedSize: compressed,
                uncompressedSize: uncompressed, crc32: crc32)
        }

        switch data {
        case .compressed(let bytes, let crc32, let uncompressedSize):
            let compressed = UInt64(bytes.count)
            if onlyIfSmaller, keepsSource(entry, compressed: compressed, uncompressed: uncompressedSize) {
                return try keepRaw()
            }
            try sink.write(try header(crc32: crc32, compressed: compressed, uncompressed: uncompressedSize))
            try sink.write(bytes)
            return replaced(crc32, compressed, uncompressedSize)

        case .stream(let produce):
            if let positional = sink as? any PositionalByteSink {
                // The header has the same length whatever the values: write it, stream, then fill it in.
                let placeholder = try header(crc32: 0, compressed: 0, uncompressed: 0)
                try positional.write(placeholder)
                let dataStart = positional.bytesWritten
                let summary = try produce(positional)
                let compressed = UInt64(positional.bytesWritten - dataStart)
                if onlyIfSmaller, keepsSource(entry, compressed: compressed, uncompressed: summary.uncompressedSize) {
                    try positional.truncate(to: Int64(offset))
                    return try keepRaw()
                }
                let final = try header(
                    crc32: summary.crc32, compressed: compressed, uncompressed: summary.uncompressedSize)
                try positional.overwrite(final, at: Int64(offset))
                return replaced(summary.crc32, compressed, summary.uncompressedSize)
            }
            // Append-only sink (counter, memory): measure first, then write with known sizes.
            let counter = CountingSink()
            let measured = try produce(counter)
            let compressed = UInt64(counter.bytesWritten)
            if onlyIfSmaller, keepsSource(entry, compressed: compressed, uncompressed: measured.uncompressedSize) {
                return try keepRaw()
            }
            try sink.write(
                try header(crc32: measured.crc32, compressed: compressed, uncompressed: measured.uncompressedSize))
            let dataStart = sink.bytesWritten
            let again = try produce(sink)
            guard again == measured, UInt64(sink.bytesWritten - dataStart) == compressed else {
                throw ZipWriterError.streamNotRepeatable(entry: entry)
            }
            return replaced(measured.crc32, compressed, measured.uncompressedSize)
        }
    }
}
