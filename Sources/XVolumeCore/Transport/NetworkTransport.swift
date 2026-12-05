#if canImport(Network)
import Foundation
import Network
import os

/// TCP transport over Network.framework for a real remote storage connection.
/// Used by the daemon and by `xvolctl` against a live target.
public final class NetworkTransport: DirectAsyncSendTransport, ConnectionPathReporting, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "io.wangan.xvolume.transport", qos: .userInitiated)
    /// Maximum bytes drained per `NWConnection.receive` call. Sized at 512 KiB
    /// (above a 256 KiB iSCSI Data-In PDU + 48B BHS + 8B digests = 262,200 B,
    /// and half of `PDUDeframer`'s 1 MiB retained buffer cap) so 256 KiB
    /// transfers land in a single kernel receive instead of splitting into
    /// 262,144 B + 48 B across two continuations.
    static let receiveChunkSize = 512 * 1024
    /// Multi-frame batches at or above this byte size are submitted via
    /// zero-copy `DispatchData` scatter-gather instead of copying payloads
    /// into a fresh contiguous `Data` buffer.
    static let zeroCopyBatchThreshold = 64 * 1024
    /// Up to 4 concurrent in-flight `NWConnection.send` submissions keep the
    /// TCP send pipeline saturated without waiting for `.contentProcessed`
    /// round-trips between consecutive batches.
    package var maxPipelinedSends: Int { 4 }
    /// The interface this connection ended up on, and whether a pin fell
    /// back. Written inside `connect`, before the transport is handed out,
    /// and never again.
    public private(set) var connectedPath = ConnectedPath()

    private init(connection: NWConnection) {
        self.connection = connection
    }

    /// Open a TCP connection to host:port and wait until it is ready.
    ///
    /// A `binding` pins the connection by binding the interface's current
    /// address (`requiredLocalEndpoint`); macOS scoped routing then keeps it
    /// on that interface, route-less storage links included.
    /// `requiredInterface` cannot: the `NWInterface` it needs only comes from
    /// `NWPathMonitor`, which omits interfaces without a default route
    /// (measured 2026-10-02, see the interface-pinning spec).
    public static func connect(
        host: String,
        port: UInt16,
        binding: InterfaceBinding? = nil,
        timeout: Duration = .seconds(10)
    ) async throws -> NetworkTransport {
        // One deadline shared by every step of this connect — resolving, any
        // wait for the interface, the bound attempt and a fallback — so a
        // pinned connect never takes longer than an unpinned one would.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        func remaining() throws -> Duration {
            let left = clock.now.duration(to: deadline)
            guard left > .zero else { throw DeadlineError.timedOut }
            return left
        }
        let (transport, fallback) = try await InterfacePinning.connect(
            binding: binding, host: host,
            snapshot: SystemInterfaces.snapshot,
            resolve: { name in
                try await withDeadline(try remaining()) {
                    try await SystemInterfaces.resolveDetached(name)
                }
            },
            waitForInterface: {
                // Re-check the interface every quarter second until the
                // deadline: a re-seated cable takes seconds to get a lease.
                let poll = Duration.milliseconds(250)
                guard clock.now.advanced(by: poll) < deadline else { return false }
                try? await Task.sleep(for: poll)
                return true
            }
        ) { attempt in
            try await openConnection(host: host, port: port, attempt: attempt,
                                     pinnedName: binding?.name, timeout: try remaining())
        }
        transport.connectedPath.fallback = fallback
        return transport
    }

    /// The TCP parameters every connection uses. The options are built and
    /// handed over, not fished out of a default stack by cast: until
    /// 2026-10-05 they were set on a cast of the *IP* options that never
    /// succeeded, and every connection ran with Nagle on and keepalive off.
    static func connectionParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // iSCSI/NVMe PDUs are latency-sensitive; disable Nagle
        tcp.disableAckStretching = true // avoid delayed-ACK stalls on small 4 KiB / R2T exchanges
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let params = NWParameters(tls: nil, tcp: tcp)
        // SAN transports (iSCSI / NVMe/TCP) never traverse HTTP/SOCKS system proxies;
        // skipping proxy resolution also avoids PAC lookup stalls during connect.
        params.preferNoProxies = true
        // Prioritize interactive block-storage traffic over bulk background flows.
        params.serviceClass = .responsiveData
        return params
    }

    private static func openConnection(
        host: String, port: UInt16, attempt: InterfacePinning.Attempt,
        pinnedName: String?, timeout: Duration
    ) async throws -> NetworkTransport {
        let params = connectionParameters()
        // Bound, connect to the address the policy resolved: a bound
        // connection resolves names through the bound interface alone.
        var target = host
        if case .bound(let local, let remote) = attempt {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(local), port: .any)
            target = remote
        }
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(target),
            port: NWEndpoint.Port(rawValue: port) ?? .init(integerLiteral: 3260)
        )
        let connection = NWConnection(to: endpoint, using: params)
        let transport = NetworkTransport(connection: connection)

        // While bound, `.waiting` means the interface has no route to the
        // target: macOS reports it within milliseconds (ENETDOWN,
        // EADDRNOTAVAIL) and never escalates it to `.failed`, so waiting it
        // out would only spend the whole deadline.
        let unroutable: (name: String, host: String)? = {
            if case .bound = attempt, let pinnedName { return (pinnedName, host) }
            return nil
        }()
        do {
            try await transport.start(timeout: timeout, unroutable: unroutable)
        } catch {
            // Never leave a failed attempt open: prefer mode is about to open
            // another, and an abandoned NWConnection keeps its socket.
            connection.cancel()
            throw error
        }
        transport.connectedPath.interfaceName =
            connection.currentPath?.availableInterfaces.first?.name
        return transport
    }

    private func start(timeout: Duration, unroutable: (name: String, host: String)?) async throws {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let connection = self.connection
        let queue = self.queue
        try await withDeadline(timeout) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                @Sendable func resumeOnce(_ result: Result<Void, any Error>) {
                    let already = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return done
                    }
                    if !already { c.resume(with: result) }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        resumeOnce(.success(()))
                    case .failed(let error):
                        resumeOnce(.failure(TransportError.connectFailed("\(error)")))
                    case .cancelled:
                        resumeOnce(.failure(TransportError.closed))
                    case .waiting(let error):
                        if let unroutable, Self.isRouteFailure(error) {
                            resumeOnce(.failure(TransportError.interfaceUnavailable(
                                name: unroutable.name,
                                reason: "it has no route to \(unroutable.host) (\(error))")))
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        }
    }

    /// The `.waiting` reasons that mean the bound interface cannot reach the
    /// target at all — measured: EADDRNOTAVAIL, ENETDOWN; plus their
    /// siblings ENETUNREACH and EHOSTUNREACH. Anything else, a refusal above
    /// all, is the target's answer: it runs the deadline exactly as an
    /// unbound connect does, rather than being blamed on the interface and
    /// spending recovery's attempts in milliseconds.
    static func isRouteFailure(_ error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        return [.EADDRNOTAVAIL, .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH].contains(code)
    }

    /// Deliver bytes, and give up if the caller stops waiting.
    ///
    /// Must be cancellable: `contentProcessed` never fires against a peer that
    /// stops draining a full socket buffer, and an uninterruptible send here
    /// blocks every command *and* the keepalive that would detect the dead
    /// peer. Cancelling tears down the whole `NWConnection` — correct, because
    /// an incomplete send may have left a partial PDU on the wire, so the
    /// stream is off frame boundary; the session layer rebuilds it.
    public func send(_ data: Data) async throws {
        let connection = self.connection
        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<Void, any Error>) in
                // Cancellation can land between installing the handler and
                // this running; return before calling `connection.send` so the
                // continuation is resumed exactly once.
                if Task.isCancelled {
                    c.resume(throwing: CancellationError())
                    return
                }
                // `NWConnection.send` guarantees `.contentProcessed` invokes
                // exactly once (even after `connection.cancel()`), so no
                // per-send lock box is needed.
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        c.resume(throwing: TransportError.connectFailed("\(error)"))
                    } else {
                        c.resume()
                    }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Copies small/medium frame batches directly into one `malloc`-backed `Data`
    /// so `NWConnection.send` processes a single contiguous segment with minimal
    /// per-frame overhead.
    private static func coalesceFrames(_ frames: [Data], totalBytes: Int) -> Data {
        var actualBytes = 0
        for frame in frames { actualBytes += frame.count }
        guard actualBytes > 0 else { return Data() }
        guard let ptr = malloc(actualBytes) else {
            var fallback = Data(capacity: actualBytes)
            for frame in frames { fallback.append(frame) }
            return fallback
        }
        var offset = 0
        for frame in frames {
            let count = frame.count
            if count > 0 {
                frame.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        ptr.advanced(by: offset).copyMemory(from: base, byteCount: count)
                    }
                }
                offset += count
            }
        }
        return Data(bytesNoCopy: ptr, count: actualBytes, deallocator: .free)
    }

    /// Immutable `NSData` lifetime keeper for zero-copy `DispatchData`
    /// scatter-gather deallocators under Swift 6 strict concurrency.
    private final class RetainedNSData: @unchecked Sendable {
        let storage: NSData
        init(_ storage: NSData) { self.storage = storage }
    }

    /// Zero-copy `DispatchData` scatter-gather over large multi-frame batches:
    /// retains each frame's `NSData` storage via `enumerateBytes` (handling
    /// slices, inline `Data`, and discontiguous buffers safely) until the
    /// kernel finishes transmitting, avoiding a multi-hundred-KiB copy.
    private static func buildBatchDispatchData(from frames: [Data]) -> DispatchData {
        var combined = DispatchData.empty
        for frame in frames {
            guard !frame.isEmpty else { continue }
            let ns = frame as NSData
            let retained = RetainedNSData(ns)
            ns.enumerateBytes { ptr, range, _ in
                guard range.length > 0 else { return }
                let chunk = DispatchData(
                    bytesNoCopy: UnsafeRawBufferPointer(start: ptr, count: range.length),
                    deallocator: .custom(nil) {
                        withExtendedLifetime(retained) {}
                    }
                )
                combined.append(chunk)
            }
        }
        return combined
    }

    package func enqueueDirectSend(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { error in
            if let error {
                completion(TransportError.connectFailed("\(error)"))
            } else {
                completion(nil)
            }
        })
    }

    package func enqueueDirectSendBatch(
        _ frames: [Data],
        totalBytes: Int,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard !frames.isEmpty else {
            completion(nil)
            return
        }
        if frames.count == 1 {
            enqueueDirectSend(frames[0], completion: completion)
            return
        }
        if totalBytes >= Self.zeroCopyBatchThreshold {
            let gathered = Self.buildBatchDispatchData(from: frames)
            connection.send(content: gathered, completion: .contentProcessed { error in
                if let error {
                    completion(TransportError.connectFailed("\(error)"))
                } else {
                    completion(nil)
                }
            })
            return
        }
        let coalesced = Self.coalesceFrames(frames, totalBytes: totalBytes)
        enqueueDirectSend(coalesced, completion: completion)
    }

    public func sendBatch(_ frames: [Data]) async throws {
        guard !frames.isEmpty else { return }
        if frames.count == 1 {
            try await send(frames[0])
            return
        }
        var totalBytes = 0
        for frame in frames {
            totalBytes += frame.count
        }
        if totalBytes >= Self.zeroCopyBatchThreshold {
            let connection = self.connection
            let gathered = Self.buildBatchDispatchData(from: frames)
            try await withTaskCancellationHandler {
                try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        c.resume(throwing: CancellationError())
                        return
                    }
                    connection.send(content: gathered, completion: .contentProcessed { error in
                        if let error {
                            c.resume(throwing: TransportError.connectFailed("\(error)"))
                        } else {
                            c.resume()
                        }
                    })
                }
            } onCancel: {
                connection.cancel()
            }
            return
        }
        try await send(Self.coalesceFrames(frames, totalBytes: totalBytes))
    }

    public func receive() async throws -> Data? {
        try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<Data?, any Error>) in
            connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: Self.receiveChunkSize
            ) { data, _, isComplete, error in
                if let error {
                    c.resume(throwing: TransportError.connectFailed("\(error)"))
                } else if let data, !data.isEmpty {
                    c.resume(returning: data)
                } else if isComplete {
                    c.resume(returning: nil) // orderly EOF
                } else {
                    c.resume(returning: Data()) // keep the read loop turning
                }
            }
        }
    }

    public func close() async {
        connection.cancel()
    }
}
#endif
