import Foundation
import XLCore
import XLReport

/// What `xlopt repair` and `xlopt adapt` print when they write nothing: plain lines for a terminal, in the words of the
/// app's screen. A test holds the keys against those of the app.
struct RepairWords {
    let messages: Messages
    /// Of the list (`ContentProposal.mode`): one with causes of both kinds is told as a repair.
    var mode = ContentMode.repair

    /// Places of one checkbox, as many as the app shows.
    static let placeLimit = 50
    /// Of the places of one fix, and of a cause that stays.
    private static let sheetsShown = 5
    /// Of a text of the workbook; a longer one is told by its length.
    private static let textLimit = 120

    private var localizer: Localizer { messages.localizer }
    private var content: ContentWording { ContentWording(language: localizer.language) }

    // MARK: Keys

    /// "ui.repair.q.fontSize": the word of `--accept` without its hyphen.
    static func key(_ kind: ConsentKind, _ mode: ContentMode = .repair) -> String {
        if mode == .adapt { return ContentWording.googleKey(kind) ?? "" }
        if kind == .cellFont { return "ui.repair.q.cellFont" }
        let words = kind.rawValue.split(separator: "-")
        return "ui.repair.q." + (words.first ?? "") + words.dropFirst().map(\.capitalized).joined()
    }

    /// Whether the checkbox is of this kind of list. `--accept` knows those of both.
    static func hasText(for kind: ConsentKind, _ mode: ContentMode = .repair) -> Bool {
        Localizer(language: .en).hasText(for: key(kind, mode) + ".title")
    }

    static func hasAnyText(for kind: ConsentKind) -> Bool {
        ContentMode.allCases.contains { hasText(for: kind, $0) }
    }

    /// Whose words a checkbox has. Only `record` may stand for fixes of both kinds.
    private func mode(of kind: ConsentKind, _ fixes: [ContentFix]? = nil) -> ContentMode {
        if let fixes, !fixes.isEmpty { return fixes.allSatisfy { $0.kind.mode == .adapt } ? .adapt : .repair }
        return Self.hasText(for: kind, mode) ? mode : mode == .adapt ? .repair : .adapt
    }

    /// Of the command line itself; `adapt` has words of its own for all that name the repair.
    static func commandKey(_ name: String, _ mode: ContentMode) -> String { "cli.\(mode.rawValue).\(name)" }

    private func screen(_ name: String) -> String { "ui.\(mode == .adapt ? "google" : "repair").\(name)" }

    /// The title and the advice for a cause that stays; a nil title: the words of its finding.
    static func keys(_ leftover: ContentLeftover) -> (title: String?, advice: String) {
        if leftover.cause.rawValue.hasPrefix("GSHEET-") {
            let name =
                switch (leftover.reason, leftover.place) {
                case (.noSavedValue, _): "noValue"
                // the sheet is read, a group of its formulas is not understood
                case (.unreadable, .cells): "cells"
                case (.unreadable, _): "sheet"
                case (.notSupported, _), (.ambiguous, _), (.unknownMention, _), (.notLinked, _): "outside"
                }
            return ("ui.google.cant.\(name).title", "ui.google.cant.\(name).advice")
        }
        if leftover.reason == .notLinked {
            let title = leftover.cause.rawValue == "A-09.lostString" ? "texts" : "title"
            return ("ui.repair.cant.notLinked.\(title)", "ui.repair.cant.notLinked.advice")
        }
        let own: String? =
            switch (leftover.cause.rawValue, leftover.reason) {
            case ("A-09.calcChain", .ambiguous): "chainUnknown"
            case ("A-09.lostCellFormat", _): "cellFormat"
            case ("A-09.calcChain", _): "calcChain"
            case ("A-09.tableName", _): "tableName"
            case ("A-09.sharedFormula", _): "sharedFormula"
            case ("A-09.missingArgument", _): "missingArgument"
            case ("A-09.badAddress", .noSavedValue): "address"
            case ("A-09.longSheetName", .unknownMention): "sheetName"
            case ("A-02.duplicateSheetName", _): "sameSheets"
            case ("A-01.brokenRelationship", .ambiguous): "links"
            case ("A-09.cellAddress", _): "cellAddress"
            case ("A-09.damagedPart", _), (_, .unreadable): "damaged"
            default: nil
            }
        if let own { return ("ui.repair.cant.\(own).title", "ui.repair.cant.\(own).advice") }
        return switch leftover.reason {
        case .ambiguous, .unknownMention: (nil, "ui.repair.cant.ambiguous.advice")
        case .notSupported, .noSavedValue, .unreadable, .notLinked: (nil, "ui.repair.cant.notSupported.advice")
        }
    }

    // MARK: Words

    func problem(_ problem: SheetNameProblem) -> String {
        switch problem {
        case .empty: text("ui.repair.name.empty")
        case .tooLong(let length): text("ui.repair.name.long", [.integer(Int64(length))])
        case .forbiddenCharacters: text("ui.repair.name.characters")
        case .edgeApostrophe: text("ui.repair.name.apostrophe")
        case .taken: text("ui.repair.name.taken")
        }
    }

    /// The app shows a long text in full below its checkbox; the terminal shows the length and sends to `--list`.
    private func textKey(_ kind: ConsentKind, _ mode: ContentMode) -> String {
        switch kind {
        case .longText: "cli.repair.q.longText.text"
        case .header: "cli.repair.q.header.text"
        default: Self.key(kind, mode) + ".text"
        }
    }

    private func title(_ kind: ConsentKind, _ count: Int, _ fixes: [ContentFix]? = nil) -> String {
        let mode = mode(of: kind, fixes)
        return Self.hasText(for: kind, mode)
            ? text(Self.key(kind, mode) + ".title", [.integer(Int64(count))]) : kind.rawValue
    }

    /// The title without its number, to name the checkbox in a sentence.
    func name(_ kind: ConsentKind) -> String {
        let title = title(kind, 0)
        return title.hasSuffix(": 0") ? String(title.dropLast(3)) : title
    }

    // MARK: The list

    func list(_ proposal: ContentProposal, _ consents: [ContentConsent], of book: PreflightResult) -> [String] {
        let fixes = Dictionary(proposal.fixes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hasMacros = Self.hasMacros(book)
        var lines = [text(screen("title")), "", text(screen("section")) + ":"]
        for consent in consents {
            let own = consent.fixes.compactMap { fixes[$0] }
            lines += ["", "[\(consent.kind.rawValue)] " + title(consent.kind, own.count, own)]
            let mode = mode(of: consent.kind, own)
            if Self.hasText(for: consent.kind, mode) { lines.append("  " + text(textKey(consent.kind, mode))) }
            lines += additions(consent, own, hasMacros).map { "  " + $0 }
            lines += own.prefix(Self.placeLimit).map { "  - " + row($0) }
            if own.count > Self.placeLimit {
                lines.append("  " + messages.text("cli.repair.more", [String(own.count - Self.placeLimit)]))
            }
        }
        return lines + notes(proposal)
    }

    /// What stays as it is, for the person to look at.
    func notes(_ proposal: ContentProposal) -> [String] {
        guard !proposal.notes.isEmpty else { return [] }
        let count = TextArgument.integer(Int64(proposal.notes.count))
        var lines = ["", text("ui.google.notes.title", [count]), text("ui.google.notes.lead")]
        for (key, notes) in ContentWording.grouped(proposal.notes) {
            lines += ["", "- " + text(key + ".title"), "  " + text(key + ".text")]
            lines += notes.prefix(Self.placeLimit).map { note in
                "  - " + content.place(note.place) + (note.formula.map { ": " + shown($0.value, isCut: false) } ?? "")
            }
            if notes.count > Self.placeLimit {
                lines.append("  " + messages.text("cli.adapt.moreNotes", [String(notes.count - Self.placeLimit)]))
            }
        }
        return lines
    }

    private func additions(_ consent: ContentConsent, _ fixes: [ContentFix], _ hasMacros: Bool) -> [String] {
        var lines = ContentWording.googleAdditions(fixes).map { text($0) }
        if consent.recalculates, consent.kind != .recalculate { lines.append(text("ui.repair.q.also.recalculates")) }
        let references = fixes.reduce(0) { $0 + $1.renamedReferences }
        if references > 0 { lines.append(text("ui.repair.q.also.references", [.integer(Int64(references))])) }
        // the text of a formula becomes another one, or goes
        if hasMacros, fixes.contains(where: { $0.loss == .formula || $0.kind == .argumentCount }) {
            lines.append(text("ui.repair.q.also.formulaMacros"))
        }
        for fix in fixes {
            guard case .sheet(_, let name) = fix.place else { continue }
            for mention in fix.mentions where mention.count > 0 {
                let key: String? =
                    switch mention.kind {
                    case .formulaText: "formulas"
                    case .macro: "macros"
                    case .query: "queries"
                    case .connection: "connections"
                    case .documentProperties: nil  // Excel writes them anew
                    }
                guard let key else { continue }
                let line = text(
                    "ui.repair.q.mention.\(key)", [.literal(TextSafety.line(fix.before?.value ?? name.value))])
                if !lines.contains(line) { lines.append(line) }
            }
        }
        return lines
    }

    private func row(_ fix: ContentFix) -> String {
        let before = fix.before.map { shown($0.value, isCut: false) } ?? content.before(fix.kind) ?? ""
        let after =
            fix.after.map { shownAfter($0.value, of: fix.kind) } ?? TextSafety.line(content.after(fix.kind) ?? "")
        // only the lines of "after", which are safe one by one, stay lines
        let own = [shown([fix.place] + fix.alsoAt), before].map { TextArgument.literal(TextSafety.line($0)) }
        return text("cli.repair.change", own + [.literal(after)])
    }

    private func shown(_ places: [ContentPlace]) -> String {
        let hidden = places.count - Self.sheetsShown
        return places.prefix(Self.sheetsShown).map(content.place).joined(separator: "; ")
            + (hidden > 0 ? ". " + text("ui.repair.cant.more", [.integer(Int64(hidden))]) : "")
    }

    /// A line for every sheet stays a line here, under the change; a text that was cut is told by its length.
    private func shownAfter(_ value: String, of kind: FixKind) -> String {
        guard kind != .longText, value.contains("\n") else { return shown(value, isCut: true) }
        return TextSafety.firstLines(value).map { line in
            let line = TextSafety.line(line)
            return "\n      " + (line.count > Self.textLimit ? line.prefix(Self.textLimit) + "\u{2026}" : line)
        }.joined()
    }

    private func shown(_ value: String, isCut: Bool) -> String {
        if value.isEmpty { return text("ui.repair.was.emptyHeading") }
        let count = TextArgument.integer(Int64(value.utf16.count))
        if value.count <= Self.textLimit { return TextSafety.line(value) }
        guard isCut else { return text("ui.repair.list.characters", [count]) }
        let tail = TextSafety.line(String(value.suffix(40))).trimmingCharacters(in: .whitespaces)
        return text("ui.repair.list.firstCharacters", [count, .literal(tail)])
    }

    private static func hasMacros(_ book: PreflightResult) -> Bool {
        book.context?.index.entries.contains { entry in
            let name = entry.entryName.lowercased()
            return name.hasSuffix("vbaproject.bin") || name.contains("/macrosheets/")
        } ?? false
    }

    // MARK: No repair

    /// - Parameters:
    ///   - causes: what "Problems" found in the workbook.
    ///   - failures: the same as the last check counts it, for causes the list says nothing of.
    func obstacles(
        _ proposal: ContentProposal, _ consents: [ContentConsent], _ causes: [Finding], _ failures: [AuditFailure]
    ) -> [String] {
        var lines = [text(screen("cant.title")), text(screen("cant.lead")), ""]
        var told: Set<String> = []
        for leftover in proposal.leftovers {
            let keys = Self.keys(leftover)
            guard told.insert(leftover.cause.rawValue + keys.advice).inserted else { continue }
            let places = proposal.leftovers.filter {
                $0.cause == leftover.cause && Self.keys($0).advice == keys.advice
            }
            lines += obstacle(leftover.cause, title: keys.title, advice: keys.advice, places.map(\.place), causes)
        }
        if proposal.hasTooManyEdits {
            lines.append("- " + text(screen("cant.tooMany")))
            if mode == .repair { lines.append("  " + text("ui.repair.cant.tooMany.advice")) }
        }
        if proposal.fixes.isEmpty, proposal.leftovers.isEmpty {
            // the list knows nothing of it, but the last check would not let the copy through
            for failure in failures {
                switch failure {
                case .causeRemains(let code, _):
                    lines += obstacle(code, title: nil, advice: "ui.repair.cant.notSupported.advice", [], causes)
                case .unreadable:
                    lines.append("- " + messages.text("cli.repair.unchecked"))
                }
            }
        } else if !consents.isEmpty, !proposal.hasTooManyEdits {
            lines += ["", text(screen("cant.ours"), [.integer(Int64(consents.count))])]
            lines += consents.map { "- " + title($0.kind, $0.fixes.count) }
        }
        if mode == .adapt { return lines + ["", text("ui.google.cant.next")] }
        return lines + ["", text(consents.isEmpty ? "ui.repair.cant.next" : "ui.repair.cant.nextOurs")]
    }

    private func obstacle(
        _ cause: FindingCode, title: String?, advice: String, _ places: [ContentPlace], _ causes: [Finding]
    ) -> [String] {
        let own = "  " + text(advice)
        guard let title else {
            // the words of a finding have their places already
            let found = causes.filter { $0.code == cause }.map {
                "- " + TextSafety.line(localizer.text($0.message, redaction: Redaction(profile: .interface, key: nil)))
            }
            let more = "problem.\(cause.rawValue).advice"
            return (found.isEmpty ? ["- " + TextSafety.line(cause.rawValue)] : found) + [own]
                + (localizer.hasText(for: more) ? ["  " + text(more)] : [])
        }
        let named = places.filter {
            switch $0 {
            case .part, .workbook: false
            default: true
            }
        }
        return ["- " + text(title) + (named.isEmpty ? "" : ": " + shown(named)), own]
    }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        localizer.string(key, arguments)
    }
}
