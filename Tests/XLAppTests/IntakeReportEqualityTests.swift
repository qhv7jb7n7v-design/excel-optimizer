import Testing
import XLCore
import XLReport

@testable import XLApp

@MainActor
struct IntakeReportEqualityTests {
    private func report(hash: String?, name: String = "book.xlsx", size: Int64? = 1) -> IntakeReport {
        var result = stubResult(name)
        result = AnalysisResult(
            snapshot: result.snapshot,
            file: FileFacts(name: SensitiveText(value: name, sensitivity: .userName), size: size, sha256: hash))
        return IntakeReport(result: result, language: .en)
    }

    @Test func sameFileWithHashIsEqual() {
        #expect(report(hash: "ab") == report(hash: "ab"))
    }

    @Test func differentHashIsNotEqual() {
        #expect(report(hash: "ab") != report(hash: "cd"))
    }

    @Test func theViewIsPartOfTheEquality() {
        let session = AnalysisSession(language: .en)
        var simple = report(hash: "ab")
        simple.simple = SimpleContext(session: session, desk: SimpleDesk())
        #expect(simple != report(hash: "ab"))
        #expect(simple == simple)
    }

    @Test func reportsWithoutHashAreNeverEqual() {
        // two different files with the same name, neither read to its end
        #expect(report(hash: nil, size: nil) != report(hash: nil, size: nil))
        #expect(report(hash: nil) != report(hash: "ab"))
    }
}
