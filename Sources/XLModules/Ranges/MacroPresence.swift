import XLCore
import XLPackage

/// Whether a macro may look at the used range (RANGE-001 Р-3, RANGE-002 В-4). Any sign of a VBA project counts:
/// the content type of the main part may call a workbook with macros a plain one, and then nobody would ask.
enum MacroPresence {
    static func isLikely(in context: AnalysisContext) -> Bool {
        if context.format.kind == .xlsm || context.format.kind == .xltm { return true }
        if context.graph.relationships.contains(where: { $0.kind.rawValue == "ms:vbaProject" }) { return true }
        return context.index.parts.contains { part in
            part.asciiLowercased.hasSuffix("/vbaproject.bin")
                || context.graph.contentTypes.contentType(of: part)?.lowercased()
                    == "application/vnd.ms-office.vbaproject"
        }
    }
}
