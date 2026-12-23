/// `r(orig)` of the parts that were edited and that PKG-001 also asked for: what our codec makes of the unchanged
/// content, by `asciiLowercased` part name (design 2.2, 6.2). `Attribution` divides the saving of such a part with it;
/// the copy does not depend on it. So it is taken from the dry run if that has measured it, and otherwise compressed
/// beside the checks, one part at a time: at most one more part in memory, and none of the write is there any more.
struct OriginalSizes: Sendable {
    /// The parts compressed here, in the order of the plan.
    let compressed: [PartName]
    private let known: [String: Int64]
    private let task: Task<Result<[String: Int64], ExecutionError>, Never>?

    /// - Parameters:
    ///   - known: figures of the dry run for `recompressIfSmaller`, by `asciiLowercased` part name.
    ///   - readLimits: as the write reads the source.
    ///   - bufferLimit: as in the write, so that both use the same codec.
    init(
        plan: ExecutionPlan, known figures: [String: PartFigure], package: ZipPackage, readLimits: ReadLimits,
        xmlLimits: ReadLimits, writer: ZipWriter, bufferLimit: Int64
    ) {
        var known: [String: Int64] = [:]
        var missing: [PlannedChange] = []
        for change in plan.changes where change.isMeasuredTwice {
            if let figure = figures[change.part.asciiLowercased] {
                known[change.part.asciiLowercased] = writer.recompressedSize(
                    of: change.part, compressed: figure.compressed, uncompressed: figure.uncompressed)
            } else {
                missing.append(PlannedChange(part: change.part, action: .recompressIfSmaller, contributions: []))
            }
        }
        self.known = known
        compressed = missing.map(\.part)
        guard !missing.isEmpty else {
            task = nil
            return
        }
        let measuring = ExecutionPlan(selected: [], changes: missing, scope: .none, requiredConfirmations: [])
        task = Task { @Sendable in
            do throws(ExecutionError) {
                let reader = ZipPackage(
                    file: package.file, index: package.index, limits: readLimits,
                    budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
                return .success(
                    try await Self.measure(
                        measuring, reader: reader, xmlLimits: xmlLimits, writer: writer, bufferLimit: bufferLimit))
            } catch {
                return .failure(error)
            }
        }
    }

    /// Waits for what is still being compressed.
    func sizes() async throws(ExecutionError) -> [String: Int64] {
        guard let task else { return known }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return known.merging(try result.get()) { $1 }
    }

    func cancel() { task?.cancel() }

    private static func measure(
        _ plan: ExecutionPlan, reader: ZipPackage, xmlLimits: ReadLimits, writer: ZipWriter,
        bufferLimit: Int64
    ) async throws(ExecutionError) -> [String: Int64] {
        let transformer = try PartTransformer(
            plan: plan, package: reader, xmlLimits: xmlLimits, writer: writer, window: 1,
            bufferLimit: bufferLimit)
        defer { transformer.cancelAll() }
        let byEntry = PartTransformer.byEntry(plan.changes, writer)
        var sizes: [String: Int64] = [:]
        do {
            for entry in reader.index.physicalOrder {
                guard case .replace? = transformer.actions[entry],
                    let change = byEntry[entry]
                else { continue }
                if Task.isCancelled { throw ExecutionError.cancelled }
                let size: (compressed: Int64, uncompressed: UInt64)
                switch try await transformer.replacement(entry) {
                case .compressed(let bytes, _, let uncompressed): size = (Int64(bytes.count), uncompressed)
                case .stream(let produce):
                    let counter = CountingSink()
                    let summary = try produce(counter)
                    size = (counter.bytesWritten, summary.uncompressedSize)
                }
                sizes[change.part.asciiLowercased] = writer.recompressedSize(
                    of: change.part, compressed: size.compressed, uncompressed: size.uncompressed)
            }
        } catch {
            throw DryRun.map(error)
        }
        return sizes
    }
}
