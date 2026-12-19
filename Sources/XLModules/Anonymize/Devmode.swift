import XLCore
import XLPackage

/// `printerSettings*.bin` (design 2.6, 4.3; F-07 §2): a DEVMODE whose first 32 `WCHAR` are `dmDeviceName`, often
/// `\\server\printer`. Only those 64 bytes change; the rest of the part, its length included, stays as it is
/// (MS-RPRN DEVMODE, not verified). What stands after the end of the name inside the 32 characters is replaced
/// too: the buffer keeps the tail of earlier names.
enum Devmode {
    static let nameBytes = 64

    static func rewrite(
        _ part: PartName, from source: some ByteSource, to sink: some ByteSink, pseudonymizer: Pseudonymizer
    ) throws(RewriteError) {
        var head = [UInt8](repeating: 0, count: nameBytes)
        let got = try RewriteIO.fill(source, &head, count: nameBytes)
        try RewriteIO.write(sink, replacingName(head[..<got], part: part, pseudonymizer: pseudonymizer))
        var chunk = [UInt8](repeating: 0, count: RewriteIO.chunkBytes)
        while got == nameBytes {
            let count = try RewriteIO.fill(source, &chunk, count: chunk.count)
            if count == 0 { return }
            try RewriteIO.write(sink, chunk[..<count])
            if count < chunk.count { return }
        }
    }

    /// The same number of bytes: a name of the same number of UTF-16 units.
    static func replacingName(_ head: ArraySlice<UInt8>, part: PartName, pseudonymizer: Pseudonymizer) -> [UInt8] {
        let bytes = Array(head)
        let units = (0..<bytes.count / 2).map { UInt16(bytes[2 * $0]) | UInt16(bytes[2 * $0 + 1]) << 8 }
        guard !units.isEmpty else { return bytes }
        let name = String(decoding: units, as: UTF16.self)
        var replaced = Array(pseudonymizer.text(name).utf16)
        if Array(name.utf16) != units || replaced.count != units.count {
            replaced = perUnit(units, key: Array(part.rawValue.utf8), pseudonymizer: pseudonymizer)
        }
        var result = bytes
        for (index, unit) in replaced.enumerated() {
            result[2 * index] = UInt8(truncatingIfNeeded: unit)
            result[2 * index + 1] = UInt8(truncatingIfNeeded: unit >> 8)
        }
        return result
    }

    /// For a name that is not valid UTF-16 or changed its length: ASCII letters and digits only, one by one.
    private static func perUnit(_ units: [UInt16], key: [UInt8], pseudonymizer: Pseudonymizer) -> [UInt16] {
        var stream = pseudonymizer.stream(.letters, Array("devmode\0".utf8) + key)
        return units.map { unit in
            let next = UInt16(stream.nextByte())
            switch unit {
            case 0x41...0x5A: return 0x41 + next % 26
            case 0x61...0x7A: return 0x61 + next % 26
            case 0x31...0x39: return 0x31 + next % 9
            default: return unit
            }
        }
    }
}
