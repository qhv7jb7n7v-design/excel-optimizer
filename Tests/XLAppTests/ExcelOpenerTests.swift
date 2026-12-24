import Foundation
import Testing
import XLReport

@testable import XLApp

private let excel = URL(filePath: "/Applications/Microsoft Excel.app")

@MainActor private final class Launches {
    var opened: [URL] = []
}

@MainActor private func opener(
    installed: Bool = true, exists: Bool = true, says: String? = nil, _ launches: Launches
) -> ExcelOpener {
    ExcelOpener(
        application: { installed ? excel : nil }, exists: { _ in exists },
        launch: { copy, application in
            #expect(application == excel)
            launches.opened.append(copy)
            return says
        })
}

@MainActor @Suite struct ExcelOpenerTests {
    private let copy = URL(filePath: "/tmp/Book (optimized).xlsx")

    @Test func theCopyIsHandedToExcel() async {
        let launches = Launches()
        #expect(await opener(launches).open(copy) == nil)
        #expect(launches.opened == [copy])
    }

    @Test func aMissingFileOrExcelIsNotLaunched() async {
        let launches = Launches()
        #expect(await opener(exists: false, launches).open(copy) == .fileMissing)
        #expect(await opener(installed: false, launches).open(copy) == .excelMissing)
        #expect(launches.opened.isEmpty)
    }

    @Test func whatTheSystemSaysIsKept() async {
        #expect(await opener(says: "No.", Launches()).open(copy) == .system("No."))
    }

    /// The real check: a file that is there and one that was deleted.
    @Test func theFileIsLookedForOnDisk() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "excel-\(UUID().uuidString) копия.xlsx")
        try Data("x".utf8).write(to: file)
        let real = ExcelOpener.system
        #expect(real.exists(file))
        try FileManager.default.removeItem(at: file)
        #expect(!real.exists(file))
    }

    @Test(arguments: ReportLanguage.allCases)
    func everyFailureIsSaid(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let start = language == .ru ? "Excel не смог открыть копию: " : "Excel could not open the copy: "
        let messages = [ExcelOpener.Failure.fileMissing, .excelMissing, .system("a\nb")].map {
            ExcelOpener.message($0, localizer: localizer)
        }
        #expect(Set(messages).count == 3)
        #expect(messages.allSatisfy { $0.hasPrefix(start) && !$0.contains("ui.") && !$0.contains("\n") })
    }

    @Test(arguments: [("a.xltx", true), ("a.XLTM", true), ("a.xlsx", false), ("a.xlsm", false), ("a.xlsb", false)])
    func onlyATemplateIsATemplate(name: String, template: Bool) {
        #expect(ExcelOpener.isTemplate(URL(filePath: "/tmp/\(name)")) == template)
    }

    @Test func noButtonWithoutExcel() {
        let text = ReportText(language: .ru)
        func button(_ installed: Bool, _ name: String) -> OpenInExcel? {
            OptimizeSection.openInExcel(
                URL(filePath: "/tmp/\(name)"), excel: opener(installed: installed, Launches()), text: text)
        }
        #expect(button(false, "a.xlsx") == nil)
        #expect(button(true, "a.xlsx")?.label == "Открыть в Excel")
        #expect(button(true, "a.xlsx")?.hint == nil)
        #expect(button(true, "a.xltx")?.hint == "Шаблон Excel открывает как новую книгу.")
    }
}
