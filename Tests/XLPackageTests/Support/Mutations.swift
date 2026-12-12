import Foundation

@testable import XLPackage

/// What one damaged archive led to. Reaching a value at all means no trap and no hang.
enum MutationOutcome: Equatable {
    case rejected(ZipStructureError)
    /// The structure was accepted; errors of single parts, if any.
    case opened(partErrors: [PartReadError], balanced: Bool)
}

/// Runs the whole ZIP path over variants of an archive, reusing one scratch file.
struct MutationRunner {
    private let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-mutation-\(UUID().uuidString)")

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    func run(_ bytes: [UInt8]) throws -> MutationOutcome {
        try Data(bytes).write(to: url)
        let file = try ReadOnlyFile(url: url)
        let limits = ReadLimits()
        let index: PackageIndex
        do throws(ZipStructureError) {
            index = try ZipArchiveReader.read(file, limits: limits)
        } catch {
            return .rejected(error)
        }
        let package = ZipPackage(
            file: file, index: index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        var errors: [PartReadError] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        for part in index.parts {
            do {
                let stream = try package.stream(part)
                while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
            } catch let error as PartReadError {
                errors.append(error)
            }
        }
        return .opened(partErrors: errors, balanced: isBalanced(index))
    }
}

/// Byte ranges of every header and end record of an intact archive.
func headerRanges(_ archive: RawZipArchive) -> [Range<Int>] {
    RawModelEncoder.pieces(archive).map { Int($0.0)..<(Int($0.0) + $0.1.count) }
}
