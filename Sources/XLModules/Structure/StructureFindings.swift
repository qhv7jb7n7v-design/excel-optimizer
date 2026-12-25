import Foundation

/// Thresholds of the signal findings (techcard A-02, §14).
enum SignalThresholds {
    static let manyCellFormats = 4000  // revisit after spike 4
    static let manyCustomCellStyles = 500
    static let manyDxfs: Int? = nil  // to be chosen after spike 4; nil = no finding
}

/// The findings of techcard A-02, §14.
extension StructureRun {
    private static let warnings: Set<String> = [
        "noVisibleSheet", "sheetPartMissing", "sheetRelationshipUnexpected", "sheetRelationshipUnlisted",
        "duplicateSheetName", "vbaInNonMacroWorkbook", "vbaProjectNotCfb", "definedNamesWithRefError",
        "duplicateDefinedName", "localSheetIdOutOfRange", "externalReferenceMismatch", "partUnreadable",
        "mixedConformance",
    ]

    /// `sheetPartMissing` of a sheet whose link is empty: Excel opens such a workbook and refuses one where the link
    /// leads nowhere (card A-09, 2.2).
    private static let withoutLink = "sheetPartMissingWithoutLink"

    static func severity(_ name: String) -> Severity {
        warnings.contains(name) ? .warning : .info
    }

    func findings(for report: WorkbookStructure) throws -> [Finding] {
        var found: [Finding] = []
        let factory = FindingFactory(module: ModuleID(rawValue: "A-02"))
        func add(_ name: String, _ arguments: [TextArgument] = [], _ subjects: [ObjectRef] = []) {
            let (name, form) = name == Self.withoutLink ? ("sheetPartMissing", "WithoutLink") : (name, "")
            found.append(
                factory.finding(name, Self.severity(name), form: form, arguments: arguments, subjects: subjects))
        }
        func addCounted(_ name: String, _ count: Int, _ subjects: [ObjectRef] = []) {
            if count > 0 { add(name, [.integer(Int64(count))], subjects) }
        }

        sheetFindings(report, add: add, addCounted: addCounted)
        styleFindings(report, add: add, addCounted: addCounted)
        if case .value(let names) = report.definedNames {
            addCounted("definedNamesWithRefError", names.textContainsRefError)
            addCounted("hiddenDefinedNames", names.hidden)
            addCounted("duplicateDefinedName", names.duplicates)
            addCounted("localSheetIdOutOfRange", workbook.localSheetIdsOutOfRange)
        }
        for cache in unusedCaches { add("pivotCacheWithoutPivotTable", [], [.part(cache)]) }
        try linkFindings(report, add: add, addCounted: addCounted)
        macroFindings(report, add: add, addCounted: addCounted)

        for (part, reason) in reads.unreadable.sorted(by: { $0.key < $1.key }) {
            found.append(factory.partUnreadable(part, reason: reason))
        }
        if !reads.mixedParts.isEmpty {
            add("mixedConformance", [], reads.mixedParts.sorted().map { .part($0) })
        }
        return found
    }

    typealias Add = (String, [TextArgument], [ObjectRef]) -> Void
    typealias AddCounted = (String, Int, [ObjectRef]) -> Void

    /// A sheet by its part, by its tab when it has none, by its relationship when even that is unknown.
    private func subject(_ position: Int) -> ObjectRef? {
        let entry = context.sheets.entries[position]
        if let part = entry.part { return .sheet(.part(part)) }
        if let index = entry.index { return .sheet(.tabIndex(index)) }
        guard let main, let id = entry.relationshipId else { return nil }
        return .relationship(source: main, id: id)
    }

    private func sheetFindings(_ report: WorkbookStructure, add: Add, addCounted: AddCounted) {
        // the text always asks for the sheet: its name, else its part, else "?"
        func nameArgument(_ sheet: SheetInfo) -> [TextArgument] {
            if case .value(let name) = sheet.name { return [.sensitive(name)] }
            return [sheet.part.map { .part($0) } ?? .literal("?")]
        }
        for (name, position) in sheetNotes {
            let hasLink = context.sheets.entries[position].relationshipId?.isEmpty == false
            add(
                name == "sheetPartMissing" && !hasLink ? Self.withoutLink : name, nameArgument(report.sheets[position]),
                subject(position).map { [$0] } ?? [])
        }
        for relationship in unlisted {
            add("sheetRelationshipUnlisted", [], main.map { [.relationship(source: $0, id: relationship.id)] } ?? [])
        }
        for (state, name) in [(SheetState.hidden, "hiddenSheets"), (.veryHidden, "veryHiddenSheets")] {
            let positions = report.sheets.indices.filter { report.sheets[$0].state == .value(state) }
            addCounted(name, positions.count, positions.compactMap(subject))
        }
        if context.sheets.source != .partNamesOnly, !report.sheets.isEmpty,
            !report.sheets.contains(where: { $0.state == .value(.visible) })
        {
            add("noVisibleSheet", [], [])
        }
        var seen: Set<[UInt8]> = []
        let repeated = report.sheets.indices.filter { position in
            guard case .value(let name) = report.sheets[position].name else { return false }
            let folded = name.value.folding(options: .caseInsensitive, locale: nil)
            return !seen.insert(Array(folded.utf8)).inserted
        }
        if !repeated.isEmpty { add("duplicateSheetName", [], repeated.compactMap(subject)) }
        for (position, sheet) in report.sheets.enumerated() {
            if case .value(let ref) = sheet.dimension, SheetHeadScanner.isLarge(ref) {
                add("largeDimension", nameArgument(sheet), subject(position).map { [$0] } ?? [])
            }
        }
    }

    private func styleFindings(_ report: WorkbookStructure, add: Add, addCounted: AddCounted) {
        guard case .value(let styles) = report.styles else { return }
        let subjects = mainTargets("styles").prefix(1).map { ObjectRef.part($0) }
        if !styles.declaredCountMismatches.isEmpty {
            add("styleCountMismatch", [.literal(styles.declaredCountMismatches.joined(separator: ", "))], subjects)
        }
        if styles.cellXfs > SignalThresholds.manyCellFormats {
            addCounted("manyCellFormats", styles.cellXfs, subjects)
        }
        if let limit = SignalThresholds.manyDxfs, styles.dxfs > limit {
            addCounted("manyDxfs", styles.dxfs, subjects)
        }
        if styles.cellStylesCustom > SignalThresholds.manyCustomCellStyles {
            addCounted("manyCustomCellStyles", styles.cellStylesCustom, subjects)
        }
    }

    private func linkFindings(_ report: WorkbookStructure, add: Add, addCounted: AddCounted) throws {
        let links = report.externalLinks.map(\.part)
        addCounted("externalLinksPresent", links.count, links.map { .part($0) })
        guard unreadableWorkbook == nil else { return }
        let found = Set(links)
        let danglingReference = try workbook.externalReferences.contains { id in
            try Task.checkCancellation()
            return mainPart(of: id).map { !found.contains($0) } ?? true
        }
        if danglingReference || report.externalLinks.contains(where: { $0.listedInWorkbook == .value(false) }) {
            add("externalReferenceMismatch", [], [])
        }
    }

    private func macroFindings(_ report: WorkbookStructure, add: Add, addCounted: AddCounted) {
        let macros = report.macros
        if let vba = macros.vba {
            let subjects: [ObjectRef] = [.part(vba.part)]
            if !vba.hasCfbSignature { add("vbaProjectNotCfb", [], subjects) }
            switch context.format.kind {
            case .xlsx, .xltx: add("vbaInNonMacroWorkbook", [], subjects)
            case .xlsm, .xltm, .xlam: add("vbaPresentAffectsNames", [], subjects)
            case .xlsb, nil: break
            }
        }
        func positions(_ kinds: SheetKind...) -> [ObjectRef] {
            report.sheets.indices.filter { report.sheets[$0].kind.map(kinds.contains) ?? false }.compactMap(subject)
        }
        addCounted("macroSheetsPresent", macros.macroSheetCount, positions(.macrosheet, .intlMacrosheet))
        addCounted("dialogSheetsPresent", macros.dialogSheetCount, positions(.dialogsheet))
    }
}
