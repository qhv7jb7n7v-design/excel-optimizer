/// An opened package: immutable index, the file and the decompression budget shared by all readers.
public final class ZipPackage: ReadOnlyPackage {
    public let index: PackageIndex
    public let file: ReadOnlyFile
    private let limits: ReadLimits
    private let budget: DecompressionBudget

    /// `index` must be the result of reading `file`.
    public init(file: ReadOnlyFile, index: PackageIndex, limits: ReadLimits, budget: DecompressionBudget) {
        self.file = file
        self.index = index
        self.limits = limits
        self.budget = budget
    }

    public func stream(_ part: PartName) throws(PartReadError) -> PartStream {
        try open(part, prefixLimit: nil)
    }

    /// Reading past `bytes` throws `limitExceeded(.prefix)` unless the part ended; CRC is checked only if it did.
    public func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream {
        try open(part, prefixLimit: max(bytes, 0))
    }

    private func open(_ part: PartName, prefixLimit: Int64?) throws(PartReadError) -> PartStream {
        guard let position = index.position(of: part), let name = index.entries[position].part else {
            throw PartReadError.missing
        }
        return try PartStream(
            part: name, file: file, entry: index.entries[position], dataOffset: index.raw.entries[position].dataOffset,
            limits: limits, budget: budget, prefixLimit: prefixLimit)
    }

    /// Reads one entry to its end and checks CRC-32 and size; the output is thrown away (ADR-0010, §5).
    /// Unlike `stream`, the compression ratio is not limited: nothing is kept, so a bomb costs only time.
    /// The limit of a part (4 GiB) and `budget` still apply. Directory entries have nothing to check.
    public func verify(entryAt position: Int, budget: DecompressionBudget) throws(PartReadError) {
        guard index.entries.indices.contains(position), let name = index.entries[position].part else { return }
        var unbounded = limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        let stream = try PartStream(
            part: name, file: file, entry: index.entries[position], dataOffset: index.raw.entries[position].dataOffset,
            limits: unbounded, budget: budget, prefixLimit: nil)
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try stream.read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            if try outcome.get() == 0 { return }
        }
    }
}
