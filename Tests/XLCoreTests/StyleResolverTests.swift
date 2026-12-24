import Foundation
import Testing

@testable import XLCore

private let styles = PartName(rawValue: "/xl/styles.xml")
private let unusedID = OpportunityID(rawValue: "STYLE-003")

private func name(_ sample: UInt32, unused: Bool = false, twin: StyleTwin? = nil) -> StyleName {
    StyleName(sample: sample, isUnused: unused, twin: twin)
}

/// The formats of cells are given by sample: how many of them write its number.
private func basis(_ uses: [UInt32], formats: Int = 100, _ names: [StyleName]) -> StyleBasis {
    StyleBasis(part: styles, samples: uses.count, formats: formats, formatsBySample: uses, names: names)
}

private func resolve(_ basis: StyleBasis, unused: OpportunityID? = unusedID) throws -> StyleResolver.Resolution {
    try #require(StyleResolver(StyleSelection(basis: basis, unusedNames: unused, equalNames: nil))).resolve()
}

private func edit(_ basis: StyleBasis) throws -> StyleSheetEdit {
    let changes = try resolve(basis).changes
    #expect(changes.map(\.part) == [styles])
    #expect(changes.map(\.opportunity) == [unusedID])
    guard case .editStyles(let edit)? = changes.first?.action else {
        throw Unexpected()
    }
    return edit
}

private struct Unexpected: Error {}

@Suite struct StyleResolverTests {
    /// The formats of sample 1 go to `Normal`, on sample 0 or elsewhere. Without formats nothing goes there.
    @Test(arguments: [(3, 0, true), (0, 0, false), (3, 2, true), (3, 3, false)] as [(UInt32, UInt32, Bool)])
    func cellsThatGoToNormalAreSaid(uses: UInt32, target: UInt32, expected: Bool) throws {
        func twin(_ rank: UInt32, _ canGo: Bool) -> StyleTwin { StyleTwin(look: 1, rank: rank, canGo: canGo) }
        let basis = StyleBasis(
            part: styles, samples: 4, formats: 9, formatsBySample: [1, uses, 1, 1],
            names: (0..<4).map { sample in
                StyleName(
                    sample: sample, isUnused: false,
                    twin: sample == 1 ? twin(1, true) : (sample == target ? twin(0, false) : nil),
                    isNormal: sample == 0 || sample == 2)
            })
        let selection = StyleSelection(
            basis: basis, unusedNames: nil, equalNames: OpportunityID(rawValue: "STYLE-002"))
        let outcome = try #require(StyleResolver(selection)).resolve().outcome
        #expect(
            outcome
                == StyleOutcome(unusedNames: 0, mergedNames: 1, removedSamples: 1, mergesIntoNormal: expected))
    }

    @Test func anUnusedNameGoesWithItsSample() throws {
        let basis = basis([4, 2, 0], [name(0), name(1), name(2, unused: true)])
        #expect(
            try edit(basis)
                == StyleSheetEdit(
                    names: IndexedCut(total: 3, indices: [2]), samples: IndexedCut(total: 3, indices: [2])))
        #expect(try resolve(basis).outcome == StyleOutcome(unusedNames: 1, mergedNames: 0, removedSamples: 1))
    }

    /// Samples 1 and 3 go; 2, 4 and 5 move. The count is of the source: the numbers of the formats, the names left.
    @Test func theRestIsRenumbered() throws {
        let basis = basis(
            [9, 0, 3, 0, 0, 1],
            [name(5), name(1, unused: true), name(0), name(3, unused: true), name(2), name(4)])
        #expect(
            try edit(basis)
                == StyleSheetEdit(
                    names: IndexedCut(total: 6, indices: [1, 3]), samples: IndexedCut(total: 6, indices: [1, 3]),
                    sampleMoves: NumberMoves(
                        moves: [NumberMove(old: 2, new: 1), NumberMove(old: 4, new: 2), NumberMove(old: 5, new: 3)],
                        expected: 3 + 1 + 3)))
    }

    @Test func aSampleGoesWithTheLastOfItsNames() throws {
        let both = basis([1, 0], [name(0), name(1, unused: true), name(1, unused: true)])
        #expect(
            try edit(both)
                == StyleSheetEdit(
                    names: IndexedCut(total: 3, indices: [1, 2]), samples: IndexedCut(total: 2, indices: [1])))
        #expect(try resolve(both).outcome == StyleOutcome(unusedNames: 2, mergedNames: 0, removedSamples: 1))

        // the other name is held by a table
        let one = basis([1, 0], [name(0), name(1, unused: true), name(1)])
        #expect(try edit(one) == StyleSheetEdit(names: IndexedCut(total: 3, indices: [1])))
        #expect(try resolve(one).outcome == StyleOutcome(unusedNames: 1, mergedNames: 0, removedSamples: 0))
    }

    /// A name that goes from a sample that stays and moves: its number is in the source, so it is counted.
    @Test func theNumbersOfCutNamesAreCounted() throws {
        let basis = basis([1, 0, 0], [name(0), name(1, unused: true), name(2, unused: true), name(2)])
        #expect(
            try edit(basis)
                == StyleSheetEdit(
                    names: IndexedCut(total: 4, indices: [1, 2]), samples: IndexedCut(total: 3, indices: [1]),
                    sampleMoves: NumberMoves(moves: [NumberMove(old: 2, new: 1)], expected: 2)))
    }

    /// It had no name before the plan: not ours to judge, but it moves with the rest.
    @Test func aSampleWithoutANameStays() throws {
        let basis = basis([1, 0, 0, 0], [name(0), name(1, unused: true)])
        #expect(
            try edit(basis)
                == StyleSheetEdit(
                    names: IndexedCut(total: 2, indices: [1]), samples: IndexedCut(total: 4, indices: [1]),
                    sampleMoves: NumberMoves(
                        moves: [NumberMove(old: 2, new: 1), NumberMove(old: 3, new: 2)], expected: 0)))
    }

    @Test func nothingToDoIsNoChange() throws {
        let nothing = StyleResolver.Resolution(
            changes: [], outcome: StyleOutcome(unusedNames: 0, mergedNames: 0, removedSamples: 0))
        #expect(try resolve(basis([1, 0], [name(0), name(1)])) == nothing)
        #expect(try resolve(basis([1, 0], [name(0), name(1, unused: true)]), unused: nil) == nothing)
    }

    /// What the module says about the merge does not change this operation.
    @Test func twinsAreLeftAlone() throws {
        let twin = StyleTwin(look: 0, rank: 0, canGo: true)
        let other = StyleTwin(look: 0, rank: 1, canGo: true)
        let basis = basis([1, 2, 0], [name(0), name(1, twin: twin), name(2, unused: true, twin: other)])
        #expect(
            try edit(basis)
                == StyleSheetEdit(
                    names: IndexedCut(total: 3, indices: [2]), samples: IndexedCut(total: 3, indices: [2])))
    }

    @Test(arguments: [
        // a sample past the end of the list
        basis([1, 0], [name(0), name(2, unused: true)]),
        basis([1, 0], [name(0), name(.max)]),
        // the counts are of another list
        StyleBasis(part: styles, samples: 3, formats: 9, formatsBySample: [1, 0], names: [name(0)]),
        StyleBasis(part: styles, samples: -1, formats: 9, formatsBySample: [], names: []),
        // more numbers than formats
        basis([1, 2], formats: 2, [name(0), name(1)]),
        basis([.max, .max], formats: 5, [name(0), name(1)]),
        StyleBasis(part: styles, samples: 1, formats: -1, formatsBySample: [0], names: [name(0)]),
        // "Normal" and a style some format is on are in use
        basis([0, 0], [name(0, unused: true), name(1)]),
        basis([1, 1], [name(0), name(1, unused: true)]),
        basis([1, 0], [name(0, twin: StyleTwin(look: 0, rank: 1, canGo: true)), name(1)]),
        // no name would be left
        basis([1, 0], [name(1, unused: true)]),
        basis([1], []),
        StyleBasis(
            part: .contentTypes, samples: 2, formats: 1, formatsBySample: [0, 0],
            names: [name(0), name(1, unused: true)]),
    ])
    func aBasisThatContradictsItselfIsRefused(basis: StyleBasis) {
        #expect(StyleResolver(StyleSelection(basis: basis, unusedNames: unusedID, equalNames: nil)) == nil)
    }

    /// A book as large as the limit of the module: linear, and no more than an instant.
    @Test func aMillionStyles() throws {
        let count = 1_000_000
        let names = (0..<count).map { name(UInt32($0), unused: $0 % 2 == 1) }
        let basis = basis([UInt32](repeating: 0, count: count), names)
        let edit = try edit(basis)
        #expect(edit.names?.indices.count == count / 2)
        #expect(edit.sampleMoves?.moves.last == NumberMove(old: UInt32(count - 2), new: UInt32(count / 2 - 1)))
        #expect(edit.sampleMoves?.expected == count / 2 - 1)
    }
}

// MARK: - The plan is written, and nothing else than the plan

private let main = "http://schemas.openxmlformats.org/"
private let sheetML = "\(main)spreadsheetml/2006/main"

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func workbookParts() -> [PackagePart] {
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    let relations = "\(main)officeDocument/2006/relationships"
    func relationships(_ list: [(String, String)]) -> String {
        "<Relationships xmlns=\"\(main)package/2006/relationships\">"
            + list.enumerated().map {
                "<Relationship Id=\"r\($0 + 1)\" Type=\"\(relations)/\($1.0)\" Target=\"\($1.1)\"/>"
            }.joined() + "</Relationships>"
    }
    return [
        PackagePart(
            "[Content_Types].xml",
            "<Types xmlns=\"\(main)package/2006/content-types\"><Default Extension=\"rels\" "
                + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(type)sheet.main+xml\"/>"
                + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"\(type)worksheet+xml\"/>"
                + "<Override PartName=\"/xl/styles.xml\" ContentType=\"\(type)styles+xml\"/></Types>"),
        PackagePart("_rels/.rels", relationships([("officeDocument", "xl/workbook.xml")])),
        PackagePart(
            "xl/workbook.xml",
            "<workbook xmlns=\"\(sheetML)\" xmlns:r=\"\(relations)\">"
                + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>"),
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            relationships([("worksheet", "worksheets/sheet1.xml"), ("styles", "styles.xml")])
        ),
        PackagePart("xl/worksheets/sheet1.xml", "<worksheet xmlns=\"\(sheetML)\"><sheetData/></worksheet>"),
        PackagePart(
            "xl/styles.xml",
            "<styleSheet xmlns=\"\(sheetML)\"><cellStyleXfs count=\"2\"><xf/><xf/></cellStyleXfs>"
                + "<cellXfs count=\"1\"><xf xfId=\"0\"/></cellXfs><cellStyles count=\"2\">"
                + "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/><cellStyle name=\"Old\" xfId=\"1\"/>"
                + "</cellStyles></styleSheet>"),
    ]
}

@Suite struct StylePlanRefusalTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-styles-\(UUID().uuidString)")

    private func planner() throws -> Planner {
        let change = StyleChange(
            basis: basis([1, 0], formats: 1, [name(0), name(1, unused: true)]), part: .unusedNames)
        return try Planner(
            policy: FormatPolicy(verdict: .spreadsheet, canAnalyze: true, writeScope: .full),
            opportunities: [
                OptimizationOpportunity(id: unusedID, risk: .low, changeSet: ChangeSet([], styles: change))
            ])
    }

    private func withBook(_ body: (URL, PreflightResult) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source.xlsx")
        try Data(zip(workbookParts())).write(to: source)
        try await body(source, await preflight(source, limits: ReadLimits(), log: SilentLog()))
    }

    private func write(
        _ source: URL, _ book: PreflightResult, _ hooks: Executor.Hooks = Executor.Hooks()
    ) async throws -> ExecutionReport {
        let request = ExecutionRequest(
            plan: try planner().plan(selection: [unusedID]), granted: [],
            destination: .sibling(folder.appending(path: "copy.xlsx"), overwrite: false), source: source)
        return try await Executor.execute(
            request, source: book, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
    }

    @Test func anHonestCopyIsSaved() async throws {
        try await withBook { source, book in
            let report = try await write(source, book)
            #expect(report.l1.passed && report.l2?.passed == true)
            #expect(report.savings.map(\.id) == [unusedID])
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(files.sorted() == ["copy.xlsx", "source.xlsx"])
        }
    }

    /// The finished file gives way to one where the cells have another style. L1 stops it; without L1, so does L2.
    @Test(arguments: [true, false])
    func aDamagedCopyIsNotSaved(withL1: Bool) async throws {
        try await withBook { source, book in
            var parts = workbookParts()
            let styles = try #require(parts.firstIndex { $0.name == "xl/styles.xml" })
            let text = String(decoding: parts[styles].data, as: UTF8.self)
            let damaged = text.replacing("<xf xfId=\"0\"/>", with: "<xf xfId=\"1\"/>")
            #expect(damaged != text)
            parts[styles].data = Array(damaged.utf8)
            let bytes = Data(zip(parts))
            var hooks = Executor.Hooks()
            hooks.written = { url in #expect(throws: Never.self) { try bytes.write(to: url) } }
            if !withL1 { hooks.l1 = { L1Report(failures: [], partsChecked: $0.partsChecked, duration: $0.duration) } }
            let error = await #expect(throws: ExecutionError.self) { try await write(source, book, hooks) }
            switch error {
            case .validationFailed?: #expect(withL1)
            case .semanticsChanged(let l2)?:
                #expect(!withL1)
                #expect(l2.differences == [L2Difference(part: PartName(rawValue: "/xl/styles.xml"), check: .styles)])
            default: Issue.record("\(String(describing: error))")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["source.xlsx"])
        }
    }

    /// A copy equal to the source is not what the plan makes, and L2 has compared nothing.
    @Test func neitherCheckPassesThePlan() async throws {
        try await withBook { source, book in
            let plan = try planner().plan(selection: [unusedID])
            let copy = try ReadOnlyFile(url: source)
            let l1 = try L1Validator.validate(result: copy, source: book, sourceSHA256: "", plan: plan)
            #expect(!l1.passed)
            #expect(l1.failures.contains { $0.check == .editedParts && $0.subjects == [.part(styles)] })
        }
    }

    /// For the card only: five at most, and nothing that could be written into a report.
    @Test func examplesReachTheProposalAndNoReport() async throws {
        try await withBook { source, book in
            let session = OptimizationSession(preflight: book, optimizers: [Examples()], sourceURL: source)
            let proposal = await session.proposals()
            #expect(proposal.examples[unusedID] == (1...5).map { OperationExample(name: "Style \($0)") })
            let example: Any = OperationExample(name: "Style")
            #expect(!(example is any Encodable))
        }
    }
}

private struct Examples: Optimizer {
    let id = ModuleID(rawValue: "STYLE-003")

    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        OptimizerOutput(examples: [unusedID: (1...9).map { OperationExample(name: "Style \($0)") }])
    }
}
