/// The formats of conditional formatting (`dxfs/dxf`, ECMA-376 Part 1 §18.8.15) as RANGE-003 compares them: by
/// what they hold, not by their number (RANGE-003, 2.2). Read together with the visible keys (`RangeStyles`).
struct DifferentialFormats: Sendable {
    /// Equal keys: the same format.
    enum Key: Hashable, Sendable {
        /// The canonical text of the `dxf`.
        case content(String)
        /// The content cannot be told: the number is equal to itself only.
        case index(String)
    }

    /// By `dxfId`; nil: the format holds something the rules do not know.
    let contents: [String?]

    /// - Parameter dxfId: the attribute of `cfRule` as written.
    func key(dxfId: String) -> Key {
        guard let number = XMLValues.uint32(dxfId).map({ Int($0) }), contents.indices.contains(number) else {
            return .index(dxfId)
        }
        return contents[number].map { .content($0) } ?? .index(String(number))
    }
}
