import XLCore
import XLPackage

/// `printerSettings*.bin` (design 2.6, 4.3; F-07 §2): a DEVMODE whose first 32 `WCHAR` are `dmDeviceName`, often
/// `\\server\printer`. The name is replaced by one of the same length; what stands after the end of the name inside
/// the 32 characters is replaced too (the buffer keeps the tail of earlier names). The driver's private data —
/// `dmDriverExtra` bytes after the public fields of `dmSize` bytes — is filled from the key's stream, the same
/// length (owner's decision 20.12.2026, T10: drivers keep domain groups, paths and printer names there). The public
/// fields (paper, orientation, margins…) and the length stay (MS-RPRN 2.2.2.1 DEVMODE, not verified). A header that
/// does not hold together (`dmSize` too small or past the end) leaves the rest as it is: the audit A-1 checks it.
enum Devmode {
    static let nameBytes = 64
    /// The DEVMODE holds itself at most 64 KiB of driver data after its public fields; larger is not one.
    static let maxBytes = 1 << 20

    static func rewrite(
        _ part: PartName, from source: some ByteSource, to sink: some ByteSink, pseudonymizer: Pseudonymizer
    ) throws(RewriteError) {
        var bytes = try RewriteIO.readAll(source, limit: maxBytes)
        let head = replacingName(bytes.prefix(nameBytes), part: part, pseudonymizer: pseudonymizer)
        bytes.replaceSubrange(0..<head.count, with: head)
        // review 0.2, М-6: `dmFormName` (offset 102, 32 WCHAR) names a form of paper, which a user may have made
        if let form = formName(bytes) {
            let name = replacingName(bytes[form], part: part, pseudonymizer: pseudonymizer)
            bytes.replaceSubrange(form, with: name)
        }
        if let extra = driverExtra(bytes) {
            var stream = pseudonymizer.stream(.hex, Array("devmode-extra\0".utf8) + Array(part.rawValue.utf8))
            for index in extra { bytes[index] = stream.nextByte() }
        }
        try RewriteIO.write(sink, bytes)
    }

    /// The bytes of the driver's private data: `dmSize` (offset 68) and `dmDriverExtra` (offset 70), little-endian;
    /// cut at the end of the part. Nil when the header does not hold together or there is no such data.
    static func driverExtra(_ bytes: [UInt8]) -> Range<Int>? {
        guard bytes.count >= 72 else { return nil }
        let size = Int(bytes[68]) | Int(bytes[69]) << 8
        let extra = Int(bytes[70]) | Int(bytes[71]) << 8
        guard size >= 72, size < bytes.count, extra > 0 else { return nil }
        return size..<min(size + extra, bytes.count)
    }

    /// `dmFormName`: inside the public fields (`dmSize` ≥ 166), which are inside the part; nil otherwise.
    static func formName(_ bytes: [UInt8]) -> Range<Int>? {
        guard bytes.count >= 72 else { return nil }
        let size = Int(bytes[68]) | Int(bytes[69]) << 8
        let form = 102..<102 + nameBytes
        guard size >= form.upperBound, size <= bytes.count else { return nil }
        return form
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
