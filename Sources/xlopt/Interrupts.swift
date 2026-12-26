import Darwin
import Dispatch
import Synchronization
import XLCore

/// SIGINT, SIGTERM and SIGHUP cancel the work, which removes what it has begun; a second one ends the process at once.
///
/// Not a part of `main`: a handler written there belongs to the main actor, and the runtime traps when the
/// signal queue calls it.
enum Interrupts {
    /// The first signal received; 0: none.
    private static let first = Atomic<Int32>(0)

    /// The signal sources; they work while they are held.
    static func cancel(_ work: Task<Outcome, Never>) -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP].compactMap { number in
            let before = signal(number, SIG_IGN)
            // `nohup` starts a command with SIGHUP ignored: it is to outlive the terminal
            if number == SIGHUP, isIgnored(before) { return nil }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { @Sendable in
                if first.compareExchange(expected: 0, desired: number, ordering: .relaxed).exchanged {
                    work.cancel()
                } else {
                    OutputFile.pending.withLock { path in
                        if let path { _ = unlink(path) }
                    }
                    cleanUp()
                    _exit(128 + number)
                }
            }
            source.resume()
            return source
        }
    }

    /// The last thing before the process ends, however it ends: work that was given up may still run, and the corrected
    /// workbook it writes is a copy of somebody's data.
    static func cleanUp() { RepairSession.removeAllFiles() }

    /// An interrupted run ends with 128 and the number of the signal, as shells do; any other keeps its own code, also
    /// when the signal came too late to stop it.
    static func exitCode(of outcome: Outcome) -> Int32 {
        let number = first.load(ordering: .relaxed)
        return outcome.exitCode == ExitCode.interrupted && number != 0 ? 128 + number : outcome.exitCode
    }

    private static func isIgnored(_ handler: sig_t?) -> Bool {
        unsafeBitCast(handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }
}
