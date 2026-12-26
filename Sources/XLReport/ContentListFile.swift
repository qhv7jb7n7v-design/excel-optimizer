import Foundation
import XLCore

/// One line of the list of changes. The texts are whole and as they are in the workbook; nil: the words of the kind.
public struct ContentListRow: Sendable {
    public let kind: FixKind
    public let place: ContentPlace
    /// The other sheets with the same text.
    public let alsoAt: [ContentPlace]
    public let before, after: String?
    public let loss: ContentLoss

    public init(
        kind: FixKind, place: ContentPlace, alsoAt: [ContentPlace] = [], before: String?, after: String?,
        loss: ContentLoss
    ) {
        self.kind = kind
        self.place = place
        self.alsoAt = alsoAt
        self.before = before
        self.after = after
        self.loss = loss
    }

    public init(_ fix: ContentFix) {
        self.init(
            kind: fix.kind, place: fix.place, alsoAt: fix.alsoAt, before: fix.before?.value, after: fix.after?.value,
            loss: fix.loss)
    }
}

/// The list of changes, the only file with texts of the workbook: "Save the List…" of the app and of `xlopt repair`.
/// `ContentListCSV` writes it.
public struct ContentListFile: Sendable, Equatable {
    /// Without the extension; with it, not hidden and not too long for the disk.
    public let name: String
    public let header: [String]
    public let records: [[String]]

    public init(name: String, header: [String], records: [[String]]) {
        self.name = name
        self.header = header
        self.records = records
    }

    public init(_ rows: some Sequence<ContentListRow>, of book: String, language: ReportLanguage) {
        let words = ContentWording(language: language)
        self.init(
            name: Self.name(of: book, words.localizer),
            header: ["column.place", "was", "will", "column.loss"].map {
                words.localizer.string("ui.repair.list.\($0)")
            },
            records: rows.map { row in
                [
                    // a line for each sheet: a long text is not said again
                    ([row.place] + row.alsoAt).map(words.place).joined(separator: "\n"),
                    row.before ?? words.before(row.kind) ?? "",
                    row.after ?? words.after(row.kind) ?? "", words.loss(row.loss),
                ]
            })
    }

    /// The longest file name of APFS and HFS+, in bytes of UTF-8.
    private static let nameLimit = 255

    private static func name(of book: String, _ localizer: Localizer) -> String {
        var stem = String((TextSafety.line(book) as NSString).deletingPathExtension.drop { $0 == "." || $0 == " " })
        func name() -> String { localizer.string("ui.repair.list.fileName", [.literal(stem)]) }
        while !stem.isEmpty, name().utf8.count + ".csv".utf8.count > nameLimit { stem.removeLast() }
        return stem.isEmpty ? String(name().drop { !$0.isLetter }) : name()
    }
}

/// CSV that a spreadsheet opens as text only. The cells come from the workbook, so every place where one of them could
/// begin a formula gets an apostrophe in front, not only the first sign: a program that splits the file at another
/// separator starts a cell in the middle of ours.
public enum ContentListCSV {
    /// The most a cell of Excel holds, in UTF-16 units. A longer field spills over the rows below it, and a formula
    /// could begin wherever it was torn.
    static let cellLimit = 32_767

    /// What Excel splits a CSV at: ";" where the comma is the decimal separator.
    public static func separator(for locale: Locale) -> Character {
        locale.decimalSeparator == "," ? ";" : ","
    }

    /// UTF-8 with the mark that makes Excel read it as such, every cell quoted, lines ended by CR LF.
    public static func data(_ file: ContentListFile, separator: Character = separator(for: .current)) -> Data {
        var data = Data("\u{FEFF}".utf8)
        for record in [file.header] + file.records {
            for row in rows(record) {
                data.append(contentsOf: row.map(quoted).joined(separator: String(separator)).utf8)
                data.append(contentsOf: "\r\n".utf8)
            }
        }
        return data
    }

    /// The record, and under it what did not fit into its cells: the short ones are said again, so that the place is on
    /// every row.
    static func rows(_ record: [String]) -> [[String]] {
        let cells = record.map(pieces)
        let count = cells.map(\.count).max() ?? 0
        return (0..<count).map { row in
            cells.map { $0.count == 1 ? $0[0] : row < $0.count ? $0[row] : "" }
        }
    }

    /// The signs that begin a formula, and their full width forms.
    private static let signs: Set<Unicode.Scalar> = [
        "=", "+", "-", "@", "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}",
    ]
    /// Where another program may end a cell. A blank may be one too, see `pieces`.
    private static let separators: Set<Unicode.Scalar> = [
        ",", ";", "|", ":", "^", "~", "\t", "\r", "\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}",
    ]
    /// May stand between the start of a cell and what the program reads of it.
    private static let quotes: Set<Unicode.Scalar> = ["\"", "'"]

    /// The text with its apostrophes, cut where a cell of Excel is full. Never empty.
    static func pieces(_ text: String) -> [String] {
        enum Position { case start, afterBlank, inside }
        let scalars = text.unicodeScalars
        var pieces: [String] = []
        var piece = String.UnicodeScalarView()
        var length = 0
        var position = Position.start
        // a line feed first is a blank that hides the start
        var needsGuard = scalars.first.map { ["\t", "\r", "\n"].contains($0) } ?? false
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let next = scalars.index(after: index)
            let size = scalar.value > 0xFFFF ? 2 : 1
            if signs.contains(scalar) {
                switch position {
                case .start: needsGuard = true
                // "A1 - B1" stays as it is: a lone sign is no formula
                case .afterBlank:
                    needsGuard = next < scalars.endIndex && !scalars[next].properties.isWhitespace
                case .inside: break
                }
            }
            if length + size + (needsGuard ? 1 : 0) > cellLimit {
                pieces.append(String(piece))
                piece = String.UnicodeScalarView()
                length = 0
                position = .start
                needsGuard = signs.contains(scalar) || ["\t", "\r", "\n"].contains(scalar)
            }
            if needsGuard {
                piece.append("'")
                length += 1
                needsGuard = false
            }
            piece.append(scalar)
            length += size
            if separators.contains(scalar) {
                position = .start
            } else if scalar.properties.isWhitespace {
                if position == .inside { position = .afterBlank }
            } else if !quotes.contains(scalar) {
                position = .inside
            }
            index = next
        }
        return pieces + [String(piece)]
    }

    private static func quoted(_ cell: String) -> String {
        "\"" + cell.replacing("\"", with: "\"\"") + "\""
    }
}
