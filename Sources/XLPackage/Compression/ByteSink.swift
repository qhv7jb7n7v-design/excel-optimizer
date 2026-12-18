/// Push target of the writer: a file, memory or a counter (design 2.2, 3.1). Not Sendable: one task owns it.
package protocol ByteSink: AnyObject {
    /// Appends `bytes`. A failing disk is reported as the sink's own error.
    func write(_ bytes: UnsafeRawBufferPointer) throws
    /// Number of bytes accepted so far.
    var bytesWritten: Int64 { get }
}

extension ByteSink {
    package func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write($0) }
    }
}

/// Counts bytes and stores nothing: the dry run of the estimate goes through the same writer (design 2.2, 6.1).
package final class CountingSink: ByteSink {
    package private(set) var bytesWritten: Int64 = 0

    package init() {}

    package func write(_ bytes: UnsafeRawBufferPointer) throws {
        bytesWritten += Int64(bytes.count)
    }
}

/// Keeps everything in memory: tests and small outputs.
package final class MemorySink: ByteSink {
    package private(set) var bytes: [UInt8] = []

    package init() {}

    package var bytesWritten: Int64 { Int64(bytes.count) }

    package func write(_ chunk: UnsafeRawBufferPointer) throws {
        bytes.append(contentsOf: chunk)
    }
}
