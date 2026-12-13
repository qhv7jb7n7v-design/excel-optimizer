import Foundation
import Testing

@testable import XLCore

private func detect(_ path: String) throws -> (FormatInfo, FormatPolicy) {
    let url = Fixtures.url(path)
    let limits = ReadLimits()
    let budget = DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
    let detection = FormatDetector.detect(
        file: try ReadOnlyFile(url: url), fileExtension: url.pathExtension, limits: limits, budget: budget)
    let policy = FormatPolicyBuilder.policy(
        for: detection.format, index: detection.package?.index, crcFailures: [], foreignEncoding: [])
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

/// Why each refused fixture is refused. The reference gives no reason codes, so they are fixed here: a
/// fixture must not pass for another defect. nil = the verdict needs none.
private let refusals: [String: String?] = [
    "neg_bzip2_method.xlsx": "zip.compressionMethod",
    "neg_cfb_fat_beyond_eof.xls": "cfb.sectorBeyondFile",
    "neg_cfb_truncated_directory.xls": "cfb.directoryTruncated",
    "neg_cfb_uppercase_book.xls": nil,
    "neg_cfb_uppercase_workbook.xls": nil,
    "neg_csv_as_xlsx.xlsx": "signature.unknown",
    "neg_docx_main.xlsx": "opc.mainContentType",
    "neg_duplicate_names_case.xlsx": "zip.duplicatePartName",
    "neg_empty.xlsx": "file.empty",
    "neg_html_as_xls.xls": "signature.unknown",
    "neg_interleaved_pieces.xlsx": "zip.interleavedPieces",
    "neg_lo_encrypted.xlsx": nil,
    "neg_lo_xls_biff8.xls": nil,
    "neg_lo_xls_encrypted.xls": nil,
    "neg_main_part_missing.xlsx": "opc.mainPartMissing",
    "neg_no_content_types.xlsx": "opc.contentTypesMissing",
    "neg_no_root_rels.xlsx": "opc.rootRelationshipsMissing",
    "neg_overlapping_entries.xlsx": "zip.localNameMismatch",
    "neg_plain_zip.xlsx": "opc.contentTypesMissing",
    "neg_random.xlsx": "signature.unknown",
    "neg_spreadsheetml2003.xml": "signature.unknown",
    "neg_truncated_zip.xlsx": "zip.endRecordNotFound",
    "neg_zip_entry_encrypted.xlsx": "zip.encryptedEntry",
]

/// The blockers of the analyzed fixtures; every one not listed has none.
private let blockers: [String: [WriteBlocker]] = [
    "pos_xlam_addin.xlam": [.addIn],
    "pos_xlsm_as_xlsx_ext.xlsx": [.extensionMismatch],
    "pos_xlsx_backslash_names.xlsx": [.backslashNames],
]

/// A row of `other_cards_f01_reference.json`, the output of `f01_reference_detector.py`.
private struct ReferenceRow: Decodable {
    let verdict: String
    let kind: String?
}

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

        #expect(values["reason"] == refusals[name, default: nil])
        #expect(policy.canAnalyze == (refusals[name] == nil))
        if policy.canAnalyze { #expect(policy.writeBlockers == blockers[name, default: []]) }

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

    /// Fixtures of the other tech cards against the saved answers of the reference, except where Swift is
    /// deliberately stricter.
    @Test func fixturesOfTheOtherTechCards() throws {
        let data = try Data(contentsOf: Fixtures.url("other_cards_f01_reference.json"))
        let reference = try JSONDecoder().decode([String: ReferenceRow].self, from: data)
        // the reference does not look at bytes outside the ZIP structures; the owner's decision on A-01 does
        let unaccounted: Set = ["A-01/pos_gap_between_entries.xlsx", "A-01/pos_trailing_bytes.xlsx"]
        let paths = try ["A-01", "A-02", "A-03"].flatMap { folder in
            try Fixtures.files(folder).map { "\(folder)/\($0.lastPathComponent)" }
        }
        #expect(paths.sorted() == reference.keys.sorted())
        for path in paths {
            let (format, policy) = try detect(path)
            let row = try #require(reference[path])
            if unaccounted.contains(path) {
                #expect(row.verdict == "supported", "\(path)")
                #expect(policy.displayVerdict == .analysisOnly, "\(path)")
                #expect(policy.writeBlockers == [.unaccountedBytes], "\(path)")
            } else {
                let expected = try #require(displayVerdicts[row.verdict] ?? containerVerdicts[row.verdict]?.display)
                #expect(policy.displayVerdict == expected, "\(path)")
                #expect(policy.writeBlockers == [], "\(path)")
            }
            #expect(format.kind?.rawValue == row.kind, "\(path)")
        }
    }
}

extension ContainerVerdict {
    fileprivate var display: DisplayVerdict? { DisplayVerdict(rawValue: rawValue) }
}
