import Foundation
import Testing
import XLReport

@testable import XLApp
@testable import XLCore

// From a workbook of Google Sheets to the saved copy with nothing in place of the core: the books of GSHEET-002, and
// beside each of them the workbook Excel has to get (`….after.xlsx`, made in Python).

extension RealRepairTests {
    @MainActor @Suite(.serialized) struct RealGoogleTests {
        private nonisolated static let books = [
            "pos_prefix_same", "pos_prefix_shared", "pos_lambda_scopes", "pos_unique_caveat", "pos_sort_forms",
            "pos_missing_argument", "pos_saved_value_instead", "pos_braces", "pos_frozen_values", "pos_frozen_errors",
            "pos_trace", "neg_shown_only", "neg_wrapper_asked",
        ]

        private func sheets(_ file: URL) async throws -> [String: String] {
            try await unpackedParts(file).filter { $0.key.hasPrefix("xl/worksheets/sheet") }.mapValues(canonicalXML)
        }

        private func words(_ key: UIKey) -> String { Localizer(language: .en).t(key) }

        @Test(arguments: books, [ViewMode.simple, .advanced])
        func fromTheBookToTheCopy(book: String, mode: ViewMode) async throws {
            let walk = try await RepairWalk("GSHEET-002/\(book).xlsx", mode: mode)
            let before = try sha(walk.file)
            if walk.repair == nil { try walk.adapt() }
            #expect(walk.model == nil && walk.repair?.mode == .adapt)
            try await walk.makeCorrected()
            guard case .repaired(let proposal, _)? = walk.repair?.state else {
                Issue.record("\(String(describing: walk.repair?.state))")
                return
            }
            #expect(!proposal.fixes.isEmpty && walk.copies.isEmpty)
            let copy = try await walk.save()
            #expect(copy.lastPathComponent == "\(book) (fixed).xlsx" && walk.copies == [copy.lastPathComponent])
            #expect(try sha(walk.file) == before && walk.correctedFiles.isEmpty)
            if mode == .advanced {
                let expected = try await sheets(AnalysisFixtures.url("GSHEET-002/\(book).after.xlsx"))
                #expect(try await sheets(copy) == expected)
            }

            // Excel has a workbook it understands: nothing to adapt any more
            let again = AnalysisSession(language: .en)
            again.open([copy])
            await again.task?.value
            await again.adaptation?.task?.value
            #expect(again.repair == nil && !again.canAdapt && again.optimization?.opening.isEmpty == true)
            again.close()
            let export = try #require(walk.session).exportOptimization(.json)
            #expect(throws: Never.self) { try JSONDecoder().decode(ContentRepairReport.self, from: export.data) }
            await walk.finish()
        }

        /// Causes of both modules: one list, one copy, the words of the repair and those of Google by their checkboxes.
        /// What Excel opens the workbook with is offered for the copy.
        @Test(arguments: [ViewMode.simple, .advanced]) func bothTroublesAreOneRoad(mode: ViewMode) async throws {
            let walk = try await RepairWalk("MIXED-001/pos_two_modules.xlsx", mode: mode)
            let before = try sha(walk.file)
            let repair = try #require(walk.repair)
            #expect(walk.model == nil && repair.mode == .repair && walk.session?.adaptation == nil)
            // formulas are shown as in the file, which is not how a Russian Excel shows them
            guard
                case .choice(let choice)? = ContentPresenter(language: .ru, mode: .repair).screen(
                    repair.input(fileName: "Book.xlsx", causes: []))
            else {
                Issue.record("no choice")
                return
            }
            #expect(choice.formulas?.items.first?.text == Localizer(language: .ru).t(.repairListAsInFile))
            #expect(repair.questions.map(\.kind) == [.record, .address, .googleDifference, .formulaRewritten])
            #expect(repair.questions.map(\.mode) == [.adapt, .repair, .adapt, .adapt])
            try await walk.makeCorrected()
            let copy = try await walk.save()
            #expect(copy.lastPathComponent == "pos_two_modules (fixed).xlsx" && walk.correctedFiles.isEmpty)
            #expect(try sha(walk.file) == before)

            let again = AnalysisSession(language: .en)
            again.open([copy])
            await again.task?.value
            await again.adaptation?.task?.value
            #expect(again.repair == nil && again.canAdapt && again.optimization?.opening.isEmpty == true)
            again.close()
            await walk.finish()
        }

        /// A repair asks for no consent that the workbook opens without: what Google froze is another list, of the copy.
        @Test func aRepairLeavesTheRestOfGoogleAlone() async throws {
            let twice =
                #"</sheetData><mergeCells count="2"><mergeCell ref="D1:E1"/><mergeCell ref="D1:E1"/></mergeCells>"#
            let walk = try await RepairWalk(
                "GSHEET-002/pos_frozen_errors.xlsx", edit: { $0.replacing("</sheetData>", with: twice) })
            let repair = try #require(walk.repair)
            #expect(repair.mode == .repair && repair.questions.map(\.kind) == [.record])
            guard
                case .choice(let choice)? = ContentPresenter(language: .en).screen(
                    repair.input(fileName: "Book.xlsx", causes: []))
            else {
                Issue.record("no choice")
                return
            }
            #expect(choice.footer.hasSuffix(words(.googleLater)) && choice.notes == nil && choice.about == nil)
            // a finding that the repair does not answer for has no button
            let result = try #require(walk.session?.result)
            let view = ProblemsView(
                topics: ReportPresenter(language: .en).screen(result).problems, notes: [],
                text: ReportText(language: .en), repair: RepairContext(model: repair, open: {}))
            let rows = view.topics.flatMap(\.rows)
            #expect(rows.contains { ProblemCatalog.isAdaptable($0.finding.code) })
            #expect(rows.allSatisfy { (view.road($0) != nil) == $0.isRepairable })

            try await walk.makeCorrected()
            let copy = try await walk.save()
            guard case .copy(.saved(let saved)) = try walk.root().shown.screen else {
                Issue.record("not saved")
                return
            }
            #expect(saved.lines.contains { $0.text == words(.googleLater) })
            let again = AnalysisSession(language: .en)
            again.open([copy])
            await again.task?.value
            await again.adaptation?.task?.value
            #expect(again.repair == nil && again.canAdapt)
            again.close()
            await walk.finish()
        }

        /// What an adapted formula shows otherwise is said at its checkbox, whatever its kind; and the values of real
        /// books look as in their cells.
        @Test func whatDiffersIsSaid() async throws {
            func choice(_ book: String, edit: ((String) -> String)? = nil) async throws -> RepairChoiceScreen {
                let walk = try await RepairWalk("GSHEET-002/\(book).xlsx", edit: edit)
                let repair = try #require(walk.session?.repair ?? walk.session?.adaptation)
                let screen = ContentPresenter(language: .ru, mode: .adapt).screen(
                    repair.input(fileName: "Book.xlsx", causes: []))
                await walk.finish()
                guard case .choice(let choice)? = screen else { throw ContentError.proposalFailed(nil) }
                return choice
            }
            func russian(_ key: UIKey) -> String { Localizer(language: .ru).t(key) }
            // `IFERROR(SORT(…,FALSE))` and `IFERROR({…})`: not of the kind of a missing argument
            let empty = try #require(try await choice("pos_without_argument").rows.first { $0.id == .formulaRewritten })
            let said = Set(empty.list.rows.flatMap(\.consequences))
            #expect(said == Set([.googleAtEmptyText, .googleAtBlankIsZero, .googleAtTextOrder].map(russian)))
            #expect(empty.text.hasSuffix(russian(.googleQPlaces)))
            let sorted = try await choice("pos_sort_forms").rows.flatMap(\.list.rows).flatMap(\.consequences)
            #expect(sorted.contains(russian(.googleAtFixedArea)))
            // one of the formulas is an array: nothing differs but that it does not grow
            let arrays = try await choice("pos_prefix_same") {
                $0.replacing(#"<c r="A1"><f>"#, with: #"<c r="A1"><f t="array" ref="A1">"#)
            }
            let same = try #require(arrays.rows.first { $0.id == .record })
            #expect(same.list.rows.contains { $0.consequences == [russian(.googleAtFixedArea)] })
            #expect(!same.list.isInSight && same.text == russian(.googleQRecordText))
            let frozen = try await choice("pos_frozen_values")
            let list = try #require(frozen.rows.first { $0.id == .formulaToValue }?.list)
            // a number and a text
            #expect(list.rows.map(\.after) == ["25,5", "1;2"] && list.hint == russian(.googleListNumbers))
        }

        /// Nobody waits in silence, and nobody is promised what we cannot do.
        @Test func theOfferSaysWhereItIs() async throws {
            let presenter = ContentPresenter(language: .en, mode: .adapt)
            let compact = SimpleFoundScreen(
                title: "", lines: [SimpleLine(text: "No reason to save a copy.")], isCompact: true)
            for (offer, isMain, lines, hasButton) in [
                (ContentModel.Offer.checking, false, [words(.googleChecking)], false),
                (.open, true, [words(.googleAdvOpens)], false), (.open, false, [words(.googleAdvOpens)], true),
                (.impossible, false, ["No reason to save a copy.", words(.googleAdvCannot)], false),
            ] {
                let found = presenter.offer(offer, on: compact, isMain: isMain)
                #expect(found.lines.map(\.text) == lines && (found.problemAction != nil) == hasButton)
            }
        }

        /// Whether Excel opens the workbook as it is decides which road it is on, and the words say which.
        @Test func theRoadIsThatOfTheWorkbook() async throws {
            for (book, isClosed) in [
                ("pos_missing_argument", true), ("pos_braces", true), ("pos_frozen_values", false),
                ("pos_prefix_same", false),
            ] {
                let walk = try await RepairWalk("GSHEET-002/\(book).xlsx")
                let session = try #require(walk.session)
                #expect((session.repair != nil) == isClosed && session.canAdapt == !isClosed, "\(book)")
                #expect((session.optimization == nil) == isClosed, "\(book)")
                if !isClosed { try walk.adapt() }
                guard case .repair(.choice(let choice)) = try walk.root().shown.screen else {
                    Issue.record("\(book): \(try walk.root().shown.screen)")
                    continue
                }
                #expect(choice.title == words(.googleTitle) && choice.isWarning == isClosed)
                let lead: UIKey =
                    isClosed ? .googleLeadClosed : book == "pos_frozen_values" ? .googleLeadFrozen : .googleLeadOpens
                #expect(choice.lead == words(lead), "\(book)")
                #expect(choice.causes.isEmpty == !isClosed && (choice.about != nil) == (book == "pos_frozen_values"))
                let chrome = try walk.root().shown.chrome
                #expect(chrome.primary?.title == words(.googleStart) && chrome.mode == .adapt)
                #expect(chrome.back?.action == (isClosed ? .anotherBook : .back))
                await walk.finish()
            }
        }

        /// The adaptation is a choice: the ordinary copy can be saved before it, and again after coming back.
        @Test(arguments: [ViewMode.simple, .advanced]) func theOrdinaryWayStays(mode: ViewMode) async throws {
            let walk = try await RepairWalk(
                "GSHEET-002/pos_frozen_values.xlsx", mode: mode, edit: RepairWalk.withLongComment)
            let ordinary = try #require(walk.model)
            await ordinary.settle()
            walk.refresh()
            if mode == .simple {
                let shown = try walk.root().shown
                guard case .found(let found) = shown.screen else {
                    Issue.record("\(shown.screen)")
                    return
                }
                // there is something to make smaller: two ways, and that of the copy is the main one
                #expect(found.opening == nil && found.problemAction?.action == .adapt)
                #expect(shown.chrome.primary?.action == .save)
                #expect(found.lines.last == SimpleLine(kind: .warning, text: words(.googleAdvOpens)))
            }
            #expect(walk.session?.copyTarget?.defaultName == "pos_frozen_values (optimized).xlsx")

            try walk.adapt()
            #expect(walk.model == nil && walk.session?.canAdapt == false)
            walk.tickAll()
            try walk.press(.back)
            #expect(walk.repair == nil && walk.model === ordinary && walk.desk.step(of: walk.model) == .found)
            // the ticks are there the next time
            try walk.adapt()
            #expect(walk.repair?.canRepair == true)
            try await walk.makeCorrected()
            #expect(walk.model != nil && walk.model !== ordinary)
            if mode == .advanced {
                // the plan of the adapted workbook is in the report, and there is a button for both steps
                #expect(walk.session?.canReturnToBook == true)
                walk.session?.returnToBook()
            } else {
                try walk.press(.back)
                #expect(walk.repair != nil && walk.model == nil && walk.session?.canReturnToBook == false)
                // the first press leaves the steps after the replacements, this one the replacements
                try walk.press(.back)
            }
            #expect(walk.repair == nil && walk.session?.canAdapt == true && walk.session?.canReturnToBook == false)
            #expect(walk.model === ordinary && walk.session?.copyTarget?.isRepaired == false)
            #expect(walk.correctedFiles.count == 1)
            await walk.finish()
            #expect(walk.correctedFiles.isEmpty)
        }

        /// An adaptation that waited for "Adapt for Excel", and one that is the first screen.
        @Test(arguments: ["pos_frozen_values", "pos_missing_argument"])
        func aClosedWindowLeavesNothing(book: String) async throws {
            let walk = try await RepairWalk("GSHEET-002/\(book).xlsx")
            if walk.repair == nil { try walk.adapt() }
            try await walk.makeCorrected()
            let (session, repair) = (try #require(walk.session), try #require(walk.repair))
            #expect(repair.mode == .adapt && walk.correctedFiles.count == 1)
            await hostedWindow(session).close()
            await repair.task?.value
            #expect(walk.correctedFiles.isEmpty)
            #expect(walk.repair == nil && walk.model == nil && session.adaptation == nil && !session.canAdapt)
            await walk.finish()
        }

        /// Nothing to replace, or nobody knows with what: the workbook that opens goes the way of 1.1.
        @Test func whatNeedsNothingIsNotOffered() async throws {
            for book in ["neg_not_needed", "neg_lambda_names", "neg_wrapper_named", "neg_wrapper_shape"] {
                let walk = try await RepairWalk("GSHEET-002/\(book).xlsx")
                #expect(walk.repair == nil && walk.session?.canAdapt == false && walk.model != nil, "\(book)")
                await walk.finish()
            }
            // what keeps Excel from opening this one is not of Google
            let walk = try await RepairWalk("GSHEET-002/neg_not_google.xlsx")
            #expect(walk.repair?.mode == .repair && walk.session?.adaptation == nil)
            await walk.finish()
        }

        @Test func aFormulaWithoutAValueLeavesNoCopy() async throws {
            for book in ["neg_sort_computed", "neg_braces"] {
                let walk = try await RepairWalk("GSHEET-002/\(book).xlsx")
                // the offer of the report has the words of the adaptation, not those of the repair
                let offer = RepairContext(model: try #require(walk.repair), open: {})
                #expect(RepairOffer.title(offer) == .repairAdvWhy, "\(book)")
                #expect(RepairOffer.Lead.first.key(offer.model.mode, isBlocked: true) == .googleAdvNoCopy, "\(book)")
                guard case .repair(.cannot(let cannot)) = try walk.root().shown.screen else {
                    Issue.record("\(book): \(try walk.root().shown.screen)")
                    continue
                }
                #expect(cannot.title == words(.googleCantTitle) && cannot.next == words(.googleCantNext))
                #expect(cannot.obstacles.count == 1)
                #expect(cannot.obstacles.first?.title.hasPrefix(words(.googleCantNoValueTitle) + ": ") == true)
                #expect(walk.model == nil && walk.copies.isEmpty)
                await walk.finish()
            }
        }

        /// The places to look at are on the choice, on the result and in the saved list, and none has a checkbox.
        @Test func thePlacesToLookAt() async throws {
            let walk = try await RepairWalk("GSHEET-002/neg_shown_only.xlsx")
            if walk.repair == nil { try walk.adapt() }
            guard case .repair(.choice(let choice)) = try walk.root().shown.screen,
                case .choosing(let proposal)? = walk.repair?.state
            else {
                Issue.record("\(try walk.root().shown.screen)")
                return
            }
            let notes = try #require(choice.notes)
            #expect(!proposal.notes.isEmpty && notes.title.hasSuffix(": \(proposal.notes.count)") && notes.save == nil)
            #expect(notes.groups.flatMap(\.places).count == proposal.notes.count)
            #expect(notes.groups.contains { $0.title == words(.googleNoteImageTitle) })
            #expect(Set(choice.rows.flatMap(\.list.rows).map(\.id)) == Set(proposal.fixes.map(\.id)))

            let input = try #require(walk.repair).input(fileName: "Book.xlsx", causes: [])
            let file = ContentPresenter(language: .en, mode: input.mode).listFile(input)
            #expect(file.records.count == proposal.fixes.count + proposal.notes.count)
            #expect(file.header.last == words(.googleListColumnKind))
            #expect(file.records.allSatisfy { $0.count == file.header.count && $0.last?.isEmpty == false })
            await walk.finish()
        }
    }
}
