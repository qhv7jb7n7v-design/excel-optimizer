// The rules of card A-09 for `sharedStrings.xml`: 12 and 24. The texts of the cells are counted, never kept.

import XLCore
import XLPackage

enum StringOpening {
    /// The most Excel opens in the shared strings; in a cell it is `InlineTextCheck.limit`. The specification of its limits says one less (card A-09, 2.1, rule 12).
    static let limit = 32_768

    static func read(limits: ReadLimits, open: () throws -> some ByteSource) throws -> OpeningFacts {
        let pass = StringPass(countsEscapes: false)
        _ = try readXML(try open(), vocabulary: StringPass.vocabulary, limits: limits, handler: pass)
        guard pass.facts.hits[.longText] != nil else { return pass.facts }
        // `_x000D_` is one character: looked for only when there is a text that is long without that
        let exact = StringPass(countsEscapes: true)
        _ = try readXML(try open(), vocabulary: StringPass.vocabulary, limits: limits, handler: exact)
        return exact.facts
    }
}

private final class StringPass: XMLEventHandler {
    private static let names = ["t", "si", "r"].map { XMLName(.spreadsheetML, $0) }
    static let vocabulary = XMLVocabulary(names)

    private(set) var facts = OpeningFacts()
    private let text = vocabulary.id(of: names[0])
    private let item = vocabulary.id(of: names[1])
    private let run = vocabulary.id(of: names[2])
    private let countsEscapes: Bool

    private var inItem = false
    private var inRun = false
    /// The depth of the open `t` that is shown in the cell; the one of `rPh` is not.
    private var textDepth: Int?
    private var length = 0
    private var runHasText = false
    /// Empty runs with another run after them.
    private var emptyRuns = 0
    private var lastRunIsEmpty = false
    private var escapes = EscapeCount()

    init(countsEscapes: Bool) { self.countsEscapes = countsEscapes }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let depth = element.depth
        guard depth > 0, let name = element.name else { return .proceed }
        if depth == 1, name == item {
            inItem = true
            (length, emptyRuns, lastRunIsEmpty) = (0, 0, false)
            escapes = EscapeCount()
        } else if inItem, depth == 2, name == run {
            if lastRunIsEmpty { emptyRuns += 1 }
            (inRun, runHasText, lastRunIsEmpty) = (true, false, false)
        } else if name == text, inItem && depth == 2 || inRun && depth == 3 {
            textDepth = depth
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if depth == textDepth { textDepth = nil }
        if depth == 2, inRun {
            inRun = false
            lastRunIsEmpty = !runHasText
        }
        if depth == 1, inItem {
            inItem = false
            if length - escapes.saved > StringOpening.limit { facts.add(.longText) }
            for _ in 0..<emptyRuns { facts.add(.emptyRun) }
        }
        return .proceed
    }

    var takesTextPieces: Bool { true }

    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard textDepth != nil else { return }
        length += OpeningText.units(bytes)
        runHasText = true
        if countsEscapes { escapes.read(bytes) }
    }
}
