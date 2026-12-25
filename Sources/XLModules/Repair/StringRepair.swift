// Empty runs in the shared strings (24), and the texts of the headings that rule K2 needs.

import XLCore
import XLPackage

extension RepairRun {
    private var stringPart: PartName? {
        context.format.mainPart.flatMap { context.graph.parts(of: $0, "sharedStrings").first }
    }

    mutating func repairStrings() throws {
        guard let part = stringPart else { return }
        let taken = take(["emptyRun"], of: part)
        guard !taken.isEmpty else { return }
        let pass = RunPass(part: part)
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        found.add(pass.drafts)
        settle(taken, seen: ["emptyRun": pass.drafts.count])
    }

    /// The texts of these shared strings; nil: the part cannot be read.
    func strings(_ wanted: Set<Int>) throws -> [Int: String]? {
        guard !wanted.isEmpty else { return [:] }
        guard let part = stringPart else { return nil }
        let pass = StringTextPass(wanted)
        return try read(part, pass) ? pass.texts : nil
    }

    /// How many shared strings there are; nil: the part cannot be read.
    func stringCount() throws -> Int? {
        guard let part = stringPart else { return 0 }
        let pass = StringTextPass([])
        return try read(part, pass) ? pass.count : nil
    }
}

/// An empty run with another run after it. The last run may be empty.
private final class RunPass: RepairPass {
    private static let shared = RepairNames(["sst", "si", "r", "t"])

    private let part: PartName
    private var hasText = false
    private var isInText = false
    /// The run before this one, when it is empty.
    private var empty: [NodeStep]?
    private(set) var drafts: [RepairDraft] = []

    init(part: PartName) {
        self.part = part
        super.init(Self.shared)
    }

    override var takesTextPieces: Bool { true }

    override func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        if isInText { hasText = true }
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        switch (element.depth, key) {
        case (1, _): empty = nil
        case (2, "r"):
            if let site = empty {
                drafts.append(
                    RepairDraft(
                        kind: .emptyRun, place: .part(part), loss: .none,
                        edits: [ContentEdit(part: part, site: .node(site), operation: .remove)]))
            }
            (empty, hasText) = (nil, false)
        case (3, "t"): isInText = self.key(at: 2) == "r"
        default: break
        }
        return .proceed
    }

    override func closed(_ key: String, depth: Int) {
        if depth == 3 { isInText = false }
        if depth == 2, key == "r", !hasText { empty = site() }
    }
}

private final class StringTextPass: RepairPass {
    private static let shared = RepairNames(["sst", "si", "r", "t"])

    private let wanted: Set<Int>
    private(set) var texts: [Int: String] = [:]
    private var number = -1
    var count: Int { number + 1 }
    private var isWanted = false

    init(_ wanted: Set<Int>) {
        self.wanted = wanted
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if element.depth == 1, key == "si" {
            number += 1
            isWanted = wanted.contains(number)
            if isWanted { texts[number] = "" }
        }
        let isShown = element.depth == 2 || element.depth == 3 && self.key(at: 2) == "r"
        return isWanted && isShown && key == "t" ? .collectText : .proceed
    }

    override func read(_ text: String, _ key: String, depth: Int) { texts[number, default: ""] += text }
}
