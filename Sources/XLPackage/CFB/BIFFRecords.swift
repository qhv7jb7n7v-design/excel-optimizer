/// The records at the start of the `Workbook` stream of an .xls ([MS-XLS]).
public enum BIFFRecords {
    private static let filePass: UInt16 = 0x002F
    private static let endOfSubstream: UInt16 = 0x000A

    /// FILEPASS before the EOF of the workbook globals: the .xls is encrypted.
    public static func hasFilePass(_ stream: [UInt8]) -> Bool {
        var position = 0
        while position + 4 <= stream.count {
            let type = UInt16(stream[position]) | UInt16(stream[position + 1]) << 8
            let length = Int(stream[position + 2]) | Int(stream[position + 3]) << 8
            if type == filePass { return true }
            if type == endOfSubstream { return false }
            position += 4 + length
        }
        return false
    }
}
