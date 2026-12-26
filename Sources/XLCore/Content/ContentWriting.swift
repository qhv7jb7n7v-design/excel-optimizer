import Foundation

/// The first write of a repair: the workbook of the person → the corrected temporary file. `ContentExecution` is the
/// real one; `RepairSession` is tested with another.
package protocol ContentWriting: Sendable {
    /// Writes, checks (L1, L2 of the content, the diagnosis) and commits. When it throws, there is no `request.file`.
    /// `source` is the workbook as it was opened, the one `request.plan` was made of.
    func write(
        _ request: ContentWriteRequest, source: PreflightResult, progress: any ExecutionProgress
    ) async throws(ContentError) -> CorrectedFile
}

package struct ContentWriteRequest: Sendable {
    package let plan: ContentPlan
    /// What was shown to the person: L2 compares the copy with it, not with the plan.
    package let proposal: ContentProposal
    package let mode: ContentMode
    /// The ticked checkboxes; all are needed.
    package let accepted: Set<ConsentKind>
    package let granted: Set<WriteConfirmation>
    /// The path the source was opened from.
    package let source: URL
    /// The corrected file: a new name with the extension of the source, in a folder of this process alone.
    package let file: URL
    /// The diagnosis of the result.
    package let audit: any ResultAudit

    package init(
        plan: ContentPlan, proposal: ContentProposal, mode: ContentMode, accepted: Set<ConsentKind>,
        granted: Set<WriteConfirmation>, source: URL, file: URL, audit: any ResultAudit
    ) {
        self.plan = plan
        self.proposal = proposal
        self.mode = mode
        self.accepted = accepted
        self.granted = granted
        self.source = source
        self.file = file
        self.audit = audit
    }
}

package struct CorrectedFile: Sendable {
    package let size: Int64
    package let sha256: String
    /// The workbook it was made of, for the second write.
    package let origin: SourceOrigin
    /// The file as the diagnosis read it, still open under its new name. What was read of the sheets is remembered in
    /// its context, so the second write does not read them again.
    package let opened: PreflightResult
    package let l1: L1Report
    package let l2: ContentL2Report

    package init(
        size: Int64, sha256: String, origin: SourceOrigin, opened: PreflightResult, l1: L1Report, l2: ContentL2Report
    ) {
        self.size = size
        self.sha256 = sha256
        self.origin = origin
        self.opened = opened
        self.l1 = l1
        self.l2 = l2
    }
}
