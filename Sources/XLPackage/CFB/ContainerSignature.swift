/// What the first bytes of a file say (F-01 §2). The text kinds are hints for the message only.
public enum ContainerSignature: Sendable, Equatable {
    case empty, zip, compoundFile, spreadsheetML2003, html, unknown

    private static let headBytes = 2048

    public static func sniff(_ file: ReadOnlyFile) throws(ZipStructureError) -> ContainerSignature {
        guard file.size > 0 else { return .empty }
        let head = try file.bytes(at: 0, count: Int(min(file.size, Int64(headBytes))))
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B, 0x05, 0x06]) {
            return .zip
        }
        if head.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) { return .compoundFile }

        // BOM bytes and white space in front, then ASCII lower case
        let skipped: Set<UInt8> = [0xEF, 0xBB, 0xBF, 0x20, 0x09, 0x0D, 0x0A]
        let text = head.drop { skipped.contains($0) }.map { ("A"..."Z").contains(Unicode.Scalar($0)) ? $0 + 32 : $0 }
        if text.starts(with: "<?xml".utf8), contains(text, Array("progid=\"excel.sheet\"".utf8)) {
            return .spreadsheetML2003
        }
        if ["<html", "<!doctype html", "<table"].contains(where: { text.starts(with: $0.utf8) }) { return .html }
        return .unknown
    }

    private static func contains(_ text: [UInt8], _ needle: [UInt8]) -> Bool {
        guard text.count >= needle.count else { return false }
        return (0...(text.count - needle.count)).contains { text[$0..<$0 + needle.count].elementsEqual(needle) }
    }
}
