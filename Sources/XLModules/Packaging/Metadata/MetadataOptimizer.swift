// META-001 — document thumbnail and printer settings (techcard META-001, design 2.2 §2.1, ADR-0010).
//
// Detection only. The ChangeSet names the parts, the `Relationship` elements, the `Override` elements and, for
// printer settings, the `pageSetup` attributes; the bytes are cut by `XMLSplice` at dry-run and at write time.
// docProps (`core`, `app`, `custom`) are never touched (decision P-3).

/// META-001 gives two opportunities of different risk: `META-001.thumbnail` (LOW) and
/// `META-001.printerSettings` (MEDIUM, `printerSettingsReset`).
public struct MetadataOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "META-001")
    public var id: ModuleID { Self.moduleID }

    /// Confirmations the user has refused: printer settings stay a finding (`declined`, techcard §2.2, item 5).
    private let declined: Set<WriteConfirmation>

    public init(declined: Set<WriteConfirmation> = []) {
        self.declined = declined
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope != .none else { return OptimizerOutput() }
        let factory = FindingFactory(module: Self.moduleID)
        // `[Content_Types].xml` that cannot be read: an Override might stay without its part (L1 fails closed)
        guard let overrides = try ContentTypeOverrides.read(package, limits: context.limits) else {
            return OptimizerOutput(findings: [factory.partUnreadable(.contentTypes, reason: .malformed)])
        }
        let thumbnail = try await ThumbnailProposal.make(
            package, context: context, overrides: overrides, factory: factory)
        try Task.checkCancellation()
        let printer = try await PrinterSettingsProposal.make(
            package, context: context, overrides: overrides, declined: declined, factory: factory)
        let output = OptimizerOutput(
            opportunities: thumbnail.opportunities + printer.opportunities,
            findings: thumbnail.findings + printer.findings)
        // a blocked book keeps its findings; nothing is offered to write
        return context.policy.writeBlockers.isEmpty ? output : OptimizerOutput(findings: output.findings)
    }
}
