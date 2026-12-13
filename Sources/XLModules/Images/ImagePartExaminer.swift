/// What the bytes of one image part say, with the findings about them (techcard A-03, 2.2–2.4).
struct ImagePartFacts: Sendable {
    var formatBySignature = ImageFormat.unknown
    var formatByContentType: ImageFormat?
    var sha256: Observed<String>
    var pixelSize: Observed<PixelSize>
    var vectorFrameMM: Observed<SizeMM> = .absent
    var dpi: DPI?
    var findings: [Finding] = []
}

extension ImagePartFacts {
    static func examine(
        _ part: PartName, contentType: String?, package: any ReadOnlyPackage, findings factory: FindingFactory
    ) throws -> ImagePartFacts {
        let byContentType = ImageSignature.format(contentType: contentType)
        func finding(_ name: String, _ severity: Severity, _ arguments: [TextArgument] = []) -> Finding {
            factory.finding(name, severity, arguments: [.part(part)] + arguments, subjects: [.part(part)])
        }

        let content: ImagePartReader.Content
        switch try ImagePartReader.read(part, of: package) {
        case .success(let value):
            content = value
        case .failure(let error):
            let reason = error.unavailableReason
            var facts = ImagePartFacts(
                formatByContentType: byContentType, sha256: .unavailable(reason), pixelSize: .unavailable(reason))
            if case .limitExceeded = error {
                facts.findings = [finding("imageTooLarge", .warning)]
            } else {
                facts.findings = [factory.partUnreadable(part, error)]
            }
            return facts
        }

        var format = ImageSignature.format(of: content.prefix)
        if format == .emz, byContentType == .wmz { format = .wmz }
        var facts = ImagePartFacts(
            formatBySignature: format, formatByContentType: byContentType, sha256: .value(content.sha256),
            pixelSize: .absent)
        if format != .unknown, let byContentType, byContentType != format {
            facts.findings.append(
                finding("formatMismatch", .info, [.literal(format.rawValue), .literal(byContentType.rawValue)]))
        }
        switch format {
        case .png, .jpeg, .gif, .bmp, .tiff:
            guard let measured = ImageHeader.measure(format, content.prefix) else {
                facts.pixelSize = .unavailable(.malformed)
                if !ImageHeader.isHeightDeferred(format, content.prefix) {
                    facts.findings.append(finding("unreadableImageHeader", .warning))
                }
                break
            }
            facts.pixelSize = .value(measured.pixelSize)
            facts.dpi = measured.dpi
            if ImageHeader.isHuge(measured.pixelSize) {
                facts.findings.append(finding("hugePixelCount", .warning))
            }
            if measured.isUncompressed, format == .bmp || format == .tiff {
                facts.findings.append(finding("uncompressedBitmap", .info))
            }
        case .emf, .wmf, .emz, .wmz:
            facts.vectorFrameMM = .unavailable(.notInThisVersion)
        case .svg:
            break
        case .jpegXR:
            facts.pixelSize = .unavailable(.notInThisVersion)
        case .unknown:
            facts.pixelSize = .unavailable(.malformed)
            facts.findings.append(finding("unreadableImageHeader", .warning))
        }
        return facts
    }
}
