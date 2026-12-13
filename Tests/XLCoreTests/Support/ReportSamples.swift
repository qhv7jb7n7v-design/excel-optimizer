import Crypto
import Foundation

@testable import XLCore

/// A report with every kind of value a module may put into one (design 1.5 §6, G2).
struct SampleReport: AnalyzerReport {
    static let schemaVersion = 1

    struct Row: Encodable, Sendable {
        let part: PartName
        let present, missing: Observed<Int64>
        let unreadable: Observed<SensitiveText>
        let share: Fixed1
    }

    let rows: [Row]
    let sheetName: SensitiveText
    let link: SensitiveText

    static let sheet = "Зарплата Иванова"
    static let address = "file:///Users/someone/Secret%20budget.xlsx"

    static let standard = SampleReport(
        rows: [
            Row(
                part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), present: .value(12), missing: .absent,
                unreadable: .unavailable(.binaryPart), share: Fixed1(rounding: 33.35))
        ],
        sheetName: SensitiveText(value: sheet, sensitivity: .userName),
        link: SensitiveText(value: address, sensitivity: .address))
}

func sampleFindings() -> [Finding] {
    [
        Finding(
            code: FindingCode(rawValue: "A-02.hiddenSheets"), severity: .warning,
            message: LocalizedText(
                key: "stub.hidden",
                arguments: [.sensitive(SampleReport.standard.sheetName), .sensitive(SampleReport.standard.link)])),
        Finding(
            code: FindingCode(rawValue: "A-02.hiddenSheets"), severity: .info,
            message: LocalizedText(key: "stub.hidden"),
            subjects: [.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))]),
    ]
}

/// 32 fixed bytes: only tests may build a redaction with a key that is not random or from a file.
func testRedaction(_ profile: ExportProfile) -> Redaction {
    Redaction(profile: profile, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
}

struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}
