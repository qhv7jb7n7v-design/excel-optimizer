import XLPackage

/// L2 of a written result, after L1 and before the commit (V-03, V-06; design 3.2, section 5.5, and 4.2, section 7;
/// ADR-0012 §6, ADR-0013 §7). It reads the open file that L1 read and that the commit renames, so what it proves is
/// what the user gets.
///
/// Checked are the sheets changed by rule (`editSheet`): every other part L1 has shown to be the source's bytes, or the
/// source's without cuts by selector. L1 does not parse the markup of such a sheet; here both versions go through
/// libxml2 whole, and a sheet that cannot be read is a difference. If names or links went, the workbook, the parts with
/// new numbers and then every part of the copy are checked too: a call of a removed name stands where nothing changed.
/// If cell styles went, both `styles.xml` are compared and all of the source is searched for the names of those styles
/// (design 5.2, 4.4).
enum L2Validator {
    /// Two parts at once, both versions of a sheet: four readers.
    private static let concurrentParts = 2

    /// nil: the plan changes no sheet by rule, no names or links and no styles. Whatever cannot be read or decided is an
    /// `unreadable` difference; the only error is a cancelled task.
    static func validate(
        result: ReadOnlyFile, source: PreflightResult, plan: ExecutionPlan
    ) async throws(L2Error) -> L2Report? {
        let work = Work(plan)
        guard !work.isEmpty else { return nil }
        let sheets = work.sheets.count
        let books: Books
        do throws(Books.Unreadable) {
            books = try Books(result: result, source: source, readsLooks: work.changesLooks)
        } catch {
            // a cancelled read is no sign of damage
            if Task.isCancelled { throw .cancelled }
            let parts: [PartName] =
                switch error {
                case .styles(let part): [part]
                case .package:
                    work.sheets.map(\.part) + work.styles
                        + (work.changesBook ? [source.format.mainPart ?? .contentTypes] : [])
                }
            return L2Report(
                sheetsChecked: sheets, differences: parts.map { L2Difference(part: $0, check: .unreadable) })
        }
        if Task.isCancelled { throw .cancelled }

        var found: [L2Difference] = []
        for part in work.styles {
            found += try await books.checkStyles(part, outcome: plan.styles)
        }
        var book: BookCheck?
        if work.changesBook {
            do throws(SheetFormError) {
                book = try BookCheck(work, books)
            } catch {
                if case .cancelled = error { throw .cancelled }
                return L2Report(
                    sheetsChecked: sheets, differences: [L2Difference(part: books.workbook, check: .unreadable)])
            }
        }
        if let book {
            found += book.differences
            // without the right tables no number can be judged, and the copy is refused anyway
            guard book.targets != nil else { return L2Report(sheetsChecked: sheets, differences: found, plan: plan) }
        }

        var strayAreas: [CellArea] = []
        if work.cutsCells {
            do throws(PartReadError) {
                let strays = try L2Areas.strays(
                    workbook: books.workbook, graph: books.graph, package: books.source, limits: books.limits)
                found += strays.sheets.map { L2Difference(part: $0, check: .unreadable) }
                strayAreas = strays.areas
            } catch {
                if Task.isCancelled { throw .cancelled }
                found.append(L2Difference(part: books.workbook, check: .unreadable))
            }
        }

        let targets = book?.targets
        let areas = strayAreas
        var jobs: [@Sendable () async -> Result<L2Outcome, L2Error>] = work.sheets.map { sheet in
            {
                await books.check(sheet.part, edit: sheet.edit, targets: targets, strays: areas)
                    .map { L2Outcome(differences: $0) }
            }
        }
        if let book { jobs += book.jobs }
        let outcome = try await run(jobs)
        found += outcome.differences
        // the texts of cells are read only if an address is made of them, and not for a copy refused anyway
        if let book, outcome.calls.union(book.calls).contains(.address), found.isEmpty {
            found += try await run(book.cellJobs).differences
        }
        if Task.isCancelled { throw .cancelled }
        // a part that lost styles may be among those of the book, under a name of another case
        let parts = Set(((book?.parts ?? []) + work.styles).map(\.asciiLowercased))
        return L2Report(sheetsChecked: sheets, partsChecked: parts.count, differences: found, plan: plan)
    }

    private static func run(
        _ jobs: [@Sendable () async -> Result<L2Outcome, L2Error>]
    ) async throws(L2Error) -> L2Outcome {
        let outcome = await withTaskGroup(of: Result<L2Outcome, L2Error>.self) { group in
            var waiting = jobs[...]
            for _ in 0..<concurrentParts {
                guard let next = waiting.popFirst() else { break }
                group.addTask(operation: next)
            }
            var found = L2Outcome()
            while let done = await group.next() {
                switch done {
                case .success(let outcome):
                    found.differences += outcome.differences
                    found.calls.formUnion(outcome.calls)
                case .failure(let error):
                    group.cancelAll()
                    return Result<L2Outcome, L2Error>.failure(error)
                }
                if let next = waiting.popFirst() { group.addTask(operation: next) }
            }
            return .success(found)
        }
        return try outcome.get()
    }

    /// What of the plan is checked here.
    fileprivate struct Work {
        var sheets: [(part: PartName, edit: SheetEdit)] = []
        var parts: [(part: PartName, edit: FormulaPartEdit)] = []
        var styles: [PartName] = []
        /// Positions that go, from 0.
        var names: Set<Int> = []
        var links: Set<Int> = []
        private var changesNumbers = false

        init(_ plan: ExecutionPlan) {
            for change in plan.changes {
                switch change.action {
                case .editSheet(let edit):
                    sheets.append((change.part, edit))
                    if edit.numbers != nil { changesNumbers = true }
                case .editFormulas(let edit): parts.append((change.part, edit))
                case .editStyles: styles.append(change.part)
                // L1 has compared the bytes; no `default`, so that a new action does not pass unseen
                case .delete, .recompressIfSmaller, .edit: break
                }
            }
            if let book = plan.book {
                names = Set(book.removedNames.map { Int($0) })
                links = Set(book.removedLinks.map { Int($0) - 1 })
            } else {
                for part in parts {
                    names.formUnion(part.edit.names?.indices.map { Int($0) } ?? [])
                    links.formUnion(part.edit.links?.indices.map { Int($0) } ?? [])
                }
            }
        }

        /// New numbers and cuts by selector leave every cell its style, whatever the style is.
        var changesLooks: Bool {
            sheets.contains { $0.edit.cells != nil || $0.edit.lines != nil || !$0.edit.formats.isEmpty }
        }

        /// Cells or the styles of rows and columns.
        var cutsCells: Bool { sheets.contains { $0.edit.cells != nil || $0.edit.lines != nil } }

        var changesBook: Bool { !parts.isEmpty || !names.isEmpty || !links.isEmpty || changesNumbers }
        var isEmpty: Bool { sheets.isEmpty && styles.isEmpty && !changesBook }
    }

    /// The checks of design 4.2, 7.2, items 1 and 3 to 5.
    private struct BookCheck {
        /// Of the workbook itself.
        var differences: [L2Difference] = []
        /// nil: the copy has other links than declared.
        let targets: LinkTargets?
        /// Every part of the copy that may hold a formula or a text that calls a name.
        private(set) var parts: [PartName] = []
        private(set) var jobs: [@Sendable () async -> Result<L2Outcome, L2Error>] = []
        /// Of the names of the copy that are in use by themselves.
        private(set) var calls: L2Calls = []
        /// The texts of cells, to be read if some `HYPERLINK` has a computed address.
        private(set) var cellJobs: [@Sendable () async -> Result<L2Outcome, L2Error>] = []

        init(_ work: Work, _ books: Books) throws(SheetFormError) {
            let (workbook, limits) = (books.workbook, books.limits)
            targets = LinkTargets(
                source: try BookLinks.read(workbook, in: books.source.package(of: workbook), limits: limits),
                copy: try BookLinks.read(workbook, in: books.result.package(of: workbook), limits: limits),
                removed: Set(work.links.map { UInt32($0 + 1) }))
            guard let targets else {
                differences = [L2Difference(part: workbook, check: .externalLinks)]
                return
            }
            let old = try BookForm.read(books.open(workbook, in: books.source), targets: nil, limits: limits)
            let new = try BookForm.read(books.open(workbook, in: books.result), targets: targets, limits: limits)
            differences = old.differences(in: new, names: work.names, links: work.links).map {
                L2Difference(part: workbook, check: $0)
            }
            let texts = work.names.filter(old.names.indices.contains).map { old.names[$0].text }
            var (removed, kinds) = (RemovedNames(texts), RemovedNameKinds())
            if !removed.isEmpty {
                let sheets = books.macroSheets
                kinds = try RemovedNameKinds.read(
                    work.names, books.open(workbook, in: books.source), macroSheets: sheets, limits: limits)
                let left = try NameCallers.read(
                    { () throws(SheetFormError) in try books.open(workbook, in: books.result) }, macroSheets: sheets,
                    limits: limits)
                removed = RemovedNames(texts, callers: left.callers)
                calls = left.own
                if !kinds.reserved.isEmpty || kinds.areReached(by: calls) {
                    differences.append(L2Difference(part: workbook, check: .definedNames))
                }
            }
            let (names, known) = (removed, kinds)

            for (part, edit) in work.parts where part.asciiLowercased != workbook.asciiLowercased {
                jobs.append { books.compare(part, edit, targets).map { L2Outcome(differences: $0) } }
            }
            guard !removed.isEmpty || !targets.isIdentity else { return }
            // a number is compared above in a part of the plan, and is as it was in any other
            let compared = Set((work.parts.map(\.part) + work.sheets.map(\.part) + [workbook]).map(\.asciiLowercased))
            for part in books.result.index.parts {
                switch books.mentions.content(of: part) {
                case .relationships:
                    // no part of the count: what it says belongs to its owner
                    if !removed.isEmpty { jobs.append { books.look(through: part, names, known) } }
                    continue
                case .formulas:
                    let own = compared.contains(part.asciiLowercased) || targets.isIdentity ? nil : targets
                    jobs.append { books.look(through: part, names, known, own) }
                    if !removed.isEmpty { cellJobs.append { books.lookInCells(of: part, names, known) } }
                case .macros where !removed.isEmpty, .queries where !removed.isEmpty,
                    .controls where !removed.isEmpty:
                    jobs.append { books.look(through: part, names, known, positions: work.names) }
                default: continue
                }
                parts.append(part)
            }
        }
    }

    /// Both packages and the looks of both.
    fileprivate struct Books: Sendable {
        let source: L2Package
        let result: L2Package
        let workbook: PartName
        let graph: PackageGraph
        /// Read only if cells, lines or rules go: `L2Styles` stops at markup that is no matter to anything else.
        let sourceStyles: L2Styles
        let resultStyles: L2Styles
        let limits: ReadLimits
        let mentions: CopyMentions
        let macroSheets: [String]

        enum Unreadable: Error {
            /// One of the books cannot be opened.
            case package
            /// The styles cannot be read; the part that is to blame.
            case styles(PartName)
        }

        init(result: ReadOnlyFile, source: PreflightResult, readsLooks: Bool) throws(Unreadable) {
            guard let package = source.package as? ZipPackage, let context = source.context,
                let mainPart = source.format.mainPart
            else { throw .package }
            limits = context.limits
            macroSheets = ReservedNames.macroSheets(context)
            graph = context.graph
            workbook = mainPart
            do {
                let index = try ZipArchiveReader.read(result, limits: limits)
                let written = L2Package.written(index, from: package.index)
                self.source = L2Package(package.file, package.index, limits: limits, written: written, isCopy: false)
                self.result = L2Package(result, index, limits: limits, written: written, isCopy: true)
                mentions = CopyMentions(
                    source: self.source, copy: self.result, workbook: mainPart,
                    graph: context.graph, limits: limits)
            } catch {
                throw .package
            }
            var blamed = mainPart.relationshipsPart
            do {
                let part = readsLooks ? try L2Styles.part(graph: context.graph, mainPart: mainPart) : nil
                if let part { blamed = part }
                sourceStyles = try Self.styles(part, in: self.source, limits: limits)
                resultStyles = try Self.styles(part, in: self.result, limits: limits)
            } catch {
                throw .styles(blamed)
            }
        }

        private static func styles(
            _ part: PartName?, in package: L2Package, limits: ReadLimits
        ) throws(PartReadError) -> L2Styles {
            guard let part else { return try L2Styles.read(nil, limits: limits) }
            return try L2Styles.read(try package.stream(part), limits: limits)
        }

        /// Design 5.2, 4.4: `part` lost names nobody uses, with their samples, and nothing else.
        func checkStyles(
            _ part: PartName, outcome: StyleOutcome?
        ) async throws(L2Error) -> [L2Difference] {
            func found(_ check: L2Check) -> [L2Difference] { [L2Difference(part: part, check: check)] }
            guard let outcome, let styles = try? L2Styles.part(graph: graph, mainPart: workbook),
                styles.asciiLowercased == part.asciiLowercased
            else { return found(.unreadable) }
            let removal: L2StyleRemoval?
            do throws(SheetFormError) {
                let old = try L2StyleSheet.read(open(part, in: source), limits: limits)
                removal = old.removal(
                    in: try L2StyleSheet.read(open(part, in: result), limits: limits),
                    merging: outcome.mergedNames > 0)
            } catch {
                if case .cancelled = error { throw .cancelled }
                if Task.isCancelled { throw .cancelled }
                return found(.unreadable)
            }
            guard let removal else { return found(.styles) }
            guard removal.matches(outcome) else { return found(.counts) }
            let mentions = L2StyleMentions(source.package(of: part), contentTypes: graph.contentTypes, limits: limits)
            let answer = try await mentions.search(for: removal)
            // a formula of Excel 4 may tell the name of the style of a cell, and a merge changes it
            let isAsked = answer.asksStyleName && outcome.mergedNames > 0
            return (answer.isUsed || isAsked ? found(.styles) : [])
                + answer.unreadable.map { L2Difference(part: $0, check: .unreadable) }
        }

        func check(
            _ part: PartName, edit: SheetEdit, targets: LinkTargets?, strays: [CellArea]
        ) async -> Result<[L2Difference], L2Error> {
            var related: L2Related
            do throws(PartReadError) {
                related = try L2Areas.related(to: part, graph: graph, package: source, limits: limits)
            } catch {
                return .success([L2Difference(part: part, check: .unreadable)])
            }
            related.areas += strays
            do throws(L2Error) {
                return .success(
                    try await DeclaredChanges.check(
                        part, source: L2SheetSource(part, in: source), copy: L2SheetSource(part, in: result),
                        sourceStyles: sourceStyles, copyStyles: resultStyles, related: related, edit: edit,
                        targets: targets, limits: limits))
            } catch {
                return .failure(error)
            }
        }

        private func finding(
            _ part: PartName, _ body: () throws(SheetFormError) -> [L2Check]
        ) -> Result<[L2Difference], L2Error> {
            do throws(SheetFormError) {
                return .success(try body().map { L2Difference(part: part, check: $0) })
            } catch {
                if case .cancelled = error { return .failure(.cancelled) }
                return Task.isCancelled
                    ? .failure(.cancelled) : .success([L2Difference(part: part, check: .unreadable)])
            }
        }

        /// A part the plan gave new numbers: the source's bytes but for them.
        func compare(
            _ part: PartName, _ edit: FormulaPartEdit, _ targets: LinkTargets
        ) -> Result<[L2Difference], L2Error> {
            finding(part) { () throws(SheetFormError) in
                // names and links stand in the workbook only
                guard edit.names == nil, edit.links == nil else { return [.unreadable] }
                let before = try LinkedPart.digest(
                    source: L2SheetSource(part, in: source), without: edit.elements, limits: limits)
                let after = try LinkedPart.digest(open(part, in: result), targets: targets, limits: limits)
                return before == after ? [] : [.linkTargets]
            }
        }

        func look(
            through part: PartName, _ names: RemovedNames, _ kinds: RemovedNameKinds, _ targets: LinkTargets? = nil,
            positions: Set<Int> = []
        ) -> Result<L2Outcome, L2Error> {
            var calls: L2Calls = []
            return finding(part) { () throws(SheetFormError) in
                switch try mentions.read(part, names: names, targets: targets, positions: positions, limit: 1) {
                case .read(let found, let leadsElsewhere):
                    calls = found.calls
                    // an address nobody knows may be that of any name
                    let isCalled = !found.isEmpty || kinds.areReached(by: found.calls)
                    return (isCalled ? [.definedNames] : []) + (leadsElsewhere ? [.linkTargets] : [])
                // code nobody can read may call any name but a dead one; one the source gives and the copy does not
                // is a damaged copy
                case .unreadable(let sourceReads): return sourceReads || kinds.hasLive ? [.unreadable] : []
                }
            }.map { L2Outcome(differences: $0, calls: calls) }
        }

        func lookInCells(
            of part: PartName, _ names: RemovedNames, _ kinds: RemovedNameKinds
        ) -> Result<L2Outcome, L2Error> {
            finding(part) { () throws(SheetFormError) in
                let found = try mentions.readCells(part, names: names, limit: 1)
                return found.isEmpty && !kinds.areReached(by: found.calls) ? [] : [.definedNames]
            }.map { L2Outcome(differences: $0) }
        }

        func open(_ part: PartName, in package: L2Package) throws(SheetFormError) -> any ByteSource {
            try mentions.open(part, in: package)
        }
    }
}

/// What one part gave.
private struct L2Outcome: Sendable {
    var differences: [L2Difference] = []
    var calls: L2Calls = []
}

/// One of the two books. The limits of analysis hold for everything another program wrote: L2 also reads parts, macros
/// and queries that the plan does not touch. They are lifted for the parts we wrote: our codec may beat the limit of
/// the ratio, and such a part, like the source's version of it, is read several times.
struct L2Package: ReadOnlyPackage {
    let index: PackageIndex
    private let others: ZipPackage
    private let ours: ZipPackage
    private let written: Set<String>

    init(_ file: ReadOnlyFile, _ index: PackageIndex, limits: ReadLimits, written: Set<String>, isCopy: Bool) {
        self.index = index
        self.written = written
        others = ZipPackage(
            file: file, index: index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        var ownLimits = limits
        if isCopy {
            ownLimits.maxCompressionRatio = .max
            ownLimits.ratioCheckAfterBytes = .max
        }
        ours = ZipPackage(file: file, index: index, limits: ownLimits, budget: DecompressionBudget(limit: .max))
    }

    /// The parts of the copy that are not the source's compressed bytes. L1 has compared the bytes; here a part taken
    /// for a copied one only keeps its limits.
    static func written(_ copy: PackageIndex, from source: PackageIndex) -> Set<String> {
        var written: Set<String> = []
        for entry in copy.entries {
            guard let part = entry.part else { continue }
            if let old = source.entry(for: part), old.method == entry.method, old.crc32 == entry.crc32,
                old.compressedSize == entry.compressedSize, old.uncompressedSize == entry.uncompressedSize
            {
                continue
            }
            written.insert(part.asciiLowercased)
        }
        return written
    }

    func package(of part: PartName) -> ZipPackage {
        written.contains(part.asciiLowercased) ? ours : others
    }

    func stream(_ part: PartName) throws(PartReadError) -> PartStream { try package(of: part).stream(part) }

    func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream {
        try package(of: part).prefix(part, upTo: bytes)
    }
}
