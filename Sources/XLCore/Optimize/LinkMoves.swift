import XLPackage

/// `LinkNumbers`, checked, for the two cutters.
struct LinkMoves {
    /// By the old number.
    let table: [UInt32: UInt32]
    let expected: Int

    /// nil: the moves contradict themselves.
    init?(_ numbers: LinkNumbers) {
        var table: [UInt32: UInt32] = [:]
        for move in numbers.moves {
            guard move.old > 0, move.new > 0, move.old != move.new,
                table.updateValue(move.new, forKey: move.old) == nil
            else { return nil }
        }
        guard !table.isEmpty, numbers.expected >= 0, Set(table.values).count == table.count else { return nil }
        self.table = table
        expected = numbers.expected
    }

    func scanner() -> NumberScanner { NumberScanner(Set(table.keys)) }
}

/// Hands the bytes on and shows them to the scanner before the parser gets them.
final class ScannedSource: ByteSource {
    private let source: any ByteSource
    private let scanner: NumberScanner

    init(_ source: some ByteSource, _ scanner: NumberScanner) {
        self.source = source
        self.scanner = scanner
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        if count > 0 { scanner.feed(UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
        return count
    }
}
