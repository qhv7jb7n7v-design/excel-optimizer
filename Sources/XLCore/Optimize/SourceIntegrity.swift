import Crypto

/// What `SourceIntegrity` found out about the source file (ADR-0010, §4–5; design 2.2, 5.1).
public struct SourceIntegrityReport: Sendable, Equatable {
    /// SHA-256 of the file as it is on disk, lower-case hex. Execution compares it again before the commit (L1-8).
    public let sha256: String
    public let partsChecked: Int
    /// Parts whose CRC-32, size or deflate data is wrong, sorted. A raw copy would carry the damage on.
    public let damaged: [PartName]
    /// Parts that could not be checked: over the part limit (4 GiB) or past the budget of the file (16 GiB).
    /// Fail closed: what is not proven is not copied.
    public let unverified: [PartName]
    /// `F-02.crcMismatch` for the damaged parts that Preflight had not reported yet.
    public let findings: [Finding]

    /// `crcMismatchInSource` if anything is damaged or unproven; empty otherwise.
    public var writeBlockers: [WriteBlocker] {
        damaged.isEmpty && unverified.isEmpty ? [] : [.crcMismatchInSource]
    }
}

public enum SourceIntegrityError: Error, Sendable, Equatable {
    case notAnArchive  // no package was opened (the file was rejected)
    case io(errno: Int32)  // the disk failed, which says nothing about the file
    case cancelled
}

/// Unpacks every part of the source once and checks CRC-32 and size; hashes the file (НФТ-1).
/// Nothing is written and nothing is kept. Unlike analysis, it has no limit of compression ratio (Р-4).
public enum SourceIntegrity {
    /// The sum of declared sizes that one check may unpack.
    public static let budgetBytes: Int64 = 16 << 30

    public static func verify(_ source: PreflightResult) throws(SourceIntegrityError) -> SourceIntegrityReport {
        try verify(source, budgetBytes: budgetBytes)
    }

    /// The budget is a parameter for tests only.
    static func verify(
        _ source: PreflightResult, budgetBytes: Int64
    ) throws(SourceIntegrityError) -> SourceIntegrityReport {
        guard let package = source.package as? ZipPackage else { throw SourceIntegrityError.notAnArchive }
        let digest = try hash(package.file)
        let budget = DecompressionBudget(limit: budgetBytes)
        var checked = 0
        var damaged: [PartName] = []
        var unverified: [PartName] = []
        for position in package.index.entries.indices {
            guard let part = package.index.entries[position].part else { continue }
            guard !Task.isCancelled else { throw SourceIntegrityError.cancelled }
            do throws(PartReadError) {
                try package.verify(entryAt: position, budget: budget)
                checked += 1
            } catch {
                switch error {
                case .crcMismatch, .sizeMismatch, .inflate: damaged.append(part)
                case .limitExceeded: unverified.append(part)
                case .io(let code): throw SourceIntegrityError.io(errno: code)
                case .missing, .xml, .dtdForbidden: unverified.append(part)  // not possible when draining
                }
            }
        }
        damaged.sort()
        unverified.sort()
        // Preflight reports the metadata parts it read; one finding per file, not two
        let reported = Set(
            source.findings.filter { $0.code.rawValue == "F-02.crcMismatch" }.flatMap(\.subjects))
        let new = damaged.filter { !reported.contains(.part($0)) }
        return SourceIntegrityReport(
            sha256: digest, partsChecked: checked, damaged: damaged, unverified: unverified,
            findings: new.isEmpty ? [] : [PreflightFindings.crcMismatch(new)])
    }

    private static func hash(_ file: ReadOnlyFile) throws(SourceIntegrityError) -> String {
        var hasher = SHA256()
        do {
            try file.forEachChunk { chunk in
                if Task.isCancelled { throw SourceIntegrityError.cancelled }
                hasher.update(bufferPointer: chunk)
            }
        } catch let error as SourceIntegrityError {
            throw error
        } catch let error as ZipStructureError {
            if case .io(let code) = error { throw SourceIntegrityError.io(errno: code) }
            throw SourceIntegrityError.io(errno: 0)
        } catch {
            throw SourceIntegrityError.io(errno: 0)
        }
        return hasher.finalize().map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}
