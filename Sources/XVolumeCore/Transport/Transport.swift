import Foundation

/// Byte-stream transport for one iSCSI connection. Implementations:
/// Network.framework TCP (daemon) and `MemoryPipe` (tests).
public protocol ConnectionTransport: Sendable {
    /// Deliver bytes to the peer. Throws when the connection is down.
    func send(_ data: Data) async throws
    /// Next chunk from the peer; nil on orderly EOF. Chunk boundaries carry
    /// no meaning — the deframer reassembles PDUs.
    func receive() async throws -> Data?
    /// Tear down; pending receives complete with nil/error.
    func close() async
}

/// Optional extension for byte-stream transports (such as TCP `NetworkTransport`)
/// that can coalesce multiple contiguous outbound frames queued concurrently
/// into fewer kernel socket writes while preserving strict FIFO byte order.
public protocol BatchSendTransport: ConnectionTransport {
    /// Deliver `frames` in exact array order over the underlying byte stream.
    func sendBatch(_ frames: [Data]) async throws
}

/// Package-internal fast path for transports backed by a non-blocking,
/// FIFO-ordered asynchronous socket queue (such as `NetworkTransport` over
/// `NWConnection`). Allows outbound send pipelines to submit up to
/// `maxPipelinedSends` in-flight batches directly without a per-send Swift
/// `Task` hop or continuation allocation while preserving strict FIFO byte
/// order and cancel-safe close teardown.
package protocol DirectAsyncSendTransport: BatchSendTransport {
    /// Maximum number of concurrent in-flight send submissions to pipeline
    /// before coalescing subsequent queued frames.
    var maxPipelinedSends: Int { get }

    /// Non-blocking FIFO submission of a single frame. `completion` is invoked
    /// exactly once with `nil` on success or an error on failure/cancel.
    func enqueueDirectSend(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void)

    /// Non-blocking FIFO submission of multiple contiguous frames in exact
    /// array order. `completion` is invoked exactly once.
    func enqueueDirectSendBatch(
        _ frames: [Data],
        totalBytes: Int,
        completion: @escaping @Sendable ((any Error)?) -> Void
    )
}

public enum TransportError: Error, Equatable, Sendable {
    case closed
    case connectFailed(String)
    /// A pinned interface cannot carry the connection: it is absent, holds
    /// no usable address, or has no route to the target.
    case interfaceUnavailable(name: String, reason: String)
}

/// In-memory duplex pipe: two coupled transports, used by unit/integration
/// tests and the in-process MockTarget.
public final class MemoryPipe: ConnectionTransport, @unchecked Sendable {
    private let outbound: Channel
    private let inbound: Channel

    private init(outbound: Channel, inbound: Channel) {
        self.outbound = outbound
        self.inbound = inbound
    }

    /// Two connected endpoints: bytes sent on one arrive at the other.
    public static func pair() -> (MemoryPipe, MemoryPipe) {
        let ab = Channel()
        let ba = Channel()
        return (
            MemoryPipe(outbound: ab, inbound: ba),
            MemoryPipe(outbound: ba, inbound: ab)
        )
    }

    public func send(_ data: Data) async throws {
        try await outbound.write(data)
    }

    public func receive() async throws -> Data? {
        try await inbound.read()
    }

    public func close() async {
        await outbound.close()
        await inbound.close()
    }

    /// One direction of the pipe: an async byte queue with EOF.
    actor Channel {
        private var buffer: [Data] = []
        private var closed = false
        private var waiter: CheckedContinuation<Data?, any Error>?

        func write(_ data: Data) throws {
            guard !closed else { throw TransportError.closed }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: data)
            } else {
                buffer.append(data)
            }
        }

        func read() async throws -> Data? {
            if !buffer.isEmpty {
                return buffer.removeFirst()
            }
            if closed { return nil }
            return try await withCheckedThrowingContinuation { c in
                assert(waiter == nil, "single reader only")
                waiter = c
            }
        }

        func close() {
            closed = true
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: nil)
            }
        }
    }
}
