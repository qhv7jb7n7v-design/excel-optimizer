/// The findings of the gate only (design 1.4, R-9): findings about the graph belong to the analyzers.
enum PreflightFindings {
    static func rejection(_ format: FormatInfo, policy: FormatPolicy) -> [Finding] {
        let reason = format.diagnostics.first { $0.key == "reason" }?.value ?? format.verdict.rawValue
        return [
            finding(
                "F-01", "formatRejected", .error,
                [.literal(policy.displayVerdict.rawValue), .literal(reason)])
        ]
    }

    static func accepted(
        _ format: FormatInfo, policy: FormatPolicy, index: PackageIndex, damaged: [PartName],
        foreignEncoding: [PartName], unreadableRelationshipParts: [PartName]
    ) -> [Finding] {
        var findings: [Finding] = []
        if let kind = format.kind, !format.extensionMatchesContent {
            findings.append(finding("F-01", "extensionMismatch", .warning, [.literal(kind.rawValue)]))
        }
        if policy.writeBlockers.contains(.addIn) { findings.append(finding("F-01", "addIn", .info)) }
        if policy.writeBlockers.contains(.backslashNames) {
            findings.append(finding("F-01", "backslashNames", .warning))
        }
        if policy.writeBlockers.contains(.spaceInSheetPartName) {
            findings.append(finding("F-01", "spaceInSheetPartName", .warning))
        }
        if format.isSigned { findings.append(finding("F-01", "signedPackage", .info)) }
        if !index.unaccounted.isEmpty {
            let bytes = index.unaccounted.reduce(0) { $0 + $1.length }
            findings.append(
                finding(
                    "F-02", "unaccountedBytes", .warning,
                    [.byteCount(bytes), .integer(Int64(index.unaccounted.count))]))
        }
        if index.hasLocalHeaderMismatch {
            findings.append(finding("F-02", "localHeaderMismatch", .warning))
        }
        if !damaged.isEmpty {
            findings.append(crcMismatch(damaged))
        }
        if !foreignEncoding.isEmpty {
            findings.append(
                finding("F-02", "nonStandardEncoding", .warning, subjects: foreignEncoding.map(ObjectRef.part)))
        }
        if !unreadableRelationshipParts.isEmpty {
            findings.append(
                finding(
                    "F-03", "relationshipPartUnreadable", .warning,
                    subjects: unreadableRelationshipParts.map(ObjectRef.part)))
        }
        return findings
    }

    /// Also what `SourceIntegrity` reports for the parts Preflight did not read.
    static func crcMismatch(_ parts: [PartName]) -> Finding {
        finding("F-02", "crcMismatch", .warning, subjects: parts.map(ObjectRef.part))
    }

    private static func finding(
        _ module: String, _ name: String, _ severity: Severity, _ arguments: [TextArgument] = [],
        subjects: [ObjectRef] = []
    ) -> Finding {
        let code = FindingCode(module: ModuleID(rawValue: module), name: name)
        return Finding(
            code: code, severity: severity,
            message: LocalizedText(key: "finding.\(code.rawValue)", arguments: arguments), subjects: subjects)
    }
}
