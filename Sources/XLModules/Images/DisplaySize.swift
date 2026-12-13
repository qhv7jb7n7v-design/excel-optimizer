/// Size of a picture on the sheet and the resolution it has there (techcard A-03, 2.6).
enum DisplaySize {
    static let emuPerInch = 914_400.0
    static let oversizedPPI = 384.0
    static let oversizedBytes: Int64 = 100 << 10  // uncompressed
    private static let maxPercentage = 100_000_000

    /// `cx` and `cy` of an `a:ext` or `xdr:ext`; a zero side counts as no size.
    static func extent(cx: String?, cy: String?) -> SizeEMU? {
        guard let cx = cx.flatMap(XMLValues.int), let cy = cy.flatMap(XMLValues.int), cx > 0, cy > 0 else {
            return nil
        }
        return SizeEMU(cx: Int64(cx), cy: Int64(cy))
    }

    /// `ST_Percentage` in 1/100 000: digits in Transitional, "12.5%" in Strict. A missing attribute is 0,
    /// anything else is nil.
    static func percentage(_ text: String?) -> Int? {
        guard let text else { return 0 }
        let value: Int?
        if text.hasSuffix("%") {
            let number = text.dropLast()
            let isDecimal = !number.isEmpty && number.utf8.allSatisfy { "-.0123456789".utf8.contains($0) }
            value = isDecimal ? Double(String(number)).flatMap { Int(exactly: ($0 * 1_000).rounded(.towardZero)) } : nil
        } else {
            value = XMLValues.int(text)
        }
        return value.flatMap { (-maxPercentage...maxPercentage).contains($0) ? $0 : nil }
    }

    /// Pixels per inch of one usage, the smaller of the two axes; nil if the size or the visible part
    /// is not known.
    static func ppi(of usage: ImageUsage, pixels: PixelSize) -> Double? {
        guard let size = usage.displaySizeEMU else { return nil }
        let crop = usage.cropPer100k ?? CropRect(l: 0, t: 0, r: 0, b: 0)
        let width = Double(pixels.width) * (1 - Double(crop.l + crop.r) / 100_000)
        let height = Double(pixels.height) * (1 - Double(crop.t + crop.b) / 100_000)
        guard width > 0, height > 0 else { return nil }
        return min(width / (Double(size.cx) / emuPerInch), height / (Double(size.cy) / emuPerInch))
    }

    /// The resolution of the largest usage. One usage of unknown size may be the largest, so it hides the rest.
    static func effectivePPI(
        pixels: Observed<PixelSize>, usages: [ImageUsage]
    ) -> (observed: Observed<Fixed1>, exact: Double?) {
        let size: PixelSize
        switch pixels {
        case .value(let value): size = value
        case .absent: return (.absent, nil)
        case .unavailable(let reason): return (.unavailable(reason), nil)
        }
        if ImageHeader.isHuge(size) { return (.unavailable(.limitExceeded), nil) }
        var smallest: Double?
        for usage in usages where usage.kind != .thumbnail {
            guard let value = ppi(of: usage, pixels: size) else { return (.unavailable(.unknownDisplaySize), nil) }
            smallest = min(smallest ?? value, value)
        }
        guard let smallest else { return (.unavailable(.unknownDisplaySize), nil) }
        return (.value(Fixed1(rounding: smallest)), smallest)
    }
}
