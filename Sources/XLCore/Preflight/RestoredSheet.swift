import XLPackage

extension AnalysisContext {
    /// The context of the workbook as it will be when the sheet of the entry `position` has its part again: with
    /// everything the sheet itself leads to, which nobody has looked at so far. Without what was read before, as it is
    /// of the workbook without the sheet. nil: `package` is not a file.
    package func restoring(
        _ part: PartName, at position: Int, id: String, in package: any ReadOnlyPackage
    ) -> AnalysisContext? {
        guard let package = package as? ZipPackage, let main = format.mainPart,
            sheets.entries.indices.contains(position)
        else { return nil }
        let graph = PackageGraphBuilder.build(
            package, contentTypes: graph.contentTypes, limits: limits,
            restoring: RestoredLink(source: main, id: id, sheet: part))
        var entries = sheets.entries
        let old = entries[position]
        entries[position] = SheetEntry(
            index: old.index, name: old.name, sheetId: old.sheetId, relationshipId: id, part: part,
            kind: .worksheet, state: old.state)
        return AnalysisContext(
            format: format, policy: policy, index: index, graph: graph,
            ownership: OwnershipBuilder.ownership(graph, parts: index.parts),
            sheets: SheetDirectory(source: sheets.source, orderKnown: sheets.orderKnown, entries: entries),
            limits: limits, budget: budget, log: log)
    }
}
