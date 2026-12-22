import XLCore

extension SheetBasis {
    /// Every style has the font of the Normal style: the heights of the rows play no part.
    init(boundary: DataBoundary, styleClasses: [UInt32], keep: [KeepArea]) {
        self.init(
            boundary: boundary, styleClasses: styleClasses, fonts: styleClasses.map { _ in .quiet }, keep: keep)
    }
}
