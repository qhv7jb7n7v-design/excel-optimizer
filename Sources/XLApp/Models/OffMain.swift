import Foundation

/// Disk questions that may not be answered for a long time (`stat` and the resolution of links on a network
/// volume that has hung) never run on the main actor: the window stays alive, and a cancelled task goes on
/// without the answer instead of waiting for the disk.
enum OffMain {
    /// Runs `work` on a background queue and returns its result; nil if the awaiting task was cancelled first.
    /// A cancelled `work` is not stopped (a system call cannot be); its answer is dropped when it comes.
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
        let handoff = Handoff<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                handoff.install(continuation)
                DispatchQueue.global(qos: .userInitiated).async { handoff.finish(work()) }
            }
        } onCancel: {
            handoff.cancel()
        }
    }

    /// Resumes the continuation once: by the answer or by the cancellation, whichever comes first.
    private final class Handoff<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var cancelled = false
        private var resumed = false

        func install(_ continuation: CheckedContinuation<T?, Never>) {
            lock.lock()
            if cancelled, !resumed {
                resumed = true
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func finish(_ value: T) {
            resume(with: value)
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
            resume(with: nil)
        }

        private func resume(with value: T?) {
            lock.lock()
            guard !resumed, let continuation else {
                lock.unlock()
                return
            }
            resumed = true
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        }
    }
}
