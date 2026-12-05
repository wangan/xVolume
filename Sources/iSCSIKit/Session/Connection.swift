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

    mutating func removeAll(where predicate: (Element) -> Bool) -> [Element] {
        guard head < storage.count else { return [] }
        var removed: [Element] = []
        var write = head
        var read = head
        while read < storage.count {
            if let elem = storage[read] {
                if predicate(elem) {
                    removed.append(elem)
                } else {
                    if write != read {
                        storage[write] = elem
                    }
                    write += 1
                }
            }
            read += 1
        }
        if write < storage.count {
            storage.removeSubrange(write ..< storage.count)
        }
        if head >= storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        }
        return removed
    }

    func forEach(_ body: (Element) -> Void) {
        var i = head
        while i < storage.count {
            if let elem = storage[i] {
                body(elem)
            }
            i += 1
        }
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

/// Zero-SipHash power-of-two open-addressed map keyed by non-zero `UInt32`
/// ITTs (ITTs never use `0` or `0xFFFF_FFFF`). Sequential ITTs map directly
/// via `Int(key) & mask` with zero collisions, and removals use backward-shift
/// deletion (zero tombstones).
private struct FastITTMap<Value> {
    private var keys: [UInt32]
    private var values: [Value?]
    private var mask: Int
    private(set) var count: Int = 0

    init(initialCapacity: Int = 256) {
        var cap = 16
        while cap < initialCapacity { cap <<= 1 }
        self.keys = [UInt32](repeating: 0, count: cap)
        self.values = [Value?](repeating: nil, count: cap)
        self.mask = cap - 1
    }

    @inline(__always)
    var isEmpty: Bool { count == 0 }

    @inline(__always)
    subscript(key: UInt32) -> Value? {
        get {
            guard key != 0 else { return nil }
            var idx = Int(key) & mask
            while true {
                let k = keys[idx]
                if k == key { return values[idx] }
                if k == 0 { return nil }
                idx = (idx + 1) & mask
            }
        }
        set {
            guard key != 0 else { return }
            if let val = newValue {
                insertOrUpdate(key: key, value: val)
            } else {
                _ = removeValue(forKey: key)
            }
        }
    }

    @inline(__always)
    mutating func insertOrUpdate(key: UInt32, value: Value) {
        if (count + 1) * 2 >= keys.count {
            grow()
        }
        var idx = Int(key) & mask
        while true {
            let k = keys[idx]
            if k == 0 {
                keys[idx] = key
                values[idx] = value
                count += 1
                return
            }
            if k == key {
                values[idx] = value
                return
            }
            idx = (idx + 1) & mask
        }
    }

    @inline(__always)
    @discardableResult
    mutating func removeValue(forKey key: UInt32) -> Value? {
        guard key != 0, count > 0 else { return nil }
        var idx = Int(key) & mask
        while true {
            let k = keys[idx]
            if k == 0 { return nil }
            if k == key {
                let old = values[idx]
                count -= 1
                var hole = idx
                var next = (hole + 1) & mask
                while keys[next] != 0 {
                    let ideal = Int(keys[next]) & mask
                    let distHole = (next &- hole) & mask
                    let distIdeal = (next &- ideal) & mask
                    if distIdeal >= distHole {
                        keys[hole] = keys[next]
                        values[hole] = values[next]
                        hole = next
                    }
                    next = (next + 1) & mask
                }
                keys[hole] = 0
                values[hole] = nil
                return old
            }
            idx = (idx + 1) & mask
        }
    }

    func forEachValue(_ body: (UInt32, Value) -> Void) {
        guard count > 0 else { return }
        for i in 0 ..< keys.count {
            let k = keys[i]
            if k != 0, let v = values[i] {
                body(k, v)
            }
        }
    }

    mutating func drainValues() -> [Value] {
        guard count > 0 else { return [] }
        var out: [Value] = []
        out.reserveCapacity(count)
        for i in 0 ..< keys.count {
            if keys[i] != 0, let v = values[i] {
                out.append(v)
                keys[i] = 0
                values[i] = nil
            }
        }
        count = 0
        return out
    }

    private mutating func grow() {
        let oldKeys = keys
        let oldValues = values
        let newCap = oldKeys.count * 2
        keys = [UInt32](repeating: 0, count: newCap)
        values = [Value?](repeating: nil, count: newCap)
        mask = newCap - 1
        count = 0
        for i in 0 ..< oldKeys.count {
            let k = oldKeys[i]
            if k != 0, let v = oldValues[i] {
                insertOrUpdate(key: k, value: v)
            }
        }
    }
}

extension FastITTMap: Sendable where Value: Sendable {}

/// One iSCSI connection in one session: login, then full-feature-phase task
/// execution. Free of retry/recovery policy — that lives in `ISCSISession`.
public actor ISCSIConnection {
    private enum State: Equatable {
        case idle
        case fullFeature
        case closed
    }

    package enum PendingDirection: Sendable {
        case none
        case read(expected: UInt32)
        case write(Data)
    }

    /// Completion holder for cold control-path operations (ping/TMF/text/logout).
    /// All access happens under `coreLock`.
    private final class Awaitable<Value: Sendable>: @unchecked Sendable {
        var buffered: Result<Value, any Error>?
        var continuation: UnsafeContinuation<Value, any Error>?

        @inline(__always)
        func takeCompletion(_ result: Result<Value, any Error>) -> UnsafeContinuation<Value, any Error>? {
            if let c = continuation {
                continuation = nil
                return c
            }
            if buffered == nil {
                buffered = result
            }
            return nil
        }
    }

    /// Waiter parked on a closed CmdSN window. Embeds continuation storage
    /// directly (no extra `Awaitable` heap allocation) and an optional
    /// monotonic deadline in uptime nanoseconds.
    private final class WindowWaiter: @unchecked Sendable {
        var grantedPermit = false
        let deadlineNanos: UInt64
        var buffered: Result<Void, any Error>?
        var continuation: UnsafeContinuation<Void, any Error>?

        init(deadlineNanos: UInt64 = 0) {
            self.deadlineNanos = deadlineNanos
        }

        @inline(__always)
        func takeCompletion(_ result: Result<Void, any Error>) -> UnsafeContinuation<Void, any Error>? {
            if let c = continuation {
                continuation = nil
                return c
            }
            if buffered == nil {
                buffered = result
            }
            return nil
        }
    }

    private final class PendingTask: @unchecked Sendable {
        let lun: UInt64
        let direction: PendingDirection
        /// CmdSN the command went out with — ABORT TASK must quote it as
        /// RefCmdSN (§11.5.5).
        let cmdSN: UInt32
        /// Optional monotonic deadline (uptime nanoseconds); 0 = no timeout.
        let deadlineNanos: UInt64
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
        /// Embedded completion holder (zero separate `Awaitable` heap alloc).
        var buffered: Result<SCSITaskResult, any Error>?
        var continuation: UnsafeContinuation<SCSITaskResult, any Error>?

        init(lun: UInt64, direction: PendingDirection, cmdSN: UInt32, deadlineNanos: UInt64) {
            self.lun = lun
            self.direction = direction
            self.cmdSN = cmdSN
            self.deadlineNanos = deadlineNanos
        }

        @inline(__always)
        func takeCompletion(_ result: Result<SCSITaskResult, any Error>) -> UnsafeContinuation<SCSITaskResult, any Error>? {
            if let c = continuation {
                continuation = nil
                return c
            }
            if buffered == nil {
                buffered = result
            }
            return nil
        }
    }

    /// Single persistent outbound wire sender per `ISCSIConnection`.
    ///
    /// Preserves strict FIFO wire order (`CmdSN` order) across three transport tiers:
    /// 1. `DirectAsyncSendTransport` (`NetworkTransport`): submits up to
    ///    `maxPipelinedSends` (4) batches directly to `NWConnection` with zero
    ///    Swift `Task` wakeups or continuation allocations, strictly serialized
    ///    via a lock-free-handoff `drainingDirect` flag (zero deadlock), and
    ///    automatically coalescing excess queued bursts via zero-copy
    ///    `DispatchData` / `malloc` batching.
    /// 2. `BatchSendTransport` (test doubles): single persistent worker task
    ///    coalesces concurrently queued PDUs into `sendBatch(_:)`.
    /// 3. Plain `ConnectionTransport`: 1:1 FIFO `send(_:)` calls on the worker.
    private final class OutboundSendPipeline: @unchecked Sendable {
        static let maxQueuedBytes = 4 * 1024 * 1024
        static let maxQueuedFrames = 256
        static let maxBatchFrames = 32
        static let maxBatchBytes = 256 * 1024

        private struct QueuedFrame: Sendable {
            let id: UInt64
            let bytes: Data
            let continuation: UnsafeContinuation<Void, any Error>?
        }

        private struct DirectInFlightBatch: Sendable {
            let token: UInt64
            let lastID: UInt64
            let frameCount: Int
            let byteCount: Int
            var continuations: [UnsafeContinuation<Void, any Error>]
            var completed: Bool = false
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
            var nextBatchToken: UInt64 = 1
            var queue = FIFOQueue<QueuedFrame>()
            var queuedBytes: Int = 0
            var inFlightFrames: Int = 0
            var wakeup: UnsafeContinuation<Bool, Never>? = nil
            var activeContinuations: [UnsafeContinuation<Void, any Error>] = []
            var directInFlight: [DirectInFlightBatch] = []
            var drainingDirect: Bool = false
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
        private let directTransport: (any DirectAsyncSendTransport)?
        private let maxPipelinedSends: Int
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        init(transport: any ConnectionTransport) {
            self.transport = transport
            self.batchTransport = transport as? any BatchSendTransport
            let direct = transport as? any DirectAsyncSendTransport
            self.directTransport = direct
            self.maxPipelinedSends = max(1, direct?.maxPipelinedSends ?? 1)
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

        struct SendKick: Sendable {
            fileprivate let directTransport: (any DirectAsyncSendTransport)?
            fileprivate let workerWake: UnsafeContinuation<Bool, Never>?
        }

        private static let deadlineTimerQueue = DispatchQueue(
            label: "xvolume.iscsi.send.deadline",
            qos: .userInitiated
        )

        /// Synchronously appends `bytes` to the FIFO wire queue WITHOUT invoking
        /// transport sends or resuming worker continuations. Callers holding
        /// `coreLock` MUST call `enqueueDeferred` inside the lock (preserving
        /// strict CmdSN FIFO order) and invoke `kick(_:)` immediately after
        /// releasing `coreLock` to avoid lock contention and re-entrancy deadlock.
        func enqueueDeferred(_ bytes: Data) throws -> (id: UInt64, kick: SendKick) {
            if let directTransport {
                let outcome: Result<(id: UInt64, shouldDrain: Bool), any Error> = state.withLock { s in
                    if let err = s.closedError {
                        return .failure(err)
                    }
                    let id = s.nextFrameID
                    s.nextFrameID &+= 1
                    s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: nil))
                    s.queuedBytes += bytes.count
                    s.inFlightFrames += 1
                    if !s.drainingDirect && s.directInFlight.count < maxPipelinedSends {
                        s.drainingDirect = true
                        return .success((id, true))
                    }
                    return .success((id, false))
                }
                switch outcome {
                case .success(let ok):
                    return (ok.id, SendKick(directTransport: ok.shouldDrain ? directTransport : nil, workerWake: nil))
                case .failure(let err):
                    throw err
                }
            }

            let result: Result<(id: UInt64, wake: UnsafeContinuation<Bool, Never>?), any Error> = state.withLock { s in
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
                return (ok.id, SendKick(directTransport: nil, workerWake: ok.wake))
            case .failure(let err):
                throw err
            }
        }

        /// Triggers direct submission or worker wakeup for a prior `enqueueDeferred`
        /// call. MUST be called outside `coreLock`.
        @inline(__always)
        func kick(_ kick: SendKick) {
            if let directTransport = kick.directTransport {
                drainDirectSubmissions(directTransport)
            }
            if let wake = kick.workerWake {
                wake.resume(returning: true)
            }
        }

        /// Convenience for callers already outside `coreLock`.
        func enqueue(_ bytes: Data) throws -> UInt64 {
            let (id, sendKick) = try enqueueDeferred(bytes)
            kick(sendKick)
            return id
        }

        /// Enqueues `bytes` and suspends until the transport finishes sending
        /// that frame (used for login PDUs and backpressured read-loop replies).
        func sendAndAwait(_ bytes: Data) async throws {
            if let directTransport {
                try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                    let action: (error: (any Error)?, shouldDrain: Bool) = state.withLock { s in
                        if let err = s.closedError {
                            return (err, false)
                        }
                        let id = s.nextFrameID
                        s.nextFrameID &+= 1
                        s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: cont))
                        s.queuedBytes += bytes.count
                        s.inFlightFrames += 1
                        if !s.drainingDirect && s.directInFlight.count < maxPipelinedSends {
                            s.drainingDirect = true
                            return (nil, true)
                        }
                        return (nil, false)
                    }
                    if let err = action.error {
                        cont.resume(throwing: err)
                    } else if action.shouldDrain {
                        drainDirectSubmissions(directTransport)
                    }
                }
                return
            }

            try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                let action: (error: (any Error)?, wake: UnsafeContinuation<Bool, Never>?) = state.withLock { s in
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

        /// Strictly serialized (single-submitter via `drainingDirect`) FIFO
        /// submission loop into `DirectAsyncSendTransport`, never invoking the
        /// transport while holding `state` lock.
        private func drainDirectSubmissions(_ directTransport: any DirectAsyncSendTransport) {
            while true {
                let nextBatch: (token: UInt64, single: Data?, frames: [Data], totalBytes: Int)? = state.withLock { s in
                    guard s.closedError == nil,
                          s.directInFlight.count < maxPipelinedSends,
                          let first = s.queue.popFirst()
                    else {
                        s.drainingDirect = false
                        return nil
                    }
                    let token = s.nextBatchToken
                    s.nextBatchToken &+= 1
                    var lastID = first.id
                    var totalBytes = first.bytes.count
                    var frameCount = 1
                    var conts: [UnsafeContinuation<Void, any Error>] = []
                    if let c = first.continuation { conts.append(c) }

                    // Fast path: if no second frame is queued, submit single frame without allocating `[Data]`.
                    if s.queue.isEmpty {
                        s.directInFlight.append(DirectInFlightBatch(
                            token: token,
                            lastID: lastID,
                            frameCount: 1,
                            byteCount: totalBytes,
                            continuations: conts
                        ))
                        return (token, first.bytes, [], totalBytes)
                    }

                    var frames: [Data] = [first.bytes]
                    while frames.count < Self.maxBatchFrames,
                          let peek = s.queue.peekFirst(),
                          totalBytes + peek.bytes.count <= Self.maxBatchBytes
                    {
                        guard let next = s.queue.popFirst() else { break }
                        frames.append(next.bytes)
                        lastID = next.id
                        totalBytes += next.bytes.count
                        frameCount += 1
                        if let c = next.continuation { conts.append(c) }
                    }
                    s.directInFlight.append(DirectInFlightBatch(
                        token: token,
                        lastID: lastID,
                        frameCount: frameCount,
                        byteCount: totalBytes,
                        continuations: conts
                    ))
                    return (token, nil, frames, totalBytes)
                }

                guard let batch = nextBatch else { return }
                let token = batch.token
                if let single = batch.single {
                    directTransport.enqueueDirectSend(single) { [weak self] error in
                        self?.onDirectBatchCompleted(token: token, error: error, directTransport: directTransport)
                    }
                } else {
                    directTransport.enqueueDirectSendBatch(batch.frames, totalBytes: batch.totalBytes) { [weak self] error in
                        self?.onDirectBatchCompleted(token: token, error: error, directTransport: directTransport)
                    }
                }
            }
        }

        private func onDirectBatchCompleted(
            token: UInt64,
            error: (any Error)?,
            directTransport: any DirectAsyncSendTransport
        ) {
            if let error {
                let (active, queued, sentWaiters, spaceWaiters, wasAlreadyClosed, onError): (
                    [UnsafeContinuation<Void, any Error>],
                    [QueuedFrame],
                    [FrameSentWaiter],
                    [SpaceWaiter],
                    Bool,
                    (@Sendable (any Error) -> Void)?
                ) = state.withLock { s in
                    let already = s.closedError != nil
                    if !already { s.closedError = error }
                    var allConts: [UnsafeContinuation<Void, any Error>] = []
                    for i in 0 ..< s.directInFlight.count {
                        allConts.append(contentsOf: s.directInFlight[i].continuations)
                        s.directInFlight[i].continuations.removeAll(keepingCapacity: false)
                    }
                    s.directInFlight.removeAll(keepingCapacity: false)
                    let queued = s.queue.drainAll(keepingCapacity: false)
                    s.queuedBytes = 0
                    s.inFlightFrames = 0
                    let sentWaiters = s.frameSentWaiters
                    s.frameSentWaiters.removeAll(keepingCapacity: false)
                    let spaceWaiters = s.spaceWaiters
                    s.spaceWaiters.removeAll(keepingCapacity: false)
                    return (allConts, queued, sentWaiters, spaceWaiters, already, s.onError)
                }
                for c in active { c.resume(throwing: error) }
                for item in queued { item.continuation?.resume(throwing: error) }
                for w in sentWaiters { w.continuation.resume(returning: false) }
                for w in spaceWaiters { w.continuation.resume(throwing: error) }
                if !wasAlreadyClosed {
                    onError?(error)
                }
                return
            }

            let (conts, readySent, readySpace, spaceCallback, shouldDrain): (
                [UnsafeContinuation<Void, any Error>],
                [FrameSentWaiter],
                [SpaceWaiter],
                (@Sendable () -> Void)?,
                Bool
            ) = state.withLock { s in
                let wasBackpressured = s.isBackpressured
                var resolvedConts: [UnsafeContinuation<Void, any Error>] = []
                if let idx = s.directInFlight.firstIndex(where: { $0.token == token }) {
                    s.directInFlight[idx].completed = true
                    // Drain contiguous completed batches from head in FIFO order.
                    var removeCount = 0
                    while removeCount < s.directInFlight.count && s.directInFlight[removeCount].completed {
                        let done = s.directInFlight[removeCount]
                        s.completedFrameID = max(s.completedFrameID, done.lastID)
                        s.queuedBytes = max(0, s.queuedBytes - done.byteCount)
                        s.inFlightFrames = max(0, s.inFlightFrames - done.frameCount)
                        if !done.continuations.isEmpty {
                            resolvedConts.append(contentsOf: done.continuations)
                        }
                        removeCount += 1
                    }
                    if removeCount > 0 {
                        s.directInFlight.removeFirst(removeCount)
                    }
                }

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

                var drain = false
                if s.closedError == nil && !s.drainingDirect && !s.queue.isEmpty && s.directInFlight.count < maxPipelinedSends {
                    s.drainingDirect = true
                    drain = true
                }
                return (resolvedConts, readySent, readySpace, notifySpace, drain)
            }

            if shouldDrain {
                drainDirectSubmissions(directTransport)
            }
            for c in conts { c.resume() }
            for w in readySent { w.continuation.resume(returning: true) }
            for w in readySpace { w.continuation.resume() }
            spaceCallback?()
        }

        /// Waits until the pipeline drops below its backpressure threshold,
        /// optionally bounded by `deadlineNanos` (0 = no deadline).
        /// Cancellation- and deadline-aware: removes the waiter cleanly.
        func waitForSpace(deadlineNanos: UInt64 = 0) async throws {
            if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                throw DeadlineError.timedOut
            }
            let token: UInt64 = state.withLock { s in
                let t = s.nextWaiterToken
                s.nextWaiterToken &+= 1
                return t
            }
            let timerBox: OSAllocatedUnfairLock<(finished: Bool, timer: DispatchSourceTimer?)>? = deadlineNanos != 0
                ? OSAllocatedUnfairLock(initialState: (false, nil))
                : nil
            defer {
                if let timerBox {
                    let timer = timerBox.withLock { s -> DispatchSourceTimer? in
                        s.finished = true
                        let old = s.timer
                        s.timer = nil
                        return old
                    }
                    timer?.cancel()
                }
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    let immediate: Result<Void, any Error>? = state.withLock { s in
                        if let err = s.closedError { return .failure(err) }
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                            return .failure(DeadlineError.timedOut)
                        }
                        if !s.isBackpressured { return .success(()) }
                        s.spaceWaiters.append(SpaceWaiter(token: token, continuation: cont))
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                        return
                    }
                    if deadlineNanos != 0, let timerBox {
                        let timer = DispatchSource.makeTimerSource(queue: Self.deadlineTimerQueue)
                        timer.setEventHandler { [weak self] in
                            guard let self else { return }
                            let expired: CheckedContinuation<Void, any Error>? = self.state.withLock { s in
                                guard let idx = s.spaceWaiters.firstIndex(where: { $0.token == token }) else {
                                    return nil
                                }
                                return s.spaceWaiters.remove(at: idx).continuation
                            }
                            expired?.resume(throwing: DeadlineError.timedOut)
                        }
                        timer.schedule(
                            deadline: DispatchTime(uptimeNanoseconds: deadlineNanos),
                            leeway: .milliseconds(5)
                        )
                        timer.resume()
                        let cancelNow = timerBox.withLock { s -> Bool in
                            if s.finished { return true }
                            s.timer = timer
                            return false
                        }
                        if cancelNow { timer.cancel() }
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

        @discardableResult
        func close(error: any Error) -> Task<Void, Never>? {
            let (wake, active, queued, sentWaiters, spaceWaiters, worker): (
                UnsafeContinuation<Bool, Never>?,
                [UnsafeContinuation<Void, any Error>],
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
                var active = s.activeContinuations
                s.activeContinuations.removeAll(keepingCapacity: false)
                for i in 0 ..< s.directInFlight.count {
                    active.append(contentsOf: s.directInFlight[i].continuations)
                    s.directInFlight[i].continuations.removeAll(keepingCapacity: false)
                }
                s.directInFlight.removeAll(keepingCapacity: false)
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
            return worker
        }

        private func dequeueNextBatch() async -> (single: Data?, frames: [Data], lastID: UInt64, frameCount: Int, byteCount: Int)? {
            while true {
                let immediate: (single: Data?, frames: [Data], lastID: UInt64, frameCount: Int, byteCount: Int, closed: Bool)? = state.withLock { s in
                    if s.closedError != nil || Task.isCancelled {
                        return (nil, [], 0, 0, 0, true)
                    }
                    guard let first = s.queue.popFirst() else {
                        return nil
                    }
                    var lastID = first.id
                    var totalBytes = first.bytes.count
                    if let c = first.continuation {
                        s.activeContinuations.append(c)
                    }
                    if batchTransport == nil || s.queue.isEmpty {
                        return (first.bytes, [], lastID, 1, totalBytes, false)
                    }
                    var frames: [Data] = [first.bytes]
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
                    return (nil, frames, lastID, frames.count, totalBytes, false)
                }
                if let batch = immediate {
                    return batch.closed ? nil : (batch.single, batch.frames, batch.lastID, batch.frameCount, batch.byteCount)
                }

                let shouldContinue = await withUnsafeContinuation { (cont: UnsafeContinuation<Bool, Never>) in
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
                    if let single = batch.single {
                        try await transport.send(single)
                    } else if batch.frames.count == 1 {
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
                        UnsafeContinuation<Bool, Never>?,
                        [UnsafeContinuation<Void, any Error>],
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
                    [UnsafeContinuation<Void, any Error>],
                    [FrameSentWaiter],
                    [SpaceWaiter],
                    (@Sendable () -> Void)?
                ) = state.withLock { s in
                    let wasBackpressured = s.isBackpressured
                    s.completedFrameID = batch.lastID
                    s.queuedBytes = max(0, s.queuedBytes - batch.byteCount)
                    s.inFlightFrames = max(0, s.inFlightFrames - batch.frameCount)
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

    private enum ReadLoopOutboundAction: Sendable {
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

    private struct CoreState: @unchecked Sendable {
        var state: State = .idle
        var closeReason: ConnectionError? = nil
        var serializer = PDUSerializer()
        var parameters = OperationalParameters()
        var windowWakeupCount: UInt64 = 0

        // Sequence numbers (RFC 7143 §10.1)
        var cmdSN: UInt32
        var maxCmdSN: UInt32
        var expCmdSNSeen: UInt32 = 0
        var expStatSN: UInt32 = 0

        // Outstanding operations by ITT
        var pendingTasks = FastITTMap<PendingTask>(initialCapacity: 256)
        var pendingPings: [UInt32: (frameID: UInt64, completion: Awaitable<Void>)] = [:]
        var pendingTMFs: [UInt32: (frameID: UInt64, completion: Awaitable<TMFResponsePDU.Response>)] = [:]
        var pendingText: [UInt32: (frameID: UInt64, buffer: Data, completion: Awaitable<TextParameters>)] = [:]
        var pendingLogout: (frameID: UInt64, completion: Awaitable<LogoutResponsePDU>)? = nil

        var retiredPings: Set<UInt32> = []
        var retiredTMFs: Set<UInt32> = []
        var retiredText: Set<UInt32> = []
        var retiredTaskITTs: Set<UInt32> = []
        var retiredTaskOrder = FIFOQueue<UInt32>()
        var nextITT: UInt32 = 1

        var windowWaiters = FIFOQueue<WindowWaiter>()
        var windowWakeupsPending: Int = 0
        var closeWaiters: [CheckedContinuation<ConnectionError, Never>] = []

        var readLoop: Task<Void, Never>? = nil
        var readLoopOutboundQueue = FIFOQueue<ReadLoopOutboundAction>()
        var readLoopOutboundTask: Task<Void, Never>? = nil
        var textContinuationTasks: [UInt32: Task<Void, Never>] = [:]

        // Single lazy per-connection deadline timer covering all timed tasks/waiters.
        var deadlineTimer: DispatchSourceTimer? = nil
        var deadlineTimerTargetNanos: UInt64 = .max

        init(initialCmdSN: UInt32) {
            self.cmdSN = initialCmdSN
            self.maxCmdSN = initialCmdSN
        }
    }

    private let transport: any ConnectionTransport
    private let loginConfig: LoginConfig
    private let cancelledSendDrainGrace: Duration
    private let sendPipeline: OutboundSendPipeline
    private let coreLock: OSAllocatedUnfairLock<CoreState>
    /// Owned exclusively by `login()` before `startReadLoop()`, then exclusively
    /// by the single `runReadLoop()` task in full-feature phase (zero lock contention).
    private var loginDeframer = PDUDeframer(maxDataSegmentLength: ISCSIConnection.loginPhaseSegmentLimit)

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

    public var parameters: OperationalParameters {
        coreLock.withLock { $0.parameters }
    }

    /// Diagnostic counter for perf/regression tests: total targeted window
    /// waiter wakeups triggered by `wakeWindowWaiters()`.
    package var windowWakeupCount: UInt64 {
        coreLock.withLock { $0.windowWakeupCount }
    }

    public init(
        transport: any ConnectionTransport,
        login: LoginConfig,
        initialCmdSN: UInt32 = 1,
        cancelledSendDrainGrace: Duration = .seconds(2)
    ) {
        self.transport = transport
        self.sendPipeline = OutboundSendPipeline(transport: transport)
        self.loginConfig = login
        self.cancelledSendDrainGrace = cancelledSendDrainGrace
        self.coreLock = OSAllocatedUnfairLock(initialState: CoreState(initialCmdSN: initialCmdSN))

        self.sendPipeline.configureCallbacks(
            onError: { [weak self] error in
                guard let self else { return }
                Task { await self.close(reason: .connectionLost("send failed: \(error)")) }
            },
            onSpaceAvailable: { [weak self] in
                self?.wakeWindowWaitersAndResume()
            }
        )
    }

    deinit {
        let timer = coreLock.withLock { s -> DispatchSourceTimer? in
            let t = s.deadlineTimer
            s.deadlineTimer = nil
            s.deadlineTimerTargetNanos = .max
            return t
        }
        timer?.cancel()
    }

    // MARK: - Inline Per-Connection Deadline Timer

    @inline(__always)
    private static func deadlineNanos(for timeout: Duration?) -> UInt64 {
        guard let timeout else { return 0 }
        let c = timeout.components
        if c.seconds < 0 || (c.seconds == 0 && c.attoseconds <= 0) { return 1 }
        let secNanos = UInt64(clamping: c.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        let subNanos = UInt64(max(0, c.attoseconds / 1_000_000_000))
        let total = secNanos.overflow ? (UInt64.max / 2) : (secNanos.partialValue &+ subNanos)
        let now = DispatchTime.now().uptimeNanoseconds
        let sum = now.addingReportingOverflow(total)
        let clamped = sum.overflow ? (UInt64.max - 1) : sum.partialValue
        return clamped == 0 ? 1 : clamped
    }

    @inline(__always)
    private nonisolated func armDeadlineTimerLocked(_ s: inout CoreState, targetNanos: UInt64) {
        guard s.state == .fullFeature else { return }
        s.deadlineTimerTargetNanos = targetNanos
        let timer: DispatchSourceTimer
        if let existing = s.deadlineTimer {
            timer = existing
        } else {
            let created = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            created.setEventHandler { [weak self] in
                self?.handleDeadlineTimerFired()
            }
            s.deadlineTimer = created
            created.schedule(deadline: DispatchTime(uptimeNanoseconds: targetNanos), leeway: .milliseconds(1))
            created.resume()
            return
        }
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: targetNanos), leeway: .milliseconds(1))
    }

    private nonisolated func handleDeadlineTimerFired() {
        let now = DispatchTime.now().uptimeNanoseconds
        enum TimerAction {
            case none
            case expired(
                expiredTasks: [UnsafeContinuation<SCSITaskResult, any Error>],
                expiredWaiters: [UnsafeContinuation<Void, any Error>],
                closePayload: CloseDrainPayload
            )
        }

        let action: TimerAction = coreLock.withLock { s in
            guard s.state == .fullFeature else {
                s.deadlineTimer?.cancel()
                s.deadlineTimer = nil
                s.deadlineTimerTargetNanos = .max
                return .none
            }
            var expiredTaskITTs: [UInt32] = []
            var nextDeadline: UInt64 = .max
            s.pendingTasks.forEachValue { itt, pending in
                guard !pending.terminated, pending.deadlineNanos != 0 else { return }
                if pending.deadlineNanos <= now {
                    expiredTaskITTs.append(itt)
                } else if pending.deadlineNanos < nextDeadline {
                    nextDeadline = pending.deadlineNanos
                }
            }

            var hasExpiredWaiters = false
            s.windowWaiters.forEach { w in
                guard w.deadlineNanos != 0 else { return }
                if w.deadlineNanos <= now {
                    hasExpiredWaiters = true
                } else if w.deadlineNanos < nextDeadline {
                    nextDeadline = w.deadlineNanos
                }
            }

            if expiredTaskITTs.isEmpty && !hasExpiredWaiters {
                s.deadlineTimerTargetNanos = .max
                if nextDeadline < .max {
                    armDeadlineTimerLocked(&s, targetNanos: nextDeadline)
                } else {
                    s.deadlineTimer?.cancel()
                    s.deadlineTimer = nil
                }
                return .none
            }

            var expiredTaskConts: [UnsafeContinuation<SCSITaskResult, any Error>] = []
            expiredTaskConts.reserveCapacity(expiredTaskITTs.count)
            for itt in expiredTaskITTs {
                if let pending = s.pendingTasks.removeValue(forKey: itt) {
                    if let c = pending.takeCompletion(.failure(DeadlineError.timedOut)) {
                        expiredTaskConts.append(c)
                    }
                }
            }

            var expiredWaiterConts: [UnsafeContinuation<Void, any Error>] = []
            if hasExpiredWaiters {
                let expired = s.windowWaiters.removeAll { $0.deadlineNanos != 0 && $0.deadlineNanos <= now }
                for w in expired {
                    if let c = w.takeCompletion(.failure(DeadlineError.timedOut)) {
                        expiredWaiterConts.append(c)
                    }
                }
            }

            let closePayload = drainForCloseLocked(&s, reason: .closed)
            return .expired(
                expiredTasks: expiredTaskConts,
                expiredWaiters: expiredWaiterConts,
                closePayload: closePayload
            )
        }

        if case let .expired(expiredTasks, expiredWaiters, closePayload) = action {
            // Cancel background tasks, tear down pipeline & transport, and wake
            // expired callers with DeadlineError.timedOut.
            closePayload.cancelTasksAndTimer()
            let sendWorker = sendPipeline.close(error: ConnectionError.closed)
            Task {
                await self.transport.close()
                if let sendWorker {
                    _ = try? await withDeadline(.milliseconds(200)) { await sendWorker.value }
                }
            }
            for c in expiredTasks { c.resume(throwing: DeadlineError.timedOut) }
            for c in expiredWaiters { c.resume(throwing: DeadlineError.timedOut) }
            closePayload.resumeAll(reason: .closed)
        }
    }

    // MARK: - Login

    /// Run the login exchange. On success the connection enters full-feature
    /// phase and the receive loop starts.
    public func login() async throws -> LoginResult {
        let initialCmdSN: UInt32 = try coreLock.withLock { s in
            guard s.state == .idle else {
                throw ConnectionError.protocolError("login on used connection")
            }
            return s.cmdSN
        }
        guard !(loginConfig.requiresAuthentication && loginConfig.chap == nil) else {
            throw ConnectionError.protocolError(
                "authentication required but no CHAP credentials were supplied")
        }

        var machine = LoginStateMachine(config: loginConfig, cmdSN: initialCmdSN)
        var request = machine.start()
        var rounds = 0
        while true {
            rounds += 1
            guard rounds <= Self.maxLoginRounds else {
                let error = NegotiationError.protocolViolation(
                    "login did not complete within \(Self.maxLoginRounds) round trips")
                await close(reason: .loginFailed(error))
                throw ConnectionError.loginFailed(error)
            }
            let currentRequest = request
            let wire = coreLock.withLock { $0.serializer.serialize(currentRequest) }
            try await sendAndAwaitRaw(wire)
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
                let digests = DigestConfig(
                    headerDigest: result.parameters.headerDigest,
                    dataDigest: result.parameters.dataDigest
                )
                let rxDeframer = PDUDeframer(
                    digests: digests,
                    maxDataSegmentLength: Int(result.parameters.initiatorMaxRecvDataSegmentLength)
                )
                let started: Bool = coreLock.withLock { s in
                    guard s.state == .idle else { return false }
                    s.parameters = result.parameters
                    s.expStatSN = result.expStatSN
                    s.maxCmdSN = result.maxCmdSN
                    s.expCmdSNSeen = result.expCmdSN
                    s.serializer = PDUSerializer(digests: digests)
                    s.state = .fullFeature
                    s.readLoop = Task { [weak self] in
                        await self?.runReadLoop(initialDeframer: rxDeframer)
                    }
                    return true
                }
                guard started else {
                    throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
                }
                return result
            }
        }
    }

    /// Synchronous-style PDU pull used only during login (no read loop yet).
    private func receiveLoginResponse() async throws -> LoginResponsePDU {
        while true {
            if let raw = try loginDeframer.next() {
                guard case .loginResponse(let resp) = try AnyPDU.decode(raw) else {
                    throw ConnectionError.protocolError("non-login PDU during login")
                }
                return resp
            }
            guard let chunk = try await transport.receive() else {
                await close(reason: .connectionLost("EOF during login"))
                throw ConnectionError.connectionLost("EOF during login")
            }
            loginDeframer.append(chunk)
        }
    }

    // MARK: - Full-feature phase API (nonisolated hot path!)

    /// Execute one SCSI task to completion. Runs `nonisolated` under `coreLock`
    /// so steady-state I/O incurs zero actor hops on entry or return.
    public nonisolated func execute(_ task: SCSITask) async throws -> SCSITaskResult {
        try await execute(task, timeout: nil)
    }

    /// Package overload with inline per-connection deadline (eliminates per-I/O
    /// `OSAllocatedUnfairLock` + closure + `SharedDeadlineWatchdog` dict churn).
    package nonisolated func execute(_ task: SCSITask, timeout: Duration?) async throws -> SCSITaskResult {
        let dir: PendingDirection
        switch task.direction {
        case .none: dir = .none
        case .read(let expected): dir = .read(expected: expected)
        case .write(let data): dir = .write(data)
        }
        return try await executeCore(
            lun: task.lun,
            attribute: task.attribute,
            cdb: task.cdb,
            cdb16: nil,
            direction: dir,
            timeout: timeout
        )
    }

    /// Zero-CDB-allocation block I/O fast path accepting stack-inline `InlineCDB16`.
    package nonisolated func executeBlockIO(
        lun: UInt64,
        cdb16: InlineCDB16,
        direction: PendingDirection,
        timeout: Duration?
    ) async throws -> SCSITaskResult {
        try await executeCore(
            lun: lun,
            attribute: .simple,
            cdb: nil,
            cdb16: cdb16,
            direction: direction,
            timeout: timeout
        )
    }

    private nonisolated func executeCore(
        lun: UInt64,
        attribute: SCSICommandPDU.TaskAttribute,
        cdb: Data?,
        cdb16: InlineCDB16?,
        direction: PendingDirection,
        timeout: Duration?
    ) async throws -> SCSITaskResult {
        try Task.checkCancellation()
        let deadlineNanos = Self.deadlineNanos(for: timeout)

        // For writes carrying immediate/unsolicited payload, prepare the wire
        // buffer (fused payload copy + DataDigest) OUTSIDE `coreLock` so lock
        // hold time stays <50 ns regardless of write size.
        let prepared: (wire: Data, immediateLen: Int, unsolicitedEnd: Int, targetMRDSL: Int, serializer: PDUSerializer)?
        if case .write(let data) = direction, !data.isEmpty {
            let meta: (ok: Bool, params: OperationalParameters, ser: PDUSerializer) = coreLock.withLock { s in
                guard s.state == .fullFeature else { return (false, s.parameters, s.serializer) }
                return (true, s.parameters, s.serializer)
            }
            if meta.ok {
                let firstBurst = Int(meta.params.firstBurstLength)
                let targetMRDSL = Int(meta.params.targetMaxRecvDataSegmentLength)
                let immediateLength = meta.params.immediateData ? min(firstBurst, targetMRDSL, data.count) : 0
                let unsolicitedEnd = (meta.params.canSendUnsolicitedDataOut && immediateLength < min(firstBurst, data.count))
                    ? min(firstBurst, data.count)
                    : immediateLength
                if immediateLength > 0 || unsolicitedEnd > 0 {
                    let wire = meta.ser.prepareSCSICommandWire(
                        read: false,
                        write: true,
                        attribute: attribute,
                        lun: lun,
                        expectedDataTransferLength: UInt32(data.count),
                        cdb: cdb,
                        cdb16: cdb16,
                        writeData: data,
                        immediateLength: immediateLength,
                        unsolicitedEnd: unsolicitedEnd,
                        targetMRDSL: targetMRDSL
                    )
                    prepared = (wire, immediateLength, unsolicitedEnd, targetMRDSL, meta.ser)
                } else {
                    prepared = nil
                }
            } else {
                prepared = nil
            }
        } else {
            prepared = nil
        }

        var holdsPermit = false
        var enrolled: (itt: UInt32, pending: PendingTask)? = nil

        while enrolled == nil {
            enum Step {
                case submitted(itt: UInt32, pending: PendingTask, kick: OutboundSendPipeline.SendKick)
                case waitSpace
                case waitWindow(WindowWaiter)
                case sendFailed(any Error)
                case failed(any Error)
            }

            let curPermit = holdsPermit
            let (step, wakeOthers, nextPermit): (Step, [UnsafeContinuation<Void, any Error>], Bool) = coreLock.withLock { s in
                guard s.state == .fullFeature else {
                    return (.failed(s.closeReason ?? ConnectionError.closed), [], curPermit)
                }
                if Task.isCancelled {
                    var w: [UnsafeContinuation<Void, any Error>] = []
                    if curPermit {
                        if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                        w = collectWindowWakeupsLocked(&s)
                    }
                    return (.failed(CancellationError()), w, false)
                }
                if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    var w: [UnsafeContinuation<Void, any Error>] = []
                    if curPermit {
                        if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                        w = collectWindowWakeupsLocked(&s)
                    }
                    return (.failed(DeadlineError.timedOut), w, false)
                }

                if sendPipeline.isBackpressured {
                    if curPermit {
                        if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                    }
                    return (.waitSpace, [], false)
                }

                let windowReady = curPermit
                    ? Serial.lte(s.cmdSN, s.maxCmdSN)
                    : (s.windowWaiters.isEmpty && Self.openWindowSlotsLocked(s) > s.windowWakeupsPending)

                if !windowReady {
                    var w: [UnsafeContinuation<Void, any Error>] = []
                    if curPermit {
                        if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                        w = collectWindowWakeupsLocked(&s)
                    }
                    let waiter = WindowWaiter(deadlineNanos: deadlineNanos)
                    s.windowWaiters.append(waiter)
                    if deadlineNanos != 0 && deadlineNanos < s.deadlineTimerTargetNanos {
                        armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                    }
                    return (.waitWindow(waiter), w, false)
                }

                let itt = Self.allocateITTLocked(&s)
                let myCmdSN = s.cmdSN
                s.cmdSN &+= 1
                if curPermit && s.windowWakeupsPending > 0 {
                    s.windowWakeupsPending -= 1
                }

                let pending = PendingTask(
                    lun: lun,
                    direction: direction,
                    cmdSN: myCmdSN,
                    deadlineNanos: deadlineNanos
                )
                s.pendingTasks.insertOrUpdate(key: itt, value: pending)

                let wireBytes: Data
                if let prepared {
                    var pre = prepared.wire
                    prepared.serializer.stampPreparedSCSICommand(
                        &pre,
                        initiatorTaskTag: itt,
                        cmdSN: myCmdSN,
                        expStatSN: s.expStatSN,
                        immediateLength: prepared.immediateLen,
                        unsolicitedEnd: prepared.unsolicitedEnd,
                        targetMRDSL: prepared.targetMRDSL
                    )
                    wireBytes = pre
                } else {
                    switch direction {
                    case .none:
                        if let cdb16 {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: false, write: false, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: 0,
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb16: cdb16
                            )
                        } else {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: false, write: false, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: 0,
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb: cdb ?? Data()
                            )
                        }
                    case .read(let expected):
                        if let cdb16 {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: expected > 0, write: false, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: expected,
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb16: cdb16
                            )
                        } else {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: expected > 0, write: false, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: expected,
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb: cdb ?? Data()
                            )
                        }
                    case .write(let data):
                        let firstBurst = Int(s.parameters.firstBurstLength)
                        let targetMRDSL = Int(s.parameters.targetMaxRecvDataSegmentLength)
                        let immediateLength = (s.parameters.immediateData && !data.isEmpty)
                            ? min(firstBurst, targetMRDSL, data.count)
                            : 0
                        let unsolicitedEnd = (s.parameters.canSendUnsolicitedDataOut && immediateLength < min(firstBurst, data.count))
                            ? min(firstBurst, data.count)
                            : immediateLength
                        if let cdb16 {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: false, write: true, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: UInt32(data.count),
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb16: cdb16,
                                writeData: data, immediateLength: immediateLength,
                                unsolicitedEnd: unsolicitedEnd, targetMRDSL: targetMRDSL
                            )
                        } else {
                            wireBytes = s.serializer.serializeSCSICommand(
                                read: false, write: true, attribute: attribute, lun: lun,
                                initiatorTaskTag: itt, expectedDataTransferLength: UInt32(data.count),
                                cmdSN: myCmdSN, expStatSN: s.expStatSN, cdb: cdb ?? Data(),
                                writeData: data, immediateLength: immediateLength,
                                unsolicitedEnd: unsolicitedEnd, targetMRDSL: targetMRDSL
                            )
                        }
                    }
                }

                let sendKick: OutboundSendPipeline.SendKick
                do {
                    let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                    pending.sendFrameID = frameID
                    sendKick = kick
                } catch {
                    s.pendingTasks.removeValue(forKey: itt)
                    return (.sendFailed(error), [], false)
                }

                if deadlineNanos != 0 && deadlineNanos < s.deadlineTimerTargetNanos {
                    armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                }
                return (.submitted(itt: itt, pending: pending, kick: sendKick), [], false)
            }
            holdsPermit = nextPermit

            for w in wakeOthers { w.resume() }

            switch step {
            case let .submitted(itt, pending, kick):
                sendPipeline.kick(kick)
                enrolled = (itt, pending)
            case .failed(let err):
                if err is DeadlineError {
                    await close(reason: .closed)
                }
                throw err
            case .waitSpace:
                do {
                    try await sendPipeline.waitForSpace(deadlineNanos: deadlineNanos)
                } catch is DeadlineError {
                    await close(reason: .closed)
                    throw DeadlineError.timedOut
                } catch {
                    if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                        await close(reason: .closed)
                        throw DeadlineError.timedOut
                    }
                    throw error
                }
            case .waitWindow(let waiter):
                do {
                    try await withTaskCancellationHandler {
                        try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                            let immediate: Result<Void, any Error>? = coreLock.withLock { _ in
                                if let ready = waiter.buffered {
                                    waiter.buffered = nil
                                    return ready
                                }
                                waiter.continuation = cont
                                return nil
                            }
                            if let immediate {
                                cont.resume(with: immediate)
                            }
                        }
                    } onCancel: {
                        self.cancelWindowWaiter(waiter)
                    }
                } catch {
                    if waiter.grantedPermit {
                        releaseWindowPermitAndWake()
                    }
                    throw error
                }
                holdsPermit = waiter.grantedPermit
            case .sendFailed(let error):
                await close(reason: .connectionLost("send failed: \(error)"))
                throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
            }
        }

        let (itt, pending) = enrolled!
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<SCSITaskResult, any Error>) in
                let immediate: Result<SCSITaskResult, any Error>? = coreLock.withLock { _ in
                    if let ready = pending.buffered {
                        pending.buffered = nil
                        return ready
                    }
                    pending.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        } onCancel: {
            Task { await self.handleTaskCancelled(itt: itt) }
        }
    }

    /// Execute a task and require GOOD status, else throw with sense attached.
    public nonisolated func executeChecked(_ task: SCSITask) async throws -> SCSITaskResult {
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

        let completion = Awaitable<Void>()
        let enqueueOutcome: Result<(UInt32, OutboundSendPipeline.SendKick), any Error> = try coreLock.withLock { s in
            try Self.ensureOpenLocked(s)
            let itt = Self.allocateITTLocked(&s)
            var nop = NopOutPDU()
            nop.immediate = true
            nop.initiatorTaskTag = itt
            nop.targetTransferTag = 0xFFFF_FFFF
            nop.cmdSN = s.cmdSN
            nop.expStatSN = s.expStatSN
            nop.dataSegment = payload
            let wireBytes = s.serializer.serialize(nop)
            do {
                let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                s.pendingPings[itt] = (frameID: frameID, completion: completion)
                return .success((itt, kick))
            } catch {
                return .failure(error)
            }
        }
        let itt: UInt32
        switch enqueueOutcome {
        case .success(let (id, kick)):
            sendPipeline.kick(kick)
            itt = id
        case .failure(let error):
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }

        try await withTaskCancellationHandler {
            try await suspendAwaitable(completion)
        } onCancel: {
            Task { await self.cancelPing(itt: itt) }
        }
    }

    private nonisolated func cancelPing(itt: UInt32) async {
        let frameID: UInt64? = coreLock.withLock { $0.pendingPings[itt]?.frameID }
        guard let frameID else { return }
        guard await ensureFrameDrainedBeforeCancel(frameID) else { return }
        let cont: UnsafeContinuation<Void, any Error>? = coreLock.withLock { s in
            guard let current = s.pendingPings.removeValue(forKey: itt) else { return nil }
            s.retiredPings.insert(itt)
            return current.completion.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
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

        let completion = Awaitable<TMFResponsePDU.Response>()
        let enqueueOutcome: Result<(UInt32, OutboundSendPipeline.SendKick), any Error> = try coreLock.withLock { s in
            try Self.ensureOpenLocked(s)
            let itt = Self.allocateITTLocked(&s)
            var tmf = TMFRequestPDU()
            tmf.immediate = true
            tmf.function = function
            tmf.lun = lun
            tmf.initiatorTaskTag = itt
            tmf.referencedTaskTag = referencedTaskTag
            if function == .abortTask && refCmdSN == 0,
               let pending = s.pendingTasks[referencedTaskTag] {
                tmf.refCmdSN = pending.cmdSN
            } else {
                tmf.refCmdSN = refCmdSN
            }
            tmf.cmdSN = s.cmdSN
            tmf.expStatSN = s.expStatSN
            let wireBytes = s.serializer.serialize(tmf)
            do {
                let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                s.pendingTMFs[itt] = (frameID: frameID, completion: completion)
                return .success((itt, kick))
            } catch {
                return .failure(error)
            }
        }
        let itt: UInt32
        switch enqueueOutcome {
        case .success(let (id, kick)):
            sendPipeline.kick(kick)
            itt = id
        case .failure(let error):
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }

        return try await withTaskCancellationHandler {
            try await suspendAwaitable(completion)
        } onCancel: {
            Task { await self.cancelTMF(itt: itt) }
        }
    }

    private nonisolated func cancelTMF(itt: UInt32) async {
        let frameID: UInt64? = coreLock.withLock { $0.pendingTMFs[itt]?.frameID }
        guard let frameID else { return }
        guard await ensureFrameDrainedBeforeCancel(frameID) else { return }
        let cont: UnsafeContinuation<TMFResponsePDU.Response, any Error>? = coreLock.withLock { s in
            guard let current = s.pendingTMFs.removeValue(forKey: itt) else { return nil }
            s.retiredTMFs.insert(itt)
            return current.completion.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    /// Text negotiation exchange (SendTargets etc.), reassembling multi-PDU
    /// responses (F=0 and C=1 continuations) from the target.
    public func textExchange(_ params: TextParameters) async throws -> TextParameters {
        let holdsPermit = try await waitForCommandSlot()
        let completion = Awaitable<TextParameters>()
        let encodedParams = params.encode()

        let enqueueOutcome: Result<(UInt32, OutboundSendPipeline.SendKick), any Error> = try coreLock.withLock { s in
            do {
                try Self.ensureOpenLocked(s)
            } catch {
                if holdsPermit { Self.releaseWindowPermitLocked(&s, wakeNext: true) }
                throw error
            }
            let itt = Self.allocateITTLocked(&s)
            let myCmdSN = s.cmdSN
            s.cmdSN &+= 1
            if holdsPermit && s.windowWakeupsPending > 0 {
                s.windowWakeupsPending -= 1
            }
            var req = TextRequestPDU()
            req.initiatorTaskTag = itt
            req.targetTransferTag = 0xFFFF_FFFF
            req.cmdSN = myCmdSN
            req.expStatSN = s.expStatSN
            req.dataSegment = encodedParams
            let wireBytes = s.serializer.serialize(req)
            do {
                let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                s.pendingText[itt] = (frameID: frameID, buffer: Data(), completion: completion)
                return .success((itt, kick))
            } catch {
                return .failure(error)
            }
        }
        let itt: UInt32
        switch enqueueOutcome {
        case .success(let (id, kick)):
            sendPipeline.kick(kick)
            itt = id
        case .failure(let error):
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }

        return try await withTaskCancellationHandler {
            try await suspendAwaitable(completion)
        } onCancel: {
            Task { await self.cancelText(itt: itt) }
        }
    }

    private nonisolated func cancelText(itt: UInt32) async {
        let (contTask, frameID): (Task<Void, Never>?, UInt64?) = coreLock.withLock { s in
            let ct = s.textContinuationTasks.removeValue(forKey: itt)
            return (ct, s.pendingText[itt]?.frameID)
        }
        contTask?.cancel()
        guard let frameID else { return }
        guard await ensureFrameDrainedBeforeCancel(frameID) else { return }
        let cont: UnsafeContinuation<TextParameters, any Error>? = coreLock.withLock { s in
            guard let current = s.pendingText.removeValue(forKey: itt) else { return nil }
            s.retiredText.insert(itt)
            return current.completion.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    /// Clean logout. Returns Time2Wait/Time2Retain from the target.
    public func logout(reason: LogoutRequestPDU.Reason = .closeSession) async throws -> LogoutResponsePDU {
        try await waitForImmediateSendReady()

        let completion = Awaitable<LogoutResponsePDU>()
        let enqueueOutcome: Result<OutboundSendPipeline.SendKick, any Error> = try coreLock.withLock { s in
            try Self.ensureOpenLocked(s)
            var req = LogoutRequestPDU()
            req.immediate = true
            req.reason = reason
            req.initiatorTaskTag = Self.allocateITTLocked(&s)
            req.cid = loginConfig.cid
            req.cmdSN = s.cmdSN
            req.expStatSN = s.expStatSN
            let wireBytes = s.serializer.serialize(req)
            do {
                let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                s.pendingLogout = (frameID: frameID, completion: completion)
                return .success(kick)
            } catch {
                return .failure(error)
            }
        }
        switch enqueueOutcome {
        case .success(let kick):
            sendPipeline.kick(kick)
        case .failure(let enqueueError):
            await close(reason: .connectionLost("send failed: \(enqueueError)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }

        let response = try await withTaskCancellationHandler {
            try await suspendAwaitable(completion)
        } onCancel: {
            Task { await self.cancelLogout(completion) }
        }
        await close(reason: .closed)
        return response
    }

    private nonisolated func cancelLogout(_ expected: Awaitable<LogoutResponsePDU>) async {
        let frameID: UInt64? = coreLock.withLock { s in
            guard let current = s.pendingLogout, current.completion === expected else { return nil }
            return current.frameID
        }
        guard let frameID else { return }
        guard await ensureFrameDrainedBeforeCancel(frameID) else { return }
        let cont: UnsafeContinuation<LogoutResponsePDU, any Error>? = coreLock.withLock { s in
            guard s.pendingLogout?.completion === expected else { return nil }
            s.pendingLogout = nil
            return expected.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    /// Await connection teardown (the session layer's recovery trigger).
    public nonisolated func waitClosed() async -> ConnectionError {
        await withCheckedContinuation { c in
            let immediate: ConnectionError? = coreLock.withLock { s in
                if s.state == .closed { return s.closeReason ?? .closed }
                s.closeWaiters.append(c)
                return nil
            }
            if let immediate {
                c.resume(returning: immediate)
            }
        }
    }

    public nonisolated func close() async {
        await close(reason: .closed)
    }

    // MARK: - Internals

    private nonisolated func suspendAwaitable<V: Sendable>(_ box: Awaitable<V>) async throws -> V {
        try await withUnsafeThrowingContinuation { cont in
            let immediate: Result<V, any Error>? = coreLock.withLock { _ in
                if let buffered = box.buffered {
                    box.buffered = nil
                    return buffered
                }
                box.continuation = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    @inline(__always)
    private static func ensureOpenLocked(_ s: CoreState) throws {
        guard s.state == .fullFeature else {
            throw s.closeReason ?? ConnectionError.closed
        }
    }

    @inline(__always)
    private static func allocateITTLocked(_ s: inout CoreState) -> UInt32 {
        var candidate = s.nextITT
        for _ in 0 ..< 4096 {
            if candidate != 0,
               candidate != 0xFFFF_FFFF,
               s.pendingTasks[candidate] == nil,
               s.pendingPings[candidate] == nil,
               s.pendingTMFs[candidate] == nil,
               s.pendingText[candidate] == nil,
               !s.retiredTaskITTs.contains(candidate)
            {
                break
            }
            candidate &+= 1
            if candidate == 0 || candidate == 0xFFFF_FFFF { candidate = 1 }
        }
        s.nextITT = candidate &+ 1
        if s.nextITT == 0 || s.nextITT == 0xFFFF_FFFF { s.nextITT = 1 }
        return candidate
    }

    private static func recordRetiredTaskITTLocked(_ s: inout CoreState, _ itt: UInt32) {
        guard s.retiredTaskITTs.insert(itt).inserted else { return }
        s.retiredTaskOrder.append(itt)
        if s.retiredTaskOrder.count > Self.maxRetiredTaskITTs,
           let evicted = s.retiredTaskOrder.popFirst()
        {
            s.retiredTaskITTs.remove(evicted)
        }
    }

    @inline(__always)
    private static func openWindowSlotsLocked(_ s: CoreState) -> Int {
        guard s.state == .fullFeature, Serial.lte(s.cmdSN, s.maxCmdSN) else { return 0 }
        let diff = UInt64(s.maxCmdSN &- s.cmdSN) + 1
        return Int(min(diff, UInt64(Int.max)))
    }

    /// Wakes ONLY as many queued window waiters as there are newly available
    /// `CmdSN` slots (minus already-woken permits in flight), returning their
    /// continuations to be resumed outside `coreLock`.
    private nonisolated func collectWindowWakeupsLocked(_ s: inout CoreState) -> [UnsafeContinuation<Void, any Error>] {
        guard s.state == .fullFeature, !s.windowWaiters.isEmpty, !sendPipeline.isBackpressured else {
            return []
        }
        let available = Self.openWindowSlotsLocked(s) - s.windowWakeupsPending
        guard available > 0 else { return [] }
        let toWake = min(available, s.windowWaiters.count)
        var toResume: [UnsafeContinuation<Void, any Error>] = []
        toResume.reserveCapacity(toWake)
        for _ in 0 ..< toWake {
            guard let waiter = s.windowWaiters.popFirst() else { break }
            waiter.grantedPermit = true
            s.windowWakeupsPending += 1
            s.windowWakeupCount &+= 1
            if let c = waiter.takeCompletion(.success(())) {
                toResume.append(c)
            }
        }
        return toResume
    }

    private nonisolated func wakeWindowWaitersAndResume() {
        let toResume = coreLock.withLock { s in
            collectWindowWakeupsLocked(&s)
        }
        for c in toResume { c.resume() }
    }

    private static func releaseWindowPermitLocked(_ s: inout CoreState, wakeNext: Bool) {
        guard s.state == .fullFeature else { return }
        if s.windowWakeupsPending > 0 {
            s.windowWakeupsPending -= 1
        }
        _ = wakeNext
    }

    private nonisolated func releaseWindowPermitAndWake() {
        let toResume = coreLock.withLock { s -> [UnsafeContinuation<Void, any Error>] in
            guard s.state == .fullFeature else { return [] }
            if s.windowWakeupsPending > 0 {
                s.windowWakeupsPending -= 1
            }
            return collectWindowWakeupsLocked(&s)
        }
        for c in toResume { c.resume() }
    }

    private nonisolated func waitForCommandSlot(
        shouldContinue: @Sendable (CoreState) -> Bool = { _ in true }
    ) async throws -> Bool {
        var holdsPermit = false
        do {
            while true {
                enum SlotStep {
                    case ready(Bool)
                    case cancelled
                    case stopped
                    case waitSpace
                    case waitWindow(WindowWaiter)
                }
                let curPermit = holdsPermit
                let (step, wakeOthers, nextPermit): (SlotStep, [UnsafeContinuation<Void, any Error>], Bool) = try coreLock.withLock { s in
                    try Self.ensureOpenLocked(s)
                    if Task.isCancelled {
                        var w: [UnsafeContinuation<Void, any Error>] = []
                        if curPermit {
                            if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                            w = collectWindowWakeupsLocked(&s)
                        }
                        return (.cancelled, w, false)
                    }
                    if !shouldContinue(s) {
                        var w: [UnsafeContinuation<Void, any Error>] = []
                        if curPermit {
                            if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                            w = collectWindowWakeupsLocked(&s)
                        }
                        return (.stopped, w, false)
                    }
                    if sendPipeline.isBackpressured {
                        if curPermit {
                            if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                        }
                        return (.waitSpace, [], false)
                    }
                    let windowReady = curPermit
                        ? Serial.lte(s.cmdSN, s.maxCmdSN)
                        : (s.windowWaiters.isEmpty && Self.openWindowSlotsLocked(s) > s.windowWakeupsPending)
                    if !windowReady {
                        var w: [UnsafeContinuation<Void, any Error>] = []
                        if curPermit {
                            if s.windowWakeupsPending > 0 { s.windowWakeupsPending -= 1 }
                            w = collectWindowWakeupsLocked(&s)
                        }
                        let waiter = WindowWaiter()
                        s.windowWaiters.append(waiter)
                        return (.waitWindow(waiter), w, false)
                    }
                    return (.ready(curPermit), [], curPermit)
                }
                holdsPermit = nextPermit
                for c in wakeOthers { c.resume() }

                switch step {
                case .ready(let p): return p
                case .cancelled: throw CancellationError()
                case .stopped: return false
                case .waitSpace:
                    try await sendPipeline.waitForSpace()
                case .waitWindow(let waiter):
                    do {
                        try await withTaskCancellationHandler {
                            try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                                let immediate: Result<Void, any Error>? = coreLock.withLock { _ in
                                    if let ready = waiter.buffered {
                                        waiter.buffered = nil
                                        return ready
                                    }
                                    waiter.continuation = cont
                                    return nil
                                }
                                if let immediate {
                                    cont.resume(with: immediate)
                                }
                            }
                        } onCancel: {
                            self.cancelWindowWaiter(waiter)
                        }
                    } catch {
                        if waiter.grantedPermit {
                            releaseWindowPermitAndWake()
                        }
                        throw error
                    }
                    holdsPermit = waiter.grantedPermit
                }
            }
        } catch {
            if holdsPermit {
                releaseWindowPermitAndWake()
            }
            throw error
        }
    }

    private nonisolated func waitForImmediateSendReady() async throws {
        while true {
            let needSpace: Bool = try coreLock.withLock { s in
                try Self.ensureOpenLocked(s)
                try Task.checkCancellation()
                return sendPipeline.isBackpressured
            }
            if needSpace {
                try await sendPipeline.waitForSpace()
                continue
            }
            return
        }
    }

    private nonisolated func cancelWindowWaiter(_ waiter: WindowWaiter) {
        let cont: UnsafeContinuation<Void, any Error>? = coreLock.withLock { s in
            guard let removed = s.windowWaiters.removeFirst(where: { $0 === waiter }) else {
                return nil
            }
            return removed.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    private nonisolated func ensureFrameDrainedBeforeCancel(_ frameID: UInt64) async -> Bool {
        let isOpen = coreLock.withLock { $0.state == .fullFeature }
        guard isOpen else { return false }
        if frameID == 0 || sendPipeline.isFrameSent(frameID) {
            return true
        }
        let drained = await sendPipeline.waitForFrameSent(frameID, timeout: cancelledSendDrainGrace)
        if !drained {
            let stillOpen = coreLock.withLock { $0.state == .fullFeature }
            if stillOpen && !sendPipeline.isFrameSent(frameID) {
                await close(reason: .connectionLost("send stalled after caller cancellation"))
            }
            return false
        }
        return coreLock.withLock { $0.state == .fullFeature }
    }

    private nonisolated func sendAndAwaitRaw(_ bytes: Data) async throws {
        if coreLock.withLock({ $0.state == .closed }) {
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }
        do {
            try await sendPipeline.sendAndAwait(bytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }
    }

    private nonisolated func enqueueReadLoopOutboundLocked(_ s: inout CoreState, _ action: ReadLoopOutboundAction) throws {
        guard s.readLoopOutboundQueue.count < Self.maxReadLoopOutboundQueue else {
            throw ConnectionError.protocolError("outbound response queue overflow")
        }
        s.readLoopOutboundQueue.append(action)
        if s.readLoopOutboundTask == nil {
            s.readLoopOutboundTask = Task { [weak self] in
                await self?.drainReadLoopOutbound()
            }
        }
    }

    private nonisolated func drainReadLoopOutbound() async {
        while true {
            let action: ReadLoopOutboundAction? = coreLock.withLock { s in
                guard s.state == .fullFeature, let next = s.readLoopOutboundQueue.popFirst() else {
                    s.readLoopOutboundTask = nil
                    return nil
                }
                return next
            }
            guard let action else { return }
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
                    let wire: Data = try coreLock.withLock { s in
                        if s.state == .closed { throw s.closeReason ?? ConnectionError.closed }
                        var reply = NopOutPDU()
                        reply.immediate = true
                        reply.initiatorTaskTag = 0xFFFF_FFFF
                        reply.targetTransferTag = ttt
                        reply.lun = lun
                        reply.cmdSN = s.cmdSN
                        reply.expStatSN = s.expStatSN
                        reply.dataSegment = payload
                        return s.serializer.serialize(reply)
                    }
                    try await sendAndAwaitRaw(wire)
                case let .targetRequestedLogout(deadlineSeconds):
                    try await sendTargetRequestedLogout(deadlineSeconds: deadlineSeconds)
                }
            } catch let error as ConnectionError {
                coreLock.withLock { $0.readLoopOutboundTask = nil }
                await close(reason: error)
                return
            } catch {
                coreLock.withLock { $0.readLoopOutboundTask = nil }
                await close(reason: .connectionLost("\(error)"))
                return
            }
        }
    }

    // MARK: - Nonisolated Receive Loop

    private nonisolated func runReadLoop(initialDeframer: PDUDeframer) async {
        var deframer = initialDeframer
        do {
            while coreLock.withLock({ $0.state == .fullFeature }) {
                guard let chunk = try await transport.receive() else {
                    await close(reason: .connectionLost("EOF"))
                    return
                }
                try deframer.drainForConnection(chunk) { pdu, preCopied in
                    try self.handleBorrowed(pdu, preCopiedData: preCopied)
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

    private nonisolated func handleBorrowed(_ pdu: BorrowedPDU, preCopiedData: Data?) throws {
        guard let opcode = pdu.opcode else {
            throw PDUError.unknownOpcode(pdu.opcodeByte)
        }
        switch opcode {
        case .scsiDataIn:
            try handleBorrowedDataIn(pdu, preCopiedData: preCopiedData)
        case .scsiResponse:
            try handleBorrowedSCSIResponse(pdu)
        case .r2t:
            try handleBorrowedR2T(pdu)
        default:
            try handleCold(pdu.materialize())
        }
    }

    private nonisolated func handleBorrowedSCSIResponse(_ pdu: BorrowedPDU) throws {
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

        let senseData: Data?
        if status == 0x02, pdu.data.count >= 2 {
            let senseLen = Int(UInt16(bigEndian: pdu.data.loadUnaligned(fromByteOffset: 0, as: UInt16.self)))
            if pdu.data.count >= 2 + senseLen {
                senseData = senseLen > 0
                    ? Data(bytes: pdu.data.baseAddress!.advanced(by: 2), count: senseLen)
                    : Data()
            } else {
                senseData = nil
            }
        } else {
            senseData = nil
        }

        let (taskCont, taskResult, windowConts): (
            UnsafeContinuation<SCSITaskResult, any Error>?,
            Result<SCSITaskResult, any Error>?,
            [UnsafeContinuation<Void, any Error>]
        ) = try coreLock.withLockUnchecked { s in
            try Self.advanceStatSNLocked(&s, statSN)
            let wConts = updateWindowLocked(&s, expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)

            guard let pending = s.pendingTasks.removeValue(forKey: itt) else {
                if s.retiredTaskITTs.remove(itt) != nil {
                    return (nil, nil, wConts)
                }
                throw ConnectionError.protocolError("SCSI response for unknown ITT \(itt)")
            }
            if pending.terminated { return (nil, nil, wConts) }
            guard response == .commandCompleted else {
                let err: Result<SCSITaskResult, any Error> = .failure(ConnectionError.protocolError("target failure response"))
                return (pending.takeCompletion(err), err, wConts)
            }

            var result = SCSITaskResult(status: status)
            result.residualCount = residualCount
            result.residualIsOverflow = residualOverflow
            if case .read(let expected) = pending.direction {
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
            result.sense = senseData
            let ok: Result<SCSITaskResult, any Error> = .success(result)
            return (pending.takeCompletion(ok), ok, wConts)
        }

        for w in windowConts { w.resume() }
        if let taskCont, let taskResult {
            taskCont.resume(with: taskResult)
        }
    }

    private nonisolated func handleBorrowedDataIn(_ pdu: BorrowedPDU, preCopiedData: Data?) throws {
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
        let offset = Int(bufferOffset)
        let segLen = pdu.data.count
        let end = offset + segLen

        // For the overwhelmingly common single-PDU phase-collapsed Data-In path
        // (statusPresent && offset == 0), materialize the payload OUTSIDE
        // `coreLock` if not already pre-copied by fused RX copy+CRC32C.
        let singlePDUPayload: Data?
        if statusPresent && offset == 0 {
            if let preCopiedData {
                singlePDUPayload = preCopiedData
            } else if segLen > 0, let base = pdu.data.baseAddress {
                if let ptr = malloc(segLen) {
                    ptr.copyMemory(from: base, byteCount: segLen)
                    singlePDUPayload = Data(bytesNoCopy: ptr, count: segLen, deallocator: .free)
                } else {
                    singlePDUPayload = Data(bytes: base, count: segLen)
                }
            } else {
                singlePDUPayload = Data()
            }
        } else {
            singlePDUPayload = nil
        }

        let (taskCont, taskResult, windowConts): (
            UnsafeContinuation<SCSITaskResult, any Error>?,
            Result<SCSITaskResult, any Error>?,
            [UnsafeContinuation<Void, any Error>]
        ) = try coreLock.withLockUnchecked { s in
            let wConts = updateWindowLocked(&s, expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)
            if statusPresent { try Self.advanceStatSNLocked(&s, statSN) }

            guard let pending = s.pendingTasks[itt] else {
                if s.retiredTaskITTs.contains(itt) {
                    if statusPresent {
                        s.retiredTaskITTs.remove(itt)
                    }
                    return (nil, nil, wConts)
                }
                throw ConnectionError.protocolError("Data-In for unknown ITT \(itt)")
            }
            if pending.terminated {
                if statusPresent { s.pendingTasks.removeValue(forKey: itt) }
                return (nil, nil, wConts)
            }
            guard case .read(let expected) = pending.direction else {
                throw ConnectionError.protocolError("Data-In for non-read task")
            }
            guard dataSN == pending.nextDataSN else {
                throw ConnectionError.protocolError(
                    "Data-In DataSN \(dataSN), expected \(pending.nextDataSN)")
            }
            pending.nextDataSN &+= 1
            guard offset == pending.receivedBytes else {
                throw ConnectionError.protocolError(
                    "Data-In at offset \(offset), expected \(pending.receivedBytes)")
            }
            guard end <= Int(expected) else {
                throw ConnectionError.protocolError(
                    "Data-In outside read buffer (offset \(offset), \(segLen) bytes)")
            }

            if statusPresent && offset == 0 && !pending.hasReadBuffer {
                pending.receivedBytes = end
                s.pendingTasks.removeValue(forKey: itt)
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
                let payload = singlePDUPayload ?? Data()
                if valid == payload.count {
                    result.data = payload
                } else if valid < payload.count {
                    result.data = valid > 0 ? Data(payload.prefix(valid)) : Data()
                } else {
                    var buf = Data(capacity: valid)
                    if !payload.isEmpty { buf.append(payload) }
                    buf.append(contentsOf: repeatElement(UInt8(0), count: valid - payload.count))
                    result.data = buf
                }
                let ok: Result<SCSITaskResult, any Error> = .success(result)
                return (pending.takeCompletion(ok), ok, wConts)
            }

            if !pending.hasReadBuffer {
                pending.readBuffer = Data(capacity: Int(expected))
                pending.hasReadBuffer = true
            }
            if segLen > 0 {
                pending.readBuffer.append(contentsOf: pdu.data)
            }
            pending.receivedBytes = end

            if statusPresent {
                s.pendingTasks.removeValue(forKey: itt)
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
                let ok: Result<SCSITaskResult, any Error> = .success(result)
                return (pending.takeCompletion(ok), ok, wConts)
            }
            return (nil, nil, wConts)
        }

        for w in windowConts { w.resume() }
        if let taskCont, let taskResult {
            taskCont.resume(with: taskResult)
        }
    }

    private nonisolated func handleBorrowedR2T(_ pdu: BorrowedPDU) throws {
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

        struct DirectR2T {
            let lun: UInt64
            let data: Data
            let range: Range<Int>
            let expStatSN: UInt32
            let segSize: Int
            let serializer: PDUSerializer
        }

        let (directR2T, windowConts): (DirectR2T?, [UnsafeContinuation<Void, any Error>]) = try coreLock.withLock { s in
            let wConts = updateWindowLocked(&s, expCmdSN: expCmdSN, maxCmdSN: maxCmdSN)

            guard let pending = s.pendingTasks[itt] else {
                throw ConnectionError.protocolError("R2T for unknown ITT \(itt)")
            }
            guard case .write(let data) = pending.direction else {
                throw ConnectionError.protocolError("R2T for non-write task")
            }
            guard r2tSN == pending.nextR2TSN else {
                throw ConnectionError.protocolError(
                    "R2T R2TSN \(r2tSN), expected \(pending.nextR2TSN)")
            }
            pending.nextR2TSN &+= 1
            let start = Int(bufferOffset)
            let length = Int(desiredLength)
            guard length <= Int(s.parameters.maxBurstLength) else {
                throw ConnectionError.protocolError(
                    "R2T requests \(length) bytes, MaxBurstLength is \(s.parameters.maxBurstLength)")
            }
            guard start + length <= data.count else {
                throw ConnectionError.protocolError("R2T requests bytes beyond write buffer")
            }

            // Direct non-backpressured fast path: avoids spawning an outbound
            // Task and awaiting send completion on every R2T burst <= 256 KiB.
            // Require `readLoopOutboundTask == nil` so we never overtake or
            // interleave with an active multi-chunk outbound task whose queue
            // already popped its last item.
            if s.readLoopOutboundQueue.isEmpty && s.readLoopOutboundTask == nil && !sendPipeline.isBackpressured && length <= Self.r2tWireBatchBytes {
                let d = DirectR2T(
                    lun: pending.lun,
                    data: data,
                    range: start ..< (start + length),
                    expStatSN: s.expStatSN,
                    segSize: max(1, Int(s.parameters.targetMaxRecvDataSegmentLength)),
                    serializer: s.serializer
                )
                return (d, wConts)
            }

            try enqueueReadLoopOutboundLocked(&s, .r2tDataOut(
                itt: itt,
                lun: pending.lun,
                ttt: ttt,
                data: data,
                range: start ..< (start + length),
                bufferOffsetBase: bufferOffset
            ))
            return (nil, wConts)
        }

        for w in windowConts { w.resume() }

        if let direct = directR2T {
            let (wire, _) = direct.serializer.serializeDataOutSequence(
                itt: itt,
                lun: direct.lun,
                ttt: ttt,
                expStatSN: direct.expStatSN,
                data: direct.data,
                range: direct.range,
                bufferOffsetBase: bufferOffset,
                maxSegmentLength: direct.segSize,
                startingDataSN: 0,
                markFinalPDU: true
            )
            _ = try sendPipeline.enqueue(wire)
        }
    }

    private nonisolated func handleCold(_ raw: RawPDU) throws {
        let pdu = try AnyPDU.decode(raw)
        let (windowConts, resumeAction): (
            [UnsafeContinuation<Void, any Error>],
            (@Sendable () -> Void)?
        ) = try coreLock.withLock { s in
            var wConts: [UnsafeContinuation<Void, any Error>] = []
            var action: (@Sendable () -> Void)? = nil
            switch pdu {
            case .nopIn(let nop):
                wConts = updateWindowLocked(&s, expCmdSN: nop.expCmdSN, maxCmdSN: nop.maxCmdSN)
                if nop.initiatorTaskTag != 0xFFFF_FFFF {
                    if let entry = s.pendingPings.removeValue(forKey: nop.initiatorTaskTag) {
                        try Self.advanceStatSNLocked(&s, nop.statSN)
                        if let c = entry.completion.takeCompletion(.success(())) {
                            action = { c.resume() }
                        }
                    } else if s.retiredPings.remove(nop.initiatorTaskTag) != nil {
                        try Self.advanceStatSNLocked(&s, nop.statSN)
                    } else {
                        throw ConnectionError.protocolError("NOP-In echo for unknown ITT")
                    }
                } else if nop.isPing {
                    let payload = Data(nop.dataSegment.prefix(Int(s.parameters.targetMaxRecvDataSegmentLength)))
                    try enqueueReadLoopOutboundLocked(&s, .nopEcho(
                        ttt: nop.targetTransferTag,
                        lun: nop.lun,
                        payload: payload
                    ))
                }
            case .tmfResponse(let resp):
                try Self.advanceStatSNLocked(&s, resp.statSN)
                wConts = updateWindowLocked(&s, expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
                if let entry = s.pendingTMFs.removeValue(forKey: resp.initiatorTaskTag) {
                    let value = resp.response
                    if let c = entry.completion.takeCompletion(.success(value)) {
                        action = { c.resume(returning: value) }
                    }
                } else if s.retiredTMFs.remove(resp.initiatorTaskTag) == nil {
                    throw ConnectionError.protocolError("TMF response for unknown ITT")
                }
            case .textResponse(let resp):
                try Self.advanceStatSNLocked(&s, resp.statSN)
                wConts = updateWindowLocked(&s, expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
                action = try handleTextResponseLocked(&s, resp)
            case .logoutResponse(let resp):
                try Self.advanceStatSNLocked(&s, resp.statSN)
                wConts = updateWindowLocked(&s, expCmdSN: resp.expCmdSN, maxCmdSN: resp.maxCmdSN)
                guard let entry = s.pendingLogout else {
                    throw ConnectionError.protocolError("unsolicited logout response")
                }
                s.pendingLogout = nil
                if let c = entry.completion.takeCompletion(.success(resp)) {
                    action = { c.resume(returning: resp) }
                }
            case .asyncMessage(let msg):
                try Self.advanceStatSNLocked(&s, msg.statSN)
                wConts = updateWindowLocked(&s, expCmdSN: msg.expCmdSN, maxCmdSN: msg.maxCmdSN)
                switch msg.event {
                case .logoutRequest:
                    if s.pendingLogout == nil {
                        try enqueueReadLoopOutboundLocked(&s, .targetRequestedLogout(deadlineSeconds: msg.parameter3))
                    }
                case .sessionDropNotification, .connectionDropNotification:
                    throw ConnectionError.targetRequestedLogout
                default:
                    break
                }
            case .reject(let reject):
                try Self.advanceStatSNLocked(&s, reject.statSN)
                wConts = updateWindowLocked(&s, expCmdSN: reject.expCmdSN, maxCmdSN: reject.maxCmdSN)
                action = try handleRejectLocked(&s, reject)
            case .loginResponse:
                throw ConnectionError.protocolError("login response in full-feature phase")
            case .scsiResponse, .scsiDataIn, .r2t:
                throw ConnectionError.protocolError("unexpected fallback dispatch for data-path PDU")
            default:
                throw ConnectionError.protocolError("unexpected initiator-opcode PDU from target")
            }
            return (wConts, action)
        }

        for w in windowConts { w.resume() }
        resumeAction?()
    }

    @inline(__always)
    private static func advanceStatSNLocked(_ s: inout CoreState, _ statSN: UInt32) throws {
        guard statSN == s.expStatSN else {
            throw ConnectionError.protocolError("StatSN \(statSN), expected \(s.expStatSN)")
        }
        s.expStatSN &+= 1
    }

    @inline(__always)
    private nonisolated func updateWindowLocked(
        _ s: inout CoreState,
        expCmdSN: UInt32,
        maxCmdSN newMax: UInt32
    ) -> [UnsafeContinuation<Void, any Error>] {
        if Serial.lt(s.expCmdSNSeen, expCmdSN) { s.expCmdSNSeen = expCmdSN }
        if Serial.lt(s.maxCmdSN, newMax) {
            s.maxCmdSN = newMax
            if !s.windowWaiters.isEmpty {
                return collectWindowWakeupsLocked(&s)
            }
        }
        return []
    }

    private nonisolated func sendR2TDataOutSequence(
        itt: UInt32,
        lun: UInt64,
        ttt: UInt32,
        data: Data,
        range: Range<Int>,
        bufferOffsetBase: UInt32
    ) async throws {
        let (segSize, serializer): (Int, PDUSerializer) = coreLock.withLock { s in
            (max(1, Int(s.parameters.targetMaxRecvDataSegmentLength)), s.serializer)
        }
        let batchPayloadLimit = max(segSize, (Self.r2tWireBatchBytes / segSize) * segSize)
        var dataSN: UInt32 = 0
        var offset = 0
        let total = range.count
        while offset < total {
            let expStatSN: UInt32 = try coreLock.withLock { s in
                if s.state == .closed { throw s.closeReason ?? ConnectionError.closed }
                return s.expStatSN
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

    private nonisolated func handleTextResponseLocked(_ s: inout CoreState, _ resp: TextResponsePDU) throws -> (@Sendable () -> Void)? {
        guard var entry = s.pendingText[resp.initiatorTaskTag] else {
            if s.retiredText.contains(resp.initiatorTaskTag) {
                if resp.final {
                    s.retiredText.remove(resp.initiatorTaskTag)
                } else {
                    s.retiredText.remove(resp.initiatorTaskTag)
                    throw ConnectionError.connectionLost("cancelled multi-PDU text exchange")
                }
                return nil
            }
            throw ConnectionError.protocolError("text response for unknown ITT")
        }
        entry.buffer.append(resp.dataSegment)
        guard entry.buffer.count <= Self.maxTextResponseBytes else {
            // Leave entry in `s.pendingText` so `close(reason: error)` fails
            // its continuation cleanly outside `coreLock`.
            throw ConnectionError.protocolError(
                "text response exceeded \(Self.maxTextResponseBytes) bytes")
        }
        if !resp.final {
            guard resp.targetTransferTag != 0xFFFF_FFFF else {
                throw ConnectionError.protocolError("non-final text response with reserved TTT")
            }
            s.pendingText[resp.initiatorTaskTag] = entry
            let itt = resp.initiatorTaskTag
            let ttt = resp.targetTransferTag
            let lun = resp.lun
            s.textContinuationTasks[itt]?.cancel()
            s.textContinuationTasks[itt] = Task { [weak self] in
                await self?.runTextContinuation(itt: itt, ttt: ttt, lun: lun)
            }
            return nil
        } else {
            let oldTask = s.textContinuationTasks.removeValue(forKey: resp.initiatorTaskTag)
            oldTask?.cancel()
            s.pendingText.removeValue(forKey: resp.initiatorTaskTag)
            let result: Result<TextParameters, any Error>
            do {
                result = .success(try TextParameters.decode(entry.buffer))
            } catch {
                result = .failure(error)
            }
            if let c = entry.completion.takeCompletion(result) {
                return { c.resume(with: result) }
            }
            return nil
        }
    }

    private nonisolated func runTextContinuation(itt: UInt32, ttt: UInt32, lun: UInt64) async {
        defer { _ = coreLock.withLock { $0.textContinuationTasks.removeValue(forKey: itt) } }
        do {
            try await sendTextContinuation(itt: itt, ttt: ttt, lun: lun)
        } catch is CancellationError {
            return
        } catch let error as ConnectionError {
            if coreLock.withLock({ $0.state != .closed }) {
                await close(reason: error)
            }
        } catch {
            if coreLock.withLock({ $0.state != .closed }) {
                await close(reason: .connectionLost("\(error)"))
            }
        }
    }

    private nonisolated func sendTextContinuation(itt: UInt32, ttt: UInt32, lun: UInt64) async throws {
        let holdsPermit = try await waitForCommandSlot(shouldContinue: { $0.pendingText[itt] != nil })
        let outcome: Result<OutboundSendPipeline.SendKick?, any Error> = coreLock.withLock { s in
            guard s.pendingText[itt] != nil else {
                if holdsPermit && s.windowWakeupsPending > 0 {
                    s.windowWakeupsPending -= 1
                }
                return .success(nil)
            }
            let myCmdSN = s.cmdSN
            s.cmdSN &+= 1
            if holdsPermit && s.windowWakeupsPending > 0 {
                s.windowWakeupsPending -= 1
            }
            var req = TextRequestPDU()
            req.initiatorTaskTag = itt
            req.targetTransferTag = ttt
            req.lun = lun
            req.cmdSN = myCmdSN
            req.expStatSN = s.expStatSN
            let wireBytes = s.serializer.serialize(req)
            do {
                let (frameID, kick) = try sendPipeline.enqueueDeferred(wireBytes)
                if var entry = s.pendingText[itt] {
                    entry.frameID = frameID
                    s.pendingText[itt] = entry
                }
                return .success(kick)
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case .success(let kick):
            if let kick {
                sendPipeline.kick(kick)
            }
        case .failure(let sendErr):
            await close(reason: .connectionLost("send failed: \(sendErr)"))
            throw coreLock.withLock { $0.closeReason ?? ConnectionError.closed }
        }
        wakeWindowWaitersAndResume()
    }

    private nonisolated func sendTargetRequestedLogout(deadlineSeconds: UInt16) async throws {
        let prep: (completion: Awaitable<LogoutResponsePDU>, wire: Data)? = try coreLock.withLock { s in
            guard s.pendingLogout == nil else { return nil }
            if s.state == .closed { throw s.closeReason ?? ConnectionError.closed }
            let completion = Awaitable<LogoutResponsePDU>()
            s.pendingLogout = (frameID: 0, completion: completion)
            var req = LogoutRequestPDU()
            req.immediate = true
            req.reason = .closeSession
            req.initiatorTaskTag = Self.allocateITTLocked(&s)
            req.cid = loginConfig.cid
            req.cmdSN = s.cmdSN
            req.expStatSN = s.expStatSN
            return (completion, s.serializer.serialize(req))
        }
        guard let prep else { return }
        try await sendAndAwaitRaw(prep.wire)

        let seconds = deadlineSeconds == 0 ? 5 : Int(min(deadlineSeconds, 30))
        let limit = Duration.seconds(seconds)
        Task { [weak self] in
            await self?.awaitLogoutThenClose(prep.completion, within: limit)
        }
    }

    private nonisolated func awaitLogoutThenClose(
        _ completion: Awaitable<LogoutResponsePDU>, within limit: Duration
    ) async {
        _ = try? await withDeadline(limit) { [weak self] in
            guard let self else { throw ConnectionError.closed }
            _ = try await self.suspendAwaitable(completion)
        }
        await close(reason: .targetRequestedLogout)
    }

    private nonisolated func handleRejectLocked(_ s: inout CoreState, _ reject: RejectPDU) throws -> (@Sendable () -> Void)? {
        if reject.dataSegment.count >= 48 {
            let itt = reject.dataSegment.beU32(16)
            if let pending = s.pendingTasks.removeValue(forKey: itt) {
                var action: (@Sendable () -> Void)? = nil
                if !pending.terminated {
                    pending.terminated = true
                    let err: Result<SCSITaskResult, any Error> = .failure(ConnectionError.taskRejected(reject.reason))
                    if let c = pending.takeCompletion(err) {
                        action = { c.resume(with: err) }
                    }
                }
                Self.recordRetiredTaskITTLocked(&s, itt)
                return action
            }
            if s.retiredTaskITTs.contains(itt) {
                return nil
            }
            if let ping = s.pendingPings.removeValue(forKey: itt) {
                let err: Result<Void, any Error> = .failure(ConnectionError.taskRejected(reject.reason))
                if let c = ping.completion.takeCompletion(err) {
                    return { c.resume(with: err) }
                }
                return nil
            }
            if let entry = s.pendingTMFs.removeValue(forKey: itt) {
                let err: Result<TMFResponsePDU.Response, any Error> = .failure(ConnectionError.taskRejected(reject.reason))
                if let c = entry.completion.takeCompletion(err) {
                    return { c.resume(with: err) }
                }
                return nil
            }
            if let entry = s.pendingText.removeValue(forKey: itt) {
                s.textContinuationTasks.removeValue(forKey: itt)?.cancel()
                let err: Result<TextParameters, any Error> = .failure(ConnectionError.taskRejected(reject.reason))
                if let c = entry.completion.takeCompletion(err) {
                    return { c.resume(with: err) }
                }
                return nil
            }
        }
        throw ConnectionError.protocolError("Reject (\(reject.reason)) for unidentifiable PDU")
    }

    private nonisolated func handleTaskCancelled(itt: UInt32) async {
        let frameID: UInt64? = coreLock.withLock { s in
            guard s.state == .fullFeature, let pending = s.pendingTasks[itt], !pending.terminated else {
                return nil
            }
            return pending.sendFrameID
        }
        guard let frameID else { return }
        guard await ensureFrameDrainedBeforeCancel(frameID) else { return }
        abortOnCancel(itt: itt)
    }

    private nonisolated func abortOnCancel(itt: UInt32) {
        let abortInfo: (cont: UnsafeContinuation<SCSITaskResult, any Error>?, lun: UInt64, refCmdSN: UInt32)? = coreLock.withLock { s in
            guard s.state == .fullFeature, let pending = s.pendingTasks[itt], !pending.terminated else {
                return nil
            }
            pending.terminated = true
            pending.readBuffer = Data()
            pending.hasReadBuffer = false
            let c = pending.takeCompletion(.failure(CancellationError()))
            return (c, pending.lun, pending.cmdSN)
        }
        guard let abortInfo else { return }
        abortInfo.cont?.resume(throwing: CancellationError())
        Task { await self.sendBestEffortAbort(itt: itt, lun: abortInfo.lun, refCmdSN: abortInfo.refCmdSN) }
    }

    private nonisolated func sendBestEffortAbort(itt: UInt32, lun: UInt64, refCmdSN: UInt32) async {
        let response: TMFResponsePDU.Response? = try? await withDeadline(.seconds(5)) { [weak self] in
            guard let self else { return nil }
            return try? await self.taskManagement(
                .abortTask, lun: lun, referencedTaskTag: itt, refCmdSN: refCmdSN)
        }
        let confirmedByTarget = response == .functionComplete || response == .taskDoesNotExist
        coreLock.withLock { s in
            if let pending = s.pendingTasks[itt], pending.terminated {
                s.pendingTasks.removeValue(forKey: itt)
                if !confirmedByTarget {
                    Self.recordRetiredTaskITTLocked(&s, itt)
                }
            }
        }
    }

    private struct CloseDrainPayload: @unchecked Sendable {
        let readLoop: Task<Void, Never>?
        let outboundTask: Task<Void, Never>?
        let textTasks: [Task<Void, Never>]
        let deadlineTimer: DispatchSourceTimer?
        let taskConts: [UnsafeContinuation<SCSITaskResult, any Error>]
        let pingConts: [UnsafeContinuation<Void, any Error>]
        let tmfConts: [UnsafeContinuation<TMFResponsePDU.Response, any Error>]
        let textConts: [UnsafeContinuation<TextParameters, any Error>]
        let logoutCont: UnsafeContinuation<LogoutResponsePDU, any Error>?
        let windowConts: [UnsafeContinuation<Void, any Error>]
        let closeWaiters: [CheckedContinuation<ConnectionError, Never>]

        func cancelTasksAndTimer() {
            deadlineTimer?.cancel()
            readLoop?.cancel()
            outboundTask?.cancel()
            for t in textTasks { t.cancel() }
        }

        func resumeAll(reason: ConnectionError) {
            for c in taskConts { c.resume(throwing: reason) }
            for c in pingConts { c.resume(throwing: reason) }
            for c in tmfConts { c.resume(throwing: reason) }
            for c in textConts { c.resume(throwing: reason) }
            logoutCont?.resume(throwing: reason)
            for c in windowConts { c.resume(throwing: reason) }
            for w in closeWaiters { w.resume(returning: reason) }
        }
    }

    private nonisolated func drainForCloseLocked(_ s: inout CoreState, reason: ConnectionError) -> CloseDrainPayload {
        s.state = .closed
        s.closeReason = reason
        let readLoop = s.readLoop
        s.readLoop = nil
        let outboundTask = s.readLoopOutboundTask
        s.readLoopOutboundTask = nil
        _ = s.readLoopOutboundQueue.drainAll(keepingCapacity: false)
        let textTasks = Array(s.textContinuationTasks.values)
        s.textContinuationTasks = [:]
        let timer = s.deadlineTimer
        s.deadlineTimer = nil
        s.deadlineTimerTargetNanos = .max

        let drainedTasks = s.pendingTasks.drainValues()
        var taskConts: [UnsafeContinuation<SCSITaskResult, any Error>] = []
        taskConts.reserveCapacity(drainedTasks.count)
        for pending in drainedTasks {
            if let c = pending.takeCompletion(.failure(reason)) {
                taskConts.append(c)
            }
        }

        var pingConts: [UnsafeContinuation<Void, any Error>] = []
        for (_, entry) in s.pendingPings {
            if let c = entry.completion.takeCompletion(.failure(reason)) { pingConts.append(c) }
        }
        s.pendingPings = [:]

        var tmfConts: [UnsafeContinuation<TMFResponsePDU.Response, any Error>] = []
        for (_, entry) in s.pendingTMFs {
            if let c = entry.completion.takeCompletion(.failure(reason)) { tmfConts.append(c) }
        }
        s.pendingTMFs = [:]

        var textConts: [UnsafeContinuation<TextParameters, any Error>] = []
        for (_, entry) in s.pendingText {
            if let c = entry.completion.takeCompletion(.failure(reason)) { textConts.append(c) }
        }
        s.pendingText = [:]

        let logoutCont = s.pendingLogout?.completion.takeCompletion(.failure(reason))
        s.pendingLogout = nil

        s.retiredPings = []
        s.retiredTMFs = []
        s.retiredText = []
        s.retiredTaskITTs = []
        _ = s.retiredTaskOrder.drainAll(keepingCapacity: false)

        let drainedWaiters = s.windowWaiters.drainAll(keepingCapacity: false)
        s.windowWakeupsPending = 0
        var windowConts: [UnsafeContinuation<Void, any Error>] = []
        windowConts.reserveCapacity(drainedWaiters.count)
        for w in drainedWaiters {
            if let c = w.takeCompletion(.failure(reason)) { windowConts.append(c) }
        }

        let closeWaiters = s.closeWaiters
        s.closeWaiters = []

        return CloseDrainPayload(
            readLoop: readLoop,
            outboundTask: outboundTask,
            textTasks: textTasks,
            deadlineTimer: timer,
            taskConts: taskConts,
            pingConts: pingConts,
            tmfConts: tmfConts,
            textConts: textConts,
            logoutCont: logoutCont,
            windowConts: windowConts,
            closeWaiters: closeWaiters
        )
    }

    private nonisolated func close(reason: ConnectionError) async {
        let payload: CloseDrainPayload? = coreLock.withLock { s in
            guard s.state != .closed else { return nil }
            return drainForCloseLocked(&s, reason: reason)
        }
        guard let payload else {
            // Even if already transitioned to `.closed` (e.g. by the deadline timer),
            // ensure `transport.close()` has finished before returning to callers.
            await transport.close()
            return
        }
        payload.cancelTasksAndTimer()
        let sendWorker = sendPipeline.close(error: reason)
        await transport.close()
        if let sendWorker {
            _ = try? await withDeadline(.milliseconds(200)) {
                await sendWorker.value
            }
        }
        payload.resumeAll(reason: reason)
    }
}
