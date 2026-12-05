import Foundation
import os
import XVolumeCore

public enum ConnectionError: Error, Sendable {
    case closed
    case connectionLost(String)
    case protocolError(String)
    case loginFailed(NegotiationError)
    case redirected(address: String, permanent: Bool)
    case taskRejected(RejectPDU.Reason)
    case targetRequestedLogout
}

/// Amortized O(1) FIFO queue backed by a head-indexed array. Clears popped
/// slots immediately so queued `Data` / continuations never linger.
private struct FIFOQueue<Element> {
    private var storage: [Element?] = []
    private var head = 0

    @inline(__always)
    var count: Int { storage.count - head }

    @inline(__always)
    var isEmpty: Bool { head == storage.count }

    @inline(__always)
    mutating func append(_ element: Element) {
        storage.append(element)
    }

    @inline(__always)
    func peekFirst() -> Element? {
        guard head < storage.count else { return nil }
        return storage[head]
    }

    @inline(__always)
    mutating func popFirst() -> Element? {
        guard head < storage.count else { return nil }
        let element = storage[head]
        storage[head] = nil
        head += 1
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64 && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
        return element
    }

    mutating func removeFirst(where predicate: (Element) -> Bool) -> Element? {
        var i = head
        while i < storage.count {
            if let elem = storage[i], predicate(elem) {
                if i == head {
                    return popFirst()
                }
                storage.remove(at: i)
                return elem
            }
            i += 1
        }
        return nil
    }

    mutating func drainAll(keepingCapacity: Bool = false) -> [Element] {
        guard head < storage.count else { return [] }
        var out: [Element] = []
        out.reserveCapacity(count)
        var i = head
        while i < storage.count {
            if let elem = storage[i] {
                out.append(elem)
            }
            i += 1
        }
        storage.removeAll(keepingCapacity: keepingCapacity)
        head = 0
        return out
    }
}

extension FIFOQueue: Sendable where Element: Sendable {}

/// One iSCSI connection in one session: login, then full-feature-phase task
/// execution. Free of retry/recovery policy — that lives in `ISCSISession`.
public actor ISCSIConnection {
    private enum State: Equatable {
        case idle
        case fullFeature
        case closed
    }

    /// Completion holder: the responder side may complete before the
    /// requester suspends, so results are buffered. @unchecked Sendable is
    /// sound because every access happens on this actor — cancellation
    /// handlers hop back via `Task { await self... }`.
    private final class Awaitable<Value: Sendable>: @unchecked Sendable {
        var buffered: Result<Value, any Error>?
        var continuation: CheckedContinuation<Value, any Error>?

        func complete(_ result: Result<Value, any Error>) {
            if let c = continuation {
                continuation = nil
                c.resume(with: result)
            } else if buffered == nil {
                buffered = result
            }
        }
    }

    /// Waiter parked on a closed CmdSN window. Tracks whether `wakeWindowWaiters`
    /// granted it a `windowWakeupsPending` permit so cancellation before
    /// consuming `cmdSN` returns the permit and wakes the next queued waiter.
    private final class WindowWaiter: @unchecked Sendable {
        let awaitable = Awaitable<Void>()
        var grantedPermit = false
    }

    private final class PendingTask {
        let task: SCSITask
        /// CmdSN the command went out with — ABORT TASK must quote it as
        /// RefCmdSN (§11.5.5).
        let cmdSN: UInt32
        /// Monotonic frame ID in `OutboundSendPipeline` for cancel-safe drain.
        var sendFrameID: UInt64 = 0
        /// Lazily pre-allocated (`Data(capacity: expected)`, zero-fill free)
        /// only for multi-PDU or separate-response Data-In sequences; mutated
        /// in place with refcount == 1 (zero CoW). Single-PDU phase-collapsed
        /// Data-In skips `readBuffer` altogether.
        var readBuffer = Data()
        var hasReadBuffer = false
        /// Data-In bytes accepted so far; a GOOD completion must account for
        /// every byte or the read has silent zero-filled holes.
        var receivedBytes = 0
        /// Data-In DataSN numbering is sequential for the task (§11.7.6).
        var nextDataSN: UInt32 = 0
        /// R2TSN numbering is likewise sequential (§11.8.3).
        var nextR2TSN: UInt32 = 0
        /// Completed early (cancelled or rejected); the entry stays so the
        /// target's late PDUs for this ITT — legal until the TMF response
        /// (§11.5) or post-Reject CHECK CONDITION (§11.17.1) — are absorbed.
        var terminated = false
        let completion = Awaitable<SCSITaskResult>()

        init(task: SCSITask, cmdSN: UInt32) {
            self.task = task
            self.cmdSN = cmdSN
        }
    }

    /// Single persistent outbound wire sender per `ISCSIConnection`.
    ///
    /// Preserves strict actor-arrival (`CmdSN`) FIFO wire order without
    /// serializing concurrent `ISCSIConnection.execute` callers on
    /// `NWConnection.send(.contentProcessed)` round-trips:
    /// - Full-feature commands enqueue synchronously under an unfair lock on
    ///   `ISCSIConnection`'s serial executor right after assigning `cmdSN`,
    ///   eliminating the send-slot baton and 2+ executor hops per command.
    /// - When backed by a `BatchSendTransport` (e.g. `NetworkTransport`), the
    ///   single persistent worker coalesces concurrently queued PDUs into one
    ///   TCP write (up to 32 frames / 256 KiB) while preserving exact byte
    ///   order. Plain `ConnectionTransport` test doubles receive 1:1 `send(_:)`
    ///   calls in strict FIFO order.
    /// - Keeps `transport.send` isolated from individual caller cancellations
    ///   while supporting bounded `cancelledSendDrainGrace` monitoring and
    ///   immediate `close()` interruption of wedged sockets.
    private final class OutboundSendPipeline: @unchecked Sendable {
        static let maxQueuedBytes = 4 * 1024 * 1024
        static let maxQueuedFrames = 256
        static let maxBatchFrames = 32
        static let maxBatchBytes = 256 * 1024

        private struct QueuedFrame: Sendable {
            let id: UInt64
            let bytes: Data
            let continuation: CheckedContinuation<Void, any Error>?
        }

        private struct FrameSentWaiter: Sendable {
            let token: UInt64
            let targetID: UInt64
            let continuation: CheckedContinuation<Bool, Never>
        }

        private struct SpaceWaiter: Sendable {
            let token: UInt64
            let continuation: CheckedContinuation<Void, any Error>
        }

        private struct State: Sendable {
            var closedError: (any Error)? = nil
            var nextFrameID: UInt64 = 1
            var completedFrameID: UInt64 = 0
            var nextWaiterToken: UInt64 = 1
            var queue = FIFOQueue<QueuedFrame>()
            var queuedBytes: Int = 0
            var inFlightFrames: Int = 0
            var wakeup: CheckedContinuation<Bool, Never>? = nil
            var activeContinuations: [CheckedContinuation<Void, any Error>] = []
            var frameSentWaiters: [FrameSentWaiter] = []
            var spaceWaiters: [SpaceWaiter] = []
            var workerTask: Task<Void, Never>? = nil
            var onError: (@Sendable (any Error) -> Void)? = nil
            var onSpaceAvailable: (@Sendable () -> Void)? = nil

            @inline(__always)
            var isBackpressured: Bool {
                queuedBytes >= OutboundSendPipeline.maxQueuedBytes
                    || inFlightFrames >= OutboundSendPipeline.maxQueuedFrames
            }
        }

        private let transport: any ConnectionTransport
        private let batchTransport: (any BatchSendTransport)?
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        init(transport: any ConnectionTransport) {
            self.transport = transport
            self.batchTransport = transport as? any BatchSendTransport
        }

        func configureCallbacks(
            onError: @escaping @Sendable (any Error) -> Void,
            onSpaceAvailable: @escaping @Sendable () -> Void
        ) {
            state.withLock { s in
                s.onError = onError
                s.onSpaceAvailable = onSpaceAvailable
            }
        }

        var isBackpressured: Bool {
            state.withLock { $0.isBackpressured }
        }

        func isFrameSent(_ id: UInt64) -> Bool {
            state.withLock { $0.completedFrameID >= id }
        }

        /// Synchronously appends `bytes` to the FIFO wire queue and wakes the
        /// persistent sender worker. Zero suspension, zero continuation alloc.
        func enqueue(_ bytes: Data) throws -> UInt64 {
            let result: Result<(id: UInt64, wake: CheckedContinuation<Bool, Never>?), any Error> = state.withLock { s in
                if let err = s.closedError {
                    return .failure(err)
                }
                if s.workerTask == nil {
                    s.workerTask = Task { [weak self] in
                        await self?.runWorker()
                    }
                }
                let id = s.nextFrameID
                s.nextFrameID &+= 1
                s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: nil))
                s.queuedBytes += bytes.count
                s.inFlightFrames += 1
                let wake = s.wakeup
                s.wakeup = nil
                return .success((id, wake))
            }
            switch result {
            case .success(let ok):
                ok.wake?.resume(returning: true)
                return ok.id
            case .failure(let err):
                throw err
            }
        }

        /// Enqueues `bytes` and suspends until the transport finishes sending
        /// that frame (used for login PDUs and backpressured read-loop replies).
        func sendAndAwait(_ bytes: Data) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                let action: (error: (any Error)?, wake: CheckedContinuation<Bool, Never>?) = state.withLock { s in
                    if let err = s.closedError {
                        return (err, nil)
                    }
                    if s.workerTask == nil {
                        s.workerTask = Task { [weak self] in
                            await self?.runWorker()
                        }
                    }
                    let id = s.nextFrameID
                    s.nextFrameID &+= 1
                    s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: cont))
                    s.queuedBytes += bytes.count
                    s.inFlightFrames += 1
                    let wake = s.wakeup
                    s.wakeup = nil
                    return (nil, wake)
                }
                if let err = action.error {
                    cont.resume(throwing: err)
                } else {
                    action.wake?.resume(returning: true)
                }
            }
        }

        /// Waits until the pipeline drops below its backpressure threshold.
        /// Cancellation-aware: removes the waiter and throws `CancellationError`.
        func waitForSpace() async throws {
            let token: UInt64 = state.withLock { s in
                let t = s.nextWaiterToken
                s.nextWaiterToken &+= 1
                return t
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    let immediate: Result<Void, any Error>? = state.withLock { s in
                        if let err = s.closedError { return .failure(err) }
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if !s.isBackpressured { return .success(()) }
                        s.spaceWaiters.append(SpaceWaiter(token: token, continuation: cont))
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    }
                }
            } onCancel: { [weak self] in
                guard let self else { return }
                let cancelled: CheckedContinuation<Void, any Error>? = self.state.withLock { s in
                    guard let idx = s.spaceWaiters.firstIndex(where: { $0.token == token }) else {
                        return nil
                    }
                    return s.spaceWaiters.remove(at: idx).continuation
                }
                cancelled?.resume(throwing: CancellationError())
            }
        }

        /// Waits up to `timeout` for `targetID` to finish transmitting on the
        /// transport. Returns `true` if sent, `false` on timeout or close.
        func waitForFrameSent(_ targetID: UInt64, timeout: Duration) async -> Bool {
            let fast: Bool? = state.withLock { s in
                if s.completedFrameID >= targetID { return true }
                if s.closedError != nil { return false }
                return nil
            }
            if let fast { return fast }

            let token: UInt64 = state.withLock { s in
                let t = s.nextWaiterToken
                s.nextWaiterToken &+= 1
                return t
            }
            let timerState = OSAllocatedUnfairLock<(finished: Bool, task: Task<Void, Never>?)>(
                initialState: (false, nil)
            )
            defer {
                let timer = timerState.withLock { s -> Task<Void, Never>? in
                    s.finished = true
                    let t = s.task
                    s.task = nil
                    return t
                }
                timer?.cancel()
            }

            return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = state.withLock { s in
                    if s.completedFrameID >= targetID { return true }
                    if s.closedError != nil { return false }
                    s.frameSentWaiters.append(FrameSentWaiter(
                        token: token,
                        targetID: targetID,
                        continuation: cont
                    ))
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                    return
                }
                // Spawn timer ONLY after `FrameSentWaiter(token:)` is registered
                // in `s.frameSentWaiters` so timer expiry can never outrun append.
                let timer = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    let expired: CheckedContinuation<Bool, Never>? = self.state.withLock { s in
                        guard let idx = s.frameSentWaiters.firstIndex(where: { $0.token == token }) else {
                            return nil
                        }
                        return s.frameSentWaiters.remove(at: idx).continuation
                    }
                    expired?.resume(returning: false)
                }
                let cancelNow = timerState.withLock { s -> Bool in
                    if s.finished { return true }
                    s.task = timer
                    return false
                }
                if cancelNow { timer.cancel() }
            }
        }

        func close(error: any Error) {
            let (wake, active, queued, sentWaiters, spaceWaiters, worker): (
                CheckedContinuation<Bool, Never>?,
                [CheckedContinuation<Void, any Error>],
                [QueuedFrame],
                [FrameSentWaiter],
                [SpaceWaiter],
                Task<Void, Never>?
            ) = state.withLock { s in
                if s.closedError == nil {
                    s.closedError = error
                }
                let wake = s.wakeup
                s.wakeup = nil
                let active = s.activeContinuations
                s.activeContinuations.removeAll(keepingCapacity: false)
                let queued = s.queue.drainAll(keepingCapacity: false)
                s.queuedBytes = 0
                s.inFlightFrames = 0
                let sentWaiters = s.frameSentWaiters
                s.frameSentWaiters.removeAll(keepingCapacity: false)
                let spaceWaiters = s.spaceWaiters
                s.spaceWaiters.removeAll(keepingCapacity: false)
                let worker = s.workerTask
                s.workerTask = nil
                return (wake, active, queued, sentWaiters, spaceWaiters, worker)
            }
            worker?.cancel()
            wake?.resume(returning: false)
            for c in active { c.resume(throwing: error) }
            for item in queued { item.continuation?.resume(throwing: error) }
            for w in sentWaiters { w.continuation.resume(returning: false) }
            for w in spaceWaiters { w.continuation.resume(throwing: error) }
        }

        private func dequeueNextBatch() async -> (frames: [Data], lastID: UInt64, byteCount: Int)? {
            while true {
                let immediate: (frames: [Data], lastID: UInt64, byteCount: Int, closed: Bool)? = state.withLock { s in
                    if s.closedError != nil || Task.isCancelled {
                        return ([], 0, 0, true)
                    }
                    guard let first = s.queue.popFirst() else {
                        return nil
                    }
                    var frames: [Data] = [first.bytes]
                    var lastID = first.id
                    var totalBytes = first.bytes.count
                    if let c = first.continuation {
                        s.activeContinuations.append(c)
                    }
                    // Coalesce concurrently queued frames only on transports that
                    // explicitly opt into byte-stream batching (e.g. NetworkTransport).
                    if batchTransport != nil {
                        while frames.count < Self.maxBatchFrames,
                              let peek = s.queue.peekFirst(),
                              totalBytes + peek.bytes.count <= Self.maxBatchBytes
                        {
                            guard let next = s.queue.popFirst() else { break }
                            frames.append(next.bytes)
                            lastID = next.id
                            totalBytes += next.bytes.count
                            if let c = next.continuation {
                                s.activeContinuations.append(c)
                            }
                        }
                    }
                    return (frames, lastID, totalBytes, false)
                }
                if let batch = immediate {
                    return batch.closed ? nil : (batch.frames, batch.lastID, batch.byteCount)
                }

                let shouldContinue = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    let immediateWake: Bool? = state.withLock { s in
                        if s.closedError != nil || Task.isCancelled { return false }
                        if !s.queue.isEmpty { return true }
                        s.wakeup = cont
                        return nil
                    }
                    if let immediateWake {
                        cont.resume(returning: immediateWake)
                    }
                }
                if !shouldContinue { return nil }
            }
        }

        private func runWorker() async {
            while let batch = await dequeueNextBatch() {
                do {
                    if batch.frames.count == 1 {
                        try await transport.send(batch.frames[0])
                    } else if let batchTransport {
                        try await batchTransport.sendBatch(batch.frames)
                    } else {
                        for frame in batch.frames {
                            try await transport.send(frame)
                        }
                    }
                } catch {
                    let (wake, active, queued, sentWaiters, spaceWaiters, wasAlreadyClosed, onError): (
                        CheckedContinuation<Bool, Never>?,
                        [CheckedContinuation<Void, any Error>],
                        [QueuedFrame],
                        [FrameSentWaiter],
                        [SpaceWaiter],
                        Bool,
                        (@Sendable (any Error) -> Void)?
                    ) = state.withLock { s in
                        let already = s.closedError != nil
                        if !already {
                            s.closedError = error
                        }
                        let wake = s.wakeup
                        s.wakeup = nil
                        let active = s.activeContinuations
                        s.activeContinuations.removeAll(keepingCapacity: false)
                        let queued = s.queue.drainAll(keepingCapacity: false)
                        s.queuedBytes = 0
                        s.inFlightFrames = 0
                        let sentWaiters = s.frameSentWaiters
                        s.frameSentWaiters.removeAll(keepingCapacity: false)
                        let spaceWaiters = s.spaceWaiters
                        s.spaceWaiters.removeAll(keepingCapacity: false)
                        s.workerTask = nil
                        return (wake, active, queued, sentWaiters, spaceWaiters, already, s.onError)
                    }
                    wake?.resume(returning: false)
                    for c in active { c.resume(throwing: error) }
                    for item in queued { item.continuation?.resume(throwing: error) }
                    for w in sentWaiters { w.continuation.resume(returning: false) }
                    for w in spaceWaiters { w.continuation.resume(throwing: error) }
                    if !wasAlreadyClosed {
                        onError?(error)
                    }
                    return
                }

                let (active, readySentWaiters, readySpaceWaiters, spaceCallback): (
                    [CheckedContinuation<Void, any Error>],
                    [FrameSentWaiter],
                    [SpaceWaiter],
                    (@Sendable () -> Void)?
                ) = state.withLock { s in
                    let wasBackpressured = s.isBackpressured
                    s.completedFrameID = batch.lastID
                    s.queuedBytes = max(0, s.queuedBytes - batch.byteCount)
                    s.inFlightFrames = max(0, s.inFlightFrames - batch.frames.count)
                    let active = s.activeContinuations
                    s.activeContinuations.removeAll(keepingCapacity: true)

                    var readySent: [FrameSentWaiter] = []
                    if !s.frameSentWaiters.isEmpty {
                        var remaining: [FrameSentWaiter] = []
                        remaining.reserveCapacity(s.frameSentWaiters.count)
                        for w in s.frameSentWaiters {
                            if w.targetID <= s.completedFrameID {
                                readySent.append(w)
                            } else {
                                remaining.append(w)
                            }
                        }
                        s.frameSentWaiters = remaining
                    }

                    var readySpace: [SpaceWaiter] = []
                    var notifySpace: (@Sendable () -> Void)? = nil
                    if !s.isBackpressured {
                        if !s.spaceWaiters.isEmpty {
                            readySpace = s.spaceWaiters
                            s.spaceWaiters.removeAll(keepingCapacity: true)
                        }
                        if wasBackpressured {
                            notifySpace = s.onSpaceAvailable
                        }
                    }
                    return (active, readySent, readySpace, notifySpace)
                }
                for c in active { c.resume() }
                for w in readySentWaiters { w.continuation.resume(returning: true) }
                for w in readySpaceWaiters { w.continuation.resume() }
                spaceCallback?()
            }
        }
    }

    private let transport: any ConnectionTransport
    private let loginConfig: LoginConfig
    private let cancelledSendDrainGrace: Duration
    private var serializer = PDUSerializer()
    /// Pre-login framer cap: the peer is unauthenticated, so keep the
    /// per-PDU allocation small (8× RFC 7143 §6.3's 8192-byte login text
    /// limit). Rebuilt at the negotiated MRDSL on the `.fullFeature`
    /// transition.
    static let loginPhaseSegmentLimit = 64 * 1024
    /// Upper bound on login round trips before we give up on the target.
    static let maxLoginRounds = 64
    /// Upper bound on a reassembled Text response. SendTargets replies are the
    /// large case and run to kilobytes on a big array, not megabytes.
    static let maxTextResponseBytes = 1 << 20
    /// Bounded tombstone ring for cancelled/rejected task ITTs whose late
    /// PDUs may still arrive after abort timeout or Reject (§11.5 / §11.17.1).
    static let maxRetiredTaskITTs = 4096
    /// Bounded FIFO queue for outbound responses dispatched asynchronously from
    /// `runReadLoop` so inbound PDU draining never deadlocks on send backpressure
    /// or the CmdSN window.
    static let maxReadLoopOutboundQueue = 1024
    /// Target wire batch size when serializing large multi-PDU R2T bursts.
    private static let r2tWireBatchBytes = 256 * 1024

    private enum ReadLoopOutboundAction {
        case r2tDataOut(
            itt: UInt32,
            lun: UInt64,
            ttt: UInt32,
            data: Data,
            range: Range<Int>,
            bufferOffsetBase: UInt32
        )
        case nopEcho(ttt: UInt32, lun: UInt64, payload: Data)
        case targetRequestedLogout(deadlineSeconds: UInt16)
    }

    private var deframer = PDUDeframer(maxDataSegmentLength: ISCSIConnection.loginPhaseSegmentLimit)
    public private(set) var parameters = OperationalParameters()
    /// Diagnostic counter for perf/regression tests: total targeted window
    /// waiter wakeups triggered by `wakeWindowWaiters()`.
    package private(set) var windowWakeupCount: UInt64 = 0

    private var state: State = .idle
    private var closeReason: ConnectionError?

    // Sequence numbers (RFC 7143 §10.1)
    private var cmdSN: UInt32
    private var maxCmdSN: UInt32
    private var expCmdSNSeen: UInt32 = 0
    private var expStatSN: UInt32 = 0

    // Outstanding operations by ITT
    private var pendingTasks: [UInt32: PendingTask] = [:]
    private var pendingPings: [UInt32: (frameID: UInt64, completion: Awaitable<Void>)] = [:]
    private var pendingTMFs: [UInt32: (frameID: UInt64, completion: Awaitable<TMFResponsePDU.Response>)] = [:]
    private var pendingText: [UInt32: (frameID: UInt64, buffer: Data, completion: Awaitable<TextParameters>)] = [:]
    private var pendingLogout: (frameID: UInt64, completion: Awaitable<LogoutResponsePDU>)?
    /// ITTs of pings/TMFs/text/tasks cancelled or rejected locally: late target
    /// replies already on the wire are absorbed instead of tearing the connection down.
    private var retiredPings: Set<UInt32> = []
    private var retiredTMFs: Set<UInt32> = []
    private var retiredText: Set<UInt32> = []
    private var retiredTaskITTs: Set<UInt32> = []
    private var retiredTaskOrder = FIFOQueue<UInt32>()
    private var nextITT: UInt32 = 1
    private var windowWaiters = FIFOQueue<WindowWaiter>()
    private var windowWakeupsPending = 0
    private let sendPipeline: OutboundSendPipeline
    private var closeWaiters: [CheckedContinuation<ConnectionError, Never>] = []

    private var readLoop: Task<Void, Never>?
    private var readLoopOutboundQueue = FIFOQueue<ReadLoopOutboundAction>()
    private var readLoopOutboundTask: Task<Void, Never>?
    /// Tracked window-waiting Text continuation tasks keyed by ITT so a
    /// CmdSN-window stall on Text continuations NEVER head-of-line blocks
    /// immediate/solicited R2T Data-Out or NOP-In echo responses.
    private var textContinuationTasks: [UInt32: Task<Void, Never>] = [:]

    public init(
        transport: any ConnectionTransport,
        login: LoginConfig,
        initialCmdSN: UInt32 = 1,
        cancelledSendDrainGrace: Duration = .seconds(2)
    ) {
        self.transport = transport
        self.sendPipeline = OutboundSendPipeline(transport: transport)
        self.loginConfig = login
        self.cmdSN = initialCmdSN
        self.maxCmdSN = initialCmdSN
        self.cancelledSendDrainGrace = cancelledSendDrainGrace

        self.sendPipeline.configureCallbacks(
            onError: { [weak self] error in
                Task { await self?.handleSendPipelineError(error) }
            },
            onSpaceAvailable: { [weak self] in
                Task { await self?.wakeWindowWaiters() }
            }
        )
    }

    private func handleSendPipelineError(_ error: any Error) async {
        await close(reason: .connectionLost("send failed: \(error)"))
    }

    // MARK: - Login

    /// Run the login exchange. On success the connection enters full-feature
    /// phase and the receive loop starts.
    public func login() async throws -> LoginResult {
        guard state == .idle else { throw ConnectionError.protocolError("login on used connection") }
        guard !(loginConfig.requiresAuthentication && loginConfig.chap == nil) else {
            throw ConnectionError.protocolError(
                "authentication required but no CHAP credentials were supplied")
        }

        var machine = LoginStateMachine(config: loginConfig, cmdSN: cmdSN)
        var request = machine.start()
        var rounds = 0
        while true {
            // Bounded: the unauthenticated peer decides when login ends, and
            // empty C-bit continuations spin forever without ever hitting the
            // text-buffer cap. A round count, not a clock — deterministic on
            // slow links, and this actor has no timeout policy.
            rounds += 1
            guard rounds <= Self.maxLoginRounds else {
                let error = NegotiationError.protocolViolation(
                    "login did not complete within \(Self.maxLoginRounds) round trips")
                await close(reason: .loginFailed(error))
                throw ConnectionError.loginFailed(error)
            }
            try await sendAndAwaitRaw(serializer.serialize(request))
            let response = try await receiveLoginResponse()
            let outcome: LoginStateMachine.Outcome
            do {
                outcome = try machine.receive(response)
            } catch let error as NegotiationError {
                await close(reason: .loginFailed(error))
                throw ConnectionError.loginFailed(error)
            }
            switch outcome {
            case .send(let next):
                request = next
            case .redirect(let address, let permanent):
                await close(reason: .redirected(address: address, permanent: permanent))
                throw ConnectionError.redirected(address: address, permanent: permanent)
            case .success(let result):
                parameters = result.parameters
                expStatSN = result.expStatSN
                maxCmdSN = result.maxCmdSN
                expCmdSNSeen = result.expCmdSN
                // Login is always digest-free; digests turn on now.
                let digests = DigestConfig(
                    headerDigest: parameters.headerDigest,
                    dataDigest: parameters.dataDigest
                )
                serializer = PDUSerializer(digests: digests)
                deframer = PDUDeframer(
                    digests: digests,
                    maxDataSegmentLength: Int(parameters.initiatorMaxRecvDataSegmentLength)
                )
                state = .fullFeature
                startReadLoop()
                return result
            }
        }
    }

    /// Synchronous-style PDU pull used only during login (no read loop yet).
    private func receiveLoginResponse() async throws -> LoginResponsePDU {
        while true {
            if let raw = try deframer.next() {
                guard case .loginResponse(let resp) = try AnyPDU.decode(raw) else {
                    throw ConnectionError.protocolError("non-login PDU during login")
                }
                return resp
            }
            guard let chunk = try await transport.receive() else {
                await close(reason: .connectionLost("EOF during login"))
                throw ConnectionError.connectionLost("EOF during login")
            }
            deframer.append(chunk)
        }
    }

    // MARK: - Full-feature phase API

    /// Execute one SCSI task to completion.
    public func execute(_ task: SCSITask) async throws -> SCSITaskResult {
        let holdsPermit = try await waitForCommandSlot()

        let itt = allocateITT()
        let myCmdSN = cmdSN
        cmdSN &+= 1
        consumeWindowPermit(holdsPermit)

        let pending = PendingTask(task: task, cmdSN: myCmdSN)
        pendingTasks[itt] = pending

        let wireBytes: Data
        switch task.direction {
        case .none:
            wireBytes = serializer.serializeSCSICommand(
                read: false,
                write: false,
                attribute: task.attribute,
                lun: task.lun,
                initiatorTaskTag: itt,
                expectedDataTransferLength: 0,
                cmdSN: myCmdSN,
                expStatSN: expStatSN,
                cdb: task.cdb
            )
        case .read(let expected):
            wireBytes = serializer.serializeSCSICommand(
                read: expected > 0,
                write: false,
                attribute: task.attribute,
                lun: task.lun,
                initiatorTaskTag: itt,
                expectedDataTransferLength: expected,
                cmdSN: myCmdSN,
                expStatSN: expStatSN,
                cdb: task.cdb
            )
        case .write(let data):
            // Unsolicited data: immediate payload in the command PDU, then
            // Data-Out PDUs, together capped at FirstBurstLength.
            let firstBurst = Int(parameters.firstBurstLength)
            let targetMRDSL = Int(parameters.targetMaxRecvDataSegmentLength)
            let immediateLength = (parameters.immediateData && !data.isEmpty)
                ? min(firstBurst, targetMRDSL, data.count)
                : 0
            let unsolicitedEnd = (parameters.canSendUnsolicitedDataOut && immediateLength < min(firstBurst, data.count))
                ? min(firstBurst, data.count)
                : immediateLength
            wireBytes = serializer.serializeSCSICommand(
                read: false,
                write: true,
                attribute: task.attribute,
                lun: task.lun,
                initiatorTaskTag: itt,
                expectedDataTransferLength: UInt32(data.count),
                cmdSN: myCmdSN,
                expStatSN: expStatSN,
                cdb: task.cdb,
                writeData: data,
                immediateLength: immediateLength,
                unsolicitedEnd: unsolicitedEnd,
                targetMRDSL: targetMRDSL
            )
        }

        do {
            pending.sendFrameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            pendingTasks.removeValue(forKey: itt)
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }

        return try await withTaskCancellationHandler {
            try await suspend(pending.completion)
        } onCancel: {
            Task { await self.handleTaskCancelled(itt: itt) }
        }
    }

    /// Execute a task and require GOOD status, else throw with sense attached.
    public func executeChecked(_ task: SCSITask) async throws -> SCSITaskResult {
        let result = try await execute(task)
        guard result.isGood else {
            throw SessionError.commandFailed(
                summary: String(format: "SCSI status 0x%02X", result.status),
                detail: result.sense.flatMap(SenseData.init)?.description
            )
        }
        return result
    }

    /// NOP-Out ping; resolves when the echo NOP-In arrives.
    public func ping(payload: Data = Data()) async throws {
        try await waitForImmediateSendReady()

        let itt = allocateITT()
        let completion = Awaitable<Void>()

        var nop = NopOutPDU()
        nop.immediate = true
        nop.initiatorTaskTag = itt
        nop.targetTransferTag = 0xFFFF_FFFF
        nop.cmdSN = cmdSN // immediate: window not consumed
        nop.expStatSN = expStatSN
        nop.dataSegment = payload
        let wireBytes = serializer.serialize(nop)

        let frameID: UInt64
        do {
            frameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
        pendingPings[itt] = (frameID: frameID, completion: completion)

        try await withTaskCancellationHandler {
            try await suspend(completion)
        } onCancel: {
            Task { await self.cancelPing(itt: itt) }
        }
    }

    private func cancelPing(itt: UInt32) async {
        guard let entry = pendingPings[itt] else { return }
        guard await ensureFrameDrainedBeforeCancel(entry.frameID) else { return }
        guard let current = pendingPings.removeValue(forKey: itt) else { return }
        retiredPings.insert(itt)
        current.completion.complete(.failure(CancellationError()))
    }

    /// Issue a task management function and await the target's response.
    /// For ABORT TASK, `refCmdSN` 0 resolves to the outstanding command's
    /// CmdSN; pass it explicitly for a task no longer tracked (§11.5.5).
    public func taskManagement(
        _ function: TMFRequestPDU.Function,
        lun: UInt64,
        referencedTaskTag: UInt32 = 0xFFFF_FFFF,
        refCmdSN: UInt32 = 0
    ) async throws -> TMFResponsePDU.Response {
        try await waitForImmediateSendReady()

        let itt = allocateITT()
        let completion = Awaitable<TMFResponsePDU.Response>()

        var tmf = TMFRequestPDU()
        tmf.immediate = true
        tmf.function = function
        tmf.lun = lun
        tmf.initiatorTaskTag = itt
        tmf.referencedTaskTag = referencedTaskTag
        // Callers aborting a still-outstanding command can't know its CmdSN;
        // resolve it here (§11.5.5) rather than sending the reserved 0.
        if function == .abortTask && refCmdSN == 0,
           let pending = pendingTasks[referencedTaskTag] {
            tmf.refCmdSN = pending.cmdSN
        } else {
            tmf.refCmdSN = refCmdSN
        }
        tmf.cmdSN = cmdSN
        tmf.expStatSN = expStatSN
        let wireBytes = serializer.serialize(tmf)

        let frameID: UInt64
        do {
            frameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
        pendingTMFs[itt] = (frameID: frameID, completion: completion)

        return try await withTaskCancellationHandler {
            try await suspend(completion)
        } onCancel: {
            Task { await self.cancelTMF(itt: itt) }
        }
    }

    private func cancelTMF(itt: UInt32) async {
        guard let entry = pendingTMFs[itt] else { return }
        guard await ensureFrameDrainedBeforeCancel(entry.frameID) else { return }
        guard let current = pendingTMFs.removeValue(forKey: itt) else { return }
        retiredTMFs.insert(itt)
        current.completion.complete(.failure(CancellationError()))
    }

    /// Text negotiation exchange (SendTargets etc.), reassembling multi-PDU
    /// responses (F=0 and C=1 continuations) from the target.
    public func textExchange(_ params: TextParameters) async throws -> TextParameters {
        let holdsPermit = try await waitForCommandSlot()

        let itt = allocateITT()
        let myCmdSN = cmdSN
        cmdSN &+= 1
        consumeWindowPermit(holdsPermit)

        let completion = Awaitable<TextParameters>()
        var req = TextRequestPDU()
        req.initiatorTaskTag = itt
        req.targetTransferTag = 0xFFFF_FFFF
        req.cmdSN = myCmdSN
        req.expStatSN = expStatSN
        req.dataSegment = params.encode()
        let wireBytes = serializer.serialize(req)

        let frameID: UInt64
        do {
            frameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
        pendingText[itt] = (frameID: frameID, buffer: Data(), completion: completion)

        return try await withTaskCancellationHandler {
            try await suspend(completion)
        } onCancel: {
            Task { await self.cancelText(itt: itt) }
        }
    }

    private func cancelText(itt: UInt32) async {
        textContinuationTasks.removeValue(forKey: itt)?.cancel()
        guard let entry = pendingText[itt] else { return }
        guard await ensureFrameDrainedBeforeCancel(entry.frameID) else { return }
        guard let current = pendingText.removeValue(forKey: itt) else { return }
        retiredText.insert(itt)
        current.completion.complete(.failure(CancellationError()))
    }

    /// Clean logout. Returns Time2Wait/Time2Retain from the target.
    public func logout(reason: LogoutRequestPDU.Reason = .closeSession) async throws -> LogoutResponsePDU {
        try await waitForImmediateSendReady()

        let completion = Awaitable<LogoutResponsePDU>()
        var req = LogoutRequestPDU()
        req.immediate = true
        req.reason = reason
        req.initiatorTaskTag = allocateITT()
        req.cid = loginConfig.cid
        req.cmdSN = cmdSN
        req.expStatSN = expStatSN
        let wireBytes = serializer.serialize(req)

        let frameID: UInt64
        do {
            frameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
        pendingLogout = (frameID: frameID, completion: completion)

        let response = try await withTaskCancellationHandler {
            try await suspend(completion)
        } onCancel: {
            Task { await self.cancelLogout(completion) }
        }
        await close(reason: .closed)
        return response
    }

    private func cancelLogout(_ expected: Awaitable<LogoutResponsePDU>) async {
        guard let current = pendingLogout, current.completion === expected else { return }
        guard await ensureFrameDrainedBeforeCancel(current.frameID) else { return }
        guard pendingLogout?.completion === expected else { return }
        pendingLogout = nil
        expected.complete(.failure(CancellationError()))
    }

    /// Await connection teardown (the session layer's recovery trigger).
    public func waitClosed() async -> ConnectionError {
        if state == .closed { return closeReason ?? .closed }
        return await withCheckedContinuation { c in
            closeWaiters.append(c)
        }
    }

    public func close() async {
        await close(reason: .closed)
    }

    // MARK: - Internals

    private func suspend<V: Sendable>(_ box: Awaitable<V>) async throws -> V {
        if let buffered = box.buffered {
            box.buffered = nil
            return try buffered.get()
        }
        return try await withCheckedThrowingContinuation { box.continuation = $0 }
    }

    private func ensureOpen() throws {
        guard state == .fullFeature else {
            throw closeReason ?? ConnectionError.closed
        }
    }

    private func allocateITT() -> UInt32 {
        var candidate = nextITT
        for _ in 0 ..< 4096 {
            if candidate != 0xFFFF_FFFF,
               pendingTasks[candidate] == nil,
               pendingPings[candidate] == nil,
               pendingTMFs[candidate] == nil,
               pendingText[candidate] == nil,
               !retiredTaskITTs.contains(candidate)
            {
                break
            }
            candidate &+= 1
            if candidate == 0 || candidate == 0xFFFF_FFFF { candidate = 1 }
        }
        nextITT = candidate &+ 1
        if nextITT == 0 || nextITT == 0xFFFF_FFFF { nextITT = 1 }
        return candidate
    }

    private func recordRetiredTaskITT(_ itt: UInt32) {
        guard retiredTaskITTs.insert(itt).inserted else { return }
        retiredTaskOrder.append(itt)
        if retiredTaskOrder.count > Self.maxRetiredTaskITTs,
           let evicted = retiredTaskOrder.popFirst()
        {
            retiredTaskITTs.remove(evicted)
        }
    }

    /// Number of currently open non-immediate `CmdSN` slots in `[cmdSN, maxCmdSN]`.
    private var openWindowSlots: Int {
        guard state == .fullFeature, Serial.lte(cmdSN, maxCmdSN) else { return 0 }
        let diff = UInt64(maxCmdSN &- cmdSN) + 1
        return Int(min(diff, UInt64(Int.max)))
    }

    /// Wakes ONLY as many queued window waiters as there are newly available
    /// `CmdSN` slots (minus already-woken permits in flight), eliminating
    /// O(waiters^2) thundering-herd wakeups when `MaxCmdSN` advances one slot
    /// at a time.
    private func wakeWindowWaiters() {
        guard state == .fullFeature, !windowWaiters.isEmpty, !sendPipeline.isBackpressured else {
            return
        }
        let available = openWindowSlots - windowWakeupsPending
        guard available > 0 else { return }
        let toWake = min(available, windowWaiters.count)
        for _ in 0 ..< toWake {
            guard let waiter = windowWaiters.popFirst() else { break }
            waiter.grantedPermit = true
            windowWakeupsPending += 1
            windowWakeupCount &+= 1
            waiter.awaitable.complete(.success(()))
        }
    }

    @inline(__always)
    private func consumeWindowPermit(_ holdsPermit: Bool) {
        if holdsPermit && windowWakeupsPending > 0 {
            windowWakeupsPending -= 1
        }
    }

    private func releaseWindowPermit(wakeNext: Bool = true) {
        guard state == .fullFeature else { return }
        if windowWakeupsPending > 0 {
            windowWakeupsPending -= 1
        }
        if wakeNext {
            wakeWindowWaiters()
        }
    }

    /// Blocks until `state == .fullFeature`, the CmdSN window admits one new
    /// non-immediate command, and the outbound pipeline is below backpressure.
    /// Zero suspension on the fast path. Cancellation-aware and deadlock-free.
    private func waitForCommandSlot(
        shouldContinue: () -> Bool = { true }
    ) async throws -> Bool {
        var holdsPermit = false
        do {
            while true {
                try ensureOpen()
                try Task.checkCancellation()
                guard shouldContinue() else {
                    if holdsPermit { releaseWindowPermit() }
                    return false
                }

                if sendPipeline.isBackpressured {
                    if holdsPermit {
                        releaseWindowPermit(wakeNext: false)
                        holdsPermit = false
                    }
                    try await sendPipeline.waitForSpace()
                    continue
                }

                let windowReady = holdsPermit
                    ? Serial.lte(cmdSN, maxCmdSN)
                    : (windowWaiters.isEmpty && openWindowSlots > windowWakeupsPending)

                if !windowReady {
                    if holdsPermit {
                        releaseWindowPermit()
                        holdsPermit = false
                    }
                    let waiter = WindowWaiter()
                    windowWaiters.append(waiter)
                    do {
                        try await withTaskCancellationHandler {
                            try await suspend(waiter.awaitable)
                        } onCancel: {
                            Task { await self.cancelWindowWaiter(waiter) }
                        }
                    } catch {
                        if waiter.grantedPermit {
                            releaseWindowPermit()
                        }
                        throw error
                    }
                    holdsPermit = waiter.grantedPermit
                    continue
                }

                return holdsPermit
            }
        } catch {
            if holdsPermit {
                releaseWindowPermit()
            }
            throw error
        }
    }

    private func waitForImmediateSendReady() async throws {
        while true {
            try ensureOpen()
            try Task.checkCancellation()
            if sendPipeline.isBackpressured {
                try await sendPipeline.waitForSpace()
                continue
            }
            return
        }
    }

    private func cancelWindowWaiter(_ waiter: WindowWaiter) {
        if let removed = windowWaiters.removeFirst(where: { $0 === waiter }) {
            removed.awaitable.complete(.failure(CancellationError()))
        }
    }

    /// Ensures a committed frame has finished sending before proceeding with
    /// local task cancellation. If the send stays wedged past
    /// `cancelledSendDrainGrace`, tears down the connection cleanly.
    /// Returns `true` if the frame drained (caller may proceed with cancel),
    /// or `false` if the connection closed / timed out.
    private func ensureFrameDrainedBeforeCancel(_ frameID: UInt64) async -> Bool {
        guard state == .fullFeature else { return false }
        if frameID == 0 || sendPipeline.isFrameSent(frameID) {
            return true
        }
        let drained = await sendPipeline.waitForFrameSent(frameID, timeout: cancelledSendDrainGrace)
        if !drained {
            if state == .fullFeature && !sendPipeline.isFrameSent(frameID) {
                await close(reason: .connectionLost("send stalled after caller cancellation"))
            }
            return false
        }
        return state == .fullFeature
    }

    private func sendAndAwaitRaw(_ bytes: Data) async throws {
        if state == .closed {
            throw closeReason ?? ConnectionError.closed
        }
        do {
            try await sendPipeline.sendAndAwait(bytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
    }

    private func startReadLoop() {
        readLoop = Task { [weak self] in
            await self?.runReadLoop()
        }
    }

    private func enqueueReadLoopOutbound(_ action: ReadLoopOutboundAction) throws {
        guard readLoopOutboundQueue.count < Self.maxReadLoopOutboundQueue else {
            throw ConnectionError.protocolError("outbound response queue overflow")
        }
        readLoopOutboundQueue.append(action)
        if readLoopOutboundTask == nil {
            readLoopOutboundTask = Task { [weak self] in
                await self?.drainReadLoopOutbound()
            }
        }
    }

    private func drainReadLoopOutbound() async {
        while state == .fullFeature, let action = readLoopOutboundQueue.popFirst() {
            do {
                switch action {
                case let .r2tDataOut(itt, lun, ttt, data, range, bufferOffsetBase):
                    try await sendR2TDataOutSequence(
                        itt: itt,
                        lun: lun,
                        ttt: ttt,
                        data: data,
                        range: range,
                        bufferOffsetBase: bufferOffsetBase
                    )
                case let .nopEcho(ttt, lun, payload):
                    if state == .closed { throw closeReason ?? ConnectionError.closed }
                    var reply = NopOutPDU()
                    reply.immediate = true
                    reply.initiatorTaskTag = 0xFFFF_FFFF
                    reply.targetTransferTag = ttt
                    reply.lun = lun
                    reply.cmdSN = cmdSN
                    reply.expStatSN = expStatSN
                    reply.dataSegment = payload
                    try await sendAndAwaitRaw(serializer.serialize(reply))
                case let .targetRequestedLogout(deadlineSeconds):
                    try await sendTargetRequestedLogout(deadlineSeconds: deadlineSeconds)
                }
            } catch let error as ConnectionError {
                readLoopOutboundTask = nil
                await close(reason: error)
                return
            } catch {
                readLoopOutboundTask = nil
                await close(reason: .connectionLost("\(error)"))
                return
            }
        }
        readLoopOutboundTask = nil
    }

    private func runReadLoop() async {
        do {
            while state == .fullFeature {
                guard let chunk = try await transport.receive() else {
                    await close(reason: .connectionLost("EOF"))
                    return
                }
                try deframer.drain(chunk) { pdu in
                    try self.handleBorrowed(pdu)
                }
            }
        } catch let error as PDUError {
            await close(reason: .protocolError("\(error)"))
        } catch let error as ConnectionError {
            await close(reason: error)
        } catch {
            await close(reason: .connectionLost("\(error)"))
        }
    }

    /// Zero-allocation hot-path dispatcher for `BorrowedPDU` views yielded by
    /// `PDUDeframer.drain(_:_:)`. Handles the three high-frequency data-path
    /// target opcodes (`.scsiDataIn`, `.scsiResponse`, `.r2t`) directly from
    /// raw BHS/data pointers; cold control opcodes materialize to `RawPDU` and
    /// delegate to `handle(_:)`.
    private func handleBorrowed(_ pdu: BorrowedPDU) throws {
        guard let opcode = pdu.opcode else {
            throw PDUError.unknownOpcode(pdu.opcodeByte)
        }
        switch opcode {
        case .scsiDataIn:
            try handleBorrowedDataIn(pdu)
        case .scsiResponse:
            try handleBorrowedSCSIResponse(pdu)
        case .r2t:
            try handleBorrowedR2T(pdu)
        default:
            try handle(pdu.materialize())
        }
    }

    private func handleBorrowedSCSIResponse(_ pdu: BorrowedPDU) throws {
        let f = pdu.u8(1)
        guard (f & 0x80) != 0 else {
            throw PDUError.malformed("SCSI Response bit 7 must be 1")
        }
        let responseCode = pdu.u8(2)
        guard let response = SCSIResponsePDU.Response(code: responseCode) else {
            throw PDUError.malformed("SCSI response code \(responseCode)")
        }
        let residualOverflow = (f & 0x04) != 0
        let residualUnderflow = (f & 0x02) != 0
        let status = pdu.u8(3)
        let itt = pdu.beU32(16)
        let statSN = pdu.beU32(24)
        let expCmdSN = pdu.beU32(28)
        let maxCmdSN = pdu.beU32(32)
        let residualCount = pdu.beU32(44)

        try advanceStatSN(statSN)
        updateWindow(expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)

        guard let pending = pendingTasks.removeValue(forKey: itt) else {
            if retiredTaskITTs.remove(itt) != nil {
                return
            }
            throw ConnectionError.protocolError("SCSI response for unknown ITT \(itt)")
        }
        if pending.terminated { return }
        guard response == .commandCompleted else {
            pending.completion.complete(.failure(ConnectionError.protocolError("target failure response")))
            return
        }

        var result = SCSITaskResult(status: status)
        result.residualCount = residualCount
        result.residualIsOverflow = residualOverflow
        if case .read(let expected) = pending.task.direction {
            var valid = Int(expected)
            if residualUnderflow {
                valid -= Int(min(residualCount, expected))
            }
            if status == 0x00 && pending.receivedBytes != valid {
                throw ConnectionError.protocolError(
                    "read completed GOOD with \(pending.receivedBytes) of \(valid) bytes delivered")
            }
            if pending.hasReadBuffer {
                let buf = pending.readBuffer
                pending.readBuffer = Data()
                if valid == buf.count {
                    result.data = buf
                } else if valid < buf.count {
                    result.data = buf.prefix(valid)
                } else {
                    var padded = buf
                    padded.append(contentsOf: repeatElement(UInt8(0), count: valid - buf.count))
                    result.data = padded
                }
            } else {
                result.data = Data()
            }
        }
        if status == 0x02, pdu.data.count >= 2 {
            let senseLen = Int(UInt16(bigEndian: pdu.data.loadUnaligned(fromByteOffset: 0, as: UInt16.self)))
            if pdu.data.count >= 2 + senseLen {
                result.sense = senseLen > 0
                    ? Data(bytes: pdu.data.baseAddress!.advanced(by: 2), count: senseLen)
                    : Data()
            }
        }
        pending.completion.complete(.success(result))
    }

    private func handleBorrowedDataIn(_ pdu: BorrowedPDU) throws {
        let f = pdu.u8(1)
        let final = (f & 0x80) != 0
        let residualOverflow = (f & 0x04) != 0
        let residualUnderflow = (f & 0x02) != 0
        let statusPresent = (f & 0x01) != 0
        if statusPresent && !final {
            throw PDUError.malformed("S bit requires F bit")
        }
        let status = pdu.u8(3)
        let itt = pdu.beU32(16)
        let statSN = pdu.beU32(24)
        let expCmdSN = pdu.beU32(28)
        let maxCmdSN = pdu.beU32(32)
        let dataSN = pdu.beU32(36)
        let bufferOffset = pdu.beU32(40)
        let residualCount = pdu.beU32(44)

        updateWindow(expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)
        if statusPresent { try advanceStatSN(statSN) }

        guard let pending = pendingTasks[itt] else {
            if retiredTaskITTs.contains(itt) {
                if statusPresent {
                    retiredTaskITTs.remove(itt)
                }
                return
            }
            throw ConnectionError.protocolError("Data-In for unknown ITT \(itt)")
        }
        if pending.terminated {
            if statusPresent { pendingTasks.removeValue(forKey: itt) }
            return
        }
        guard case .read(let expected) = pending.task.direction else {
            throw ConnectionError.protocolError("Data-In for non-read task")
        }
        guard dataSN == pending.nextDataSN else {
            throw ConnectionError.protocolError(
                "Data-In DataSN \(dataSN), expected \(pending.nextDataSN)")
        }
        pending.nextDataSN &+= 1
        let offset = Int(bufferOffset)
        guard offset == pending.receivedBytes else {
            throw ConnectionError.protocolError(
                "Data-In at offset \(offset), expected \(pending.receivedBytes)")
        }
        let segLen = pdu.data.count
        let end = offset + segLen
        guard end <= Int(expected) else {
            throw ConnectionError.protocolError(
                "Data-In outside read buffer (offset \(offset), \(segLen) bytes)")
        }

        // Single-PDU phase-collapsed fast path: copies payload once straight
        // from the inbound buffer into `result.data` (0-based `startIndex`,
        // zero zero-fill, zero intermediate `Data`).
        if statusPresent && offset == 0 && !pending.hasReadBuffer {
            pending.receivedBytes = end
            pendingTasks.removeValue(forKey: itt)
            var result = SCSITaskResult(status: status)
            result.residualCount = residualCount
            result.residualIsOverflow = residualOverflow
            var valid = Int(expected)
            if residualUnderflow {
                valid -= Int(min(residualCount, expected))
            }
            if status == 0x00 && pending.receivedBytes != valid {
                throw ConnectionError.protocolError(
                    "read completed GOOD with \(pending.receivedBytes) of \(valid) bytes delivered")
            }
            if valid == segLen {
                result.data = segLen > 0 ? Data(bytes: pdu.data.baseAddress!, count: segLen) : Data()
            } else if valid < segLen {
                result.data = valid > 0 ? Data(bytes: pdu.data.baseAddress!, count: valid) : Data()
            } else {
                var buf = Data(capacity: valid)
                if segLen > 0 { buf.append(contentsOf: pdu.data) }
                buf.append(contentsOf: repeatElement(UInt8(0), count: valid - segLen))
                result.data = buf
            }
            pending.completion.complete(.success(result))
            return
        }

        // Multi-PDU (or non-phase-collapsed) reassembly: pre-reserve capacity
        // once (no zero-fill) and append directly in-place on `pending.readBuffer`
        // so refcount stays 1 (eliminating O(N^2) CoW copies across segments).
        if !pending.hasReadBuffer {
            pending.readBuffer = Data(capacity: Int(expected))
            pending.hasReadBuffer = true
        }
        if segLen > 0 {
            pending.readBuffer.append(contentsOf: pdu.data)
        }
        pending.receivedBytes = end

        if statusPresent {
            pendingTasks.removeValue(forKey: itt)
            var result = SCSITaskResult(status: status)
            result.residualCount = residualCount
            result.residualIsOverflow = residualOverflow
            var valid = Int(expected)
            if residualUnderflow {
                valid -= Int(min(residualCount, expected))
            }
            if status == 0x00 && pending.receivedBytes != valid {
                throw ConnectionError.protocolError(
                    "read completed GOOD with \(pending.receivedBytes) of \(valid) bytes delivered")
            }
            let buf = pending.readBuffer
            pending.readBuffer = Data()
            if valid == buf.count {
                result.data = buf
            } else if valid < buf.count {
                result.data = buf.prefix(valid)
            } else {
                var padded = buf
                padded.append(contentsOf: repeatElement(UInt8(0), count: valid - buf.count))
                result.data = padded
            }
            pending.completion.complete(.success(result))
        }
    }

    private func handleBorrowedR2T(_ pdu: BorrowedPDU) throws {
        let itt = pdu.beU32(16)
        let ttt = pdu.beU32(20)
        if ttt == 0xFFFF_FFFF {
            throw PDUError.malformed("R2T TTT must not be 0xffffffff")
        }
        let expCmdSN = pdu.beU32(28)
        let maxCmdSN = pdu.beU32(32)
        let r2tSN = pdu.beU32(36)
        let bufferOffset = pdu.beU32(40)
        let desiredLength = pdu.beU32(44)
        if desiredLength == 0 {
            throw PDUError.malformed("R2T desired length 0")
        }

        updateWindow(expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)

        guard let pending = pendingTasks[itt] else {
            throw ConnectionError.protocolError("R2T for unknown ITT \(itt)")
        }
        guard case .write(let data) = pending.task.direction else {
            throw ConnectionError.protocolError("R2T for non-write task")
        }
        // §11.8.3: R2TSN numbering is sequential for the task.
        guard r2tSN == pending.nextR2TSN else {
            throw ConnectionError.protocolError(
                "R2T R2TSN \(r2tSN), expected \(pending.nextR2TSN)")
        }
        pending.nextR2TSN &+= 1
        let start = Int(bufferOffset)
        let length = Int(desiredLength)
        // §11.8: an R2T must not solicit more than MaxBurstLength, and
        // honoring one would make us violate the send-side MUST of §13.12.
        guard length <= Int(parameters.maxBurstLength) else {
            throw ConnectionError.protocolError(
                "R2T requests \(length) bytes, MaxBurstLength is \(parameters.maxBurstLength)")
        }
        guard start + length <= data.count else {
            throw ConnectionError.protocolError("R2T requests bytes beyond write buffer")
        }
        // Reference the immutable write `Data` by 0-based byte range rather
        // than copying `slice` up front; `sendR2TDataOutSequence` writes bytes
        // straight into the framed wire buffer in one pass.
        try enqueueReadLoopOutbound(.r2tDataOut(
            itt: itt,
            lun: pending.task.lun,
            ttt: ttt,
            data: data,
            range: start ..< (start + length),
            bufferOffsetBase: bufferOffset
        ))
    }

    private func handle(_ raw: RawPDU) throws {
        let pdu = try AnyPDU.decode(raw)
        switch pdu {
        case .nopIn(let nop):
            updateWindow(expCmdSN: nop.expCmdSN, maxCmdSN: nop.maxCmdSN)
            try handleNopIn(nop)
        case .tmfResponse(let resp):
            try advanceStatSN(resp.statSN)
            updateWindow(expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
            if let entry = pendingTMFs.removeValue(forKey: resp.initiatorTaskTag) {
                entry.completion.complete(.success(resp.response))
            } else if retiredTMFs.remove(resp.initiatorTaskTag) == nil {
                throw ConnectionError.protocolError("TMF response for unknown ITT")
            }
        case .textResponse(let resp):
            try advanceStatSN(resp.statSN)
            updateWindow(expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
            try handleTextResponse(resp)
        case .logoutResponse(let resp):
            try advanceStatSN(resp.statSN)
            updateWindow(expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
            guard let entry = pendingLogout else {
                throw ConnectionError.protocolError("unsolicited logout response")
            }
            pendingLogout = nil
            entry.completion.complete(.success(resp))
        case .asyncMessage(let msg):
            try advanceStatSN(msg.statSN)
            updateWindow(expCmdSN: msg.expCmdSN, maxCmdSN: msg.maxCmdSN)
            switch msg.event {
            case .logoutRequest:
                // §11.9.1 event 1: the initiator MUST honor the demand by
                // issuing a Logout (within Parameter3 seconds), not by
                // silently dropping TCP.
                try honorTargetLogoutRequest(deadlineSeconds: msg.parameter3)
            case .sessionDropNotification, .connectionDropNotification:
                // The target is dropping us either way; nothing to send.
                throw ConnectionError.targetRequestedLogout
            default:
                break
            }
        case .reject(let reject):
            try advanceStatSN(reject.statSN)
            updateWindow(expCmdSN: reject.expCmdSN, maxCmdSN: reject.maxCmdSN)
            try handleReject(reject)
        case .loginResponse:
            throw ConnectionError.protocolError("login response in full-feature phase")
        case .scsiResponse, .scsiDataIn, .r2t:
            // Handled via `handleBorrowed` fast path above.
            throw ConnectionError.protocolError("unexpected fallback dispatch for data-path PDU")
        default:
            throw ConnectionError.protocolError("unexpected initiator-opcode PDU from target")
        }
    }

    /// Status-bearing PDUs must carry exactly the next StatSN (at ERL0 a gap
    /// or regression means lost/replayed status — fatal for the connection).
    private func advanceStatSN(_ statSN: UInt32) throws {
        guard statSN == expStatSN else {
            throw ConnectionError.protocolError("StatSN \(statSN), expected \(expStatSN)")
        }
        expStatSN &+= 1
    }

    private func updateWindow(expCmdSN: UInt32, maxCmdSN newMax: UInt32) {
        if Serial.lt(expCmdSNSeen, expCmdSN) { expCmdSNSeen = expCmdSN }
        if Serial.lt(maxCmdSN, newMax) {
            maxCmdSN = newMax
            wakeWindowWaiters()
        }
    }

    /// Serializes an R2T `Data-Out` sequence directly from `data[range]` into
    /// bounded wire batches (up to `r2tWireBatchBytes`, aligned to whole target
    /// MRDSL segments) so a 256 KiB R2T burst goes out in one allocation and
    /// one transport write instead of per-chunk copies and round-trips.
    private func sendR2TDataOutSequence(
        itt: UInt32,
        lun: UInt64,
        ttt: UInt32,
        data: Data,
        range: Range<Int>,
        bufferOffsetBase: UInt32
    ) async throws {
        let segSize = max(1, Int(parameters.targetMaxRecvDataSegmentLength))
        let batchPayloadLimit = max(segSize, (Self.r2tWireBatchBytes / segSize) * segSize)
        var dataSN: UInt32 = 0
        var offset = 0
        let total = range.count
        while offset < total {
            if state == .closed {
                throw closeReason ?? ConnectionError.closed
            }
            let end = min(offset + batchPayloadLimit, total)
            let subRange = (range.lowerBound + offset) ..< (range.lowerBound + end)
            let (wire, count) = serializer.serializeDataOutSequence(
                itt: itt,
                lun: lun,
                ttt: ttt,
                expStatSN: expStatSN,
                data: data,
                range: subRange,
                bufferOffsetBase: bufferOffsetBase &+ UInt32(offset),
                maxSegmentLength: segSize,
                startingDataSN: dataSN,
                markFinalPDU: end == total
            )
            try await sendAndAwaitRaw(wire)
            dataSN &+= count
            offset = end
        }
    }

    private func handleNopIn(_ nop: NopInPDU) throws {
        if nop.initiatorTaskTag != 0xFFFF_FFFF {
            // Echo of one of our pings — but only if we actually sent one.
            if let entry = pendingPings.removeValue(forKey: nop.initiatorTaskTag) {
                try advanceStatSN(nop.statSN)
                entry.completion.complete(.success(()))
            } else if retiredPings.remove(nop.initiatorTaskTag) != nil {
                // Ping cancelled locally; the echo is conforming — absorb it.
                try advanceStatSN(nop.statSN)
            } else {
                throw ConnectionError.protocolError("NOP-In echo for unknown ITT")
            }
        } else if nop.isPing {
            // Target-initiated ping: MUST echo the TTT, LUN, and payload —
            // the payload clipped to what the target can receive (§11.18.3).
            let payload = Data(
                nop.dataSegment.prefix(Int(parameters.targetMaxRecvDataSegmentLength)))
            try enqueueReadLoopOutbound(.nopEcho(
                ttt: nop.targetTransferTag,
                lun: nop.lun,
                payload: payload
            ))
        }
        // Else: both tags reserved — a pure ExpCmdSN/MaxCmdSN update
        // (§11.19.1); the window was already folded in by handle().
    }

    private func handleTextResponse(_ resp: TextResponsePDU) throws {
        guard var entry = pendingText[resp.initiatorTaskTag] else {
            if retiredText.contains(resp.initiatorTaskTag) {
                if resp.final {
                    retiredText.remove(resp.initiatorTaskTag)
                } else {
                    retiredText.remove(resp.initiatorTaskTag)
                    throw ConnectionError.connectionLost("cancelled multi-PDU text exchange")
                }
                return
            }
            throw ConnectionError.protocolError("text response for unknown ITT")
        }
        entry.buffer.append(resp.dataSegment)
        // Bounded: the target decides when a continued sequence ends.
        guard entry.buffer.count <= Self.maxTextResponseBytes else {
            pendingText.removeValue(forKey: resp.initiatorTaskTag)
            let error = ConnectionError.protocolError(
                "text response exceeded \(Self.maxTextResponseBytes) bytes")
            entry.completion.complete(.failure(error))
            throw error
        }
        if !resp.final {
            // F=0 continues the exchange, with or without C=1. §11.11.4:
            // a non-final response carries a valid TTT, and the empty F=1
            // follow-up copies the TTT and the LUN.
            guard resp.targetTransferTag != 0xFFFF_FFFF else {
                throw ConnectionError.protocolError("non-final text response with reserved TTT")
            }
            pendingText[resp.initiatorTaskTag] = entry
            // Dispatch on a dedicated tracked per-ITT task so `waitForCommandSlot()`
            // NEVER blocks `runReadLoop` OR head-of-line blocks `readLoopOutboundQueue`
            // (R2T Data-Out / NOP-In echo responses that may be required to advance MaxCmdSN).
            let itt = resp.initiatorTaskTag
            let ttt = resp.targetTransferTag
            let lun = resp.lun
            textContinuationTasks[itt]?.cancel()
            textContinuationTasks[itt] = Task { [weak self] in
                await self?.runTextContinuation(itt: itt, ttt: ttt, lun: lun)
            }
        } else {
            textContinuationTasks.removeValue(forKey: resp.initiatorTaskTag)?.cancel()
            pendingText.removeValue(forKey: resp.initiatorTaskTag)
            do {
                let params = try TextParameters.decode(entry.buffer)
                entry.completion.complete(.success(params))
            } catch {
                entry.completion.complete(.failure(error))
            }
        }
    }

    private func runTextContinuation(itt: UInt32, ttt: UInt32, lun: UInt64) async {
        defer { textContinuationTasks.removeValue(forKey: itt) }
        do {
            try await sendTextContinuation(itt: itt, ttt: ttt, lun: lun)
        } catch is CancellationError {
            return
        } catch let error as ConnectionError {
            if state != .closed {
                await close(reason: error)
            }
        } catch {
            if state != .closed {
                await close(reason: .connectionLost("\(error)"))
            }
        }
    }

    private func sendTextContinuation(itt: UInt32, ttt: UInt32, lun: UInt64) async throws {
        // Through the command window: bumping CmdSN past MaxCmdSN would
        // wedge the session, since the target ignores everything outside
        // the window.
        let holdsPermit = try await waitForCommandSlot(shouldContinue: { [self] in
            self.pendingText[itt] != nil
        })
        guard pendingText[itt] != nil else {
            if holdsPermit { releaseWindowPermit() }
            return
        }
        let myCmdSN = cmdSN
        cmdSN &+= 1
        consumeWindowPermit(holdsPermit)

        var req = TextRequestPDU()
        req.initiatorTaskTag = itt
        req.targetTransferTag = ttt
        req.lun = lun
        req.cmdSN = myCmdSN
        req.expStatSN = expStatSN
        let wireBytes = serializer.serialize(req)
        do {
            let frameID = try sendPipeline.enqueue(wireBytes)
            if var entry = pendingText[itt] {
                entry.frameID = frameID
                pendingText[itt] = entry
            }
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? ConnectionError.closed
        }
    }

    /// §11.9.1 event 1: send a Logout Request in answer to the target's
    /// demand, then close once the Logout Response arrives (or the target's
    /// own deadline passes without one). The read loop keeps running so the
    /// response can actually be received.
    private func honorTargetLogoutRequest(deadlineSeconds: UInt16) throws {
        guard pendingLogout == nil else { return } // a logout is already in flight
        try enqueueReadLoopOutbound(.targetRequestedLogout(deadlineSeconds: deadlineSeconds))
    }

    private func sendTargetRequestedLogout(deadlineSeconds: UInt16) async throws {
        guard pendingLogout == nil else { return } // a logout is already in flight
        if state == .closed {
            throw closeReason ?? ConnectionError.closed
        }
        let completion = Awaitable<LogoutResponsePDU>()
        pendingLogout = (frameID: 0, completion: completion)

        var req = LogoutRequestPDU()
        req.immediate = true
        req.reason = .closeSession
        req.initiatorTaskTag = allocateITT()
        req.cid = loginConfig.cid
        req.cmdSN = cmdSN
        req.expStatSN = expStatSN
        try await sendAndAwaitRaw(serializer.serialize(req))

        let seconds = deadlineSeconds == 0 ? 5 : Int(min(deadlineSeconds, 30))
        let limit = Duration.seconds(seconds)
        Task { [weak self] in
            await self?.awaitLogoutThenClose(completion, within: limit)
        }
    }

    private func awaitLogoutThenClose(
        _ completion: Awaitable<LogoutResponsePDU>, within limit: Duration
    ) async {
        _ = try? await withDeadline(limit) { [weak self] in
            guard let self else { throw ConnectionError.closed }
            _ = try await self.suspend(completion)
        }
        await close(reason: .targetRequestedLogout)
    }

    private func handleReject(_ reject: RejectPDU) throws {
        // The rejected PDU's header rides in the data segment; fail that
        // operation if identifiable, otherwise the connection is unusable.
        if reject.dataSegment.count >= 48 {
            let itt = reject.dataSegment.beU32(16)
            if let pending = pendingTasks.removeValue(forKey: itt) {
                if !pending.terminated {
                    pending.terminated = true
                    pending.completion.complete(.failure(ConnectionError.taskRejected(reject.reason)))
                }
                // Release `PendingTask` immediately (preventing leaks when a
                // rejected SCSICommandPDU receives no follow-up response) while
                // keeping a lightweight ITT tombstone so any §11.17.1 follow-up
                // CHECK CONDITION / Data-In is still absorbed cleanly.
                recordRetiredTaskITT(itt)
                return
            }
            if retiredTaskITTs.contains(itt) {
                return
            }
            if let ping = pendingPings.removeValue(forKey: itt) {
                ping.completion.complete(.failure(ConnectionError.taskRejected(reject.reason)))
                return
            }
            if let entry = pendingTMFs.removeValue(forKey: itt) {
                entry.completion.complete(.failure(ConnectionError.taskRejected(reject.reason)))
                return
            }
            if let entry = pendingText.removeValue(forKey: itt) {
                textContinuationTasks.removeValue(forKey: itt)?.cancel()
                entry.completion.complete(.failure(ConnectionError.taskRejected(reject.reason)))
                return
            }
        }
        throw ConnectionError.protocolError("Reject (\(reject.reason)) for unidentifiable PDU")
    }

    private func handleTaskCancelled(itt: UInt32) async {
        guard state == .fullFeature, let pending = pendingTasks[itt], !pending.terminated else { return }
        guard await ensureFrameDrainedBeforeCancel(pending.sendFrameID) else { return }
        await abortOnCancel(itt: itt)
    }

    private func abortOnCancel(itt: UInt32) async {
        guard state == .fullFeature, let pending = pendingTasks[itt], !pending.terminated else { return }
        // Unblock the caller first: waiting on the TMF response would turn a
        // bounded cancellation into an unbounded hang on a dead target. The
        // entry stays, flagged — the target may legally deliver the task's
        // response or data until it answers the TMF (§11.5). Free any allocated
        // read buffer immediately since terminated tasks discard incoming Data-In.
        pending.terminated = true
        pending.readBuffer = Data()
        pending.hasReadBuffer = false
        pending.completion.complete(.failure(CancellationError()))
        let lun = pending.task.lun
        let refCmdSN = pending.cmdSN
        Task { await self.sendBestEffortAbort(itt: itt, lun: lun, refCmdSN: refCmdSN) }
    }

    /// Tell the target to drop a task we have stopped waiting for. Bounded,
    /// because this runs detached and a stuck TMF would leak the task forever.
    private func sendBestEffortAbort(itt: UInt32, lun: UInt64, refCmdSN: UInt32) async {
        let response: TMFResponsePDU.Response? = try? await withDeadline(.seconds(5)) { [weak self] in
            guard let self else { return nil }
            return try? await self.taskManagement(
                .abortTask, lun: lun, referencedTaskTag: itt, refCmdSN: refCmdSN)
        }
        let confirmedByTarget = response == .functionComplete || response == .taskDoesNotExist
        // §11.5: if the target confirmed the abort, drop the entry; if the TMF
        // timed out or was rejected, keep a lightweight ITT tombstone so late
        // Data-In / SCSIResponse PDUs are absorbed instead of tearing down the
        // shared connection with `unknown ITT`.
        retireTerminatedTask(itt: itt, confirmedByTarget: confirmedByTarget)
    }

    private func retireTerminatedTask(itt: UInt32, confirmedByTarget: Bool) {
        if let pending = pendingTasks[itt], pending.terminated {
            pendingTasks.removeValue(forKey: itt)
            if !confirmedByTarget {
                recordRetiredTaskITT(itt)
            }
        }
    }

    private func close(reason: ConnectionError) async {
        guard state != .closed else { return }
        state = .closed
        closeReason = reason
        readLoop?.cancel()
        readLoopOutboundTask?.cancel()
        readLoopOutboundTask = nil
        _ = readLoopOutboundQueue.drainAll(keepingCapacity: false)
        for (_, task) in textContinuationTasks { task.cancel() }
        textContinuationTasks = [:]
        sendPipeline.close(error: reason)
        await transport.close()

        for (_, pending) in pendingTasks {
            pending.completion.complete(.failure(reason))
        }
        pendingTasks = [:]
        for (_, entry) in pendingPings { entry.completion.complete(.failure(reason)) }
        pendingPings = [:]
        for (_, entry) in pendingTMFs { entry.completion.complete(.failure(reason)) }
        pendingTMFs = [:]
        for (_, entry) in pendingText { entry.completion.complete(.failure(reason)) }
        pendingText = [:]
        pendingLogout?.completion.complete(.failure(reason))
        pendingLogout = nil
        retiredPings = []
        retiredTMFs = []
        retiredText = []
        retiredTaskITTs = []
        _ = retiredTaskOrder.drainAll(keepingCapacity: false)
        let drainedWindowWaiters = windowWaiters.drainAll(keepingCapacity: false)
        windowWakeupsPending = 0
        for w in drainedWindowWaiters { w.awaitable.complete(.failure(reason)) }
        for w in closeWaiters { w.resume(returning: reason) }
        closeWaiters = []
    }
}
