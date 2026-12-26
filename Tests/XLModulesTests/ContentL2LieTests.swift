import Foundation
import Synchronization
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct NoAudit: ResultAudit {
    func audit(_ result: PreflightResult) async -> [AuditFailure] { [] }
}

/// One line of the list says what is not so. The edits, and so the copy, are the right ones: only the person was told
/// something else.
private enum Lie: String, CaseIterable {
    case silentBefore, silentAfter, wrongBefore, wrongAfter, wrongPlace, wrongSheet, wrongCells, wrongCount, vaguePlace
    case onePlaceMore, onePlaceLess, noMentions, emptyMentions, lossDown, notRecalculated

    /// nil: the line has nothing of the kind to lie about.
    func told(_ fix: ContentFix) -> ContentFix? {
        let lie = SensitiveText(value: "LIE", sensitivity: .content)
        switch self {
        case .silentBefore: return fix.before == nil ? nil : make(fix, before: .some(nil))
        case .silentAfter: return fix.after == nil ? nil : make(fix, after: .some(nil))
        case .wrongBefore: return make(fix, before: lie)
        case .wrongAfter: return make(fix, after: lie)
        case .wrongPlace:
            return make(
                fix,
                place: .cells(
                    sheet: .tabIndex(99), name: SensitiveText(value: "Elsewhere", sensitivity: .userName),
                    range: CellArea(firstRow: 77, firstColumn: 7, lastRow: 77, lastColumn: 7), count: 1))
        case .wrongSheet:
            let name = SensitiveText(value: "Elsewhere", sensitivity: .userName)
            switch fix.place {
            case .cells(let sheet, _, let range, let count):
                return make(fix, place: .cells(sheet: sheet, name: name, range: range, count: count))
            case .sheet(let sheet, _): return make(fix, place: .sheet(sheet, name: name))
            case .name: return make(fix, place: .name(name))
            case .table: return make(fix, place: .table(name))
            case .pivotTable: return make(fix, place: .pivotTable(name))
            case .part: return make(fix, place: .part(PartName(zipEntryName: "xl/theme/theme9.xml")))
            case .workbook: return nil
            }
        case .wrongCells:
            guard case .cells(let sheet, let name, let range, let count) = fix.place else { return nil }
            let other = CellArea(
                firstRow: range.firstRow, firstColumn: range.firstColumn, lastRow: range.lastRow + 1,
                lastColumn: range.lastColumn)
            return make(fix, place: .cells(sheet: sheet, name: name, range: other, count: count))
        case .wrongCount:
            guard case .cells(let sheet, let name, let range, let count) = fix.place else { return nil }
            return make(fix, place: .cells(sheet: sheet, name: name, range: range, count: count + 1))
        case .vaguePlace: return make(fix, place: .workbook)
        case .onePlaceMore: return make(fix, alsoAt: fix.alsoAt + [.workbook])
        case .onePlaceLess: return fix.alsoAt.isEmpty ? nil : make(fix, alsoAt: Array(fix.alsoAt.dropLast()))
        case .noMentions: return fix.mentions.isEmpty ? nil : make(fix, mentions: [])
        case .emptyMentions:
            let mentions = fix.mentions.map { ContentMention(kind: $0.kind, part: $0.part, count: 0) }
            return mentions.isEmpty ? nil : make(fix, mentions: mentions)
        case .lossDown:
            return ContentLoss(rawValue: fix.loss.rawValue - 1).map { make(fix, loss: $0) }
        case .notRecalculated: return fix.recalculates ? make(fix, recalculates: false) : nil
        }
    }

    private func make(
        _ fix: ContentFix, place: ContentPlace? = nil, alsoAt: [ContentPlace]? = nil,
        before: SensitiveText?? = .none, after: SensitiveText?? = .none, loss: ContentLoss? = nil,
        recalculates: Bool? = nil, mentions: [ContentMention]? = nil
    ) -> ContentFix {
        ContentFix(
            id: fix.id, place: place ?? fix.place, alsoAt: alsoAt ?? fix.alsoAt, before: before ?? fix.before,
            after: after ?? fix.after, loss: loss ?? fix.loss, input: fix.input,
            recalculates: recalculates ?? fix.recalculates, mentions: mentions ?? fix.mentions, edits: fix.edits)
    }
}

@Suite struct ContentL2LieTests {
    /// Asks the check about the honest list and about every list with one lie in it.
    private final class Liar: ContentChecking {
        /// Lies that went through, by the kind of the fix.
        let believed = Mutex<Set<String>>([])
        let told = Mutex<Set<String>>([])
        let kinds = Mutex<[FixKind: Int]>([:])

        func check(
            result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
        ) async throws(L2Error) -> ContentL2Report {
            let honest = try await ContentComparison().check(result: result, source: source, mode: mode, fixes: fixes)
            for (index, fix) in fixes.enumerated() {
                // three of a kind are enough, a line of more than one sheet is rare
                let count = kinds.withLock { kinds in
                    kinds[fix.kind, default: 0] += 1
                    return kinds[fix.kind] ?? 0
                }
                guard count <= 3 || !fix.alsoAt.isEmpty else { continue }
                for lie in Lie.allCases {
                    guard let line = lie.told(fix) else { continue }
                    var list = fixes
                    list[index] = line
                    let report = try await ContentComparison().check(
                        result: result, source: source, mode: mode, fixes: list)
                    told.withLock { _ = $0.insert(lie.rawValue) }
                    if report.passed { believed.withLock { _ = $0.insert("\(fix.kind) \(lie)") } }
                }
            }
            return honest
        }
    }

    /// What the person was shown is what was done, for every kind of fix the module has.
    @Test func noLieGoesThrough() async throws {
        let liar = Liar()
        let books = try expectations("REPAIR-001").filter { name, row in
            row["copy"]?.bool == true && name.hasPrefix("pos_")
        }
        for name in books.keys.sorted() {
            let source = Fixtures.url("REPAIR-001/\(name)")
            let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-lie-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let opened = await preflight(source, limits: ReadLimits(), log: SilentLog())
            let package = try #require(opened.package)
            let context = try #require(opened.context)
            let proposal = try await RepairFixer().propose(package, context: context, answers: ContentAnswers())
            let request = ContentWriteRequest(
                plan: try ContentPlanner(opened).plan(proposal, mode: .repair), proposal: proposal, mode: .repair,
                accepted: Set(ConsentKind.allCases), granted: Set(WriteConfirmation.allCases), source: source,
                file: folder.appending(path: "copy").appendingPathExtension(source.pathExtension), audit: NoAudit())
            let file = try await Executor.applyContent(
                request, source: opened, check: liar, progress: NoExecutionProgress(), hooks: Executor.Hooks())
            #expect(file.l2.passed, "\(name)")
        }
        let believed = liar.believed.withLock { $0 }.sorted()
        #expect(believed.isEmpty, "\(believed.count): \(believed)")
        #expect(liar.told.withLock { $0.count } == Lie.allCases.count)
        #expect(liar.kinds.withLock { $0.count } >= 30)
    }
}
