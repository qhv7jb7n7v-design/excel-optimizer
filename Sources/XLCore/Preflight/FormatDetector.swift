/// The single answer of F-01 about one file.
struct Detection {
    let format: FormatInfo
    /// Set when the verdict is `spreadsheet`.
    let package: ZipPackage?
    let contentTypes: ContentTypes?

    fileprivate init(_ format: FormatInfo, package: ZipPackage? = nil, contentTypes: ContentTypes? = nil) {
        self.format = format
        self.package = package
        self.contentTypes = contentTypes
    }
}

/// F-01 §2. Never throws: every failure is a verdict with `diagnostics["reason"]` or a hint.
enum FormatDetector {
    private static let kinds: [String: SpreadsheetKind] = [
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml": .xlsx,
        "application/vnd.ms-excel.sheet.macroEnabled.main+xml": .xlsm,
        "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml": .xltx,
        "application/vnd.ms-excel.template.macroEnabled.main+xml": .xltm,
        "application/vnd.ms-excel.addin.macroEnabled.main+xml": .xlam,
        "application/vnd.ms-excel.sheet.binary.macroEnabled.main": .xlsb,
    ]

    static func detect(
        file: ReadOnlyFile, fileExtension: String, limits: ReadLimits, budget: DecompressionBudget
    ) -> Detection {
        let signature: ContainerSignature
        do throws(ZipStructureError) {
            signature = try ContainerSignature.sniff(file)
        } catch {
            return rejected(error)
        }
        switch signature {
        case .empty: return Detection(.rejected(.corrupted, reason: "file.empty"))
        case .compoundFile: return Detection(CompoundFileClassifier.classify(file, limits: limits))
        case .spreadsheetML2003: return unknownSignature(hint: "spreadsheetML2003")
        case .html: return unknownSignature(hint: "html")
        case .unknown: return unknownSignature(hint: "unknown")
        case .zip: break
        }
        let index: PackageIndex
        do throws(ZipStructureError) {
            index = try ZipArchiveReader.read(file, limits: limits)
        } catch {
            return rejected(error)
        }
        return detectPackage(
            ZipPackage(file: file, index: index, limits: limits, budget: budget),
            fileExtension: fileExtension, limits: limits)
    }

    /// Steps 3.3–3.10 of the tech card.
    private static func detectPackage(_ package: ZipPackage, fileExtension: String, limits: ReadLimits) -> Detection {
        let index = package.index
        func reject(
            _ verdict: ContainerVerdict, _ reason: String, hint: String? = nil
        ) -> Detection {
            Detection(.rejected(verdict, reason: reason, hint: hint, isZip64: index.isZip64))
        }

        guard index.entry(for: .contentTypes)?.part != nil else {
            let looksLikeOPC = index.entries.contains {
                let name = PartName(zipEntryName: $0.entryName).asciiLowercased
                return name.hasPrefix("/xl/") || name.hasPrefix("/_rels/")
            }
            return looksLikeOPC
                ? reject(.corrupted, "opc.contentTypesMissing")
                : reject(.notSpreadsheet, "opc.contentTypesMissing", hint: "plainZip")
        }
        guard let rootRelationships = index.entry(for: .rootRelationships)?.part else {
            return reject(.corrupted, "opc.rootRelationshipsMissing")
        }

        let contentTypes: ContentTypes
        let relationships: [Relationship]
        do throws(PartReadError) {
            contentTypes = try PackageGraphBuilder.readContentTypes(package, limits: limits)
            relationships = try PackageGraphBuilder.readRelationships(
                package, part: rootRelationships, limits: limits)
        } catch {
            switch error {
            case .limitExceeded: return reject(.unsupported, "opc.metadataTooLarge")
            case .io: return reject(.unsupported, "io.io")
            case .missing, .crcMismatch, .sizeMismatch, .inflate, .xml, .dtdForbidden:
                return reject(.corrupted, "opc.metadataMalformed")
            }
        }

        let documents = relationships.filter {
            guard $0.kind == .officeDocument else { return false }
            if case .external = $0.target { return false }
            return true
        }
        guard documents.count <= 1 else { return reject(.corrupted, "opc.multipleOfficeDocuments") }
        guard let document = documents.first else {
            return reject(.notSpreadsheet, "opc.noOfficeDocument", hint: "unknown")
        }
        guard case .part(let mainPart) = document.target else { return reject(.corrupted, "opc.mainPartMissing") }

        let contentType = contentTypes.contentType(of: mainPart)
        guard let contentType, let kind = kinds[contentType] else {
            var diagnostics = [
                DiagnosticEntry(key: "hint", value: "otherOffice"),
                DiagnosticEntry(key: "reason", value: "opc.mainContentType"),
            ]
            if let contentType { diagnostics.insert(DiagnosticEntry(key: "contentType", value: contentType), at: 0) }
            return Detection(FormatInfo(verdict: .notSpreadsheet, isZip64: index.isZip64, diagnostics: diagnostics))
        }
        let format = FormatInfo(
            verdict: .spreadsheet, kind: kind, mainPart: mainPart, conformance: document.conformance,
            isSigned: relationships.contains { $0.kind == .digitalSignatureOrigin }, isZip64: index.isZip64,
            extensionMatchesContent: fileExtension.lowercased() == kind.rawValue,
            diagnostics: [DiagnosticEntry(key: "contentType", value: contentType)])
        return Detection(format, package: package, contentTypes: contentTypes)
    }

    private static func unknownSignature(hint: String) -> Detection {
        Detection(.rejected(.notSpreadsheet, reason: "signature.unknown", hint: hint))
    }

    private static func rejected(_ error: ZipStructureError) -> Detection {
        switch error {
        case .corrupted(let defect): Detection(.rejected(.corrupted, reason: "zip.\(defect.rawValue)"))
        case .unsupported(let cause): Detection(.rejected(.unsupported, reason: "zip.\(cause.rawValue)"))
        case .io: Detection(.rejected(.unsupported, reason: "io.io"))
        }
    }
}
