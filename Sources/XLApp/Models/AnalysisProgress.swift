import XLCore

/// What the screen of a running analysis shows. No percentage (design 1.5 §5): the stage only.
public struct AnalysisProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case checkingFormat  // Preflight
        /// Modules run side by side: `module` is the first one in order that has not finished, `number` is
        /// the count of the finished ones plus one.
        case module(ModuleID, number: Int, total: Int)
        case finishing  // every module is done, the result is on its way
    }

    public let fileName: String
    public let fileSize: Int64?  // nil when the file cannot be looked at
    public let modules: [ModuleID]
    public private(set) var verdict: DisplayVerdict?  // nil until Preflight is done
    public private(set) var finished: Set<ModuleID> = []

    public init(fileName: String, fileSize: Int64?, modules: [ModuleID]) {
        self.fileName = fileName
        self.fileSize = fileSize
        self.modules = modules
    }

    public var stage: Stage {
        guard verdict != nil else { return .checkingFormat }
        guard let current = modules.first(where: { !finished.contains($0) }) else { return .finishing }
        return .module(current, number: finished.count + 1, total: modules.count)
    }

    mutating func apply(_ event: AnalysisEvent) {
        switch event {
        case .preflightFinished(let verdict):
            self.verdict = verdict
        case .moduleStarted:
            break  // the stage counts what has finished
        case .moduleFinished(let id, _):
            if modules.contains(id) { finished.insert(id) }
        }
    }
}
