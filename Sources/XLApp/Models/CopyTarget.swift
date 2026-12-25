import Foundation
import XLReport

/// Why a place chosen in the save panel is refused before the write (design 2.7 §5, step 3). Execution checks the
/// target again before the commit; the model checks earlier only to give a clear text.
public enum CopyTargetError: Error, Equatable, Sendable {
    /// The target leads to the opened file itself: by the same name, a link or a hard link (НФТ-1).
    case isSource
    /// The real path of the target does not end with the extension of the source: Excel would not open it.
    case wrongExtension(expected: String)
}

/// Where and under what name the optimized copy is offered, and what is checked in the place the user chose
/// (design 2.7 §5). No panel here: the view asks the panel; the model hands the URL back to `check`.
public struct CopyTarget: Sendable {
    /// The longest file name of APFS and HFS+, in bytes of UTF-8.
    private static let nameLimit = 255

    private let mark: SourceMark
    private let displayName: String
    private let language: ReportLanguage
    /// The extension of the source as the disk knows it, lower case, without a dot: `xlsm` stays `xlsm`.
    public let fileExtension: String
    /// The panel opens in the folder of the source.
    public let directory: URL
    /// The copy is of a corrected workbook, made smaller or not: "(fixed)" in both languages (design 7.2).
    public let isRepaired: Bool

    /// - Parameters:
    ///   - source: the URL the workbook was opened from.
    ///   - mark: the identity of the opened file, taken while the access was open.
    public init(source: URL, mark: SourceMark, language: ReportLanguage, isRepaired: Bool = false) {
        self.mark = mark
        self.isRepaired = isRepaired
        self.language = language
        displayName = source.lastPathComponent
        fileExtension = mark.copyExtension
        directory = source.deletingLastPathComponent()
    }

    /// "Budget (optimized).xlsx" / "Бюджет (оптимизировано).xlsx", "Budget (fixed).xlsx": not hidden, not too long for the disk.
    public var defaultName: String {
        let localizer = Localizer(language: language)
        let suffix =
            isRepaired
            ? localizer.string(UIKey.repairCopyName.rawValue, [.literal("")])
            : " (" + localizer.string(UIKey.optimizeCopySuffix.rawValue) + ")"
        let ending = fileExtension.isEmpty ? "" : "." + fileExtension
        var stem = String(
            Self.clean((displayName as NSString).deletingPathExtension).drop { $0 == "." || $0 == " " })
        while !stem.isEmpty, (stem + suffix + ending).utf8.count > Self.nameLimit { stem.removeLast() }
        return stem.isEmpty ? String(suffix.dropFirst()) + ending : stem + suffix + ending
    }

    /// What the disk says about a place the user chose: the extension of its real name and whether it is the
    /// opened file. Both questions touch the disk, so they are asked off the main actor (`facts(of:)`).
    public struct TargetFacts: Sendable, Equatable {
        public let realExtension: String
        public let isSource: Bool
    }

    /// The place the user chose in the panel, before anything is written. nil if the task was cancelled while the
    /// disk had not answered (a network volume that hangs must not freeze the window).
    public func facts(of target: URL) async -> TargetFacts? {
        let mark = mark
        return await OffMain.run { Self.facts(of: target, mark: mark) }
    }

    /// The same questions, answered on the spot (tests and the model, where nobody waits for a disk).
    func factsNow(of target: URL) -> TargetFacts {
        Self.facts(of: target, mark: mark)
    }

    private static func facts(of target: URL, mark: SourceMark) -> TargetFacts {
        TargetFacts(
            realExtension: target.resolvingSymlinksInPath().pathExtension.lowercased(),
            isSource: mark.isSameFile(as: target))
    }

    /// The place the user chose in the panel, before anything is written.
    public func check(_ target: URL) throws(CopyTargetError) {
        try check(factsNow(of: target))
    }

    public func check(_ facts: TargetFacts) throws(CopyTargetError) {
        guard facts.realExtension == fileExtension else { throw .wrongExtension(expected: fileExtension) }
        guard !facts.isSource else { throw .isSource }
    }

    /// The words of the refusal.
    public func text(_ error: CopyTargetError) -> String {
        let localizer = Localizer(language: language)
        switch error {
        case .isSource: return localizer.string(UIKey.optimizeTargetIsSource.rawValue)
        case .wrongExtension(let expected):
            return localizer.string(UIKey.optimizeTargetWrongExtension.rawValue, [.literal("." + expected)])
        }
    }

    /// A name from the disk may hold control characters; a line break would break the field of the panel.
    private static func clean(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
    }
}
