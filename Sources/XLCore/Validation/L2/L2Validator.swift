import XLPackage

/// L2 of a written result, after L1 and before the commit (V-03; design 3.2, section 5.5; ADR-0012 §6). It reads the
/// open file that L1 read and that the commit renames, so what it proves is what the user gets.
///
/// Only the sheets changed by rule (`editSheet`) are checked: every other part L1 has shown to be the source's bytes,
/// or the source's without cuts by selector. L1 does not parse the markup of such a sheet; here both versions go
/// through libxml2 whole, and a sheet that cannot be read is a difference.
enum L2Validator {
    /// Two sheets at once, both versions of each: four readers.
    private static let concurrentSheets = 2

    /// nil: the plan changes no sheet by rule. Whatever cannot be read or decided is an `unreadable` difference;
    /// the only error is a cancelled task.
    static func validate(
        result: ReadOnlyFile, source: PreflightResult, plan: ExecutionPlan
    ) async throws(L2Error) -> L2Report? {
        var sheets: [(part: PartName, edit: SheetEdit)] = []
        for change in plan.changes {
            if case .editSheet(let edit) = change.action { sheets.append((change.part, edit)) }
        }
        guard !sheets.isEmpty else { return nil }

        guard let books = Books(result: result, source: source) else {
            // a cancelled read is no sign of damage
            if Task.isCancelled { throw .cancelled }
            return L2Report(
                sheetsChecked: sheets.count,
                differences: sheets.map { L2Difference(part: $0.part, check: .unreadable) })
        }
        if Task.isCancelled { throw .cancelled }
        let outcome = await withTaskGroup(of: Result<[L2Difference], L2Error>.self) { group in
            var waiting = sheets[...]
            for _ in 0..<concurrentSheets {
                guard let next = waiting.popFirst() else { break }
                group.addTask { await books.check(next.part, edit: next.edit) }
            }
            var found: [L2Difference] = []
            while let done = await group.next() {
                switch done {
                case .success(let differences): found += differences
                case .failure(let error):
                    group.cancelAll()
                    return Result<[L2Difference], L2Error>.failure(error)
                }
                if let next = waiting.popFirst() {
                    group.addTask { await books.check(next.part, edit: next.edit) }
                }
            }
            return .success(found)
        }
        if Task.isCancelled { throw .cancelled }
        return L2Report(sheetsChecked: sheets.count, differences: try outcome.get())
    }

    /// Both packages and the styles of both.
    private struct Books: Sendable {
        let source: ZipPackage
        let result: ZipPackage
        let graph: PackageGraph
        let sourceStyles: L2Styles
        let resultStyles: L2Styles
        let limits: ReadLimits

        /// nil: one of them cannot be opened, or its styles cannot be read.
        init?(result: ReadOnlyFile, source: PreflightResult) {
            guard let package = source.package as? ZipPackage, let context = source.context,
                let mainPart = source.format.mainPart
            else { return nil }
            // as in L1: our own codec beats the analysis limit of the compression ratio, and what analysis has read
            // says nothing about this check. A sheet is read a few times at most, each time within the part limit.
            var limits = context.limits
            limits.maxCompressionRatio = .max
            limits.ratioCheckAfterBytes = .max
            self.limits = limits
            graph = context.graph
            self.source = ZipPackage(
                file: package.file, index: package.index, limits: limits, budget: DecompressionBudget(limit: .max))
            do {
                self.result = ZipPackage(
                    file: result, index: try ZipArchiveReader.read(result, limits: limits), limits: limits,
                    budget: DecompressionBudget(limit: .max))
                let part = try L2Styles.part(graph: context.graph, mainPart: mainPart)
                sourceStyles = try Self.styles(part, in: self.source, limits: limits)
                resultStyles = try Self.styles(part, in: self.result, limits: limits)
            } catch {
                return nil
            }
        }

        private static func styles(
            _ part: PartName?, in package: ZipPackage, limits: ReadLimits
        ) throws(PartReadError) -> L2Styles {
            guard let part else { return try L2Styles.read(nil, limits: limits) }
            return try L2Styles.read(try package.stream(part), limits: limits)
        }

        func check(_ part: PartName, edit: SheetEdit) async -> Result<[L2Difference], L2Error> {
            let related: L2Related
            do throws(PartReadError) {
                related = try L2Areas.related(to: part, graph: graph, package: source, limits: limits)
            } catch {
                return .success([L2Difference(part: part, check: .unreadable)])
            }
            do throws(L2Error) {
                return .success(
                    try await DeclaredChanges.check(
                        part, source: L2SheetSource(part, in: source), copy: L2SheetSource(part, in: result),
                        sourceStyles: sourceStyles, copyStyles: resultStyles, related: related, edit: edit,
                        limits: limits))
            } catch {
                return .failure(error)
            }
        }
    }
}
