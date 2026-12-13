/// Rights follow from what is inside (F-01 §9).
enum FormatPolicyBuilder {
    static func policy(
        for format: FormatInfo, index: PackageIndex?, crcFailures: [PartName], foreignEncoding: [PartName]
    ) -> FormatPolicy {
        guard format.verdict == .spreadsheet, let kind = format.kind else {
            return FormatPolicy(verdict: format.verdict, canAnalyze: false, writeScope: .none)
        }
        let blockers = WriteBlocker.allCases.filter { blocker in
            switch blocker {
            case .extensionMismatch: !format.extensionMatchesContent
            case .addIn: kind == .xlam
            case .backslashNames: index?.hasBackslashNames == true
            case .unaccountedBytes: index?.unaccounted.isEmpty == false
            case .localHeaderMismatch: index?.hasLocalHeaderMismatch == true
            case .crcMismatchInSource: !crcFailures.isEmpty
            case .nonStandardEncoding: !foreignEncoding.isEmpty
            }
        }
        return FormatPolicy(
            verdict: format.verdict, canAnalyze: true, writeScope: kind == .xlsb ? .packageOnly : .full,
            writeBlockers: blockers, writeConfirmations: format.isSigned ? [.signedPackage] : [])
    }
}
