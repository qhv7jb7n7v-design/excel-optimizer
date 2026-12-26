import XLCore
import XLReport

/// The checkboxes of the step "Repair" (design 7.2, sections 3 and 4): the consents of the core with what the person
/// has typed and what is true of this workbook. No words here.
public enum ContentQuestions {
    /// Every fix is in exactly one of them, in the order of the screen. `typed`: the names of sheets as they are in
    /// the fields; absent: the suggestion. Throws for a list no person could consent to: a loss no checkbox owns up
    /// to, a change with nothing to show.
    public static func questions(
        _ fixes: [ContentFix], typed: [SheetKey: String], hasMacros: Bool
    ) throws(ContentError) -> [RepairQuestion] {
        let consents = try ContentConsent.group(fixes)
        // `group` has refused repeated ids
        let byID = Dictionary(fixes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = names(fixes, typed: typed)
        var questions: [RepairQuestion] = []
        for consent in consents {
            let own = consent.fixes.compactMap { byID[$0] }
            var changes: [RepairChange] = []
            for fix in own {
                changes.append(try change(fix, names: names))
            }
            questions.append(
                RepairQuestion(
                    kind: consent.kind, changes: changes,
                    names: own.compactMap { fix in sheet(of: fix).flatMap { sheet in names.first { $0.sheet == sheet } }
                    },
                    additions: additions(consent, own, hasMacros: hasMacros)))
        }
        return questions
    }

    // MARK: Changes

    private static func change(_ fix: ContentFix, names: [RepairSheetName]) throws(ContentError) -> RepairChange {
        var before = fix.before.map { RepairText.content($0.value) } ?? fix.kind.beforeWords.map(RepairText.described)
        var after = fix.after.map { RepairText.content($0.value) } ?? fix.kind.afterWords.map(RepairText.described)
        if fix.kind == .longText {
            if case .content(let text)? = before { before = .long(text) }
            if case .content(let text)? = after { after = .cut(text) }
        }
        if let sheet = sheet(of: fix), let name = names.first(where: { $0.sheet == sheet }) {
            after = .content(name.typed)
        }
        // an empty row would hide what the consent is to
        guard let before, let after else { throw .proposalFailed(nil) }
        return RepairChange(
            id: fix.id, place: fix.place, alsoAt: fix.alsoAt, before: before, after: after, loss: fix.loss,
            references: fix.renamedReferences, values: fix.values, consequences: fix.consequences)
    }

    // MARK: Names of sheets

    private static func sheet(of fix: ContentFix) -> SheetKey? {
        if case .sheetName(let sheet, _, _)? = fix.input { sheet } else { nil }
    }

    private static func names(_ fixes: [ContentFix], typed: [SheetKey: String]) -> [RepairSheetName] {
        let fields = fixes.compactMap { fix -> (sheet: SheetKey, old: String, text: String, taken: [String])? in
            guard case .sheetName(let sheet, let suggested, let taken)? = fix.input else { return nil }
            return (sheet, oldName(fix), typed[sheet] ?? suggested, taken)
        }
        return fields.map { field in
            let others = fields.filter { $0.sheet != field.sheet }.map(\.text)
            return RepairSheetName(
                sheet: field.sheet, oldName: field.old, typed: field.text,
                problem: SheetNameRule.check(field.text, taken: field.taken + others))
        }
    }

    private static func oldName(_ fix: ContentFix) -> String {
        if let before = fix.before { return before.value }
        return if case .sheet(_, let name) = fix.place { name.value } else { "" }
    }

    // MARK: Additions

    private static func additions(
        _ consent: ContentConsent, _ fixes: [ContentFix], hasMacros: Bool
    ) -> [RepairAddition] {
        var additions: [RepairAddition] = []
        // An array that does not grow did not grow before either: that is no other result, and `.record` promises the same.
        // The list says it at the cells.
        let same: Set<ContentConsequence> = consent.kind == .record ? [.fixedArea] : []
        if fixes.contains(where: { !$0.consequences.isSubset(of: same) }) { additions.append(.places) }
        if ContentWording.needsNewExcel(fixes) { additions.append(.newExcel) }
        if consent.recalculates, consent.kind != .recalculate { additions.append(.recalculates) }
        let references = fixes.reduce(0) { $0 + $1.renamedReferences }
        if references > 0 { additions.append(.references(references)) }
        // the text of a formula becomes another one, or goes
        if hasMacros,
            fixes.contains(where: { $0.loss == .formula || $0.kind == .argumentCount })
        {
            additions.append(.formulaMacros)
        }
        for kind in ContentMention.Kind.allCases where kind.words != nil {
            for fix in fixes where fix.mentions.contains(where: { $0.kind == kind && $0.count > 0 }) {
                let addition = RepairAddition.mention(kind, oldName: oldName(fix))
                if !additions.contains(addition) { additions.append(addition) }
            }
        }
        return additions
    }
}
