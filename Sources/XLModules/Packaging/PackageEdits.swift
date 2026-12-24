import XLCore
import XLPackage

/// Whether the elements an operation wants to cut can be cut: `XMLSplice` answers here as it will at the write.
/// An operation it would refuse is not offered, and the rest of the plan stays possible.
enum PackageEdits {
    /// Why a part cannot be edited: the second argument of `partUnreadable`, beside the `UnavailableReason`s.
    enum Problem: String, Sendable {
        /// Not UTF-8: only such parts are edited (design 2.2, section 2.2, item 4).
        case unsupportedEncoding
        case malformed
        /// Several `Override` elements for one part, which OPC forbids (ECMA-376 Part 2, Content Types). Which of
        /// them counts is up to the reader, so none is cut.
        case repeatedOverride
        /// Not damaged: a comment or an element this version does not know stands where the cut would take it along.
        case unexpectedMarkup
    }

    /// Each relationship once; `ids` must not repeat.
    static func problem(
        cutting ids: [String], from part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Problem? {
        try problem(ids.map { .relationship(id: $0) }, in: part, package, limits)
    }

    /// `overrides` as `ContentTypeOverrides` counted them; parts without an `Override` need no edit.
    static func problem(
        cuttingOverridesOf parts: [PartName], _ overrides: [String: Int], _ package: any ReadOnlyPackage,
        _ limits: ReadLimits
    ) throws -> Problem? {
        let named = parts.filter { overrides[$0.asciiLowercased] != nil }
        if named.contains(where: { overrides[$0.asciiLowercased] != 1 }) { return .repeatedOverride }
        return try problem(named.map { .contentTypeOverride(part: $0) }, in: .contentTypes, package, limits)
    }

    private static func problem(
        _ selectors: [SpliceSelector], in part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> Problem? {
        guard !selectors.isEmpty else { return nil }
        let edits = selectors.map { SpliceEdit(selector: $0, removal: .element, expectedMatches: 1) }
        do {
            _ = try XMLSplice.locate(edits, in: package.stream(part), limits: limits)
            return nil
        } catch let error as SpliceError {
            switch error {
            case .unsupportedEncoding: return .unsupportedEncoding
            case .cancelled: throw CancellationError()
            case .read(.io(let code)): throw PartReadError.io(errno: code)
            default: return .malformed
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return .malformed
        }
    }
}

extension FindingFactory {
    func partUnreadable(_ part: PartName, _ problem: PackageEdits.Problem) -> Finding {
        partUnreadable(part, literal: problem.rawValue)
    }
}
