import Darwin
import Foundation
import os
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
import MockTarget

@Suite("DextBridge & Telemetry Hot-Path Optimization Tests", .serialized)
struct DextBridgePerfTests {

    // MARK: - CDB & Transport Helpers

    private static func makeRead10CDB(lba: UInt32, blocks: UInt16, fua: Bool = false) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 10)
        cdb[0] = 0x28
        if fua { cdb[1] = 0x08 }
        cdb[2] = UInt8(truncatingIfNeeded: lba >> 24)
        cdb[3] = UInt8(truncatingIfNeeded: lba >> 16)
        cdb[4] = UInt8(truncatingIfNeeded: lba >> 8)
        cdb[5] = UInt8(truncatingIfNeeded: lba)
        cdb[7] = UInt8(truncatingIfNeeded: blocks >> 8)
        cdb[8] = UInt8(truncatingIfNeeded: blocks)
        return cdb
    }

    private static func makeWrite10CDB(lba: UInt32, blocks: UInt16, fua: Bool = false) -> [UInt8] {
        var cdb = makeRead10CDB(lba: lba, blocks: blocks, fua: fua)
        cdb[0] = 0x2A
        return cdb
    }

    private static func makeRead16CDB(lba: UInt64, blocks: UInt32, fua: Bool = false) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88
        if fua { cdb[1] = 0x08 }
        for i in 0 ..< 8 {
            cdb[2 + i] = UInt8(truncatingIfNeeded: lba >> (8 * (7 - i)))
        }
        for i in 0 ..< 4 {
            cdb[10 + i] = UInt8(truncatingIfNeeded: blocks >> (8 * (3 - i)))
        }
        return cdb
    }

    private static func makeWrite16CDB(lba: UInt64, blocks: UInt32, fua: Bool = false) -> [UInt8] {
        var cdb = makeRead16CDB(lba: lba, blocks: blocks, fua: fua)
        cdb[0] = 0x8A
        return cdb
    }

    private static func makeSyncCache10CDB() -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 10)
        cdb[0] = 0x35
        return cdb
    }

    /// Event-driven in-memory DriverKit transport tracking batch RPCs and
    /// zero-copy arena operations (`visitSlots`, `copyMultiToSlots`, `completeBatch`).
    private final class PerfDextTransport: DextTaskTransport, @unchecked Sendable {
        struct CompletionRecord: Sendable, Equatable {
            let slotIndex: UInt64
            let status: UInt8
            let dataLength: Int
            let senseLength: Int
        }

        private struct State {
            var pending: [FetchedTask] = []
            var completed: [UInt64: CompletionRecord] = [:]
            var completionCounts: [UInt64: Int] = [:]
            var failedCount: UInt64 = 0
            var fetchBatchCalls: Int = 0
            var completeBatchCalls: Int = 0
            var maxCompleteBatchSize: Int = 0
            var singleCompleteCalls: Int = 0
            var visitSlotsCalls: Int = 0
            var copyMultiCalls: Int = 0
            var copySliceCalls: Int = 0
            var closed: Bool = false
            var wakeWaiter: CheckedContinuation<Bool, Never>? = nil
            var tagWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
        }

        let arenaSize: Int = DextWireABI.dataRegionBytes
        private let arena: UnsafeMutableRawPointer
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        var supportsEventWakeup: Bool { true }
        var failedTaskCompletions: UInt64 { state.withLock { $0.failedCount } }

        init() {
            var addr: vm_address_t = 0
            let kr = vm_allocate(mach_task_self_, &addr, vm_size_t(DextWireABI.dataRegionBytes), VM_FLAGS_ANYWHERE)
            precondition(kr == KERN_SUCCESS && addr != 0)
            self.arena = UnsafeMutableRawPointer(bitPattern: UInt(addr))!
        }

        deinit {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: arena)),
                vm_size_t(arenaSize)
            )
        }

        func enqueue(_ tasks: [FetchedTask]) {
            let waiter: CheckedContinuation<Bool, Never>? = state.withLock { s in
                s.pending.append(contentsOf: tasks)
                let w = s.wakeWaiter
                s.wakeWaiter = nil
                return w
            }
            waiter?.resume(returning: true)
        }

        func writeSlot(_ slot: UInt64, data: Data) {
            let count = min(data.count, DextWireABI.slotPayloadBytes)
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            precondition(offset >= 0 && offset + count <= arenaSize)
            let dst = arena.advanced(by: offset)
            data.withUnsafeBytes { raw in
                if let src = raw.baseAddress, count > 0 {
                    dst.copyMemory(from: src, byteCount: count)
                }
            }
        }

        func readSlot(_ slot: UInt64, length: Int) -> Data {
            let count = min(length, DextWireABI.slotPayloadBytes)
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            precondition(offset >= 0 && offset + count <= arenaSize)
            return Data(bytes: arena.advanced(by: offset), count: count)
        }

        func completionCount(for tag: UInt64) -> Int {
            state.withLock { $0.completionCounts[tag, default: 0] }
        }

        func completedRecord(for tag: UInt64) -> CompletionRecord? {
            state.withLock { $0.completed[tag] }
        }

        func completedCount() -> Int {
            state.withLock { $0.completed.count }
        }

        func waitForCompletion(tag: UInt64) async {
            let alreadyDone = state.withLock { $0.completionCounts[tag, default: 0] > 0 }
            if alreadyDone { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let doneNow = state.withLock { s -> Bool in
                    if s.completionCounts[tag, default: 0] > 0 || s.closed {
                        return true
                    }
                    s.tagWaiters[tag, default: []].append(cont)
                    return false
                }
                if doneNow { cont.resume() }
            }
        }

        func counters() -> (
            fetchBatch: Int,
            completeBatch: Int,
            maxCompleteBatchSize: Int,
            singleComplete: Int,
            visitSlots: Int,
            copyMulti: Int,
            copySlice: Int
        ) {
            state.withLock { s in
                (
                    s.fetchBatchCalls,
                    s.completeBatchCalls,
                    s.maxCompleteBatchSize,
                    s.singleCompleteCalls,
                    s.visitSlotsCalls,
                    s.copyMultiCalls,
                    s.copySliceCalls
                )
            }
        }

        func resetCounters() {
            state.withLock { s in
                s.fetchBatchCalls = 0
                s.completeBatchCalls = 0
                s.maxCompleteBatchSize = 0
                s.singleCompleteCalls = 0
                s.visitSlotsCalls = 0
                s.copyMultiCalls = 0
                s.copySliceCalls = 0
            }
        }

        func callScalar(_ selector: UInt32, input: [UInt64]) throws {}

        func stats() throws -> DextStats {
            let done = UInt64(completedCount())
            return DextStats(
                parked: done, parkFull: 0, fetched: done, completed: done,
                watchdogFail: 0, aborted: 0, zombieLate: 0, zombieExpired: 0,
                inflight: 0, zombies: 0, watchdogTick: 1
            )
        }

        func fetch() throws -> FetchedTask? {
            state.withLock { s in
                guard !s.pending.isEmpty else { return nil }
                return s.pending.removeFirst()
            }
        }

        func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
            state.withLock { s in
                s.fetchBatchCalls += 1
                let limit = max(1, min(maxCount, DextWireABI.batchMaxItems))
                guard !s.pending.isEmpty else { return [] }
                let n = min(limit, s.pending.count)
                let slice = Array(s.pending.prefix(n))
                s.pending.removeFirst(n)
                return slice
            }
        }

        func waitForTasks(maxWait: Duration?) async -> Bool {
            let immediate: Bool? = state.withLock { s in
                if s.closed { return false }
                if !s.pending.isEmpty { return true }
                return nil
            }
            if let immediate { return immediate }

            var timeoutTask: Task<Void, Never>? = nil
            if let maxWait {
                timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: maxWait)
                    self?.signalWakeup()
                }
            }
            defer { timeoutTask?.cancel() }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    let immediateNow: Bool? = state.withLock { s in
                        if s.closed || Task.isCancelled { return false }
                        if !s.pending.isEmpty { return true }
                        s.wakeWaiter = cont
                        return nil
                    }
                    if let immediateNow {
                        cont.resume(returning: immediateNow)
                    }
                }
            } onCancel: {
                self.signalWakeup()
            }
        }

        func signalWakeup() {
            let waiter: CheckedContinuation<Bool, Never>? = state.withLock { s in
                let w = s.wakeWaiter
                s.wakeWaiter = nil
                return w
            }
            waiter?.resume(returning: false)
        }

        func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
            let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
                s.singleCompleteCalls += 1
                s.completed[taskTag] = CompletionRecord(
                    slotIndex: UInt64(UInt32.max),
                    status: status,
                    dataLength: dataLength,
                    senseLength: senseLength
                )
                s.completionCounts[taskTag, default: 0] += 1
                if status != 0x00 { s.failedCount &+= 1 }
                return s.tagWaiters.removeValue(forKey: taskTag) ?? []
            }
            for w in waiters { w.resume() }
        }

        func completeBatch(_ completions: [DextTaskCompletion]) {
            guard !completions.isEmpty else { return }
            let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
                s.completeBatchCalls += 1
                if completions.count > s.maxCompleteBatchSize {
                    s.maxCompleteBatchSize = completions.count
                }
                var toWake: [CheckedContinuation<Void, Never>] = []
                for c in completions {
                    s.completed[c.taskTag] = CompletionRecord(
                        slotIndex: c.slotIndex,
                        status: c.status,
                        dataLength: c.dataLength,
                        senseLength: c.senseLength
                    )
                    s.completionCounts[c.taskTag, default: 0] += 1
                    if c.status != 0x00 { s.failedCount &+= 1 }
                    if let ws = s.tagWaiters.removeValue(forKey: c.taskTag) {
                        toWake.append(contentsOf: ws)
                    }
                }
                return toWake
            }
            for w in waiters { w.resume() }
        }

        func isSlotValid(_ slot: UInt64) -> Bool {
            slot < UInt64(DextWireABI.ringSlotCount)
        }

        func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
            guard isSlotValid(slot) else { return nil }
            let count = max(0, min(length, DextWireABI.slotPayloadBytes))
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            return Data(bytes: arena.advanced(by: offset), count: count)
        }

        func visitSlots(
            _ count: Int,
            specAt: (Int) -> (slot: UInt64, length: Int),
            body: (Int, UnsafeRawBufferPointer?) -> Void
        ) {
            guard count > 0 else { return }
            state.withLock { $0.visitSlotsCalls += 1 }
            for i in 0 ..< count {
                let spec = specAt(i)
                guard spec.length >= 0,
                      spec.length <= DextWireABI.slotPayloadBytes,
                      isSlotValid(spec.slot) else {
                    body(i, nil)
                    continue
                }
                let offset = Int(spec.slot) * DextWireABI.slotPayloadBytes
                body(i, UnsafeRawBufferPointer(start: arena.advanced(by: offset), count: spec.length))
            }
        }

        func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
            guard isSlotValid(slot) else { return nil }
            let count = min(data.count, DextWireABI.slotPayloadBytes)
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            if count > 0 {
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        arena.advanced(by: offset).copyMemory(from: src, byteCount: count)
                    }
                }
            }
            return count
        }

        func copySliceToSlot(_ slot: UInt64, payload: Data, offsetInPayload: Int, length: Int) -> Bool {
            state.withLock { $0.copySliceCalls += 1 }
            guard isSlotValid(slot),
                  length >= 0,
                  length <= DextWireABI.slotPayloadBytes,
                  offsetInPayload >= 0,
                  offsetInPayload + length <= payload.count else {
                return false
            }
            if length > 0 {
                let slotOff = Int(slot) * DextWireABI.slotPayloadBytes
                payload.withUnsafeBytes { raw in
                    if let src = raw.baseAddress?.advanced(by: offsetInPayload) {
                        arena.advanced(by: slotOff).copyMemory(from: src, byteCount: length)
                    }
                }
            }
            return true
        }

        func copyMultiToSlots(
            _ count: Int,
            specAt: (Int) -> (slot: UInt64, payload: Data, offsetInPayload: Int, length: Int),
            onResult: (Int, Bool) -> Void
        ) {
            guard count > 0 else { return }
            state.withLock { $0.copyMultiCalls += 1 }
            for i in 0 ..< count {
                let spec = specAt(i)
                guard isSlotValid(spec.slot),
                      spec.length >= 0,
                      spec.length <= DextWireABI.slotPayloadBytes,
                      spec.offsetInPayload >= 0,
                      spec.offsetInPayload + spec.length <= spec.payload.count else {
                    onResult(i, false)
                    continue
                }
                if spec.length > 0 {
                    let slotOff = Int(spec.slot) * DextWireABI.slotPayloadBytes
                    spec.payload.withUnsafeBytes { raw in
                        if let src = raw.baseAddress?.advanced(by: spec.offsetInPayload) {
                            arena.advanced(by: slotOff).copyMemory(from: src, byteCount: spec.length)
                        }
                    }
                }
                onResult(i, true)
            }
        }

        func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int {
            guard isSlotValid(slot) else { return 0 }
            var sense = [UInt8](repeating: 0, count: 18)
            sense[0] = 0x70
            sense[2] = key & 0x0F
            sense[7] = 10
            sense[12] = asc
            sense[13] = ascq
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            sense.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    arena.advanced(by: offset).copyMemory(from: src, byteCount: sense.count)
                }
            }
            return sense.count
        }

        func close() {
            let (waiter, tagWaiters): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Void, Never>]) = state.withLock { s in
                s.closed = true
                let w = s.wakeWaiter
                s.wakeWaiter = nil
                var all: [CheckedContinuation<Void, Never>] = []
                for ws in s.tagWaiters.values { all.append(contentsOf: ws) }
                s.tagWaiters.removeAll()
                return (w, all)
            }
            waiter?.resume(returning: false)
            for w in tagWaiters { w.resume() }
        }
    }

    /// FIFO propagation-delay transport with optional target->initiator hold gate
    /// for deterministic in-flight window testing.
    private final class GatedWireLink: ConnectionTransport, @unchecked Sendable {
        actor Pipe {
            private var queue: [(due: ContinuousClock.Instant, data: Data)] = []
            private var closed = false
            private var paused = false
            private var waiter: CheckedContinuation<Void, Never>?
            private var arrivedWaiters: [CheckedContinuation<Void, Never>] = []

            func setPaused(_ value: Bool) {
                paused = value
                if !paused, let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }

            func waitForQueuedData() async {
                if !queue.isEmpty || closed { return }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    if !queue.isEmpty || closed {
                        c.resume()
                    } else {
                        arrivedWaiters.append(c)
                    }
                }
            }

            func enqueue(_ data: Data, delay: Duration) throws {
                guard !closed else { throw TransportError.closed }
                queue.append((ContinuousClock.now + delay, data))
                let arrivals = arrivedWaiters
                arrivedWaiters.removeAll()
                for c in arrivals { c.resume() }
                if !paused, let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }

            func nextReady() async -> Data? {
                while true {
                    if closed && queue.isEmpty { return nil }
                    if !paused, let head = queue.first {
                        let now = ContinuousClock.now
                        if now < head.due {
                            try? await Task.sleep(for: now.duration(to: head.due))
                            if closed && queue.isEmpty { return nil }
                            if paused { continue }
                        }
                        if !queue.isEmpty {
                            return queue.removeFirst().data
                        }
                    }
                    if closed { return nil }
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        waiter = c
                    }
                }
            }

            func close() {
                closed = true
                paused = false
                if let w = waiter {
                    waiter = nil
                    w.resume()
                }
                let arrivals = arrivedWaiters
                arrivedWaiters.removeAll()
                for c in arrivals { c.resume() }
            }
        }

        let outbound: Pipe
        let inbound: Pipe
        private let oneWayDelay: Duration

        private init(outbound: Pipe, inbound: Pipe, oneWayDelay: Duration) {
            self.outbound = outbound
            self.inbound = inbound
            self.oneWayDelay = oneWayDelay
        }

        static func pair(oneWayDelay: Duration) -> (initiator: GatedWireLink, target: GatedWireLink, targetToInitiator: Pipe) {
            let iniToTgt = Pipe()
            let tgtToIni = Pipe()
            return (
                GatedWireLink(outbound: iniToTgt, inbound: tgtToIni, oneWayDelay: oneWayDelay),
                GatedWireLink(outbound: tgtToIni, inbound: iniToTgt, oneWayDelay: oneWayDelay),
                tgtToIni
            )
        }

        func send(_ data: Data) async throws {
            try await outbound.enqueue(data, delay: oneWayDelay)
        }

        func receive() async throws -> Data? {
            await inbound.nextReady()
        }

        func close() async {
            await outbound.close()
            await inbound.close()
        }
    }

    // MARK: - 1. Inline FetchedTask CDB Decode & Wire ABI Parity

    @Test("Inline FetchedTask CDB packing, range/FUA decoding, and FetchBatch wire parity")
    func inlineFetchedTaskCDBDecodeAndWireParity() {
        let r10 = Self.makeRead10CDB(lba: 0xDEAD_BEEF, blocks: 0x1234, fua: true)
        let tR10 = FetchedTask(taskTag: 1, slotIndex: 0, direction: DextDirection.read, transferLength: 4096, cdb: r10, cdbLength: 10)
        #expect(tR10.opcode == 0x28)
        #expect(tR10.cdbFUA == true)
        #expect(tR10.cdb == r10)
        let r10Range = tR10.cdbRange(sixteenByte: false)
        #expect(r10Range.lba == 0xDEAD_BEEF)
        #expect(r10Range.blocks == 0x1234)

        let w10 = Self.makeWrite10CDB(lba: 0x0000_0042, blocks: 8, fua: false)
        let tW10 = FetchedTask(taskTag: 2, slotIndex: 1, direction: DextDirection.write, transferLength: 4096, cdb: w10, cdbLength: 10)
        #expect(tW10.opcode == 0x2A)
        #expect(tW10.cdbFUA == false)
        #expect(tW10.cdb == w10)
        let w10Range = tW10.cdbRange(sixteenByte: false)
        #expect(w10Range.lba == 0x42)
        #expect(w10Range.blocks == 8)

        let r16 = Self.makeRead16CDB(lba: 0x0123_4567_89AB_CDEF, blocks: 0x0001_2345, fua: true)
        let tR16 = FetchedTask(taskTag: 3, slotIndex: 2, direction: DextDirection.read, transferLength: 4096, cdb: r16, cdbLength: 16)
        #expect(tR16.opcode == 0x88)
        #expect(tR16.cdbFUA == true)
        #expect(tR16.cdb == r16)
        let r16Range = tR16.cdbRange(sixteenByte: true)
        #expect(r16Range.lba == 0x0123_4567_89AB_CDEF)
        #expect(r16Range.blocks == 0x0001_2345)

        let tur: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        let tTUR = FetchedTask(taskTag: 4, slotIndex: 3, direction: DextDirection.none, transferLength: 0, cdb: tur, cdbLength: 6)
        #expect(tTUR.opcode == 0x00)
        #expect(tTUR.cdbFUA == false)
        #expect(tTUR.cdb == tur)

        // Encode raw XVolumeFetchBatchOutput wire buffer and verify decodeFetchBatchOutput parity.
        let totalBytes = DextWireABI.fetchBatchHeaderBytes + 2 * DextWireABI.fetchBatchItemBytes
        var wire = Data(count: totalBytes)
        wire.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            func store<T>(_ value: T, at offset: Int) {
                var v = value
                withUnsafeBytes(of: &v) { src in
                    if let p = src.baseAddress {
                        base.advanced(by: offset).copyMemory(from: p, byteCount: src.count)
                    }
                }
            }
            store(UInt32(2), at: DextWireABI.fetchBatchCountOffset)
            // Item 0: READ(16)
            let b0 = DextWireABI.fetchBatchItemsOffset
            store(UInt64(9001), at: b0 + DextWireABI.fetchItemTaskTagOffset)
            store(UInt32(7), at: b0 + DextWireABI.fetchItemSlotIndexOffset)
            store(UInt32(1), at: b0 + DextWireABI.fetchItemTargetIDOffset)
            store(UInt32(2), at: b0 + DextWireABI.fetchItemLUNOffset)
            store(UInt32(DextDirection.read), at: b0 + DextWireABI.fetchItemDirectionOffset)
            store(UInt32(4096), at: b0 + DextWireABI.fetchItemTransferLengthOffset)
            store(UInt32(16), at: b0 + DextWireABI.fetchItemCDBLengthOffset)
            for i in 0 ..< 16 {
                store(r16[i], at: b0 + DextWireABI.fetchItemCDBOffset + i)
            }
            // Item 1: WRITE(10)
            let b1 = DextWireABI.fetchBatchItemsOffset + DextWireABI.fetchBatchItemBytes
            store(UInt64(9002), at: b1 + DextWireABI.fetchItemTaskTagOffset)
            store(UInt32(8), at: b1 + DextWireABI.fetchItemSlotIndexOffset)
            store(UInt32(0), at: b1 + DextWireABI.fetchItemTargetIDOffset)
            store(UInt32(0), at: b1 + DextWireABI.fetchItemLUNOffset)
            store(UInt32(DextDirection.write), at: b1 + DextWireABI.fetchItemDirectionOffset)
            store(UInt32(4096), at: b1 + DextWireABI.fetchItemTransferLengthOffset)
            store(UInt32(10), at: b1 + DextWireABI.fetchItemCDBLengthOffset)
            for i in 0 ..< 10 {
                store(w10[i], at: b1 + DextWireABI.fetchItemCDBOffset + i)
            }
        }

        let decoded = wire.withUnsafeBytes { raw in
            DextWireABI.decodeFetchBatchOutput(raw, maxCount: DextWireABI.batchMaxItems)
        }
        #expect(decoded.kr == KERN_SUCCESS)
        #expect(decoded.tasks.count == 2)
        #expect(decoded.tasks[0].taskTag == 9001)
        #expect(decoded.tasks[0].slotIndex == 7)
        #expect(decoded.tasks[0].cdbFUA == true)
        #expect(decoded.tasks[0].cdbRange(sixteenByte: true) == (0x0123_4567_89AB_CDEF, 0x0001_2345))
        #expect(decoded.tasks[1].taskTag == 9002)
        #expect(decoded.tasks[1].cdbFUA == false)
        #expect(decoded.tasks[1].cdbRange(sixteenByte: false) == (0x42, 8))
    }

    // MARK: - 2. Dynamic BDP Lookahead Scaling & High-RTT Throughput

    @Test("Dynamic BDP lookahead keeps short streams at depth=4 and boosts hot streams (>3 MiB) to 8/12")
    func dynamicBDPLookaheadScalingAndHighRTTThroughput() async throws {
        // Part A: Unit proof of threshold invariants on SequentialReadAheadCache.
        let cache = SequentialReadAheadCache(windowBytes: 256 * 1024, maxWindows: 32)
        let blockSize = 4096
        let lunCap: UInt64 = 64 * 1024 * 1024

        // Simulate 5 MiB of sequential 4 KiB reads across windows so we cover
        // both the < 2 MiB default-depth region and the >= 3 MiB hot-stream BDP region.
        var depthBelow2MiB = 0
        var depthAbove3MiB = 0
        var winOff: UInt64 = 0
        var winIdx = 0
        while winOff < 5 * 1024 * 1024 {
            let plan = cache.planRead(
                offset: winOff,
                length: 4096,
                membersCount: 1,
                blockSize: blockSize,
                lunByteCapacity: lunCap,
                currentGeneration: 1,
                currentEpoch: 1,
                maxTransferBytes: 256 * 1024
            )
            let fillLen = max(4096, plan.fetchLength)
            if fillLen > 4096 {
                _ = cache.store(
                    offset: winOff,
                    data: Data(repeating: UInt8(winIdx & 0xFF), count: fillLen),
                    expectedMutationToken: plan.expectedMutationToken,
                    generation: 1,
                    epoch: 1,
                    markLookaheadTriggered: false,
                    demandBytes: 4096
                )
            }
            // Read the remaining 4 KiB blocks in this window to accumulate sequential hits.
            var cursor = winOff + 4096
            let winEnd = winOff + UInt64(fillLen)
            while cursor < winEnd {
                if let hit = cache.lookupWithHorizon(
                    offset: cursor,
                    length: 4096,
                    currentGeneration: 1,
                    currentEpoch: 1
                ), hit.recommendedLookaheadDepth > 0 {
                    if cursor < 2 * 1024 * 1024 {
                        depthBelow2MiB = max(depthBelow2MiB, hit.recommendedLookaheadDepth)
                    } else if cursor >= 3 * 1024 * 1024 + 128 * 1024 {
                        depthAbove3MiB = max(depthAbove3MiB, hit.recommendedLookaheadDepth)
                    }
                }
                cursor += 4096
            }
            winOff = winEnd
            winIdx += 1
        }

        #expect(depthBelow2MiB == 4, "Short/cold streams (< 2 MiB) MUST stay capped at default depth 4 (got \(depthBelow2MiB))")
        #expect(depthAbove3MiB == 8, "Proven hot stream (>= 3 MiB, >= 95% hit rate) must scale BDP depth to 8 (got \(depthAbove3MiB))")

        // Now measure high-RTT (>= 4 ms EWMA) scaling past 4 MiB -> depth == 12!
        var depthHighRTT = 0
        for _ in 0 ..< 6 {
            let plan = cache.planRead(
                offset: winOff,
                length: 4096,
                membersCount: 1,
                blockSize: blockSize,
                lunByteCapacity: lunCap,
                currentGeneration: 1,
                currentEpoch: 1,
                maxTransferBytes: 256 * 1024,
                registerInFlight: true
            )
            let fillLen = max(4096, plan.fetchLength)
            try await Task.sleep(for: .milliseconds(5))
            if let wid = plan.inFlightWindowID {
                _ = cache.completeInFlightWindow(
                    id: wid,
                    data: Data(repeating: 0x77, count: fillLen),
                    generation: 1,
                    markLookaheadTriggered: false
                )
            }
            var cursor = winOff + 4096
            let winEnd = winOff + UInt64(fillLen)
            while cursor < winEnd {
                if let hit = cache.lookupWithHorizon(
                    offset: cursor,
                    length: 4096,
                    currentGeneration: 1,
                    currentEpoch: 1
                ), hit.recommendedLookaheadDepth > 0 {
                    depthHighRTT = max(depthHighRTT, hit.recommendedLookaheadDepth)
                }
                cursor += 4096
            }
            winOff = winEnd
        }
        #expect(cache.ewmaWindowRttNanoseconds >= 4_000_000)
        #expect(depthHighRTT == 12, "High-RTT (>= 4 ms) hot stream (>= 4 MiB) must scale BDP depth to 12 (got \(depthHighRTT))")

        // Part B: End-to-end 5 MiB sequential read through DextBridge under 4 ms wire RTT.
        func measureHighRTTStream(prefetchDepth: Int) async throws -> (mbps: Double, hitRate: Double, prefetches: UInt64, ewmaRttMs: Double) {
            let totalBlocks = 1280 // 5 MiB (20 x 256 KiB windows)
            let iqn = "iqn.2026-12.io.wangan.xvolume:bdp-rtt-\(prefetchDepth)"
            let disk = RAMDisk(blockSize: 4096, capacityBlocks: 2048)
            for lba in 0 ..< UInt64(totalBlocks) {
                await disk.write(lba: lba, data: Data(repeating: UInt8(lba & 0xFF), count: 4096))
            }
            let bgTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
            let core = DaemonCore(initiatorName: "iqn.2026-12.io.wangan.xvolume:bdp-init-\(prefetchDepth)") { _, _, _ in
                let (ini, tgt, _) = GatedWireLink.pair(oneWayDelay: .milliseconds(2)) // 4 ms RTT
                var cfg = MockTargetConfig()
                cfg.targetName = iqn
                let target = MockTarget(config: cfg, disk: disk, transport: tgt)
                let t = Task { await target.run() }
                bgTasks.withLock { $0.append(t) }
                return ini
            }
            let handle = try await core.login(host: "mock", port: 3260, targetIQN: iqn, lun: 0)
            defer {
                Task {
                    try? await core.logout(handle)
                    for t in bgTasks.withLock({ $0 }) { t.cancel() }
                }
            }

            let transport = PerfDextTransport()
            let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: prefetchDepth, taskTimeout: .seconds(10))
            let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
            let pubDeadline = ContinuousClock.now + .seconds(3)
            while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
                try await Task.sleep(for: .milliseconds(2))
            }

            let t0 = DispatchTime.now().uptimeNanoseconds
            // Submit in 16-block (64 KiB) strided/contiguous batches to reflect real I/O stream consumption.
            var lba: UInt64 = 0
            while lba < UInt64(totalBlocks) {
                let batchEnd = min(UInt64(totalBlocks), lba + 16)
                var tasks: [FetchedTask] = []
                tasks.reserveCapacity(16)
                for cur in lba ..< batchEnd {
                    let slot = cur % 64
                    tasks.append(FetchedTask(
                        taskTag: 200_000 + cur,
                        slotIndex: slot,
                        direction: DextDirection.read,
                        transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: cur, blocks: 1),
                        cdbLength: 16
                    ))
                }
                transport.enqueue(tasks)
                for cur in lba ..< batchEnd {
                    await transport.waitForCompletion(tag: 200_000 + cur)
                }
                for cur in lba ..< batchEnd {
                    #expect(transport.completedRecord(for: 200_000 + cur)?.status == 0x00)
                    #expect(transport.readSlot(cur % 64, length: 1)[0] == UInt8(cur & 0xFF))
                }
                lba = batchEnd
            }
            let dtSec = max(1e-6, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
            let stats = bridge.readAheadStats
            let totalLookups = max(1, stats.hits + stats.misses)
            let hitRate = Double(stats.hits) / Double(totalLookups)
            pumpTask.cancel()
            _ = await pumpTask.value
            return (5.0 / dtSec, hitRate, stats.prefetchesIssued, 0)
        }

        let syncRes = try await measureHighRTTStream(prefetchDepth: 0)
        let bdpRes = try await measureHighRTTStream(prefetchDepth: 4)
        print(String(
            format: "[DextBridgePerfBench HighRTT 4ms 5MiB] depth=0: %.1f MB/s -> dynamic BDP(base=4): %.1f MB/s (%.2fx speedup, hitRate=%.1f%%, prefetches=%llu)",
            syncRes.mbps, bdpRes.mbps, bdpRes.mbps / max(0.1, syncRes.mbps), bdpRes.hitRate * 100.0, bdpRes.prefetches
        ))
        #expect(bdpRes.hitRate >= 0.95)
        #expect(bdpRes.prefetches >= 16)
        #expect(bdpRes.mbps > syncRes.mbps * 2.0,
                "Dynamic BDP pipelined read-ahead must deliver >2x speedup over synchronous reads under 4 ms RTT")
    }

    // MARK: - 3. Out-of-Order IOBreaker Sub-Page Cache Hits Preserve Stream Heat

    @Test("Out-of-order IOBreaker cache hits preserve sequential stream heat without resetting lookahead")
    func outOfOrderIOBreakerCacheHitsPreserveStreamHeat() {
        let cache = SequentialReadAheadCache(windowBytes: 256 * 1024, maxWindows: 32)
        let blockSize = 4096
        let lunCap: UInt64 = 32 * 1024 * 1024

        // Prime a 256 KiB window at offset 0.
        let p0 = cache.planRead(
            offset: 0,
            length: 4096,
            membersCount: 1,
            blockSize: blockSize,
            lunByteCapacity: lunCap,
            currentGeneration: 1,
            currentEpoch: 1,
            maxTransferBytes: 256 * 1024
        )
        _ = cache.store(
            offset: 0,
            data: Data(repeating: 0xAA, count: 256 * 1024),
            expectedMutationToken: p0.expectedMutationToken,
            generation: 1,
            epoch: 1,
            markLookaheadTriggered: false,
            demandBytes: 4096
        )

        // Deliver macOS 27.2 IOBreaker 4-wave pattern:
        // Wave 0: +16K, +32K, +48K, ..., +128K (stride 16 KiB)
        // Wave 1: +4K, +20K, +36K, ... (out-of-order sub-pages strictly behind +128K!)
        // Wave 2: +8K, +24K, ...
        // Wave 3: +12K, +28K, ..., +140K (crosses midpoint -> triggers lookahead)
        for page in 1 ..< 8 {
            let off = UInt64(page * 16_384)
            let hit = cache.lookupWithHorizon(offset: off, length: 4096, currentGeneration: 1, currentEpoch: 1)
            #expect(hit != nil)
        }
        // Wave 1 (+4K behind current cursor +128K) must fold into existing stream rather than resetting cursor!
        for page in 0 ..< 8 {
            let off = UInt64(page * 16_384 + 4096)
            let hit = cache.lookupWithHorizon(offset: off, length: 4096, currentGeneration: 1, currentEpoch: 1)
            #expect(hit != nil)
        }
        // Now cross midpoint at +128K and verify lookahead depth was NOT reset back to 1.
        let midHit = cache.lookupWithHorizon(offset: 128 * 1024, length: 4096, currentGeneration: 1, currentEpoch: 1)
        #expect(midHit != nil)
        #expect(midHit?.triggerLookaheadAfter == 256 * 1024)
        #expect((midHit?.recommendedLookaheadDepth ?? 0) >= 4,
                "Out-of-order sub-page IOBreaker hits must preserve ramped lookahead depth (got \(midHit?.recommendedLookaheadDepth ?? 0))")
    }

    // MARK: - 4. Zero-Task DirectWaiterSink Batched In-Flight Completion

    @Test("DirectWaiterSink completes leader + 15 strided in-flight waiters in <= 2 fused completeBatch IPCs")
    func directWaiterBatchedInFlightCompletionAndFusedIPC() async throws {
        let iqn = "iqn.2026-12.io.wangan.xvolume:direct-waiter-batch"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        for lba in 0 ..< UInt64(128) {
            await disk.write(lba: lba, data: Data(repeating: UInt8((lba &+ 17) & 0xFF), count: 4096))
        }

        let pipeBox = OSAllocatedUnfairLock<GatedWireLink.Pipe?>(initialState: nil)
        let bgTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-12.io.wangan.xvolume:dw-init") { _, _, _ in
            let (ini, tgt, tgtToIni) = GatedWireLink.pair(oneWayDelay: .milliseconds(2))
            pipeBox.withLock { $0 = tgtToIni }
            var cfg = MockTargetConfig()
            cfg.targetName = iqn
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            bgTasks.withLock { $0.append(t) }
            return ini
        }
        let handle = try await core.login(host: "mock", port: 3260, targetIQN: iqn, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in bgTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = PerfDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 4, taskTimeout: .seconds(5))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDeadline = ContinuousClock.now + .seconds(3)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Pause target->initiator responses so the 256 KiB window stays in flight while all 16 tasks attach.
        let pipe = try #require(pipeBox.withLock { $0 })
        await pipe.setPaused(true)
        transport.resetCounters()
        let readsBefore = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount

        // Submit 16 strided 16 KiB page-starts (+0K, +16K, ..., +240K) in ONE batch!
        var tasks: [FetchedTask] = []
        for i in 0 ..< 16 {
            let lba = UInt64(i * 4) // 16 KiB stride on 4 KiB blocks
            tasks.append(FetchedTask(
                taskTag: 300_000 + UInt64(i),
                slotIndex: UInt64(i),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                cdbLength: 16
            ))
        }
        transport.enqueue(tasks)

        // Wait until the target has queued the single 256 KiB READ response on the paused pipe
        // and all 15 sibling tasks have attached as direct waiters.
        await pipe.waitForQueuedData()
        let attachDeadline = ContinuousClock.now + .seconds(2)
        while bridge.readAheadStats.inFlightDeduplications < 15 && ContinuousClock.now < attachDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(bridge.readAheadStats.inFlightDeduplications == 15,
                "All 15 sibling strided tasks must attach to the single in-flight 256 KiB window")

        // Unpause the wire: leader + all 15 direct waiters complete together in ONE fused completeBatch!
        await pipe.setPaused(false)
        let doneDeadline = ContinuousClock.now + .seconds(3)
        while transport.completedCount() < 16 && ContinuousClock.now < doneDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }

        let counters = transport.counters()
        let readsAfter = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        #expect(transport.completedCount() == 16)
        for i in 0 ..< 16 {
            let tag = 300_000 + UInt64(i)
            let lba = UInt64(i * 4)
            #expect(transport.completionCount(for: tag) == 1)
            #expect(transport.completedRecord(for: tag)?.status == 0x00)
            #expect(transport.readSlot(UInt64(i), length: 4096) == Data(repeating: UInt8((lba &+ 17) & 0xFF), count: 4096))
        }
        #expect(counters.singleComplete == 0)
        #expect(counters.completeBatch <= 2,
                "Leader + 15 direct waiters must fuse into <= 2 completeBatch IPCs (got \(counters.completeBatch))")
        #expect(counters.maxCompleteBatchSize >= 15,
                "Fused direct-waiter batch must carry >= 15 completions in one IPC (got \(counters.maxCompleteBatchSize))")
        #expect(counters.copyMulti >= 1, "Batched completion must use copyMultiToSlots under one arena lease")
        // Note: background lookahead may also complete 1..4 prefetch reads after unpause,
        // while the 16 demand tasks themselves issued exactly 1 demand window read (15 dedups).
        #expect(readsAfter - readsBefore <= 5)

        pumpTask.cancel()
        _ = await pumpTask.value
    }

    // MARK: - 5. DirectWaiterSink Adversarial Fallback Ordering, Graceful Drain & Cancel Safety

    @Test("DirectWaiterSink preserves WAR ordering on overlapping write abort, graceful drain, and cancel")
    func directWaiterAdversarialFallbackOrderingAndWindDownSafety() async throws {
        // Subtest A: Overlapping FUA write aborts in-flight window -> direct waiters fall back preserving strict WAR!
        do {
            let iqn = "iqn.2026-12.io.wangan.xvolume:dw-war-fallback"
            let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
            for lba in 0 ..< UInt64(128) {
                await disk.write(lba: lba, data: Data(repeating: 0x33, count: 4096))
            }
            let pipeBox = OSAllocatedUnfairLock<GatedWireLink.Pipe?>(initialState: nil)
            let bgTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
            let core = DaemonCore(initiatorName: "iqn.2026-12.io.wangan.xvolume:dw-war-init") { _, _, _ in
                let (ini, tgt, tgtToIni) = GatedWireLink.pair(oneWayDelay: .milliseconds(1))
                pipeBox.withLock { $0 = tgtToIni }
                var cfg = MockTargetConfig()
                cfg.targetName = iqn
                let target = MockTarget(config: cfg, disk: disk, transport: tgt)
                let t = Task { await target.run() }
                bgTasks.withLock { $0.append(t) }
                return ini
            }
            let handle = try await core.login(host: "mock", port: 3260, targetIQN: iqn, lun: 0)
            defer {
                Task {
                    try? await core.logout(handle)
                    for t in bgTasks.withLock({ $0 }) { t.cancel() }
                }
            }

            let transport = PerfDextTransport()
            let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
            let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
            let pubDeadline = ContinuousClock.now + .seconds(3)
            while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
                try await Task.sleep(for: .milliseconds(2))
            }

            let pipe = try #require(pipeBox.withLock { $0 })
            await pipe.setPaused(true)

            // Batch 1: 8 strided reads at LBA 0, 4, 8, 12, 16, 20, 24, 28 (slots 0..7).
            var readTasks: [FetchedTask] = []
            for i in 0 ..< 8 {
                readTasks.append(FetchedTask(
                    taskTag: 400_000 + UInt64(i),
                    slotIndex: UInt64(i),
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: UInt64(i * 4), blocks: 1),
                    cdbLength: 16
                ))
            }
            transport.enqueue(readTasks)
            await pipe.waitForQueuedData()
            let attachDl = ContinuousClock.now + .seconds(2)
            while bridge.readAheadStats.inFlightDeduplications < 7 && ContinuousClock.now < attachDl {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(bridge.readAheadStats.inFlightDeduplications == 7)

            // Batch 2 (while window is STILL in flight!): overlapping FUA WRITE to LBA 8 (0xEE)
            // followed immediately by a post-write READ to LBA 8!
            transport.writeSlot(20, data: Data(repeating: 0xEE, count: 4096))
            transport.enqueue([
                FetchedTask(
                    taskTag: 400_100,
                    slotIndex: 20,
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: 8, blocks: 1, fua: true),
                    cdbLength: 16
                ),
                FetchedTask(
                    taskTag: 400_101,
                    slotIndex: 21,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: 8, blocks: 1),
                    cdbLength: 16
                ),
            ])

            // Give pump a moment to process Batch 2 (beginMutation aborts in-flight window & queues write behind waiter's OrderingGate ticket).
            try await Task.sleep(for: .milliseconds(15))
            await pipe.setPaused(false)

            let allDone = ContinuousClock.now + .seconds(4)
            while transport.completedCount() < 10 && ContinuousClock.now < allDone {
                try await Task.sleep(for: .milliseconds(2))
            }

            #expect(transport.completedCount() == 10)
            for tag in [400_000, 400_001, 400_002, 400_003, 400_004, 400_005, 400_006, 400_007, 400_100, 400_101] as [UInt64] {
                #expect(transport.completionCount(for: tag) == 1, "Tag \(tag) must complete exactly once")
                #expect(transport.completedRecord(for: tag)?.status == 0x00)
            }
            // Pre-write direct waiter at LBA 8 (slot 2) MUST observe pre-write 0x33 (strict WAR!).
            #expect(transport.readSlot(2, length: 4096) == Data(repeating: 0x33, count: 4096),
                    "Fallback direct waiter submitted before WRITE must observe pre-write bytes (WAR)")
            // Post-write read at LBA 8 (slot 21) MUST observe post-write 0xEE (strict RAW!).
            #expect(transport.readSlot(21, length: 4096) == Data(repeating: 0xEE, count: 4096),
                    "Read submitted after WRITE must observe post-write bytes (RAW)")

            pumpTask.cancel()
            _ = await pumpTask.value
        }

        // Subtest B: Graceful drain & immediate cancel with attached direct waiters.
        for graceful in [true, false] {
            let iqn = "iqn.2026-12.io.wangan.xvolume:dw-winddown-\(graceful)"
            let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
            for lba in 0 ..< UInt64(128) {
                await disk.write(lba: lba, data: Data(repeating: 0x5A, count: 4096))
            }
            let pipeBox = OSAllocatedUnfairLock<GatedWireLink.Pipe?>(initialState: nil)
            let bgTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
            let core = DaemonCore(initiatorName: "iqn.2026-12.io.wangan.xvolume:dw-wd-\(graceful)") { _, _, _ in
                let (ini, tgt, tgtToIni) = GatedWireLink.pair(oneWayDelay: .milliseconds(1))
                pipeBox.withLock { $0 = tgtToIni }
                var cfg = MockTargetConfig()
                cfg.targetName = iqn
                let target = MockTarget(config: cfg, disk: disk, transport: tgt)
                let t = Task { await target.run() }
                bgTasks.withLock { $0.append(t) }
                return ini
            }
            let handle = try await core.login(host: "mock", port: 3260, targetIQN: iqn, lun: 0)
            defer {
                Task {
                    try? await core.logout(handle)
                    for t in bgTasks.withLock({ $0 }) { t.cancel() }
                }
            }

            let transport = PerfDextTransport()
            let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
            let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
            let pubDeadline = ContinuousClock.now + .seconds(3)
            while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
                try await Task.sleep(for: .milliseconds(2))
            }

            let pipe = try #require(pipeBox.withLock { $0 })
            await pipe.setPaused(true)

            var tasks: [FetchedTask] = []
            for i in 0 ..< 8 {
                tasks.append(FetchedTask(
                    taskTag: 500_000 + UInt64(i),
                    slotIndex: UInt64(i),
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: UInt64(i * 4), blocks: 1),
                    cdbLength: 16
                ))
            }
            transport.enqueue(tasks)
            await pipe.waitForQueuedData()
            let attachDl = ContinuousClock.now + .seconds(2)
            while bridge.readAheadStats.inFlightDeduplications < 7 && ContinuousClock.now < attachDl {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(bridge.readAheadStats.inFlightDeduplications == 7)

            if graceful {
                await bridge.requestGracefulDrain()
                try await Task.sleep(for: .milliseconds(10))
                await pipe.setPaused(false)
                _ = await pumpTask.value
                #expect(transport.completedCount() == 8)
                for i in 0 ..< 8 {
                    let tag = 500_000 + UInt64(i)
                    #expect(transport.completionCount(for: tag) == 1)
                    #expect(transport.completedRecord(for: tag)?.status == 0x00)
                    #expect(transport.readSlot(UInt64(i), length: 4096) == Data(repeating: 0x5A, count: 4096))
                }
            } else {
                // Immediate cancel while pipe stays paused: pump MUST exit promptly and fail every parked waiter once.
                pumpTask.cancel()
                _ = await pumpTask.value
                await pipe.setPaused(false)
                #expect(transport.completedCount() == 8)
                for i in 0 ..< 8 {
                    let tag = 500_000 + UInt64(i)
                    #expect(transport.completionCount(for: tag) == 1)
                    #expect(transport.completedRecord(for: tag)?.status == 0x02)
                }
            }
        }
    }

    // MARK: - 6. Chunked DextWriteBackCoalescer Zero-Copy Bridging, WAW & Micro-Benchmark

    @Test("Chunked DextWriteBackCoalescer bridges 4-wave IOBreaker writes, cross-chunk WAW, and expiry accurately")
    func chunkedWriteBackCoalescerBridgingWAWAndBenchmark() {
        var wb = DextWriteBackCoalescer(config: DextWriteBackCoalescer.Config(
            maxCoalesceBytes: 256 * 1024,
            flushTargetBytes: 256 * 1024,
            extentIdleFlushAge: .milliseconds(4),
            maxExtentAge: .milliseconds(15)
        ))
        let t0 = ContinuousClock.now

        // Simulate 4-wave macOS 27.2 IOBreaker writing 32 pages (512 KiB = 2 x 256 KiB chunks)
        // plus 1 extra page (16 KiB) -> total 528 KiB bridged into ONE extent before flushing!
        var reference = [UInt8](repeating: 0, count: 33 * 16_384)
        var tag: UInt64 = 1
        for wave in 0 ..< 4 {
            for page in 0 ..< 33 {
                let off = page * 16_384 + wave * 4096
                let byteVal = UInt8(((page &* 7) &+ wave &+ 1) & 0xFF)
                let payload = Data(repeating: byteVal, count: 4096)
                for b in 0 ..< 4096 { reference[off + b] = byteVal }
                let staged = payload.withUnsafeBytes { raw in
                    wb.stageRawTrackingFull(
                        offset: UInt64(off),
                        bytes: raw,
                        taskTag: tag,
                        targetID: 0,
                        lun: 0,
                        epoch: 1,
                        blockSize: 4096,
                        now: t0,
                        frontendReceivedNanos: 1000
                    )
                }
                #expect(staged.staged)
                tag &+= 1
            }
        }
        #expect(wb.stagedExtentCount == 1)
        #expect(wb.bufferedBytes == 33 * 16_384)

        // Apply a WAW overwrite spanning right across the 256 KiB chunk boundary (252 KiB ..< 260 KiB)!
        let crossBoundaryOff = 252 * 1024
        let overwrite = Data((0 ..< 8192).map { UInt8(($0 &+ 0xA0) & 0xFF) })
        for i in 0 ..< 8192 { reference[crossBoundaryOff + i] = overwrite[i] }
        let waw = wb.stageTrackingFull(
            offset: UInt64(crossBoundaryOff),
            payload: overwrite,
            taskTag: 99_999,
            targetID: 0,
            lun: 0,
            epoch: 1,
            blockSize: 4096,
            now: t0.advanced(by: .milliseconds(1)),
            frontendReceivedNanos: 2000
        )
        #expect(waw.staged)
        #expect(waw.reachedTarget)
        #expect(wb.bufferedBytes == 33 * 16_384)

        // Peel full 256 KiB chunks zero-copy!
        let fullUnits = wb.takeFullExtents()
        #expect(fullUnits.count == 2)
        #expect(fullUnits[0].startOffset == 0)
        #expect(fullUnits[0].data.count == 256 * 1024)
        #expect(fullUnits[1].startOffset == 256 * 1024)
        #expect(fullUnits[1].data.count == 256 * 1024)
        #expect(wb.bufferedBytes == 16_384)

        // Check O(1) earliestExpiryDeadline skip before idle expiry, then flush after expiry!
        #expect(wb.takeExpiredOrOverflowExtents(now: t0.advanced(by: .milliseconds(2)), allowOverflowEviction: true).isEmpty)
        let expired = wb.takeExpiredOrOverflowExtents(now: t0.advanced(by: .milliseconds(6)), allowOverflowEviction: true)
        #expect(expired.count == 1)
        #expect(expired[0].startOffset == 512 * 1024)
        #expect(expired[0].data.count == 16_384)
        #expect(wb.isEmpty)

        // Reassemble all 3 flushed units and verify 100% byte-for-byte parity with reference!
        var assembled = Data()
        assembled.append(fullUnits[0].data)
        assembled.append(fullUnits[1].data)
        assembled.append(expired[0].data)
        #expect(assembled == Data(reference))

        // Throughput micro-benchmark: stage + flush 64 MiB (16,384 x 4 KiB) in 4-wave IOBreaker order.
        var benchWB = DextWriteBackCoalescer()
        let chunk4K = Data(repeating: 0x5C, count: 4096)
        let benchStart = DispatchTime.now().uptimeNanoseconds
        let now = ContinuousClock.now
        var flushedBytes = 0
        var benchTag: UInt64 = 1
        chunk4K.withUnsafeBytes { raw in
            for block256K in 0 ..< 256 { // 256 x 256 KiB = 64 MiB
                let baseOff = UInt64(block256K * 256 * 1024)
                for wave in 0 ..< 4 {
                    for page in 0 ..< 16 {
                        let res = benchWB.stageRawTrackingFull(
                            offset: baseOff + UInt64(page * 16_384 + wave * 4096),
                            bytes: raw,
                            taskTag: benchTag,
                            targetID: 0,
                            lun: 0,
                            epoch: 1,
                            blockSize: 4096,
                            now: now,
                            frontendReceivedNanos: 1
                        )
                        benchTag &+= 1
                        if res.reachedTarget {
                            for u in benchWB.takeFullExtents() {
                                flushedBytes += u.data.count
                            }
                        }
                    }
                }
            }
        }
        for u in benchWB.drainAll() { flushedBytes += u.data.count }
        let dtSec = max(1e-6, Double(DispatchTime.now().uptimeNanoseconds - benchStart) / 1_000_000_000.0)
        let mibPerSec = (Double(flushedBytes) / (1024.0 * 1024.0)) / dtSec
        print(String(format: "[DextBridgePerfBench WBCoalescer] 64 MiB 4-wave IOBreaker: %.1f MiB/s (%.2f ms)", mibPerSec, dtSec * 1000.0))
        #expect(flushedBytes == 64 * 1024 * 1024)
    }

    // MARK: - 7. RangeMutationRing Wrap-Around & Batched Invalidation

    @Test("RangeMutationRing wrap-around fails closed past 256 mutations and invalidateByteRanges coalesces")
    func rangeMutationRingWrapAroundAndFailClosedCoherence() {
        let cache = SequentialReadAheadCache(windowBytes: 256 * 1024, maxWindows: 16)
        let plan = cache.planRead(
            offset: 0,
            length: 4096,
            membersCount: 1,
            blockSize: 4096,
            lunByteCapacity: 64 * 1024 * 1024,
            currentGeneration: 1,
            currentEpoch: 1,
            maxTransferBytes: 256 * 1024
        )
        // Fire 300 disjoint mutations far away from offset 0 (wrapping the 256-slot ring).
        for i in 0 ..< 300 {
            cache.invalidateByteRange(offset: UInt64((1000 + i) * 4096), length: 4096)
        }
        // Token older than evictedRangeSeqWatermark MUST fail closed.
        let storedStale = cache.store(
            offset: 0,
            data: Data(repeating: 0x11, count: max(4096, plan.fetchLength)),
            expectedMutationToken: plan.expectedMutationToken,
            generation: 1,
            epoch: 1
        )
        #expect(!storedStale, "Plan token evicted from 256-entry RangeMutationRing must fail closed")

        // Fresh plan after ring wrap succeeds when only recent disjoint ranges mutate.
        let freshPlan = cache.planRead(
            offset: 0,
            length: 4096,
            membersCount: 1,
            blockSize: 4096,
            lunByteCapacity: 64 * 1024 * 1024,
            currentGeneration: 1,
            currentEpoch: 1,
            maxTransferBytes: 256 * 1024
        )
        cache.invalidateByteRanges([
            (10 * 1024 * 1024) ..< (10 * 1024 * 1024 + 4096),
            (10 * 1024 * 1024 + 4096) ..< (10 * 1024 * 1024 + 8192),
        ])
        let storedFresh = cache.store(
            offset: 0,
            data: Data(repeating: 0x22, count: max(4096, freshPlan.fetchLength)),
            expectedMutationToken: freshPlan.expectedMutationToken,
            generation: 1,
            epoch: 1
        )
        #expect(storedFresh, "Fresh plan with only recent disjoint batched mutations must store cleanly")
        #expect(cache.lookup(offset: 0, length: 4096, currentGeneration: 1, currentEpoch: 1) != nil)

        // Batched invalidation overlapping offset 0 must evict the cached window.
        cache.invalidateByteRanges([0 ..< 4096, 4096 ..< 8192])
        #expect(cache.lookup(offset: 0, length: 4096, currentGeneration: 1, currentEpoch: 1) == nil)
    }

    // MARK: - 8. IOTelemetryRecorder Batched Repeated-Histogram Parity & Throughput Benchmark

    @Test("IOTelemetryRecorder repeated-histogram batches match per-item recording identically across ring/reservoir wraps")
    func telemetryBatchedHistogramParityAndThroughputBenchmark() {
        for batchCount in [1, 32, 64, 100, 4200] {
            let perItem = IOTelemetryRecorder()
            let batched = IOTelemetryRecorder()

            let recv: UInt64 = 10_000_000
            let reply: UInt64 = 10_042_000 // 42 us
            let items: [(taskTag: UInt64, offset: UInt64, length: Int)] = (0 ..< batchCount).map { i in
                (taskTag: UInt64(i + 1), offset: UInt64(i * 4096), length: (i % 17 == 0) ? 8192 : 4096)
            }

            for (idx, it) in items.enumerated() {
                perItem.recordCacheLookup(hit: true)
                perItem.recordReadRequest(bytes: it.length)
                perItem.recordRequestTrace(
                    IORequestTrace(
                        requestID: it.taskTag,
                        entrySequence: UInt64(idx + 1),
                        connectionGeneration: 7,
                        kind: .read,
                        byteOffset: it.offset,
                        byteLength: it.length,
                        fua: false,
                        frontendReceivedNanos: recv,
                        schedulerAdmittedNanos: reply,
                        transportDispatchedNanos: reply,
                        backendCompletedNanos: reply,
                        frontendRepliedNanos: reply
                    ),
                    updateDistributions: true
                )
            }

            batched.recordReadAheadCacheHitMapped(
                items,
                firstEntrySequence: 1,
                connectionGeneration: 7,
                frontendReceivedNanos: recv,
                repliedNanos: reply,
                project: { $0 }
            )

            #expect(perItem.liveCounters(sampledAtUptimeNanos: 1) == batched.liveCounters(sampledAtUptimeNanos: 1),
                    "Live counters diverged for batchCount=\(batchCount)")
            #expect(perItem.recentRequestTraces() == batched.recentRequestTraces(),
                    "Recent traces diverged for batchCount=\(batchCount)")

            let snapPer = perItem.snapshot(sessionID: "s", targetIQN: "t", lun: 0, schedulerPolicy: "p", connectionGeneration: 7, writeThroughEnabled: false)
            let snapBatch = batched.snapshot(sessionID: "s", targetIQN: "t", lun: 0, schedulerPolicy: "p", connectionGeneration: 7, writeThroughEnabled: false)
            #expect(snapPer.readRequestSizes == snapBatch.readRequestSizes)
            #expect(snapPer.requestReadLatencyMs == snapBatch.requestReadLatencyMs)
            #expect(snapPer.cacheAndRMW == snapBatch.cacheAndRMW)
        }

        // Throughput micro-benchmark: 65,536 4 KiB read hits (256 MiB equivalent) in batches of 32.
        let benchRec = IOTelemetryRecorder()
        let batch32: [(taskTag: UInt64, offset: UInt64, length: Int)] = (0 ..< 32).map { i in
            (taskTag: UInt64(i + 1), offset: UInt64(i * 4096), length: 4096)
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        var seq: UInt64 = 1
        for _ in 0 ..< 2048 { // 2048 * 32 = 65,536 events
            benchRec.recordReadAheadCacheHitMapped(
                batch32,
                firstEntrySequence: seq,
                connectionGeneration: 1,
                frontendReceivedNanos: 1_000_000,
                repliedNanos: 1_005_000,
                project: { $0 }
            )
            seq &+= 32
        }
        let dtMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let opsPerSec = 65_536.0 / max(1e-6, dtMs / 1000.0)
        print(String(format: "[DextBridgePerfBench Telemetry] 65,536 4K hits (32-item batches): %.2f ms (%.2f M ops/s)", dtMs, opsPerSec / 1_000_000.0))
        let c = benchRec.liveCounters()
        #expect(c.readOps == 65_536)
        #expect(c.cacheHitCount == 65_536)
        #expect(c.readBytes == 256 * 1024 * 1024)
    }
}
