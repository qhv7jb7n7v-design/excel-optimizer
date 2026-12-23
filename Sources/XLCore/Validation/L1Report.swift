// L1: the checks of a written result before it may replace anything (V-01, V-02; design 2.2, section 5.2).
// Any failure refuses the save (НФТ-2). L2 and `mayChange` come with ADR 0.3.

/// One row of the table of section 5.2, in its order.
public enum L1Check: String, Codable, Sendable, CaseIterable, Comparable {
    /// L1-1: our reader opens the result, nothing unaccounted, same kind, variant and main part, no new blockers.
    case packageReadable
    /// L1-2: every part inflates to the CRC-32 and size of the directory (ADR-0001).
    case partCRC
    /// L1-3: directory and physical order = the source's minus deleted parts; only a calculation chain, printer
    /// settings, the thumbnail of the package or an external link with its `.rels` may be deleted, whatever the plan
    /// says.
    case entrySet
    /// L1-4: an untouched entry is the source's byte for byte; its directory record differs only by the offset.
    case untouchedBytes
    /// L1-5: a recompressed entry has the same content, is strictly smaller, has no descriptor, same other fields.
    case recompressedParts
    /// L1-6: an edited XML part is the source without the cuts, parses, and its selectors match nothing.
    /// A sheet changed by rule (ADR-0012) is the source with the patches of the rule; it is parsed only when it
    /// also loses a relationship or an element by selector. Another part with formulas (ADR-0013) is checked the same
    /// way, and its lists of names and links are counted once more. So are the styles (ADR-0014): what is left of them
    /// and the numbers they are found by are worked out from the source and the plan, without the patches.
    case editedParts
    /// L1-7: OPC of the result (П-1): every part has a type, no broken relationships, no new orphans, and no
    /// part, changed or not, names a relationship its `.rels` has lost.
    case opcIntegrity
    /// L1-8: the source has not changed since it was checked (НФТ-1).
    case sourceUnchanged
    /// L1-R1 (ADR-0011): a rewritten part is as long as the source's, in a replaced entry of the same fields.
    case rewrittenLength
    /// L1-R2 (ADR-0011): a rewritten XML part parses, and differs from the source only inside text and attribute
    /// values, which L1 locates itself; namespace declarations are unchanged.
    case rewrittenXML

    public static func < (lhs: L1Check, rhs: L1Check) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        Self.allCases.firstIndex(of: self) ?? Self.allCases.count
    }
}

/// Why a check failed: a stable token for logs, reports and tests. Texts for people come from the report layer.
public enum L1Reason: String, Codable, Sendable, Comparable {
    // the validator could not do its work: fail closed
    case sourceUnavailable, ioError, cancelled
    // L1-1
    case zipStructure, unaccountedBytes, localHeaderMismatch, notASpreadsheet
    case kindChanged, conformanceChanged, mainPartChanged, newWriteBlocker
    // L1-2
    case crcMismatch, sizeMismatch, inflate, unverified
    /// Above the ratio limit of analysis, which the source part is not: nobody could read the copy with it.
    case overReadLimit
    // L1-3
    case missingEntry, unexpectedEntry, centralOrderChanged, physicalOrderChanged, partNotRemovable
    // L1-4, L1-6 (b)
    case bytesDiffer, centralRecordDiffers
    // L1-5, L1-6 (headers of a replaced entry)
    case contentChanged, notSmaller, dataDescriptorKept, headerFieldsDiffer
    // L1-6
    case sourceUnreadable, resultUnreadable, malformedXML, lexerDesync, selectorStillMatches, modelDiffers
    case removedIdReferenced, rootChanged
    // L1-7
    case graphUnavailable, partWithoutContentType, brokenRelationship, newOrphan, overrideWithoutPart
    /// A relationship, an `Override`, a `r:id` or an `externalReference` is gone, and the part it is about is not.
    case declarationLost
    // L1-8
    case digestDiffers
    // L1-R1
    case lengthChanged
    // L1-R2
    case markupChanged, namespaceChanged, notUTF8

    public static func < (lhs: L1Reason, rhs: L1Reason) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct L1Failure: Codable, Sendable, Hashable, Comparable {
    public let check: L1Check
    /// Sorted; empty when the failure is about the whole archive.
    public let subjects: [ObjectRef]
    public let reason: L1Reason

    public init(_ check: L1Check, _ reason: L1Reason, subjects: [ObjectRef] = []) {
        self.check = check
        self.reason = reason
        self.subjects = Array(Set(subjects)).sorted()
    }

    /// Check, then reason, then subjects.
    public static func < (lhs: L1Failure, rhs: L1Failure) -> Bool {
        if lhs.check != rhs.check { return lhs.check < rhs.check }
        if lhs.reason != rhs.reason { return lhs.reason < rhs.reason }
        return lhs.subjects.lexicographicallyPrecedes(rhs.subjects)
    }

    private enum CodingKeys: String, CodingKey { case check, subjects, reason }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try container.decode(L1Check.self, forKey: .check), try container.decode(L1Reason.self, forKey: .reason),
            subjects: try container.decode([ObjectRef].self, forKey: .subjects))
    }
}

public struct L1Report: Codable, Sendable, Equatable {
    /// Derived: true exactly when there are no failures.
    public let passed: Bool
    /// Sorted, without repeats.
    public let failures: [L1Failure]
    /// Parts whose CRC-32 and size L1-2 proved.
    public let partsChecked: Int
    /// Seconds, informative; not in golden JSON.
    public let duration: Fixed1

    public init(failures: [L1Failure], partsChecked: Int, duration: Fixed1) {
        self.failures = Array(Set(failures)).sorted()
        passed = self.failures.isEmpty
        self.partsChecked = partsChecked
        self.duration = duration
    }

    /// The checks that failed, sorted.
    public var failedChecks: [L1Check] {
        Array(Set(failures.map(\.check))).sorted()
    }

    private enum CodingKeys: String, CodingKey { case passed, failures, partsChecked, duration }

    /// A report whose `passed` contradicts its failures is not decoded.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            failures: try container.decode([L1Failure].self, forKey: .failures),
            partsChecked: try container.decode(Int.self, forKey: .partsChecked),
            duration: try container.decode(Fixed1.self, forKey: .duration))
        let declared = try container.decode(Bool.self, forKey: .passed)
        guard declared == passed else {
            throw DecodingError.dataCorruptedError(
                forKey: .passed, in: container, debugDescription: "passed \(declared) contradicts the failures")
        }
    }
}
