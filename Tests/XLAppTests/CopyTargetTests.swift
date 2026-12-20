import Foundation
import Testing
import XLReport

@testable import XLApp

@Suite struct CopyTargetTests {
    /// A folder with a source file of the given name.
    private func workspace(_ name: String) throws -> (folder: URL, source: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "copytarget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: name)
        try Data("book".utf8).write(to: source)
        return (folder, source)
    }

    private func target(_ source: URL, _ language: ReportLanguage = .en) -> CopyTarget {
        CopyTarget(source: source, mark: SourceMark(source), language: language)
    }

    @Test func nameInBothLanguages() throws {
        let (folder, source) = try workspace("Бюджет.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(target(source, .ru).defaultName == "Бюджет (оптимизировано).xlsx")
        #expect(target(source, .en).defaultName == "Бюджет (optimized).xlsx")
        #expect(target(source).directory.path == folder.path)
    }

    @Test(arguments: ["Book.xlsm", "Template.xltx", "Macro.xltm", "Binary.xlsb"])
    func theExtensionOfTheSourceStays(name: String) throws {
        let (folder, source) = try workspace(name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stem = (name as NSString).deletingPathExtension
        let ending = (name as NSString).pathExtension

        #expect(target(source).defaultName == "\(stem) (optimized).\(ending)")
        #expect(target(source).fileExtension == ending)
    }

    @Test func anUpperCaseExtensionBecomesLowerCase() throws {
        let (folder, source) = try workspace("Book.XLSX")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(target(source).defaultName == "Book (optimized).xlsx")
    }

    @Test(arguments: ReportLanguage.allCases)
    func aLongNameFitsTheDisk(language: ReportLanguage) throws {
        let (folder, source) = try workspace("a.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = String(repeating: "Ж", count: 120) + ".xlsx"  // 240 bytes of UTF-8 with the extension
        let name = CopyTarget(
            source: folder.appending(path: long), mark: SourceMark(source), language: language
        ).defaultName

        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(").xlsx"))
        #expect(name.hasPrefix("ЖЖЖ"))
    }

    @Test func aHiddenNameIsNotHidden() throws {
        let (folder, source) = try workspace(".hidden.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(!target(source).defaultName.hasPrefix("."))
    }

    @Test func anEmptyStemStillGivesAName() throws {
        let (folder, source) = try workspace(".. .xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(target(source).defaultName == "(optimized).xlsx")
    }

    // MARK: The place chosen in the panel

    @Test func aNewNameIsAccepted() throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }

        try target(source).check(folder.appending(path: "Book (optimized).xlsx"))
        try target(source).check(folder.appending(path: "UPPER.XLSX"))
    }

    @Test func theSourceItselfIsRefused() throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(throws: CopyTargetError.isSource) { try target(source).check(source) }
        // the same file by another spelling of the path
        try FileManager.default.createDirectory(at: folder.appending(path: "x"), withIntermediateDirectories: false)
        let roundabout = folder.appending(path: "x/../Book.xlsx")
        #expect(throws: CopyTargetError.isSource) { try target(source).check(roundabout) }
    }

    @Test func aSymbolicLinkToTheSourceIsRefused() throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appending(path: "Link.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)

        #expect(throws: CopyTargetError.isSource) { try target(source).check(link) }
    }

    @Test func aHardLinkToTheSourceIsRefused() throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appending(path: "Hard.xlsx")
        try FileManager.default.linkItem(at: source, to: link)

        #expect(throws: CopyTargetError.isSource) { try target(source).check(link) }
    }

    @Test func anotherExtensionIsRefused() throws {
        let (folder, source) = try workspace("Macro.xlsm")
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(throws: CopyTargetError.wrongExtension(expected: "xlsm")) {
            try target(source).check(folder.appending(path: "Macro (optimized).xlsx"))
        }
        #expect(throws: CopyTargetError.wrongExtension(expected: "xlsm")) {
            try target(source).check(folder.appending(path: "no extension"))
        }
    }

    @Test func aLinkWithTheRightNameToAFileOfAnotherKindIsRefused() throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appending(path: "notes.txt")
        try Data().write(to: other)
        let link = folder.appending(path: "Copy.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)

        #expect(throws: CopyTargetError.wrongExtension(expected: "xlsx")) { try target(source).check(link) }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theRefusalsHaveWords(language: ReportLanguage) throws {
        let (folder, source) = try workspace("Book.xlsx")
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = target(source, language)

        let isSource = copy.text(.isSource)
        let wrong = copy.text(.wrongExtension(expected: "xlsx"))
        #expect(!isSource.hasPrefix("ui.") && !wrong.hasPrefix("ui."))
        #expect(wrong.contains(".xlsx"))
        #expect(isSource != wrong)
    }
}
