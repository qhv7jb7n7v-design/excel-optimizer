import Crypto

public enum L1ValidationError: Error, Sendable, Equatable {
    case cancelled
}

/// L1 of a written result, before the commit (design 2.2, section 5.2; V-01, V-02). Reads both files and writes
/// nothing. Every check runs even after another one failed, so that the report names all of them; whatever
/// cannot be proven is a failure (fail closed).
///
/// Byte comparisons (L1-4) go through one sequential pass over each file with a SHA-256 per entry range,
/// the same pass that hashes the source for L1-8: `ReadOnlyFile` gives Core no positional reads.
public enum L1Validator {
    /// - Parameters:
    ///   - result: the temporary file, opened read-only after `fsync`.
    ///   - source: Preflight of the source; its package is the one the result was written from.
    ///   - sourceSHA256: what `SourceIntegrity` computed before the write (lower-case hex).
    ///   - plan: the plan the result was written by.
    public static func validate(
        result: ReadOnlyFile, source: PreflightResult, sourceSHA256: String, plan: ExecutionPlan
    ) throws(L1ValidationError) -> L1Report {
        let clock = ContinuousClock()
        let started = clock.now
        let run = L1Run(result: result, source: source, sourceSHA256: sourceSHA256, plan: plan, rewritten: [:])
        try run.run()
        let elapsed = (clock.now - started).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        return L1Report(failures: run.failures, partsChecked: run.partsChecked, duration: Fixed1(rounding: seconds))
    }

    /// L1 of a rewrite (ADR-0011): L1-1…L1-4, L1-7, L1-8 as above with nothing deleted, and for every rewritten
    /// part L1-R1 (length, replaced-entry fields) and, for XML, L1-R2 (only values differ).
    /// - Parameter rewritten: the parts of the `RewritePlan`.
    public static func validate(
        result: ReadOnlyFile, source: PreflightResult, sourceSHA256: String, rewritten: [PartName: RewriteKind]
    ) throws(L1ValidationError) -> L1Report {
        let clock = ContinuousClock()
        let started = clock.now
        var kinds: [String: RewriteKind] = [:]
        for (part, kind) in rewritten { kinds[part.asciiLowercased] = kind }
        let none = ExecutionPlan(selected: [], changes: [], scope: .none, requiredConfirmations: [])
        let run = L1Run(result: result, source: source, sourceSHA256: sourceSHA256, plan: none, rewritten: kinds)
        try run.run()
        let elapsed = (clock.now - started).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        return L1Report(failures: run.failures, partsChecked: run.partsChecked, duration: Fixed1(rounding: seconds))
    }

    /// L1 of a copy with corrected content (ADR-0015): L1-1…L1-4, L1-7 and L1-8 with the rules of `L1Content.swift`.
    /// Nothing but the calculation chain may be gone, and the copy has no write blocker at all, `brokenRelationship`
    /// of the source included. What the corrections say is for L2.
    public static func validate(
        result: ReadOnlyFile, source: PreflightResult, sourceSHA256: String, content: ContentL1Plan
    ) throws(L1ValidationError) -> L1Report {
        let clock = ContinuousClock()
        let started = clock.now
        let deletions = content.calculationChain.map { [PlannedChange(part: $0, action: .delete, contributions: [])] }
        let plan = ExecutionPlan(selected: [], changes: deletions ?? [], scope: .none, requiredConfirmations: [])
        let run = L1Run(
            result: result, source: source, sourceSHA256: sourceSHA256, plan: plan, rewritten: [:], content: content)
        try run.run()
        let elapsed = (clock.now - started).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        return L1Report(failures: run.failures, partsChecked: run.partsChecked, duration: Fixed1(rounding: seconds))
    }
}

// MARK: - The run

final class L1Run {
    private let result: ReadOnlyFile
    private let source: PreflightResult
    private let sourceSHA256: String
    let plan: ExecutionPlan
    /// One action per part, by the OPC key of its name.
    private let actions: [String: PartAction]
    /// Rewritten parts (ADR-0011), by the OPC key of their name.
    private let rewritten: [String: RewriteKind]
    /// Of a copy with corrected content (ADR-0015); nil for the other two.
    private let content: ContentL1Plan?

    private(set) var failures: [L1Failure] = []
    private(set) var partsChecked = 0
    /// What the edited parts of the result name in the relationships namespace, by the OPC key of the part.
    private(set) var namedRelationships: [String: Set<[UInt8]>] = [:]
    /// The `r:id` of every `externalReference` the result lacks, by the part that lost it.
    private(set) var cutLinks: [PartName: Set<[UInt8]>] = [:]

    init(
        result: ReadOnlyFile, source: PreflightResult, sourceSHA256: String, plan: ExecutionPlan,
        rewritten: [String: RewriteKind], content: ContentL1Plan? = nil
    ) {
        self.result = result
        self.content = content
        self.rewritten = rewritten
        self.source = source
        self.sourceSHA256 = sourceSHA256
        self.plan = plan
        var actions: [String: PartAction] = [:]
        for change in plan.changes { actions[change.part.asciiLowercased] = change.action }
        self.actions = actions
    }

    func fail(_ check: L1Check, _ reason: L1Reason, _ subjects: [ObjectRef] = []) {
        failures.append(L1Failure(check, reason, subjects: subjects))
    }

    func isDeleted(_ part: PartName) -> Bool { actions[part.asciiLowercased] == .delete }

    private func checkCancellation() throws(L1ValidationError) {
        if Task.isCancelled { throw .cancelled }
    }

    func run() throws(L1ValidationError) {
        guard let sourcePackage = source.package as? ZipPackage, let context = source.context else {
            fail(.packageReadable, .sourceUnavailable)
            fail(.sourceUnchanged, .sourceUnavailable)
            return
        }
        // We wrote the result ourselves from checked content, and the source was verified by SourceIntegrity:
        // both are read without the analysis limit of compression ratio (Р-4): a part above it in the source is
        // copied as it is. That no other part gets above it is a check of its own (`overReadLimit`). The limit of a part (4 GiB), the limits of metadata
        // and XML, and the budget stay.
        var limits = context.limits
        limits.maxCompressionRatio = .max
        limits.ratioCheckAfterBytes = .max
        // fresh budgets: what analysis spent says nothing about this check
        let sourceReader = ZipPackage(
            file: sourcePackage.file, index: sourcePackage.index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))

        // L1-1: the archive
        let index: PackageIndex
        do throws(ZipStructureError) {
            index = try ZipArchiveReader.read(result, limits: limits)
        } catch {
            if case .io = error { fail(.packageReadable, .ioError) } else { fail(.packageReadable, .zipStructure) }
            try compareBytes([], sourceFile: sourcePackage.file)
            return
        }
        if !index.unaccounted.isEmpty { fail(.packageReadable, .unaccountedBytes) }
        if index.hasLocalHeaderMismatch { fail(.packageReadable, .localHeaderMismatch) }
        let resultReader = ZipPackage(
            file: result, index: index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        let extensionOfKind = source.format.kind?.rawValue ?? "xlsx"
        let resultPreflight = preflight(result, fileExtension: extensionOfKind, limits: limits, log: context.log)
        checkFormat(resultPreflight)
        try checkCancellation()

        // L1-3, then every entry by its kind
        let pairs = checkEntrySet(source: sourcePackage.index, result: index)
        if let content {
            checkContentPlan(
                content, source: source, index: sourcePackage.index, result: index, reader: sourceReader, limits: limits
            )
        } else {
            checkDeletions(
                source: sourcePackage.index, result: index, graph: context.graph, reader: sourceReader, limits: limits)
        }
        var comparisons: [Comparison] = []
        for (sourcePosition, resultPosition) in pairs {
            try checkCancellation()
            let sourceEntry = sourcePackage.index.raw.entries[sourcePosition]
            let resultEntry = index.raw.entries[resultPosition]
            let name = sourcePackage.index.entries[sourcePosition].entryName
            let subject = ObjectRef.part(
                sourcePackage.index.entries[sourcePosition].part ?? PartName(zipEntryName: name))
            // L1-2: what analysis reads in the source, it reads in the result
            if Self.isWithinRatio(sourceEntry, context.limits), !Self.isWithinRatio(resultEntry, context.limits) {
                fail(.partCRC, .overReadLimit, [subject])
            }
            if let sourcePart = sourcePackage.index.entries[sourcePosition].part,
                let kind = rewritten[sourcePart.asciiLowercased]
            {
                // L1-R1, L1-R2
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .rewrittenLength, subject: subject)
                if resultEntry.uncompressedSize != sourceEntry.uncompressedSize {
                    fail(.rewrittenLength, .lengthChanged, [subject])
                } else if kind == .xml, let resultPart = index.entries[resultPosition].part {
                    try checkRewrittenXML(
                        sourcePart, resultPart, sourceReader: sourceReader, resultReader: resultReader, limits: limits,
                        subject: subject)
                }
                continue
            }
            if let content, let sourcePart = sourcePackage.index.entries[sourcePosition].part, content.edits(sourcePart)
            {
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .editedParts, subject: subject)
                if let resultPart = index.entries[resultPosition].part {
                    try checkCorrected(
                        sourcePart, resultPart, plan: content, source: source, sourceReader: sourceReader,
                        resultReader: resultReader, limits: limits)
                }
                continue
            }
            let action = sourcePackage.index.entries[sourcePosition].part.flatMap { actions[$0.asciiLowercased] }
            switch action {
            case nil, .delete?:
                comparisons.append(untouched(sourceEntry, resultEntry, subject: subject))
            case .recompressIfSmaller?:
                // kept as it was: not smaller, or PKG-001 found nothing to gain
                if resultEntry.compressedSize == sourceEntry.compressedSize,
                    resultEntry.central.flags == sourceEntry.central.flags
                {
                    comparisons.append(untouched(sourceEntry, resultEntry, subject: subject))
                } else {
                    checkRecompressed(sourceEntry, resultEntry, subject: subject)
                }
            case .editSheet(let edit)?:
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .editedParts, subject: subject)
                if let sourcePart = sourcePackage.index.entries[sourcePosition].part,
                    let resultPart = index.entries[resultPosition].part
                {
                    try checkSheet(
                        sourcePart, resultPart, edit: edit, sourceReader: sourceReader, resultReader: resultReader,
                        limits: limits, subject: subject)
                }
            case .editFormulas(let edit)?:
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .editedParts, subject: subject)
                if let sourcePart = sourcePackage.index.entries[sourcePosition].part,
                    let resultPart = index.entries[resultPosition].part
                {
                    try checkFormulaPart(
                        sourcePart, resultPart, edit: edit, sourceReader: sourceReader, resultReader: resultReader,
                        limits: limits, subject: subject)
                }
            case .editStyles(let edit)?:
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .editedParts, subject: subject)
                if let sourcePart = sourcePackage.index.entries[sourcePosition].part,
                    let resultPart = index.entries[resultPosition].part
                {
                    try checkStyles(
                        sourcePart, resultPart, edit: edit, sourceReader: sourceReader, resultReader: resultReader,
                        limits: limits, subject: subject)
                }
            case .edit(let edits)?:
                checkReplacedHeaders(sourceEntry, resultEntry, method: 8, check: .editedParts, subject: subject)
                if let sourcePart = sourcePackage.index.entries[sourcePosition].part,
                    let resultPart = index.entries[resultPosition].part
                {
                    try checkEdited(
                        sourcePart, resultPart, edits: edits, sourceReader: sourceReader, resultReader: resultReader,
                        limits: limits, subject: subject)
                }
            }
        }

        try checkCRC(resultReader, index: index)
        checkOPC(
            resultPreflight, sourceGraph: context.graph, result: resultReader, source: sourceReader, limits: limits)
        checkIncompleteRelationships(
            source: sourceReader, result: resultReader, graph: resultPreflight.context?.graph, limits: limits)
        // of corrected content every edited list of relationships and types has been compared already
        if content == nil {
            checkLostDeclarations(
                source: context.graph, sourceIndex: sourcePackage.index, result: resultPreflight.context?.graph,
                index: index)
        }
        try checkLostRelationships(
            source: context.graph, result: resultPreflight.context?.graph, index: index, reader: resultReader,
            limits: limits)
        try compareBytes(comparisons, sourceFile: sourcePackage.file)
    }

    private static func isWithinRatio(_ entry: RawZipEntry, _ limits: ReadLimits) -> Bool {
        limits.acceptsRatio(
            uncompressed: Int64(clamping: entry.uncompressedSize), compressed: Int64(clamping: entry.compressedSize))
    }

    // MARK: L1-1

    private func checkFormat(_ preflight: PreflightResult) {
        let format = preflight.format
        guard format.verdict == .spreadsheet, preflight.context != nil else {
            fail(.packageReadable, .notASpreadsheet)
            return
        }
        if format.kind != source.format.kind { fail(.packageReadable, .kindChanged) }
        if format.conformance != source.format.conformance { fail(.packageReadable, .conformanceChanged) }
        if format.mainPart?.asciiLowercased != source.format.mainPart?.asciiLowercased {
            fail(.packageReadable, .mainPartChanged)
        }
        // corrected content is the source of the second write, which takes no blocker, an old one either
        let known = content == nil ? source.policy.writeBlockers : []
        if !Set(preflight.policy.writeBlockers).subtracting(known).isEmpty {
            fail(.packageReadable, .newWriteBlocker)
        }
    }

    // MARK: L1-3

    /// Pairs of positions (source, result) of the entries present in both, in result order.
    private func checkEntrySet(source: PackageIndex, result: PackageIndex) -> [(Int, Int)] {
        let deleted = Set(plan.changes.filter { $0.action == .delete }.map(\.part.asciiLowercased))
        let kept = source.entries.indices.filter { position in
            source.entries[position].part.map { !deleted.contains($0.asciiLowercased) } ?? true
        }
        var sourceByName: [[UInt8]: Int] = [:]
        for position in kept { sourceByName[source.raw.entries[position].central.name] = position }
        var resultByName: [[UInt8]: Int] = [:]
        for position in result.entries.indices { resultByName[result.raw.entries[position].central.name] = position }

        func subject(_ index: PackageIndex, _ position: Int) -> ObjectRef {
            .part(index.entries[position].part ?? PartName(zipEntryName: index.entries[position].entryName))
        }
        let missing = kept.filter { resultByName[source.raw.entries[$0].central.name] == nil }
        let unexpected = result.entries.indices.filter { sourceByName[result.raw.entries[$0].central.name] == nil }
        if !missing.isEmpty { fail(.entrySet, .missingEntry, missing.map { subject(source, $0) }) }
        if !unexpected.isEmpty { fail(.entrySet, .unexpectedEntry, unexpected.map { subject(result, $0) }) }
        if missing.isEmpty, unexpected.isEmpty {
            let keptSet = Set(kept)
            if kept.map({ source.raw.entries[$0].central.name }) != result.raw.entries.map(\.central.name) {
                fail(.entrySet, .centralOrderChanged)
            }
            let sourcePhysical = source.physicalOrder.filter { keptSet.contains($0) }
                .map { source.raw.entries[$0].central.name }
            if sourcePhysical != result.physicalOrder.map({ result.raw.entries[$0].central.name }) {
                fail(.entrySet, .physicalOrderChanged)
            }
        }
        return result.entries.indices.compactMap { position in
            sourceByName[result.raw.entries[position].central.name].map { ($0, position) }
        }
    }

    // MARK: L1-4

    private struct Comparison {
        let subject: ObjectRef
        let source: Range<UInt64>
        let result: Range<UInt64>
    }

    /// Checks the directory record now; the local header, data and descriptor go to the byte pass.
    private func untouched(_ source: RawZipEntry, _ result: RawZipEntry, subject: ObjectRef) -> Comparison {
        var expected = source.central
        var actual = result.central
        expected.localOffset = 0
        actual.localOffset = 0
        // a ZIP64 extra may appear or change for the offset alone (design 2.2, 3.1)
        expected.extra = Self.withoutZip64(expected.extra)
        actual.extra = Self.withoutZip64(actual.extra)
        if expected != actual || source.compressedSize != result.compressedSize
            || source.uncompressedSize != result.uncompressedSize
        {
            fail(.untouchedBytes, .centralRecordDiffers, [subject])
        }
        return Comparison(
            subject: subject, source: source.localOffset..<source.endOffset,
            result: result.localOffset..<result.endOffset)
    }

    /// One pass over the result, then one over the source (closest to the commit): range digests for L1-4,
    /// the digest of the whole source for L1-8.
    private func compareBytes(_ comparisons: [Comparison], sourceFile: ReadOnlyFile) throws(L1ValidationError) {
        let sameLength = comparisons.filter { $0.source.count == $0.result.count }
        for comparison in comparisons where comparison.source.count != comparison.result.count {
            fail(.untouchedBytes, .bytesDiffer, [comparison.subject])
        }
        let resultDigests = try Self.digests(of: result, ranges: sameLength.map(\.result), whole: false)
        let sourceDigests = try Self.digests(of: sourceFile, ranges: sameLength.map(\.source), whole: true)
        if let sourceDigests, let whole = sourceDigests.whole {
            if Self.hex(whole) != sourceSHA256.lowercased() { fail(.sourceUnchanged, .digestDiffers) }
        } else {
            fail(.sourceUnchanged, .ioError)
        }
        guard let sourceDigests, let resultDigests else {
            if !sameLength.isEmpty { fail(.untouchedBytes, .ioError) }
            return
        }
        for (position, comparison) in sameLength.enumerated()
        where sourceDigests.ranges[position] != resultDigests.ranges[position] {
            fail(.untouchedBytes, .bytesDiffer, [comparison.subject])
        }
    }

    private struct CancelledPass: Error {}

    /// nil if the disk failed. Ranges may come in any order; digests are returned in the same order.
    private static func digests(
        of file: ReadOnlyFile, ranges: [Range<UInt64>], whole: Bool
    ) throws(L1ValidationError) -> (ranges: [SHA256Digest], whole: SHA256Digest?)? {
        let order = ranges.indices.sorted { ranges[$0].lowerBound < ranges[$1].lowerBound }
        var hashers = [SHA256](repeating: SHA256(), count: ranges.count)
        var all = SHA256()
        var first = 0  // in `order`: the first range not yet passed
        var offset: UInt64 = 0
        do {
            try file.forEachChunk { chunk in
                if Task.isCancelled { throw CancelledPass() }
                if whole { all.update(bufferPointer: chunk) }
                let end = offset + UInt64(chunk.count)
                var next = first
                while next < order.count, ranges[order[next]].lowerBound < end {
                    let range = ranges[order[next]]
                    let lower = max(range.lowerBound, offset)
                    let upper = min(range.upperBound, end)
                    if lower < upper {
                        hashers[order[next]].update(
                            bufferPointer: UnsafeRawBufferPointer(
                                rebasing: chunk[Int(lower - offset)..<Int(upper - offset)]))
                    }
                    next += 1
                }
                while first < order.count, ranges[order[first]].upperBound <= end { first += 1 }
                offset = end
            }
        } catch is CancelledPass {
            throw .cancelled
        } catch {
            return nil
        }
        // a range past the end of the file was not hashed whole: it cannot equal anything
        guard ranges.allSatisfy({ $0.upperBound <= offset }) else { return nil }
        return (hashers.map { $0.finalize() }, whole ? all.finalize() : nil)
    }

    private static func hex(_ digest: SHA256Digest) -> String {
        digest.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    // MARK: L1-5

    private func checkRecompressed(_ source: RawZipEntry, _ result: RawZipEntry, subject: ObjectRef) {
        if result.central.crc32 != source.central.crc32 || result.uncompressedSize != source.uncompressedSize {
            fail(.recompressedParts, .contentChanged, [subject])
        }
        if result.compressedSize >= source.compressedSize { fail(.recompressedParts, .notSmaller, [subject]) }
        checkReplacedHeaders(source, result, method: source.central.method, check: .recompressedParts, subject: subject)
    }

    /// A replaced entry is a new deflate stream: version 2.0 at least and bits 1–2 (the level) clear (review 0.2, M-12).
    private static let deflateVersionNeeded: UInt16 = 20
    private static let deflateOptionBits: UInt16 = 0x6

    /// A replaced entry (recompressed or edited): no descriptor, bit 3 clear; every other field is the source's
    /// except CRC, sizes, offset and the values (not the form) of a ZIP64 extra (design 2.2, 3.1).
    func checkReplacedHeaders(
        _ source: RawZipEntry, _ result: RawZipEntry, method: UInt16, check: L1Check, subject: ObjectRef
    ) {
        if result.descriptor != nil || result.central.flags & 0x8 != 0 || result.local.flags & 0x8 != 0 {
            fail(check, .dataDescriptorKept, [subject])
        }
        var expectedLocal = source.local
        var actualLocal = result.local
        // bit 3 is reported above as `dataDescriptorKept`, not twice
        expectedLocal.flags &= ~(0x8 | Self.deflateOptionBits)
        actualLocal.flags &= ~0x8
        expectedLocal.versionNeeded = max(expectedLocal.versionNeeded, Self.deflateVersionNeeded)
        expectedLocal.method = method
        for header in [\LocalHeader.crc32, \.compressedSize, \.uncompressedSize] {
            expectedLocal[keyPath: header] = 0
            actualLocal[keyPath: header] = 0
        }
        expectedLocal.extra = Self.withoutZip64(expectedLocal.extra)
        actualLocal.extra = Self.withoutZip64(actualLocal.extra)
        var expectedCentral = source.central
        var actualCentral = result.central
        expectedCentral.flags &= ~(0x8 | Self.deflateOptionBits)
        actualCentral.flags &= ~0x8
        expectedCentral.versionNeeded = max(expectedCentral.versionNeeded, Self.deflateVersionNeeded)
        expectedCentral.method = method
        for header in [\CentralHeader.crc32, \.compressedSize, \.uncompressedSize, \.localOffset] {
            expectedCentral[keyPath: header] = 0
            actualCentral[keyPath: header] = 0
        }
        expectedCentral.extra = Self.withoutZip64(expectedCentral.extra)
        actualCentral.extra = Self.withoutZip64(actualCentral.extra)
        // the local header keeps its length: it is written before the data (design 2.2, 3.1)
        if expectedLocal != actualLocal || source.local.extra.count != result.local.extra.count
            || expectedCentral != actualCentral
        {
            fail(check, .headerFieldsDiffer, [subject])
        }
    }

    /// The extra field without its ZIP64 block (0x0001); a malformed field is returned as it is.
    private static func withoutZip64(_ extra: [UInt8]) -> [UInt8] {
        var kept: [UInt8] = []
        var position = 0
        while position < extra.count {
            guard extra.count - position >= 4 else { return extra }
            let id = UInt16(extra[position]) | UInt16(extra[position + 1]) << 8
            let length = Int(UInt16(extra[position + 2]) | UInt16(extra[position + 3]) << 8)
            guard extra.count - position - 4 >= length else { return extra }
            if id != 0x0001 { kept += extra[position..<(position + 4 + length)] }
            position += 4 + length
        }
        return kept
    }

    // MARK: L1-6

    private func checkEdited(
        _ sourcePart: PartName, _ resultPart: PartName, edits: [XMLEdit], sourceReader: ZipPackage,
        resultReader: ZipPackage, limits: ReadLimits, subject: ObjectRef
    ) throws(L1ValidationError) {
        let spliceEdits = edits.map(\.spliceEdit)

        // (b) the bytes are the source's without the cuts
        let ranges: [SpliceRange]?
        if let stream = try? sourceReader.stream(sourcePart) {
            do throws(SpliceError) {
                ranges = try XMLSplice.locate(spliceEdits, in: stream, limits: limits)
            } catch {
                if error == .cancelled { throw .cancelled }
                ranges = nil
            }
        } else {
            ranges = nil
        }
        guard let ranges, let expected = try? sourceReader.stream(sourcePart) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        if let actual = try? resultReader.stream(resultPart) {
            switch Self.compare(SplicedSource(expected, ranges: ranges), actual) {
            case .same: break
            case .different: fail(.editedParts, .bytesDiffer, [subject])
            case .expectedFailed: fail(.editedParts, .sourceUnreadable, [subject])
            case .actualFailed: fail(.editedParts, .resultUnreadable, [subject])
            case .cancelled: throw .cancelled
            }
        } else {
            fail(.editedParts, .resultUnreadable, [subject])
        }

        // (c) no selector matches any more; those of a sheet are looked for in its model below
        try checkNoSelectorMatches(
            edits.filter { $0.modelPageSetupIds.isEmpty }.map(\.spliceEdit), in: resultPart, resultReader: resultReader,
            limits: limits, subject: subject)

        // (a), (d): it parses; its model is the source's minus what was removed; same root
        let expectedModel: XMLModel
        switch XMLModel.read(sourcePart, from: sourceReader, limits: limits) {
        case .success(let model): expectedModel = model
        case .failure:
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        let actualModel: XMLModel
        switch XMLModel.read(resultPart, from: resultReader, limits: limits) {
        case .success(let model): actualModel = model
        case .failure(.xml), .failure(.dtdForbidden):
            fail(.editedParts, .malformedXML, [subject])
            return
        case .failure:
            fail(.editedParts, .resultUnreadable, [subject])
            return
        }
        if expectedModel.root != actualModel.root || expectedModel.conformance != actualModel.conformance {
            fail(.editedParts, .rootChanged, [subject])
        }

        var removedRelationships = Set<[UInt8]>()
        var removedOverrides = Set<String>()
        var namedIds = Set<[UInt8]>()
        var pageSetupIds = Set<[UInt8]>()
        for edit in edits {
            switch edit.selector {
            case .relationship(let id): removedRelationships.insert(Array(id.utf8))
            case .contentTypeOverride(let part): removedOverrides.insert(part.asciiLowercased)
            case .pageSetup(let ids): namedIds.formUnion(ids.map { Array($0.utf8) })
            }
            pageSetupIds.formUnion(edit.modelPageSetupIds)
        }
        if sourcePart.relationshipsSource != nil {
            let expected = expectedModel.relationships.filter { element in
                !(element.first.flatMap { $0 }.map(removedRelationships.contains) ?? false)
            }
            if expected != actualModel.relationships { fail(.editedParts, .modelDiffers, [subject]) }
        } else if sourcePart.asciiLowercased == PartName.contentTypes.asciiLowercased {
            let expected = expectedModel.overrides.filter { element in
                let name = element.first.flatMap { $0 }.map { PartName(rawValue: String(decoding: $0, as: UTF8.self)) }
                return !(name.map { removedOverrides.contains($0.asciiLowercased) } ?? false)
            }
            if expected != actualModel.overrides || expectedModel.defaults != actualModel.defaults {
                fail(.editedParts, .modelDiffers, [subject])
            }
        } else {
            namedRelationships[resultPart.asciiLowercased] = actualModel.references
            if !actualModel.pageSetupIds.isDisjoint(with: pageSetupIds) {
                fail(.editedParts, .selectorStillMatches, [subject])
            }
            // a sheet: no reference may name a relationship the plan removed (META-001, 11.5)
            let removed = namedIds.union(removedRelationshipIds(of: sourcePart))
            if !actualModel.references.isDisjoint(with: removed) {
                fail(.editedParts, .removedIdReferenced, [subject])
            }
        }
    }

    private func checkNoSelectorMatches(
        _ edits: [SpliceEdit], in resultPart: PartName, resultReader: ZipPackage, limits: ReadLimits,
        subject: ObjectRef
    ) throws(L1ValidationError) {
        guard !edits.isEmpty else { return }
        guard let actual = try? resultReader.stream(resultPart) else {
            fail(.editedParts, .resultUnreadable, [subject])
            return
        }
        let none = edits.map { SpliceEdit(selector: $0.selector, removal: $0.removal, expectedMatches: 0) }
        do throws(SpliceError) {
            _ = try XMLSplice.locate(none, in: actual, limits: limits)
        } catch {
            switch error {
            case .cancelled: throw .cancelled
            case .matchCount: fail(.editedParts, .selectorStillMatches, [subject])
            case .read(.xml), .read(.dtdForbidden), .unsupportedEncoding:
                fail(.editedParts, .malformedXML, [subject])
            case .read: fail(.editedParts, .resultUnreadable, [subject])
            case .desync, .overlap: fail(.editedParts, .lexerDesync, [subject])
            }
        }
    }

    /// Ids of the relationships the plan cuts from the `.rels` of a part.
    private func removedRelationshipIds(of part: PartName) -> Set<[UInt8]> {
        guard case .edit(let edits)? = actions[part.relationshipsPart.asciiLowercased] else { return [] }
        var ids: Set<[UInt8]> = []
        for edit in edits {
            if case .relationship(let id) = edit.selector { ids.insert(Array(id.utf8)) }
        }
        return ids
    }

    // MARK: L1-6, a sheet changed by rule (ADR-0012)

    /// The result is the source with the patches `SheetCutter` makes of the rule, byte for byte: the plan is
    /// applied again and both streams are compared chunk by chunk, so no sheet is held in memory. Whether the
    /// rule itself keeps what the user sees is for L2. A sheet that also loses a relationship or an element by
    /// selector (META-001) is checked like any other such sheet on top of that.
    func checkSheet(
        _ sourcePart: PartName, _ resultPart: PartName, edit: SheetEdit, sourceReader: ZipPackage,
        resultReader: ZipPackage, limits: ReadLimits, subject: ObjectRef
    ) throws(L1ValidationError) {
        guard let located = try? sourceReader.stream(sourcePart) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        let patches: SplicePatchList
        do throws(SheetCutError) {
            patches = try SheetCutter.locate(edit, in: located, limits: limits).patches
        } catch {
            switch error {
            case .splice(.cancelled): throw .cancelled
            case .splice: fail(.editedParts, .sourceUnreadable, [subject])
            // the source does not give what the plan says it would
            case .countsDiffer, .unexpectedMarkup, .tooManyPatches, .tooManyRules, .invalidEdit:
                fail(.editedParts, .modelDiffers, [subject])
            }
            return
        }
        guard
            try checkPatched(
                sourcePart, resultPart, patches: patches, sourceReader: sourceReader, resultReader: resultReader,
                subject: subject)
        else { return }

        let relationships = removedRelationshipIds(of: sourcePart)
        guard !edit.elements.isEmpty || !relationships.isEmpty else { return }
        // the selectors of a sheet and the references to what is gone, in one reading
        try checkNoSelectorMatches(
            edit.elements.filter { $0.modelPageSetupIds.isEmpty }.map(\.spliceEdit), in: resultPart,
            resultReader: resultReader, limits: limits, subject: subject)
        var removed = relationships
        var pageSetupIds = Set<[UInt8]>()
        for element in edit.elements {
            if case .pageSetup(let ids) = element.selector { removed.formUnion(ids.map { Array($0.utf8) }) }
            pageSetupIds.formUnion(element.modelPageSetupIds)
        }
        switch XMLModel.read(resultPart, from: resultReader, limits: limits) {
        case .success(let model):
            namedRelationships[resultPart.asciiLowercased] = model.references
            if !model.pageSetupIds.isDisjoint(with: pageSetupIds) {
                fail(.editedParts, .selectorStillMatches, [subject])
            }
            if !model.references.isDisjoint(with: removed) {
                fail(.editedParts, .removedIdReferenced, [subject])
            }
        case .failure(.xml), .failure(.dtdForbidden): fail(.editedParts, .malformedXML, [subject])
        case .failure: fail(.editedParts, .resultUnreadable, [subject])
        }
        try checkCancellation()
    }

    /// The result is the source with `patches`, compared chunk by chunk. False: one of the two is not there to read.
    private func checkPatched(
        _ sourcePart: PartName, _ resultPart: PartName, patches: SplicePatchList, sourceReader: ZipPackage,
        resultReader: ZipPackage, subject: ObjectRef
    ) throws(L1ValidationError) -> Bool {
        guard let source = try? sourceReader.stream(sourcePart) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return false
        }
        guard let actual = try? resultReader.stream(resultPart) else {
            fail(.editedParts, .resultUnreadable, [subject])
            return false
        }
        let expected = PatchedSource(source, patches: patches)
        switch Self.compare(expected, actual) {
        case .same: break
        case .different: fail(.editedParts, .bytesDiffer, [subject])
        case .expectedFailed:
            fail(.editedParts, expected.spliceFailure == nil ? .sourceUnreadable : .lexerDesync, [subject])
        case .actualFailed: fail(.editedParts, .resultUnreadable, [subject])
        case .cancelled: throw .cancelled
        }
        return true
    }

    // MARK: L1-6, another part with formulas (ADR-0013)

    /// The bytes as for a sheet: the source with the patches `FormulaPartCutter` makes of the plan. The cutter wrote
    /// the copy too, so what it cuts by position is counted once more by a reading that knows no patches: the names
    /// and links of the result are those of the source without the positions of the plan, in order. Whether a new
    /// number leads to the same workbook, and whether a name was in use, is for L2.
    private func checkFormulaPart(
        _ sourcePart: PartName, _ resultPart: PartName, edit: FormulaPartEdit, sourceReader: ZipPackage,
        resultReader: ZipPackage, limits: ReadLimits, subject: ObjectRef
    ) throws(L1ValidationError) {
        guard let located = try? sourceReader.stream(sourcePart) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        let patches: SplicePatchList
        do throws(FormulaPartCutError) {
            patches = try FormulaPartCutter.locate(edit, in: located, limits: limits).patches
        } catch {
            switch error {
            case .splice(.cancelled): throw .cancelled
            case .splice(.read): fail(.editedParts, .sourceUnreadable, [subject])
            // the source does not give what the plan says it would
            case .splice, .countsDiffer, .unexpectedMarkup, .numberInUnknownPlace, .tooManyPatches, .invalidEdit:
                fail(.editedParts, .modelDiffers, [subject])
            }
            return
        }
        guard
            try checkPatched(
                sourcePart, resultPart, patches: patches, sourceReader: sourceReader, resultReader: resultReader,
                subject: subject)
        else { return }

        // digits alone: nothing is gone that the bytes would not show
        guard !edit.elements.isEmpty || edit.names != nil || edit.links != nil else { return }
        try checkNoSelectorMatches(
            edit.elements.filter { $0.modelPageSetupIds.isEmpty }.map(\.spliceEdit), in: resultPart,
            resultReader: resultReader, limits: limits, subject: subject)
        guard case .success(let before) = XMLModel.read(sourcePart, from: sourceReader, limits: limits) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        try checkCancellation()
        let after: XMLModel
        switch XMLModel.read(resultPart, from: resultReader, limits: limits) {
        case .success(let model): after = model
        case .failure(.xml), .failure(.dtdForbidden):
            fail(.editedParts, .malformedXML, [subject])
            return
        case .failure:
            fail(.editedParts, .resultUnreadable, [subject])
            return
        }
        try checkCancellation()
        if before.root != after.root || before.conformance != after.conformance {
            fail(.editedParts, .rootChanged, [subject])
        }
        let names = Self.split(before.names, by: edit.names)
        let links = Self.split(before.links, by: edit.links)
        if names?.kept != after.names || links?.kept != after.links {
            fail(.editedParts, .modelDiffers, [subject])
        }
        if let cut = links?.cut, !cut.isEmpty { cutLinks[sourcePart] = Set(cut) }

        namedRelationships[resultPart.asciiLowercased] = after.references
        var removed = removedRelationshipIds(of: sourcePart)
        var pageSetupIds = Set<[UInt8]>()
        for element in edit.elements {
            if case .pageSetup(let ids) = element.selector { removed.formUnion(ids.map { Array($0.utf8) }) }
            pageSetupIds.formUnion(element.modelPageSetupIds)
        }
        if !after.pageSetupIds.isDisjoint(with: pageSetupIds) {
            fail(.editedParts, .selectorStillMatches, [subject])
        }
        if !after.references.isDisjoint(with: removed) { fail(.editedParts, .removedIdReferenced, [subject]) }
    }

    // MARK: L1-6, the styles (ADR-0014)

    /// The bytes as above: the source with the patches `StyleSheetCutter` makes of the plan. The cutter wrote the copy
    /// too, so the edit is worked out once more without it: the source is read as the plan leaves it, the copy as it
    /// is, and both must say the same, in the lists and everywhere else. Whether a style was in use is for L2.
    private func checkStyles(
        _ sourcePart: PartName, _ resultPart: PartName, edit: StyleSheetEdit, sourceReader: ZipPackage,
        resultReader: ZipPackage, limits: ReadLimits, subject: ObjectRef
    ) throws(L1ValidationError) {
        guard let located = try? sourceReader.stream(sourcePart) else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        let patches: SplicePatchList
        do throws(StyleSheetCutError) {
            patches = try StyleSheetCutter.locate(edit, in: located, limits: limits).patches
        } catch {
            switch error {
            case .splice(.cancelled): throw .cancelled
            case .splice(.read): fail(.editedParts, .sourceUnreadable, [subject])
            // the source does not give what the plan says it would
            case .splice, .countsDiffer, .unexpectedMarkup, .invalidNumber, .sampleInUse, .tooManyPatches, .invalidEdit:
                fail(.editedParts, .modelDiffers, [subject])
            }
            return
        }
        guard
            try checkPatched(
                sourcePart, resultPart, patches: patches, sourceReader: sourceReader, resultReader: resultReader,
                subject: subject)
        else { return }

        let before = StyleReading.read(sourcePart, from: sourceReader, applying: edit, limits: limits)
        try checkCancellation()
        let after = StyleReading.read(resultPart, from: resultReader, applying: nil, limits: limits)
        try checkCancellation()
        guard case .success(let expected) = before else {
            fail(.editedParts, .sourceUnreadable, [subject])
            return
        }
        switch after {
        case .success(let found):
            if expected.root != found.root || expected.conformance != found.conformance {
                fail(.editedParts, .rootChanged, [subject])
            }
            if !expected.isSound || !found.isSound || expected.digest != found.digest {
                fail(.editedParts, .modelDiffers, [subject])
            }
        case .failure(.xml), .failure(.dtdForbidden): fail(.editedParts, .malformedXML, [subject])
        case .failure: fail(.editedParts, .resultUnreadable, [subject])
        }
    }

    /// nil: the list is not as long as the plan says, or a position is outside it.
    private static func split<Item>(_ items: [Item], by cut: IndexedCut?) -> (kept: [Item], cut: [Item])? {
        guard let cut else { return (items, []) }
        let positions = Set(cut.indices.map(Int.init))
        guard items.count == cut.total, positions.allSatisfy({ $0 < items.count }) else { return nil }
        var parts: (kept: [Item], cut: [Item]) = ([], [])
        for (position, item) in items.enumerated() {
            if positions.contains(position) { parts.cut.append(item) } else { parts.kept.append(item) }
        }
        return parts
    }

    private enum Agreement { case same, different, expectedFailed, actualFailed, cancelled }

    /// Streams both sources and compares them chunk by chunk.
    private static func compare(_ expected: some ByteSource, _ actual: some ByteSource) -> Agreement {
        let size = 64 << 10
        var left = [UInt8](repeating: 0, count: size)
        var right = [UInt8](repeating: 0, count: size)
        while true {
            if Task.isCancelled { return .cancelled }
            guard let count = try? pull(expected, into: &left, count: size) else { return .expectedFailed }
            guard let got = try? pull(actual, into: &right, count: count == 0 ? 1 : count) else { return .actualFailed }
            if count == 0 { return got == 0 ? .same : .different }
            if got != count || left[..<count] != right[..<count] { return .different }
        }
    }

    /// Up to `count` bytes, fewer only at the end of the source.
    private static func pull(
        _ source: some ByteSource, into buffer: inout [UInt8], count: Int
    ) throws(PartReadError) -> Int {
        var filled = 0
        while filled < count {
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(
                        try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled..<count])))
                } catch {
                    outcome = .failure(error)
                }
            }
            let got = try outcome.get()
            if got == 0 { break }
            filled += got
        }
        return filled
    }

    // MARK: L1-2

    private func checkCRC(_ reader: ZipPackage, index: PackageIndex) throws(L1ValidationError) {
        let budget = DecompressionBudget(limit: SourceIntegrity.budgetBytes)
        for position in index.entries.indices {
            guard let part = index.entries[position].part else { continue }
            try checkCancellation()
            do throws(PartReadError) {
                try reader.verify(entryAt: position, budget: budget)
                partsChecked += 1
            } catch {
                let reason: L1Reason =
                    switch error {
                    case .crcMismatch: .crcMismatch
                    case .sizeMismatch: .sizeMismatch
                    case .inflate: .inflate
                    case .io: .ioError
                    case .limitExceeded, .missing, .xml, .dtdForbidden: .unverified
                    }
                fail(.partCRC, reason, [.part(part)])
            }
        }
    }

    // MARK: L1-7

    /// "/[trash]/HHHH.dat", which needs no content type. Not `PartName.isTrashItem`: the plan was made by that one, and
    /// a mistake in it must not pass here too.
    private static func isLeftover(_ part: PartName) -> Bool {
        let pieces = part.rawValue.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0].isEmpty, pieces[1].lowercased() == "[trash]" else { return false }
        let file = pieces[2].split(separator: ".", omittingEmptySubsequences: false)
        return file.count == 2 && file[1].lowercased() == "dat" && file[0].utf8.count == 4
            && file[0].unicodeScalars.allSatisfy { "0123456789abcdefABCDEF".unicodeScalars.contains($0) }
    }

    /// The bytes of such an item: four times FF, then zeros or nothing.
    private static func isCleaned(_ part: PartName, in package: ZipPackage, limits: ReadLimits) -> Bool {
        guard let bytes = try? package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes), bytes.count >= 4
        else { return false }
        return bytes.indices.allSatisfy { bytes[$0] == ($0 < 4 ? 0xFF : 0) }
    }

    /// The file names that the relationships of a package lead to, folded; nil: some of them cannot be read. The whole
    /// path is not resolved: a name that something else has too only makes the check stricter. Read here, and not taken
    /// from the graph, for the same reason as `isLeftover`.
    private static func linkedFiles(_ package: ZipPackage, limits: ReadLimits) -> Set<String>? {
        var found: Set<String> = []
        for part in package.index.entries.compactMap(\.part) where part.asciiLowercased.hasSuffix(".rels") {
            guard case .success(let model) = XMLModel.read(part, from: package, limits: limits) else { return nil }
            for relationship in model.relationships {
                guard let target = relationship[2] else { continue }
                let path = unescaped(target).prefix { $0 != UInt8(ascii: "#") && $0 != UInt8(ascii: "?") }
                let file = path.split(omittingEmptySubsequences: true) {
                    $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\")
                }.last
                if let file { found.insert(String(decoding: file, as: UTF8.self).lowercased()) }
            }
        }
        return found
    }

    /// `%5B` is `[`.
    static func unescaped(_ text: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var index = 0
        while index < text.count {
            if text[index] == UInt8(ascii: "%"), index + 2 < text.count,
                let byte = UInt8(String(decoding: text[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
            {
                result.append(byte)
                index += 3
            } else {
                result.append(text[index])
                index += 1
            }
        }
        return result
    }

    private func checkOPC(
        _ preflight: PreflightResult, sourceGraph: PackageGraph, result: ZipPackage, source: ZipPackage,
        limits: ReadLimits
    ) {
        guard let graph = preflight.context?.graph else {
            fail(.opcIntegrity, .graphUnavailable)
            return
        }
        var untyped = graph.partsWithoutContentType
        if untyped.contains(where: Self.isLeftover) {
            let linked = [result, source].map { Self.linkedFiles($0, limits: limits) }
            untyped.removeAll { part in
                let file = part.rawValue.split(separator: "/").last?.lowercased() ?? ""
                return Self.isLeftover(part) && Self.isCleaned(part, in: result, limits: limits)
                    && linked.allSatisfy { $0.map { !$0.contains(file) } ?? false }
            }
        }
        if !untyped.isEmpty { fail(.opcIntegrity, .partWithoutContentType, untyped.map { .part($0) }) }
        let broken = graph.brokenRelationships.compactMap { relationship -> ObjectRef? in
            if case .missingPart(let target) = relationship.target { .part(target) } else { nil }
        }
        if !broken.isEmpty { fail(.opcIntegrity, .brokenRelationship, broken) }
        // an Override of a part the result does not hold, and the source did not already carry
        let danglingBefore = Set(
            sourceGraph.contentTypes.overridesWithoutPart.map { PartName(rawValue: $0).asciiLowercased })
        let dangling = graph.contentTypes.overridesWithoutPart.map { PartName(rawValue: $0) }
            .filter { !danglingBefore.contains($0.asciiLowercased) }
        if !dangling.isEmpty { fail(.opcIntegrity, .overrideWithoutPart, dangling.map { .part($0) }) }
        let known = Set(sourceGraph.orphans.map(\.asciiLowercased))
        let new = graph.orphans.filter { !known.contains($0.asciiLowercased) }
        if !new.isEmpty { fail(.opcIntegrity, .newOrphan, new.map { .part($0) }) }
    }
}

// MARK: - Model of an edited part (L1-6 d)

/// What L1 compares in an edited part, values as bytes: `String` equality would accept canonically
/// equivalent spellings.
struct XMLModel {
    var root: XMLName?
    var conformance: Conformance?
    /// `Relationship` children of the root: Id, Type, Target, TargetMode.
    var relationships: [[[UInt8]?]] = []
    /// `Default` children: Extension, ContentType.
    var defaults: [[[UInt8]?]] = []
    /// `Override` children: PartName, ContentType.
    var overrides: [[[UInt8]?]] = []
    /// Values of all attributes in the relationships namespace (`r:id`, `r:embed`, `r:href`, …) anywhere in the part.
    var references: Set<[UInt8]> = []
    /// `r:id` of every `pageSetup` of SpreadsheetML: what `SpliceSelector.pageSetup` matches.
    var pageSetupIds: Set<[UInt8]> = []
    /// `definedName` elements in order: a hash of the attributes and the body, with the digits after a "[" left out,
    /// since they may change.
    var names: [Int] = []
    /// `r:id` of the `externalReference` elements in order; empty if there is none.
    var links: [[UInt8]] = []

    static func read(_ part: PartName, from package: ZipPackage, limits: ReadLimits) -> Result<XMLModel, PartReadError>
    {
        do throws(PartReadError) {
            let handler = XMLModelHandler()
            let summary = try XMLReader(vocabulary: XMLModelHandler.vocabulary, limits: limits)
                .parse(try package.stream(part), handler: handler)
            var model = handler.model
            model.root = summary.rootName
            model.conformance = summary.rootConformance
            return .success(model)
        } catch {
            return .failure(error)
        }
    }
}

private final class XMLModelHandler: XMLEventHandler {
    private static let relationshipElement = XMLName(.packageRelationships, "Relationship")
    private static let defaultElement = XMLName(.contentTypes, "Default")
    private static let overrideElement = XMLName(.contentTypes, "Override")
    private static let pageSetupElement = XMLName(.spreadsheetML, "pageSetup")
    private static let definedNameElement = XMLName(.spreadsheetML, "definedName")
    private static let externalReferenceElement = XMLName(.spreadsheetML, "externalReference")
    private static let referenceAttribute = XMLName(.officeRelationships, "id")
    private static let relationshipAttributes = ["Id", "Type", "Target", "TargetMode"].map { XMLName(nil, $0) }
    private static let defaultAttributes = ["Extension", "ContentType"].map { XMLName(nil, $0) }
    private static let overrideAttributes = ["PartName", "ContentType"].map { XMLName(nil, $0) }
    static let vocabulary = XMLVocabulary(
        [
            relationshipElement, defaultElement, overrideElement, pageSetupElement, definedNameElement,
            externalReferenceElement, referenceAttribute,
        ]
            + relationshipAttributes + defaultAttributes
            + overrideAttributes)

    private let relationshipID = vocabulary.id(of: relationshipElement)
    private let defaultID = vocabulary.id(of: defaultElement)
    private let overrideID = vocabulary.id(of: overrideElement)
    private let pageSetupID = vocabulary.id(of: pageSetupElement)
    private let definedNameID = vocabulary.id(of: definedNameElement)
    private let externalReferenceID = vocabulary.id(of: externalReferenceElement)
    private let referenceAttributeID = vocabulary.id(of: referenceAttribute)
    private let relationshipAttributeIDs = relationshipAttributes.compactMap { vocabulary.id(of: $0) }
    private let defaultAttributeIDs = defaultAttributes.compactMap { vocabulary.id(of: $0) }
    private let overrideAttributeIDs = overrideAttributes.compactMap { vocabulary.id(of: $0) }

    private(set) var model = XMLModel()
    /// Of the open `definedName`.
    private var nameHash: Hasher?

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        // every attribute of the relationships namespace, under any local name (not a list of known names)
        for (_, value) in element.attributes(in: .officeRelationships) { model.references.insert(Array(value.utf8)) }
        guard let name = element.name else { return .proceed }
        if name == pageSetupID, let id = referenceAttributeID.flatMap({ element.attribute($0) }) {
            model.pageSetupIds.insert(Array(id.utf8))
        }
        if name == externalReferenceID {
            let id = referenceAttributeID.flatMap { element.attribute($0) }
            model.links.append(id.map { Array($0.utf8) } ?? [])
        }
        if name == definedNameID, nameHash == nil {
            var hash = Hasher()
            element.forEachAttribute { _, namespace, value in
                hash.combine(namespace)
                hash.combine(Array(value.utf8))
            }
            nameHash = hash
            return .collectText
        }
        guard element.depth == 1 else { return .proceed }
        if name == relationshipID {
            model.relationships.append(Self.values(element, relationshipAttributeIDs))
        } else if name == defaultID {
            model.defaults.append(Self.values(element, defaultAttributeIDs))
        } else if name == overrideID {
            model.overrides.append(Self.values(element, overrideAttributeIDs))
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        guard name == definedNameID else { return .proceed }
        var isNumber = false
        var body: [UInt8] = []
        body.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if isNumber, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { continue }
            isNumber = byte == UInt8(ascii: "[")
            body.append(byte)
        }
        nameHash?.combine(body)
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if name == definedNameID, let hash = nameHash {
            model.names.append(hash.finalize())
            nameHash = nil
        }
        return .proceed
    }

    private static func values(_ element: borrowing XMLStartElement, _ ids: [XMLNameID]) -> [[UInt8]?] {
        ids.map { id in element.attribute(id).map { Array($0.utf8) } }
    }
}

// MARK: - The styles, read without patches (L1-6)

/// What `xl/styles.xml` says, with or without a plan applied to it.
private struct StyleReading {
    var root: XMLName?
    var conformance: Conformance?
    /// Of every element, attribute value and text that is left.
    let digest: SHA256Digest
    /// The lists are as long as the plan says, and every number is one and leads to a sample.
    let isSound: Bool

    /// `edit`: read the part as this plan leaves it; nil: as it is.
    static func read(
        _ part: PartName, from package: ZipPackage, applying edit: StyleSheetEdit?, limits: ReadLimits
    ) -> Result<StyleReading, PartReadError> {
        do throws(PartReadError) {
            let handler = StyleReadingHandler(edit)
            let summary = try XMLReader(vocabulary: StyleReadingHandler.vocabulary, limits: limits)
                .parse(try package.stream(part), handler: handler)
            return .success(
                StyleReading(
                    root: summary.rootName, conformance: summary.rootConformance, digest: handler.finish(),
                    isSound: handler.isSound))
        } catch {
            return .failure(error)
        }
    }
}

private final class StyleReadingHandler: XMLEventHandler {
    private static let samplesElement = XMLName(.spreadsheetML, "cellStyleXfs")
    private static let formatsElement = XMLName(.spreadsheetML, "cellXfs")
    private static let namesElement = XMLName(.spreadsheetML, "cellStyles")
    private static let numberAttribute = XMLName(nil, "xfId")
    private static let countAttribute = XMLName(nil, "count")
    static let vocabulary = XMLVocabulary(
        [
            samplesElement, formatsElement, namesElement, numberAttribute, countAttribute,
        ] + plainAttributes + plainElements)
    /// All a sample that goes may hold: how a cell looks, in the words of the standard. An extension is not ours to
    /// take out.
    private static let plainElements = ["xf", "alignment", "protection"].map { XMLName(.spreadsheetML, $0) }
    private static let plainAttributes = [
        "numFmtId", "fontId", "fillId", "borderId", "applyNumberFormat", "applyFont", "applyFill", "applyBorder",
        "applyAlignment", "applyProtection", "quotePrefix", "pivotButton", "horizontal", "vertical", "textRotation",
        "wrapText", "indent", "relativeIndent", "justifyLastLine", "shrinkToFit", "readingOrder", "locked", "hidden",
    ].map { XMLName(nil, $0) }

    private let samplesID = vocabulary.id(of: samplesElement)
    private let formatsID = vocabulary.id(of: formatsElement)
    private let namesID = vocabulary.id(of: namesElement)
    private let numberID = vocabulary.id(of: numberAttribute)
    private let countID = vocabulary.id(of: countAttribute)

    private let plainElementIDs = Set(plainElements.compactMap { vocabulary.id(of: $0) })
    private let plainAttributeIDs = Set(plainAttributes.compactMap { vocabulary.id(of: $0) })

    private let isApplied: Bool
    private let goneNames: IndexedCut?
    private let goneSamples: IndexedCut?
    /// Only where a sample that goes hands its formats over; every other new number is worked out here.
    private let heirs: [UInt32: UInt32]

    private var hash = SHA256()
    /// The open list, and how many entries of each list there were.
    private var list: XMLNameID?
    private var samples = 0
    private var names = 0
    private var cutSamples = 0
    private var cutNames = 0
    /// The entry the reading is in goes: nothing in it is said.
    private var isGone = false
    private var highest: UInt32 = 0
    private var isValid = true

    init(_ edit: StyleSheetEdit?) {
        isApplied = edit != nil
        goneNames = edit?.names
        goneSamples = edit?.samples
        heirs = Dictionary(
            (edit?.sampleMoves?.moves ?? []).filter(\.isMerge).map { ($0.old, $0.new) },
            uniquingKeysWith: { first, _ in first })
    }

    var isSound: Bool {
        guard isValid, Int(highest) < samples - cutSamples else { return false }
        func agrees(_ cut: IndexedCut?, _ found: Int, _ gone: Int) -> Bool {
            cut.map { $0.total == found && $0.indices.count == gone } ?? true
        }
        return agrees(goneSamples, samples, cutSamples) && agrees(goneNames, names, cutNames)
    }

    func finish() -> SHA256Digest { hash.finalize() }

    // MARK: events

    var wantsTextRuns: Bool { true }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if isGone {
            if value.contains(where: { !$0.isWhitespace }) { isValid = false }
            return .proceed
        }
        // no mark and no length: where an entry went, two texts become one
        hash.update(data: Array(value.utf8))
        return .proceed
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 1 { list = element.name }
        let isEntry = element.depth == 2 && list != nil
        if isEntry {
            if list == samplesID {
                isGone = Self.contains(goneSamples, samples)
                samples += 1
                if isGone { cutSamples += 1 }
            } else if list == namesID {
                isGone = Self.contains(goneNames, names)
                names += 1
                if isGone { cutNames += 1 }
            }
        }
        guard !isGone else {
            if list == samplesID { checkPlain(element) }
            return .proceed
        }
        mark(1, element.depth, element.name)
        let isNumbered = isEntry && (list == formatsID || list == namesID)
        let isList = element.depth == 1 && (list == samplesID || list == namesID)
        element.forEachAttribute { name, namespace, value in
            var value = value
            if isNumbered, let name, name == numberID {
                value = newNumber(value)
            } else if isList, isApplied, let name, name == countID {
                value = newCount(value)
            }
            mark(2, value.utf8.count, name)
            hash.update(data: Array(Self.label(namespace).utf8))
            hash.update(data: Array(value.utf8))
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if isGone {
            if depth == 2 { isGone = false }
            return .proceed
        }
        mark(3, depth, name)
        if depth == 1 { list = nil }
        return .proceed
    }

    private func checkPlain(_ element: borrowing XMLStartElement) {
        if !(element.name.map(plainElementIDs.contains) ?? false) { isValid = false }
        element.forEachAttribute { name, _, _ in
            if !(name.map(plainAttributeIDs.contains) ?? false) { isValid = false }
        }
    }

    // MARK: the plan

    /// The sample a name or a format is on when the plan is done: counted, not taken from the plan.
    private func newNumber(_ value: String) -> String {
        guard value.utf8.count <= 10, !value.isEmpty, value.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            let old = UInt32(value)
        else {
            isValid = false
            return value
        }
        var new = old
        if let gone = goneSamples?.indices {
            var low = 0
            var high = gone.count
            while low < high {
                let middle = (low + high) / 2
                if gone[middle] < old { low = middle + 1 } else { high = middle }
            }
            if low < gone.count, gone[low] == old {
                guard let heir = heirs[old] else {
                    isValid = false
                    return value
                }
                new = heir
            } else {
                new = old - UInt32(low)
            }
        }
        highest = max(highest, new)
        return String(new)
    }

    /// The `count` of a list the plan cuts from is the number of what is left, whatever it was.
    private func newCount(_ value: String) -> String {
        guard let cut = list == samplesID ? goneSamples : goneNames else { return value }
        return String(cut.total - cut.indices.count)
    }

    private static func contains(_ cut: IndexedCut?, _ position: Int) -> Bool {
        guard let cut else { return false }
        var low = 0
        var high = cut.indices.count
        while low < high {
            let middle = (low + high) / 2
            if Int(cut.indices[middle]) < position { low = middle + 1 } else { high = middle }
        }
        return low < cut.indices.count && Int(cut.indices[low]) == position
    }

    /// An unknown namespace has a number by its first use, which may have been in an entry that is gone.
    private static func label(_ namespace: XMLNamespace?) -> String {
        switch namespace {
        case nil: ""
        case .other?: "other"
        case let known?: "\(known)"
        }
    }

    /// Tells an element, an attribute and an end apart; no text of a part begins with a zero byte.
    private func mark(_ kind: UInt8, _ number: Int, _ name: XMLNameID?) {
        var bytes: [UInt8] = [0, kind]
        withUnsafeBytes(of: Int64(number).littleEndian) { bytes += $0 }
        withUnsafeBytes(of: (name?.rawValue ?? -1).littleEndian) { bytes += $0 }
        hash.update(data: bytes)
    }
}

// MARK: - Core's edit in the words of the format layer

extension XMLEdit {
    /// One to one (ADR-0010 §2; `SpliceEdit` of `XMLSplice`). Execution maps the same way.
    var spliceEdit: SpliceEdit {
        SpliceEdit(selector: selector.spliceSelector, removal: removal.spliceRemoval, expectedMatches: expectedMatches)
    }
}

extension XMLEdit {
    /// Ids that no `pageSetup` may carry after this edit, if the model of the part can tell: the edit cuts the element
    /// or its `r:id`. Empty for any other edit, whose selector is looked for in the part itself.
    fileprivate var modelPageSetupIds: Set<[UInt8]> {
        guard case .pageSetup(let ids) = selector else { return [] }
        switch removal {
        case .attribute(let name) where name != XMLName(.officeRelationships, "id"): return []
        case .attribute, .element: return Set(ids.map { Array($0.utf8) })
        }
    }
}

extension ElementSelector {
    var spliceSelector: SpliceSelector {
        switch self {
        case .relationship(let id): .relationship(id: id)
        case .contentTypeOverride(let part): .contentTypeOverride(part: part)
        case .pageSetup(let ids): .pageSetup(relationshipIds: ids)
        }
    }
}

extension Removal {
    var spliceRemoval: SpliceRemoval {
        switch self {
        case .element: .element
        case .attribute(let name): .attribute(name)
        }
    }
}
