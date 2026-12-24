import XLCore
import XLPackage

/// Whether a macro may look at the used range (RANGE-001 Р-3, RANGE-002 В-4). Any sign of a VBA project counts:
/// the content type of the main part may call a workbook with macros a plain one, and then nobody would ask. So does a
/// macro sheet of Excel 4, whatever the extension of the file: `APPLY.STYLE` calls a style by its name.
enum MacroPresence {
    static func isLikely(in context: AnalysisContext) -> Bool {
        if context.format.kind == .xlsm || context.format.kind == .xltm { return true }
        let kinds: Set<RelationshipKind> = [.xlMacrosheet, .xlIntlMacrosheet]
        if context.graph.relationships.contains(where: {
            $0.kind.rawValue == "ms:vbaProject" || kinds.contains($0.kind)
        }) {
            return true
        }
        return context.index.parts.contains { part in
            let type = context.graph.contentTypes.contentType(of: part)?.lowercased() ?? ""
            return part.asciiLowercased.hasSuffix("/vbaproject.bin") || type == "application/vnd.ms-office.vbaproject"
                || part.asciiLowercased.contains("/macrosheets/") || type.hasSuffix("macrosheet+xml")
        }
    }
}
