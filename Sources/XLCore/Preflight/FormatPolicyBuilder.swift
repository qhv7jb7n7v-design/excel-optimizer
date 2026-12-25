/// What in the package graph forbids a write (design 2.2, 2.3): the details are findings of A-01 and F-03.
struct OPCViolations: Sendable, Equatable {
    var hasPartsWithoutContentType = false
    var hasBrokenRelationships = false
    var hasUnreadableRelationships = false
    var hasSpaceInSheetPartName = false

    init() {}

    init(_ graph: PackageGraph, sheets: SheetDirectory) {
        // checked in Excel with a worksheet; other parts, and `.xlsb`, are not checked and stay allowed
        hasSpaceInSheetPartName = sheets.entries.contains {
            $0.kind == .worksheet && $0.part?.rawValue.contains(" ") == true
        }
        hasPartsWithoutContentType = graph.partsWithoutContentType.count > graph.trashItems.count
        hasBrokenRelationships = !graph.brokenRelationships.isEmpty
        hasUnreadableRelationships = !graph.unreadableRelationshipParts.isEmpty
    }
}

/// Rights follow from what is inside (F-01 §9).
enum FormatPolicyBuilder {
    static func policy(
        for format: FormatInfo, index: PackageIndex?, crcFailures: [PartName], foreignEncoding: [PartName],
        opc: OPCViolations = OPCViolations()
    ) -> FormatPolicy {
        guard format.verdict == .spreadsheet, let kind = format.kind else {
            return FormatPolicy(verdict: format.verdict, canAnalyze: false, writeScope: .none)
        }
        let blockers = WriteBlocker.allCases.filter { blocker in
            switch blocker {
            case .extensionMismatch: !format.extensionMatchesContent
            case .addIn: kind == .xlam
            case .backslashNames: index?.hasBackslashNames == true
            case .spaceInSheetPartName: kind != .xlsb && opc.hasSpaceInSheetPartName
            case .unaccountedBytes: index?.unaccounted.isEmpty == false
            case .localHeaderMismatch: index?.hasLocalHeaderMismatch == true
            case .crcMismatchInSource: !crcFailures.isEmpty
            case .partWithoutContentType: opc.hasPartsWithoutContentType
            case .brokenRelationship: opc.hasBrokenRelationships
            case .unreadableRelationships: opc.hasUnreadableRelationships
            case .nonStandardEncoding: !foreignEncoding.isEmpty
            }
        }
        return FormatPolicy(
            verdict: format.verdict, canAnalyze: true, writeScope: kind == .xlsb ? .packageOnly : .full,
            writeBlockers: blockers, writeConfirmations: format.isSigned ? [.signedPackage] : [])
    }
}
