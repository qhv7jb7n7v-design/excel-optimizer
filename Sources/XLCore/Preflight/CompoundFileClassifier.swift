/// Step 4 of F-01: what an OLE compound file holds.
enum CompoundFileClassifier {
    static func classify(_ file: ReadOnlyFile, limits: ReadLimits) -> FormatInfo {
        do throws(CompoundFileError) {
            let container = try CompoundFile.open(file, maxStreamBytes: limits.maxMetadataPartBytes)
            let names = container.streamNames
            if names.isSuperset(of: ["ENCRYPTIONINFO", "ENCRYPTEDPACKAGE"]) {
                var diagnostics = [
                    DiagnosticEntry(key: "irmDataSpaces", value: String(names.contains("\u{6}DATASPACES")))
                ]
                // [MS-OFFCRYPTO]: major and minor version, 4.4 = Agile, x.2 = Standard
                let version = try container.streamPrefix("EncryptionInfo", upTo: 4)
                if version.count == 4 {
                    let major = Int(version[0]) | Int(version[1]) << 8
                    let minor = Int(version[2]) | Int(version[3]) << 8
                    diagnostics.append(DiagnosticEntry(key: "encryptionInfoVersion", value: "\(major).\(minor)"))
                }
                return FormatInfo(verdict: .encrypted, diagnostics: diagnostics.sorted { $0.key < $1.key })
            }
            guard names.contains("WORKBOOK") || names.contains("BOOK") else {
                return .rejected(.notSpreadsheet, hint: "otherCompoundFile")
            }
            var encrypted = false
            if names.contains("WORKBOOK") {
                let stream = try container.streamPrefix("Workbook", upTo: Int(clamping: limits.maxMetadataPartBytes))
                encrypted = BIFFRecords.hasFilePass(stream)
            }
            return FormatInfo(
                verdict: .legacyXls,
                diagnostics: [
                    DiagnosticEntry(key: "filePass", value: String(encrypted)),
                    DiagnosticEntry(key: "legacyFormat", value: names.contains("WORKBOOK") ? "biff8" : "biff5"),
                ])
        } catch {
            switch error {
            case .corrupted(let defect): return .rejected(.corrupted, reason: "cfb.\(defect.rawValue)")
            case .io: return .rejected(.unsupported, reason: "io.io")
            }
        }
    }
}
