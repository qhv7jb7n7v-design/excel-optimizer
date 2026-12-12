import Foundation
import Testing

@testable import XLCore

private func detect(_ path: String) throws -> (FormatInfo, FormatPolicy) {
    let url = Fixtures.url(path)
    let limits = ReadLimits()
    let budget = DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
    let detection = FormatDetector.detect(
        file: try ReadOnlyFile(url: url), fileExtension: url.pathExtension, limits: limits, budget: budget)
    let policy = FormatPolicyBuilder.policy(for: detection.format, index: detection.package?.index, crcFailures: [])
    return (detection.format, policy)
}

/// A row of `F-01/expected.json`: only the keys that are there are compared.
private struct Row: Decodable {
    let verdict: String
    let kind, mainPart: String?
    let strict, signed, zip64, extensionMismatch, backslashNames, encrypted, irmDataspaces: Bool?
    let macroEnabled: Bool??

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case verdict, kind, strict, signed, zip64, encrypted
        case mainPart = "main_part"
        case extensionMismatch = "extension_mismatch"
        case backslashNames = "backslash_names"
        case irmDataspaces = "irm_dataspaces"
        case macroEnabled = "macro_enabled"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        verdict = try values.decode(String.self, forKey: .verdict)
        kind = try values.decodeIfPresent(String.self, forKey: .kind)
        mainPart = try values.decodeIfPresent(String.self, forKey: .mainPart)
        strict = try values.decodeIfPresent(Bool.self, forKey: .strict)
        signed = try values.decodeIfPresent(Bool.self, forKey: .signed)
        zip64 = try values.decodeIfPresent(Bool.self, forKey: .zip64)
        extensionMismatch = try values.decodeIfPresent(Bool.self, forKey: .extensionMismatch)
        backslashNames = try values.decodeIfPresent(Bool.self, forKey: .backslashNames)
        encrypted = try values.decodeIfPresent(Bool.self, forKey: .encrypted)
        irmDataspaces = try values.decodeIfPresent(Bool.self, forKey: .irmDataspaces)
        // null is a value here (.xlsb), an absent key is not
        macroEnabled =
            values.contains(.macroEnabled) ? .some(try values.decodeIfPresent(Bool.self, forKey: .macroEnabled)) : nil
    }
}

private let rows: [String: Row] = {
    guard let data = try? Data(contentsOf: Fixtures.url("F-01/expected.json")) else { return [:] }
    return (try? JSONDecoder().decode([String: Row].self, from: data)) ?? [:]
}()

/// Verdicts that follow from the content alone; `extension_mismatch` is checked separately.
private let displayVerdicts: [String: DisplayVerdict] = [
    "supported": .supported, "package_only": .packageOnly, "analysis_only": .analysisOnly,
]
private let containerVerdicts: [String: ContainerVerdict] = [
    "encrypted": .encrypted, "legacy_xls": .legacyXls, "not_spreadsheet": .notSpreadsheet, "corrupted": .corrupted,
    "unsupported": .unsupported,
]

@Suite struct FormatGoldenTests {
    @Test func everyF01FixtureHasARow() throws {
        #expect(rows.count == 39)
        #expect(try Fixtures.files("F-01").map(\.lastPathComponent) == rows.keys.sorted())
    }

    /// The table of design 1.4 §5.3.
    @Test(arguments: rows.keys.sorted())
    func f01(name: String) throws {
        let (format, policy) = try detect("F-01/\(name)")
        let row = try #require(rows[name])
        let values = Dictionary(uniqueKeysWithValues: format.diagnostics.map { ($0.key, $0.value) })

        if row.verdict == "extension_mismatch" {
            #expect(policy.displayVerdict == .analysisOnly)
            #expect(policy.writeBlockers.contains(.extensionMismatch))
        } else if let expected = displayVerdicts[row.verdict] {
            #expect(format.verdict == .spreadsheet)
            #expect(policy.displayVerdict == expected)
        } else {
            let expected = try #require(containerVerdicts[row.verdict])
            #expect(format.verdict == expected)
            #expect(policy.displayVerdict.rawValue == expected.rawValue)
            #expect(!policy.canAnalyze)
        }

        switch row.kind {
        case nil: break
        case "xls_biff8": #expect(values["legacyFormat"] == "biff8")
        case "xls_biff5": #expect(values["legacyFormat"] == "biff5")
        case "encrypted_ooxml": #expect(format.verdict == .encrypted)
        case let kind?: #expect(format.kind?.rawValue == kind)
        }
        if let encrypted = row.encrypted { #expect(values["filePass"] == String(encrypted)) }
        if let irm = row.irmDataspaces { #expect(values["irmDataSpaces"] == String(irm)) }
        if let strict = row.strict { #expect((format.conformance == .strict) == strict) }
        if let signed = row.signed { #expect(format.isSigned == signed) }
        if let zip64 = row.zip64 { #expect(format.isZip64 == zip64) }
        if let main = row.mainPart { #expect(format.mainPart?.rawValue == main) }
        if let mismatch = row.extensionMismatch { #expect(format.extensionMatchesContent != mismatch) }
        if let macro = row.macroEnabled {
            let derived: Bool? =
                switch format.kind {
                case .xlsm, .xltm, .xlam: true
                case .xlsx, .xltx: false
                case .xlsb, nil: nil
                }
            #expect(derived == macro)
        }
        if let backslash = row.backslashNames { #expect(policy.writeBlockers.contains(.backslashNames) == backslash) }
    }

    /// Fixtures of the other tech cards: the verdicts of `f01_reference_detector.py` (run once, 13.12.2026)
    /// except where Swift is deliberately stricter.
    @Test func fixturesOfTheOtherTechCards() throws {
        let corrupted: Set = [
            "A-01/neg_corrupted_cfb.xls", "A-01/neg_overlapping_entries.xlsx", "A-02/neg_corrupted_cfb.xls",
            "A-03/neg_corrupted_cfb.xls",
        ]
        // the reference does not look at bytes outside the ZIP structures; the owner's decision on A-01 does
        let unaccounted: Set = ["A-01/pos_gap_between_entries.xlsx", "A-01/pos_trailing_bytes.xlsx"]
        var checked = 0
        for folder in ["A-01", "A-02", "A-03"] {
            for url in try Fixtures.files(folder) {
                let path = "\(folder)/\(url.lastPathComponent)"
                let (format, policy) = try detect(path)
                let expected: DisplayVerdict =
                    if corrupted.contains(path) {
                        .corrupted
                    } else if unaccounted.contains(path) {
                        .analysisOnly
                    } else if url.pathExtension == "xlsb" {
                        .packageOnly
                    } else {
                        .supported
                    }
                #expect(policy.displayVerdict == expected, "\(path)")
                #expect(policy.writeBlockers.contains(.unaccountedBytes) == unaccounted.contains(path), "\(path)")
                if expected != .corrupted { #expect(format.kind?.rawValue == url.pathExtension, "\(path)") }
                checked += 1
            }
        }
        #expect(checked == 62)
    }
}
