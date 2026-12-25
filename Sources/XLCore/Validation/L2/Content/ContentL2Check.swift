import XLPackage

/// The check of the first write by `ContentL2`.
struct ContentL2Check: ContentChecking {
    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report {
        guard let package = source.package as? ZipPackage, let context = source.context else {
            return ContentL2Report(checkedParts: 0, differences: 0, failures: [ContentL2Failure(reason: .unreadable)])
        }
        do throws(CancellationError) {
            return try await ContentL2.check(fixes, source: package, copy: result, limits: context.limits)
        } catch {
            throw .cancelled
        }
    }
}
