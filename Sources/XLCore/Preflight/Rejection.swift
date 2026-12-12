extension FormatInfo {
    /// A file that is not analyzed, with the diagnostics of design 1.4 §4.7.
    static func rejected(
        _ verdict: ContainerVerdict, reason: String? = nil, hint: String? = nil, isZip64: Bool = false
    ) -> FormatInfo {
        var diagnostics: [DiagnosticEntry] = []
        if let hint { diagnostics.append(DiagnosticEntry(key: "hint", value: hint)) }
        if let reason { diagnostics.append(DiagnosticEntry(key: "reason", value: reason)) }
        return FormatInfo(verdict: verdict, isZip64: isZip64, diagnostics: diagnostics)
    }
}
