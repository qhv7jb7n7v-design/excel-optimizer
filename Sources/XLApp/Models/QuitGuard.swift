import Foundation

/// The end of the program while a copy is being written (review 0.3, M-8): quitting must not leave the
/// temporary file of the writer behind. The program asks the user, stops the writes, waits until they have
/// cleaned up after themselves and only then quits. The original file and a copy that was finished before
/// are not touched by any of it. The same for a repair, whose corrected file stays on the disk until the copy is
/// saved: a repair that is running is asked about, a file that only waits is removed without a question.
@MainActor
public final class QuitGuard {
    public static let shared = QuitGuard()

    private struct Weak {
        weak var model: OptimizationModel?
    }

    private struct WeakRepair {
        weak var model: ContentModel?
    }

    private var models: [Weak] = []
    private var repairs: [WeakRepair] = []
    /// What is in flight and writes a file: held strongly from the start to the end, whether or not the window
    /// or the model of the write is still there (review small-0.3.1, В-1, М-1).
    private var jobs: [UUID: (owner: ObjectIdentifier?, cleans: Bool, task: Task<Void, Never>)] = [:]

    init() {}

    func register(_ model: OptimizationModel) {
        models.removeAll { $0.model == nil }
        models.append(Weak(model: model))
    }

    func register(_ repair: ContentModel) {
        repairs.removeAll { $0.model == nil }
        repairs.append(WeakRepair(model: repair))
    }

    /// Starts `work` as a job the end of the program waits for. The job leaves the list when it ends. `cleans`: it has
    /// a temporary file to remove, so the program does not quit at once while it runs.
    func guarded(owner: AnyObject? = nil, cleans: Bool = false, _ work: @escaping @MainActor () async -> Void) -> Task<
        Void, Never
    > {
        let id = UUID()
        // the task runs on the main actor: it cannot begin before it is in the list
        let task = Task { @MainActor [weak self] in
            await work()
            self?.jobs[id] = nil
        }
        jobs[id] = (owner.map(ObjectIdentifier.init), cleans, task)
        return task
    }

    /// The models of all windows that are writing now.
    var writing: [OptimizationModel] {
        models.compactMap(\.model).filter(\.isWriting)
    }

    public var isWriting: Bool { !writing.isEmpty }

    /// All that runs is a replacement of formulas of Google Sheets: the question names it so.
    var isAdapting: Bool {
        let working = repairs.compactMap(\.model).filter(\.isWorking)
        return !working.isEmpty && working.allSatisfy { $0.mode == .adapt }
    }

    /// Whether the program has to wait before it quits: a write, a repair, or a corrected file on the disk.
    public var mustWait: Bool {
        isWriting || jobs.values.contains(where: \.cleans)
            || repairs.contains { $0.model.map { $0.isWorking || $0.book != nil } == true }
    }

    /// True when the program may quit. With no write it is true at once. With one, `ask` is the question to the
    /// user ("cancel the write and quit?"); on no, nothing is touched and the answer is false; on yes the writes
    /// are cancelled and awaited, so their temporary files are gone when this returns.
    public func prepareToQuit(ask: () async -> Bool) async -> Bool {
        await prepareToQuit(among: nil, ask: ask)
    }

    func prepareToQuit(
        among only: [OptimizationModel]?, repairs onlyRepairs: [ContentModel]? = nil, ask: () async -> Bool
    ) async -> Bool {
        let watched = { only ?? self.models.compactMap(\.model) }
        // for given models only (tests) no other repair is touched
        let repairing = { onlyRepairs ?? (only == nil ? self.repairs.compactMap(\.model) : []) }
        // only a write the user can see is asked about; a write of a closed window and an export of a report
        // are awaited without a question (they are short, atomic, and nobody could answer for them)
        if watched().contains(where: \.isWriting) || repairing().contains(where: \.isWorking) {
            guard await ask() else { return false }
            // the answer took time: a write may have ended, or another may have begun, in the meantime
            for model in watched() { await model.cancelWriteAndWait() }
        }
        // after the writes: they read the corrected file
        for repair in repairing() { await repair.shutDownAndWait() }
        // a call for given models (tests) waits for the jobs of those models only
        let owners = only.map { Set($0.map(ObjectIdentifier.init) + repairing().map(ObjectIdentifier.init)) }
        while let job = jobs.values.first(where: {
            owners == nil || $0.owner.map { owners?.contains($0) == true } == true
        }) {
            await job.task.value
        }
        return true
    }
}
