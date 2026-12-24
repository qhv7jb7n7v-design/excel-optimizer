import Crypto
import Foundation
import Testing

@testable import XLCore

private struct Probe: Codable {
    let present, missing, unread: Observed<Int>
}

@Suite struct CoreSmokeTests {
    private func json(_ value: some Encodable, _ redaction: Redaction) throws -> String {
        let encoder = ReportExport.makeEncoder(redaction)
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func observedJSONShape() throws {
        let probe = Probe(present: .value(1), missing: .absent, unread: .unavailable(.limitExceeded))
        let text = try json(probe, Redaction(profile: .interface, key: nil))
        #expect(text == #"{"missing":null,"present":1,"unread":{"unavailable":"limitExceeded"}}"#)
        let decoded = try JSONDecoder().decode(Probe.self, from: Data(text.utf8))
        #expect(decoded.missing == .absent)
        #expect(decoded.unread == .unavailable(.limitExceeded))
    }

    @Test(arguments: [
        (ExportProfile.interface, Sensitivity.userName, false),
        (ExportProfile.userJSON, Sensitivity.userName, false),
        (ExportProfile.userJSON, Sensitivity.address, true),
        (ExportProfile.corpus, Sensitivity.userName, true),
    ])
    func redaction(profile: ExportProfile, sensitivity: Sensitivity, hidden: Bool) throws {
        let secret = SensitiveText(value: "Salaries", sensitivity: sensitivity)
        let message = LocalizedText(key: "k", arguments: [.sensitive(secret)])
        let text = try json(message, Redaction(profile: profile, key: SymmetricKey(size: .bits256)))
        #expect(text.contains("Salaries") != hidden)
    }

    @Test func sensitiveTextNeedsAPolicy() {
        let secret = SensitiveText(value: "Salaries", sensitivity: .userName)
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(secret) }
        #expect(throws: EncodingError.self) {
            try json(secret, Redaction(profile: .corpus, key: nil))
        }
    }

    @Test func fixedDecimal() throws {
        let text = try json(
            [Fixed1(rounding: 92.25), Fixed1(rounding: -0.15)], Redaction(profile: .interface, key: nil))
        #expect(text == "[92.2,-0.2]")
    }

    @Test(arguments: [
        (ContainerVerdict.spreadsheet, WriteScope.full, [WriteBlocker](), DisplayVerdict.supported),
        (.spreadsheet, .packageOnly, [], .packageOnly),
        (.spreadsheet, .packageOnly, [.extensionMismatch], .analysisOnly),
        (.encrypted, .none, [], .encrypted),
    ])
    func displayVerdict(
        verdict: ContainerVerdict, scope: WriteScope, blockers: [WriteBlocker], expected: DisplayVerdict
    ) {
        let policy = FormatPolicy(verdict: verdict, canAnalyze: true, writeScope: scope, writeBlockers: blockers)
        #expect(policy.displayVerdict == expected)
    }

    @Test func preflightRejectsAMissingFile() async {
        struct SilentLog: CoreLog {
            func debug(_ message: @autoclosure () -> String) {}
            func warning(_ message: @autoclosure () -> String) {}
        }
        let result = await preflight(URL(filePath: "/nonexistent.xlsx"), limits: ReadLimits(), log: SilentLog())
        #expect(result.context == nil)
        #expect(!result.policy.canAnalyze)
        #expect(result.format.diagnostics.map(\.value) == ["io.notFound"])
        #expect(result.findings.map(\.code.rawValue) == ["F-01.formatRejected"])
    }
}
