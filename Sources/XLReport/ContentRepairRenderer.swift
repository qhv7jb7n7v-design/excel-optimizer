import XLCore

/// The Markdown of `ContentRepairReport`: what was fixed and where, then the operations as in the report of an
/// optimization. Every value from the file goes through `TextSafety.markdown`.
public struct ContentRepairRenderer: Sendable {
    /// Places of one checkbox; the JSON report and the list of changes have all of them.
    static let placeLimit = 50
    /// Other sheets of one fix.
    static let sheetLimit = 5

    private let localizer: Localizer
    private let words: ContentWording
    private let operations: OptimizationRenderer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        words = ContentWording(language: language)
        operations = OptimizationRenderer(language: language)
    }

    public func render(_ report: ContentRepairReport, redaction: Redaction) -> String {
        let redaction = redaction.profile == .interface ? Redaction.random(profile: .userJSON) : redaction
        let optimization = report.optimization
        var lines = ["# " + text(Self.key("title", report)), ""]
        lines += result(report)
        lines += sizes(report)
        lines += fixes(report, redaction)
        lines += notes(report, redaction)
        lines += operations.operations(optimization)
        lines += operations.book(optimization)
        if fixedNamesMayBeGone(report) { lines += [text("md.repair.names.removed"), ""] }
        lines += operations.notOffered(optimization.findings, redaction)
        lines += checks(report)
        lines += ["## " + text("md.optimize.section.findings"), ""]
        lines += operations.findings(
            optimization.findings.filter { !OptimizationRenderer.isReason($0) }, redaction)
        return lines.joined(separator: "\n")
    }

    /// The texts that name the repair have others for the adaptation of Google Sheets.
    private static func key(_ name: String, _ report: ContentRepairReport) -> String {
        "md.\(report.mode == .adapt ? "adapt" : "repair").\(name)"
    }

    // MARK: Parts of the report

    private func result(_ report: ContentRepairReport) -> [String] {
        var lines = [
            "## " + text("md.optimize.section.result"), "",
            "**" + text(Self.key("outcome", report), [number(report.fixCount)]) + "**", "",
            text(Self.key("tryIt", report)), "",
        ]
        if report.askedToRecalculate { lines += [text("md.repair.recalculate"), ""] }
        if report.removedCalculationChain { lines += [text("md.repair.calcChain"), ""] }
        return lines
    }

    /// From the opened workbook to the copy, then what made the difference: the lines add up.
    private func sizes(_ report: ContentRepairReport) -> [String] {
        let sizes = report.sizes
        let operations = report.optimization.opportunities.reduce(Int64(0)) { $0 + ($1.actual ?? 0) }
        var lines = [
            "## " + text("md.optimize.section.sizes"), "",
            "- " + text("md.optimize.size.before", [bytes(sizes.source)]),
            "- " + text("md.optimize.size.after", [bytes(sizes.copy)]),
            "- "
                + text(
                    sizes.saved < 0 ? "md.optimize.size.grownDone" : "md.optimize.size.saved",
                    [
                        bytes(abs(sizes.saved)),
                        .literal(self.operations.percent(abs(sizes.saved), of: sizes.source)),
                    ]),
            "- " + text(Self.key("size.repair", report), [change(sizes.repairSaved)]),
            "- " + text("md.repair.size.operations", [change(operations)]),
        ]
        let service = sizes.operationsSaved - operations
        if service != 0 { lines.append("- " + text("md.repair.size.service", [change(service)])) }
        lines.append("- " + text("md.optimize.sha256", [.literal(report.sourceSHA256)]))
        if let codecs = report.optimization.codecs {
            lines.append("- " + text("md.optimize.codecs", [.literal(codecs)]))
        }
        return lines + [""]
    }

    private func fixes(_ report: ContentRepairReport, _ redaction: Redaction) -> [String] {
        var lines = ["## " + text(Self.key("section.fixes", report)), "", text("md.repair.noTexts"), ""]
        for group in report.groups {
            lines += [
                "### " + text(title(group, report), [number(group.fixes.count)]), "",
            ]
            lines += group.fixes.prefix(Self.placeLimit).map { "- " + fix($0, redaction) }
            let hidden = group.fixes.count - Self.placeLimit
            if hidden > 0 { lines.append("- " + text("md.repair.more", [number(hidden)])) }
            let byHand = mentions(group, redaction)
            if !byHand.isEmpty { lines += ["", text("md.repair.byHand"), ""] + byHand.map { "- " + $0 } }
            lines.append("")
        }
        return lines
    }

    private func title(_ group: ContentFixGroup, _ report: ContentRepairReport) -> String {
        group.consent == .record ? Self.key("group.record", report) : "md.repair.group.\(Self.key(group.consent))"
    }

    /// The places nothing was done to: the person has to compare them with the spreadsheet.
    private func notes(_ report: ContentRepairReport, _ redaction: Redaction) -> [String] {
        let notes = report.notes ?? []
        guard !notes.isEmpty else { return [] }
        var lines = [
            "## " + text("ui.google.notes.title", [number(notes.count)]), "", text("ui.google.notes.lead"), "",
        ]
        let groups = Dictionary(grouping: notes) { ContentWording.googleKey($0.kind, $0.reason) }
        for (key, own) in groups.sorted(by: { $0.key < $1.key }) {
            lines += ["### " + text(key + ".title"), "", text(key + ".text"), ""]
            lines += own.prefix(Self.placeLimit).map {
                "- " + TextSafety.markdown(words.place($0.place, redaction: redaction))
            }
            let hidden = own.count - Self.placeLimit
            if hidden > 0 { lines.append("- " + text("md.repair.more", [number(hidden)])) }
            lines.append("")
        }
        return lines
    }

    /// The place, the new name of a sheet or what was wrong in our own words, and what is lost.
    private func fix(_ fix: ContentFixEntry, _ redaction: Redaction) -> String {
        var places = ([fix.place] + fix.alsoAt.prefix(Self.sheetLimit)).map { words.place($0, redaction: redaction) }
        let hidden = fix.alsoAt.count - Self.sheetLimit
        if hidden > 0 { places.append(localizer.string("ui.repair.list.otherSheets", [number(hidden)])) }
        var pieces = [places.joined(separator: "; ")]
        if let name = fix.newName {
            pieces.append(localizer.string("md.repair.newName", [.literal(words.name(name, redaction))]))
        } else if let what = words.change(fix.kind) ?? words.before(fix.kind) {
            pieces.append(what)
        }
        switch fix.loss {
        case .none: break
        // a sentence of its own
        case .alreadyLost, .noticeable: pieces.append(words.loss(fix.loss))
        case .formula, .data:
            pieces.append(localizer.string("md.repair.loss", [.literal(words.loss(fix.loss))]))
        }
        return TextSafety.markdown(pieces.joined(separator: " — "))
    }

    /// Each sentence once: a sheet may be mentioned in many parts.
    private func mentions(_ group: ContentFixGroup, _ redaction: Redaction) -> [String] {
        var sentences: [String] = []
        for fix in group.fixes {
            guard let name = fix.place.name.map({ words.name($0, redaction) }) else { continue }
            for kind in ContentMention.Kind.allCases where fix.mentions.contains(where: { $0.kind == kind }) {
                guard let sentence = words.mention(kind, oldName: name).map(TextSafety.markdown),
                    !sentences.contains(sentence)
                else { continue }
                sentences.append(sentence)
            }
        }
        return sentences
    }

    /// The checks of the operations saw only the corrected workbook, so what they say about "the source" is not
    /// repeated: with the check of the repair they make one statement about the opened workbook.
    private func checks(_ report: ContentRepairReport) -> [String] {
        var lines = ["## " + text("md.optimize.section.l1"), ""]
        let l1 = report.optimization.l1
        if report.check.passed, l1?.passed == true, report.optimization.l2?.passed != false {
            lines += [text("md.repair.check.passed", [number(report.fixCount)]), ""]
        } else {
            lines += [text("md.repair.check.failed"), ""]
        }
        if let l1 { lines += operations.l1Lines(l1) }
        return lines + [""]
    }

    /// The operations know nothing of the fixes, and the report does not know which names went.
    private func fixedNamesMayBeGone(_ report: ContentRepairReport) -> Bool {
        report.optimization.book?.names.contains { $0.removed > 0 } == true
            && report.groups.contains { $0.fixes.contains { $0.place.kind == .name } }
    }

    // MARK: Words

    /// The raw value is the word of the command line, with a hyphen.
    static func key(_ consent: ConsentKind) -> String {
        consent.rawValue.split(separator: "-").enumerated().map { index, word in
            index == 0 ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined()
    }

    /// "−2.9 MB" for bytes taken off, "+10 KB" for bytes added.
    private func change(_ saved: Int64) -> TextArgument {
        .literal((saved > 0 ? "\u{2212}" : saved < 0 ? "+" : "") + localizer.byteCount(abs(saved)))
    }

    private func bytes(_ count: Int64) -> TextArgument { .literal(localizer.byteCount(count)) }
    private func number(_ value: Int) -> TextArgument { .integer(Int64(value)) }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }
}
