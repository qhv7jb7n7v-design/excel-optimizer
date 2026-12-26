import XLPackage

/// Whether the cells the list names are the only ones of their address. In a sheet with two rows of one number, or with
/// a cell that stands in the row of another one, the edit can change this cell and the person look at that one.
struct ContentCells {
    private let fixes: [ContentFix]
    private let source: ContentBook

    init(_ fixes: [ContentFix], _ source: ContentBook) {
        self.fixes = fixes
        self.source = source
    }

    /// The file is to blame, not the list.
    func failures(changed: [PartName]) throws(SheetFormError) -> [ContentL2Failure] {
        var named: [String: [CellAddress: FixID]] = [:]
        for fix in fixes {
            for edit in fix.edits {
                if case .cell(let address, _) = edit.site {
                    named[edit.part.asciiLowercased, default: [:]][address] = fix.id
                }
            }
        }
        var failures: [ContentL2Failure] = []
        for part in changed {
            guard let cells = named[part.asciiLowercased] else { continue }
            if Task.isCancelled { throw .cancelled }
            let reader = CellReader(cells)
            do throws(PartReadError) {
                _ = try XMLReader(vocabulary: CellReader.vocabulary, limits: source.limits)
                    .parse(try source.stream(part), handler: reader)
            } catch {
                throw Task.isCancelled ? .cancelled : .unreadable(row: nil)
            }
            if let culprit = reader.repeated {
                failures.append(ContentL2Failure(reason: .unreadable, part: part, culprit: culprit))
            }
        }
        return failures
    }
}

private final class CellReader: XMLEventHandler {
    private static let (row, cell, reference) = (
        XMLName(.spreadsheetML, "row"), XMLName(.spreadsheetML, "c"), XMLName(nil, "r")
    )
    static let vocabulary = XMLVocabulary([row, cell, reference])
    private static let (rowID, cellID, referenceID) = (
        vocabulary.id(of: row), vocabulary.id(of: cell), vocabulary.id(of: reference)
    )

    private let named: [CellAddress: FixID]
    private var seen: Set<CellAddress> = []
    private(set) var repeated: FixID?
    private var (number, column) = (0, 0)

    init(_ named: [CellAddress: FixID]) { self.named = named }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let name = element.name, name == Self.rowID || name == Self.cellID else { return .proceed }
        let reference = Self.referenceID.flatMap { element.attribute($0) }
        if name == Self.rowID {
            number = reference.flatMap { Int($0) } ?? number + 1
            column = 0
            return .proceed
        }
        // one without an address follows the one before it
        let address = reference.flatMap { ContentBook.address($0[...]) } ?? CellAddress(row: number, column: column + 1)
        guard let address else { return .proceed }
        column = address.column
        guard let fix = named[address], !seen.insert(address).inserted else { return .proceed }
        repeated = fix
        return .stop
    }
}
