import Darwin
import Dispatch
import Synchronization

/// SIGINT cancels the work, which removes what it has begun; a second one ends the process at once.
///
/// Not a part of `main`: a handler written there belongs to the main actor, and the runtime traps when the
/// signal queue calls it.
enum Interrupts {
    /// The signal source; it works while it is held.
    static func cancel(_ work: Task<Outcome, Never>) -> any DispatchSourceSignal {
        signal(SIGINT, SIG_IGN)
        let count = Atomic(0)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler { @Sendable in
            if count.wrappingAdd(1, ordering: .relaxed).oldValue == 0 {
                work.cancel()
            } else {
                OutputFile.pending.withLock { path in
                    if let path { _ = unlink(path) }
                }
                _exit(ExitCode.interrupted)
            }
        }
        source.resume()
        return source
    }
}
