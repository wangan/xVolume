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

    /// Completion holder: the responder side may complete before the
    /// requester suspends, so results are buffered. @unchecked Sendable is
    /// sound because every access happens on this actor.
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

    private final class PendingCommand {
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
        /// Every PDU must start exactly here (NVMe/TCP 1.1 §3.3.2.1), so a
        /// repeated or skipped range cannot make the count come out right.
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
        let completion = Awaitable<NVMeCompletion>()

        init(opcode: UInt8, writeData: Data, expectedRead: Int) {
            self.opcode = opcode
            self.writeData = writeData
            self.expectedRead = expectedRead
        }
    }

    /// Single persistent outbound wire sender per `NVMeQueue`.
    /// Eliminates per-PDU unstructured `Task` + `OSAllocatedUnfairLock`
    /// allocations and `sendWaiters` actor-hop serialization while preserving
    /// strict FIFO 1-PDU-per-`transport.send` wire framing and isolating
    /// `transport.send` from individual caller cancellations.
    private final class OutboundSendPipeline: @unchecked Sendable {
        final class SendSlot: @unchecked Sendable {
            let id: UInt64
            let bytes: Data
            var result: Result<Void, any Error>?
            var continuation: CheckedContinuation<Void, any Error>?
            var cancelWatchdog: Task<Void, Never>?

            init(id: UInt64, bytes: Data) {
                self.id = id
                self.bytes = bytes
            }
        }

        private struct State {
            var closedError: (any Error)? = nil
            var nextID: UInt64 = 1
            var queue: [SendSlot] = []
            var queueHead: Int = 0
            var activeSlots: [SendSlot] = []
            var wakeup: CheckedContinuation<SendSlot?, Never>? = nil
            var workerTask: Task<Void, Never>? = nil
        }

        private static let maxBatchFrames = 32
        private static let maxBatchBytes = 256 << 10

        private let transport: any ConnectionTransport
        private let batchTransport: (any BatchSendTransport)?
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        init(transport: any ConnectionTransport) {
            self.transport = transport
            self.batchTransport = transport as? any BatchSendTransport
        }

        func enqueue(_ bytes: Data) throws -> SendSlot {
            let outcome: (error: (any Error)?, slot: SendSlot?, wake: CheckedContinuation<SendSlot?, Never>?) = state.withLock { s in
                if let err = s.closedError {
                    return (err, nil, nil)
                }
                let id = s.nextID
                s.nextID &+= 1
                let slot = SendSlot(id: id, bytes: bytes)
                if s.workerTask == nil {
                    s.workerTask = Task { [weak self] in
                        await self?.runWorker()
                    }
                }
                if let wake = s.wakeup {
                    s.wakeup = nil
                    return (nil, slot, wake)
                }
                s.queue.append(slot)
                return (nil, slot, nil)
            }
            if let err = outcome.error {
                throw err
            }
            let slot = outcome.slot!
            if let wake = outcome.wake {
                wake.resume(returning: slot)
            }
            return slot
        }

        func wait(_ slot: SendSlot) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { _ in
                    if let res = slot.result {
                        return res
                    }
                    slot.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        }

        /// Called only on the rare caller-cancellation path: if `slot` has not
        /// drained within `grace`, invokes `onWedged` so the queue tears down
        /// the stalled transport instead of hanging indefinitely.
        func noteCallerCancelled(
            slot: SendSlot,
            grace: Duration,
            onWedged: @escaping @Sendable () -> Void
        ) {
            let shouldArm: Bool = state.withLock { s in
                slot.result == nil && s.closedError == nil && slot.cancelWatchdog == nil
            }
            guard shouldArm else { return }
            let watchdog = Task { [weak self, slot] in
                do {
                    try await Task.sleep(for: grace)
                } catch {
                    return
                }
                guard let self else { return }
                let stillPending = self.state.withLock { s in
                    slot.result == nil && s.closedError == nil
                }
                if stillPending {
                    onWedged()
                }
            }
            let cancelImmediately: Bool = state.withLock { s in
                if slot.result != nil || s.closedError != nil || slot.cancelWatchdog != nil {
                    return true
                }
                slot.cancelWatchdog = watchdog
                return false
            }
            if cancelImmediately {
                watchdog.cancel()
            }
        }

        func close(error: any Error) {
            let (wake, worker, toFail, watchdogs): (
                CheckedContinuation<SendSlot?, Never>?,
                Task<Void, Never>?,
                [CheckedContinuation<Void, any Error>],
                [Task<Void, Never>]
            ) = state.withLock { s in
                if s.closedError == nil {
                    s.closedError = error
                }
                let wake = s.wakeup
                s.wakeup = nil
                let worker = s.workerTask
                s.workerTask = nil
                var continuations: [CheckedContinuation<Void, any Error>] = []
                var cancelTasks: [Task<Void, Never>] = []
                if !s.activeSlots.isEmpty {
                    for active in s.activeSlots {
                        if active.result == nil {
                            active.result = .failure(error)
                            if let c = active.continuation {
                                active.continuation = nil
                                continuations.append(c)
                            }
                        }
                        if let w = active.cancelWatchdog {
                            active.cancelWatchdog = nil
                            cancelTasks.append(w)
                        }
                    }
                    s.activeSlots.removeAll(keepingCapacity: false)
                }
                if s.queueHead < s.queue.count {
                    for i in s.queueHead ..< s.queue.count {
                        let item = s.queue[i]
                        if item.result == nil {
                            item.result = .failure(error)
                            if let c = item.continuation {
                                item.continuation = nil
                                continuations.append(c)
                            }
                        }
                        if let w = item.cancelWatchdog {
                            item.cancelWatchdog = nil
                            cancelTasks.append(w)
                        }
                    }
                }
                s.queue.removeAll(keepingCapacity: false)
                s.queueHead = 0
                return (wake, worker, continuations, cancelTasks)
            }
            worker?.cancel()
            for w in watchdogs { w.cancel() }
            wake?.resume(returning: nil)
            for c in toFail {
                c.resume(throwing: error)
            }
        }

        private func compactQueueLocked(_ s: inout State) {
            if s.queueHead >= s.queue.count {
                s.queue.removeAll(keepingCapacity: true)
                s.queueHead = 0
            } else if s.queueHead >= 32 && s.queueHead * 2 >= s.queue.count {
                s.queue.removeFirst(s.queueHead)
                s.queueHead = 0
            }
        }

        private func nextSlot() async -> SendSlot? {
            await withCheckedContinuation { (cont: CheckedContinuation<SendSlot?, Never>) in
                let immediate: SendSlot?? = state.withLock { s in
                    if s.queueHead < s.queue.count {
                        let slot = s.queue[s.queueHead]
                        s.queueHead += 1
                        compactQueueLocked(&s)
                        return .some(slot)
                    }
                    if s.closedError != nil || Task.isCancelled {
                        return .some(nil)
                    }
                    s.wakeup = cont
                    return nil
                }
                if let resolved = immediate {
                    cont.resume(returning: resolved)
                }
            }
        }

        private func finishSlot(_ slot: SendSlot, with result: Result<Void, any Error>) {
            let (cont, watchdog): (CheckedContinuation<Void, any Error>?, Task<Void, Never>?) = state.withLock { s in
                s.activeSlots.removeAll(keepingCapacity: true)
                let w = slot.cancelWatchdog
                slot.cancelWatchdog = nil
                guard slot.result == nil else {
                    return (nil, w)
                }
                slot.result = result
                let c = slot.continuation
                slot.continuation = nil
                return (c, w)
            }
            watchdog?.cancel()
            cont?.resume(with: result)
        }

        private func finishBatch(_ batch: [SendSlot], with result: Result<Void, any Error>) {
            let (continuations, watchdogs): ([CheckedContinuation<Void, any Error>], [Task<Void, Never>]) = state.withLock { s in
                s.activeSlots.removeAll(keepingCapacity: true)
                var conts: [CheckedContinuation<Void, any Error>] = []
                conts.reserveCapacity(batch.count)
                var tasks: [Task<Void, Never>] = []
                for slot in batch {
                    if let w = slot.cancelWatchdog {
                        slot.cancelWatchdog = nil
                        tasks.append(w)
                    }
                    guard slot.result == nil else { continue }
                    slot.result = result
                    if let c = slot.continuation {
                        slot.continuation = nil
                        conts.append(c)
                    }
                }
                return (conts, tasks)
            }
            for w in watchdogs { w.cancel() }
            for c in continuations { c.resume(with: result) }
        }

        private func runWorker() async {
            while let first = await nextSlot() {
                if let batchTransport {
                    let (closedErr, extra): ((any Error)?, [SendSlot]) = state.withLock { s in
                        if let err = s.closedError {
                            return (err, [])
                        }
                        s.activeSlots.removeAll(keepingCapacity: true)
                        s.activeSlots.append(first)
                        var more: [SendSlot] = []
                        var totalBytes = first.bytes.count
                        while s.queueHead < s.queue.count && s.activeSlots.count < Self.maxBatchFrames {
                            let next = s.queue[s.queueHead]
                            if totalBytes + next.bytes.count > Self.maxBatchBytes {
                                break
                            }
                            s.queueHead += 1
                            totalBytes += next.bytes.count
                            s.activeSlots.append(next)
                            more.append(next)
                        }
                        if !more.isEmpty {
                            compactQueueLocked(&s)
                        }
                        return (nil, more)
                    }
                    if let closedErr {
                        finishSlot(first, with: .failure(closedErr))
                        return
                    }
                    if extra.isEmpty {
                        let result: Result<Void, any Error>
                        do {
                            try await transport.send(first.bytes)
                            result = .success(())
                        } catch {
                            result = .failure(error)
                        }
                        finishSlot(first, with: result)
                    } else {
                        var batch: [SendSlot] = []
                        batch.reserveCapacity(1 + extra.count)
                        batch.append(first)
                        batch.append(contentsOf: extra)
                        var frames: [Data] = []
                        frames.reserveCapacity(batch.count)
                        for slot in batch {
                            frames.append(slot.bytes)
                        }
                        let result: Result<Void, any Error>
                        do {
                            try await batchTransport.sendBatch(frames)
                            result = .success(())
                        } catch {
                            result = .failure(error)
                        }
                        finishBatch(batch, with: result)
                    }
                    continue
                }

                let closedErr: (any Error)? = state.withLock { s in
                    if let err = s.closedError {
                        return err
                    }
                    s.activeSlots.removeAll(keepingCapacity: true)
                    s.activeSlots.append(first)
                    return nil
                }
                if let closedErr {
                    finishSlot(first, with: .failure(closedErr))
                    return
                }

                let result: Result<Void, any Error>
                do {
                    try await transport.send(first.bytes)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                finishSlot(first, with: result)
            }
        }
    }

    /// A fatal transport error detected here (NVMe/TCP 1.1 §3.5): what the
    /// H2CTermReq says, and what the connection then closes with.
    private struct FatalTransportError: Error {
        let fes: NVMeTCPFatalErrorStatus
        /// Byte offset of the offending field, for the FES values that
        /// carry one; 0 otherwise.
        let fei: UInt32
        let reason: String
    }

    private func fatal(_ fes: NVMeTCPFatalErrorStatus, fei: UInt32 = 0, _ reason: String) -> FatalTransportError {
        FatalTransportError(fes: fes, fei: fei, reason: reason)
    }

    /// Offsets, from the start of a PDU, of the fields a FEI can name.
    private enum FieldOffset {
        static let type: UInt32 = 0
        static let flags: UInt32 = 1
        static let cccid: UInt32 = 8
        static let cqeCID: UInt32 = 8 + 12
    }

    private let transport: any ConnectionTransport
    public let queueID: UInt16
    /// SQ entries as sent in Connect. The controller is told SQSIZE−1 and
    /// may have at most that many commands outstanding, so that is the
    /// in-flight bound here too.
    public let entries: UInt16
    private let requestDigests: Bool
    private let maxPDUBytes: Int

    private var serializer = NVMeTCPSerializer()
    private var deframer: NVMeTCPDeframer
    public private(set) var digests = NVMeTCPDigests()
    /// From ICResp: the largest H2CData PDU the controller accepts.
    public private(set) var maxH2CData: UInt32 = 0
    /// Bytes of write data allowed in a command capsule. 8 KiB on the admin
    /// queue (the Linux host's `NVME_TCP_ADMIN_CCSZ`); the controller sets
    /// it from IOCCSZ on the I/O queue once Identify Controller is in.
    public private(set) var inCapsuleLimit: Int

    private static let maxReadLoopOutboundQueue = 1024

    private struct OutboundR2T {
        let cccid: UInt16
        let ttag: UInt16
        let start: Int
        let length: Int
        let writeData: Data
    }

    private var state: State = .idle
    private var closeReason: NVMeConnectionError?
    private var pending: [UInt16: PendingCommand] = [:]
    private var nextCID: UInt16 = 1
    private var slotWaiters: [Awaitable<Void>] = []
    private var slotWaitersHead: Int = 0
    private let sendPipeline: OutboundSendPipeline
    private let cancelledSendDrainGrace: Duration
    private var closeWaiters: [CheckedContinuation<NVMeConnectionError, Never>] = []
    private var readLoop: Task<Void, Never>?
    private var readLoopOutboundQueue: [OutboundR2T] = []
    private var readLoopOutboundHead: Int = 0
    private var readLoopOutboundTask: Task<Void, Never>?

    public init(transport: any ConnectionTransport, queueID: UInt16, entries: UInt16,
                requestDigests: Bool, maxPDUBytes: Int, inCapsuleLimit: Int = 8192,
                cancelledSendDrainGrace: Duration = .seconds(2)) {
        precondition(entries >= 2, "a queue needs room for at least one command")
        self.transport = transport
        self.sendPipeline = OutboundSendPipeline(transport: transport)
        self.queueID = queueID
        self.entries = entries
        self.requestDigests = requestDigests
        self.maxPDUBytes = maxPDUBytes
        self.inCapsuleLimit = inCapsuleLimit
        self.cancelledSendDrainGrace = cancelledSendDrainGrace
        self.deframer = NVMeTCPDeframer(maxPDUBytes: maxPDUBytes)
    }

    public func setInCapsuleLimit(_ bytes: Int) {
        inCapsuleLimit = max(0, bytes)
    }

    // MARK: - Connection initialization

    /// ICReq/ICResp, then the Fabrics Connect for this queue. Returns the
    /// controller ID the Connect answered with and whether the controller
    /// demands in-band authentication (AUTHREQ), which this initiator does
    /// not implement.
    public func connect(host: NVMeHostIdentity, subsystemNQN: String, controllerID: UInt16,
                        keepAliveMS: UInt32) async throws -> (controllerID: UInt16, authRequired: Bool) {
        guard state == .idle else { throw NVMeConnectionError.protocolError("connect on a used queue") }

        var icreq = ICReqPDU()
        icreq.digests = requestDigests ? NVMeTCPDigests(header: true, data: true) : NVMeTCPDigests()
        icreq.maxR2T = 0
        try await sendFrame(serializer.serialize(icreq.encode()))
        let icresp = try await receiveICResp()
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
        digests = icresp.digests
        maxH2CData = icresp.maxH2CData
        // Digests apply from the first PDU after the IC exchange.
        serializer = NVMeTCPSerializer(digests: digests)
        deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: maxPDUBytes)
        state = .connected
        startReadLoop()

        let (sqe, data) = NVMeCommands.connect(
            commandID: 0, queueID: queueID, queueEntries: entries, keepAliveMS: keepAliveMS,
            hostID: host.hostID, controllerID: controllerID,
            subsystemNQN: subsystemNQN, hostNQN: host.nqn)
        let completion = try await submit(sqe, data: data, expectedRead: 0, forceInCapsule: true)
        let status = completion.cqe.status
        guard status.isSuccess else {
            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: NVMeOpcode.Admin.fabrics)
        }
        return (UInt16(completion.cqe.dw0 & 0xFFFF), completion.cqe.dw0 >> 16 != 0)
    }

    /// Synchronous-style PDU pull used only before the read loop starts.
    private func receiveICResp() async throws -> ICRespPDU {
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

    // MARK: - Commands

    /// Submit a command capsule and await its completion. `data` is write
    /// data — in the capsule when it fits `inCapsuleLimit`, otherwise sent
    /// as H2CData when the controller's R2T asks; `expectedRead` bytes are
    /// collected from C2HData PDUs. The queue assigns the CID and the SGL.
    public func submit(_ sqe: SQE, data: Data = Data(), expectedRead: Int = 0) async throws -> NVMeCompletion {
        try await submit(sqe, data: data, expectedRead: expectedRead, forceInCapsule: false)
    }

    /// `submit`, requiring a successful status.
    public func submitChecked(_ sqe: SQE, data: Data = Data(), expectedRead: Int = 0) async throws -> NVMeCompletion {
        let completion = try await submit(sqe, data: data, expectedRead: expectedRead)
        let status = completion.cqe.status
        guard status.isSuccess else {
            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: sqe.opcode)
        }
        return completion
    }

    private func submit(_ sqe: SQE, data: Data, expectedRead: Int, forceInCapsule: Bool) async throws -> NVMeCompletion {
        try ensureOpen()
        try Task.checkCancellation()
        if pending.count >= Int(entries) - 1 {
            try await waitForSlot()
        }
        // If woken from waitForSlot and cancelled before claiming a slot,
        // pass the wakeup along so another waiting caller cannot starve.
        if Task.isCancelled {
            if state == .connected && pending.count < Int(entries) - 1 {
                releaseSlot()
            }
            throw CancellationError()
        }
        try ensureOpen()

        let cid = allocateCID()
        var sqe = sqe
        sqe.commandID = cid
        let inCapsule = !data.isEmpty && (forceInCapsule || data.count <= inCapsuleLimit)
        if !data.isEmpty {
            sqe.sgl = inCapsule ? .inCapsule(length: UInt32(data.count)) : .transport(length: UInt32(data.count))
        } else if expectedRead > 0 {
            sqe.sgl = .transport(length: UInt32(expectedRead))
        }
        let command = PendingCommand(opcode: sqe.opcode, writeData: data, expectedRead: expectedRead)
        pending[cid] = command

        let wireBytes = serializer.serializeCapsuleCmd(sqe: sqe.bytes, inCapsuleData: inCapsule ? data : nil)
        try await sendFrame(wireBytes)

        if command.completion.buffered == nil && Task.isCancelled {
            tombstone(cid: cid)
            throw CancellationError()
        }

        return try await withTaskCancellationHandler {
            try await suspend(command.completion)
        } onCancel: {
            Task { await self.tombstone(cid: cid) }
        }
    }

    /// Await connection teardown (the controller's recovery trigger).
    public func waitClosed() async -> NVMeConnectionError {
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
        guard state == .connected else {
            throw closeReason ?? NVMeConnectionError.closed
        }
    }

    /// Close with `reason` and hand it back, so a failed step can `throw`
    /// the very error the connection now carries.
    private func fail(_ reason: NVMeConnectionError) async -> NVMeConnectionError {
        await close(reason: reason)
        return reason
    }

    private func allocateCID() -> UInt16 {
        var cid = nextCID
        while cid == 0xFFFF || pending[cid] != nil {
            cid &+= 1
            if cid == 0 { cid = 1 }
        }
        nextCID = cid &+ 1
        if nextCID == 0 { nextCID = 1 }
        return cid
    }

    /// Block until the queue can take another command: never more than
    /// SQSIZE−1 outstanding, or the controller tears the connection down.
    private func waitForSlot() async throws {
        while state == .connected && pending.count >= Int(entries) - 1 {
            let waiter = Awaitable<Void>()
            slotWaiters.append(waiter)
            try await withTaskCancellationHandler {
                try await suspend(waiter)
            } onCancel: {
                Task { await self.cancelSlotWaiter(waiter) }
            }
        }
        try ensureOpen()
    }

    private func cancelSlotWaiter(_ waiter: Awaitable<Void>) {
        if slotWaitersHead < slotWaiters.count {
            for idx in slotWaitersHead ..< slotWaiters.count where slotWaiters[idx] === waiter {
                slotWaiters.remove(at: idx)
                if slotWaitersHead >= slotWaiters.count {
                    slotWaiters.removeAll(keepingCapacity: true)
                    slotWaitersHead = 0
                }
                break
            }
        }
        waiter.complete(.failure(CancellationError()))
    }

    private func releaseSlot() {
        guard slotWaitersHead < slotWaiters.count else { return }
        let waiter = slotWaiters[slotWaitersHead]
        slotWaitersHead += 1
        if slotWaitersHead >= slotWaiters.count {
            slotWaiters.removeAll(keepingCapacity: true)
            slotWaitersHead = 0
        } else if slotWaitersHead >= 32 && slotWaitersHead * 2 >= slotWaiters.count {
            slotWaiters.removeFirst(slotWaitersHead)
            slotWaitersHead = 0
        }
        waiter.complete(.success(()))
    }

    private func tombstone(cid: UInt16) {
        guard state == .connected, let command = pending[cid], !command.terminated else { return }
        // Unblock the caller now; there is no cheap Abort on NVMe-oF, and the
        // entry stays so the eventual completion is absorbed, not mistaken.
        command.terminated = true
        command.completion.complete(.failure(CancellationError()))
    }

    private func sendFrame(_ bytes: Data) async throws {
        if state == .closed {
            throw closeReason ?? NVMeConnectionError.closed
        }
        let slot: OutboundSendPipeline.SendSlot
        do {
            slot = try sendPipeline.enqueue(bytes)
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? NVMeConnectionError.closed
        }
        let drainGrace = cancelledSendDrainGrace
        let pipeline = sendPipeline
        do {
            try await withTaskCancellationHandler {
                try await pipeline.wait(slot)
            } onCancel: {
                pipeline.noteCallerCancelled(slot: slot, grace: drainGrace) { [weak self] in
                    Task { await self?.abortWedgedSendOnCancel() }
                }
            }
        } catch {
            await close(reason: .connectionLost("send failed: \(error)"))
            throw closeReason ?? NVMeConnectionError.closed
        }
    }

    private func abortWedgedSendOnCancel() async {
        await close(reason: .connectionLost("send stalled after caller cancellation"))
    }

    private func enqueueOutboundR2T(_ r2t: OutboundR2T) throws {
        let queued = readLoopOutboundQueue.count - readLoopOutboundHead
        guard queued < Self.maxReadLoopOutboundQueue else {
            throw fatal(.pduSequenceError, "outbound R2T queue overflow")
        }
        readLoopOutboundQueue.append(r2t)
        if readLoopOutboundTask == nil {
            readLoopOutboundTask = Task { [weak self] in
                await self?.drainReadLoopOutbound()
            }
        }
    }

    private func drainReadLoopOutbound() async {
        while state == .connected, readLoopOutboundHead < readLoopOutboundQueue.count {
            let item = readLoopOutboundQueue[readLoopOutboundHead]
            readLoopOutboundHead += 1
            if readLoopOutboundHead >= readLoopOutboundQueue.count {
                readLoopOutboundQueue.removeAll(keepingCapacity: true)
                readLoopOutboundHead = 0
            } else if readLoopOutboundHead >= 32 && readLoopOutboundHead * 2 >= readLoopOutboundQueue.count {
                readLoopOutboundQueue.removeFirst(readLoopOutboundHead)
                readLoopOutboundHead = 0
            }
            let chunk = max(1, Int(maxH2CData))
            var offset = 0
            let total = item.length
            do {
                while offset < total {
                    let next = min(offset + chunk, total)
                    let wireBytes = serializer.serializeH2CData(
                        cccid: item.cccid,
                        ttag: item.ttag,
                        dataOffset: UInt32(item.start + offset),
                        data: item.writeData,
                        byteRange: (item.start + offset) ..< (item.start + next),
                        last: next == total
                    )
                    try await sendFrame(wireBytes)
                    offset = next
                }
            } catch let error as NVMeConnectionError {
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

    private func startReadLoop() {
        readLoop = Task { [weak self] in
            await self?.runReadLoop()
        }
    }

    private func runReadLoop() async {
        do {
            while state == .connected {
                guard let chunk = try await transport.receive() else {
                    await close(reason: .connectionLost("EOF"))
                    return
                }
                deframer.append(chunk)
                while let packet = try deframer.nextPacket() {
                    try handle(packet)
                }
            }
        } catch let error as FatalTransportError {
            await terminate(fes: error.fes, fei: error.fei, reason: error.reason)
        } catch let error as NVMeTCPError {
            // The deframer or decoder refused the bytes: a header digest
            // error is its own FES; everything else is an invalid header.
            let fes: NVMeTCPFatalErrorStatus = error == .headerDigestMismatch ? .headerDigestError : .invalidPDUHeader
            await terminate(fes: fes, fei: 0, reason: "\(error)")
        } catch let error as NVMeConnectionError {
            await close(reason: error)
        } catch {
            await close(reason: .connectionLost("\(error)"))
        }
    }

    /// §3.5: on a fatal transport error the host stops processing PDUs,
    /// sends an H2CTermReq carrying the offending header, and terminates.
    /// Best effort with a short deadline: a peer that cannot take it gets
    /// the reset the spec prescribes instead. The close that follows may
    /// itself turn into a RST if the peer left inbound bytes unread, in
    /// which case the request is lost with it; diagnostic only.
    private func terminate(fes: NVMeTCPFatalErrorStatus, fei: UInt32, reason: String) async {
        guard state == .connected else { return }
        let pdu = H2CTermReqPDU(fes: fes, fei: fei, offendingHeader: deframer.lastHeader)
        let bytes = serializer.serialize(pdu.encode())
        _ = try? await withDeadline(.seconds(1)) { try await self.transport.send(bytes) }
        await close(reason: .protocolError(reason))
    }

    private func handle(_ packet: DecodedNVMePacket) throws {
        switch packet {
        case .capsuleResp(let cqe):
            try complete(cqe)
        case .c2hData(let cccid, let dataOffset, let data, let last, let success, let dataDigestFailed):
            try handleC2HData(
                cccid: cccid,
                dataOffset: dataOffset,
                data: data,
                last: last,
                success: success,
                dataDigestFailed: dataDigestFailed
            )
        case .r2t(let r2t):
            try handleR2T(r2t)
        case .raw(let raw):
            switch try AnyNVMeTCPPDU.decode(raw) {
            case .capsuleResp(let resp):
                try complete(try CQE(bytes: resp.cqe))
            case .c2hData(let pdu):
                try handleC2HData(
                    cccid: pdu.cccid,
                    dataOffset: pdu.dataOffset,
                    data: pdu.data,
                    last: pdu.last,
                    success: pdu.success,
                    dataDigestFailed: raw.dataDigestFailed
                )
            case .r2t(let r2t):
                try handleR2T(r2t)
            case .c2hTermReq(let term):
                // The controller already declared the error; answer with the
                // termination it asked for, not a termination request of our own.
                throw NVMeConnectionError.protocolError(
                    "controller terminated the connection: FES 0x\(String(term.fes.rawValue, radix: 16)) FEI \(term.fei)")
            case .icResp:
                throw fatal(.pduSequenceError, "ICResp after the connection was initialized")
            case .icReq, .h2cTermReq, .capsuleCmd, .h2cData:
                throw fatal(.invalidPDUHeader, fei: FieldOffset.type,
                            "host-to-controller PDU type \(raw.type) received from the controller")
            }
        }
    }

    /// Generic Command Status 22h: the status a command whose data failed
    /// its digest completes with (NVMe Base 2.0 Figure 94; NVMe/TCP 1.1
    /// §3.5 calls it a non-fatal transport error). Retryable by definition.
    public static let transientTransportError = NVMeStatus(sct: 0, sc: 0x22)

    private func complete(_ cqe: CQE) throws {
        guard let command = pending.removeValue(forKey: cqe.commandID) else {
            throw fatal(.invalidPDUHeader, fei: FieldOffset.cqeCID, "completion for unknown CID \(cqe.commandID)")
        }
        releaseSlot()
        if command.terminated { return }
        var cqe = cqe
        if cqe.status.isSuccess, command.dataDigestFailed {
            // The controller's success is overruled: what arrived is not
            // what it sent. The command fails; the connection is fine.
            cqe.statusField = Self.transientTransportError.field
        }
        // Success promises the data phase delivered everything; anything
        // less is a hole we must never silently paper over.
        if cqe.status.isSuccess, command.receivedBytes != command.expectedRead {
            let error = fatal(.pduSequenceError,
                "read completed successfully with \(command.receivedBytes) of \(command.expectedRead) bytes delivered")
            command.completion.complete(.failure(error))
            throw error
        }
        command.completion.complete(.success(NVMeCompletion(cqe: cqe, data: command.readBuffer ?? Data())))
    }

    private func handleC2HData(
        cccid: UInt16,
        dataOffset: UInt32,
        data: Data,
        last: Bool,
        success: Bool,
        dataDigestFailed: Bool
    ) throws {
        guard let command = pending[cccid] else {
            throw fatal(.invalidPDUHeader, fei: FieldOffset.cccid, "C2HData for unknown CID \(cccid)")
        }
        if dataDigestFailed { command.dataDigestFailed = true }
        guard !command.dataComplete else {
            throw fatal(.pduSequenceError, "C2HData for CID \(cccid) after its LAST_PDU")
        }
        guard !success || last else {
            throw fatal(.invalidPDUHeader, fei: FieldOffset.flags,
                        "C2HData for CID \(cccid) has SUCCESS set without LAST_PDU")
        }
        let offset = Int(dataOffset)
        guard offset == command.receivedBytes else {
            throw fatal(.pduSequenceError,
                "non-contiguous C2HData for CID \(cccid): offset \(offset), expected \(command.receivedBytes)")
        }
        let end = offset + data.count
        guard end <= command.expectedRead else {
            throw fatal(.dataTransferOutOfRange,
                "C2HData outside the read buffer (offset \(offset), \(data.count) bytes of \(command.expectedRead))")
        }
        if !command.terminated && !data.isEmpty {
            if command.readBuffer == nil {
                if offset == 0 && data.count == command.expectedRead {
                    // Single-PDU read fast path: hand off `data` directly with zero copy.
                    command.readBuffer = data
                } else {
                    var buf = Data(capacity: command.expectedRead)
                    buf.append(data)
                    command.readBuffer = buf
                }
            } else {
                command.readBuffer!.append(data)
            }
        }
        command.receivedBytes += data.count
        command.dataComplete = last
        if success {
            // No CapsuleResp follows: this PDU is the completion.
            try complete(CQE(sqID: queueID, commandID: cccid, status: .success))
        }
    }

    /// Answer an R2T with H2CData PDUs, each at most MAXH2CDATA, LAST_PDU on
    /// the final one for this R2T. A cancelled command still answers: the
    /// controller must collect the solicited data before it can complete.
    private func handleR2T(_ r2t: NVMeR2TPDU) throws {
        guard let command = pending[r2t.cccid] else {
            throw fatal(.invalidPDUHeader, fei: FieldOffset.cccid, "R2T for unknown CID \(r2t.cccid)")
        }
        let start = Int(r2t.offset)
        let length = Int(r2t.length)
        guard start == command.solicitedBytes else {
            throw fatal(.pduSequenceError,
                "non-contiguous R2T for CID \(r2t.cccid): offset \(start), expected \(command.solicitedBytes)")
        }
        guard length > 0, start + length <= command.writeData.count else {
            throw fatal(.dataTransferOutOfRange,
                "R2T requests bytes beyond the write buffer (offset \(start), \(length) of \(command.writeData.count))")
        }
        command.solicitedBytes = start + length
        try enqueueOutboundR2T(OutboundR2T(
            cccid: r2t.cccid,
            ttag: r2t.ttag,
            start: start,
            length: length,
            writeData: command.writeData
        ))
    }

    private func close(reason: NVMeConnectionError) async {
        guard state != .closed else { return }
        state = .closed
        closeReason = reason
        readLoop?.cancel()
        readLoopOutboundTask?.cancel()
        readLoopOutboundTask = nil
        readLoopOutboundQueue = []
        readLoopOutboundHead = 0
        sendPipeline.close(error: reason)
        await transport.close()

        for (_, command) in pending {
            command.completion.complete(.failure(reason))
        }
        pending = [:]
        if slotWaitersHead < slotWaiters.count {
            for i in slotWaitersHead ..< slotWaiters.count {
                slotWaiters[i].complete(.failure(reason))
            }
        }
        slotWaiters = []
        slotWaitersHead = 0
        for w in closeWaiters { w.resume(returning: reason) }
        closeWaiters = []
    }
}
