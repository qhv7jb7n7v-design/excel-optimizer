import CZlib

@testable import XLPackage

/// Builds ZIP archives in memory, including deliberately inconsistent ones.
/// Every field defaults to the consistent value; tests override what they break.
struct ZipBuilder {
    enum Descriptor {
        case signed32, unsigned32, signed64, unsigned64

        var hasSignature: Bool { self == .signed32 || self == .signed64 }
        var is64: Bool { self == .signed64 || self == .unsigned64 }
    }

    /// Which headers carry the sizes in a ZIP64 extra field; `centralOnly`: the directory alone does, with a 32-bit
    /// offset; `sizesOnly`: both headers carry the sizes, the
    /// directory keeps a 32-bit offset.
    enum Zip64Mode { case none, localOnly, centralOnly, sizesOnly, full }

    struct Entry {
        var name: [UInt8]
        var data: [UInt8]
        var method: UInt16 = 0
        var flags: UInt16 = 0
        var descriptor: Descriptor?
        var zip64: Zip64Mode = .none
        /// Compressed bytes to store instead of the ones derived from `data`.
        var stored: [UInt8]?
        var crc: UInt32?
        var declaredSize: UInt64?
        var localName: [UInt8]?
        var localMethod: UInt16?
        var localExtra: [UInt8] = []
        var centralExtra: [UInt8] = []
        var comment: [UInt8] = []
        /// Unaccounted bytes written before the local header.
        var gapBefore: [UInt8] = []
        /// Central directory offset to declare instead of the real one.
        var declaredOffset: UInt64?

        init(_ name: String, _ data: [UInt8], method: UInt16 = 0) {
            self.name = Array(name.utf8)
            self.data = data
            self.method = method
        }
    }

    enum Zip64End { case none, recordAndLocator }

    var entries: [Entry] = []
    var zip64End: Zip64End = .none
    var comment: [UInt8] = []
    var trailing: [UInt8] = []
    /// Directory order as indices into `entries`; nil: the physical order.
    var centralOrder: [Int]?

    init(_ entries: [Entry] = []) {
        self.entries = entries
    }

    func build() -> [UInt8] {
        var out: [UInt8] = []
        var records: [[UInt8]] = []
        for entry in entries {
            var central: [UInt8] = []
            out += entry.gapBefore
            let offset = entry.declaredOffset ?? UInt64(out.count)
            let compressed = entry.stored ?? (entry.method == 8 ? deflate(entry.data) : entry.data)
            let crc = entry.crc ?? checksum(entry.data)
            let size = entry.declaredSize ?? UInt64(entry.data.count)
            let flags = entry.flags | (entry.descriptor == nil ? 0 : 0x8)

            var localExtra = entry.localExtra
            var localSizes: (UInt32, UInt32) = (
                UInt32(truncatingIfNeeded: compressed.count), UInt32(truncatingIfNeeded: size)
            )
            if entry.zip64 != .none, entry.zip64 != .centralOnly {
                var field: [UInt8] = []
                field.le64(size)
                field.le64(UInt64(compressed.count))
                localExtra = extraField(1, field) + localExtra
                localSizes = (.max, .max)
            }
            if entry.descriptor != nil {
                localSizes = entry.zip64 == .none || entry.zip64 == .centralOnly ? (0, 0) : localSizes
            }
            let localName = entry.localName ?? entry.name
            out.le32(0x0403_4b50)
            out.le16(20)
            out.le16(flags)
            out.le16(entry.localMethod ?? entry.method)
            out.le32(0)  // time and date
            out.le32(entry.descriptor == nil ? crc : 0)
            out.le32(localSizes.0)
            out.le32(localSizes.1)
            out.le16(UInt16(localName.count))
            out.le16(UInt16(localExtra.count))
            out += localName + localExtra + compressed
            if let descriptor = entry.descriptor {
                if descriptor.hasSignature { out.le32(0x0807_4b50) }
                out.le32(crc)
                if descriptor.is64 {
                    out.le64(UInt64(compressed.count))
                    out.le64(size)
                } else {
                    out.le32(UInt32(truncatingIfNeeded: compressed.count))
                    out.le32(UInt32(truncatingIfNeeded: size))
                }
            }

            var centralExtra = entry.centralExtra
            var csize32 = UInt32(truncatingIfNeeded: compressed.count)
            var size32 = UInt32(truncatingIfNeeded: size)
            var offset32 = UInt32(truncatingIfNeeded: offset)
            if entry.zip64 == .full || entry.zip64 == .sizesOnly || entry.zip64 == .centralOnly {
                var field: [UInt8] = []
                field.le64(size)
                field.le64(UInt64(compressed.count))
                if entry.zip64 == .full {
                    field.le64(offset)
                    offset32 = .max
                }
                centralExtra = extraField(1, field) + centralExtra
                csize32 = .max
                size32 = .max
            }
            central.le32(0x0201_4b50)
            central.le16(20)
            central.le16(20)
            central.le16(flags)
            central.le16(entry.method)
            central.le32(0)
            central.le32(crc)
            central.le32(csize32)
            central.le32(size32)
            central.le16(UInt16(entry.name.count))
            central.le16(UInt16(centralExtra.count))
            central.le16(UInt16(entry.comment.count))
            central.le16(0)  // disk
            central.le16(0)  // internal attributes
            central.le32(0)  // external attributes
            central.le32(offset32)
            central += entry.name + centralExtra + entry.comment
            records.append(central)
        }
        let central = (centralOrder ?? Array(records.indices)).flatMap { records[$0] }

        let centralOffset = UInt64(out.count)
        out += central
        var count16 = UInt16(truncatingIfNeeded: entries.count)
        var size32 = UInt32(truncatingIfNeeded: central.count)
        var offset32 = UInt32(truncatingIfNeeded: centralOffset)
        if zip64End == .recordAndLocator {
            let recordOffset = UInt64(out.count)
            out.le32(0x0606_4b50)
            out.le64(44)
            out.le16(45)
            out.le16(45)
            out.le32(0)
            out.le32(0)
            out.le64(UInt64(entries.count))
            out.le64(UInt64(entries.count))
            out.le64(UInt64(central.count))
            out.le64(centralOffset)
            out.le32(0x0706_4b50)
            out.le32(0)
            out.le64(recordOffset)
            out.le32(1)
            count16 = .max
            size32 = .max
            offset32 = .max
        }
        out.le32(0x0605_4b50)
        out.le16(0)
        out.le16(0)
        out.le16(count16)
        out.le16(count16)
        out.le32(size32)
        out.le32(offset32)
        out.le16(UInt16(comment.count))
        out += comment + trailing
        return out
    }
}

/// A sink in memory that can be rewritten and cut, as the output file can. `base` pretends that the archive
/// starts that far into the sink (offsets above 4 GiB without the bytes).
final class PositionalMemorySink: PositionalByteSink {
    private(set) var bytes: [UInt8] = []
    let base: Int64

    init(base: Int64 = 0) {
        self.base = base
    }

    var bytesWritten: Int64 { base + Int64(bytes.count) }

    func write(_ chunk: UnsafeRawBufferPointer) throws {
        bytes.append(contentsOf: chunk)
    }

    func overwrite(_ chunk: [UInt8], at offset: Int64) throws {
        let start = Int(offset - base)
        bytes.replaceSubrange(start..<start + chunk.count, with: chunk)
    }

    func truncate(to length: Int64) throws {
        let count = Int(length - base)
        if count < bytes.count {
            bytes.removeSubrange(count...)
        } else {
            bytes += [UInt8](repeating: 0, count: count - bytes.count)
        }
    }
}

func extraField(_ id: UInt16, _ body: [UInt8]) -> [UInt8] {
    var field: [UInt8] = []
    field.le16(id)
    field.le16(UInt16(body.count))
    return field + body
}

extension [UInt8] {
    mutating func le16(_ value: UInt16) { appendLittleEndian(UInt64(value), width: 2) }
    mutating func le32(_ value: UInt32) { appendLittleEndian(UInt64(value), width: 4) }
    mutating func le64(_ value: UInt64) { appendLittleEndian(value, width: 8) }

    private mutating func appendLittleEndian(_ value: UInt64, width: Int) {
        for index in 0..<width {
            append(UInt8(truncatingIfNeeded: value >> (8 * index)))
        }
    }
}

func checksum(_ bytes: [UInt8]) -> UInt32 {
    bytes.withUnsafeBufferPointer { UInt32(truncatingIfNeeded: crc32(0, $0.baseAddress, uInt($0.count))) }
}

/// Raw deflate stream (window bits -15), as ZIP stores it.
func deflate(_ bytes: [UInt8]) -> [UInt8] {
    var stream = z_stream()
    let status = deflateInit2_(
        &stream, 6, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    precondition(status == Z_OK)
    defer { deflateEnd(&stream) }
    var input = bytes
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(bytes.count))) + 16)
    let produced = input.withUnsafeMutableBufferPointer { source in
        output.withUnsafeMutableBufferPointer { target -> Int in
            stream.next_in = source.baseAddress
            stream.avail_in = uInt(source.count)
            stream.next_out = target.baseAddress
            stream.avail_out = uInt(target.count)
            precondition(CZlib.deflate(&stream, Z_FINISH) == Z_STREAM_END)
            return target.count - Int(stream.avail_out)
        }
    }
    return Array(output[0..<produced])
}
