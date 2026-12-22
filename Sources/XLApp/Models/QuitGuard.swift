import Foundation

/// The end of the program while a copy is being written (review 0.3, M-8): quitting must not leave the
/// temporary file of the writer behind. The program asks the user, stops the writes, waits until they have
/// cleaned up after themselves and only then quits. The original file and a copy that was finished before
/// are not touched by any of it.
@MainActor
public final class QuitGuard {
    public static let shared = QuitGuard()

    private struct Weak {
        weak var model: OptimizationModel?
    }

    private var models: [Weak] = []

    init() {}

    func register(_ model: OptimizationModel) {
        models.removeAll { $0.model == nil }
        models.append(Weak(model: model))
    }

    /// The models of all windows that are writing now.
    var writing: [OptimizationModel] {
        models.compactMap(\.model).filter(\.isWriting)
    }

    public var isWriting: Bool { !writing.isEmpty }

    /// True when the program may quit. With no write it is true at once. With one, `ask` is the question to the
    /// user ("cancel the write and quit?"); on no, nothing is touched and the answer is false; on yes the writes
    /// are cancelled and awaited, so their temporary files are gone when this returns.
    public func prepareToQuit(ask: () async -> Bool) async -> Bool {
        await prepareToQuit(among: nil, ask: ask)
    }

    func prepareToQuit(among only: [OptimizationModel]?, ask: () async -> Bool) async -> Bool {
        let watched = { only ?? self.models.compactMap(\.model) }
        guard watched().contains(where: \.isWriting) else { return true }
        guard await ask() else { return false }
        // the answer took time: a write may have ended, or another may have begun, in the meantime
        for model in watched() { await model.cancelWriteAndWait() }
        return true
    }
}
