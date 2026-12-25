// The rules of card A-09 for `styles.xml`: 3, 9, 10, 25, K4, and the numbers of formats for rules 1 and K5.

import XLCore
import XLPackage

/// It holds names of fonts and codes of formats of the workbook: never print it, never put it into a report as it is.
struct StyleOpening: Sendable, Equatable {
    var facts = OpeningFacts()
    /// The children of `dxfs`; nil: the workbook has no styles that can be read.
    var formatCount: Int?
    /// The formats of cells, children of `cellXfs`; nil: the workbook has none.
    var cellFormatCount: Int?
    /// The first of what is against rules 3, 9 and 10, each once.
    var formats: [String] = []
    var fontNames: [String] = []
    var fontSizes: [String] = []
    /// The part was not read to its end.
    var failure: PartReadError?
    var part: PartName?

    /// Throws `PartReadError.io` and `CancellationError` only.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> StyleOpening {
        let scan = try await StyleSheetScan.load(from: package, context: context)
        if var found = scan.opening {
            found.part = scan.part
            return found
        }
        // the cleanup of styles gave the part up; for these rules a plain reading is enough
        return try await context.memo.value(for: MemoKey<StyleOpening>("OPENING.styles")) {
            guard context.format.kind != .xlsb,
                let part = context.format.mainPart.flatMap({ context.graph.parts(of: $0, "styles").first })
            else { return StyleOpening() }
            var found: StyleOpening
            do {
                let pass = StyleOpeningPass()
                _ = try readXML(
                    package.stream(part), vocabulary: StyleOpeningPass.vocabulary, limits: context.limits, handler: pass
                )
                found = pass.check.finish()
            } catch let error as PartReadError {
                if case .io = error { throw error }
                found = StyleOpening(failure: error)
            }
            found.part = part
            return found
        }
    }
}

extension PackageGraph {
    /// The parts `source` leads to by relationships of `kind`, in the order of the file, each once.
    func parts(of source: PartName, _ kind: String) -> [PartName] {
        var seen: Set<PartName> = []
        return relationships(from: source).compactMap { relationship in
            guard relationship.kind.rawValue == kind, case .part(let part) = relationship.target,
                seen.insert(part).inserted
            else { return nil }
            return part
        }
    }
}

private final class StyleOpeningPass: XMLEventHandler {
    static let vocabulary = XMLVocabulary(StyleOpeningCheck.names)

    let check = StyleOpeningCheck(vocabulary)

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        check.start(element)
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        check.end(depth: depth)
        return .proceed
    }
}

/// Gets the events of `styles.xml` from whichever pass reads it.
final class StyleOpeningCheck {
    private static let children = ["font", "numFmt", "fill", "alignment", "border", "protection", "extLst"]
    static let names: [XMLName] =
        ([
            "fonts", "name", "sz", "numFmts", "dxfs", "dxf", "fills", "borders", "cellXfs", "cellStyleXfs", "xf",
        ] + children).map { XMLName(.spreadsheetML, $0) }
        + ["val", "formatCode", "fontId", "fillId", "borderId"].map { XMLName(nil, $0) }

    private enum List { case fonts, fills, borders, formats, differential, cells, samples }

    /// Fonts, fills or borders: how many there are, and what a format calls them by.
    private struct Pieces {
        let list, item, number: XMLNameID?
        var count = 0

        /// A child nobody knows may be one of them.
        mutating func add(_ name: XMLNameID?) { count = name != nil && name == item ? count + 1 : 1 << 40 }
    }

    private let fonts, name, size, numbers, differential, dxf, value, code, cells, samples, format: XMLNameID?
    private var pieces: [Pieces]
    /// Formats with a piece that is not in its list. Judged as they come: nil when a list comes after them.
    private var lostPieces: Int? = 0
    private var hasFormats = false
    /// The children of `dxf` in their order.
    private let children: [XMLNameID?]
    private var found = StyleOpening(formatCount: 0)
    private var list: List?
    private var order = ElementOrder()
    private var hasLongName = false
    private var hasWrongSize = false

    init(_ vocabulary: XMLVocabulary) {
        func main(_ name: String) -> XMLNameID? { vocabulary.id(of: XMLName(.spreadsheetML, name)) }
        fonts = main("fonts")
        name = main("name")
        size = main("sz")
        numbers = main("numFmts")
        differential = main("dxfs")
        dxf = main("dxf")
        value = vocabulary.id(of: XMLName(nil, "val"))
        code = vocabulary.id(of: XMLName(nil, "formatCode"))
        cells = main("cellXfs")
        samples = main("cellStyleXfs")
        format = main("xf")
        pieces = [("fonts", "font", "fontId"), ("fills", "fill", "fillId"), ("borders", "border", "borderId")].map {
            Pieces(list: main($0.0), item: main($0.1), number: vocabulary.id(of: XMLName(nil, $0.2)))
        }
        children = Self.children.map(main)
    }

    func start(_ element: borrowing XMLStartElement) {
        if element.depth == 1 { return open(element.name) }
        guard let list else { return }
        switch (element.depth, list) {
        case (2, .fonts):
            (hasLongName, hasWrongSize) = (false, false)
            pieces[0].add(element.name)
        case (2, .fills): pieces[1].add(element.name)
        case (2, .borders): pieces[2].add(element.name)
        case (2, .cells), (2, .samples): check(format: element, isOfCells: list == .cells)
        case (2, .formats): check(format: element.text(code) ?? "")
        case (2, .differential):
            order = ElementOrder()
            if element.name != nil, element.name == dxf { found.formatCount = (found.formatCount ?? 0) + 1 }
        case (3, .fonts):
            guard let child = element.name else { return }
            if child == name { check(fontName: element.text(value) ?? "") }
            if child == size { check(fontSize: element.text(value)) }
        case (3, .differential): order.add(element.name.flatMap { children.firstIndex(of: $0) })
        default: break
        }
    }

    private func open(_ name: XMLNameID?) {
        list = nil
        guard name != nil else { return }
        if name == fonts { list = .fonts }
        if name == numbers { list = .formats }
        if name == differential { list = .differential }
        if name == cells { list = .cells }
        if name == samples { list = .samples }
        if name == pieces[1].list { list = .fills }
        if name == pieces[2].list { list = .borders }
        if hasFormats, pieces.contains(where: { $0.list == name }) { lostPieces = nil }
    }

    /// Rule K4: a format without a number means the first of the list.
    private func check(format element: borrowing XMLStartElement, isOfCells: Bool) {
        guard let name = element.name, name == format else { return }
        hasFormats = true
        if isOfCells { found.cellFormatCount = (found.cellFormatCount ?? 0) + 1 }
        var isLost = false
        for piece in pieces {
            switch piece.number.map({ element.integer($0) }) ?? .absent {
            case .absent: if piece.count == 0 { isLost = true }
            case .value(let number): if number >= piece.count { isLost = true }
            case .invalid: break
            }
        }
        if isLost { lostPieces? += 1 }
    }

    func end(depth: Int) {
        if depth == 1 { list = nil }
        guard depth == 2 else { return }
        switch list {
        case .fonts:
            if hasLongName { found.facts.add(.longFontName) }
            if hasWrongSize { found.facts.add(.fontSize) }
            (hasLongName, hasWrongSize) = (false, false)
        case .differential:
            if order.isWrong { found.facts.add(.elementOrder) }
            order = ElementOrder()
        case .fills, .borders, .formats, .cells, .samples, nil: break
        }
    }

    func finish() -> StyleOpening {
        for _ in 0..<(lostPieces ?? 0) { found.facts.add(.lostFormatPart) }
        return found
    }

    private func check(fontName: String) {
        guard OpeningText.length(of: fontName) > 31 else { return }
        hasLongName = true
        Self.keep(fontName, in: &found.fontNames)
    }

    private func check(fontSize: String?) {
        // Excel opens no font without a size, or with one that is no number, either
        let size = OpeningText.number(fontSize)
        if let size, 1...409.55 ~= size { return }
        hasWrongSize = true
        // our own spelling of the number: the text of the file may be anything
        guard let size, size.isFinite else { return }
        Self.keep(size == size.rounded() && abs(size) < 1e9 ? "\(Int(size))" : "\(size)", in: &found.fontSizes)
    }

    private func check(format: String) {
        guard Self.hasOpenQuote(format) else { return }
        found.facts.add(.numberFormat)
        Self.keep(format, in: &found.formats)
    }

    private static func keep(_ text: String, in list: inout [String]) {
        let text = XMLValues.clipped(text)
        if list.count < OpeningHits.kept, !list.contains(text) { list.append(text) }
    }

    /// `\`, `_` and `*` take the next character with them, a bracket everything up to its end.
    static func hasOpenQuote(_ code: String) -> Bool {
        let bytes = Array(code.utf8)
        var isQuoted = false
        var hasNoEnd = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if isQuoted {
                isQuoted = byte != UInt8(ascii: "\"")
            } else if byte == UInt8(ascii: "\"") {
                isQuoted = true
            } else if "\\_*".utf8.contains(byte) {
                index += 1
            } else if byte == UInt8(ascii: "["), !hasNoEnd {
                // with no "]" after this bracket there is none after the next ones either
                if let close = bytes[index...].firstIndex(of: UInt8(ascii: "]")) {
                    index = close
                } else {
                    hasNoEnd = true
                }
            }
            index += 1
        }
        return isQuoted
    }
}
