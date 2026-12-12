import Foundation
import Synchronization

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// TCP listener on 127.0.0.1 that shows whether anything tried to connect. Nothing leaves the machine.
/// It accepts and closes at once, so a client that does connect is not left waiting.
final class LoopbackListener: Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let connections = Atomic<Int>(0)
    private let stopping = Atomic<Bool>(false)

    init?() {
        #if canImport(Darwin)
            let type = SOCK_STREAM
        #else
            let type = Int32(SOCK_STREAM.rawValue)
        #endif
        let descriptor = socket(AF_INET, type, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard ready, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while !stopping.load(ordering: .relaxed) {
                acceptPending()
                usleep(1_000)
            }
            close(descriptor)
        }
    }

    func stop() {
        stopping.store(true, ordering: .relaxed)
    }

    private func acceptPending() {
        let accepted = accept(descriptor, nil, nil)
        guard accepted >= 0 else { return }
        connections.wrappingAdd(1, ordering: .sequentiallyConsistent)
        close(accepted)
    }

    var wasContacted: Bool {
        usleep(50_000)  // a connection made just now is still in the accept queue
        return connections.load(ordering: .sequentiallyConsistent) > 0
    }
}
