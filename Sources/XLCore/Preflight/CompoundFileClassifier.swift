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
                if let version = try optionalPrefix(of: "EncryptionInfo", in: container, upTo: 4), version.count == 4 {
                    let major = Int(version[0]) | Int(version[1]) << 8
                    let minor = Int(version[2]) | Int(version[3]) << 8
                    diagnostics.append(DiagnosticEntry(key: "encryptionInfoVersion", value: "\(major).\(minor)"))
                }
                return FormatInfo(verdict: .encrypted, diagnostics: diagnostics.sorted { $0.key < $1.key })
            }
            guard names.contains("WORKBOOK") || names.contains("BOOK") else {
                return .rejected(.notSpreadsheet, hint: "otherCompoundFile")
            }
            // FILEPASS follows the first BOF closely. BIFF5 ("Book") uses the same record id (not checked).
            let book = names.contains("WORKBOOK") ? "Workbook" : "Book"
            let encrypted = BIFFRecords.hasFilePass(try container.streamPrefix(book, upTo: 64 << 10))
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

    /// A diagnostic only: damage in this stream does not change the verdict, a failing disk does.
    private static func optionalPrefix(
        of name: String, in container: CompoundFile, upTo: Int
    ) throws(CompoundFileError) -> [UInt8]? {
        do throws(CompoundFileError) {
            return try container.streamPrefix(name, upTo: upTo)
        } catch {
            if case .io = error { throw error }
            return nil
        }
    }
}
