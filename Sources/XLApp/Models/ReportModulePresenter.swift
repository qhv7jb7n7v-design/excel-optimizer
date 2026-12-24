import XLCore
import XLModules
import XLReport

// The three module sections, from the same digests the Markdown report writes from.

extension ReportPresenter {
    func weightMap(_ digest: WeightMapDigest) -> ReportWeightMap {
        let categories = digest.categories.map { row in
            ReportCategoryRow(
                id: row.category, name: wording.category(row.category), footprint: row.footprint,
                compressedSize: row.compressedSize, uncompressedSize: row.uncompressedSize,
                partCount: row.partCount, share: row.share,
                footprintText: localizer.byteCount(row.footprint),
                compressedText: localizer.byteCount(row.compressedSize),
                uncompressedText: localizer.byteCount(row.uncompressedSize),
                partCountText: localizer.integer(Int64(row.partCount)), shareText: wording.percent(row.share))
        }
        let parts = digest.parts.map { part in
            ReportPartRow(
                id: part.name.rawValue, part: safe(part.name.rawValue), category: part.category,
                categoryName: wording.category(part.category), footprint: part.footprint,
                compressedSize: part.compressedSize, uncompressedSize: part.uncompressedSize,
                footprintText: localizer.byteCount(part.footprint),
                compressedText: localizer.byteCount(part.compressedSize),
                uncompressedText: localizer.byteCount(part.uncompressedSize),
                orphanNote: part.isOrphan ? localizer.string(UIKey.weightOrphan.rawValue) : nil)
        }
        let sheets = digest.sheets.map { sheet in
            let name: String =
                if case .value(let value) = sheet.name { safe(value) } else { safe(sheet.part.rawValue) }
            return ReportSheetWeightRow(
                id: sheet.part.rawValue, name: name, footprint: sheet.footprint,
                uncompressedSize: sheet.uncompressedSize, footprintText: localizer.byteCount(sheet.footprint),
                uncompressedText: localizer.byteCount(sheet.uncompressedSize),
                parts: sheet.ownedParts.map { safe($0.rawValue) })
        }
        return ReportWeightMap(
            categories: categories, parts: parts, sheets: sheets, unaccountedBytes: digest.unaccountedBytes,
            unaccountedLine: localizer.string(
                UIKey.weightUnaccounted.rawValue, [.byteCount(digest.unaccountedBytes)]))
    }

    /// Comment counts are not in the digest, so this one takes the report as well.
    func structureScreen(_ report: WorkbookStructure) -> ReportStructure {
        let digest = StructureDigest(report)
        var notes: [String] = []
        if digest.isPackageLevelOnly { notes.append(localizer.string("md.a02.packageLevel")) }
        if !digest.sheetOrderKnown { notes.append(localizer.string("md.a02.orderUnknown")) }

        // the digest keeps the sheets of the report one to one
        let sheets = zip(digest.sheets, report.sheets).enumerated().map { offset, pair in
            let (sheet, source) = pair
            let comments = commentCount(source.comments)
            let fallback = sheet.part.map { safe($0.rawValue) } ?? Self.absent
            let name: String = if case .value(let value) = sheet.name { safe(value) } else { fallback }
            return ReportSheetRow(
                id: offset, position: sheet.index.map { $0 + 1 }, name: name,
                kind: sheet.kind.map(wording.sheetKind) ?? Self.absent,
                visibility: wording.observed(sheet.state, wording.sheetState),
                range: wording.observed(sheet.dimension) { safe($0) },
                tableCount: sheet.tableCount, pivotTableCount: sheet.pivotTableCount, chartCount: sheet.chartCount,
                commentCount: comments.count,
                commentText: comments.count.map { localizer.integer(Int64($0)) }
                    ?? comments.reason.map(wording.noData) ?? Self.absent,
                part: sheet.part.map { safe($0.rawValue) } ?? Self.absent)
        }

        var nameFacts: [ReportFact] = []
        var namesNote: String?
        if case .value(let counts) = digest.definedNames {
            nameFacts = [
                count(.structureNamesTotal, counts.total), count(.structureNamesBuiltIn, counts.builtIn),
                count(.structureNamesHidden, counts.hidden), count(.structureNamesLocal, counts.local),
                count(.structureNamesRefErrors, counts.textContainsRefError),
                count(.structureNamesDuplicates, counts.duplicates),
            ]
        } else {
            namesNote = wording.observed(digest.definedNames) { _ in "" }
        }

        let macros = digest.macros
        var macroFacts = [fact(.structureMacrosPresent, wording.yesNo(macros.hasMacros))]
        if let vba = macros.vba {
            macroFacts += [
                fact(.structureMacrosProject, safe(vba.part.rawValue)),
                fact(.structureMacrosSize, localizer.byteCount(vba.uncompressedSize)),
                fact(.structureMacrosSigned, wording.yesNo(vba.isSigned)),
            ]
        }
        macroFacts += [
            count(.structureMacrosMacroSheets, macros.macroSheetCount),
            count(.structureMacrosDialogSheets, macros.dialogSheetCount),
        ]

        let links = digest.externalLinks.map { link in
            ReportExternalLinkRow(
                id: link.part.rawValue, part: safe(link.part.rawValue),
                kind: wording.observed(link.kind, wording.linkKind),
                target: wording.observed(link.target) { safe($0) },
                listed: wording.observed(link.listedInWorkbook, wording.yesNo))
        }

        var styleFacts: [ReportFact] = []
        var stylesNote: String?
        if case .value(let styles) = digest.styles {
            let counts: [(String, Int)] = [
                ("numFmts", styles.numFmts), ("fonts", styles.fonts), ("fills", styles.fills),
                ("borders", styles.borders), ("cellStyleXfs", styles.cellStyleXfs), ("cellXfs", styles.cellXfs),
                ("dxfs", styles.dxfs), ("cellStylesBuiltIn", styles.cellStylesBuiltIn),
                ("cellStylesCustom", styles.cellStylesCustom), ("tableStylesCustom", styles.tableStylesCustom),
            ]
            styleFacts = counts.map { name, value in
                let key = "md.a02.style.\(name)"
                return ReportFact(id: key, label: localizer.string(key), value: localizer.integer(Int64(value)))
            }
            if !styles.declaredCountMismatches.isEmpty {
                let mismatched = wording.styleCollections(styles.declaredCountMismatches)
                stylesNote = localizer.string("md.a02.styleMismatch", [.literal(mismatched)])
            }
        } else {
            stylesNote = wording.observed(digest.styles) { _ in "" }
        }

        return ReportStructure(
            notes: notes, sheets: sheets, names: nameFacts, namesNote: namesNote, macros: macroFacts,
            externalLinks: links, styles: styleFacts, stylesNote: stylesNote)
    }

    /// On the screen names are as they are; text from the file still can't break a line.
    func stylesScreen(_ report: StyleReport) -> StylesDigest {
        StylesDigest(report, localizer: localizer) { safe($0) }
    }

    func imagesScreen(_ digest: ImagesDigest) -> ReportImages {
        let images = digest.topImages.map { image in
            let pixels: PixelSize? = if case .value(let size) = image.pixelSize { size } else { nil }
            let ppi: Fixed1? = if case .value(let value) = image.effectivePPI { value } else { nil }
            var places: [String] = []
            var placeParts: [ReportImagePlace] = []
            for usage in image.usages {
                let path = safe(usage.sourcePart.rawValue)
                let kind = usageName(usage.kind)
                let place = "\(path) (\(kind))"
                if !places.contains(place) {
                    places.append(place)
                    placeParts.append(ReportImagePlace(path: path, kind: kind))
                }
            }
            return ReportImageRow(
                id: image.part.rawValue, part: safe(image.part.rawValue),
                format: wording.imageFormat(image.formatBySignature), footprint: image.footprint,
                footprintText: localizer.byteCount(image.footprint),
                pixelCount: pixels.map { Int64($0.width) &* Int64($0.height) },
                pixels: wording.observed(image.pixelSize) { size in
                    "\(localizer.integer(Int64(size.width))) × \(localizer.integer(Int64(size.height)))"
                },
                ppi: ppi.map { Double($0.tenths) / 10 }, ppiText: wording.observed(image.effectivePPI, wording.decimal),
                usedIn: places, usedInPlaces: placeParts)
        }
        let duplicates = digest.duplicateGroups.enumerated().map { offset, group in
            ReportDuplicateRow(
                id: offset, parts: group.parts.map { safe($0.rawValue) },
                redundantFootprint: group.redundantFootprint,
                redundantText: localizer.byteCount(group.redundantFootprint))
        }
        let external = digest.externalImages.enumerated().map { offset, image in
            ReportExternalImageRow(
                id: offset, source: safe(image.sourcePart.rawValue), target: safe(image.target),
                kinds: image.kinds.map(usageName).joined(separator: ", "))
        }
        return ReportImages(
            facts: [
                count(.imagesCount, digest.imageCount),
                fact(.imagesTotalSize, localizer.byteCount(digest.footprint)),
                fact(.imagesRedundant, localizer.byteCount(digest.redundantFootprint)),
            ],
            images: images, duplicates: duplicates, external: external)
    }

    /// Notes and threads, as a reader of the workbook counts them; nil with the reason if unreadable.
    private func commentCount(_ comments: CommentCounts?) -> (count: Int?, reason: UnavailableReason?) {
        guard let comments else { return (0, nil) }
        var sum = 0
        for part in [comments.notes, comments.threads] {
            switch part {
            case .value(let value): sum += value
            case .absent: break
            case .unavailable(let reason): return (nil, reason)
            }
        }
        return (sum, nil)
    }

    /// What `ReportWording.observed` writes for a thing that is not in the file.
    private static let absent = "—"

    private func usageName(_ kind: ImageUsageKind) -> String {
        localizer.string("ui.images.usage.\(kind.rawValue)")
    }

    private func fact(_ key: UIKey, _ value: String) -> ReportFact {
        ReportFact(id: key.rawValue, label: localizer.string(key.rawValue), value: value)
    }

    private func count(_ key: UIKey, _ value: Int) -> ReportFact {
        fact(key, localizer.integer(Int64(value)))
    }
}
