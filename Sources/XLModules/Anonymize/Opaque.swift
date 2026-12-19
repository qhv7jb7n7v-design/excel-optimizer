import XLCore
import XLPackage

/// Opaque content (design 2.6, АН-2 = А; F-07 §2): VBA, embedded files, `DataMashup`, the Power Pivot model,
/// signatures, pictures of other formats. The module cannot tell what is inside, so by default the run is
/// refused; with `--scrub-opaque` the part is filled with bytes of the key's stream, as many as it had. The weight
/// stays, the content is gone; Excel repairs such a workbook without macros and queries.
struct OpaqueRefusal: Error, Equatable, Sendable {
    /// Sorted: the names of parts only, never their content.
    let parts: [PartName]
}

enum Opaque {
    /// Nothing for an empty list; without `scrub`, every part named is a refusal.
    static func requireScrub(_ parts: some Collection<PartName>, scrub: Bool) throws(OpaqueRefusal) {
        if !scrub, !parts.isEmpty { throw OpaqueRefusal(parts: parts.sorted()) }
    }

    static func rewrite(
        _ part: PartName, from source: some ByteSource, to sink: some ByteSink, pseudonymizer: Pseudonymizer
    ) throws(RewriteError) {
        var stream = pseudonymizer.stream(.hex, Array("opaque\0".utf8) + Array(part.rawValue.utf8))
        var chunk = [UInt8](repeating: 0, count: RewriteIO.chunkBytes)
        while true {
            let count = try RewriteIO.fill(source, &chunk, count: chunk.count)
            if count == 0 { return }
            try RewriteIO.write(sink, (0..<count).map { _ in stream.nextByte() })
            if count < chunk.count { return }
        }
    }
}
