import XLCore

extension Localizer {
    /// "cells B2:C9 (/xl/worksheets/sheet1.xml)": plain text, escaped by whoever puts it somewhere.
    public func cellRange(_ sheet: SheetKey, _ ref: String) -> String {
        let place: String =
            switch sheet {
            case .part(let part): part.rawValue
            case .tabIndex(let index): string("md.subject.tab", [.integer(Int64(index) + 1)])
            }
        return string("md.subject.cellRange", [.literal(ref), .literal(place)])
    }
}
