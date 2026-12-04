#if os(Linux)
import BridgeSupport
import Foundation
import Glibc

/// The name lookups of outgoing connections (`getaddrinfo`, which blocks), on threads of their own: at most `width` at a time (`BlockingSlots`), each
/// given up at its timeout. With DNS or mDNS not answering, the lookups that hang hold those threads and no others; the ones that wait for a thread
/// hold nothing and time out on time.
///
/// They ran on `DispatchQueue.global(qos: .userInitiated)` before, with their timeouts on the transport's shared socket queue: both on libdispatch's
/// pool of about one thread a core (four on the box) that the web server's accept handlers and every task of that priority share, and which grows by
/// a thread a second at most. A few hung lookups held up new web connections, and the lookups' own timeouts fired seconds late.
final class NameLookups: Sendable {
    typealias Resolved = (storage: sockaddr_storage, length: socklen_t, family: Int32)
    typealias Resolve = @Sendable (_ host: String, _ port: UInt16) -> [Resolved]

    /// The transport's lookups.
    static let shared = NameLookups()

    private let slots: BlockingSlots
    private let resolve: Resolve

    /// `resolve`: `getaddrinfo` unless a test gives another.
    init(width: Int = 4, resolve: @escaping Resolve = { SocketAddresses.resolve(host: $0, port: $1) }) {
        slots = BlockingSlots(label: "com.coreysilvia.CameraBridge.lookups", width: width, threadName: "Name lookup", qualityOfService: .userInitiated)
        self.resolve = resolve
    }

    /// The addresses of `host` (none when it has none), or `TransportError.timedOut` once `timeout` passes.
    func lookup(_ host: String, port: UInt16, timeout: Duration) async throws -> [Resolved] {
        let resolve = resolve
        do {
            return try await slots.run(deadline: timeout) { resolve(host, port) }
        } catch is DeadlineExceeded {
            throw TransportError.timedOut
        }
    }
}
#endif
