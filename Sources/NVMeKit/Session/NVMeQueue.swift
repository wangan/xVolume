import Dispatch
import Foundation
import XVolumeCore
import os

/// A command's completion: the CQE and, for reads, the bytes the C2HData
/// PDUs delivered.
public struct NVMeCompletion: Sendable {
    public let cqe: CQE
    public let data: Data
}

/// One NVMe/TCP connection, which is one queue pair: ICReq/ICResp, then a
/// Fabrics Connect, then command capsules with their data transfers. Free
/// of retry and recovery policy — that lives in `NVMeController`, exactly
/// as `ISCSIConnection` leaves it to `ISCSISession`.
public actor NVMeQueue {
    private enum State: Equatable {
        case idle
        case connected
        case closed
    }

    // MARK: - Zero-SipHash CID Map & FIFO Queue

    /// Open-addressed hash map keyed by non-zero NVMe `UInt16` Command ID.
    /// Avoids Swift `Dictionary` SipHash overhead on every command submit and
    /// completion while preserving O(1) lookup, insert, and backward-shift delete.
    private struct FastCIDMap<Value> {
        private var keys: [UInt16]
        private var values: [Value?]
        private var mask: Int
        private(set) var count: Int = 0

        init(minimumCapacity: Int = 64) {
            var cap = 64
            while cap < minimumCapacity * 2 { cap <<= 1 }
            self.keys = [UInt16](repeating: 0, count: cap)
            self.values = [Value?](repeating: nil, count: cap)
            self.mask = cap - 1
        }

        @inline(__always)
        private static func slotIndex(_ key: UInt16, mask: Int) -> Int {
            (Int(key) &* 40503) & mask
        }

        private mutating func grow() {
            let oldKeys = keys
            let oldValues = values
            let newCap = keys.count << 1
            let newMask = newCap - 1
            keys = [UInt16](repeating: 0, count: newCap)
            values = [Value?](repeating: nil, count: newCap)
            mask = newMask
            for i in 0 ..< oldKeys.count {
                let k = oldKeys[i]
                if k == 0 { continue }
                var idx = Self.slotIndex(k, mask: newMask)
                while keys[idx] != 0 {
                    idx = (idx + 1) & newMask
                }
                keys[idx] = k
                values[idx] = oldValues[i]
            }
        }

        @inline(__always)
        subscript(key: UInt16) -> Value? {
            get {
                guard key != 0, count > 0 else { return nil }
                var idx = Self.slotIndex(key, mask: mask)
                while true {
                    let k = keys[idx]
                    if k == 0 { return nil }
                    if k == key { return values[idx] }
                    idx = (idx + 1) & mask
                }
            }
            set {
                precondition(key != 0, "FastCIDMap key must be non-zero")
                guard let newValue else {
                    _ = removeValue(forKey: key)
                    return
                }
                if (count + 1) * 4 >= keys.count * 3 {
                    grow()
                }
                var idx = Self.slotIndex(key, mask: mask)
                while true {
                    let k = keys[idx]
                    if k == 0 {
                        keys[idx] = key
                        values[idx] = newValue
                        count += 1
                        return
                    }
                    if k == key {
                        values[idx] = newValue
                        return
                    }
                    idx = (idx + 1) & mask
                }
            }
        }

        @inline(__always)
        mutating func removeValue(forKey key: UInt16) -> Value? {
            guard key != 0, count > 0 else { return nil }
            var idx = Self.slotIndex(key, mask: mask)
            while true {
                let k = keys[idx]
                if k == 0 { return nil }
                if k == key {
                    let removed = values[idx]!
                    count -= 1
                    var hole = idx
                    var next = (hole + 1) & mask
                    while keys[next] != 0 {
                        let nk = keys[next]
                        let ideal = Self.slotIndex(nk, mask: mask)
                        let distNext = (next - ideal) & mask
                        let distHole = (hole - ideal) & mask
                        if distHole < distNext {
                            keys[hole] = nk
                            values[hole] = values[next]
                            hole = next
                        }
                        next = (next + 1) & mask
                    }
                    keys[hole] = 0
                    values[hole] = nil
                    return removed
                }
                idx = (idx + 1) & mask
            }
        }

        mutating func drainValues() -> [Value] {
            guard count > 0 else { return [] }
            var out: [Value] = []
            out.reserveCapacity(count)
            for i in 0 ..< keys.count where keys[i] != 0 {
                if let v = values[i] {
                    out.append(v)
                }
                keys[i] = 0
                values[i] = nil
            }
            count = 0
            return out
        }

        func forEachValue(_ body: (Value) -> Void) {
            guard count > 0 else { return }
            for i in 0 ..< keys.count where keys[i] != 0 {
                if let v = values[i] {
                    body(v)
                }
            }
        }
    }

    /// Amortized O(1) FIFO queue with head-index compaction.
    private struct FIFOQueue<Element: Sendable>: Sendable {
        private var storage: [Element] = []
        private var head: Int = 0

        @inline(__always)
        var isEmpty: Bool { head >= storage.count }

        @inline(__always)
        var count: Int { max(0, storage.count - head) }

        @inline(__always)
        mutating func append(_ element: Element) {
            storage.append(element)
        }

        @inline(__always)
        func peekFirst() -> Element? {
            head < storage.count ? storage[head] : nil
        }

        @inline(__always)
        mutating func popFirst() -> Element? {
            guard head < storage.count else { return nil }
            let elem = storage[head]
            head += 1
            if head >= storage.count {
                storage.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 32 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            }
            return elem
        }

        mutating func removeFirst(where predicate: (Element) -> Bool) -> Element? {
            guard head < storage.count else { return nil }
            for idx in head ..< storage.count where predicate(storage[idx]) {
                let removed = storage.remove(at: idx)
                if head >= storage.count {
                    storage.removeAll(keepingCapacity: true)
                    head = 0
                }
                return removed
            }
            return nil
        }

        mutating func drainAll(keepingCapacity: Bool = true) -> [Element] {
            guard head < storage.count else {
                storage.removeAll(keepingCapacity: keepingCapacity)
                head = 0
                return []
            }
            let out: [Element]
            if head == 0 {
                out = storage
            } else {
                out = Array(storage[head...])
            }
            storage.removeAll(keepingCapacity: keepingCapacity)
            head = 0
            return out
        }

        func forEach(_ body: (Element) -> Void) {
            guard head < storage.count else { return }
            for idx in head ..< storage.count {
                body(storage[idx])
            }
        }
    }

    // MARK: - Embedded-Continuation Pending State

    /// Per-command tracking entry with embedded completion continuation and
    /// inline deadline timestamp (zero `Awaitable` / watchdog allocations).
    /// All mutable fields are protected by `NVMeQueue.coreLock`.
    private final class PendingCommand: @unchecked Sendable {
        let opcode: UInt8
        /// Write data, kept so R2Ts can be answered from it.
        let writeData: Data
        /// Expected read payload length in bytes.
        let expectedRead: Int
        /// Bytes every R2T so far has asked for; the next one must start
        /// exactly here (NVMe/TCP 1.1 §3.3.2.2).
        var solicitedBytes = 0
        /// Lazily populated: single-PDU C2HData takes `data` zero-copy without
        /// zero-filling a pre-allocated buffer; multi-PDU C2HData reserves
        /// `expectedRead` capacity and appends contiguous chunks.
        var readBuffer: Data?
        /// C2HData bytes accepted so far; a successful completion must
        /// account for every byte or the read has silent zero-filled holes.
        var receivedBytes = 0
        /// LAST_PDU seen: any further C2HData for this command is a
        /// sequence error.
        var dataComplete = false
        /// A C2HData PDU failed its data digest. The transfer continues and
        /// the command fails at completion (NVMe/TCP 1.1 §3.5).
        var dataDigestFailed = false
        /// Cancelled locally; the entry stays so the controller's completion
        /// for this CID is absorbed rather than mistaken for a stray.
        var terminated = false
        /// Monotonic uptime deadline in nanoseconds (0 = no deadline).
        let deadlineNanos: UInt64
        var buffered: Result<NVMeCompletion, any Error>?
        var continuation: UnsafeContinuation<NVMeCompletion, any Error>?

        init(opcode: UInt8, writeData: Data, expectedRead: Int, deadlineNanos: UInt64) {
            self.opcode = opcode
            self.writeData = writeData
            self.expectedRead = expectedRead
            self.deadlineNanos = deadlineNanos
        }

        @inline(__always)
        func takeCompletion(_ result: Result<NVMeCompletion, any Error>) -> UnsafeContinuation<NVMeCompletion, any Error>? {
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

    private final class SlotWaiter: @unchecked Sendable {
        let deadlineNanos: UInt64
        var grantedPermit: Bool = false
        var buffered: Result<Void, any Error>?
        var continuation: UnsafeContinuation<Void, any Error>?

        init(deadlineNanos: UInt64) {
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

    // MARK: - OutboundSendPipeline (DirectAsyncSendTransport + BatchSendTransport)

    /// Single persistent outbound wire sender per `NVMeQueue`:
    /// - On `DirectAsyncSendTransport` (`NetworkTransport`): submits directly to
    ///   `NWConnection` with up to `maxPipelinedSends` (4) concurrent in-flight
    ///   sends, coalescing queued frames into `enqueueDirectSendBatch` with zero
    ///   per-PDU `Task` / `SendSlot` / `CheckedContinuation` allocations.
    /// - On `BatchSendTransport` / plain `ConnectionTransport`: runs a persistent
    ///   FIFO worker task with zero per-PDU `SendSlot` allocations.
    private final class OutboundSendPipeline: @unchecked Sendable {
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

        private static let maxBatchFrames = 32
        private static let maxBatchBytes = 256 << 10
        private static let maxQueuedBytes = 4 << 20
        private static let maxQueuedFrames = 256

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

        func configureCallbacks(onError: @escaping @Sendable (any Error) -> Void) {
            state.withLock { $0.onError = onError }
        }

        var isBackpressured: Bool {
            state.withLock { $0.isBackpressured }
        }

        func isFrameSent(_ id: UInt64) -> Bool {
            state.withLock { $0.completedFrameID >= id }
        }

        /// Synchronously appends `bytes` to the FIFO wire queue and either
        /// submits directly to `DirectAsyncSendTransport` or wakes the worker.
        func enqueue(_ bytes: Data) throws -> UInt64 {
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
                    if ok.shouldDrain {
                        drainDirectSubmissions(directTransport)
                    }
                    return ok.id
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
                ok.wake?.resume(returning: true)
                return ok.id
            case .failure(let err):
                throw err
            }
        }

        /// Enqueues `bytes` and suspends until the transport accepts it (cold path: ICReq).
        func sendAndAwait(_ bytes: Data) async throws {
            if let directTransport {
                try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                    let outcome: Result<Bool, any Error> = state.withLock { s in
                        if let err = s.closedError {
                            return .failure(err)
                        }
                        let id = s.nextFrameID
                        s.nextFrameID &+= 1
                        s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: cont))
                        s.queuedBytes += bytes.count
                        s.inFlightFrames += 1
                        if !s.drainingDirect && s.directInFlight.count < maxPipelinedSends {
                            s.drainingDirect = true
                            return .success(true)
                        }
                        return .success(false)
                    }
                    switch outcome {
                    case .success(let shouldDrain):
                        if shouldDrain {
                            drainDirectSubmissions(directTransport)
                        }
                    case .failure(let err):
                        cont.resume(throwing: err)
                    }
                }
                return
            }

            try await withUnsafeThrowingContinuation { (cont: UnsafeContinuation<Void, any Error>) in
                let outcome: Result<UnsafeContinuation<Bool, Never>?, any Error> = state.withLock { s in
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
                    s.queue.append(QueuedFrame(id: id, bytes: bytes, continuation: cont))
                    s.queuedBytes += bytes.count
                    s.inFlightFrames += 1
                    let wake = s.wakeup
                    s.wakeup = nil
                    return .success(wake)
                }
                switch outcome {
                case .success(let wake):
                    wake?.resume(returning: true)
                case .failure(let err):
                    cont.resume(throwing: err)
                }
            }
        }

        private func drainDirectSubmissions(_ directTransport: any DirectAsyncSendTransport) {
            while true {
                enum NextBatch {
                    case none
                    case single(token: UInt64, data: Data)
                    case batch(token: UInt64, frames: [Data], totalBytes: Int)
                }
                let next: NextBatch = state.withLock { s in
                    guard s.closedError == nil,
                          s.directInFlight.count < maxPipelinedSends,
                          let first = s.queue.popFirst()
                    else {
                        s.drainingDirect = false
                        return .none
                    }
                    let token = s.nextBatchToken
                    s.nextBatchToken &+= 1
                    var lastID = first.id
                    var totalBytes = first.bytes.count
                    var conts: [UnsafeContinuation<Void, any Error>] = []
                    if let c = first.continuation { conts.append(c) }

                    if s.queue.isEmpty {
                        s.directInFlight.append(DirectInFlightBatch(
                            token: token,
                            lastID: lastID,
                            frameCount: 1,
                            byteCount: totalBytes,
                            continuations: conts
                        ))
                        return .single(token: token, data: first.bytes)
                    }

                    var frames: [Data] = [first.bytes]
                    while frames.count < Self.maxBatchFrames,
                          let peek = s.queue.peekFirst(),
                          totalBytes + peek.bytes.count <= Self.maxBatchBytes
                    {
                        guard let item = s.queue.popFirst() else { break }
                        frames.append(item.bytes)
                        lastID = item.id
                        totalBytes += item.bytes.count
                        if let c = item.continuation { conts.append(c) }
                    }
                    s.directInFlight.append(DirectInFlightBatch(
                        token: token,
                        lastID: lastID,
                        frameCount: frames.count,
                        byteCount: totalBytes,
                        continuations: conts
                    ))
                    if frames.count == 1 {
                        return .single(token: token, data: frames[0])
                    }
                    return .batch(token: token, frames: frames, totalBytes: totalBytes)
                }

                switch next {
                case .none:
                    return
                case .single(let token, let data):
                    directTransport.enqueueDirectSend(data) { [weak self] error in
                        self?.handleDirectCompletion(token: token, error: error, directTransport: directTransport)
                    }
                case .batch(let token, let frames, let totalBytes):
                    directTransport.enqueueDirectSendBatch(frames, totalBytes: totalBytes) { [weak self] error in
                        self?.handleDirectCompletion(token: token, error: error, directTransport: directTransport)
                    }
                }
            }
        }

        private func handleDirectCompletion(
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
                    if !already {
                        s.closedError = error
                    }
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
                    return (active, queued, sentWaiters, spaceWaiters, already, s.onError)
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

            let (conts, readySent, readySpace, shouldDrain): (
                [UnsafeContinuation<Void, any Error>],
                [FrameSentWaiter],
                [SpaceWaiter],
                Bool
            ) = state.withLock { s in
                var resolvedConts: [UnsafeContinuation<Void, any Error>] = []
                if let idx = s.directInFlight.firstIndex(where: { $0.token == token }) {
                    let batch = s.directInFlight[idx]
                    s.queuedBytes = max(0, s.queuedBytes - batch.byteCount)
                    s.inFlightFrames = max(0, s.inFlightFrames - batch.frameCount)
                    resolvedConts = batch.continuations
                    s.directInFlight[idx].continuations.removeAll(keepingCapacity: false)
                    s.directInFlight[idx].completed = true
                    while let first = s.directInFlight.first, first.completed {
                        if first.lastID > s.completedFrameID {
                            s.completedFrameID = first.lastID
                        }
                        s.directInFlight.removeFirst()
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
                if !s.isBackpressured && !s.spaceWaiters.isEmpty {
                    readySpace = s.spaceWaiters
                    s.spaceWaiters.removeAll(keepingCapacity: true)
                }

                var drain = false
                if s.closedError == nil && !s.drainingDirect && !s.queue.isEmpty && s.directInFlight.count < maxPipelinedSends {
                    s.drainingDirect = true
                    drain = true
                }
                return (resolvedConts, readySent, readySpace, drain)
            }

            if shouldDrain {
                drainDirectSubmissions(directTransport)
            }
            for c in conts { c.resume() }
            for w in readySent { w.continuation.resume(returning: true) }
            for w in readySpace { w.continuation.resume() }
        }

        private static let deadlineTimerQueue = DispatchQueue(
            label: "xvolume.nvme.send.deadline",
            qos: .userInitiated
        )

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

                let (active, readySentWaiters, readySpaceWaiters): (
                    [UnsafeContinuation<Void, any Error>],
                    [FrameSentWaiter],
                    [SpaceWaiter]
                ) = state.withLock { s in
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
                    if !s.isBackpressured && !s.spaceWaiters.isEmpty {
                        readySpace = s.spaceWaiters
                        s.spaceWaiters.removeAll(keepingCapacity: true)
                    }
                    return (active, readySent, readySpace)
                }
                for c in active { c.resume() }
                for w in readySentWaiters { w.continuation.resume(returning: true) }
                for w in readySpaceWaiters { w.continuation.resume() }
            }
        }
    }

    // MARK: - Fatal Transport Error & Constants

    /// A fatal transport error detected here (NVMe/TCP 1.1 §3.5): what the
    /// H2CTermReq says, and what the connection then closes with.
    private struct FatalTransportError: Error {
        let fes: NVMeTCPFatalErrorStatus
        /// Byte offset of the offending field, for the FES values that
        /// carry one; 0 otherwise.
        let fei: UInt32
        let reason: String
    }

    private static func fatal(_ fes: NVMeTCPFatalErrorStatus, fei: UInt32 = 0, _ reason: String) -> FatalTransportError {
        FatalTransportError(fes: fes, fei: fei, reason: reason)
    }

    /// Offsets, from the start of a PDU, of the fields a FEI can name.
    private enum FieldOffset {
        static let type: UInt32 = 0
        static let flags: UInt32 = 1
        static let cccid: UInt32 = 8
        static let cqeCID: UInt32 = 8 + 12
    }

    private struct OutboundR2T: Sendable {
        let cccid: UInt16
        let ttag: UInt16
        let start: Int
        let length: Int
        let writeData: Data
    }

    private struct CoreState: @unchecked Sendable {
        var state: State = .idle
        var closeReason: NVMeConnectionError? = nil
        var serializer = NVMeTCPSerializer()
        var digests = NVMeTCPDigests()
        var maxH2CData: UInt32 = 0
        var inCapsuleLimit: Int
        var pending: FastCIDMap<PendingCommand>
        var nextCID: UInt16 = 1
        var slotWaiters = FIFOQueue<SlotWaiter>()
        var slotWakeupsPending: Int = 0
        var closeWaiters: [CheckedContinuation<NVMeConnectionError, Never>] = []
        var readLoop: Task<Void, Never>? = nil
        var readLoopOutboundQueue = FIFOQueue<OutboundR2T>()
        var readLoopOutboundTask: Task<Void, Never>? = nil
        var deadlineTimer: DispatchSourceTimer? = nil
        var deadlineTimerTargetNanos: UInt64 = .max

        init(inCapsuleLimit: Int, entries: UInt16) {
            self.inCapsuleLimit = inCapsuleLimit
            self.pending = FastCIDMap<PendingCommand>(minimumCapacity: max(64, Int(entries)))
        }
    }

    private static let maxReadLoopOutboundQueue = 1024
    /// Maximum payload bytes serialized into one coalesced H2CData wire buffer.
    private static let r2tWireBatchBytes = 256 << 10
    private static let deadlineTimerQueue = DispatchQueue(
        label: "xvolume.nvme.queue.deadline",
        qos: .userInitiated
    )

    private let transport: any ConnectionTransport
    public let queueID: UInt16
    /// SQ entries as sent in Connect. The controller is told SQSIZE−1 and
    /// may have at most that many commands outstanding, so that is the
    /// in-flight bound here too.
    public let entries: UInt16
    private let maxOutstanding: Int
    private let requestDigests: Bool
    private let maxPDUBytes: Int
    private let sendPipeline: OutboundSendPipeline
    private let cancelledSendDrainGrace: Duration
    private let coreLock: OSAllocatedUnfairLock<CoreState>

    /// Negotiated digests after ICReq/ICResp.
    public var digests: NVMeTCPDigests {
        coreLock.withLock { $0.digests }
    }
    /// From ICResp: the largest H2CData PDU the controller accepts.
    public var maxH2CData: UInt32 {
        coreLock.withLock { $0.maxH2CData }
    }
    /// Bytes of write data allowed in a command capsule. 8 KiB on the admin
    /// queue (the Linux host's `NVME_TCP_ADMIN_CCSZ`); the controller sets
    /// it from IOCCSZ on the I/O queue once Identify Controller is in.
    public var inCapsuleLimit: Int {
        coreLock.withLock { $0.inCapsuleLimit }
    }

    public init(transport: any ConnectionTransport, queueID: UInt16, entries: UInt16,
                requestDigests: Bool, maxPDUBytes: Int, inCapsuleLimit: Int = 8192,
                cancelledSendDrainGrace: Duration = .seconds(2)) {
        precondition(entries >= 2, "a queue needs room for at least one command")
        self.transport = transport
        self.sendPipeline = OutboundSendPipeline(transport: transport)
        self.queueID = queueID
        self.entries = entries
        self.maxOutstanding = Int(entries) - 1
        self.requestDigests = requestDigests
        self.maxPDUBytes = maxPDUBytes
        self.cancelledSendDrainGrace = cancelledSendDrainGrace
        self.coreLock = OSAllocatedUnfairLock(
            initialState: CoreState(inCapsuleLimit: inCapsuleLimit, entries: entries)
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

    public func setInCapsuleLimit(_ bytes: Int) {
        coreLock.withLock { $0.inCapsuleLimit = max(0, bytes) }
    }

    // MARK: - Connection initialization

    /// ICReq/ICResp, then the Fabrics Connect for this queue. Returns the
    /// controller ID the Connect answered with and whether the controller
    /// demands in-band authentication (AUTHREQ), which this initiator does
    /// not implement.
    public func connect(host: NVMeHostIdentity, subsystemNQN: String, controllerID: UInt16,
                        keepAliveMS: UInt32) async throws -> (controllerID: UInt16, authRequired: Bool) {
        let initialState = coreLock.withLock { $0.state }
        guard initialState == .idle else {
            throw NVMeConnectionError.protocolError("connect on a used queue")
        }
        sendPipeline.configureCallbacks { [weak self] error in
            guard let self else { return }
            Task { await self.close(reason: .connectionLost("send failed: \(error)")) }
        }

        var icreq = ICReqPDU()
        icreq.digests = requestDigests ? NVMeTCPDigests(header: true, data: true) : NVMeTCPDigests()
        icreq.maxR2T = 0
        let encodedICReq = icreq.encode()
        let icreqBytes = coreLock.withLock { $0.serializer.serialize(encodedICReq) }
        try await sendAndAwaitRaw(icreqBytes)

        var handshakeDeframer = NVMeTCPDeframer(maxPDUBytes: maxPDUBytes)
        let icresp = try await receiveICResp(&handshakeDeframer)
        guard icresp.pfv == 0 else {
            throw await fail(.protocolError("controller wants PDU format version \(icresp.pfv), only 0 is supported"))
        }
        // We asked for HPDA 0 (dword alignment, which every fixed header
        // length already satisfies, so the controller never pads). A CPDA
        // above 0 would have us pad our own data PDUs; that is conformant
        // but unsupported here, and the Linux host refuses it too.
        guard icresp.cpda == 0 else {
            throw await fail(.protocolError("controller requires CPDA \(icresp.cpda); only unaligned data is supported"))
        }
        if !requestDigests, icresp.digests != NVMeTCPDigests() {
            throw await fail(.protocolError("controller enabled digests that were not offered"))
        }
        // The NVMe/TCP spec makes MAXH2CDATA a multiple of four bytes; the
        // Linux host rejects it otherwise, so we do too.
        guard icresp.maxH2CData >= 4096, icresp.maxH2CData % 4 == 0 else {
            throw await fail(.protocolError("MAXH2CDATA \(icresp.maxH2CData) is below the 4096-byte minimum or not a multiple of four"))
        }

        let negotiatedDigests = icresp.digests
        let negotiatedMaxH2CData = icresp.maxH2CData
        let loopDeframer = NVMeTCPDeframer(digests: negotiatedDigests, maxPDUBytes: maxPDUBytes)

        let started: Bool = coreLock.withLock { s in
            guard s.state == .idle else { return false }
            s.digests = negotiatedDigests
            s.maxH2CData = negotiatedMaxH2CData
            s.serializer = NVMeTCPSerializer(digests: negotiatedDigests)
            s.state = .connected
            s.readLoop = Task { [weak self] in
                await self?.runReadLoop(initialDeframer: loopDeframer)
            }
            return true
        }
        guard started else {
            throw coreLock.withLock { $0.closeReason ?? NVMeConnectionError.closed }
        }

        let (sqe, data) = NVMeCommands.connect(
            commandID: 0, queueID: queueID, queueEntries: entries, keepAliveMS: keepAliveMS,
            hostID: host.hostID, controllerID: controllerID,
            subsystemNQN: subsystemNQN, hostNQN: host.nqn)
        let completion = try await submitInternal(sqe, data: data, expectedRead: 0, forceInCapsule: true, timeout: nil)
        let status = completion.cqe.status
        guard status.isSuccess else {
            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: NVMeOpcode.Admin.fabrics)
        }
        return (UInt16(completion.cqe.dw0 & 0xFFFF), completion.cqe.dw0 >> 16 != 0)
    }

    /// Synchronous-style PDU pull used only before the read loop starts.
    private func receiveICResp(_ deframer: inout NVMeTCPDeframer) async throws -> ICRespPDU {
        while true {
            do {
                if let raw = try deframer.next() {
                    guard case .icResp(let resp) = try AnyNVMeTCPPDU.decode(raw) else {
                        throw NVMeConnectionError.protocolError("expected ICResp, got PDU type \(raw.type)")
                    }
                    return resp
                }
            } catch let error as NVMeTCPError {
                throw await fail(.protocolError("\(error)"))
            }
            guard let chunk = try await transport.receive() else {
                throw await fail(.connectionLost("EOF before ICResp"))
            }
            deframer.append(chunk)
        }
    }

    // MARK: - Commands (nonisolated hot path)

    /// Submit a command capsule and await its completion. `data` is write
    /// data — in the capsule when it fits `inCapsuleLimit`, otherwise sent
    /// as H2CData when the controller's R2T asks; `expectedRead` bytes are
    /// collected from C2HData PDUs. The queue assigns the CID and the SGL.
    public nonisolated func submit(_ sqe: SQE, data: Data = Data(), expectedRead: Int = 0) async throws -> NVMeCompletion {
        try await submitInternal(sqe, data: data, expectedRead: expectedRead, forceInCapsule: false, timeout: nil)
    }

    /// Package overload with inline per-queue deadline enforcement (zero
    /// per-command `SharedDeadlineWatchdog` / `OSAllocatedUnfairLock` / closure allocs).
    package nonisolated func submit(
        _ sqe: SQE,
        data: Data = Data(),
        expectedRead: Int = 0,
        timeout: Duration?
    ) async throws -> NVMeCompletion {
        try await submitInternal(sqe, data: data, expectedRead: expectedRead, forceInCapsule: false, timeout: timeout)
    }

    /// `submit`, requiring a successful status.
    public nonisolated func submitChecked(_ sqe: SQE, data: Data = Data(), expectedRead: Int = 0) async throws -> NVMeCompletion {
        let completion = try await submit(sqe, data: data, expectedRead: expectedRead)
        let status = completion.cqe.status
        guard status.isSuccess else {
            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: sqe.opcode)
        }
        return completion
    }

    /// Zero-SQE-allocation block I/O hot path for NVM Read, Write, and Flush.
    /// Builds the wire `CapsuleCmd` directly from scalar parameters without
    /// heap-allocating an intermediate 64-byte `SQE` `Data` buffer.
    package nonisolated func submitBlockIO(
        opcode: UInt8,
        nsid: UInt32,
        slba: UInt64,
        blocks: UInt32,
        fua: Bool,
        data: Data = Data(),
        expectedRead: Int = 0,
        timeout: Duration? = nil
    ) async throws -> NVMeCompletion {
        try Task.checkCancellation()
        let deadlineNanos = Self.deadlineNanos(for: timeout)

        var holdsPermit = false

        let registration: (cid: UInt16, command: PendingCommand, serializer: NVMeTCPSerializer, inCapsuleLimit: Int)
        do {
            while true {
                enum ClaimStep {
                    case ready(cid: UInt16, command: PendingCommand, serializer: NVMeTCPSerializer, inCapsuleLimit: Int)
                    case waitSpace
                    case waitSlot(SlotWaiter)
                }
                let curPermit = holdsPermit
                let (step, nextPermit, wakeOthers): (ClaimStep, Bool, [UnsafeContinuation<Void, any Error>]) = try coreLock.withLock { s in
                    guard s.state == .connected else {
                        throw s.closeReason ?? NVMeConnectionError.closed
                    }
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                        throw DeadlineError.timedOut
                    }
                    if sendPipeline.isBackpressured {
                        return (.waitSpace, curPermit, [])
                    }
                    let effectiveInFlight = s.pending.count + (curPermit ? max(0, s.slotWakeupsPending - 1) : s.slotWakeupsPending)
                    if effectiveInFlight >= maxOutstanding {
                        var w: [UnsafeContinuation<Void, any Error>] = []
                        if curPermit {
                            if s.slotWakeupsPending > 0 { s.slotWakeupsPending -= 1 }
                            w = collectSlotWakeupsLocked(&s)
                        }
                        let waiter = SlotWaiter(deadlineNanos: deadlineNanos)
                        s.slotWaiters.append(waiter)
                        if deadlineNanos != 0 {
                            armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                        }
                        return (.waitSlot(waiter), false, w)
                    }
                    let cid = Self.allocateCIDLocked(&s)
                    if curPermit && s.slotWakeupsPending > 0 {
                        s.slotWakeupsPending -= 1
                    }
                    let cmd = PendingCommand(
                        opcode: opcode,
                        writeData: data,
                        expectedRead: expectedRead,
                        deadlineNanos: deadlineNanos
                    )
                    s.pending[cid] = cmd
                    if deadlineNanos != 0 {
                        armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                    }
                    return (.ready(cid: cid, command: cmd, serializer: s.serializer, inCapsuleLimit: s.inCapsuleLimit), false, [])
                }
                holdsPermit = nextPermit
                for c in wakeOthers { c.resume() }

                switch step {
                case .ready(let cid, let cmd, let serializer, let inCapsuleLimit):
                    registration = (cid, cmd, serializer, inCapsuleLimit)
                    break
                case .waitSpace:
                    try await sendPipeline.waitForSpace(deadlineNanos: deadlineNanos)
                    continue
                case .waitSlot(let waiter):
                    try await awaitSlotWaiter(waiter)
                    holdsPermit = waiter.grantedPermit
                    continue
                }
                break
            }
        } catch {
            if holdsPermit {
                releaseSlotPermitAndWake()
            }
            if error is DeadlineError {
                await close(reason: .closed)
            }
            throw error
        }

        let inCapsule = !data.isEmpty && data.count <= registration.inCapsuleLimit
        let transferLength: UInt32
        if !data.isEmpty {
            transferLength = UInt32(data.count)
        } else if expectedRead > 0 {
            transferLength = UInt32(expectedRead)
        } else {
            transferLength = 0
        }

        // Serialize and enqueue completely outside `coreLock` (NVMe/TCP has no
        // CmdSN wire ordering requirement; CIDs are independent).
        let wireBytes = registration.serializer.serializeBlockIOCapsule(
            opcode: opcode,
            commandID: registration.cid,
            nsid: nsid,
            slba: slba,
            blocks: blocks,
            fua: fua,
            transferLength: transferLength,
            inCapsuleData: inCapsule ? data : nil
        )

        return try await enqueueAndAwaitCommand(
            cid: registration.cid,
            command: registration.command,
            wireBytes: wireBytes
        )
    }

    private nonisolated func submitInternal(
        _ sqe: SQE,
        data: Data,
        expectedRead: Int,
        forceInCapsule: Bool,
        timeout: Duration?
    ) async throws -> NVMeCompletion {
        try Task.checkCancellation()
        let deadlineNanos = Self.deadlineNanos(for: timeout)

        var holdsPermit = false

        let registration: (cid: UInt16, command: PendingCommand, serializer: NVMeTCPSerializer, inCapsuleLimit: Int)
        do {
            while true {
                enum ClaimStep {
                    case ready(cid: UInt16, command: PendingCommand, serializer: NVMeTCPSerializer, inCapsuleLimit: Int)
                    case waitSpace
                    case waitSlot(SlotWaiter)
                }
                let curPermit = holdsPermit
                let (step, nextPermit, wakeOthers): (ClaimStep, Bool, [UnsafeContinuation<Void, any Error>]) = try coreLock.withLock { s in
                    guard s.state == .connected else {
                        throw s.closeReason ?? NVMeConnectionError.closed
                    }
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    if deadlineNanos != 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                        throw DeadlineError.timedOut
                    }
                    if sendPipeline.isBackpressured {
                        return (.waitSpace, curPermit, [])
                    }
                    let effectiveInFlight = s.pending.count + (curPermit ? max(0, s.slotWakeupsPending - 1) : s.slotWakeupsPending)
                    if effectiveInFlight >= maxOutstanding {
                        var w: [UnsafeContinuation<Void, any Error>] = []
                        if curPermit {
                            if s.slotWakeupsPending > 0 { s.slotWakeupsPending -= 1 }
                            w = collectSlotWakeupsLocked(&s)
                        }
                        let waiter = SlotWaiter(deadlineNanos: deadlineNanos)
                        s.slotWaiters.append(waiter)
                        if deadlineNanos != 0 {
                            armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                        }
                        return (.waitSlot(waiter), false, w)
                    }
                    let cid = Self.allocateCIDLocked(&s)
                    if curPermit && s.slotWakeupsPending > 0 {
                        s.slotWakeupsPending -= 1
                    }
                    let cmd = PendingCommand(
                        opcode: sqe.opcode,
                        writeData: data,
                        expectedRead: expectedRead,
                        deadlineNanos: deadlineNanos
                    )
                    s.pending[cid] = cmd
                    if deadlineNanos != 0 {
                        armDeadlineTimerLocked(&s, targetNanos: deadlineNanos)
                    }
                    return (.ready(cid: cid, command: cmd, serializer: s.serializer, inCapsuleLimit: s.inCapsuleLimit), false, [])
                }
                holdsPermit = nextPermit
                for c in wakeOthers { c.resume() }

                switch step {
                case .ready(let cid, let cmd, let serializer, let inCapsuleLimit):
                    registration = (cid, cmd, serializer, inCapsuleLimit)
                    break
                case .waitSpace:
                    try await sendPipeline.waitForSpace(deadlineNanos: deadlineNanos)
                    continue
                case .waitSlot(let waiter):
                    try await awaitSlotWaiter(waiter)
                    holdsPermit = waiter.grantedPermit
                    continue
                }
                break
            }
        } catch {
            if holdsPermit {
                releaseSlotPermitAndWake()
            }
            if error is DeadlineError {
                await close(reason: .closed)
            }
            throw error
        }

        let inCapsule = !data.isEmpty && (forceInCapsule || data.count <= registration.inCapsuleLimit)
        let sglOverride: SGLDescriptor?
        if !data.isEmpty {
            sglOverride = inCapsule ? .inCapsule(length: UInt32(data.count)) : .transport(length: UInt32(data.count))
        } else if expectedRead > 0 {
            sglOverride = .transport(length: UInt32(expectedRead))
        } else {
            sglOverride = nil
        }

        // Zero-CoW wire serialization + lock-free enqueue.
        let wireBytes = registration.serializer.serializeCapsuleCmd(
            sqe: sqe.bytes,
            commandIDOverride: registration.cid,
            sglOverride: sglOverride,
            inCapsuleData: inCapsule ? data : nil
        )

        return try await enqueueAndAwaitCommand(
            cid: registration.cid,
            command: registration.command,
            wireBytes: wireBytes
        )
    }

    private nonisolated func enqueueAndAwaitCommand(
        cid: UInt16,
        command: PendingCommand,
        wireBytes: Data
    ) async throws -> NVMeCompletion {
        let frameID: UInt64
        do {
            frameID = try sendPipeline.enqueue(wireBytes)
        } catch {
            // Preserve DeadlineError if our own inline timer already tripped
            // while serializing `wireBytes`.
            let preExisting: Result<NVMeCompletion, any Error>? = coreLock.withLock { _ in
                let b = command.buffered
                command.buffered = nil
                return b
            }
            if let preExisting {
                return try preExisting.get()
            }
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? NVMeConnectionError.closed }
        }

        if Task.isCancelled {
            let alreadyCompleted: Result<NVMeCompletion, any Error>? = coreLock.withLock { _ in
                guard let b = command.buffered else { return nil }
                command.buffered = nil
                return b
            }
            if let alreadyCompleted {
                return try alreadyCompleted.get()
            }
            await handleCommandCancelled(cid: cid, frameID: frameID)
            throw CancellationError()
        }

        return try await withTaskCancellationHandler {
            try await suspendCommand(command)
        } onCancel: {
            Task { await self.handleCommandCancelled(cid: cid, frameID: frameID) }
        }
    }

    /// Await connection teardown (the controller's recovery trigger).
    public nonisolated func waitClosed() async -> NVMeConnectionError {
        await withCheckedContinuation { c in
            let immediate: NVMeConnectionError? = coreLock.withLock { s in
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

    private nonisolated func suspendCommand(_ command: PendingCommand) async throws -> NVMeCompletion {
        try await withUnsafeThrowingContinuation { cont in
            let immediate: Result<NVMeCompletion, any Error>? = coreLock.withLock { _ in
                if let buffered = command.buffered {
                    command.buffered = nil
                    return buffered
                }
                command.continuation = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    private nonisolated func awaitSlotWaiter(_ waiter: SlotWaiter) async throws {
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
                self.cancelSlotWaiter(waiter)
            }
        } catch {
            if waiter.grantedPermit {
                releaseSlotPermitAndWake()
            }
            throw error
        }
    }

    /// Close with `reason` and hand it back, so a failed step can `throw`
    /// the very error the connection now carries.
    private nonisolated func fail(_ reason: NVMeConnectionError) async -> NVMeConnectionError {
        await close(reason: reason)
        return reason
    }

    @inline(__always)
    private static func allocateCIDLocked(_ s: inout CoreState) -> UInt16 {
        var cid = s.nextCID
        while cid == 0xFFFF || s.pending[cid] != nil {
            cid &+= 1
            if cid == 0 { cid = 1 }
        }
        s.nextCID = cid &+ 1
        if s.nextCID == 0 { s.nextCID = 1 }
        return cid
    }

    @inline(__always)
    private nonisolated func collectSlotWakeupsLocked(_ s: inout CoreState) -> [UnsafeContinuation<Void, any Error>] {
        guard s.state == .connected, !s.slotWaiters.isEmpty else { return [] }
        var wake: [UnsafeContinuation<Void, any Error>] = []
        while s.pending.count + s.slotWakeupsPending < maxOutstanding,
              let waiter = s.slotWaiters.popFirst()
        {
            waiter.grantedPermit = true
            s.slotWakeupsPending += 1
            if let c = waiter.takeCompletion(.success(())) {
                wake.append(c)
            }
        }
        return wake
    }

    private nonisolated func releaseSlotPermitAndWake() {
        let wake: [UnsafeContinuation<Void, any Error>] = coreLock.withLock { s in
            if s.slotWakeupsPending > 0 { s.slotWakeupsPending -= 1 }
            return collectSlotWakeupsLocked(&s)
        }
        for c in wake { c.resume() }
    }

    private nonisolated func cancelSlotWaiter(_ waiter: SlotWaiter) {
        let cont: UnsafeContinuation<Void, any Error>? = coreLock.withLock { s in
            guard let removed = s.slotWaiters.removeFirst(where: { $0 === waiter }) else {
                return nil
            }
            return removed.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    private nonisolated func handleCommandCancelled(cid: UInt16, frameID: UInt64) async {
        let stillOpen = coreLock.withLock { $0.state == .connected }
        guard stillOpen else { return }
        if frameID != 0 && !sendPipeline.isFrameSent(frameID) {
            let drained = await sendPipeline.waitForFrameSent(frameID, timeout: cancelledSendDrainGrace)
            if !drained {
                let openNow = coreLock.withLock { $0.state == .connected }
                if openNow && !sendPipeline.isFrameSent(frameID) {
                    await close(reason: .connectionLost("send stalled after caller cancellation"))
                }
                return
            }
        }
        let cont: UnsafeContinuation<NVMeCompletion, any Error>? = coreLock.withLock { s in
            guard s.state == .connected, let command = s.pending[cid], !command.terminated else {
                return nil
            }
            // Unblock the caller now; there is no cheap Abort on NVMe-oF, and the
            // entry stays so the eventual completion is absorbed, not mistaken.
            command.terminated = true
            command.readBuffer = nil
            return command.takeCompletion(.failure(CancellationError()))
        }
        cont?.resume(throwing: CancellationError())
    }

    // MARK: - Inline Deadline Watchdog

    @inline(__always)
    private static func deadlineNanos(for timeout: Duration?) -> UInt64 {
        guard let timeout else { return 0 }
        let parts = timeout.components
        if parts.seconds < 0 || (parts.seconds == 0 && parts.attoseconds <= 0) {
            return 1
        }
        let secNanos = UInt64(clamping: parts.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        let subNanos = UInt64(max(0, parts.attoseconds / 1_000_000_000))
        let total = secNanos.overflow ? UInt64.max / 2 : secNanos.partialValue &+ subNanos
        let now = DispatchTime.now().uptimeNanoseconds
        let sum = now.addingReportingOverflow(total)
        let clamped = sum.overflow ? (UInt64.max - 1) : sum.partialValue
        return clamped == 0 ? 1 : clamped
    }

    private nonisolated func armDeadlineTimerLocked(_ s: inout CoreState, targetNanos: UInt64) {
        guard targetNanos != 0, targetNanos < s.deadlineTimerTargetNanos else { return }
        let timer: DispatchSourceTimer
        if let existing = s.deadlineTimer {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(queue: Self.deadlineTimerQueue)
            timer.setEventHandler { [weak self] in
                self?.onDeadlineTimerFired()
            }
            s.deadlineTimer = timer
            timer.resume()
        }
        s.deadlineTimerTargetNanos = targetNanos
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: targetNanos), leeway: .milliseconds(5))
    }

    private nonisolated func onDeadlineTimerFired() {
        let now = DispatchTime.now().uptimeNanoseconds
        let outcome: (
            timedOutCommands: [UnsafeContinuation<NVMeCompletion, any Error>],
            timedOutWaiters: [UnsafeContinuation<Void, any Error>],
            closePayload: CloseDrainPayload?
        ) = coreLock.withLock { s in
            guard s.state == .connected else { return ([], [], nil) }
            var expiredCommands: [PendingCommand] = []
            var expiredWaiters: [SlotWaiter] = []
            var earliestNext: UInt64 = .max

            s.pending.forEachValue { cmd in
                guard cmd.deadlineNanos != 0, !cmd.terminated else { return }
                if cmd.deadlineNanos <= now {
                    expiredCommands.append(cmd)
                } else if cmd.deadlineNanos < earliestNext {
                    earliestNext = cmd.deadlineNanos
                }
            }
            s.slotWaiters.forEach { w in
                guard w.deadlineNanos != 0 else { return }
                if w.deadlineNanos <= now {
                    expiredWaiters.append(w)
                } else if w.deadlineNanos < earliestNext {
                    earliestNext = w.deadlineNanos
                }
            }

            if expiredCommands.isEmpty && expiredWaiters.isEmpty {
                if earliestNext < .max {
                    s.deadlineTimerTargetNanos = earliestNext
                    s.deadlineTimer?.schedule(
                        deadline: DispatchTime(uptimeNanoseconds: earliestNext),
                        leeway: .milliseconds(5)
                    )
                } else {
                    s.deadlineTimer?.cancel()
                    s.deadlineTimer = nil
                    s.deadlineTimerTargetNanos = .max
                }
                return ([], [], nil)
            }

            // Deliver `DeadlineError.timedOut` to every expired entry BEFORE
            // draining the rest of the queue with `NVMeConnectionError.closed`,
            // matching NVMeController's timeout recovery contract.
            var cmdConts: [UnsafeContinuation<NVMeCompletion, any Error>] = []
            cmdConts.reserveCapacity(expiredCommands.count)
            for cmd in expiredCommands {
                if let c = cmd.takeCompletion(.failure(DeadlineError.timedOut)) {
                    cmdConts.append(c)
                }
            }
            var waiterConts: [UnsafeContinuation<Void, any Error>] = []
            waiterConts.reserveCapacity(expiredWaiters.count)
            for w in expiredWaiters {
                if let c = w.takeCompletion(.failure(DeadlineError.timedOut)) {
                    waiterConts.append(c)
                }
            }
            let payload = drainForCloseLocked(&s, reason: .closed)
            return (cmdConts, waiterConts, payload)
        }

        if let payload = outcome.closePayload {
            payload.cancelTasksAndTimer()
            let sendWorker = sendPipeline.close(error: NVMeConnectionError.closed)
            for c in outcome.timedOutCommands { c.resume(throwing: DeadlineError.timedOut) }
            for c in outcome.timedOutWaiters { c.resume(throwing: DeadlineError.timedOut) }
            payload.resumeAll(reason: .closed)
            Task {
                await self.transport.close()
                if let sendWorker {
                    _ = try? await withDeadline(.milliseconds(200)) {
                        await sendWorker.value
                    }
                }
            }
        }
    }

    private nonisolated func sendAndAwaitRaw(_ bytes: Data) async throws {
        if coreLock.withLock({ $0.state == .closed }) {
            throw coreLock.withLock { $0.closeReason ?? NVMeConnectionError.closed }
        }
        do {
            try await sendPipeline.sendAndAwait(bytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw coreLock.withLock { $0.closeReason ?? NVMeConnectionError.closed }
        }
    }

    private nonisolated func enqueueOutboundR2TLocked(_ s: inout CoreState, _ r2t: OutboundR2T) throws {
        guard s.readLoopOutboundQueue.count < Self.maxReadLoopOutboundQueue else {
            throw Self.fatal(.pduSequenceError, "outbound R2T queue overflow")
        }
        s.readLoopOutboundQueue.append(r2t)
        if s.readLoopOutboundTask == nil {
            s.readLoopOutboundTask = Task { [weak self] in
                await self?.drainReadLoopOutbound()
            }
        }
    }

    private nonisolated func drainReadLoopOutbound() async {
        while true {
            let next: (item: OutboundR2T, serializer: NVMeTCPSerializer, maxH2C: Int)? = coreLock.withLock { s in
                guard s.state == .connected, let item = s.readLoopOutboundQueue.popFirst() else {
                    s.readLoopOutboundTask = nil
                    return nil
                }
                return (item, s.serializer, max(1, Int(s.maxH2CData)))
            }
            guard let next else { return }

            let item = next.item
            let chunk = next.maxH2C
            let batchPayloadLimit = max(chunk, (Self.r2tWireBatchBytes / chunk) * chunk)
            var offset = 0
            let total = item.length
            do {
                while offset < total {
                    let end = min(offset + batchPayloadLimit, total)
                    let wireBytes = next.serializer.serializeH2CDataBatch(
                        cccid: item.cccid,
                        ttag: item.ttag,
                        dataOffsetBase: UInt32(item.start + offset),
                        data: item.writeData,
                        byteRange: (item.start + offset) ..< (item.start + end),
                        maxH2CData: chunk,
                        markLastPDU: end == total
                    )
                    if sendPipeline.isBackpressured {
                        try await sendPipeline.waitForSpace()
                    }
                    _ = try sendPipeline.enqueue(wireBytes)
                    offset = end
                }
            } catch let error as NVMeConnectionError {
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

    // MARK: - Read Loop (zero-copy BorrowedNVMePacket)

    private nonisolated func runReadLoop(initialDeframer: NVMeTCPDeframer) async {
        var deframer = initialDeframer
        do {
            while coreLock.withLock({ $0.state == .connected }) {
                guard let chunk = try await transport.receive() else {
                    await close(reason: .connectionLost("EOF"))
                    return
                }
                try deframer.drain(chunk) { packet in
                    try self.handleBorrowed(packet)
                }
            }
        } catch let error as FatalTransportError {
            await terminate(fes: error.fes, fei: error.fei, reason: error.reason, offendingHeader: deframer.lastHeader)
        } catch let error as NVMeTCPError {
            // The deframer or decoder refused the bytes: a header digest
            // error is its own FES; everything else is an invalid header.
            let fes: NVMeTCPFatalErrorStatus = error == .headerDigestMismatch ? .headerDigestError : .invalidPDUHeader
            await terminate(fes: fes, fei: 0, reason: "\(error)", offendingHeader: deframer.lastHeader)
        } catch let error as NVMeConnectionError {
            await close(reason: error)
        } catch {
            await close(reason: .connectionLost("\(error)"))
        }
    }

    /// §3.5: on a fatal transport error the host stops processing PDUs,
    /// sends an H2CTermReq carrying the offending header, and terminates.
    private nonisolated func terminate(
        fes: NVMeTCPFatalErrorStatus,
        fei: UInt32,
        reason: String,
        offendingHeader: Data
    ) async {
        let bytes: Data? = coreLock.withLock { s in
            guard s.state == .connected else { return nil }
            let pdu = H2CTermReqPDU(fes: fes, fei: fei, offendingHeader: offendingHeader)
            return s.serializer.serialize(pdu.encode())
        }
        guard let bytes else { return }
        _ = try? await withDeadline(.seconds(1)) { try await self.transport.send(bytes) }
        await close(reason: .protocolError(reason))
    }

    private nonisolated func handleBorrowed(_ packet: BorrowedNVMePacket) throws {
        switch packet {
        case .capsuleResp(let cqe):
            try completeBorrowed(cqe)
        case .c2hData(let cccid, let dataOffset, let borrowedData, let preCopied, let last, let success, let dataDigestFailed):
            try handleBorrowedC2HData(
                cccid: cccid,
                dataOffset: dataOffset,
                borrowedData: borrowedData,
                preCopied: preCopied,
                last: last,
                success: success,
                dataDigestFailed: dataDigestFailed
            )
        case .r2t(let r2t):
            try handleBorrowedR2T(r2t)
        case .raw(let raw):
            switch try AnyNVMeTCPPDU.decode(raw) {
            case .capsuleResp(let resp):
                try completeBorrowed(try CQE(bytes: resp.cqe))
            case .c2hData(let pdu):
                try pdu.data.withUnsafeBytes { rawBuf in
                    try handleBorrowedC2HData(
                        cccid: pdu.cccid,
                        dataOffset: pdu.dataOffset,
                        borrowedData: rawBuf,
                        preCopied: pdu.data,
                        last: pdu.last,
                        success: pdu.success,
                        dataDigestFailed: raw.dataDigestFailed
                    )
                }
            case .r2t(let r2t):
                try handleBorrowedR2T(r2t)
            case .c2hTermReq(let term):
                // The controller already declared the error; answer with the
                // termination it asked for, not a termination request of our own.
                throw NVMeConnectionError.protocolError(
                    "controller terminated the connection: FES 0x\(String(term.fes.rawValue, radix: 16)) FEI \(term.fei)")
            case .icResp:
                throw Self.fatal(.pduSequenceError, "ICResp after the connection was initialized")
            case .icReq, .h2cTermReq, .capsuleCmd, .h2cData:
                throw Self.fatal(.invalidPDUHeader, fei: FieldOffset.type,
                                 "host-to-controller PDU type \(raw.type) received from the controller")
            }
        }
    }

    /// Generic Command Status 22h: the status a command whose data failed
    /// its digest completes with (NVMe Base 2.0 Figure 94; NVMe/TCP 1.1
    /// §3.5 calls it a non-fatal transport error). Retryable by definition.
    public static let transientTransportError = NVMeStatus(sct: 0, sc: 0x22)

    private nonisolated func completeBorrowed(_ cqe: CQE) throws {
        let (cmdCont, cmdResult, slotConts, fatalErr): (
            UnsafeContinuation<NVMeCompletion, any Error>?,
            Result<NVMeCompletion, any Error>?,
            [UnsafeContinuation<Void, any Error>],
            FatalTransportError?
        ) = try coreLock.withLock { s in
            guard let command = s.pending.removeValue(forKey: cqe.commandID) else {
                throw Self.fatal(.invalidPDUHeader, fei: FieldOffset.cqeCID, "completion for unknown CID \(cqe.commandID)")
            }
            let wakeSlots = collectSlotWakeupsLocked(&s)
            if command.terminated {
                return (nil, nil, wakeSlots, nil)
            }
            var finalCQE = cqe
            if finalCQE.status.isSuccess, command.dataDigestFailed {
                // The controller's success is overruled: what arrived is not
                // what it sent. The command fails; the connection is fine.
                finalCQE.statusField = Self.transientTransportError.field
            }
            // Success promises the data phase delivered everything; anything
            // less is a hole we must never silently paper over.
            if finalCQE.status.isSuccess, command.receivedBytes != command.expectedRead {
                let error = Self.fatal(
                    .pduSequenceError,
                    "read completed successfully with \(command.receivedBytes) of \(command.expectedRead) bytes delivered"
                )
                let res: Result<NVMeCompletion, any Error> = .failure(error)
                return (command.takeCompletion(res), res, wakeSlots, error)
            }
            let payload = command.readBuffer ?? Data()
            command.readBuffer = nil
            let ok: Result<NVMeCompletion, any Error> = .success(NVMeCompletion(cqe: finalCQE, data: payload))
            return (command.takeCompletion(ok), ok, wakeSlots, nil)
        }

        for w in slotConts { w.resume() }
        if let cmdCont, let cmdResult {
            cmdCont.resume(with: cmdResult)
        }
        if let fatalErr {
            throw fatalErr
        }
    }

    private nonisolated func handleBorrowedC2HData(
        cccid: UInt16,
        dataOffset: UInt32,
        borrowedData: UnsafeRawBufferPointer,
        preCopied: Data?,
        last: Bool,
        success: Bool,
        dataDigestFailed: Bool
    ) throws {
        let offset = Int(dataOffset)
        let segLen = borrowedData.count

        // Materialize single-PDU read payload outside `coreLock` when not
        // already copied during fused RX copy+DDGST verification.
        let singlePDUPayload: Data?
        if offset == 0 && last {
            if let preCopied {
                singlePDUPayload = preCopied
            } else if segLen > 0, let base = borrowedData.baseAddress {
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

        let (cmdCont, cmdResult, slotConts, fatalErr): (
            UnsafeContinuation<NVMeCompletion, any Error>?,
            Result<NVMeCompletion, any Error>?,
            [UnsafeContinuation<Void, any Error>],
            FatalTransportError?
        ) = try coreLock.withLockUnchecked { s in
            guard let command = s.pending[cccid] else {
                throw Self.fatal(.invalidPDUHeader, fei: FieldOffset.cccid, "C2HData for unknown CID \(cccid)")
            }
            if dataDigestFailed { command.dataDigestFailed = true }
            guard !command.dataComplete else {
                throw Self.fatal(.pduSequenceError, "C2HData for CID \(cccid) after its LAST_PDU")
            }
            guard !success || last else {
                throw Self.fatal(.invalidPDUHeader, fei: FieldOffset.flags,
                                 "C2HData for CID \(cccid) has SUCCESS set without LAST_PDU")
            }
            guard offset == command.receivedBytes else {
                throw Self.fatal(.pduSequenceError,
                                 "non-contiguous C2HData for CID \(cccid): offset \(offset), expected \(command.receivedBytes)")
            }
            let end = offset + segLen
            guard end <= command.expectedRead else {
                throw Self.fatal(.dataTransferOutOfRange,
                                 "C2HData outside the read buffer (offset \(offset), \(segLen) bytes of \(command.expectedRead))")
            }

            // Ultra-fast single-PDU completion path (`SUCCESS` + `LAST_PDU` at offset 0).
            if success && offset == 0 && command.readBuffer == nil {
                command.receivedBytes = end
                command.dataComplete = true
                _ = s.pending.removeValue(forKey: cccid)
                let wakeSlots = collectSlotWakeupsLocked(&s)
                if command.terminated {
                    return (nil, nil, wakeSlots, nil)
                }
                var cqe = CQE(sqID: queueID, commandID: cccid, status: .success)
                if command.dataDigestFailed {
                    cqe.statusField = Self.transientTransportError.field
                }
                if cqe.status.isSuccess, command.receivedBytes != command.expectedRead {
                    let error = Self.fatal(
                        .pduSequenceError,
                        "read completed successfully with \(command.receivedBytes) of \(command.expectedRead) bytes delivered"
                    )
                    let res: Result<NVMeCompletion, any Error> = .failure(error)
                    return (command.takeCompletion(res), res, wakeSlots, error)
                }
                let ok: Result<NVMeCompletion, any Error> = .success(
                    NVMeCompletion(cqe: cqe, data: singlePDUPayload ?? Data())
                )
                return (command.takeCompletion(ok), ok, wakeSlots, nil)
            }

            if !command.terminated && segLen > 0 {
                if command.readBuffer == nil {
                    if let singlePDUPayload, offset == 0 && segLen == command.expectedRead {
                        command.readBuffer = singlePDUPayload
                    } else {
                        var buf = Data(capacity: command.expectedRead)
                        buf.append(contentsOf: borrowedData)
                        command.readBuffer = buf
                    }
                } else {
                    command.readBuffer!.append(contentsOf: borrowedData)
                }
            }
            command.receivedBytes = end
            command.dataComplete = last

            if success {
                _ = s.pending.removeValue(forKey: cccid)
                let wakeSlots = collectSlotWakeupsLocked(&s)
                if command.terminated {
                    return (nil, nil, wakeSlots, nil)
                }
                var cqe = CQE(sqID: queueID, commandID: cccid, status: .success)
                if command.dataDigestFailed {
                    cqe.statusField = Self.transientTransportError.field
                }
                if cqe.status.isSuccess, command.receivedBytes != command.expectedRead {
                    let error = Self.fatal(
                        .pduSequenceError,
                        "read completed successfully with \(command.receivedBytes) of \(command.expectedRead) bytes delivered"
                    )
                    let res: Result<NVMeCompletion, any Error> = .failure(error)
                    return (command.takeCompletion(res), res, wakeSlots, error)
                }
                let payload = command.readBuffer ?? Data()
                command.readBuffer = nil
                let ok: Result<NVMeCompletion, any Error> = .success(NVMeCompletion(cqe: cqe, data: payload))
                return (command.takeCompletion(ok), ok, wakeSlots, nil)
            }
            return (nil, nil, [], nil)
        }

        for w in slotConts { w.resume() }
        if let cmdCont, let cmdResult {
            cmdCont.resume(with: cmdResult)
        }
        if let fatalErr {
            throw fatalErr
        }
    }

    /// Answer an R2T with H2CData PDUs, each at most MAXH2CDATA, LAST_PDU on
    /// the final one for this R2T. A cancelled command still answers: the
    /// controller must collect the solicited data before it can complete.
    private nonisolated func handleBorrowedR2T(_ r2t: NVMeR2TPDU) throws {
        struct DirectR2T {
            let serializer: NVMeTCPSerializer
            let maxH2C: Int
            let writeData: Data
        }
        let start = Int(r2t.offset)
        let length = Int(r2t.length)

        let direct: DirectR2T? = try coreLock.withLock { s in
            guard let command = s.pending[r2t.cccid] else {
                throw Self.fatal(.invalidPDUHeader, fei: FieldOffset.cccid, "R2T for unknown CID \(r2t.cccid)")
            }
            guard start == command.solicitedBytes else {
                throw Self.fatal(.pduSequenceError,
                                 "non-contiguous R2T for CID \(r2t.cccid): offset \(start), expected \(command.solicitedBytes)")
            }
            guard length > 0, start + length <= command.writeData.count else {
                throw Self.fatal(.dataTransferOutOfRange,
                                 "R2T requests bytes beyond the write buffer (offset \(start), \(length) of \(command.writeData.count))")
            }
            command.solicitedBytes = start + length

            // Fast path: when no prior R2T outbound work is queued, pipeline is
            // not backpressured, and the entire R2T fits in one wire batch,
            // serialize and enqueue directly from the read loop (zero task hop).
            if s.readLoopOutboundQueue.isEmpty,
               s.readLoopOutboundTask == nil,
               !sendPipeline.isBackpressured,
               length <= Self.r2tWireBatchBytes
            {
                return DirectR2T(
                    serializer: s.serializer,
                    maxH2C: max(1, Int(s.maxH2CData)),
                    writeData: command.writeData
                )
            }

            try enqueueOutboundR2TLocked(&s, OutboundR2T(
                cccid: r2t.cccid,
                ttag: r2t.ttag,
                start: start,
                length: length,
                writeData: command.writeData
            ))
            return nil
        }

        if let direct {
            let wireBytes = direct.serializer.serializeH2CDataBatch(
                cccid: r2t.cccid,
                ttag: r2t.ttag,
                dataOffsetBase: r2t.offset,
                data: direct.writeData,
                byteRange: start ..< (start + length),
                maxH2CData: direct.maxH2C,
                markLastPDU: true
            )
            do {
                _ = try sendPipeline.enqueue(wireBytes)
            } catch {
                throw NVMeConnectionError.connectionLost("R2T send failed: \(error)")
            }
        }
    }

    // MARK: - Teardown

    private struct CloseDrainPayload: @unchecked Sendable {
        let readLoop: Task<Void, Never>?
        let outboundTask: Task<Void, Never>?
        let deadlineTimer: DispatchSourceTimer?
        let cmdConts: [UnsafeContinuation<NVMeCompletion, any Error>]
        let slotConts: [UnsafeContinuation<Void, any Error>]
        let closeWaiters: [CheckedContinuation<NVMeConnectionError, Never>]

        func cancelTasksAndTimer() {
            deadlineTimer?.cancel()
            readLoop?.cancel()
            outboundTask?.cancel()
        }

        func resumeAll(reason: NVMeConnectionError) {
            for c in cmdConts { c.resume(throwing: reason) }
            for c in slotConts { c.resume(throwing: reason) }
            for w in closeWaiters { w.resume(returning: reason) }
        }
    }

    private nonisolated func drainForCloseLocked(
        _ s: inout CoreState,
        reason: NVMeConnectionError
    ) -> CloseDrainPayload {
        s.state = .closed
        s.closeReason = reason
        let readLoop = s.readLoop
        s.readLoop = nil
        let outboundTask = s.readLoopOutboundTask
        s.readLoopOutboundTask = nil
        _ = s.readLoopOutboundQueue.drainAll(keepingCapacity: false)
        let timer = s.deadlineTimer
        s.deadlineTimer = nil
        s.deadlineTimerTargetNanos = .max

        let drainedCmds = s.pending.drainValues()
        var cmdConts: [UnsafeContinuation<NVMeCompletion, any Error>] = []
        cmdConts.reserveCapacity(drainedCmds.count)
        for cmd in drainedCmds {
            if let c = cmd.takeCompletion(.failure(reason)) {
                cmdConts.append(c)
            }
        }

        let drainedWaiters = s.slotWaiters.drainAll(keepingCapacity: false)
        s.slotWakeupsPending = 0
        var slotConts: [UnsafeContinuation<Void, any Error>] = []
        slotConts.reserveCapacity(drainedWaiters.count)
        for w in drainedWaiters {
            if let c = w.takeCompletion(.failure(reason)) {
                slotConts.append(c)
            }
        }

        let closeWaiters = s.closeWaiters
        s.closeWaiters = []

        return CloseDrainPayload(
            readLoop: readLoop,
            outboundTask: outboundTask,
            deadlineTimer: timer,
            cmdConts: cmdConts,
            slotConts: slotConts,
            closeWaiters: closeWaiters
        )
    }

    private nonisolated func close(reason: NVMeConnectionError) async {
        let payload: CloseDrainPayload? = coreLock.withLock { s in
            guard s.state != .closed else { return nil }
            return drainForCloseLocked(&s, reason: reason)
        }
        guard let payload else {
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
