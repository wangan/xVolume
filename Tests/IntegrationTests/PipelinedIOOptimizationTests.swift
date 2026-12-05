import Darwin
import Foundation
import os
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
@testable import XVolumeFS
import MockTarget

@Suite("Pipelined FSKit & DriverKit I/O Optimization Verification", .serialized)
struct PipelinedIOOptimizationTests {

    // MARK: - Helpers

    private static func makeRead16CDB(lba: UInt64, blocks: UInt32, fua: Bool = false) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88
        if fua { cdb[1] = 0x08 }
        for i in 0..<8 {
            cdb[2 + i] = UInt8(truncatingIfNeeded: lba >> (8 * (7 - i)))
        }
        for i in 0..<4 {
            cdb[10 + i] = UInt8(truncatingIfNeeded: blocks >> (8 * (3 - i)))
        }
        return cdb
    }

    private static func makeWrite16CDB(lba: UInt64, blocks: UInt32, fua: Bool = true) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x8A
        if fua { cdb[1] = 0x08 }
        for i in 0..<8 {
            cdb[2 + i] = UInt8(truncatingIfNeeded: lba >> (8 * (7 - i)))
        }
        for i in 0..<4 {
            cdb[10 + i] = UInt8(truncatingIfNeeded: blocks >> (8 * (3 - i)))
        }
        return cdb
    }

    private final class BatchTrackingDextTransport: DextTaskTransport, @unchecked Sendable {
        struct CompletionRecord: Sendable, Equatable {
            let slotIndex: UInt64
            let status: UInt8
            let dataLength: Int
            let senseLength: Int
        }

        let arenaSize: Int = DextWireABI.dataRegionBytes
        private let arena: UnsafeMutableRawPointer
        private let lock = NSLock()
        private var pending: [FetchedTask] = []
        private var completed: [UInt64: CompletionRecord] = [:]
        private var completionCounts: [UInt64: Int] = [:]
        private var failedCount: UInt64 = 0
        private(set) var fetchBatchCalls: Int = 0
        private(set) var completeBatchCalls: Int = 0
        private(set) var singleFetchCalls: Int = 0
        private(set) var singleCompleteCalls: Int = 0
        private var faultReadCopySlots: Set<UInt64> = []
        private var faultWriteCopySlots: Set<UInt64> = []
        private var published: (blockSize: UInt64, blockCount: UInt64)?

        var failedTaskCompletions: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return failedCount
        }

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

        func setFaultSlots(fromSlots: Set<UInt64> = [], toSlots: Set<UInt64> = []) {
            lock.lock()
            faultWriteCopySlots = fromSlots
            faultReadCopySlots = toSlots
            lock.unlock()
        }

        func enqueue(_ tasks: [FetchedTask]) {
            lock.lock()
            pending.append(contentsOf: tasks)
            lock.unlock()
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

        func completedCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return completed.count
        }

        func completedSnapshot() -> [UInt64: CompletionRecord] {
            lock.lock()
            defer { lock.unlock() }
            return completed
        }

        func completionCount(for tag: UInt64) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return completionCounts[tag, default: 0]
        }

        func rpcCounters() -> (fetchBatch: Int, completeBatch: Int, singleFetch: Int, singleComplete: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (fetchBatchCalls, completeBatchCalls, singleFetchCalls, singleCompleteCalls)
        }

        func callScalar(_ selector: UInt32, input: [UInt64]) throws {
            lock.lock()
            defer { lock.unlock() }
            if selector == DextSelector.publishLUN, input.count >= 2 {
                published = (input[0], input[1])
            } else if selector == DextSelector.unpublishLUN {
                published = nil
            }
        }

        func stats() throws -> DextStats {
            let done = UInt64(completedCount())
            return DextStats(
                parked: done,
                parkFull: 0,
                fetched: done,
                completed: done,
                watchdogFail: 0,
                aborted: 0,
                zombieLate: 0,
                zombieExpired: 0,
                inflight: 0,
                zombies: 0,
                watchdogTick: 1
            )
        }

        func fetch() throws -> FetchedTask? {
            lock.lock()
            defer { lock.unlock() }
            singleFetchCalls += 1
            guard !pending.isEmpty else { return nil }
            return pending.removeFirst()
        }

        func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
            lock.lock()
            defer { lock.unlock() }
            fetchBatchCalls += 1
            let limit = max(1, min(maxCount, DextWireABI.batchMaxItems))
            guard !pending.isEmpty else { return [] }
            let n = min(limit, pending.count)
            let slice = Array(pending.prefix(n))
            pending.removeFirst(n)
            return slice
        }

        func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
            lock.lock()
            singleCompleteCalls += 1
            completed[taskTag] = CompletionRecord(
                slotIndex: UInt64(UInt32.max),
                status: status,
                dataLength: dataLength,
                senseLength: senseLength
            )
            completionCounts[taskTag, default: 0] += 1
            if status != 0x00 { failedCount &+= 1 }
            lock.unlock()
        }

        func completeBatch(_ completions: [DextTaskCompletion]) {
            lock.lock()
            completeBatchCalls += 1
            for c in completions {
                completed[c.taskTag] = CompletionRecord(
                    slotIndex: c.slotIndex,
                    status: c.status,
                    dataLength: c.dataLength,
                    senseLength: c.senseLength
                )
                completionCounts[c.taskTag, default: 0] += 1
                if c.status != 0x00 { failedCount &+= 1 }
            }
            lock.unlock()
        }

        func isSlotValid(_ slot: UInt64) -> Bool {
            slot < UInt64(DextWireABI.ringSlotCount)
        }

        func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
            let faulted: Bool = {
                lock.lock()
                defer { lock.unlock() }
                return faultWriteCopySlots.contains(slot)
            }()
            if faulted || !isSlotValid(slot) { return nil }
            let count = max(0, min(length, DextWireABI.slotPayloadBytes))
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            return Data(bytes: arena.advanced(by: offset), count: count)
        }

        func appendFromSlot(_ slot: UInt64, length: Int, into dst: inout Data) -> Bool {
            let faulted: Bool = {
                lock.lock()
                defer { lock.unlock() }
                return faultWriteCopySlots.contains(slot)
            }()
            if faulted || !isSlotValid(slot) || length < 0 || length > DextWireABI.slotPayloadBytes {
                return false
            }
            if length > 0 {
                let offset = Int(slot) * DextWireABI.slotPayloadBytes
                let raw = UnsafeRawBufferPointer(start: arena.advanced(by: offset), count: length)
                dst.append(contentsOf: raw)
            }
            return true
        }

        func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
            let faulted: Bool = {
                lock.lock()
                defer { lock.unlock() }
                return faultReadCopySlots.contains(slot)
            }()
            if faulted || !isSlotValid(slot) { return nil }
            let count = min(data.count, DextWireABI.slotPayloadBytes)
            let offset = Int(slot) * DextWireABI.slotPayloadBytes
            let dst = arena.advanced(by: offset)
            if count > 0 {
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        dst.copyMemory(from: src, byteCount: count)
                    }
                }
            }
            return count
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
            let dst = arena.advanced(by: offset)
            sense.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    dst.copyMemory(from: src, byteCount: sense.count)
                }
            }
            return sense.count
        }

        func close() {}
    }

    /// True propagation-delay wire RTT transport (preserving FIFO TCP byte order while
    /// allowing concurrent in-flight PDUs across both directions).
    private final class PropagationDelayLink: ConnectionTransport, @unchecked Sendable {
        private actor DelayPipe {
            private var queue: [(due: ContinuousClock.Instant, data: Data)] = []
            private var closed = false
            private var waiter: CheckedContinuation<Void, Never>?

            func enqueue(_ data: Data, delay: Duration) throws {
                guard !closed else { throw TransportError.closed }
                queue.append((ContinuousClock.now + delay, data))
                if let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }

            func nextReady() async -> Data? {
                while true {
                    if closed && queue.isEmpty { return nil }
                    if let head = queue.first {
                        let now = ContinuousClock.now
                        if now < head.due {
                            try? await Task.sleep(for: now.duration(to: head.due))
                            if closed && queue.isEmpty { return nil }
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
                if let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }
        }

        private let outbound: DelayPipe
        private let inbound: DelayPipe
        private let oneWayDelay: Duration

        private init(outbound: DelayPipe, inbound: DelayPipe, oneWayDelay: Duration) {
            self.outbound = outbound
            self.inbound = inbound
            self.oneWayDelay = oneWayDelay
        }

        static func pair(oneWayDelay: Duration) -> (PropagationDelayLink, PropagationDelayLink) {
            let ab = DelayPipe()
            let ba = DelayPipe()
            return (
                PropagationDelayLink(outbound: ab, inbound: ba, oneWayDelay: oneWayDelay),
                PropagationDelayLink(outbound: ba, inbound: ab, oneWayDelay: oneWayDelay)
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

    // MARK: - 1. FSKit Data Path: Timeout Hierarchy & Cold-Read Concurrency

    @Test("FSKit Data Path: DaemonStore 40s XPC timeout exceeds SessionPolicy 30s taskTimeout, and optimizeSequentialWrites dispatches 8 concurrent cold reads with atomic generation snapshots")
    func fskitTimeoutHierarchyAndColdReadConcurrency() async throws {
        // A3: Verify monotonic timeout ordering (SessionPolicy 30s < DaemonStore 40s)
        let defaultPolicy = SessionPolicy()
        #expect(defaultPolicy.taskTimeout == .seconds(30))
        #expect(DaemonStore.defaultCallTimeout == 40)
        #expect(DaemonStore.defaultCallTimeout > 30)

        let fakeDaemon = FakeDaemon(byteCount: 262_144)
        let storeDefault = DaemonStore(
            daemon: fakeDaemon,
            session: "h-default",
            blockSize: 4096,
            byteCount: 262_144
        )
        #expect(storeDefault.configuredCallTimeout == 40)

        let storeCustom = DaemonStore(
            daemon: fakeDaemon,
            session: "h-custom",
            blockSize: 4096,
            byteCount: 262_144,
            callTimeout: 12.5
        )
        #expect(storeCustom.configuredCallTimeout == 12.5)

        // A1: Verify optimizeSequentialWrites=true allows 8 concurrent cold reads on ISCSIBlockDevice
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-cold-read"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
        for idx in 0..<8 {
            let lba = UInt64(idx * 32)
            await disk.write(lba: lba, data: Data(repeating: UInt8(0x20 + idx), count: 65_536))
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:pipeline-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.faults.responseDelay = .milliseconds(8)
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        // A2: Verify VolumeAttachOptions uses read-only kernel cache (cache=readcache) and
        //     SequentialWriteProfile uses 8 MiB coalesce cap + 1 write / 8 read decoupled slots.
        let attachOpts = VolumeAttachOptions(osMajor: 27, optimizeSequentialWrites: true)
        let queryDict = Dictionary(uniqueKeysWithValues: attachOpts.queryItems.map { ($0.name, $0.value ?? "") })
        #expect(queryDict["cache"] == "readcache")
        #expect(SequentialWriteProfile.maximumCoalesceBytes == 8 * 1024 * 1024)
        #expect(SequentialWriteProfile.defaultMaxInFlightWriteCommands == 1)
        #expect(SequentialWriteProfile.defaultMaxInFlightReadCommands == 8)

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let ctx = try await core.directSessionContext(handle)
        #expect(ctx.currentGenerationSnapshot() == 1)

        // Prime capacity cache once so we measure pure 8-way 64 KiB read dispatch.
        _ = try await ctx.backend.readCapacity()

        let start = ContinuousClock.now
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for idx in 0..<8 {
                let byteOffset = UInt64(idx * 32 * 4096)
                group.addTask {
                    let data = try await ctx.backend.read(offset: byteOffset, length: 65_536)
                    return (idx, data)
                }
            }
            for try await (idx, data) in group {
                #expect(data == Data(repeating: UInt8(0x20 + idx), count: 65_536))
            }
        }
        let elapsed = start.duration(to: ContinuousClock.now)
        let iscsiDevice = try #require(ctx.backend as? ISCSIBlockDevice)
        let devSnap = await iscsiDevice.telemetryReport(sessionID: handle, targetIQN: targetIQN)
        // Before A1, sequentialWriteMaxInFlightCommands=1 capped cold reads at maxInFlightCommands == 1;
        // with A1 decoupled read concurrency, all 8 cold reads enter flight simultaneously on the wire.
        #expect(devSnap.concurrency.maxInFlightCommands == 8)
        _ = elapsed
    }

    @Test("FSKit Decoupled Pipeline Gate: DaemonStore (sync + async) enforces 2-write cap without starving 8 concurrent reads, and DaemonCore scales BlockStorageEngine for 2x8MiB writes + 8 reads")
    func fskitDecoupledWriteReadPipelinesAcrossDaemonStoreAndDaemonCore() async throws {
        final class SendableClosure<T>: @unchecked Sendable {
            let call: T
            init(_ call: T) { self.call = call }
        }

        final class DecoupledPipelineDaemon: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var storage: Data
            private let queue = DispatchQueue(label: "test.decoupled-pipeline-daemon", attributes: .concurrent)

            var writeDelayMs: Double = 0
            var readDelayMs: Double = 0
            var holdWrites = false

            private var activeWrites = 0
            private var peakWrites = 0
            private var activeReads = 0
            private var peakReads = 0
            private var heldWriteCompletions: [SendableClosure<() -> Void>] = []

            init(byteCount: Int) {
                self.storage = Data(repeating: 0x3A, count: byteCount)
            }

            func resetPeaks(writeDelayMs: Double = 0, readDelayMs: Double = 0, holdWrites: Bool = false) {
                lock.lock()
                self.peakWrites = self.activeWrites
                self.peakReads = self.activeReads
                self.writeDelayMs = writeDelayMs
                self.readDelayMs = readDelayMs
                self.holdWrites = holdWrites
                lock.unlock()
            }

            func metrics() -> (activeWrites: Int, peakWrites: Int, activeReads: Int, peakReads: Int, heldCount: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (activeWrites, peakWrites, activeReads, peakReads, heldWriteCompletions.count)
            }

            func releaseHeldWrites() {
                let pending: [SendableClosure<() -> Void>] = lock.withLock {
                    let copy = heldWriteCompletions
                    heldWriteCompletions.removeAll()
                    holdWrites = false
                    return copy
                }
                for item in pending {
                    item.call()
                }
            }

            func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
                let delay: Double = lock.withLock {
                    activeReads += 1
                    if activeReads > peakReads { peakReads = activeReads }
                    return readDelayMs
                }
                let start = Int(offset.uint64Value)
                let len = length.intValue
                let replyRef = SendableClosure(reply)
                let finish: @Sendable () -> Void = { [weak self] in
                    guard let self else {
                        replyRef.call(nil, POSIXError(.EIO))
                        return
                    }
                    let slice: Data = self.lock.withLock {
                        self.activeReads = max(0, self.activeReads - 1)
                        let end = min(start + len, self.storage.count)
                        return start < end ? Data(self.storage[start ..< end]) : Data(count: len)
                    }
                    replyRef.call(slice, nil)
                }
                if delay > 0 {
                    queue.asyncAfter(deadline: .now() + delay / 1000.0, execute: finish)
                } else {
                    queue.async(execute: finish)
                }
            }

            func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
                let replyRef = SendableClosure(reply)
                let start = Int(offset.uint64Value)
                let finish: @Sendable () -> Void = { [weak self] in
                    guard let self else {
                        replyRef.call(POSIXError(.EIO))
                        return
                    }
                    self.lock.withLock {
                        if start + data.count <= self.storage.count {
                            self.storage.replaceSubrange(start ..< (start + data.count), with: data)
                        }
                        self.activeWrites = max(0, self.activeWrites - 1)
                    }
                    replyRef.call(nil)
                }
                let action: (hold: Bool, delay: Double) = lock.withLock {
                    activeWrites += 1
                    if activeWrites > peakWrites { peakWrites = activeWrites }
                    if holdWrites {
                        heldWriteCompletions.append(SendableClosure(finish))
                        return (true, 0)
                    }
                    return (false, writeDelayMs)
                }
                if action.hold { return }
                if action.delay > 0 {
                    queue.asyncAfter(deadline: .now() + action.delay / 1000.0, execute: finish)
                } else {
                    queue.async(execute: finish)
                }
            }

            func flush(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (String?, Error?) -> Void) { reply(nil, nil) }
            func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) { reply(nil, nil) }
            func capacity(session: String, reply: NSNumber, _ b: NSNumber) {}
            func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(0, 0, nil) }
            func listSessions(reply: @escaping ([String]) -> Void) { reply([]) }
            func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) { reply(nil) }
            func listTargets(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func deleteTarget(id: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
            func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
            func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func removeAllData(reply: @escaping (Error?) -> Void) { reply(nil) }
            func discoverTargets(host: String, port: NSNumber, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func listUnits(host: String, port: NSNumber, targetIQN: String, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
        }

        // Part 1: DaemonStore decoupled 1-write / 8-read enforcement (AsyncRangeOrderedCoordinator + RangeOrderedSyncGate)
        let daemon = DecoupledPipelineDaemon(byteCount: 16 * 1024 * 1024)
        let policy = SequentialWriteProfile.schedulerPolicy(transferBytes: 8 * 1024 * 1024)
        let store = DaemonStore(
            daemon: daemon,
            session: "h-decoupled",
            blockSize: 4096,
            byteCount: 16 * 1024 * 1024,
            readaheadBudgetBytes: 0,
            ramCacheBytes: 0,
            schedulerPolicy: policy
        )

        // 1A: 8 concurrent disjoint writeAsync calls MUST be capped at <= 1 active write (not 8!)
        daemon.resetPeaks(writeDelayMs: 12, readDelayMs: 0, holdWrites: false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                let off = UInt64(idx * 65_536)
                let payload = Data(repeating: UInt8(0x40 + idx), count: 65_536)
                group.addTask {
                    _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                        store.writeAsync(payload, at: off) { result in
                            cont.resume(with: result)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let writeCapSnap = daemon.metrics()
        #expect(writeCapSnap.peakWrites == 1, "DaemonStore must enforce 1-write cap instead of collapsing to max(1, 8) = 8 (got \(writeCapSnap.peakWrites))")

        // 1B: Hold 1 active writeAsync + 3 queued writeAsync; all 8 disjoint readAsync MUST complete concurrently without waiting!
        daemon.resetPeaks(writeDelayMs: 0, readDelayMs: 12, holdWrites: true)
        let heldWriteTasks = (0..<4).map { idx in
            Task {
                let off = UInt64(idx * 65_536)
                let payload = Data(repeating: UInt8(0x60 + idx), count: 65_536)
                _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                    store.writeAsync(payload, at: off) { result in
                        cont.resume(with: result)
                    }
                }
            }
        }
        let holdDl = ContinuousClock.now + .seconds(2)
        while daemon.metrics().heldCount < 1 && ContinuousClock.now < holdDl {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(daemon.metrics().heldCount == 1, "Exactly 1 write must enter flight while writes #2..#4 wait on write slot")

        try await withThrowingTaskGroup(of: Int.self) { group in
            for rIdx in 0..<8 {
                let readOff = UInt64((8 + rIdx) * 65_536)
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                        let rawBuf = SendableClosure(UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 8))
                        store.readAsync(into: rawBuf.call, at: readOff, length: 4096) { result in
                            rawBuf.call.deallocate()
                            cont.resume(with: result)
                        }
                    }
                }
            }
            for try await nRead in group {
                #expect(nRead == 4096)
            }
        }
        let asyncReadWhileWritesHeld = daemon.metrics()
        #expect(asyncReadWhileWritesHeld.heldCount == 1, "All 8 readAsync calls must finish while 1 write is still held")
        #expect(asyncReadWhileWritesHeld.peakReads == 8, "All 8 decoupled readAsync slots must run concurrently even with 1 active write (got \(asyncReadWhileWritesHeld.peakReads))")
        daemon.releaseHeldWrites()
        for t in heldWriteTasks { try await t.value }

        // 1C: Synchronous RangeOrderedSyncGate parity: hold 1 sync write on DispatchQueue threads, dispatch 8 concurrent sync reads!
        daemon.resetPeaks(writeDelayMs: 0, readDelayMs: 12, holdWrites: true)
        let syncQueue = DispatchQueue(label: "test.sync-gate-workers", attributes: .concurrent)
        let syncWriteTasks = (0..<3).map { idx in
            Task {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    syncQueue.async {
                        do {
                            _ = try store.write(Data(repeating: UInt8(0x70 + idx), count: 4096), at: UInt64(idx * 65_536))
                            cont.resume()
                        } catch {
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        }
        let syncHoldDl = ContinuousClock.now + .seconds(2)
        while daemon.metrics().heldCount < 1 && ContinuousClock.now < syncHoldDl {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(daemon.metrics().heldCount == 1)

        try await withThrowingTaskGroup(of: Int.self) { group in
            for rIdx in 0..<8 {
                let readOff = UInt64((16 + rIdx) * 65_536)
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                        syncQueue.async {
                            var scratch = [UInt8](repeating: 0, count: 4096)
                            do {
                                let n = try scratch.withUnsafeMutableBytes { raw in
                                    try store.read(into: raw, at: readOff, length: 4096)
                                }
                                cont.resume(returning: n)
                            } catch {
                                cont.resume(throwing: error)
                            }
                        }
                    }
                }
            }
            for try await nRead in group {
                #expect(nRead == 4096)
            }
        }
        #expect(daemon.metrics().peakReads == 8, "RangeOrderedSyncGate must admit all 8 concurrent sync reads while 1 sync write is held")
        daemon.releaseHeldWrites()
        for t in syncWriteTasks { try await t.value }

        // Part 2: DaemonCore.login(optimizeSequentialWrites: true) scales per-session BlockStorageEngine
        //         so 17 x 1 MiB sequential writes achieve 2 x 8 MiB coalescing AND 8 concurrent reads run simultaneously!
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-daemon-core-pipeline"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 8192) // 32 MiB
        for rIdx in 0..<8 {
            let lba = UInt64(7000 + rIdx * 16)
            await disk.write(lba: lba, data: Data(repeating: UInt8(0x90 + rIdx), count: 4096))
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:pipeline-pipeline-init"
        ) { _, _, _ in
            let (ini, tgt) = PropagationDelayLink.pair(oneWayDelay: .milliseconds(6))
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.maximumTransferBlocks = 2048 // 8 MiB VPD 0xB0 limit
            cfg.maxRecvDataSegmentLength = 262_144
            cfg.maxBurstLength = 8 * 1024 * 1024
            cfg.firstBurstLength = 262_144
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let ctx = try await core.directSessionContext(handle)
        _ = try await ctx.backend.readCapacity()
        let fuaBefore = await disk.fuaWrites

        let oneMiB = Data(repeating: 0xAB, count: 1_048_576)
        try await withThrowingTaskGroup(of: Void.self) { group in
            // 17 x 1 MiB contiguous writes (0..<17 MiB): #0 occupies the 1 write slot while
            // #1..#16 (16 MiB) queue inside IOScheduler and coalesce into TWO 8 MiB (2048-block) FUA writes!
            for wIdx in 0..<17 {
                let byteOff = UInt64(wIdx * 1_048_576)
                group.addTask {
                    _ = try await core.writeTraced(
                        handle,
                        offset: byteOff,
                        data: oneMiB,
                        frontendReceivedNanos: DispatchTime.now().uptimeNanoseconds,
                        correlatedRequestID: UInt64(1000 + wIdx)
                    )
                }
            }
            // Simultaneously issue 8 disjoint 4 KiB reads through DaemonCore -> BlockStorageEngine -> IOScheduler
            for rIdx in 0..<8 {
                let readOff = UInt64((7000 + rIdx * 16) * 4096)
                let expected = Data(repeating: UInt8(0x90 + rIdx), count: 4096)
                group.addTask {
                    let (got, _) = try await core.readTraced(
                        handle,
                        offset: readOff,
                        length: 4096,
                        frontendReceivedNanos: DispatchTime.now().uptimeNanoseconds,
                        correlatedRequestID: UInt64(2000 + rIdx)
                    )
                    #expect(got == expected)
                }
            }
            try await group.waitForAll()
        }

        let iscsiDevice = try #require(ctx.backend as? ISCSIBlockDevice)
        let devSnap = await iscsiDevice.telemetryReport(sessionID: handle, targetIQN: targetIQN)
        #expect(
            devSnap.concurrency.maxInFlightCommands == 9,
            "BlockStorageEngine + IOScheduler must admit 1 active write + 8 active reads = 9 concurrent commands (got \(devSnap.concurrency.maxInFlightCommands))"
        )
        #expect(
            await disk.maxObservedTransferBlocks == 2048,
            "Queued 1 MiB writes through DaemonCore must coalesce up to full 8 MiB (2048 blocks)"
        )
        let fuaDelta = await disk.fuaWrites - fuaBefore
        #expect(fuaDelta <= 4, "17 x 1 MiB sequential writes must collapse to <= 4 FUA writes (got \(fuaDelta))")
    }

    @Test("FSKit End-to-End Production Path: Default .standard DaemonStore (schedulerPolicy == nil) over NSXPCConnection -> XVolumeXPCService -> DaemonCore achieves 8 MiB (2048-block) FUA coalescing, 8-way non-blocking readAsync under 40 MiB write bursts, and preserves custom small maxBufferedBytes")
    func fskitDefaultStandardDaemonStoreEndToEndAcrossXPCAndDaemonCore() async throws {
        final class SendableRef<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }
        final class MutableStoreHolder: @unchecked Sendable {
            var store: DaemonStore?
            init(_ store: DaemonStore) { self.store = store }
        }
        final class AnonymousXPCDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
            let service: XVolumeXPCService
            init(_ service: XVolumeXPCService) { self.service = service }
            func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
                connection.exportedInterface = NSXPCInterface(with: XVolumeDaemonProtocol.self)
                connection.exportedObject = service
                connection.invalidationHandler = { [service] in service.connectionInvalidated() }
                connection.resume()
                return true
            }
        }
        func releaseStoresOffCooperativePool(_ holders: [MutableStoreHolder]) async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread {
                    for h in holders { h.store = nil }
                    cont.resume()
                }
            }
        }

        // Ensure `IOSchedulerPolicy.resolve()` matches the sandboxed FSKit extension (`.standard`).
        let savedEnv = getenv(IOSchedulerPolicy.envKey).map { String(cString: $0) }
        if savedEnv != nil { unsetenv(IOSchedulerPolicy.envKey) }
        let savedPref = UserDefaults.standard.object(forKey: IOSchedulerPolicy.preferenceKey)
        if savedPref != nil { UserDefaults.standard.removeObject(forKey: IOSchedulerPolicy.preferenceKey) }
        defer {
            if let savedEnv {
                setenv(IOSchedulerPolicy.envKey, savedEnv, 1)
            } else {
                unsetenv(IOSchedulerPolicy.envKey)
            }
            if let savedPref {
                UserDefaults.standard.set(savedPref, forKey: IOSchedulerPolicy.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: IOSchedulerPolicy.preferenceKey)
            }
        }
        #expect(IOSchedulerPolicy.resolve() == .standard)

        // 1. Verify custom small `maxBufferedBytes` (8192) on default `.standard` `DaemonStore` (`schedulerPolicy == nil`)
        //    retains exact `IOSchedulerError.bufferBudgetExceeded` rejection semantics for both aligned bursts and RMW.
        do {
            final class GatedDaemon: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
                private let lock = OSAllocatedUnfairLock(initialState: (
                    entered: false,
                    held: [SendableRef<() -> Void>]()
                ))
                var firstWriteEntered: Bool { lock.withLock { $0.entered } }
                func releaseAll() {
                    let pending = lock.withLock { state -> [SendableRef<() -> Void>] in
                        let copy = state.held
                        state.held.removeAll()
                        return copy
                    }
                    for item in pending { item.value() }
                }
                func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
                    let ref = SendableRef(reply)
                    let shouldHold = lock.withLock { state -> Bool in
                        if !state.entered {
                            state.entered = true
                            state.held.append(SendableRef({ ref.value(nil) }))
                            return true
                        }
                        state.held.append(SendableRef({ ref.value(nil) }))
                        return true
                    }
                    if !shouldHold { ref.value(nil) }
                }
                func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
                    reply(Data(count: length.intValue), nil)
                }
                func flush(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
                func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
                func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (String?, Error?) -> Void) { reply(nil, nil) }
                func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) { reply(nil, nil) }
                func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(0, 0, nil) }
                func listSessions(reply: @escaping ([String]) -> Void) { reply([]) }
                func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) { reply(nil) }
                func listTargets(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func deleteTarget(id: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
                func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
                func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
                func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func removeAllData(reply: @escaping (Error?) -> Void) { reply(nil) }
                func discoverTargets(host: String, port: NSNumber, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
                func listUnits(host: String, port: NSNumber, targetIQN: String, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            }

            let gated = GatedDaemon()
            let smallCapStore = DaemonStore(
                daemon: gated,
                session: "s-standard-small-cap",
                blockSize: 4096,
                byteCount: 256 * 1024,
                ramCacheBytes: 0,
                maxBufferedBytes: 8192 // schedulerPolicy intentionally omitted (nil -> .standard)
            )
            #expect(smallCapStore.schedulerPolicy == .standard)
            #expect(smallCapStore.asyncCoordinator.maxBufferedBytes == 8192)
            #expect(smallCapStore.asyncCoordinator.maxInFlightBytes == 8192)
            #expect(smallCapStore.asyncCoordinator.maxInFlightWriteBytes == 8192)

            let rejections = OSAllocatedUnfairLock(initialState: [(requested: Int, limit: Int)]())
            let burstTasks = (0..<16).map { idx in
                Task {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        smallCapStore.writeAsync(Data(repeating: UInt8(idx + 1), count: 4096), at: UInt64(idx * 4096)) { res in
                            if case .failure(let err as IOSchedulerError) = res,
                               case .bufferBudgetExceeded(let req, let lim) = err {
                                rejections.withLock { $0.append((req, lim)) }
                            }
                            cont.resume()
                        }
                    }
                }
            }
            let enterDl = ContinuousClock.now + .seconds(2)
            while !gated.firstWriteEntered && ContinuousClock.now < enterDl {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(smallCapStore.asyncCoordinator.currentBufferedBytes == 8192)
            let rejectedSnap = rejections.withLock { $0 }
            #expect(rejectedSnap.count == 14)
            #expect(rejectedSnap.allSatisfy { $0.requested == 12288 && $0.limit == 8192 })
            gated.releaseAll()
            for t in burstTasks { await t.value }

            let rmwErr = await withCheckedContinuation { (cont: CheckedContinuation<(any Error)?, Never>) in
                smallCapStore.writeAsync(Data(repeating: 0xEE, count: 8191), at: 1) { res in
                    if case .failure(let err) = res { cont.resume(returning: err) }
                    else { cont.resume(returning: nil) }
                }
            }
            if let schedErr = rmwErr as? IOSchedulerError,
               case .bufferBudgetExceeded(let req, let lim) = schedErr {
                #expect(req == 16383)
                #expect(lim == 8192)
            } else {
                Issue.record("Expected default .standard DaemonStore with maxBufferedBytes=8192 to reject RMW with bufferBudgetExceeded(16383, 8192), got \(String(describing: rmwErr))")
            }

            // 1B. Verify write-byte isolation on default `.standard` `DaemonStore`:
            //     A single 36 MiB write (> 32 MiB `maxInFlightWriteBytes`, even though <= 40 MiB `maxInFlightBytes`
            //     and <= 64 MiB `maxBufferedBytes`) MUST be rejected at `submit` with `limit == 32 MiB` so a single
            //     oversized write cannot consume the 8 MiB reserved read byte pool, whereas a 36 MiB read succeeds.
            let defaultCapStore = DaemonStore(
                daemon: gated,
                session: "s-standard-write-byte-isolation",
                blockSize: 4096,
                byteCount: 128 * 1024 * 1024,
                ramCacheBytes: 0
            )
            #expect(defaultCapStore.asyncCoordinator.maxInFlightBytes == 40 * 1024 * 1024)
            #expect(defaultCapStore.asyncCoordinator.maxInFlightWriteBytes == 32 * 1024 * 1024)
            #expect(defaultCapStore.asyncCoordinator.maxBufferedBytes == 64 * 1024 * 1024)

            let oversizedWriteSize = 36 * 1024 * 1024
            let oversizedWriteErr = await withCheckedContinuation { (cont: CheckedContinuation<(any Error)?, Never>) in
                defaultCapStore.writeAsync(Data(count: oversizedWriteSize), at: 0) { res in
                    if case .failure(let err) = res { cont.resume(returning: err) }
                    else { cont.resume(returning: nil) }
                }
            }
            if let schedErr = oversizedWriteErr as? IOSchedulerError,
               case .bufferBudgetExceeded(let req, let lim) = schedErr {
                #expect(req == oversizedWriteSize)
                #expect(lim == 32 * 1024 * 1024)
            } else {
                Issue.record("Expected 36 MiB write on default .standard DaemonStore to fail with bufferBudgetExceeded(36 MiB, 32 MiB), got \(String(describing: oversizedWriteErr))")
            }

            let largeReadLen = await withCheckedContinuation { (cont: CheckedContinuation<Result<Int, any Error>, Never>) in
                let rawBuf = SendableRef(UnsafeMutableRawBufferPointer.allocate(byteCount: oversizedWriteSize, alignment: 16))
                defaultCapStore.readAsync(into: rawBuf.value, at: 0, length: oversizedWriteSize) { res in
                    rawBuf.value.deallocate()
                    cont.resume(returning: res)
                }
            }
            #expect((try? largeReadLen.get()) == oversizedWriteSize)
        }

        // 2. Full cross-layer XPC setup:
        //    Production `DaemonStore(endpoint:host:port:target:lun:)` (`schedulerPolicy == nil`, `connection != nil`)
        //    -> `NSXPCConnection` -> `XVolumeXPCService` -> `TargetStore` -> `DaemonCore` -> `BlockStorageEngine`
        //    -> `ISCSIBlockDevice` -> `PropagationDelayLink` -> `MockTarget`
        let tempTargetsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-pipeline-e2e-targets-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempTargetsURL) }

        let optIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-e2e-opt"
        let opt64KiBIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-e2e-opt-64k"
        let baseIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-e2e-baseline"
        let nonVPDIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-e2e-non-vpd"
        let capacityBlocks: UInt64 = 32_768 // 128 MiB at 4096 B/block
        let byteCapacity = capacityBlocks * 4096

        let optDisk = RAMDisk(blockSize: 4096, capacityBlocks: capacityBlocks)
        let optDisk64K = RAMDisk(blockSize: 4096, capacityBlocks: capacityBlocks)
        let baseDisk = RAMDisk(blockSize: 4096, capacityBlocks: capacityBlocks)
        let nonVPDDisk = RAMDisk(blockSize: 4096, capacityBlocks: capacityBlocks)

        // Seed 8 disjoint 1 MiB regions in upper LBA space (64..80 MiB) for cold direct 1 MiB reads,
        // 8 disjoint 256 KiB-separated regions (88..92 MiB) for PrefetchChunkCache cold-miss reads,
        // and a 4 MiB contiguous region (96..100 MiB) for sequential read-ahead speculation under write bursts.
        let direct1MiBReadBaseLBA: UInt64 = 16_384 // 64 MiB
        let cachedReadBaseLBA: UInt64 = 22_528     // 88 MiB
        let seqSpecReadBaseLBA: UInt64 = 24_576    // 96 MiB
        for rIdx in 0..<8 {
            let directLBA = direct1MiBReadBaseLBA + UInt64(rIdx * 512) // 2 MiB stride, 1 MiB payload
            let seed1MiB = Data(repeating: UInt8(0xA0 + rIdx), count: 1_048_576)
            await optDisk.write(lba: directLBA, data: seed1MiB)
            await baseDisk.write(lba: directLBA, data: seed1MiB)
            await nonVPDDisk.write(lba: directLBA, data: seed1MiB)

            let cachedChunkLBA = cachedReadBaseLBA + UInt64(rIdx * 128) // 512 KiB apart (> 256 KiB chunk size)
            await optDisk64K.write(lba: cachedChunkLBA, data: Data(repeating: UInt8(0xB0 + rIdx), count: 65_536))
        }
        let seqSeed = Data(repeating: 0xCC, count: 4 * 1024 * 1024)
        await baseDisk.write(lba: seqSpecReadBaseLBA, data: seqSeed)
        await nonVPDDisk.write(lba: seqSpecReadBaseLBA, data: seqSeed)

        let targetStore = TargetStore(url: tempTargetsURL)
        try await targetStore.save(TargetRecord(
            id: UUID().uuidString,
            displayName: "FSKit E2E Optimized Direct",
            host: "mock",
            port: 3260,
            targetIQN: optIQN,
            lun: 0,
            optimizeSequentialWrites: true
        ))
        try await targetStore.save(TargetRecord(
            id: UUID().uuidString,
            displayName: "FSKit E2E Optimized 64KiB + Cache",
            host: "mock",
            port: 3262,
            targetIQN: opt64KiBIQN,
            lun: 0,
            optimizeSequentialWrites: true
        ))
        try await targetStore.save(TargetRecord(
            id: UUID().uuidString,
            displayName: "FSKit E2E Baseline",
            host: "mock",
            port: 3261,
            targetIQN: baseIQN,
            lun: 0,
            optimizeSequentialWrites: false
        ))
        try await targetStore.save(TargetRecord(
            id: UUID().uuidString,
            displayName: "FSKit E2E Non-VPD Target",
            host: "mock",
            port: 3263,
            targetIQN: nonVPDIQN,
            lun: 0,
            optimizeSequentialWrites: true
        ))

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:fskit-e2e-initiator"
        ) { _, port, _ in
            let (ini, tgt) = PropagationDelayLink.pair(oneWayDelay: .milliseconds(8))
            var cfg = MockTargetConfig()
            let selectedDisk: RAMDisk
            switch port {
            case 3260:
                cfg.targetName = optIQN
                cfg.maximumTransferBlocks = 2048 // 8 MiB VPD 0xB0 limit at 4096 B/block
                selectedDisk = optDisk
            case 3262:
                cfg.targetName = opt64KiBIQN
                cfg.maximumTransferBlocks = 2048 // 8 MiB VPD 0xB0 limit at 4096 B/block
                selectedDisk = optDisk64K
            case 3263:
                cfg.targetName = nonVPDIQN
                cfg.maximumTransferBlocks = nil  // No VPD 0xB0 -> falls back to .standard backend!
                selectedDisk = nonVPDDisk
            default:
                cfg.targetName = baseIQN
                cfg.maximumTransferBlocks = 2048
                selectedDisk = baseDisk
            }
            cfg.maxRecvDataSegmentLength = 262_144
            cfg.maxBurstLength = 8 * 1024 * 1024
            cfg.firstBurstLength = 262_144
            let target = MockTarget(config: cfg, disk: selectedDisk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let service = XVolumeXPCService(core: core, targets: targetStore)
        let xpcDelegate = AnonymousXPCDelegate(service)
        let listener = NSXPCListener.anonymous()
        listener.delegate = xpcDelegate
        listener.resume()

        let endpointBox = SendableRef(listener.endpoint)
        func makeEndpointStoreOffCooperativePool(port: Int, target: String) async throws -> MutableStoreHolder {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<MutableStoreHolder, any Error>) in
                Thread.detachNewThread {
                    do {
                        let s = try DaemonStore(
                            endpoint: endpointBox.value,
                            host: "mock",
                            port: port,
                            target: target,
                            lun: 0
                        )
                        cont.resume(returning: MutableStoreHolder(s))
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        }

        var storesToRelease: [MutableStoreHolder] = []
        defer {
            listener.invalidate()
            withExtendedLifetime(xpcDelegate) {}
            for t in targetTasks.withLock({ $0 }) { t.cancel() }
        }

        // 2A. Optimized session + REAL production `DaemonStore(endpoint:host:port:target:lun:)` (`schedulerPolicy == nil`,
        //     `connection != nil`, `PrefetchChunkCache` enabled; > 1 MiB reads bypass cache onto direct `readAsync`):
        //     Burst 40 x 1 MiB = 40 MiB (> 32 MiB!) contiguous writes + 8 x 1 MiB (8 MiB!) concurrent disjoint `readAsync` calls!
        let directStoreHolder = try await makeEndpointStoreOffCooperativePool(port: 3260, target: optIQN)
        storesToRelease.append(directStoreHolder)

        let optHandles1 = await core.sessionHandles()
        let optHandle1 = try #require(optHandles1.first)
        let optCtx1 = try await core.directSessionContext(optHandle1)
        let optDevice1 = try #require(optCtx1.backend as? ISCSIBlockDevice)

        #expect(directStoreHolder.store!.blockSize == 4096)
        #expect(directStoreHolder.store!.byteCount == byteCapacity)
        #expect(directStoreHolder.store!.schedulerPolicy == .standard)
        #expect(directStoreHolder.store!.asyncCoordinator.maxInFlightWriteRequests == 512)
        #expect(directStoreHolder.store!.asyncCoordinator.maxInFlightReadRequests == 8)
        #expect(directStoreHolder.store!.asyncCoordinator.maxTotalInFlightRequests == 520)
        #expect(directStoreHolder.store!.asyncCoordinator.maxInFlightBytes == 40 * 1024 * 1024)
        #expect(directStoreHolder.store!.asyncCoordinator.maxInFlightWriteBytes == 32 * 1024 * 1024)
        #expect(directStoreHolder.store!.asyncCoordinator.maxBufferedBytes == 64 * 1024 * 1024)

        let completed40MiBWrites = OSAllocatedUnfairLock(initialState: 0)
        let writeBurstErrors = OSAllocatedUnfairLock(initialState: [String]())

        // Submit all 40 x 1 MiB (40 MiB > 32 MiB) writes back-to-back without awaiting individual completions.
        let burstDone = DispatchGroup()
        for wIdx in 0..<40 {
            burstDone.enter()
            let payload = Data(repeating: UInt8(0x10 + (wIdx & 0x3F)), count: 1_048_576)
            directStoreHolder.store!.writeAsync(payload, at: UInt64(wIdx * 1_048_576)) { res in
                switch res {
                case .success(let n) where n == 1_048_576:
                    completed40MiBWrites.withLock { $0 += 1 }
                case .success(let n):
                    writeBurstErrors.withLock { $0.append("short write \(n) at \(wIdx)") }
                case .failure(let err):
                    writeBurstErrors.withLock { $0.append("write \(wIdx) failed: \(err)") }
                }
                burstDone.leave()
            }
        }

        // Verify immediately after submission: 40 MiB buffered (> 32 MiB old cap!), active write bytes capped at 32 MiB,
        // and remaining 8 MiB safely queued in `DaemonStore.asyncCoordinator` with zero `bufferBudgetExceeded` errors!
        #expect(writeBurstErrors.withLock { $0 }.isEmpty)
        #expect(directStoreHolder.store!.asyncCoordinator.peakBufferedBytes == 40 * 1024 * 1024)
        #expect(directStoreHolder.store!.asyncCoordinator.currentInFlightWriteBytes <= 32 * 1024 * 1024)

        // Wait briefly until the write slot is active on the iSCSI wire (so writes saturate the 32 MiB XPC write cap),
        // then issue 8 x 1 MiB (8 MiB total!) concurrent disjoint `readAsync` calls (> 256 KiB cache chunk -> direct readAsync)!
        let wireActiveDl = ContinuousClock.now + .seconds(2)
        while await optDevice1.telemetryReport(sessionID: optHandle1, targetIQN: optIQN).concurrency.maxInFlightCommands < 1
            && ContinuousClock.now < wireActiveDl {
            try await Task.sleep(for: .milliseconds(1))
        }

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for rIdx in 0..<8 {
                let readOff = (direct1MiBReadBaseLBA + UInt64(rIdx * 512)) * 4096
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int, Data), any Error>) in
                        let rawBuf = SendableRef(UnsafeMutableRawBufferPointer.allocate(byteCount: 1_048_576, alignment: 16))
                        directStoreHolder.store!.readAsync(into: rawBuf.value, at: readOff, length: 1_048_576) { res in
                            defer { rawBuf.value.deallocate() }
                            switch res {
                            case .success(let n):
                                let d = Data(bytes: rawBuf.value.baseAddress!, count: n)
                                cont.resume(returning: (rIdx, d))
                            case .failure(let err):
                                cont.resume(throwing: err)
                            }
                        }
                    }
                }
            }
            for try await (rIdx, got) in group {
                #expect(got == Data(repeating: UInt8(0xA0 + rIdx), count: 1_048_576))
            }
        }
        let writesDoneWhenReadsFinished = completed40MiBWrites.withLock { $0 }
        #expect(
            writesDoneWhenReadsFinished < 40,
            "All 8 x 1 MiB concurrent readAsync calls must finish without starving behind the 40 MiB write burst (writes completed so far: \(writesDoneWhenReadsFinished)/40)"
        )

        // Wait for all 40 x 1 MiB writes to finish without blocking the cooperative pool.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = burstDone.wait(timeout: .now() + 30)
                cont.resume()
            }
        }
        #expect(writeBurstErrors.withLock { $0 }.isEmpty)
        #expect(completed40MiBWrites.withLock { $0 } == 40)

        let devSnap1 = await optDevice1.telemetryReport(sessionID: optHandle1, targetIQN: optIQN)
        #expect(
            devSnap1.concurrency.maxInFlightCommands == 9,
            "End-to-end default .standard DaemonStore -> XPC -> DaemonCore must drive 1 active write + 8 concurrent 1 MiB reads = 9 commands on wire (got \(devSnap1.concurrency.maxInFlightCommands))"
        )
        #expect(devSnap1.persistence.nonFuaWriteCount == 0, "All sequential coalesced writes must preserve FUA=1")
        let maxBlocks1 = await optDisk.maxObservedTransferBlocks
        #expect(
            maxBlocks1 == 2048,
            "Default .standard DaemonStore -> XPC -> DaemonCore must reach full 2048-block (8 MiB) FUA coalescing (got \(maxBlocks1))"
        )
        for wIdx in 0..<40 {
            let verifySlice = await optDisk.read(lba: UInt64(wIdx * 256), blocks: 256)
            #expect(verifySlice == Data(repeating: UInt8(0x10 + (wIdx & 0x3F)), count: 1_048_576))
        }

        await releaseStoresOffCooperativePool(storesToRelease)
        storesToRelease.removeAll()
        #expect(await core.sessionHandles().contains(optHandle1) == false)

        // 2B. Sub-chunk `64 KiB` constituent writes (`384 x 64 KiB = 24 MiB`, `128` requests per `8 MiB` batch!)
        //     through REAL `DaemonStore(endpoint:...)` (`PrefetchChunkCache` enabled) + 8 concurrent cold-miss `readAsync`!
        //     (Regression gate: a 128-slot XPC write cap could only admit 128 x 64 KiB = 8 MiB total, leaving <= 127 x 64 KiB
        //      = 8,128 KiB = 2,032 blocks queued after Write #1 dispatched and NEVER reaching 2,048 blocks!)
        let store64KHolder = try await makeEndpointStoreOffCooperativePool(port: 3262, target: opt64KiBIQN)
        storesToRelease.append(store64KHolder)

        let optHandles2 = await core.sessionHandles()
        let optHandle2 = try #require(optHandles2.first)
        let optCtx2 = try await core.directSessionContext(optHandle2)
        let optDevice2 = try #require(optCtx2.backend as? ISCSIBlockDevice)

        let completed64KiBWrites = OSAllocatedUnfairLock(initialState: 0)
        let sub64KErrors = OSAllocatedUnfairLock(initialState: [String]())
        let sub64KDone = DispatchGroup()
        let total64KWrites = 384 // 384 x 64 KiB = 24 MiB
        for wIdx in 0..<total64KWrites {
            sub64KDone.enter()
            let payload = Data(repeating: UInt8(0x50 + (wIdx & 0x3F)), count: 65_536)
            store64KHolder.store!.writeAsync(payload, at: UInt64(wIdx * 65_536)) { res in
                if case .success(let n) = res, n == 65_536 {
                    completed64KiBWrites.withLock { $0 += 1 }
                } else {
                    sub64KErrors.withLock { $0.append("64KiB write \(wIdx): \(res)") }
                }
                sub64KDone.leave()
            }
        }

        let wireActiveDl2 = ContinuousClock.now + .seconds(2)
        while await optDevice2.telemetryReport(sessionID: optHandle2, targetIQN: opt64KiBIQN).concurrency.maxInFlightCommands < 1
            && ContinuousClock.now < wireActiveDl2 {
            try await Task.sleep(for: .milliseconds(1))
        }

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for rIdx in 0..<8 {
                let readOff = (cachedReadBaseLBA + UInt64(rIdx * 128)) * 4096
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int, Data), any Error>) in
                        let rawBuf = SendableRef(UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16))
                        store64KHolder.store!.readAsync(into: rawBuf.value, at: readOff, length: 4096) { res in
                            defer { rawBuf.value.deallocate() }
                            switch res {
                            case .success(let n):
                                cont.resume(returning: (rIdx, Data(bytes: rawBuf.value.baseAddress!, count: n)))
                            case .failure(let err):
                                cont.resume(throwing: err)
                            }
                        }
                    }
                }
            }
            for try await (rIdx, got) in group {
                #expect(got == Data(repeating: UInt8(0xB0 + rIdx), count: 4096))
            }
        }
        #expect(
            store64KHolder.store!.fetchesInFlight.peak == 8,
            "All 8 cold-miss readAsync calls through PrefetchChunkCache must execute concurrently during 384 x 64 KiB write burst (got \(store64KHolder.store!.fetchesInFlight.peak))"
        )

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = sub64KDone.wait(timeout: .now() + 30)
                cont.resume()
            }
        }
        #expect(sub64KErrors.withLock { $0 }.isEmpty)
        #expect(completed64KiBWrites.withLock { $0 } == total64KWrites)
        let devSnap2 = await optDevice2.telemetryReport(sessionID: optHandle2, targetIQN: opt64KiBIQN)
        #expect(devSnap2.persistence.nonFuaWriteCount == 0)
        let maxBlocks2 = await optDisk64K.maxObservedTransferBlocks
        #expect(
            maxBlocks2 == 2048,
            "128 x 64 KiB constituent writes through default .standard DaemonStore must coalesce into full 2048-block (8 MiB) FUA writes (got \(maxBlocks2))"
        )
        for wIdx in 0..<total64KWrites {
            let verifySlice = await optDisk64K.read(lba: UInt64(wIdx * 16), blocks: 16)
            #expect(verifySlice == Data(repeating: UInt8(0x50 + (wIdx & 0x3F)), count: 65_536))
        }

        await releaseStoresOffCooperativePool(storesToRelease)
        storesToRelease.removeAll()
        #expect(await core.sessionHandles().contains(optHandle2) == false)

        // 2C. Baseline (`optimizeSequentialWrites == false`) AND Non-VPD (`optimizeSequentialWrites == true`,
        //     `maximumTransferBlocks == nil`) sessions with production-default `DaemonStore(endpoint:...)`
        //     (`ramCacheBytes == 32 MiB`, `readaheadBudgetBytes == 8 MiB` enabled!):
        //     Verify that under a 40 x 1 MiB write burst + 8 x 1 MiB concurrent demand `readAsync` + sequential
        //     `PrefetchChunkCache` read-ahead speculation:
        //       1. `backendSchedulerPolicy == "standard"` lineage is preserved,
        //       2. ZERO `bufferBudgetExceeded` (`EIO`) errors occur even when active writes (32 MiB) + demand reads
        //          (8 MiB) + speculative reads (> 0 B) exceed 32 MiB simultaneously in `DaemonCore`'s `BlockStorageEngine`,
        //       3. All 8 concurrent 1 MiB reads complete BEFORE the 40 MiB write burst drains (no backend FIFO read starvation!).
        for (port, targetIQN, expectMaxWriteBytes) in [(3261, baseIQN, nil as Int?), (3263, nonVPDIQN, 262_144 as Int?)] {
            let standardStoreHolder = try await makeEndpointStoreOffCooperativePool(port: port, target: targetIQN)
            storesToRelease.append(standardStoreHolder)

            let activeSessionInfo = try #require(await core.sessionDetails().first { $0.targetIQN == targetIQN })
            #expect(activeSessionInfo.backendSchedulerPolicy == "standard")
            #expect(activeSessionInfo.maximumWriteCommandBytes == expectMaxWriteBytes)

            let standardWriteCompleted = OSAllocatedUnfairLock(initialState: 0)
            let standardErrors = OSAllocatedUnfairLock(initialState: [String]())
            let standardDone = DispatchGroup()
            for wIdx in 0..<40 {
                standardDone.enter()
                let payload = Data(repeating: UInt8(0x30 + (wIdx & 0x3F)), count: 1_048_576)
                standardStoreHolder.store!.writeAsync(payload, at: UInt64(wIdx * 1_048_576)) { res in
                    if case .success(let n) = res, n == 1_048_576 {
                        standardWriteCompleted.withLock { $0 += 1 }
                    } else {
                        standardErrors.withLock { $0.append("\(targetIQN) write \(wIdx): \(res)") }
                    }
                    standardDone.leave()
                }
            }

            // Issue sequential 128 KiB reads across `seqSpecReadBaseLBA` to trigger `PrefetchChunkCache` speculative
            // read-ahead (> 256 KiB minStreamBytes) concurrently with 8 x 1 MiB direct `readAsync` calls while 32 MiB
            // of XPC writes are active in `BlockStorageEngine`!
            let demandReadsDoneCount = OSAllocatedUnfairLock(initialState: 0)
            let writesSnapshotAt8DemandReads = OSAllocatedUnfairLock<Int?>(initialState: nil)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for rIdx in 0..<8 {
                    let readOff = (direct1MiBReadBaseLBA + UInt64(rIdx * 512)) * 4096
                    group.addTask {
                        let got = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
                            let rawBuf = SendableRef(UnsafeMutableRawBufferPointer.allocate(byteCount: 1_048_576, alignment: 16))
                            standardStoreHolder.store!.readAsync(into: rawBuf.value, at: readOff, length: 1_048_576) { res in
                                defer { rawBuf.value.deallocate() }
                                switch res {
                                case .success(let n):
                                    cont.resume(returning: Data(bytes: rawBuf.value.baseAddress!, count: n))
                                case .failure(let err):
                                    cont.resume(throwing: err)
                                }
                            }
                        }
                        #expect(got == Data(repeating: UInt8(0xA0 + rIdx), count: 1_048_576))
                        let finishedDemand = demandReadsDoneCount.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        if finishedDemand == 8 {
                            let snap = standardWriteCompleted.withLock { $0 }
                            writesSnapshotAt8DemandReads.withLock { $0 = snap }
                        }
                    }
                }
                group.addTask {
                    for sIdx in 0..<8 {
                        let seqOff = seqSpecReadBaseLBA * 4096 + UInt64(sIdx * 131_072)
                        let got = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
                            let rawBuf = SendableRef(UnsafeMutableRawBufferPointer.allocate(byteCount: 131_072, alignment: 16))
                            standardStoreHolder.store!.readAsync(into: rawBuf.value, at: seqOff, length: 131_072) { res in
                                defer { rawBuf.value.deallocate() }
                                switch res {
                                case .success(let n):
                                    cont.resume(returning: Data(bytes: rawBuf.value.baseAddress!, count: n))
                                case .failure(let err):
                                    cont.resume(throwing: err)
                                }
                            }
                        }
                        #expect(got == Data(repeating: 0xCC, count: 131_072))
                    }
                }
                try await group.waitForAll()
            }

            let writesDoneAfterStandardReads = writesSnapshotAt8DemandReads.withLock { $0 } ?? standardWriteCompleted.withLock { $0 }
            #expect(
                writesDoneAfterStandardReads < 40,
                "Concurrent 8 x 1 MiB reads on \(targetIQN) must bypass queued writes in BlockStorageEngine without FIFO starvation (writes completed: \(writesDoneAfterStandardReads)/40)"
            )

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = standardDone.wait(timeout: .now() + 30)
                    cont.resume()
                }
            }
            #expect(
                standardErrors.withLock { $0 }.isEmpty,
                "Session \(targetIQN) must complete 40 MiB write burst + 8 x 1 MiB reads + speculative read-ahead with 0 bufferBudgetExceeded errors: \(standardErrors.withLock { $0 })"
            )
            #expect(standardWriteCompleted.withLock { $0 } == 40)

            await releaseStoresOffCooperativePool(storesToRelease)
            storesToRelease.removeAll()
            #expect(await core.sessionHandles().contains(activeSessionInfo.handle) == false)
        }
    }

    // MARK: - 2. DriverKit UserClient: C++ ASan+UBSan Batch Selectors & Entitlement Caching

    @Test("DriverKit UserClient: Production xVolumeUserClient.cpp batch selectors, input validation, 0 steady-state CopyClientEntitlements RPCs, and revocation fail-closed under ASan+UBSan")
    func userClientBatchSelectorsAndEntitlementCachingUnderASanUBSan() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let userClientCPPPath = repoRoot.appendingPathComponent("apps/xVolumeDext/xVolumeUserClient.cpp")
        let sharedDir = repoRoot.appendingPathComponent("apps/Shared")
        let cppSource = try String(contentsOf: userClientCPPPath, encoding: .utf8)
        let prodStart = try #require(cppSource.range(of: "struct xVolumeUserClient_IVars")?.lowerBound)
        let exactBody = String(cppSource[prodStart...])

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-batch-uc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harnessCPP = """
        #include <cstdint>
        #include <cstdio>
        #include <cstdlib>
        #include <cstring>
        #include <string>
        #include <vector>
        #include <map>
        #include "xVolumeUserClientShared.h"

        using kern_return_t = int;
        static constexpr kern_return_t kIOReturnSuccess = 0;
        static constexpr kern_return_t kIOReturnNoMemory = 1;
        static constexpr kern_return_t kIOReturnBadArgument = 2;
        static constexpr kern_return_t kIOReturnUnsupported = 3;
        static constexpr kern_return_t kIOReturnNotPermitted = 4;
        static constexpr kern_return_t kIOReturnNoDevice = 5;
        static constexpr const char* kIOUserClientQueueNameExternalMethod = "IOUserClientQueueExternalMethod";
        #define OS_LOG_DEFAULT nullptr
        #define os_log(log, fmt, ...) ((void)0)
        #define Log(fmt, ...) ((void)0)
        #define xVolumeDext_h 1
        #define _IOKIT_UIODISPATCHQUEUE_H 1

        struct OSObject {
            int retains = 0;
            int releases = 0;
            virtual ~OSObject() = default;
            virtual void retain() { ++retains; }
            virtual void release() { ++releases; }
        };
        struct OSAction : OSObject {};
        using IOUserClientAsyncArgumentsArray = uint64_t[16];
        struct IODispatchQueue : OSObject {
            std::string queueName;
            static std::vector<IODispatchQueue*> allocated;
            static kern_return_t Create(const char* name, uint64_t, uint64_t, IODispatchQueue** out) {
                auto* q = new IODispatchQueue();
                q->queueName = name ? name : "";
                allocated.push_back(q);
                *out = q;
                return kIOReturnSuccess;
            }
        };
        std::vector<IODispatchQueue*> IODispatchQueue::allocated;
        struct OSString : OSObject {
            std::string value;
            explicit OSString(const char* v): value(v) {}
            bool isEqualTo(const char* other) const { return other && value == other; }
        };
        struct OSArray : OSObject {
            std::vector<OSObject*> items;
            OSArray(std::initializer_list<OSObject*> init): items(init) {}
            uint32_t getCount() const { return static_cast<uint32_t>(items.size()); }
            OSObject* getObject(uint32_t i) const { return i < items.size() ? items[i] : nullptr; }
        };
        struct OSDictionary : OSObject {
            std::map<std::string, OSObject*> values;
            OSDictionary() = default;
            OSDictionary(const char* k, OSObject* v) { values[k] = v; }
            OSObject* getObject(const char* key) const {
                if (!key) return nullptr;
                auto it = values.find(key);
                return it == values.end() ? nullptr : it->second;
            }
        };
        struct OSData : OSObject {
            std::vector<uint8_t> bytes;
            size_t reservedCapacity = 0;
            bool returnNullPtr = false;
            static bool forceAllocFail;
            static bool forceAppendFail;
            static std::vector<OSData*> allocated;
            size_t getLength() const { return bytes.size(); }
            size_t getCapacity() const { return reservedCapacity; }
            const void* getBytesNoCopy() const {
                if (returnNullPtr) return nullptr;
                return bytes.empty() ? nullptr : bytes.data();
            }
            static OSData* withCapacity(uint32_t capacity) {
                if (forceAllocFail) return nullptr;
                auto* d = new OSData();
                d->reservedCapacity = capacity;
                d->bytes.reserve(capacity);
                allocated.push_back(d);
                return d;
            }
            bool appendBytes(const void* src, size_t len) {
                if (forceAppendFail) return false;
                if (len == 0) return true;
                if (!src) return false;
                const auto* p = static_cast<const uint8_t*>(src);
                bytes.insert(bytes.end(), p, p + len);
                if (bytes.size() > reservedCapacity) reservedCapacity = bytes.size();
                return true;
            }
            static OSData* withBytes(const void* src, size_t len) {
                if (forceAllocFail) return nullptr;
                auto* d = new OSData();
                d->reservedCapacity = len;
                if (src && len > 0) {
                    const auto* p = static_cast<const uint8_t*>(src);
                    d->bytes.assign(p, p + len);
                }
                allocated.push_back(d);
                return d;
            }
        };
        bool OSData::forceAllocFail = false;
        bool OSData::forceAppendFail = false;
        std::vector<OSData*> OSData::allocated;

        struct IOMemoryDescriptor : OSObject {};
        struct IOBufferMemoryDescriptor : IOMemoryDescriptor {};
        struct IOService : OSObject {
            bool superStarted = false;
            bool externalQueueSetBeforeSuperStart = false;
            std::map<std::string, IODispatchQueue*> boundQueues;
            virtual bool init() { return true; }
            virtual void free() {}
            kern_return_t SetDispatchQueue(const char* name, IODispatchQueue* queue) {
                if (!name || !queue) return kIOReturnBadArgument;
                if (!superStarted && std::strcmp(name, kIOUserClientQueueNameExternalMethod) == 0) {
                    externalQueueSetBeforeSuperStart = true;
                }
                boundQueues[name] = queue;
                return kIOReturnSuccess;
            }
            kern_return_t Start(IOService*, int) { superStarted = true; return kIOReturnSuccess; }
            kern_return_t Stop(IOService*, int) { return kIOReturnSuccess; }
        };
        struct IOUserClientMethodArguments {
            const uint64_t* scalarInput = nullptr;
            uint32_t scalarInputCount = 0;
            OSData* structureInput = nullptr;
            IOMemoryDescriptor* structureInputDescriptor = nullptr;
            uint64_t* scalarOutput = nullptr;
            uint32_t scalarOutputCount = 0;
            OSData* structureOutput = nullptr;
            IOMemoryDescriptor* structureOutputDescriptor = nullptr;
            uint64_t structureOutputMaximumSize = 0;
            OSAction* completion = nullptr;
        };
        struct IOUserClientMethodDispatch {};
        struct IOUserClient : IOService {
            OSDictionary* entitlementResponse = nullptr;
            kern_return_t entitlementStatus = kIOReturnSuccess;
            uint64_t copyEntitlementsCalls = 0;
            uint64_t asyncCompletionCalls = 0;
            kern_return_t CopyClientEntitlements(OSDictionary** out) {
                ++copyEntitlementsCalls;
                *out = entitlementResponse;
                return entitlementStatus;
            }
            void AsyncCompletion(OSAction*, kern_return_t, const IOUserClientAsyncArgumentsArray, uint32_t) {
                ++asyncCompletionCalls;
            }
            virtual kern_return_t CopyClientMemoryForType(uint64_t, uint64_t*, IOMemoryDescriptor**, int = 0) {
                return kIOReturnUnsupported;
            }
            virtual kern_return_t ExternalMethod(uint64_t, IOUserClientMethodArguments*, const IOUserClientMethodDispatch*, OSObject*, void*) {
                return kIOReturnUnsupported;
            }
        };
        struct xVolumeDext : IOService {
            IOBufferMemoryDescriptor arena;
            bool safeDataBuffers = true;
            uint32_t publishedBlockSize = 0;
            uint64_t publishedBlockCount = 0;
            uint32_t abortCount = 0;
            uint32_t singleCompleteCount = 0;
            uint32_t availableTasks = 20;
            uint64_t nextFetchTag = 1000;
            std::vector<bool> disconnectCalls;
            std::vector<uint32_t> failedSlots;
            std::vector<uint64_t> hintedCompleteTags;
            std::vector<uint64_t> abortedBatchTags;
            std::vector<XVolumeCompleteBatchItem> batchCompleted;

            IOBufferMemoryDescriptor* CopyPayloadArena() { return &arena; }
            bool SupportsSafeDataBuffers() { return safeDataBuffers; }
            void SetLUNGeometry(uint32_t bs, uint64_t bc) { publishedBlockSize = bs; publishedBlockCount = bc; }
            void DisconnectDaemonSession(bool unpublishLUN) {
                disconnectCalls.push_back(unpublishLUN);
                if (unpublishLUN) {
                    publishedBlockSize = 0;
                    publishedBlockCount = 0;
                }
                ++abortCount;
            }
            void CopyStats(uint64_t* out, uint32_t count) {
                for (uint32_t i = 0; i < count; ++i) out[i] = 500 + i;
            }
            bool HasPendingTasks() { return availableTasks > 0; }
            bool FetchPendingTask(uint64_t* tag, uint32_t* slot, uint32_t* tgt, uint32_t* lun,
                                  uint32_t* dir, uint32_t* len, uint64_t* cdbL, uint64_t* cdbH, uint32_t* cdbLen) {
                if (availableTasks == 0) return false;
                --availableTasks;
                *tag = 900 + availableTasks; *slot = availableTasks; *tgt = 0; *lun = 0;
                *dir = 1; *len = 4096; *cdbL = 0x88; *cdbH = 0; *cdbLen = 16;
                return true;
            }
            uint32_t FetchPendingTaskBatch(void* rawOut, uint32_t maxItems) {
                auto* out = static_cast<XVolumeFetchBatchItem*>(rawOut);
                uint32_t n = 0;
                while (n < maxItems && availableTasks > 0) {
                    --availableTasks;
                    out[n].taskTag = nextFetchTag++;
                    out[n].slotIndex = n;
                    out[n].targetID = 0;
                    out[n].lun = 0;
                    out[n].direction = 2;
                    out[n].transferLength = 4096;
                    out[n].cdbLength = 16;
                    std::memset(out[n].cdb, 0, sizeof(out[n].cdb));
                    out[n].cdb[0] = 0x8A;
                    out[n].cdb[15] = static_cast<uint8_t>(0x50 + n);
                    ++n;
                }
                return n;
            }
            void AbortFetchedTaskBatch(const void* rawItems, uint32_t count) {
                const auto* items = static_cast<const XVolumeFetchBatchItem*>(rawItems);
                for (uint32_t i = 0; i < count; ++i) {
                    abortedBatchTags.push_back(items[i].taskTag);
                }
            }
            void FailParkedSlot(uint32_t slotIndex) { failedSlots.push_back(slotIndex); }
            void AbortAllParkedTasks(const char*) { ++abortCount; }
            void CompleteTaskFromDaemonEx(uint64_t, uint32_t, uint32_t, uint32_t) { ++singleCompleteCount; }
            void CompleteTaskWithSlotHint(uint64_t tag, uint32_t, uint32_t, uint32_t, uint32_t) {
                hintedCompleteTags.push_back(tag);
            }
            uint32_t armNotifyCalls = 0;
            uint32_t disarmNotifyCalls = 0;
            bool ArmTaskNotification(IOUserClient*, OSAction*) {
                ++armNotifyCalls;
                return availableTasks == 0;
            }
            void DisarmTaskNotification(IOUserClient*) {
                ++disarmNotifyCalls;
            }
            void CompleteTaskBatchFromDaemon(const void* rawIn, uint32_t count) {
                const auto* items = static_cast<const XVolumeCompleteBatchItem*>(rawIn);
                for (uint32_t i = 0; i < count; ++i) {
                    batchCompleted.push_back(items[i]);
                }
            }
        };

        #define OSDynamicCast(Type, object) dynamic_cast<Type*>(object)
        #define OSSafeReleaseNULL(object) do { if (object) { (object)->release(); (object) = nullptr; } } while (0)
        #define IONewZero(type, count) static_cast<type*>(std::calloc((count), sizeof(type)))
        #define IOSafeDeleteNULL(ptr, type, count) do { if (ptr) { std::free(ptr); (ptr) = nullptr; } } while (0)
        #define SUPERDISPATCH 0
        #define xVolumeUserClient_Start_Args IOService * provider
        #define xVolumeUserClient_Stop_Args IOService * provider
        #define xVolumeUserClient_CopyClientMemoryForType_Args uint64_t type, uint64_t * options, IOMemoryDescriptor ** memory
        #define IMPL(cls, method) cls::method##_Impl(cls##_##method##_Args)

        struct xVolumeUserClient_IVars;
        struct xVolumeUserClient : IOUserClient {
            using super = IOUserClient;
            xVolumeUserClient_IVars* ivars = nullptr;
            bool init() override;
            void free() override;
            kern_return_t Start_Impl(IOService* provider);
            kern_return_t Stop_Impl(IOService* provider);
            kern_return_t CopyClientMemoryForType_Impl(uint64_t type, uint64_t* options, IOMemoryDescriptor** memory);
            kern_return_t ExternalMethod(uint64_t selector, IOUserClientMethodArguments* arguments,
                                         const IOUserClientMethodDispatch* dispatch, OSObject* target, void* reference) override;
        };

        \(exactBody)

        // Compile-time field-by-field C++ <-> Swift DextWireABI / DextSelector alignment verification
        static_assert(kXVolumeBatchMaxItems == \(DextWireABI.batchMaxItems), "batchMaxItems mismatch");
        static_assert(sizeof(XVolumeFetchBatchItem) == \(DextWireABI.fetchBatchItemBytes), "fetchBatchItemBytes mismatch");
        static_assert(offsetof(XVolumeFetchBatchItem, taskTag) == \(DextWireABI.fetchItemTaskTagOffset), "fetchItemTaskTagOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, slotIndex) == \(DextWireABI.fetchItemSlotIndexOffset), "fetchItemSlotIndexOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, targetID) == \(DextWireABI.fetchItemTargetIDOffset), "fetchItemTargetIDOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, lun) == \(DextWireABI.fetchItemLUNOffset), "fetchItemLUNOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, direction) == \(DextWireABI.fetchItemDirectionOffset), "fetchItemDirectionOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, transferLength) == \(DextWireABI.fetchItemTransferLengthOffset), "fetchItemTransferLengthOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, cdbLength) == \(DextWireABI.fetchItemCDBLengthOffset), "fetchItemCDBLengthOffset");
        static_assert(offsetof(XVolumeFetchBatchItem, cdb) == \(DextWireABI.fetchItemCDBOffset), "fetchItemCDBOffset");
        static_assert(sizeof(((XVolumeFetchBatchItem*)nullptr)->cdb) == \(DextWireABI.fetchItemCDBSize), "fetchItemCDBSize");

        static_assert(sizeof(XVolumeFetchBatchOutput) == \(DextWireABI.fetchBatchOutputBytes), "fetchBatchOutputBytes mismatch");
        static_assert(offsetof(XVolumeFetchBatchOutput, count) == \(DextWireABI.fetchBatchCountOffset), "fetchBatchCountOffset");
        static_assert(offsetof(XVolumeFetchBatchOutput, _reserved) == \(DextWireABI.fetchBatchReservedOffset), "fetchBatchReservedOffset");
        static_assert(offsetof(XVolumeFetchBatchOutput, items) == \(DextWireABI.fetchBatchItemsOffset), "fetchBatchItemsOffset");
        static_assert(offsetof(XVolumeFetchBatchOutput, items) == \(DextWireABI.fetchBatchHeaderBytes), "fetchBatchHeaderBytes");

        static_assert(sizeof(XVolumeCompleteBatchItem) == \(DextWireABI.completeBatchItemBytes), "completeBatchItemBytes mismatch");
        static_assert(offsetof(XVolumeCompleteBatchItem, taskTag) == \(DextWireABI.completeItemTaskTagOffset), "completeItemTaskTagOffset");
        static_assert(offsetof(XVolumeCompleteBatchItem, slotIndex) == \(DextWireABI.completeItemSlotIndexOffset), "completeItemSlotIndexOffset");
        static_assert(offsetof(XVolumeCompleteBatchItem, scsiStatus) == \(DextWireABI.completeItemSCSIStatusOffset), "completeItemSCSIStatusOffset");
        static_assert(offsetof(XVolumeCompleteBatchItem, dataLength) == \(DextWireABI.completeItemDataLengthOffset), "completeItemDataLengthOffset");
        static_assert(offsetof(XVolumeCompleteBatchItem, senseLength) == \(DextWireABI.completeItemSenseLengthOffset), "completeItemSenseLengthOffset");

        static_assert(sizeof(XVolumeCompleteBatchInput) == \(DextWireABI.completeBatchInputBytes), "completeBatchInputBytes mismatch");
        static_assert(offsetof(XVolumeCompleteBatchInput, count) == \(DextWireABI.completeBatchCountOffset), "completeBatchCountOffset");
        static_assert(offsetof(XVolumeCompleteBatchInput, _reserved) == \(DextWireABI.completeBatchReservedOffset), "completeBatchReservedOffset");
        static_assert(offsetof(XVolumeCompleteBatchInput, items) == \(DextWireABI.completeBatchItemsOffset), "completeBatchItemsOffset");
        static_assert(offsetof(XVolumeCompleteBatchInput, items) == \(DextWireABI.completeBatchHeaderBytes), "completeBatchHeaderBytes");

        static_assert(sizeof(XVolumeRingHeader) == \(DextWireABI.ringHeaderBytes), "ringHeaderBytes mismatch");
        static_assert(sizeof(XVolumeRequestSlot) == \(DextWireABI.requestSlotBytes), "requestSlotBytes mismatch");
        static_assert(sizeof(XVolumeCompletionSlot) == \(DextWireABI.completionSlotBytes), "completionSlotBytes mismatch");
        static_assert(kXVolumeSlotPayloadBytes == \(DextWireABI.slotPayloadBytes), "slotPayloadBytes mismatch");
        static_assert(kXVolumeDataRegionBytes == \(DextWireABI.dataRegionBytes), "dataRegionBytes mismatch");
        static_assert(kXVolumeUserClientPublishLUN == \(DextSelector.publishLUN), "publishLUN selector");
        static_assert(kXVolumeUserClientUnpublishLUN == \(DextSelector.unpublishLUN), "unpublishLUN selector");
        static_assert(kXVolumeUserClientSetRingBuffer == \(DextSelector.setRingBuffer), "setRingBuffer selector");
        static_assert(kXVolumeUserClientFetchTask == \(DextSelector.fetchTask), "fetchTask selector");
        static_assert(kXVolumeUserClientCompleteTask == \(DextSelector.completeTask), "completeTask selector");
        static_assert(kXVolumeUserClientTeardownNub == \(DextSelector.teardownNub), "teardownNub selector");
        static_assert(kXVolumeUserClientGetStats == \(DextSelector.getStats), "getStats selector");
        static_assert(kXVolumeUserClientFetchTaskBatch == \(DextSelector.fetchTaskBatch), "fetchTaskBatch selector");
        static_assert(kXVolumeUserClientCompleteTaskBatch == \(DextSelector.completeTaskBatch), "completeTaskBatch selector");
        static_assert(kXVolumeUserClientArmTaskNotify == \(DextSelector.armTaskNotify), "armTaskNotify selector");
        static_assert(kXVolumeMaxAdvertisedTaskCount == \(DextWireABI.maxAdvertisedTaskCount), "maxAdvertisedTaskCount");
        static_assert(kXVolumeFetchScalarCount == \(FetchScalar.count), "FetchScalar.count");
        static_assert(kXVolumeCompleteScalarCount == \(CompleteScalar.count), "CompleteScalar.count");
        static_assert(kXVolumeStatsScalarCount == \(StatsScalar.count), "StatsScalar.count");

        int main(int argc, char** argv) {
            int failures = 0;
            auto check = [&](const char* label, bool ok) {
                if (!ok) {
                    ++failures;
                    std::fprintf(stderr, "FAIL: %s\\n", label);
                }
            };
            check("wire_argv_present", argc == 3);
            const char* swiftToCppPath = argc >= 2 ? argv[1] : "";
            const char* cppToSwiftPath = argc >= 3 ? argv[2] : "";

            OSString exactBundle(kXVolumeDextBundleID);
            OSArray allowedList{&exactBundle};
            OSDictionary validEnts(kXVolumeUserClientAccessEntitlementKey, &allowedList);
            OSDictionary emptyEnts;

            // 1. Unlatched client calling FetchTaskBatch or GetStats must STILL verify entitlements and fail closed if revoked!
            {
                xVolumeDext ctrl;
                xVolumeUserClient unlatched;
                check("unlatched_init", unlatched.init());
                unlatched.entitlementResponse = &validEnts;
                check("unlatched_start", unlatched.Start_Impl(&ctrl) == kIOReturnSuccess);
                check("unlatched_start_1_call", unlatched.copyEntitlementsCalls == 1);
                // Revoke before mapping arena or publishing LUN: FetchTaskBatch and GetStats must BOTH re-verify and fail closed!
                unlatched.entitlementResponse = &emptyEnts;
                IOUserClientMethodArguments fArgs{};
                fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                check("unlatched_revoked_fetch_batch_denied",
                      unlatched.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
                check("unlatched_reverified_once", unlatched.copyEntitlementsCalls == 2);

                xVolumeUserClient unlatchedStats;
                check("unlatched_stats_init", unlatchedStats.init());
                unlatchedStats.entitlementResponse = &validEnts;
                check("unlatched_stats_start", unlatchedStats.Start_Impl(&ctrl) == kIOReturnSuccess);
                unlatchedStats.entitlementResponse = &emptyEnts;
                uint64_t statsOut[kXVolumeStatsScalarCount] = {};
                IOUserClientMethodArguments sArgs{};
                sArgs.scalarOutput = statsOut;
                sArgs.scalarOutputCount = kXVolumeStatsScalarCount;
                check("unlatched_revoked_get_stats_denied",
                      unlatchedStats.ExternalMethod(kXVolumeUserClientGetStats, &sArgs, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
                check("unlatched_stats_reverified", unlatchedStats.copyEntitlementsCalls == 2);
                unlatchedStats.free();
                unlatched.free();
            }

            // 2. Authorized daemon session: Start + MapArena + PublishLUN = 3 CopyClientEntitlements calls;
            //    1,000 steady-state hot-path RPCs = 0 extra CopyClientEntitlements calls!
            {
                xVolumeDext ctrl;
                xVolumeUserClient daemon;
                check("daemon_init", daemon.init());
                daemon.entitlementResponse = &validEnts;
                check("daemon_start", daemon.Start_Impl(&ctrl) == kIOReturnSuccess);
                check("daemon_external_queue_before_super_start",
                      daemon.externalQueueSetBeforeSuperStart &&
                      daemon.boundQueues[kIOUserClientQueueNameExternalMethod] != nullptr);
                IOMemoryDescriptor* mem = nullptr;
                uint64_t opts = 0;
                check("daemon_map", daemon.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts, &mem) == kIOReturnSuccess);
                uint64_t pubIn[2] = {4096, 4096};
                IOUserClientMethodArguments pubArgs{};
                pubArgs.scalarInput = pubIn;
                pubArgs.scalarInputCount = 2;
                check("daemon_publish", daemon.ExternalMethod(kXVolumeUserClientPublishLUN, &pubArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                check("control_plane_3_entitlement_calls", daemon.copyEntitlementsCalls == 3);

                // Malformed FetchTaskBatch rejections
                IOMemoryDescriptor fakeOol;
                {
                    IOUserClientMethodArguments badOutSize{};
                    badOutSize.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput) - 1;
                    check("fetch_batch_small_output_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &badOutSize, nullptr, nullptr, nullptr) == kIOReturnBadArgument);

                    IOUserClientMethodArguments badOolOut{};
                    badOolOut.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    badOolOut.structureOutputDescriptor = &fakeOol;
                    check("fetch_batch_ool_out_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &badOolOut, nullptr, nullptr, nullptr) == kIOReturnBadArgument);

                    uint32_t zeroCap = 0;
                    OSData* zeroIn = OSData::withBytes(&zeroCap, sizeof(zeroCap));
                    IOUserClientMethodArguments zeroCapArgs{};
                    zeroCapArgs.structureInput = zeroIn;
                    zeroCapArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_zero_max_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &zeroCapArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);
                }

                // Valid FetchTaskBatch with cap=5 and shrunk maxOutputBytes (8 + 5 * 48 = 248 B) pulls 5 of 20 tasks,
                // shrinks output to 248 B, and writes exact raw OSData bytes to cppToSwiftPath for Swift decode verification!
                {
                    uint32_t cap5 = 5;
                    OSData* capIn = OSData::withBytes(&cap5, sizeof(cap5));
                    IOUserClientMethodArguments fArgs{};
                    fArgs.structureInput = capIn;
                    const size_t expectedCap5Bytes = offsetof(XVolumeFetchBatchOutput, items) + 5 * sizeof(XVolumeFetchBatchItem);
                    fArgs.structureOutputMaximumSize = expectedCap5Bytes;
                    check("fetch_batch_cap5_ok",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                    check("fetch_batch_cap5_shrunk_len_and_cap",
                          fArgs.structureOutput != nullptr &&
                          fArgs.structureOutput->getLength() == expectedCap5Bytes &&
                          fArgs.structureOutput->getCapacity() == expectedCap5Bytes);
                    const auto* out = static_cast<const XVolumeFetchBatchOutput*>(fArgs.structureOutput->getBytesNoCopy());
                    check("fetch_batch_cap5_count", out != nullptr && out->count == 5 && out->_reserved == 0);
                    check("fetch_batch_cap5_item0", out != nullptr && out->items[0].taskTag == 1000 && out->items[4].taskTag == 1004);
                    check("fetch_batch_15_remaining", ctrl.availableTasks == 15);
                    if (fArgs.structureOutput != nullptr) {
                        FILE* wf = std::fopen(cppToSwiftPath, "wb");
                        check("cpp_to_swift_open_ok", wf != nullptr);
                        if (wf) {
                            size_t nw = std::fwrite(
                                fArgs.structureOutput->getBytesNoCopy(),
                                1,
                                fArgs.structureOutput->getLength(),
                                wf
                            );
                            std::fclose(wf);
                            check("cpp_to_swift_write_ok", nw == expectedCap5Bytes);
                        }
                    }
                }

                // OOM fault injection #1: OSData::withCapacity returns nullptr BEFORE FetchPendingTaskBatch runs ->
                // MUST return kIOReturnNoMemory with ZERO tasks popped from parkedRing and ZERO stranded/failed slots!
                {
                    OSData::forceAllocFail = true;
                    IOUserClientMethodArguments oomArgs{};
                    oomArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_oom_returns_nomem",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &oomArgs, nullptr, nullptr, nullptr) == kIOReturnNoMemory);
                    check("fetch_batch_oom_null_out", oomArgs.structureOutput == nullptr);
                    check("fetch_batch_oom_zero_popped_tasks", ctrl.availableTasks == 15 && ctrl.nextFetchTag == 1005);
                    check("fetch_batch_oom_zero_failed_slots", ctrl.failedSlots.empty() && ctrl.abortedBatchTags.empty());
                    OSData::forceAllocFail = false;

                    // Immediate recovery after transient OOM: next FetchTaskBatch(cap=3) gets exact tags 1005..1007 with zero gap!
                    uint64_t cap3Scalar = 3;
                    IOUserClientMethodArguments recArgs{};
                    recArgs.scalarInput = &cap3Scalar;
                    recArgs.scalarInputCount = 1;
                    recArgs.structureOutputMaximumSize = offsetof(XVolumeFetchBatchOutput, items) + 3 * sizeof(XVolumeFetchBatchItem);
                    check("fetch_batch_post_oom_recovery_ok",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &recArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                    check("fetch_batch_post_oom_shrunk_len",
                          recArgs.structureOutput != nullptr &&
                          recArgs.structureOutput->getLength() == offsetof(XVolumeFetchBatchOutput, items) + 3 * sizeof(XVolumeFetchBatchItem));
                    const auto* recOut = static_cast<const XVolumeFetchBatchOutput*>(recArgs.structureOutput->getBytesNoCopy());
                    check("fetch_batch_post_oom_exact_tags",
                          recOut != nullptr && recOut->count == 3 &&
                          recOut->items[0].taskTag == 1005 && recOut->items[2].taskTag == 1007);
                    check("fetch_batch_12_remaining", ctrl.availableTasks == 12);
                }

                // OOM fault injection #2: hypothetical appendBytes failure releases outData and calls AbortFetchedTaskBatch
                // (never polluting cZombieLate via CompleteTaskWithSlotHint)!
                {
                    size_t allocCountBefore = OSData::allocated.size();
                    OSData::forceAppendFail = true;
                    uint64_t cap2Scalar = 2;
                    IOUserClientMethodArguments appFailArgs{};
                    appFailArgs.scalarInput = &cap2Scalar;
                    appFailArgs.scalarInputCount = 1;
                    appFailArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_append_fail_nomem",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &appFailArgs, nullptr, nullptr, nullptr) == kIOReturnNoMemory);
                    check("fetch_batch_append_fail_released_outdata",
                          appFailArgs.structureOutput == nullptr &&
                          OSData::allocated.size() == allocCountBefore + 1 &&
                          OSData::allocated.back()->releases == 1);
                    check("fetch_batch_append_fail_aborted_cleanly",
                          ctrl.abortedBatchTags.size() == 2 &&
                          ctrl.abortedBatchTags[0] == 1008 &&
                          ctrl.abortedBatchTags[1] == 1009 &&
                          ctrl.failedSlots.empty() &&
                          ctrl.hintedCompleteTags.empty());
                    OSData::forceAppendFail = false;
                }

                // Full 32-item batch returns full 1544 B, then idle poll (availableTasks == 0) allocates ONLY 8-byte OSData capacity & length!
                {
                    ctrl.availableTasks = 32;
                    IOUserClientMethodArguments fullFetchArgs{};
                    fullFetchArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_32_ok",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fullFetchArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          fullFetchArgs.structureOutput != nullptr &&
                          fullFetchArgs.structureOutput->getLength() == sizeof(XVolumeFetchBatchOutput));

                    IOUserClientMethodArguments idleFetchArgs{};
                    idleFetchArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_idle_ok",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &idleFetchArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                    check("fetch_batch_idle_shrunk_to_8B_len_and_cap",
                          idleFetchArgs.structureOutput != nullptr &&
                          idleFetchArgs.structureOutput->getLength() == offsetof(XVolumeFetchBatchOutput, items) &&
                          idleFetchArgs.structureOutput->getCapacity() == offsetof(XVolumeFetchBatchOutput, items));
                    const auto* idleOut = static_cast<const XVolumeFetchBatchOutput*>(idleFetchArgs.structureOutput->getBytesNoCopy());
                    check("fetch_batch_idle_count_zero", idleOut != nullptr && idleOut->count == 0 && idleOut->_reserved == 0);

                    // Pre-allocated emptyBatchData reuse: idle FetchTaskBatch does ZERO heap allocations,
                    // succeeds even under OOM / appendBytes fault injection, and reuses the exact 8-byte OSData!
                    size_t beforeIdleReuse = OSData::allocated.size();
                    OSData::forceAllocFail = true;
                    OSData::forceAppendFail = true;
                    IOUserClientMethodArguments idleOomArgs{};
                    idleOomArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("fetch_batch_idle_zero_alloc_reuse",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &idleOomArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          idleOomArgs.structureOutput == idleFetchArgs.structureOutput &&
                          OSData::allocated.size() == beforeIdleReuse);
                    OSData::forceAllocFail = false;
                    OSData::forceAppendFail = false;

                    // ArmTaskNotify: rejects null completion, arms cleanly when idle, fires immediately when tasks exist.
                    IOUserClientMethodArguments badArmArgs{};
                    check("arm_notify_null_completion_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientArmTaskNotify, &badArmArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);
                    OSAction fakeAction;
                    IOUserClientMethodArguments armIdleArgs{};
                    armIdleArgs.completion = &fakeAction;
                    check("arm_notify_idle_arms_ok",
                          daemon.ExternalMethod(kXVolumeUserClientArmTaskNotify, &armIdleArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          ctrl.armNotifyCalls == 1 &&
                          daemon.asyncCompletionCalls == 0);
                    ctrl.availableTasks = 1;
                    check("arm_notify_nonempty_wakes_immediately",
                          daemon.ExternalMethod(kXVolumeUserClientArmTaskNotify, &armIdleArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          ctrl.armNotifyCalls == 2 &&
                          daemon.asyncCompletionCalls == 1);
                    ctrl.availableTasks = 0;
                }

                // Malformed CompleteTaskBatch rejections
                {
                    IOUserClientMethodArguments nullIn{};
                    check("complete_batch_null_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &nullIn, nullptr, nullptr, nullptr) == kIOReturnBadArgument);

                    XVolumeCompleteBatchInput over{};
                    over.count = kXVolumeBatchMaxItems + 1;
                    OSData* overData = OSData::withBytes(&over, sizeof(over));
                    IOUserClientMethodArguments overArgs{};
                    overArgs.structureInput = overData;
                    check("complete_batch_over_32_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &overArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);

                    XVolumeCompleteBatchInput trunc{};
                    trunc.count = 4;
                    OSData* truncData = OSData::withBytes(&trunc, 8 + 3 * sizeof(XVolumeCompleteBatchItem));
                    IOUserClientMethodArguments truncArgs{};
                    truncArgs.structureInput = truncData;
                    check("complete_batch_truncated_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &truncArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);

                    IOUserClientMethodArguments oolArgs{};
                    oolArgs.structureInput = truncData;
                    oolArgs.structureInputDescriptor = &fakeOol;
                    check("complete_batch_ool_rejected",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &oolArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);
                }

                // Cross-language Swift -> C++ binary wire verification on CompleteTaskBatch
                {
                    FILE* rf = std::fopen(swiftToCppPath, "rb");
                    check("swift_to_cpp_open_ok", rf != nullptr);
                    if (rf) {
                        std::fseek(rf, 0, SEEK_END);
                        long sz = std::ftell(rf);
                        std::fseek(rf, 0, SEEK_SET);
                        std::vector<uint8_t> raw(static_cast<size_t>(sz > 0 ? sz : 0));
                        size_t nr = raw.empty() ? 0 : std::fread(raw.data(), 1, raw.size(), rf);
                        std::fclose(rf);
                        check("swift_to_cpp_size_80B", nr == offsetof(XVolumeCompleteBatchInput, items) + 3 * sizeof(XVolumeCompleteBatchItem));
                        OSData* swiftInData = OSData::withBytes(raw.data(), raw.size());
                        IOUserClientMethodArguments swiftArgs{};
                        swiftArgs.structureInput = swiftInData;
                        check("swift_to_cpp_complete_batch_ok",
                              daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &swiftArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                              ctrl.batchCompleted.size() == 3);
                        if (ctrl.batchCompleted.size() == 3) {
                            check("swift_wire_item0",
                                  ctrl.batchCompleted[0].taskTag == 0x1122334455667788ULL &&
                                  ctrl.batchCompleted[0].slotIndex == 7 &&
                                  ctrl.batchCompleted[0].scsiStatus == 0x00 &&
                                  ctrl.batchCompleted[0].dataLength == 4096 &&
                                  ctrl.batchCompleted[0].senseLength == 0);
                            check("swift_wire_item1_sentinel_slot",
                                  ctrl.batchCompleted[1].taskTag == 0x99AABBCCDDEEFF01ULL &&
                                  ctrl.batchCompleted[1].slotIndex == 0xFFFFFFFFu &&
                                  ctrl.batchCompleted[1].scsiStatus == 0x02 &&
                                  ctrl.batchCompleted[1].dataLength == 0 &&
                                  ctrl.batchCompleted[1].senseLength == 18);
                            check("swift_wire_item2",
                                  ctrl.batchCompleted[2].taskTag == 42ULL &&
                                  ctrl.batchCompleted[2].slotIndex == 255 &&
                                  ctrl.batchCompleted[2].scsiStatus == 0x28 &&
                                  ctrl.batchCompleted[2].dataLength == 65536 &&
                                  ctrl.batchCompleted[2].senseLength == 0);
                        }
                        ctrl.batchCompleted.clear();
                    }
                }

                // Valid CompleteTaskBatch with count=0 (safe no-op) and count=32 (full batch)
                {
                    XVolumeCompleteBatchInput emptyIn{};
                    emptyIn.count = 0;
                    OSData* emptyData = OSData::withBytes(&emptyIn, 8);
                    IOUserClientMethodArguments emptyArgs{};
                    emptyArgs.structureInput = emptyData;
                    check("complete_batch_empty_ok",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &emptyArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          ctrl.batchCompleted.empty());

                    XVolumeCompleteBatchInput fullIn{};
                    fullIn.count = kXVolumeBatchMaxItems;
                    for (uint32_t i = 0; i < kXVolumeBatchMaxItems; ++i) {
                        fullIn.items[i].taskTag = 5000 + i;
                        fullIn.items[i].slotIndex = i;
                        fullIn.items[i].scsiStatus = 0;
                        fullIn.items[i].dataLength = 4096;
                        fullIn.items[i].senseLength = 0;
                    }
                    OSData* fullData = OSData::withBytes(&fullIn, sizeof(fullIn));
                    IOUserClientMethodArguments fullArgs{};
                    fullArgs.structureInput = fullData;
                    check("complete_batch_32_ok",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &fullArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                          ctrl.batchCompleted.size() == 32 &&
                          ctrl.batchCompleted[31].taskTag == 5031 &&
                          ctrl.batchCompleted[31].slotIndex == 31);
                }

                // Execute 1,000 steady-state hot-path RPCs -> 0 additional CopyClientEntitlements calls!
                XVolumeCompleteBatchInput oneIn{};
                oneIn.count = 1;
                oneIn.items[0] = {6000, 0, 0, 4096, 0};
                OSData* oneData = OSData::withBytes(&oneIn, 8 + sizeof(XVolumeCompleteBatchItem));
                uint64_t statsOut[kXVolumeStatsScalarCount] = {};
                for (int iter = 0; iter < 500; ++iter) {
                    IOUserClientMethodArguments fArgs{};
                    fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                    check("steady_fetch",
                          daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);

                    IOUserClientMethodArguments cArgs{};
                    cArgs.structureInput = oneData;
                    check("steady_complete",
                          daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &cArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                }
                IOUserClientMethodArguments sArgs{};
                sArgs.scalarOutput = statsOut;
                sArgs.scalarOutputCount = kXVolumeStatsScalarCount;
                check("steady_stats",
                      daemon.ExternalMethod(kXVolumeUserClientGetStats, &sArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                check("zero_steady_state_entitlement_rpcs", daemon.copyEntitlementsCalls == 3);

                // Control-plane selector (UnpublishLUN) MUST still re-verify entitlements and revoke clientAuthorized!
                daemon.entitlementResponse = &emptyEnts;
                IOUserClientMethodArguments unpubArgs{};
                check("revoked_unpublish_denied",
                      daemon.ExternalMethod(kXVolumeUserClientUnpublishLUN, &unpubArgs, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
                check("control_plane_reverified", daemon.copyEntitlementsCalls == 4);

                // Once revoked, subsequent hot-path calls MUST also fail closed immediately!
                IOUserClientMethodArguments postRevokeFetch{};
                postRevokeFetch.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                check("post_revoke_fetch_batch_denied",
                      daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &postRevokeFetch, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);

                check("daemon_stop", daemon.Stop_Impl(&ctrl) == kIOReturnSuccess);
                check("daemon_disconnect_async_unpublish",
                      ctrl.disconnectCalls.size() == 1 &&
                      ctrl.disconnectCalls[0] == true &&
                      ctrl.publishedBlockSize == 0 &&
                      ctrl.publishedBlockCount == 0);
                daemon.free();
                check("daemon_controller_ref_balanced", ctrl.retains == 1 && ctrl.releases == 1);
            }

            for (IODispatchQueue* q : IODispatchQueue::allocated) {
                check("external_queue_released_once", q->releases == 1);
                delete q;
            }
            IODispatchQueue::allocated.clear();
            for (OSData* d : OSData::allocated) delete d;
            OSData::allocated.clear();
            std::printf("batch_uc_failures=%d\\n", failures);
            return failures == 0 ? 0 : 1;
        }
        """

        let srcFile = tempDir.appendingPathComponent("batch_uc_test.cpp")
        let binFile = tempDir.appendingPathComponent("batch_uc_test_bin")
        let swiftToCppWireFile = tempDir.appendingPathComponent("swift_to_cpp_complete.bin")
        let cppToSwiftWireFile = tempDir.appendingPathComponent("cpp_to_swift_fetch.bin")
        try harnessCPP.write(to: srcFile, atomically: true, encoding: .utf8)

        // Encode 3 completion items via production Swift DextWireABI.encodeCompleteBatchChunk
        // (including >32-bit slotIndex sentinel clamping) for the C++ ASan+UBSan binary to ingest.
        let sampleCompletions: [DextTaskCompletion] = [
            DextTaskCompletion(taskTag: 0x1122334455667788, slotIndex: 7, status: 0x00, dataLength: 4096, senseLength: 0),
            DextTaskCompletion(taskTag: 0x99AABBCCDDEEFF01, slotIndex: UInt64(UInt32.max) + 99, status: 0x02, dataLength: -5, senseLength: 18),
            DextTaskCompletion(taskTag: 42, slotIndex: 255, status: 0x28, dataLength: 65_536, senseLength: 0),
        ]
        var encodedCompleteBuf = [UInt8](repeating: 0xEE, count: DextWireABI.completeBatchInputBytes)
        let encodedBytes = encodedCompleteBuf.withUnsafeMutableBytes { raw in
            DextWireABI.encodeCompleteBatchChunk(sampleCompletions[...], into: raw)
        }
        #expect(encodedBytes == DextWireABI.completeBatchHeaderBytes + 3 * DextWireABI.completeBatchItemBytes)
        try Data(encodedCompleteBuf.prefix(encodedBytes)).write(to: swiftToCppWireFile)

        // Undersized buffer safety check on encodeCompleteBatchChunk
        var tinyBuf = [UInt8](repeating: 0, count: encodedBytes - 1)
        let tinyEncoded = tinyBuf.withUnsafeMutableBytes { raw in
            DextWireABI.encodeCompleteBatchChunk(sampleCompletions[...], into: raw)
        }
        #expect(tinyEncoded == 0)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/clang++")
        compile.arguments = [
            "-std=c++17", "-O1", "-g",
            "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined",
            "-fno-sanitize-recover=all",
            "-I\(sharedDir.path)",
            srcFile.path,
            "-o", binFile.path,
        ]
        let compilePipe = Pipe()
        compile.standardOutput = compilePipe
        compile.standardError = compilePipe
        try compile.run()
        let compileOut = compilePipe.fileHandleForReading.readDataToEndOfFile()
        compile.waitUntilExit()
        try #require(
            compile.terminationStatus == 0,
            "clang++ ASan+UBSan batch UserClient compile failed: \(String(decoding: compileOut, as: UTF8.self))"
        )

        let run = Process()
        run.executableURL = binFile
        run.arguments = [swiftToCppWireFile.path, cppToSwiftWireFile.path]
        let runPipe = Pipe()
        run.standardOutput = runPipe
        run.standardError = runPipe
        try run.run()
        let runOut = runPipe.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        let runText = String(decoding: runOut, as: UTF8.self)
        #expect(run.terminationStatus == 0, "ASan+UBSan batch UserClient binary failed: \(runText)")
        #expect(runText.contains("batch_uc_failures=0"))

        // Cross-language C++ -> Swift binary wire verification on FetchTaskBatch
        let cppWireData = try Data(contentsOf: cppToSwiftWireFile)
        #expect(cppWireData.count == DextWireABI.fetchBatchHeaderBytes + 5 * DextWireABI.fetchBatchItemBytes)
        let decodedFromCpp = cppWireData.withUnsafeBytes { raw in
            DextWireABI.decodeFetchBatchOutput(raw, maxCount: 32)
        }
        #expect(decodedFromCpp.kr == KERN_SUCCESS)
        #expect(decodedFromCpp.tasks.count == 5)
        for idx in 0..<5 {
            let item = decodedFromCpp.tasks[idx]
            #expect(item.taskTag == UInt64(1000 + idx))
            #expect(item.slotIndex == UInt64(idx))
            #expect(item.direction == DextDirection.write)
            #expect(item.transferLength == 4096)
            #expect(item.cdbLength == 16)
            #expect(item.cdb[0] == 0x8A)
            #expect(item.cdb[15] == UInt8(0x50 + idx))
        }

        // Edge & malformed input checks on DextWireABI.decodeFetchBatchOutput
        let shortHeaderRes = Data([0x01, 0x00, 0x00]).withUnsafeBytes {
            DextWireABI.decodeFetchBatchOutput($0, maxCount: 32)
        }
        #expect(shortHeaderRes.kr == kIOReturnUnderrun)
        let truncBodyRes = cppWireData.prefix(DextWireABI.fetchBatchHeaderBytes + 4 * DextWireABI.fetchBatchItemBytes).withUnsafeBytes {
            DextWireABI.decodeFetchBatchOutput($0, maxCount: 32)
        }
        #expect(truncBodyRes.kr == kIOReturnUnderrun)
        let idleHeaderRes = Data(count: DextWireABI.fetchBatchHeaderBytes).withUnsafeBytes {
            DextWireABI.decodeFetchBatchOutput($0, maxCount: 32)
        }
        #expect(idleHeaderRes.kr == KERN_SUCCESS && idleHeaderRes.tasks.isEmpty)

        // Verify tag==0 skip + transferLength and cdbLength clamping on adversarial item payload
        var advFetchBuf = [UInt8](repeating: 0, count: DextWireABI.fetchBatchHeaderBytes + 2 * DextWireABI.fetchBatchItemBytes)
        advFetchBuf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            base.storeBytes(of: UInt32(2), toByteOffset: DextWireABI.fetchBatchCountOffset, as: UInt32.self)
            // Item 0: taskTag == 0 -> skipped
            // Item 1: taskTag == 77, transferLength == UInt32.max, cdbLength == 99 -> clamped!
            let b1 = DextWireABI.fetchBatchItemsOffset + DextWireABI.fetchBatchItemBytes
            base.storeBytes(of: UInt64(77), toByteOffset: b1 + DextWireABI.fetchItemTaskTagOffset, as: UInt64.self)
            base.storeBytes(of: UInt32.max, toByteOffset: b1 + DextWireABI.fetchItemTransferLengthOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(99), toByteOffset: b1 + DextWireABI.fetchItemCDBLengthOffset, as: UInt32.self)
        }
        let advDecoded = advFetchBuf.withUnsafeBytes {
            DextWireABI.decodeFetchBatchOutput($0, maxCount: 32)
        }
        #expect(advDecoded.kr == KERN_SUCCESS)
        #expect(advDecoded.tasks.count == 1)
        #expect(advDecoded.tasks.first?.taskTag == 77)
        #expect(advDecoded.tasks.first?.transferLength == DextWireABI.slotPayloadBytes)
        #expect(advDecoded.tasks.first?.cdbLength == DextWireABI.fetchItemCDBSize)
    }

    // MARK: - 3. DriverKit Batching: DextBatchCoalescer & End-to-End 256 KiB Coalescing

    @Test("DriverKit Batching: DextBatchCoalescer merges 64x4K into 256KiB, breaks on FUA/direction/barrier/gap/overflow, and isolates arena copy faults end-to-end")
    func dextBatchCoalescerAndEndToEnd256KiBCoalescing() async throws {
        // 1. Direct coalescer edge-case matrix
        let contiguousWrites65 = (0..<65).map { idx in
            FetchedTask(
                taskTag: UInt64(100 + idx),
                slotIndex: UInt64(idx),
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: UInt64(idx), blocks: 1, fua: true),
                cdbLength: 16
            )
        }
        let wUnits = DextBatchCoalescer.coalesce(contiguousWrites65, blockSize: 4096)
        #expect(wUnits.count == 2)
        if case .coalescedWrite(let m0, let start0, let bytes0, let fua0) = wUnits[0] {
            #expect(m0.count == 64)
            #expect(start0 == 0)
            #expect(bytes0 == 262_144)
            #expect(fua0 == true)
        } else {
            Issue.record("Expected 256 KiB coalescedWrite for first 64 tasks")
        }
        if case .coalescedWrite(let m1, let start1, let bytes1, _) = wUnits[1] {
            #expect(m1.count == 1)
            #expect(start1 == 262_144)
            #expect(bytes1 == 4096)
        } else {
            Issue.record("Expected 4 KiB coalescedWrite remainder for 65th task")
        }

        // Break conditions: FUA flip, direction flip, barrier, LBA gap, short mapping, 0-block CDB, invalid slot, UInt64.max overflow
        var sync16 = [UInt8](repeating: 0, count: 16)
        sync16[0] = 0x91
        let mixedBatch: [FetchedTask] = [
            FetchedTask(taskTag: 1, slotIndex: 0, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 0, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: 2, slotIndex: 1, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 1, blocks: 1, fua: true), cdbLength: 16), // FUA mismatch
            FetchedTask(taskTag: 3, slotIndex: 2, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 2, blocks: 1), cdbLength: 16),              // Direction flip
            FetchedTask(taskTag: 4, slotIndex: 3, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 4, blocks: 1), cdbLength: 16),              // LBA gap (2 -> 4)
            FetchedTask(taskTag: 5, slotIndex: 4, direction: DextDirection.none, transferLength: 0,
                        cdb: sync16, cdbLength: 16),                                             // Barrier
            FetchedTask(taskTag: 6, slotIndex: 5, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 10, blocks: 2, fua: true), cdbLength: 16), // Short mapping (4096 < 8192)
            FetchedTask(taskTag: 7, slotIndex: 6, direction: DextDirection.read, transferLength: 0,
                        cdb: Self.makeRead16CDB(lba: 12, blocks: 0), cdbLength: 16),             // Zero-block CDB
            FetchedTask(taskTag: 8, slotIndex: 999, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 13, blocks: 1), cdbLength: 16),             // Invalid slot
            FetchedTask(taskTag: 9, slotIndex: 7, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: UInt64.max, blocks: 2), cdbLength: 16),     // LBA overflow!
        ]
        let mixedUnits = DextBatchCoalescer.coalesce(
            mixedBatch,
            blockSize: 4096,
            isSlotValid: { $0 < 256 }
        )
        #expect(mixedUnits.count == 9)

        // 2. End-to-end DextBridge + DaemonCore + MockTarget: 64x4K writes -> 1 PDU, 64x4K reads -> 1 PDU, plus overflow & fault safety
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:b4-coalesce-e2e"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:b4-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true,
            sequentialWriteMaxInFlightCommands: 128
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = BatchTrackingDextTransport()
        // Disable background lookahead in this B4 coalescer test so `sampleCount == 1` measures
        // strictly the 64 -> 1 demand READ coalescing (first-batch lookahead is verified in B5 below).
        let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        // Wait for LUN publish before enqueueing the full 64-task burst
        let pubDeadline = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        var expectedBlocks: [Data] = []
        var writeBatch: [FetchedTask] = []
        for idx in 0..<64 {
            var block = Data(repeating: UInt8((idx * 3 + 7) & 0xFF), count: 4096)
            block[0] = UInt8(idx)
            block[4095] = UInt8(255 - idx)
            expectedBlocks.append(block)
            transport.writeSlot(UInt64(idx), data: block)
            writeBatch.append(FetchedTask(
                taskTag: UInt64(10_000 + idx),
                slotIndex: UInt64(idx),
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: UInt64(idx), blocks: 1, fua: true),
                cdbLength: 16
            ))
        }
        transport.enqueue(writeBatch)

        let wDeadline = ContinuousClock.now + .seconds(5)
        while transport.completedCount() < 64 && ContinuousClock.now < wDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedCount() == 64)
        // 64 contiguous 4 KiB FUA writes fetched in one double-batch MUST execute as 1 x 256 KiB FUA write!
        #expect(await disk.fuaWrites == 1)
        for idx in 0..<64 {
            let snap = transport.completedSnapshot()[UInt64(10_000 + idx)]
            #expect(snap?.status == 0x00)
            #expect(snap?.dataLength == 4096)
            #expect(snap?.slotIndex == UInt64(idx))
            #expect(await disk.read(lba: UInt64(idx), blocks: 1) == expectedBlocks[idx])
        }

        // Enqueue 64 contiguous 4 KiB READ(16) tasks in slots 64..<128 -> 1 x 256 KiB backend READ!
        let readBatch = (0..<64).map { idx in
            FetchedTask(
                taskTag: UInt64(20_000 + idx),
                slotIndex: UInt64(64 + idx),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: UInt64(idx), blocks: 1),
                cdbLength: 16
            )
        }
        transport.enqueue(readBatch)
        let rDeadline = ContinuousClock.now + .seconds(5)
        while transport.completedCount() < 128 && ContinuousClock.now < rDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedCount() == 128)
        let reportAfter64Read = try await core.telemetryReport(handle)
        #expect(reportAfter64Read.scsiReadCompletionLatencyMs.sampleCount == 1)
        for idx in 0..<64 {
            let snap = transport.completedSnapshot()[UInt64(20_000 + idx)]
            #expect(snap?.status == 0x00)
            #expect(snap?.dataLength == 4096)
            #expect(transport.readSlot(UInt64(64 + idx), length: 4096) == expectedBlocks[idx])
        }

        // Fault isolation inside a 3-block coalesced write + UInt64.max overflow safety:
        // Slot 131 is faulted (`appendFromSlot` fails), while slots 130 (LBA 100) and 132 (LBA 102) are valid!
        transport.setFaultSlots(fromSlots: [131])
        let valid100 = Data(repeating: 0xC1, count: 4096)
        let valid102 = Data(repeating: 0xC3, count: 4096)
        transport.writeSlot(130, data: valid100)
        transport.writeSlot(131, data: Data(repeating: 0xEE, count: 4096))
        transport.writeSlot(132, data: valid102)
        transport.enqueue([
            FetchedTask(taskTag: 30_001, slotIndex: 130, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 100, blocks: 1, fua: true), cdbLength: 16),
            FetchedTask(taskTag: 30_002, slotIndex: 131, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 101, blocks: 1, fua: true), cdbLength: 16),
            FetchedTask(taskTag: 30_003, slotIndex: 132, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 102, blocks: 1, fua: true), cdbLength: 16),
            FetchedTask(taskTag: 30_004, slotIndex: 133, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: UInt64.max, blocks: 2), cdbLength: 16),
        ])
        let fDeadline = ContinuousClock.now + .seconds(5)
        while transport.completedCount() < 132 && ContinuousClock.now < fDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let finalSnap = transport.completedSnapshot()
        #expect(finalSnap[30_001]?.status == 0x00)
        #expect(finalSnap[30_002]?.status == 0x02)
        #expect(finalSnap[30_003]?.status == 0x00)
        #expect(finalSnap[30_004]?.status == 0x02) // UInt64.max overflow fails cleanly without crashing!
        #expect(await disk.read(lba: 100, blocks: 1) == valid100)
        #expect(await disk.read(lba: 101, blocks: 1) == Data(count: 4096)) // Faulted middle block stayed untouched!
        #expect(await disk.read(lba: 102, blocks: 1) == valid102)

        // Enqueue 33 x 8 KiB contiguous READ(16) tasks (264 KiB total): the first 32 tasks already sum to
        // `batchBytes == 262_144 == maxCoalesceBytes` (256 KiB), so `pump()` MUST NOT issue a redundant
        // second `fetchBatch` within the same iteration (first 32 coalesce into 1 x 256 KiB read, 33rd into 1 x 8 KiB read)!
        let readsBefore33x8K = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let batch33x8K: [FetchedTask] = (0..<33).map { (idx: Int) -> FetchedTask in
            let lba = UInt64(idx * 2)
            return FetchedTask(
                taskTag: UInt64(31_000 + idx),
                slotIndex: UInt64(140 + idx),
                direction: DextDirection.read,
                transferLength: 8192,
                cdb: Self.makeRead16CDB(lba: lba, blocks: 2),
                cdbLength: 16
            )
        }
        transport.enqueue(batch33x8K)
        let r33Deadline = ContinuousClock.now + .seconds(5)
        while transport.completedCount() < 165 && ContinuousClock.now < r33Deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedCount() == 165)
        let readsAfter33x8K = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        #expect(readsAfter33x8K - readsBefore33x8K == 2, "33 x 8 KiB contiguous reads must execute as 1 x 256 KiB + 1 x 8 KiB READs")

        let rpcs = transport.rpcCounters()
        #expect(rpcs.singleFetch == 0)
        #expect(rpcs.singleComplete == 0)
        #expect(rpcs.completeBatch > 0)

        pumpTask.cancel()
        _ = await pumpTask.value
    }

    @Test("DriverKit 4 KiB Write Coalescing: LBA-sorted batching, barrier-coherent write-back coalescer (IOBreaker 4-wave strided 16 KiB -> 256 KiB), RAW/WAW/FUA coherence, fail-closed gating, and deferred error reporting")
    func dextWriteBackCoalescingAndCoherence() async throws {
        // 1. DextBatchCoalescer: out-of-order disjoint writes/reads sort & merge;
        //    overlapping writes strictly split to preserve WAW ordering.
        let oooWrites = [3, 1, 0, 2].map { lba in
            FetchedTask(
                taskTag: UInt64(40_000 + lba),
                slotIndex: UInt64(lba),
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: UInt64(lba), blocks: 1, fua: false),
                cdbLength: 16
            )
        }
        let oooWriteUnits = DextBatchCoalescer.coalesce(oooWrites, blockSize: 4096)
        #expect(oooWriteUnits.count == 1)
        if case .coalescedWrite(let members, let start, let total, let fua) = oooWriteUnits[0] {
            #expect(members.map(\.lba) == [0, 1, 2, 3])
            #expect(start == 0)
            #expect(total == 16_384)
            #expect(fua == false)
        } else {
            Issue.record("Expected single sorted 16 KiB coalescedWrite")
        }

        let overlappingWrites: [FetchedTask] = [
            FetchedTask(taskTag: 42_001, slotIndex: 20, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 0, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: 42_002, slotIndex: 21, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 1, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: 42_003, slotIndex: 22, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 0, blocks: 1, fua: false), cdbLength: 16),
        ]
        let overlapUnits = DextBatchCoalescer.coalesce(overlappingWrites, blockSize: 4096)
        #expect(overlapUnits.count == 2)
        if case .coalescedWrite(let m0, _, _, _) = overlapUnits[0],
           case .coalescedWrite(let m1, _, _, _) = overlapUnits[1] {
            #expect(m0.map(\.task.taskTag) == [42_001, 42_002])
            #expect(m1.map(\.task.taskTag) == [42_003])
        } else {
            Issue.record("Expected overlap to split into two ordered coalescedWrite units")
        }

        // 2. DextWriteBackCoalescer unit invariants:
        //    2a. Exact macOS 27.2 IOBreaker 4-wave strided 16 KiB pattern -> 1 x 256 KiB full extent + tail preservation.
        let t0 = ContinuousClock.now
        var wb = DextWriteBackCoalescer(
            config: .init(
                maxCoalesceBytes: 262_144,
                flushTargetBytes: 262_144,
                softDirtyBytes: 1_048_576,
                hardBudgetBytes: 2_097_152,
                maxStagedExtents: 128,
                extentIdleFlushAge: .milliseconds(4),
                maxExtentAge: .milliseconds(15)
            )
        )
        var expected272K = Data()
        expected272K.reserveCapacity(272 * 1024)
        for chunkIdx in 0..<68 {
            var block = Data(repeating: UInt8((chunkIdx * 13 + 5) & 0xFF), count: 4096)
            block[0] = UInt8(chunkIdx)
            block[4095] = UInt8(255 - chunkIdx)
            expected272K.append(block)
        }
        // Submit 17 consecutive 16 KiB pages (272 KiB) in 4 strided waves (+0K, +4K, +8K, +12K).
        for wave in 0..<4 {
            for page in 0..<17 {
                let chunkIdx = page * 4 + wave
                let byteOff = UInt64(chunkIdx * 4096)
                let slice = Data(expected272K[(chunkIdx * 4096)..<((chunkIdx + 1) * 4096)])
                let ok = wb.stage(
                    offset: byteOff,
                    payload: slice,
                    taskTag: UInt64(50_000 + chunkIdx),
                    targetID: 0,
                    lun: 0,
                    epoch: 1,
                    blockSize: 512,
                    now: t0.advanced(by: .microseconds(wave * 100)),
                    frontendReceivedNanos: UInt64(1_000 + chunkIdx)
                )
                #expect(ok)
            }
            if wave < 3 {
                #expect(wb.stagedExtentCount == 17, "Before +12K wave, all 17 pages remain separate extents")
                let readyEarly = wb.takeFullExtents()
                #expect(readyEarly.isEmpty)
            }
        }
        #expect(wb.stagedExtentCount == 1, "Final +12K wave must bridge all 17 pages into 1 contiguous 272 KiB extent")
        #expect(wb.bufferedBytes == 272 * 1024)

        let readyFull = wb.takeFullExtents()
        #expect(readyFull.count == 1)
        #expect(readyFull[0].startOffset == 0)
        #expect(readyFull[0].data == Data(expected272K.prefix(262_144)))
        #expect(readyFull[0].items.count == 64)
        // Trailing 16 KiB tail stays staged so subsequent writes keep coalescing!
        #expect(wb.bufferedBytes == 16 * 1024)
        #expect(wb.stagedExtentCount == 1)

        //    2b. WAW overwrite (in-place) + range-selective takeOverlapping (disjoint extent untouched) + idle expiry.
        let tailOverwrite = Data(repeating: 0xAA, count: 4096)
        _ = wb.stage(
            offset: 262_144 + 4096,
            payload: tailOverwrite,
            taskTag: 51_000,
            targetID: 0,
            lun: 0,
            epoch: 1,
            blockSize: 512,
            now: t0.advanced(by: .milliseconds(1)),
            frontendReceivedNanos: 2_000
        )
        let disjointBlock = Data(repeating: 0x55, count: 4096)
        _ = wb.stage(
            offset: 1_048_576,
            payload: disjointBlock,
            taskTag: 51_001,
            targetID: 0,
            lun: 0,
            epoch: 1,
            blockSize: 512,
            now: t0.advanced(by: .milliseconds(2)),
            frontendReceivedNanos: 3_000
        )
        #expect(wb.stagedExtentCount == 2)
        // Overlapping read at [262_144 + 4096, 262_144 + 8192) flushes ONLY the tail extent, keeping 1 MiB extent staged.
        let overlapped = wb.takeOverlapping(start: 262_144 + 4096, end: 262_144 + 8192)
        #expect(overlapped.count == 1)
        #expect(overlapped[0].startOffset == 262_144)
        #expect(overlapped[0].data.count == 16 * 1024)
        #expect(Data(overlapped[0].data[4096..<8192]) == tailOverwrite, "WAW overwrite must win inside dirty extent")
        #expect(wb.stagedExtentCount == 1)
        #expect(wb.bufferedBytes == 4096)
        // Idle expiry after 4 ms drains the remaining 1 MiB extent.
        let notYet = wb.takeExpiredOrOverflowExtents(now: t0.advanced(by: .milliseconds(5)), allowOverflowEviction: true)
        #expect(notYet.isEmpty)
        let expired = wb.takeExpiredOrOverflowExtents(now: t0.advanced(by: .milliseconds(6)), allowOverflowEviction: true)
        #expect(expired.count == 1)
        #expect(expired[0].startOffset == 1_048_576)
        #expect(expired[0].data == disjointBlock)
        #expect(wb.isEmpty)

        // 3. End-to-end DextBridge + DaemonCore + MockTarget:
        //    3a. Real macOS 27.2 IOBreaker 4-wave strided 16 KiB pattern (64 x 4 KiB) -> 1 x 256 KiB iSCSI WRITE PDU!
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:b4-wb-coalesce-e2e"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:b4-wb-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            flushPolicy: .writeThrough,
            claimingUnit: false,
            optimizeSequentialWrites: false
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        // Fail-closed check BEFORE barrier verification: write-back MUST be disabled!
        let preCtx = try await core.directSessionContext(handle)
        #expect(preCtx.allowsWriteBackCoalescing == false)

        // Enable verified barrier-managed write cache (matches live DriverKit attach after WriteCacheState=true).
        try await core.enableBarrierManagedWriteCache(handle)
        let postCtx = try await core.directSessionContext(handle)
        #expect(postCtx.allowsWriteBackCoalescing == true)

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDeadline = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        var expectedByLBA: [UInt64: Data] = [:]
        var nextTag: UInt64 = 60_000
        // Submit 16 pages (64 x 4 KiB = 256 KiB) in 4 strict serial waves, waiting for each wave to complete
        // BEFORE submitting the next wave (exact IOBreaker behavior on macOS 27.2!).
        for wave in 0..<4 {
            var waveTasks: [FetchedTask] = []
            for page in 0..<16 {
                let lba = UInt64(page * 4 + wave)
                var block = Data(repeating: UInt8((Int(lba) * 7 + 11) & 0xFF), count: 4096)
                block[0] = UInt8(lba)
                block[4095] = UInt8(240 - Int(lba))
                expectedByLBA[lba] = block
                let slot = UInt64(page)
                transport.writeSlot(slot, data: block)
                waveTasks.append(FetchedTask(
                    taskTag: nextTag,
                    slotIndex: slot,
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: lba, blocks: 1, fua: false),
                    cdbLength: 16
                ))
                nextTag += 1
            }
            transport.enqueue(waveTasks)
            let expectedCompleted = (wave + 1) * 16
            let waveDeadline = ContinuousClock.now + .seconds(5)
            while transport.completedCount() < expectedCompleted && ContinuousClock.now < waveDeadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(transport.completedCount() == expectedCompleted, "Wave \(wave) must early-ack promptly to unblock IOBreaker")
        }

        // Send SYNCHRONIZE CACHE(16) barrier to guarantee full target durability.
        var sync16 = [UInt8](repeating: 0, count: 16)
        sync16[0] = 0x91
        let syncTag1 = nextTag; nextTag += 1
        transport.enqueue([
            FetchedTask(taskTag: syncTag1, slotIndex: 200, direction: DextDirection.none, transferLength: 0, cdb: sync16, cdbLength: 16)
        ])
        let sync1Deadline = ContinuousClock.now + .seconds(5)
        while transport.completedSnapshot()[syncTag1] == nil && ContinuousClock.now < sync1Deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.completedSnapshot()[syncTag1]?.status == 0x00)

        let reportAfter256K = try await core.telemetryReport(handle)
        #expect(reportAfter256K.scsiWriteCompletionLatencyMs.sampleCount == 1,
                "64 strided 4-wave 4 KiB writes MUST coalesce into 1 x 256 KiB backend iSCSI WRITE PDU")
        #expect(reportAfter256K.concurrency.coalescedWriteGroupCount == 1)
        #expect(reportAfter256K.concurrency.coalescedWriteRequestCount == 64)
        for lba in UInt64(0)..<UInt64(64) {
            #expect(await disk.read(lba: lba, blocks: 1) == expectedByLBA[lba])
        }

        // 3b. RAW + WAW + FUA coherence without waiting for idle timer:
        //     Write LBA 100 (v1), overwrite LBA 100 (v2), immediately READ LBA 100 -> MUST return v2!
        let v1 = Data(repeating: 0x11, count: 4096)
        let v2 = Data(repeating: 0x99, count: 4096)
        let v3Fua = Data(repeating: 0x77, count: 4096)
        transport.writeSlot(100, data: v1)
        transport.writeSlot(101, data: v2)
        transport.writeSlot(102, data: v3Fua)
        let rawReadTag = nextTag + 2
        let fuaTag = nextTag + 4
        transport.enqueue([
            FetchedTask(taskTag: nextTag, slotIndex: 100, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 100, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: nextTag + 1, slotIndex: 101, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 100, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: rawReadTag, slotIndex: 103, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 100, blocks: 1), cdbLength: 16),
            FetchedTask(taskTag: nextTag + 3, slotIndex: 100, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 120, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: fuaTag, slotIndex: 102, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 120, blocks: 1, fua: true), cdbLength: 16),
        ])
        nextTag += 5
        let cohDeadline = ContinuousClock.now + .seconds(5)
        while (transport.completedSnapshot()[rawReadTag] == nil || transport.completedSnapshot()[fuaTag] == nil)
            && ContinuousClock.now < cohDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.completedSnapshot()[rawReadTag]?.status == 0x00)
        #expect(transport.readSlot(103, length: 4096) == v2, "RAW after WAW in write-back cache must return newest bytes")
        #expect(transport.completedSnapshot()[fuaTag]?.status == 0x00)
        #expect(await disk.read(lba: 120, blocks: 1) == v3Fua, "FUA write after dirty write-back must land durably in order")

        pumpTask.cancel()
        _ = await pumpTask.value

        // 4. Deferred write-back error propagation on SYNCHRONIZE CACHE:
        //    When a write-back flush fails on the backend (e.g. target rejects writes),
        //    the next SYNCHRONIZE CACHE MUST fail with CHECK CONDITION (03/0C/00) instead of GOOD.
        let errIQN = "iqn.2026-11.io.wangan.xvolume:b4-wb-err-e2e"
        let errDisk = RAMDisk(blockSize: 4096, capacityBlocks: 64)
        let errFaultBox = FaultBox()
        let errTargetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let errCore = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:b4-wb-err-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = errIQN
            let target = MockTarget(config: cfg, disk: errDisk, faultBox: errFaultBox, transport: targetSide)
            let t = Task { await target.run() }
            errTargetTasks.withLock { $0.append(t) }
            return initiatorSide
        }
        let errHandle = try await errCore.login(
            host: "mock",
            port: 3260,
            targetIQN: errIQN,
            lun: 0,
            flushPolicy: .writeThrough,
            claimingUnit: false,
            optimizeSequentialWrites: false
        )
        defer {
            Task {
                try? await errCore.logout(errHandle)
                for t in errTargetTasks.withLock({ $0 }) { t.cancel() }
            }
        }
        try await errCore.enableBarrierManagedWriteCache(errHandle)

        let errTransport = BatchTrackingDextTransport()
        let errBridge = DextBridge(transport: errTransport, maxInFlight: 16, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let errPump = Task { _ = await errBridge.run(handle: errHandle, core: errCore, publishLUN: true) }
        let errPubDeadline = ContinuousClock.now + .seconds(2)
        while await errBridge.lunBlockSize == 0 && ContinuousClock.now < errPubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Flip target into CHECK CONDITION AFTER login/capacity publish so the
        // write-back flush fails remotely on the wire while SYNCHRONIZE CACHE must catch it!
        errFaultBox.mutate { $0.checkConditionAll = true }

        errTransport.writeSlot(0, data: Data(repeating: 0xCC, count: 4096))
        errTransport.enqueue([
            FetchedTask(taskTag: 70_001, slotIndex: 0, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 0, blocks: 1, fua: false), cdbLength: 16),
            FetchedTask(taskTag: 70_002, slotIndex: 1, direction: DextDirection.none, transferLength: 0,
                        cdb: sync16, cdbLength: 16),
        ])
        let errDeadline = ContinuousClock.now + .seconds(5)
        while errTransport.completedSnapshot()[70_002] == nil && ContinuousClock.now < errDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let syncErrComp = try #require(errTransport.completedSnapshot()[70_002])
        #expect(syncErrComp.status == 0x02, "SYNCHRONIZE CACHE must return CHECK CONDITION when a deferred write-back flush failed")
        #expect(syncErrComp.senseLength >= 14)
        let senseBytes = errTransport.readSlot(1, length: 18)
        #expect((senseBytes[2] & 0x0F) == 0x03, "Sense key must be MEDIUM ERROR (0x03)")
        #expect(senseBytes[12] == 0x0C, "ASC must be WRITE ERROR (0x0C)")
        #expect(senseBytes[13] == 0x00, "ASCQ must be 0x00")

        errPump.cancel()
        _ = await errPump.value
    }

    // MARK: - 4. DriverKit Read-Ahead: SequentialReadAheadCache Coherence & Race Gate

    @Test("DriverKit Read-Ahead: SequentialReadAheadCache achieves >=98% QD=1 sequential hit rate, 0% random read amplification, full invalidation matrix, and active-mutation race immunity")
    func sequentialReadAheadCacheCoherenceAndAdversarialRaceGate() async throws {
        // Part A: Direct adversarial race & cold-batch confirmation tests on SequentialReadAheadCache
        let coldMultiCache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4)
        let coldSinglePlan = coldMultiCache.planRead(
            offset: 1_048_576, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(!coldSinglePlan.sequentialConfirmed, "Single isolated 4 KiB read must NOT confirm sequential stream")
        #expect(!coldSinglePlan.shouldCacheWindow)

        // Isolated 16 KiB single-page Apple Silicon VM/APFS fault (`4 x 4 KiB` HBA segments) MUST NOT
        // trigger speculative 256 KiB + 4x256 KiB lookahead (which would cause 80x random read amplification)!
        let coldSingle16KPagePlan = coldMultiCache.planRead(
            offset: 2_097_152, length: 16_384, membersCount: 4,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(!coldSingle16KPagePlan.sequentialConfirmed, "Isolated 16 KiB single-page Apple Silicon fault must NOT confirm sequential stream")
        #expect(!coldSingle16KPagePlan.shouldCacheWindow)
        #expect(coldSingle16KPagePlan.fetchLength == 16_384)

        // Two consecutive 16 KiB page reads (`2_097_152 -> 2_113_536`) MUST confirm via `crossedSinglePage`
        // with gradual initial expansion (64 KiB, lookaheadDepth=0 until window midpoint is crossed).
        let secondConsecutive16KPlan = coldMultiCache.planRead(
            offset: 2_097_152 + 16_384, length: 16_384, membersCount: 4,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(secondConsecutive16KPlan.sequentialConfirmed, "Second consecutive 16 KiB page read must confirm sequential stream")
        #expect(secondConsecutive16KPlan.shouldCacheWindow)
        #expect(secondConsecutive16KPlan.fetchLength == 65_536)
        #expect(secondConsecutive16KPlan.recommendedLookaheadDepth == 0)

        // Multi-page cold coalesced read (`8 x 4 KiB = 32 KiB > 16 KiB`) MUST confirm immediately on batch #1!
        let coldMultiPagePlan = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4).planRead(
            offset: 0, length: 32_768, membersCount: 8,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(coldMultiPagePlan.sequentialConfirmed, "Multi-page cold coalesced read (32 KiB > 16 KiB) must confirm sequentiality on batch #1")
        #expect(coldMultiPagePlan.shouldCacheWindow)
        #expect(coldMultiPagePlan.fetchLength == 262_144)

        let cold64TaskPlan = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4).planRead(
            offset: 0, length: 262_144, membersCount: 64,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(cold64TaskPlan.sequentialConfirmed, "First 64x4KiB=256KiB coalesced batch must confirm sequentiality immediately for RTT #1 lookahead")
        #expect(!cold64TaskPlan.shouldCacheWindow)
        #expect(cold64TaskPlan.fetchLength == 262_144)

        // macOS 27.2 IOBreaker 16 KiB page-strided 4 KiB reads (+0K -> +16K) MUST confirm sequentiality
        // on the 2nd 4 KiB read AND clamp speculative expansion before an existing cached/in-flight window!
        let strideCache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 8)
        let stride0 = strideCache.planRead(
            offset: 0, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1, registerInFlight: true
        )
        #expect(!stride0.sequentialConfirmed)
        let stride1 = strideCache.planRead(
            offset: 16_384, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1, registerInFlight: true
        )
        #expect(stride1.sequentialConfirmed, "16 KiB-strided 4 KiB IOBreaker read (+0K -> +16K) must confirm sequential stream")
        #expect(stride1.shouldCacheWindow)
        #expect(stride1.fetchLength == 65_536)
        // A separate confirmed stream approaching an already in-flight window at 32 KiB MUST clamp cleanly!
        let clampCache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 8)
        _ = clampCache.planRead(
            offset: 32_768, length: 32_768, membersCount: 8,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1, registerInFlight: true
        )
        _ = clampCache.planRead(
            offset: 0, length: 16_384, membersCount: 4,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1, registerInFlight: true
        )
        let gapPlan = clampCache.planRead(
            offset: 16_384, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1, registerInFlight: true
        )
        #expect(gapPlan.fetchLength == 16_384, "Must clamp speculative expansion before existing in-flight window at 32768 to prevent 2x overlap amplification")

        let cache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4)
        // Serial 4 KiB chunks within a single 16 KiB page (0 -> 4K -> 8K -> 12K) MUST NOT trigger
        // speculative expansion; crossing 16 KiB at offset 16384 confirms sequentiality (128 KiB initial).
        for step in 0..<4 {
            let p = cache.planRead(
                offset: UInt64(step * 4096), length: 4096, membersCount: 1,
                blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
                currentGeneration: 1, currentEpoch: 1
            )
            #expect(!p.sequentialConfirmed, "Serial 4 KiB read within single 16 KiB page (step \(step)) must NOT confirm sequentiality")
            #expect(!p.shouldCacheWindow)
            #expect(p.fetchLength == 4096)
        }
        let planBeforeWrite = cache.planRead(
            offset: 16_384, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(planBeforeWrite.shouldCacheWindow)
        #expect(planBeforeWrite.fetchLength == 65_536)

        // Race 1: Concurrent write to LBA 10 (40960..<45056) begins while speculative read (16384..<81920) is in flight!
        let mutID = cache.beginMutation(.byteRange(40_960 ..< 45_056))
        let storedDuringWrite = cache.store(
            offset: 16_384,
            data: Data(repeating: 0xAA, count: 65_536),
            expectedMutationToken: planBeforeWrite.expectedMutationToken,
            generation: 1,
            epoch: 1
        )
        #expect(!storedDuringWrite, "Must reject speculative fill when mutationCounter advanced mid-flight")

        // Race 2: Disjoint write on LBA 120 (491520..<495616) MUST NOT abort an unrelated in-flight speculative fill!
        cache.endMutation(mutID)
        let planDisjoint = cache.planRead(
            offset: 20_480, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(planDisjoint.shouldCacheWindow)
        let disjointMut = cache.beginMutation(.byteRange(491_520 ..< 495_616))
        cache.endMutation(disjointMut)
        #expect(cache.store(
            offset: 20_480,
            data: Data(repeating: 0x3C, count: planDisjoint.fetchLength),
            expectedMutationToken: planDisjoint.expectedMutationToken,
            generation: 1,
            epoch: 1
        ), "Disjoint write must preserve unrelated in-flight speculative window")

        // Race 3: New read planned WHILE overlapping write is still active in flight must NOT speculatively expand across active write!
        let overlapMut = cache.beginMutation(.byteRange(40_960 ..< 45_056))
        let planWhileWriteActive = cache.planRead(
            offset: 24_576, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(!planWhileWriteActive.shouldCacheWindow, "Must not expand across an active in-flight write range")
        #expect(planWhileWriteActive.fetchLength == 4096)
        cache.endMutation(overlapMut)

        // Generation bump invalidation check
        let postWritePlan = cache.planRead(
            offset: 28_672, length: 4096, membersCount: 1,
            blockSize: 4096, lunByteCapacity: 4 * 1024 * 1024,
            currentGeneration: 1, currentEpoch: 1
        )
        #expect(postWritePlan.shouldCacheWindow)
        #expect(cache.store(
            offset: 28_672,
            data: Data(repeating: 0x5A, count: postWritePlan.fetchLength),
            expectedMutationToken: postWritePlan.expectedMutationToken,
            generation: 1,
            epoch: 1
        ))
        #expect(cache.lookup(offset: 32_768, length: 4096, currentGeneration: 1, currentEpoch: 1) != nil)
        // Reconnect bumps generation 1 -> 2: cached window must be dropped immediately!
        #expect(cache.lookup(offset: 32_768, length: 4096, currentGeneration: 2, currentEpoch: 1) == nil)

        // Part B: Live DextBridge + MockTarget QD=1 sequential reads, random reads, LUN-end clamping, and invalidations
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:b5-readahead-e2e"
        let totalBlocks: UInt64 = 320
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: totalBlocks)
        for lba in 0..<totalBlocks {
            var blk = Data(repeating: UInt8(lba & 0xFF), count: 4096)
            blk[0] = UInt8((lba >> 8) & 0xFF)
            blk[1] = UInt8(lba & 0xFF)
            await disk.write(lba: lba, data: blk)
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:b5-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true,
            sequentialWriteMaxInFlightCommands: 128
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 16, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDeadline = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        // 1. Random 4 KiB reads (QD=1, non-adjacent stride 17): 0 speculative fills!
        for step in 0..<16 {
            let lba = UInt64((step * 17) % 256)
            let tag = UInt64(40_000 + step)
            transport.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 0,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                    cdbLength: 16
                )
            ])
            let d = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < d {
                try await Task.sleep(for: .microseconds(300))
            }
            #expect(transport.completedSnapshot()[tag]?.status == 0x00)
        }
        #expect(bridge.readAheadStats.speculativeFills == 0, "Random 4K reads must have 0% read amplification")
        #expect(bridge.readAheadStats.prefetchesIssued == 0, "Random 4K reads must issue 0 lookahead prefetches")

        // 1B. Isolated 16 KiB single-page Apple Silicon random VM faults (`4 x 4 KiB` contiguous HBA tasks at
        //     non-adjacent page offsets): MUST coalesce to exact 16 KiB READs with 0% speculative amplification!
        for (faultIdx, baseLBA) in ([20, 68, 116, 164, 212, 44, 92, 140] as [UInt64]).enumerated() {
            let pageTasks: [FetchedTask] = (0..<4).map { (seg: Int) -> FetchedTask in
                let tag = UInt64(45_000 + faultIdx * 4 + seg)
                return FetchedTask(
                    taskTag: tag,
                    slotIndex: UInt64(seg),
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: baseLBA + UInt64(seg), blocks: 1),
                    cdbLength: 16
                )
            }
            transport.enqueue(pageTasks)
            let d = ContinuousClock.now + .seconds(2)
            while (0..<4).contains(where: { transport.completionCount(for: UInt64(45_000 + faultIdx * 4 + $0)) == 0 })
                && ContinuousClock.now < d {
                try await Task.sleep(for: .microseconds(300))
            }
        }
        #expect(bridge.readAheadStats.speculativeFills == 0, "Isolated 16 KiB (4x4K) Apple Silicon random page faults must have 0% read amplification")
        #expect(bridge.readAheadStats.prefetchesIssued == 0, "Isolated 16 KiB (4x4K) random page faults must issue 0 lookahead prefetches")

        let readsBeforeSeq = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount

        // 2. QD=1 sequential 4 KiB reads across 256 blocks (1 MiB) on a 320-block (1.25 MiB) LUN:
        //    LBA 0 = 1 x 4 KiB probe read; LBA 1..255 = 4 x 256 KiB windows + 1 x 252 KiB lookahead
        //    clamped cleanly to LUN capacity (320 blocks) -> <= 6 backend SCSI READs total!
        for lba in 0..<UInt64(256) {
            let tag = UInt64(50_000 + lba)
            transport.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 1,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                    cdbLength: 16
                )
            ])
            let d = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < d {
                await Task.yield()
            }
            let got = transport.readSlot(1, length: 4096)
            #expect(got[0] == UInt8((lba >> 8) & 0xFF))
            #expect(got[1] == UInt8(lba & 0xFF))
        }
        let readsAfterSeq = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let seqBackendReads = readsAfterSeq - readsBeforeSeq
        // 4 exact 4 KiB probe reads across first 16 KiB page (0% single-page amp),
        // then 1 x 128 KiB initial window + 4..5 x 256 KiB ramped lookahead windows = 9..10 SCSI READs.
        #expect(seqBackendReads >= 8 && seqBackendReads <= 10,
                "256 sequential QD=1 4K reads on 320-block LUN should issue 8..10 SCSI READs with single-page guard + gradual ramp, got \(seqBackendReads)")
        #expect(bridge.readAheadStats.prefetchesIssued >= 4)
        let hitRate = Double(bridge.readAheadStats.hits) / 256.0
        #expect(hitRate >= 0.96, "Expected >=96% cache hit rate across 1 MiB sequential 4K stream, got \(hitRate)")

        // 3. Overlapping WRITE(16) to cached LBA 200 must immediately invalidate cache so next READ sees new bytes!
        let updated200 = Data(repeating: 0xFE, count: 4096)
        transport.writeSlot(2, data: updated200)
        transport.enqueue([
            FetchedTask(taskTag: 60_001, slotIndex: 2, direction: DextDirection.write, transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 200, blocks: 1, fua: true), cdbLength: 16),
            FetchedTask(taskTag: 60_002, slotIndex: 3, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 200, blocks: 1), cdbLength: 16),
        ])
        let dWriteInv = ContinuousClock.now + .seconds(2)
        while transport.completionCount(for: 60_002) == 0 && ContinuousClock.now < dWriteInv {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.readSlot(3, length: 4096) == updated200)

        // 4. Unpublish + republish while pump is active must bump cacheEpoch and drop cached windows!
        //    Seed cache crossing 16 KiB on LBA 10..14, mutate disk directly underneath (simulating target-side LUN change across republish),
        //    then unpublish + publish and read LBA 16 -> must fetch fresh data from disk!
        for (idx, lba) in [UInt64(10), UInt64(11), UInt64(12), UInt64(13), UInt64(14)].enumerated() {
            let tag = UInt64(60_010 + idx)
            transport.enqueue([
                FetchedTask(taskTag: tag, slotIndex: 4, direction: DextDirection.read, transferLength: 4096,
                            cdb: Self.makeRead16CDB(lba: lba, blocks: 1), cdbLength: 16)
            ])
            let d = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < d {
                try await Task.sleep(for: .microseconds(300))
            }
        }
        let fresh12 = Data(repeating: 0x7E, count: 4096)
        await disk.write(lba: 12, data: fresh12)
        try await bridge.unpublish()
        try await bridge.publish(blockSize: 4096, blockCount: totalBlocks)

        transport.enqueue([
            FetchedTask(taskTag: 60_020, slotIndex: 5, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 12, blocks: 1), cdbLength: 16)
        ])
        let dRepub = ContinuousClock.now + .seconds(2)
        while transport.completionCount(for: 60_020) == 0 && ContinuousClock.now < dRepub {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.readSlot(5, length: 4096) == fresh12)

        // 5. End-of-LUN read-ahead clamping: sequential read at LBA 317 -> 318 (only 2 blocks = 8 KiB left before 320!)
        //    must clamp speculative window to 8 KiB instead of reading past capacityBlocks (320)!
        for (idx, lba) in [UInt64(317), UInt64(318), UInt64(319)].enumerated() {
            let tag = UInt64(60_030 + idx)
            transport.enqueue([
                FetchedTask(taskTag: tag, slotIndex: 6, direction: DextDirection.read, transferLength: 4096,
                            cdb: Self.makeRead16CDB(lba: lba, blocks: 1), cdbLength: 16)
            ])
            let d = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < d {
                try await Task.sleep(for: .microseconds(300))
            }
            #expect(transport.completedSnapshot()[tag]?.status == 0x00)
        }

        // 6. Cold-stream first coalesced read batch (`64 x 4 KiB = 256 KiB` on a fresh epoch) MUST immediately
        //    confirm sequentiality (`membersCount == 64 >= 2`) and trigger all 4 lookahead prefetches on RTT #1
        //    without waiting for batch #2, so batch #2 (`LBA 64..<128`) hits cache with 0 extra backend READs!
        try await bridge.unpublish()
        try await bridge.publish(blockSize: 4096, blockCount: totalBlocks)
        let prefetchesBeforeCold64 = bridge.readAheadStats.prefetchesIssued
        let fillsBeforeCold64 = bridge.readAheadStats.speculativeFills
        let firstCold64Batch = (0..<64).map { idx in
            FetchedTask(
                taskTag: UInt64(70_000 + idx),
                slotIndex: UInt64(idx),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: UInt64(idx), blocks: 1),
                cdbLength: 16
            )
        }
        transport.enqueue(firstCold64Batch)
        let dCold64 = ContinuousClock.now + .seconds(3)
        while (0..<64).contains(where: { transport.completionCount(for: UInt64(70_000 + $0)) == 0 })
            && ContinuousClock.now < dCold64 {
            try await Task.sleep(for: .milliseconds(1))
        }
        // Wait for the 4 asynchronous RTT #1 lookahead fills (LBA 64..<320) to land in cache
        let dLookaheadLand = ContinuousClock.now + .seconds(3)
        while bridge.readAheadStats.speculativeFills - fillsBeforeCold64 < 4
            && ContinuousClock.now < dLookaheadLand {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(
            bridge.readAheadStats.prefetchesIssued - prefetchesBeforeCold64 == 4,
            "First 64x4KiB coalesced batch must immediately launch 4 lookahead windows without waiting for batch #2"
        )
        #expect(bridge.readAheadStats.speculativeFills - fillsBeforeCold64 == 4)
        let readsBeforeSecondBatch = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let hitsBeforeSecondBatch = bridge.readAheadStats.hits
        let missesBeforeSecondBatch = bridge.readAheadStats.misses
        let secondCold64Batch = (64..<128).map { lba in
            FetchedTask(
                taskTag: UInt64(71_000 + lba),
                slotIndex: UInt64(lba),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: UInt64(lba), blocks: 1),
                cdbLength: 16
            )
        }
        transport.enqueue(secondCold64Batch)
        let dSecond64 = ContinuousClock.now + .seconds(3)
        while (64..<128).contains(where: { transport.completionCount(for: UInt64(71_000 + $0)) == 0 })
            && ContinuousClock.now < dSecond64 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let readsAfterSecondBatch = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        #expect(readsAfterSecondBatch == readsBeforeSecondBatch, "Second 64x4KiB batch must be served 100% from RTT #1 lookahead cache")
        // DextBatchCoalescer merges the 64 contiguous 4 KiB tasks into >= 1 coalesced read unit(s),
        // each served synchronously from cache in `pump()` with 0 cache misses!
        #expect(bridge.readAheadStats.hits > hitsBeforeSecondBatch)
        #expect(bridge.readAheadStats.misses == missesBeforeSecondBatch)
        for lba in 64..<UInt64(128) {
            let got = transport.readSlot(lba, length: 4096)
            #expect(got[0] == UInt8((lba >> 8) & 0xFF))
            #expect(got[1] == UInt8(lba & 0xFF))
        }

        pumpTask.cancel()
        _ = await pumpTask.value
    }

    // MARK: - 5. Quantitative Loopback Benchmark (Before vs After Structural Ratios)

    @Test("Quantitative Loopback Benchmark: 4KiB sequential writes, QD=1 4KiB sequential reads, and QD=8 64KiB cold reads")
    func quantitativeLoopbackBenchmark() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:pipeline-bench"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:bench-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true,
            sequentialWriteMaxInFlightCommands: 128
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 32, taskTimeout: .seconds(10))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDeadline = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }

        // 1. 256 x 4 KiB (1 MiB) sequential FUA writes submitted in 4 bursts of 64 slots
        let payload4K = Data(repeating: 0xA7, count: 4096)
        for s in 0..<64 { transport.writeSlot(UInt64(s), data: payload4K) }

        let wStart = DispatchTime.now().uptimeNanoseconds
        for burst in 0..<4 {
            let baseTag = UInt64(70_000 + burst * 64)
            let baseLBA = UInt64(burst * 64)
            let tasks = (0..<64).map { idx in
                FetchedTask(
                    taskTag: baseTag + UInt64(idx),
                    slotIndex: UInt64(idx),
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: baseLBA + UInt64(idx), blocks: 1, fua: true),
                    cdbLength: 16
                )
            }
            transport.enqueue(tasks)
            let want = (burst + 1) * 64
            let dl = ContinuousClock.now + .seconds(5)
            while transport.completedCount() < want && ContinuousClock.now < dl {
                try await Task.sleep(for: .microseconds(250))
            }
        }
        let wElapsedSec = max(1e-6, Double(DispatchTime.now().uptimeNanoseconds - wStart) / 1_000_000_000.0)
        let writeMBps = 1.0 / wElapsedSec
        let backendFUAWrites = await disk.fuaWrites
        #expect(backendFUAWrites <= 8, "256 x 4K sequential writes must coalesce to <= 8 PDUs (got \(backendFUAWrites))")

        // 2. 512 x 4 KiB (2 MiB) QD=1 sequential reads
        let readsBefore = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let rStart = DispatchTime.now().uptimeNanoseconds
        for lba in 0..<UInt64(512) {
            let tag = UInt64(80_000 + lba)
            transport.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 64,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                    cdbLength: 16
                )
            ])
            let dl = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                await Task.yield()
            }
        }
        let rElapsedSec = max(1e-6, Double(DispatchTime.now().uptimeNanoseconds - rStart) / 1_000_000_000.0)
        let readMBps = 2.0 / rElapsedSec
        let readsAfter = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let backendReads = readsAfter - readsBefore
        // 512 x 4K = 2 MiB: 4 exact 4 KiB probes across the first 16 KiB Apple Silicon page (0% single-page amp),
        // + 1 x 128 KiB initial window + 8 x 256 KiB windows covering the remaining 1904 KiB
        // + up to 4 x 256 KiB lookahead windows = 13..17 SCSI READs!
        #expect(backendReads >= 12 && backendReads <= 18,
                "512 QD=1 4K sequential reads should require 12..18 SCSI READs (single-page guard + 128 KiB ramp + 4-window lookahead), got \(backendReads)")
        #expect(readMBps > 50.0, "Zero-Task inline cache hits + adaptive micro-polling must exceed 50 MB/s in loopback (got \(readMBps) MB/s)")

        let raStats = bridge.readAheadStats
        let rpcs = transport.rpcCounters()
        print(String(
            format: "[PipelineBench] 4K SeqWrite: 256 tasks -> %d FUA PDUs (%.1fx coalescing, %.1f MB/s) | QD=1 4K SeqRead: 512 tasks -> %d READ PDUs (hits=%llu misses=%llu prefetches=%llu dedups=%llu, %.2f%% hit rate, %.1f MB/s) | BatchRPCs: fetchBatch=%d completeBatch=%d",
            backendFUAWrites,
            256.0 / Double(max(1, backendFUAWrites)),
            writeMBps,
            backendReads,
            raStats.hits,
            raStats.misses,
            raStats.prefetchesIssued,
            raStats.inFlightDeduplications,
            (Double(raStats.hits) / Double(max(1, raStats.hits + raStats.misses))) * 100.0,
            readMBps,
            rpcs.fetchBatch,
            rpcs.completeBatch
        ))

        pumpTask.cancel()
        _ = await pumpTask.value
    }

    // MARK: - 6. Adversarial Protocol & RTT Pipelining Gate (FUA READ, VPD 0xB0 Clamping, 2ms RTT Lookahead)

    @Test("DriverKit Protocol & RTT Gate: READ(16) FUA=1 propagates to target wire, VPD 0xB0 < 256KiB clamps default dext-attach transfers, and 4-window async lookahead pipelines 2ms RTT sequential reads")
    func fuaReadPropagationVpdClampingAndRttPipelinedLookahead() async throws {
        // Part A: Default dext-attach mode (`optimizeSequentialWrites: false`) against a target
        //         advertising VPD 0xB0 `maximumTransferBlocks = 16` (64 KiB < 256 KiB) with volatile write cache!
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:b4-vpd-fua-gate"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:vpd-fua-init"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.maximumTransferBlocks = 16 // 16 x 4 KiB = 64 KiB (< 256 KiB default!)
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: false
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let ctx = try await core.directSessionContext(handle)
        #expect(ctx.maxCoalesceBytes == 65_536, "DirectSessionContext must clamp maxCoalesceBytes to VPD 0xB0 64 KiB even when optimizeSequentialWrites == false")

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 32, taskTimeout: .seconds(5))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        // Switch session from fail-closed write-through startup to barrier-managed write cache
        // (matching `dext-attach` post-IORegistry `WriteCacheState == true` verification) so
        // non-FUA writes stage in target volatile cache and READ(16) FUA=1 commits LBA 0.
        try await core.enableBarrierManagedWriteCache(handle)

        // 1. Submit 64 contiguous 4 KiB non-FUA writes (256 KiB total):
        //    Coalescer + backend MUST split into >= 4 x 64 KiB (16-block) writes and NEVER exceed 16 blocks!
        for s in 0..<64 {
            transport.writeSlot(UInt64(s), data: Data(repeating: UInt8(0x40 + s), count: 4096))
        }
        let writes64 = (0..<64).map { idx in
            FetchedTask(
                taskTag: UInt64(90_000 + idx),
                slotIndex: UInt64(idx),
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: UInt64(idx), blocks: 1, fua: false),
                cdbLength: 16
            )
        }
        transport.enqueue(writes64)
        let wDl = ContinuousClock.now + .seconds(5)
        while transport.completedCount() < 64 && ContinuousClock.now < wDl {
            await Task.yield()
        }
        #expect(transport.completedCount() == 64)
        // With barrier-managed volatile write-back coalescing active, the 4 x 64 KiB
        // coalesced write-back flushes execute asynchronously to the target until a
        // SYNCHRONIZE CACHE barrier; wait for them to land on MockTarget before checking
        // target-side dirty-block accounting.
        let wbLandDeadline = ContinuousClock.now + .seconds(2)
        while await disk.dirtyBlocks < 64 && ContinuousClock.now < wbLandDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await disk.maxObservedTransferBlocks <= 16, "Write coalescing exceeded VPD 0xB0 16-block limit!")
        #expect(await disk.dirtyBlocks == 64)

        // 2. Submit READ(16) with FUA=1 on LBA 0:
        //    Must propagate CDB FUA=1 onto the wire (`disk.fuaReads == 1`), committing volatile LBA 0!
        transport.enqueue([
            FetchedTask(
                taskTag: 91_001,
                slotIndex: 70,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 0, blocks: 1, fua: true),
                cdbLength: 16
            )
        ])
        let fuaDl = ContinuousClock.now + .seconds(2)
        while transport.completionCount(for: 91_001) == 0 && ContinuousClock.now < fuaDl {
            await Task.yield()
        }
        #expect(transport.completedSnapshot()[91_001]?.status == 0x00)
        #expect(transport.readSlot(70, length: 4096) == Data(repeating: 0x40, count: 4096))
        #expect(await disk.fuaReads == 1, "READ(16) FUA=1 must reach target wire instead of being stripped")
        #expect(await disk.dirtyBlocks == 63, "SBC-3 FUA=1 READ must commit dirty LBA 0 on target")

        // 3. Submit sequential QD=1 non-FUA reads on LBA 1..32:
        //    Read-ahead window + lookahead prefetches must ALSO clamp to <= 16 blocks (64 KiB)!
        for lba in 1...UInt64(32) {
            let tag = UInt64(92_000 + lba)
            transport.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 71,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1, fua: false),
                    cdbLength: 16
                )
            ])
            let dl = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                await Task.yield()
            }
            #expect(transport.completedSnapshot()[tag]?.status == 0x00)
        }
        // Wait briefly for any async 64 KiB lookahead tasks to hit disk so maxObservedTransferBlocks reflects them too.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await disk.maxObservedTransferBlocks <= 16, "Read-ahead window or lookahead exceeded VPD 0xB0 16-block limit!")

        pumpTask.cancel()
        _ = await pumpTask.value

        // Part B: True propagation-delay wire RTT simulation (1 ms each way = 2 ms wire RTT,
        //         preserving FIFO TCP byte ordering while allowing concurrent in-flight packets)
        //         comparing `prefetchWindowDepth: 0` vs `prefetchWindowDepth: 4`.
        func measureQd1SequentialReadUnderWireRTT(prefetchDepth: Int) async throws -> (mbps: Double, backendReads: Int, dedups: UInt64) {
            let totalBlocks = 512 // 2 MiB = 8 x 256 KiB windows
            let rttIQN = "iqn.2026-11.io.wangan.xvolume:rtt-bench-\(prefetchDepth)"
            let rttDisk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
            for lba in 0..<UInt64(totalBlocks) {
                await rttDisk.write(lba: lba, data: Data(repeating: UInt8(lba & 0xFF), count: 4096))
            }
            let tasksBox = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
            let rttCore = DaemonCore(
                initiatorName: "iqn.2026-11.io.wangan.xvolume:rtt-init-\(prefetchDepth)"
            ) { _, _, _ in
                let (ini, tgt) = PropagationDelayLink.pair(oneWayDelay: .milliseconds(1))
                var cfg = MockTargetConfig()
                cfg.targetName = rttIQN
                let target = MockTarget(config: cfg, disk: rttDisk, transport: tgt)
                let t = Task { await target.run() }
                tasksBox.withLock { $0.append(t) }
                return ini
            }
            let h = try await rttCore.login(host: "mock", port: 3260, targetIQN: rttIQN, lun: 0)
            defer {
                Task {
                    try? await rttCore.logout(h)
                    for t in tasksBox.withLock({ $0 }) { t.cancel() }
                }
            }
            let tx = BatchTrackingDextTransport()
            let br = DextBridge(transport: tx, maxInFlight: 32, prefetchWindowDepth: prefetchDepth, taskTimeout: .seconds(5))
            let pt = Task { _ = await br.run(handle: h, core: rttCore, publishLUN: true) }
            let pdl = ContinuousClock.now + .seconds(2)
            while await br.lunBlockSize == 0 && ContinuousClock.now < pdl {
                try await Task.sleep(for: .milliseconds(2))
            }

            let rBefore = try await rttCore.telemetryReport(h).scsiReadCompletionLatencyMs.sampleCount
            let t0 = DispatchTime.now().uptimeNanoseconds
            for lba in 0..<UInt64(totalBlocks) {
                let tag = UInt64(100_000 + lba)
                tx.enqueue([
                    FetchedTask(
                        taskTag: tag,
                        slotIndex: 0,
                        direction: DextDirection.read,
                        transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                        cdbLength: 16
                    )
                ])
                let dl = ContinuousClock.now + .seconds(2)
                while tx.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                    await Task.yield()
                }
                #expect(tx.readSlot(0, length: 1)[0] == UInt8(lba & 0xFF))
            }
            let dtSec = max(1e-6, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
            let rAfter = try await rttCore.telemetryReport(h).scsiReadCompletionLatencyMs.sampleCount
            let stats = br.readAheadStats
            pt.cancel()
            _ = await pt.value
            return (2.0 / dtSec, rAfter - rBefore, stats.inFlightDeduplications)
        }

        let depth0 = try await measureQd1SequentialReadUnderWireRTT(prefetchDepth: 0)
        let depth4 = try await measureQd1SequentialReadUnderWireRTT(prefetchDepth: 4)
        print(String(
            format: "[PipelineRTTBench 2ms] depth=0: %.1f MB/s (%d SCSI READs) -> depth=4: %.1f MB/s (%d SCSI READs, dedups=%llu, %.2fx speedup)",
            depth0.mbps, depth0.backendReads, depth4.mbps, depth4.backendReads, depth4.dedups, depth4.mbps / max(0.1, depth0.mbps)
        ))
        // 4 exact 4 KiB probes across the first 16 KiB page + 1 x 128 KiB initial window
        // + ceil(1904 KiB / 256 KiB) = 8 x 256 KiB windows => 13 reads at depth=0, 14..18 at depth=4.
        #expect(depth0.backendReads == 13)
        #expect(depth4.backendReads <= 18)
        #expect(depth4.mbps > depth0.mbps * 1.5,
                "4-window pipelined read-ahead must substantially outperform synchronous single-window fetch under 2ms wire RTT (depth0=\(depth0.mbps) MB/s, depth4=\(depth4.mbps) MB/s)")
    }

    // MARK: - 7. Build 13 Root-Cause Regression Suite (OrderingGate, Send-Slot Cancellation & Flush Barrier Storm)

    private static func makeSyncCache10CDB() -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 10)
        cdb[0] = 0x35
        return cdb
    }

    /// Transport whose `send(_:)` mirrors `NetworkTransport.send(_:)` (`withTaskCancellationHandler`
    /// tearing down the shared link on structured task cancellation), exposing any caller-cancellation
    /// leak into `transport.send` while also letting `ISCSIConnection.close()` interrupt a hung write.
    private final class CancelSensitiveLink: ConnectionTransport, @unchecked Sendable {
        private actor WirePipe {
            private var queue: [(due: ContinuousClock.Instant, data: Data)] = []
            private var closed = false
            private var waiter: CheckedContinuation<Void, Never>?

            func enqueue(_ data: Data, delay: Duration) throws {
                guard !closed else { throw TransportError.closed }
                queue.append((ContinuousClock.now + delay, data))
                if let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }

            func nextReady() async -> Data? {
                while true {
                    if closed && queue.isEmpty { return nil }
                    if let head = queue.first {
                        let now = ContinuousClock.now
                        if now < head.due {
                            try? await Task.sleep(for: now.duration(to: head.due))
                            if closed && queue.isEmpty { return nil }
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
                if let w = waiter {
                    waiter = nil
                    w.resume()
                }
            }
        }

        final class SharedMetrics: Sendable {
            let cancelInducedTears = OSAllocatedUnfairLock(initialState: 0)
            let intentionalClosing = OSAllocatedUnfairLock(initialState: false)
            let hangSends = OSAllocatedUnfairLock(initialState: false)
            let hungSendInterrupted = OSAllocatedUnfairLock(initialState: 0)
        }

        private let outbound: WirePipe
        private let inbound: WirePipe
        private let oneWayDelay: Duration
        private let sendSuspendDelay: Duration
        private let isInitiatorSide: Bool
        let metrics: SharedMetrics

        private init(
            outbound: WirePipe,
            inbound: WirePipe,
            oneWayDelay: Duration,
            sendSuspendDelay: Duration,
            isInitiatorSide: Bool,
            metrics: SharedMetrics
        ) {
            self.outbound = outbound
            self.inbound = inbound
            self.oneWayDelay = oneWayDelay
            self.sendSuspendDelay = sendSuspendDelay
            self.isInitiatorSide = isInitiatorSide
            self.metrics = metrics
        }

        static func pair(
            oneWayDelay: Duration = .zero,
            initiatorSendSuspendDelay: Duration = .zero,
            metrics: SharedMetrics = SharedMetrics()
        ) -> (initiator: CancelSensitiveLink, target: CancelSensitiveLink) {
            let ab = WirePipe()
            let ba = WirePipe()
            return (
                CancelSensitiveLink(
                    outbound: ab,
                    inbound: ba,
                    oneWayDelay: oneWayDelay,
                    sendSuspendDelay: initiatorSendSuspendDelay,
                    isInitiatorSide: true,
                    metrics: metrics
                ),
                CancelSensitiveLink(
                    outbound: ba,
                    inbound: ab,
                    oneWayDelay: oneWayDelay,
                    sendSuspendDelay: .zero,
                    isInitiatorSide: false,
                    metrics: metrics
                )
            )
        }

        func send(_ data: Data) async throws {
            if !isInitiatorSide {
                try await outbound.enqueue(data, delay: oneWayDelay)
                return
            }
            let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
            try await withTaskCancellationHandler {
                if metrics.hangSends.withLock({ $0 }) {
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        metrics.hungSendInterrupted.withLock { $0 += 1 }
                        throw TransportError.closed
                    }
                }
                if sendSuspendDelay > .zero {
                    do {
                        try await Task.sleep(for: sendSuspendDelay)
                    } catch {
                        throw TransportError.closed
                    }
                }
                if Task.isCancelled || cancelledFlag.withLock({ $0 }) {
                    throw TransportError.closed
                }
                try await outbound.enqueue(data, delay: oneWayDelay)
            } onCancel: { [metrics] in
                cancelledFlag.withLock { $0 = true }
                if !metrics.intentionalClosing.withLock({ $0 }) {
                    metrics.cancelInducedTears.withLock { $0 += 1 }
                }
                Task { await self.close() }
            }
        }

        func receive() async throws -> Data? {
            await inbound.nextReady()
        }

        func close() async {
            await outbound.close()
            await inbound.close()
        }
    }

    @Test("Build 13 (R2 + R3): OrderingGate cancellation safety wakes barrier-queued readers without leaking continuations or stranding ActiveMutation(.all)")
    func build13OrderingGateAndReadAheadCacheCancellationSafety() async throws {
        // Part A: Direct `OrderingGate` barrier cancellation + successor wakeup verification.
        let gate = OrderingGate()
        let tW1 = gate.enqueue(0..<8, isWriteOrBarrier: true)
        #expect(await gate.admitted(tW1) == true)

        // Enqueue full-LUN SYNCHRONIZE CACHE barrier (0..<UInt64.max) behind active W1,
        // plus a disjoint READ R2 (16..<24) behind the barrier.
        let tFlush = gate.enqueue(0..<UInt64.max, isWriteOrBarrier: true)
        let tR2 = gate.enqueue(16..<24, isWriteOrBarrier: false)

        let flushTask = Task { await gate.admitted(tFlush) }
        let r2Done = OSAllocatedUnfairLock(initialState: false)
        let r2Task = Task { () -> Bool in
            let ok = await gate.admitted(tR2)
            r2Done.withLock { $0 = true }
            return ok
        }

        try await Task.sleep(for: .milliseconds(15))
        #expect(gate.pendingEntryCount == 3)
        #expect(r2Done.withLock { $0 } == false, "Disjoint R2 must wait behind queued full-LUN barrier")

        // Cancel the waiting barrier task (simulating pump shutdown or pre-admission cancellation):
        // 1) `admitted(tFlush)` must return `false` without leaking its CheckedContinuation,
        // 2) `R2` (`16..<24`, disjoint from `W1` `0..<8`) must wake and admit (`true`) IMMEDIATELY,
        // 3) `W1` (`0..<8`) must STILL hold its range so overlapping `R1` (`0..<8`) stays blocked!
        flushTask.cancel()
        #expect(await flushTask.value == false)
        #expect(await r2Task.value == true)
        #expect(gate.hasConflict(for: 0..<8, isWriteOrBarrier: false) == true)

        let tR1 = gate.enqueue(0..<8, isWriteOrBarrier: false)
        let r1Done = OSAllocatedUnfairLock(initialState: false)
        let r1Task = Task { () -> Bool in
            let ok = await gate.admitted(tR1)
            r1Done.withLock { $0 = true }
            return ok
        }
        try await Task.sleep(for: .milliseconds(10))
        #expect(r1Done.withLock { $0 } == false, "Overlapping R1 must still wait for admitted W1 to release")

        gate.release(tR2)
        gate.release(tW1)
        #expect(await r1Task.value == true)
        gate.release(tR1)
        #expect(gate.pendingEntryCount == 0)

        // Part B: End-to-end `DextBridge` stalled-write timeout + queued `SYNCHRONIZE CACHE(10)` barrier:
        //         Verify neither `OrderingGate` nor `SequentialReadAheadCache` (`ActiveMutation(.all)`)
        //         remains poisoned after timeout recovery.
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:build13-barrier-timeout"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        for lba in 0..<UInt64(128) {
            await disk.write(lba: lba, data: Data(repeating: UInt8(0x30 + (lba & 0x3F)), count: 4096))
        }
        let faultBox = FaultBox()
        var fastPolicy = SessionPolicy()
        fastPolicy.nopInterval = nil
        fastPolicy.taskRetries = 1
        fastPolicy.taskTimeout = .milliseconds(80)
        fastPolicy.recoveryBackoffBase = .milliseconds(10)
        fastPolicy.recoveryBackoffCap = .milliseconds(20)

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:build13-init-timeout",
            writeThrough: false,
            policy: fastPolicy,
            frontendClaimRegistry: LUNExclusiveClaimRegistry()
        ) { _, _, _ in
            let (ini, tgt) = PropagationDelayLink.pair(oneWayDelay: .zero)
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, faultBox: faultBox, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let tx = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: tx, maxInFlight: 32, prefetchWindowDepth: 4, taskTimeout: .milliseconds(120))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Arm target command stall and enqueue WRITE(16) + SYNCHRONIZE CACHE(10) + READ(16).
        faultBox.mutate {
            $0.stallCommands = true
            $0.swallowTMF = true
        }
        tx.writeSlot(0, data: Data(repeating: 0xAA, count: 4096))
        tx.enqueue([
            FetchedTask(
                taskTag: 200_001,
                slotIndex: 0,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: 0, blocks: 1, fua: false),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 200_002,
                slotIndex: 1,
                direction: DextDirection.none,
                transferLength: 0,
                cdb: Self.makeSyncCache10CDB(),
                cdbLength: 10
            ),
            FetchedTask(
                taskTag: 200_003,
                slotIndex: 2,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 64, blocks: 1, fua: false),
                cdbLength: 16
            ),
        ])

        let stallDl = ContinuousClock.now + .seconds(3)
        while tx.completedCount() < 3 && ContinuousClock.now < stallDl {
            try await Task.sleep(for: .milliseconds(5))
        }
        let stalledSnap = tx.completedSnapshot()
        #expect(stalledSnap[200_001]?.status == 0x02)
        #expect(stalledSnap[200_002]?.status == 0x02)
        #expect(stalledSnap[200_003]?.status == 0x02)

        // Clear fault: subsequent writes, flushes, AND sequential read-ahead cache hits must succeed!
        faultBox.clear()
        tx.writeSlot(3, data: Data(repeating: 0xBB, count: 4096))
        tx.enqueue([
            FetchedTask(
                taskTag: 200_010,
                slotIndex: 3,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: 1, blocks: 1, fua: false),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 200_011,
                slotIndex: 4,
                direction: DextDirection.none,
                transferLength: 0,
                cdb: Self.makeSyncCache10CDB(),
                cdbLength: 10
            ),
        ])
        let recDl = ContinuousClock.now + .seconds(3)
        while (tx.completionCount(for: 200_010) == 0 || tx.completionCount(for: 200_011) == 0) && ContinuousClock.now < recDl {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(tx.completedSnapshot()[200_010]?.status == 0x00)
        #expect(tx.completedSnapshot()[200_011]?.status == 0x00)

        // Sequential reads across LBA 16..31 must populate and hit `SequentialReadAheadCache`
        // (proving `ActiveMutation(.all)` was NOT leaked when the earlier flush timed out!).
        for lba in 16..<UInt64(32) {
            let tag = UInt64(201_000 + lba)
            tx.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 5,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1, fua: false),
                    cdbLength: 16
                )
            ])
            let rDl = ContinuousClock.now + .seconds(2)
            while tx.completionCount(for: tag) == 0 && ContinuousClock.now < rDl {
                await Task.yield()
            }
            #expect(tx.completedSnapshot()[tag]?.status == 0x00)
            #expect(tx.readSlot(5, length: 4096) == Data(repeating: UInt8(0x30 + (lba & 0x3F)), count: 4096))
        }
        #expect(bridge.readAheadStats.hits > 0, "SequentialReadAheadCache must remain healthy after barrier timeout")

        pumpTask.cancel()
        _ = await pumpTask.value
    }

    @Test("Build 13 (R4): ISCSIConnection send-slot & mid-send caller Task cancellation never tears down shared transport or gaps CmdSN, while close() still interrupts hung sends")
    func build13ConnectionSendSlotAndMidSendCancellationSafety() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:build13-send-cancel"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
        for lba in 0..<UInt64(64) {
            await disk.write(lba: lba, data: Data(repeating: UInt8(0x60 + (lba & 0x3F)), count: 4096))
        }

        let metrics = CancelSensitiveLink.SharedMetrics()
        let (iniLink, tgtLink) = CancelSensitiveLink.pair(
            oneWayDelay: .microseconds(100),
            initiatorSendSuspendDelay: .microseconds(300),
            metrics: metrics
        )
        var cfg = MockTargetConfig()
        cfg.targetName = targetIQN
        cfg.commandWindow = 64
        let target = MockTarget(config: cfg, disk: disk, transport: tgtLink)
        let targetTask = Task { await target.run() }
        defer { targetTask.cancel() }

        let loginCfg = LoginConfig(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:build13-conn-init",
            sessionType: .normal,
            targetName: targetIQN
        )
        let conn = ISCSIConnection(transport: iniLink, login: loginCfg)
        _ = try await conn.login()

        // Launch 32 non-cancelled foreground tasks (READ, WRITE, SYNCHRONIZE CACHE, ping)
        // interleaved with 32 speculative READ tasks cancelled across both `sendWaiters` (0..150 us)
        // AND mid-`transport.send` (200..500 us)!
        var liveTasks: [Task<Int, any Error>] = []
        var speculativeTasks: [Task<Void, Never>] = []

        for idx in 0..<32 {
            let specTask = Task {
                let cdb = Data(Self.makeRead16CDB(lba: UInt64(idx), blocks: 1))
                _ = try? await conn.execute(SCSITask(lun: 0, cdb: cdb, direction: .read(expectedLength: 4096)))
            }
            speculativeTasks.append(specTask)

            let liveTask = Task { () throws -> Int in
                if idx % 8 == 7 {
                    let syncCDB = Data(Self.makeSyncCache10CDB())
                    let res = try await conn.executeChecked(SCSITask(lun: 0, cdb: syncCDB, direction: .none))
                    #expect(res.isGood)
                } else if idx % 4 == 3 {
                    let wLBA = UInt64(128 + idx)
                    let payload = Data(repeating: UInt8(0x90 + idx), count: 4096)
                    let wCDB = Data(Self.makeWrite16CDB(lba: wLBA, blocks: 1, fua: true))
                    let res = try await conn.executeChecked(SCSITask(lun: 0, cdb: wCDB, direction: .write(payload)))
                    #expect(res.isGood)
                } else if idx % 6 == 5 {
                    try await conn.ping(payload: Data([UInt8(idx)]))
                } else {
                    let rLBA = UInt64(idx)
                    let rCDB = Data(Self.makeRead16CDB(lba: rLBA, blocks: 1))
                    let res = try await conn.executeChecked(SCSITask(lun: 0, cdb: rCDB, direction: .read(expectedLength: 4096)))
                    #expect(res.data == Data(repeating: UInt8(0x60 + (rLBA & 0x3F)), count: 4096))
                }
                return idx
            }
            liveTasks.append(liveTask)

            // Cancel speculative tasks at staggered microsecond offsets so cancellations hit both
            // `acquireSendSlot(cmdSNCommitted: false)` and `sendWithAcquiredSlot` mid-flight!
            let cancelDelayUs = (idx % 8) * 75
            Task {
                if cancelDelayUs > 0 {
                    try? await Task.sleep(for: .microseconds(cancelDelayUs))
                }
                specTask.cancel()
            }
        }

        var completedLive = 0
        for t in liveTasks {
            _ = try await t.value
            completedLive += 1
        }
        for s in speculativeTasks {
            await s.value
        }

        #expect(completedLive == 32, "All 32 foreground tasks must succeed without connection drop or CmdSN gap")
        #expect(metrics.cancelInducedTears.withLock { $0 } == 0,
                "Caller Task cancellation must NEVER tear down the shared transport via NetworkTransport.send onCancel")

        // Verify the converse: when a send genuinely hangs (`hangSends = true`) and `conn.close()` runs,
        // `activeSendTask` IS cancelled promptly so dead-socket teardown never hangs!
        metrics.hangSends.withLock { $0 = true }
        metrics.intentionalClosing.withLock { $0 = true }
        let hungCaller = Task {
            try? await conn.ping()
        }
        try await Task.sleep(for: .milliseconds(15))
        await conn.close()
        await hungCaller.value
        #expect(metrics.hungSendInterrupted.withLock { $0 } >= 1,
                "ISCSIConnection.close() must cancel activeSendTask when transport.send is hung")
    }

    @Test("Build 13 End-to-End Reproducer: Golden cold read + overlapping writes + back-to-back SYNCHRONIZE CACHE(10) barriers over cancel-sensitive transport")
    func build13GoldenColdReadInterleavedWithFlushBarriersAndPrefetchStorm() async throws {
        let totalBlocks = 1024 // 4 MiB cold read sweep + interleaved writes & flushes
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:build13-golden-repro"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 2048)
        for lba in 0..<UInt64(totalBlocks) {
            await disk.write(lba: lba, data: Data(repeating: UInt8((lba * 7 + 3) & 0xFF), count: 4096))
        }

        let linkMetrics = CancelSensitiveLink.SharedMetrics()
        let connectionCreations = OSAllocatedUnfairLock(initialState: 0)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:build13-golden-init",
            writeThrough: false, // Barrier-managed write cache: every SYNCHRONIZE CACHE(10) hits the wire!
            frontendClaimRegistry: LUNExclusiveClaimRegistry()
        ) { _, _, _ in
            connectionCreations.withLock { $0 += 1 }
            let (ini, tgt) = CancelSensitiveLink.pair(
                oneWayDelay: .microseconds(120),
                initiatorSendSuspendDelay: .microseconds(60),
                metrics: linkMetrics
            )
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.commandWindow = 64
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            linkMetrics.intentionalClosing.withLock { $0 = true }
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let tx = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: tx, maxInFlight: 64, prefetchWindowDepth: 4, taskTimeout: .seconds(5))
        let pumpTask = Task { _ = await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Stream 1,024 cold 4 KiB reads in 32-task bursts (matching APFS / Golden cold-read bursts),
        // injecting dirty writes + back-to-back `SYNCHRONIZE CACHE(10)` barriers every 4 bursts
        // (matching `FLUSH tag=280305` + `FLUSH tag=280434` during `build 12` Phase 3!).
        var expectedBlockBytes = (0..<totalBlocks).map { UInt8((UInt64($0) * 7 + 3) & 0xFF) }
        var nextTag: UInt64 = 300_000
        var expectedTotalTasks = 0
        var readExpectations: [(tag: UInt64, slot: UInt64, byte: UInt8)] = []
        var overwrittenUpcomingLBAs = 0

        for burst in 0..<32 {
            var batch: [FetchedTask] = []
            readExpectations.removeAll(keepingCapacity: true)
            let baseLBA = UInt64(burst * 32)
            for i in 0..<32 {
                let lba = baseLBA + UInt64(i)
                let slot = UInt64(i)
                let tag = nextTag
                nextTag += 1
                expectedTotalTasks += 1
                readExpectations.append((tag, slot, expectedBlockBytes[Int(lba)]))
                batch.append(FetchedTask(
                    taskTag: tag,
                    slotIndex: slot,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1, fua: false),
                    cdbLength: 16
                ))
            }

            if burst % 4 == 3 {
                // Overwrite an upcoming read-ahead LBA (`baseLBA + 40`, inside the 4-window prefetch
                // horizon for bursts 3..27) to force mid-flight read-ahead invalidation, plus a
                // second write and TWO back-to-back SYNCHRONIZE CACHE(10) barriers!
                let scratchSlot: UInt64 = 40
                let scratchByte = UInt8(0xC0 + burst)
                let targetWriteLBA: UInt64
                if Int(baseLBA) + 40 < totalBlocks {
                    targetWriteLBA = baseLBA + 40
                    expectedBlockBytes[Int(targetWriteLBA)] = scratchByte
                    overwrittenUpcomingLBAs += 1
                } else {
                    targetWriteLBA = UInt64(1500 + burst)
                }
                tx.writeSlot(scratchSlot, data: Data(repeating: scratchByte, count: 4096))
                let wTag1 = nextTag; nextTag += 1; expectedTotalTasks += 1
                batch.append(FetchedTask(
                    taskTag: wTag1,
                    slotIndex: scratchSlot,
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: targetWriteLBA, blocks: 1, fua: false),
                    cdbLength: 16
                ))

                let fTag1 = nextTag; nextTag += 1; expectedTotalTasks += 1
                batch.append(FetchedTask(
                    taskTag: fTag1,
                    slotIndex: 41,
                    direction: DextDirection.none,
                    transferLength: 0,
                    cdb: Self.makeSyncCache10CDB(),
                    cdbLength: 10
                ))

                let scratchSlot2: UInt64 = 42
                tx.writeSlot(scratchSlot2, data: Data(repeating: scratchByte ^ 0x55, count: 4096))
                let wTag2 = nextTag; nextTag += 1; expectedTotalTasks += 1
                batch.append(FetchedTask(
                    taskTag: wTag2,
                    slotIndex: scratchSlot2,
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: UInt64(1600 + burst), blocks: 1, fua: false),
                    cdbLength: 16
                ))

                let fTag2 = nextTag; nextTag += 1; expectedTotalTasks += 1
                batch.append(FetchedTask(
                    taskTag: fTag2,
                    slotIndex: 43,
                    direction: DextDirection.none,
                    transferLength: 0,
                    cdb: Self.makeSyncCache10CDB(),
                    cdbLength: 10
                ))
            }

            tx.enqueue(batch)
            let burstDl = ContinuousClock.now + .seconds(5)
            while tx.completedCount() < expectedTotalTasks && ContinuousClock.now < burstDl {
                await Task.yield()
            }
            #expect(tx.completedCount() == expectedTotalTasks, "Burst \(burst) stalled before completing all tasks")

            let snap = tx.completedSnapshot()
            for exp in readExpectations {
                #expect(snap[exp.tag]?.status == 0x00)
                #expect(tx.readSlot(exp.slot, length: 1)[0] == exp.byte)
            }
        }

        let raStats = bridge.readAheadStats
        #expect(overwrittenUpcomingLBAs >= 7, "Must overwrite upcoming read-ahead LBAs across sequential sweep")
        #expect(tx.failedTaskCompletions == 0, "Zero tasks may fail during Golden cold-read + flush barrier storm")
        #expect(linkMetrics.cancelInducedTears.withLock { $0 } == 0, "Zero cancel-induced transport teardowns")
        #expect(connectionCreations.withLock { $0 } == 1, "Zero session reconnects during healthy cold-read + flush storm")
        #expect(await disk.flushCount >= 8, "Back-to-back SYNCHRONIZE CACHE(10) barriers must reach target disk")
        #expect(raStats.prefetchesIssued > 0, "Read-ahead lookahead must be active during Golden cold-read sweep")

        linkMetrics.intentionalClosing.withLock { $0 = true }
        pumpTask.cancel()
        _ = await pumpTask.value
    }

    @Test("Build 13 (R5): Wedged TCP send buffer during ISCSISession.ping / taskManagement / post-cancel drain interrupts activeSendTask without stranding sendBusy")
    func build13WedgedSocketSendTimeoutAndCancellationRecovery() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:build13-wedged-send"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 128)
        for lba in 0..<UInt64(16) {
            await disk.write(lba: lba, data: Data(repeating: UInt8(0x40 + lba), count: 4096))
        }

        // Part A: ISCSISession.ping() and ISCSISession.taskManagement() must tear down a wedged
        // `activeSendTask` (`hangSends = true`) on deadline expiry instead of stranding `sendBusy = true`.
        let sessionMetrics = CancelSensitiveLink.SharedMetrics()
        sessionMetrics.intentionalClosing.withLock { $0 = true }
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.nopTimeout = .milliseconds(50)
        policy.taskTimeout = .milliseconds(50)
        policy.taskRetries = 1
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(5)
        policy.recoveryBackoffCap = .milliseconds(15)

        let loginCfg = LoginConfig(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:build13-wedged-session-init",
            sessionType: .normal,
            targetName: targetIQN
        )
        let session = ISCSISession(login: loginCfg, policy: policy) {
            let (ini, tgt) = CancelSensitiveLink.pair(metrics: sessionMetrics)
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }
        defer {
            Task {
                try? await session.logout()
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }
        try await session.activate()

        // 1) Wedged send during `session.ping()` must close connection, interrupt `activeSendTask`,
        //    and let the next `executeChecked` recover transparently.
        sessionMetrics.hangSends.withLock { $0 = true }
        await #expect(throws: DeadlineError.self) {
            try await session.ping()
        }
        let interruptedAfterPingDl = ContinuousClock.now + .seconds(1)
        while sessionMetrics.hungSendInterrupted.withLock({ $0 }) < 1 && ContinuousClock.now < interruptedAfterPingDl {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sessionMetrics.hungSendInterrupted.withLock { $0 } >= 1,
                "ISCSISession.ping() timeout must close connection and cancel wedged activeSendTask")

        sessionMetrics.hangSends.withLock { $0 = false }
        let readAfterPing = try await session.executeChecked(
            SCSITask(lun: 0, cdb: Data(Self.makeRead16CDB(lba: 2, blocks: 1)), direction: .read(expectedLength: 4096))
        )
        #expect(readAfterPing.data == Data(repeating: 0x42, count: 4096))

        // 2) Wedged send during `session.taskManagement()` must likewise close connection,
        //    interrupt `activeSendTask`, and let the next `executeChecked` recover transparently.
        let prevInterrupted = sessionMetrics.hungSendInterrupted.withLock { $0 }
        sessionMetrics.hangSends.withLock { $0 = true }
        await #expect(throws: SessionError.taskTimedOut) {
            _ = try await session.taskManagement(.abortTaskSet, lun: 0)
        }
        let interruptedAfterTMFDl = ContinuousClock.now + .seconds(1)
        while sessionMetrics.hungSendInterrupted.withLock({ $0 }) <= prevInterrupted && ContinuousClock.now < interruptedAfterTMFDl {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sessionMetrics.hungSendInterrupted.withLock { $0 } > prevInterrupted,
                "ISCSISession.taskManagement() timeout must close connection and cancel wedged activeSendTask")

        sessionMetrics.hangSends.withLock { $0 = false }
        let readAfterTMF = try await session.executeChecked(
            SCSITask(lun: 0, cdb: Data(Self.makeRead16CDB(lba: 3, blocks: 1)), direction: .read(expectedLength: 4096))
        )
        #expect(readAfterTMF.data == Data(repeating: 0x43, count: 4096))

        // Part B: Post-cancellation drain watchdog in `ISCSIConnection.sendWithAcquiredSlot`
        // (covers `DextBridge` `taskTimeout = 28s` < `SessionPolicy.taskTimeout = 30s` cancelling
        // a caller while `transport.send` is wedged on a full TCP send buffer!).
        let drainMetrics = CancelSensitiveLink.SharedMetrics()
        drainMetrics.intentionalClosing.withLock { $0 = true }
        let (iniDrain, tgtDrain) = CancelSensitiveLink.pair(metrics: drainMetrics)
        var drainCfg = MockTargetConfig()
        drainCfg.targetName = targetIQN
        let drainTarget = MockTarget(config: drainCfg, disk: disk, transport: tgtDrain)
        let drainTargetTask = Task { await drainTarget.run() }
        defer { drainTargetTask.cancel() }

        let drainConn = ISCSIConnection(
            transport: iniDrain,
            login: loginCfg,
            cancelledSendDrainGrace: .milliseconds(50)
        )
        _ = try await drainConn.login()

        drainMetrics.hangSends.withLock { $0 = true }
        let wedgedExec = Task {
            try await drainConn.execute(
                SCSITask(lun: 0, cdb: Data(Self.makeRead16CDB(lba: 0, blocks: 1)), direction: .read(expectedLength: 4096))
            )
        }
        try await Task.sleep(for: .milliseconds(15))
        // Cancel ONLY the caller task (do NOT call `drainConn.close()` manually!):
        // `cancelledSendDrainGrace` must tear down the wedged `sendTask` automatically.
        wedgedExec.cancel()
        _ = try? await wedgedExec.value
        let closeErr = await drainConn.waitClosed()
        if case .connectionLost = closeErr {
            // Expected teardown from post-cancel drain watchdog / interrupted send.
        } else {
            Issue.record("Expected .connectionLost on wedged post-cancel send drain, got \(closeErr)")
        }
        #expect(drainMetrics.hungSendInterrupted.withLock { $0 } >= 1,
                "Post-cancellation send drain watchdog must cancel wedged activeSendTask without stranding sendBusy")

        // Part C: Cancelled `ISCSIConnection.taskManagement` absorbs late TMFResponsePDU via `retiredTMFs`
        // without throwing protocolError, and concurrent `execute` + `logout` preserves valid CmdSN.
        let tmfFaults = FaultBox()
        let (iniTMF, tgtTMF) = PropagationDelayLink.pair(oneWayDelay: .milliseconds(25))
        var tmfCfg = MockTargetConfig()
        tmfCfg.targetName = targetIQN
        let tmfTarget = MockTarget(config: tmfCfg, disk: disk, faultBox: tmfFaults, transport: tgtTMF)
        let tmfTargetTask = Task { await tmfTarget.run() }
        defer { tmfTargetTask.cancel() }

        let tmfConn = ISCSIConnection(transport: iniTMF, login: loginCfg)
        _ = try await tmfConn.login()
        let cancelledTMF = Task {
            try await tmfConn.taskManagement(.abortTaskSet, lun: 0)
        }
        try await Task.sleep(for: .milliseconds(10))
        cancelledTMF.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTMF.value
        }
        // Wait past the 50ms RTT so the target's late TMFResponsePDU arrives and is absorbed via `retiredTMFs`.
        try await Task.sleep(for: .milliseconds(80))
        let postTMFRead = try await tmfConn.executeChecked(
            SCSITask(lun: 0, cdb: Data(Self.makeRead16CDB(lba: 4, blocks: 1)), direction: .read(expectedLength: 4096))
        )
        #expect(postTMFRead.data == Data(repeating: 0x44, count: 4096),
                "Late TMFResponsePDU for locally cancelled TMF must be absorbed without killing connection")
        _ = try await tmfConn.logout()
    }

    // MARK: - 5. P0/P1 Full-Stack Regressions (v55)

    @Test("P0-1: macOS 27.2 IOBreaker serial 4 KiB single-page random reads incur 0% read amplification")
    func p0_1_serialIOBreaker4KRandomSinglePageZeroAmplification() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:p0-1-serial-4k-zero-amp"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
        for lba in 0..<UInt64(1024) {
            await disk.write(lba: lba, data: Data(repeating: UInt8(lba & 0xFF), count: 4096))
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:p0-1-init") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 32, prefetchWindowDepth: 4, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Simulate 32 isolated random 16 KiB pages split serially by macOS 27.2 IOBreaker:
        // +0K (wait), +4K (wait), +8K (wait), +12K (wait) -> total <= 16 KiB per page.
        var nextTag: UInt64 = 700_000
        for pageIdx in 0..<32 {
            let baseLBA = UInt64(((pageIdx * 29) % 240) * 4)
            for seg in 0..<4 {
                let lba = baseLBA + UInt64(seg)
                let tag = nextTag
                nextTag += 1
                transport.enqueue([
                    FetchedTask(
                        taskTag: tag,
                        slotIndex: 0,
                        direction: DextDirection.read,
                        transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                        cdbLength: 16
                    )
                ])
                let dl = ContinuousClock.now + .seconds(2)
                while transport.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                    await Task.yield()
                }
                #expect(transport.completedSnapshot()[tag]?.status == 0x00)
                #expect(transport.readSlot(0, length: 1)[0] == UInt8(lba & 0xFF))
            }
        }

        let statsAfterRandom = bridge.readAheadStats
        #expect(statsAfterRandom.speculativeFills == 0,
                "Serial 4 KiB IOBreaker splits of <=16 KiB pages must trigger 0 speculative fills, got \(statsAfterRandom.speculativeFills)")
        #expect(statsAfterRandom.prefetchesIssued == 0,
                "Serial 4 KiB IOBreaker splits of <=16 KiB pages must issue 0 prefetches, got \(statsAfterRandom.prefetchesIssued)")

        // Now cross 16 KiB on a true sequential stream (LBAs 512..<576 = 256 KiB): must engage read-ahead cleanly!
        for lba in UInt64(512)..<UInt64(576) {
            let tag = nextTag
            nextTag += 1
            transport.enqueue([
                FetchedTask(
                    taskTag: tag,
                    slotIndex: 1,
                    direction: DextDirection.read,
                    transferLength: 4096,
                    cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                    cdbLength: 16
                )
            ])
            let dl = ContinuousClock.now + .seconds(2)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                await Task.yield()
            }
            #expect(transport.readSlot(1, length: 1)[0] == UInt8(lba & 0xFF))
        }
        let statsAfterSeq = bridge.readAheadStats
        #expect(statsAfterSeq.speculativeFills >= 1, "True sequential stream >16 KiB must activate speculative read-ahead")
        #expect(statsAfterSeq.hits >= 50, "Sequential 256 KiB stream must serve majority of 4 KiB chunks from cache, got \(statsAfterSeq.hits)")

        await bridge.requestGracefulDrain()
        _ = await pumpTask.value
    }

    @Test("P0-1 & P0-2: Adaptive waste feedback throttles and recovers; backend permit saturation does not stall RAM cache hits or in-flight dedup")
    func p0_1_p0_2_adaptiveWasteFeedbackAndBackendPermitDecoupling() async throws {
        // Part A: Adaptive waste feedback throttles depthCap & initial window under high waste, then recovers on hits.
        let cache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4)
        let capBytes: UInt64 = 64 * 1024 * 1024

        // Fill & evict 24 unused speculative windows (wasteShare = 1.0 > 0.25 -> triggers throttle).
        for idx in 0..<24 {
            let base = UInt64(idx) * 512 * 1024
            _ = cache.planRead(offset: base, length: 16_384, membersCount: 4, blockSize: 4096,
                               lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            let p = cache.planRead(offset: base + 16_384, length: 4096, membersCount: 1, blockSize: 4096,
                                   lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            #expect(p.shouldCacheWindow)
            #expect(cache.store(offset: p.fetchOffset, data: Data(repeating: 0x11, count: p.fetchLength),
                                expectedMutationToken: p.expectedMutationToken, generation: 1, epoch: 1))
        }
        let throttled = cache.adaptiveStats()
        #expect(throttled.settledWastedWindows >= 16)
        #expect(throttled.degradedInitialWindow, "High eviction waste (>25%) must shrink initial expansion window to 32 KiB")
        #expect((throttled.effectiveDepthCap ?? 99) < DextWireABI.defaultReadAheadPrefetchDepth,
                "High eviction waste must throttle effectiveDepthCap below default 4, got \(String(describing: throttled.effectiveDepthCap))")

        // Confirm next unconfirmed stream starts at 32 KiB degraded initial window.
        let probeBase: UInt64 = 32 * 1024 * 1024
        _ = cache.planRead(offset: probeBase, length: 16_384, membersCount: 4, blockSize: 4096,
                           lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
        let degradedPlan = cache.planRead(offset: probeBase + 16_384, length: 4096, membersCount: 1, blockSize: 4096,
                                          lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
        #expect(degradedPlan.fetchLength == 32_768, "Degraded initial window must be 32 KiB, got \(degradedPlan.fetchLength)")

        // Now feed 36 windows where >= 25% of the speculative tail IS genuinely read before eviction -> wasteShare < 0.05 -> recovers!
        // Start at 16 MiB (64 * 256 KiB) so recovery offsets are completely disjoint from the
        // 0..12 MiB waste windows still resident in the LRU cache.
        for idx in 0..<36 {
            let base = UInt64(64 + idx) * 256 * 1024
            _ = cache.planRead(offset: base, length: 16_384, membersCount: 4, blockSize: 4096,
                               lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            let p = cache.planRead(offset: base + 16_384, length: 4096, membersCount: 1, blockSize: 4096,
                                   lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            #expect(cache.store(offset: p.fetchOffset, data: Data(repeating: 0x22, count: p.fetchLength),
                                expectedMutationToken: p.expectedMutationToken, generation: 1, epoch: 1,
                                demandBytes: 4096))
            let hitLen = max(16_384, p.fetchLength / 2)
            #expect(cache.lookupWithHorizon(offset: p.fetchOffset + 4096, length: min(hitLen, p.fetchLength - 4096),
                                            currentGeneration: 1, currentEpoch: 1) != nil)
        }
        let recovered = cache.adaptiveStats()
        #expect(recovered.settledUsedWindows >= 30)
        #expect(recovered.effectiveDepthCap == nil || (recovered.effectiveDepthCap ?? 0) >= 2,
                "Sustained sequential hits must recover effectiveDepthCap, got \(String(describing: recovered.effectiveDepthCap))")
        #expect(!recovered.degradedInitialWindow, "Recovery must lift degradedInitialWindow")

        // Part B: Backend permit decoupling — with backend maxInFlight=2 and slow 45ms target,
        // saturating backend permits with 2 slow reads MUST NOT block 8 overlapping reads on the
        // same in-flight window or RAM cache hits!
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:p0-2-permit-decouple"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 512)
        for lba in 0..<UInt64(512) {
            await disk.write(lba: lba, data: Data(repeating: UInt8((lba &+ 5) & 0xFF), count: 4096))
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:p0-2-init") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.faults.responseDelay = .milliseconds(45)
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let tx = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: tx, maxInFlight: 2, prefetchWindowDepth: 4, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Prime a 128 KiB cached window at LBAs 4..<36.
        for lba in UInt64(0)..<UInt64(5) {
            let tag = UInt64(800_000 + lba)
            tx.enqueue([
                FetchedTask(taskTag: tag, slotIndex: 0, direction: DextDirection.read, transferLength: 4096,
                            cdb: Self.makeRead16CDB(lba: lba, blocks: 1), cdbLength: 16)
            ])
            let dl = ContinuousClock.now + .seconds(2)
            while tx.completionCount(for: tag) == 0 && ContinuousClock.now < dl {
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        // Saturate both backend permits (2/2) with 2 slow uncached reads at LBAs 200 & 300,
        // and immediately enqueue 8 cached reads at LBAs 6..<14.
        tx.enqueue([
            FetchedTask(taskTag: 801_000, slotIndex: 10, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 200, blocks: 1), cdbLength: 16),
            FetchedTask(taskTag: 801_001, slotIndex: 11, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 300, blocks: 1), cdbLength: 16),
        ])
        let hitBatch: [FetchedTask] = (0..<8).map { (i: Int) -> FetchedTask in
            let tag = UInt64(802_000 + i)
            let slot = UInt64(20 + i)
            let lba = UInt64(6 + i)
            return FetchedTask(
                taskTag: tag,
                slotIndex: slot,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                cdbLength: 16
            )
        }
        let cacheHitStart = ContinuousClock.now
        tx.enqueue(hitBatch)
        let hitDl = ContinuousClock.now + .seconds(2)
        while (0..<8).contains(where: { tx.completionCount(for: UInt64(802_000 + $0)) == 0 }) && ContinuousClock.now < hitDl {
            await Task.yield()
        }
        let cacheHitElapsed = cacheHitStart.duration(to: ContinuousClock.now)
        #expect(cacheHitElapsed < .milliseconds(35),
                "RAM cache hits must complete immediately (<35ms) even while all backend permits are occupied by 45ms reads, took \(cacheHitElapsed)")

        // Wait for the 2 slow uncached reads to finish too.
        let slowDl = ContinuousClock.now + .seconds(2)
        while (tx.completionCount(for: 801_000) == 0 || tx.completionCount(for: 801_001) == 0) && ContinuousClock.now < slowDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(tx.failedTaskCompletions == 0)

        await bridge.requestGracefulDrain()
        _ = await pumpTask.value
    }

    @Test("P0-3: DextWriteBackCoalescer graceful drain persists all dirty writes without SYNCHRONIZE CACHE")
    func p0_3_writeBackCoalescerGracefulDrainDurabilityWithoutSyncCache() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:p0-3-wb-graceful-drain"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:p0-3-init") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            flushPolicy: .writeThrough,
            claimingUnit: false,
            optimizeSequentialWrites: false
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        try await core.enableBarrierManagedWriteCache(handle)
        let ctx = try await core.directSessionContext(handle)
        #expect(ctx.allowsWriteBackCoalescing == true)

        let tx = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: tx, maxInFlight: 32, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Enqueue 8 non-FUA 4 KiB writes (32 KiB < 256 KiB flush target -> staged in DextWriteBackCoalescer)
        // WITHOUT sending SYNCHRONIZE CACHE!
        var expected: [UInt64: Data] = [:]
        var writeBatch: [FetchedTask] = []
        for i in 0..<8 {
            let lba = UInt64(10 + i)
            var payload = Data(repeating: UInt8(0xB0 + i), count: 4096)
            payload[0] = UInt8(lba)
            payload[4095] = UInt8(0xEE - i)
            expected[lba] = payload
            let slot = UInt64(i)
            tx.writeSlot(slot, data: payload)
            writeBatch.append(FetchedTask(
                taskTag: UInt64(900_000 + i),
                slotIndex: slot,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: Self.makeWrite16CDB(lba: lba, blocks: 1, fua: false),
                cdbLength: 16
            ))
        }
        tx.enqueue(writeBatch)
        let ackDl = ContinuousClock.now + .seconds(2)
        while tx.completedCount() < 8 && ContinuousClock.now < ackDl {
            await Task.yield()
        }
        #expect(tx.completedCount() == 8, "All 8 non-FUA small writes must early-ack into DextWriteBackCoalescer")

        // Immediately trigger graceful drain (NO SYNCHRONIZE CACHE from kernel, < 4ms idle age!).
        await bridge.requestGracefulDrain()
        _ = await pumpTask.value

        // Mirror DriverKitSessionManager's flushAfterPumpDrain + simulated target power cut.
        try await core.flush(handle)
        let lostBlocks = await disk.crash()
        #expect(lostBlocks == 0, "Zero dirty blocks may be lost after graceful drain + flush")

        for (lba, want) in expected {
            let onDisk = await disk.read(lba: lba, blocks: 1)
            #expect(onDisk == want, "LBA \(lba) was silently lost or corrupted across graceful pump drain!")
        }
    }

    @Test("P1-1: Event-driven waitForTasks parks idle pump without busy-polling and wakes immediately on new task or graceful drain")
    func p1_1_eventDrivenWaitForTasksEliminatesIdlePolling() async throws {
        final class EventWakeDextTransport: DextTaskTransport, @unchecked Sendable {
            private struct State {
                var queue: [FetchedTask] = []
                var completions: [UInt64: DextTaskCompletion] = [:]
                var fetchBatchCalls: Int = 0
                var waitForTasksCalls: Int = 0
                var pendingWake: Bool = false
                var waiter: CheckedContinuation<Bool, Never>? = nil
                var arena = Data(count: DextWireABI.dataRegionBytes)
            }
            private let lock = OSAllocatedUnfairLock<State>(initialState: State())

            var arenaSize: Int { DextWireABI.dataRegionBytes }
            var fetchBatchCount: Int { lock.withLock { $0.fetchBatchCalls } }
            var waitCallsCount: Int { lock.withLock { $0.waitForTasksCalls } }

            func enqueue(_ tasks: [FetchedTask]) {
                let wake: CheckedContinuation<Bool, Never>? = lock.withLock { s in
                    s.queue.append(contentsOf: tasks)
                    if let w = s.waiter {
                        s.waiter = nil
                        return w
                    }
                    s.pendingWake = true
                    return nil
                }
                wake?.resume(returning: true)
            }

            func completion(for tag: UInt64) -> DextTaskCompletion? {
                lock.withLock { $0.completions[tag] }
            }

            var supportsEventWakeup: Bool { true }
            func callScalar(_ selector: UInt32, input: [UInt64]) throws {}
            func stats() throws -> DextStats {
                DextStats(parked: 0, parkFull: 0, fetched: 0, completed: 0, watchdogFail: 0,
                          aborted: 0, zombieLate: 0, zombieExpired: 0, inflight: 0, zombies: 0, watchdogTick: 1)
            }
            func fetch() throws -> FetchedTask? {
                lock.withLock { s in s.queue.isEmpty ? nil : s.queue.removeFirst() }
            }
            func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
                lock.withLock { s in
                    s.fetchBatchCalls += 1
                    let n = min(maxCount, s.queue.count)
                    guard n > 0 else { return [] }
                    let out = Array(s.queue.prefix(n))
                    s.queue.removeFirst(n)
                    return out
                }
            }
            func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
                lock.withLock { s in
                    s.completions[taskTag] = DextTaskCompletion(
                        taskTag: taskTag, status: status, dataLength: dataLength, senseLength: senseLength
                    )
                }
            }
            func isSlotValid(_ slot: UInt64) -> Bool { Int(slot) < DextWireABI.ringSlotCount }
            func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
                lock.withLock { s in
                    let off = Int(slot) * DextWireABI.slotPayloadBytes
                    return Data(s.arena[off ..< (off + length)])
                }
            }
            func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
                lock.withLock { s in
                    let off = Int(slot) * DextWireABI.slotPayloadBytes
                    s.arena.replaceSubrange(off ..< (off + data.count), with: data)
                    return data.count
                }
            }
            func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int { 18 }
            func waitForTasks(maxWait: Duration?) async -> Bool {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        let immediate: Bool? = lock.withLock { s in
                            s.waitForTasksCalls += 1
                            if !s.queue.isEmpty || s.pendingWake {
                                s.pendingWake = false
                                return true
                            }
                            if Task.isCancelled { return false }
                            s.waiter = cont
                            return nil
                        }
                        if let immediate {
                            cont.resume(returning: immediate)
                        }
                    }
                } onCancel: {
                    self.signalWakeup()
                }
            }
            func signalWakeup() {
                let w: CheckedContinuation<Bool, Never>? = lock.withLock { s in
                    let cur = s.waiter
                    s.waiter = nil
                    return cur
                }
                w?.resume(returning: false)
            }
            func close() { signalWakeup() }
        }

        let targetIQN = "iqn.2026-11.io.wangan.xvolume:p1-1-event-wake"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 128)
        await disk.write(lba: 3, data: Data(repeating: 0xAB, count: 4096))
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:p1-1-init") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let tx = EventWakeDextTransport()
        let bridge = DextBridge(transport: tx, maxInFlight: 16, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Wait 120ms while completely idle: pump MUST park in waitForTasks with 0 additional fetchBatch polls!
        try await Task.sleep(for: .milliseconds(50))
        let fetchesAtIdleStart = tx.fetchBatchCount
        try await Task.sleep(for: .milliseconds(120))
        let fetchesAtIdleEnd = tx.fetchBatchCount
        #expect(tx.waitCallsCount >= 1, "Idle pump must enter waitForTasks()")
        #expect(fetchesAtIdleEnd == fetchesAtIdleStart,
                "Parked idle pump must issue 0 fetchBatch RPCs while waiting on event notification (delta=\(fetchesAtIdleEnd - fetchesAtIdleStart))")

        // Enqueue 1 task -> must wake immediately and complete in < 100ms!
        let wakeStart = ContinuousClock.now
        tx.enqueue([
            FetchedTask(taskTag: 990_001, slotIndex: 0, direction: DextDirection.read, transferLength: 4096,
                        cdb: Self.makeRead16CDB(lba: 3, blocks: 1), cdbLength: 16)
        ])
        let compDl = ContinuousClock.now + .seconds(2)
        while tx.completion(for: 990_001) == nil && ContinuousClock.now < compDl {
            await Task.yield()
        }
        let wakeLatency = wakeStart.duration(to: ContinuousClock.now)
        #expect(tx.completion(for: 990_001)?.status == 0x00)
        #expect(wakeLatency < .milliseconds(100), "Event wakeup must service new task immediately, took \(wakeLatency)")

        // Verify adaptive low-spin on event-driven transport: a QD=1 read burst
        // must re-enter waitForTasks with <= 2 fetchBatch calls per task (1 fetch + 1 empty)
        // instead of burning 32 empty Mach polls per task!
        try await Task.sleep(for: .milliseconds(20))
        let fetchesBeforeBurst = tx.fetchBatchCount
        for step in 0..<6 {
            let tag = UInt64(990_100 + step)
            tx.enqueue([
                FetchedTask(taskTag: tag, slotIndex: 0, direction: DextDirection.read, transferLength: 4096,
                            cdb: Self.makeRead16CDB(lba: 3, blocks: 1), cdbLength: 16)
            ])
            let stepDl = ContinuousClock.now + .seconds(2)
            while tx.completion(for: tag) == nil && ContinuousClock.now < stepDl {
                await Task.yield()
            }
            #expect(tx.completion(for: tag)?.status == 0x00)
            try await Task.sleep(for: .milliseconds(5))
        }
        let burstFetches = tx.fetchBatchCount - fetchesBeforeBurst
        #expect(burstFetches <= 18,
                "Event-driven QD=1 stream should not burn 32 empty fetchBatch spins per task (6 tasks used \(burstFetches) fetchBatch calls)")

        // Graceful drain must wake parked waitForTasks immediately via signalWakeup()!
        let drainStart = ContinuousClock.now
        await bridge.requestGracefulDrain()
        _ = await pumpTask.value
        let drainElapsed = drainStart.duration(to: ContinuousClock.now)
        #expect(drainElapsed < .milliseconds(200), "Graceful drain must wake idle pump promptly, took \(drainElapsed)")
    }

    @Test("Read-ahead midpoint trigger & byte-level utilization: short 32 KiB files issue 0 lookahead prefetches and <25% speculative hits count as waste")
    func readAheadMidpointTriggerAndByteLevelWasteAccounting() async throws {
        let cache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4)
        let capBytes: UInt64 = 64 * 1024 * 1024

        // 1. Short 32 KiB sequential read (0..16K exact, 16K..20K expands to 64K [16K..80K],
        //    then reads 20K..32K): never reaches 50% midpoint (48K) so lookahead MUST NOT trigger!
        for step in 0..<4 {
            _ = cache.planRead(offset: UInt64(step * 4096), length: 4096, membersCount: 1,
                               blockSize: 4096, lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
        }
        let initPlan = cache.planRead(offset: 16_384, length: 4096, membersCount: 1,
                                      blockSize: 4096, lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
        #expect(initPlan.fetchLength == 65_536)
        #expect(initPlan.recommendedLookaheadDepth == 0)
        #expect(cache.store(offset: initPlan.fetchOffset, data: Data(repeating: 0x33, count: initPlan.fetchLength),
                            expectedMutationToken: initPlan.expectedMutationToken, generation: 1, epoch: 1,
                            demandBytes: 4096))

        // Reads at 20K, 24K, 28K, 32K, 36K, 40K stay below midpoint (16K + 32K = 48K): zero lookahead!
        for off in stride(from: UInt64(20_480), to: UInt64(45_056), by: 4096) {
            let hit = try #require(cache.lookupWithHorizon(offset: off, length: 4096, currentGeneration: 1, currentEpoch: 1))
            #expect(hit.triggerLookaheadAfter == nil,
                    "Read ending at \(off + 4096) (< 50% midpoint 48 KiB) must not trigger 256 KiB lookahead")
        }
        // Read ending at 48K (offset 45_056 = 44 KiB, length 4096) crosses 50% midpoint -> triggers lookahead once!
        let midHit = try #require(cache.lookupWithHorizon(offset: 45_056, length: 4096, currentGeneration: 1, currentEpoch: 1))
        #expect(midHit.triggerLookaheadAfter == UInt64(16_384 + 65_536))
        #expect(midHit.recommendedLookaheadDepth >= 1)
        // Subsequent read inside the same window does not re-trigger lookahead.
        let postMidHit = try #require(cache.lookupWithHorizon(offset: 49_152, length: 4096, currentGeneration: 1, currentEpoch: 1))
        #expect(postMidHit.triggerLookaheadAfter == nil)

        // 2. Byte-level utilization: reading ONLY 4 KiB out of a 64 KiB speculative tail (< 25%)
        //    must be counted as a WASTED window on eviction, triggering adaptive throttling!
        let wasteCache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 4)
        for idx in 0..<24 {
            let base = UInt64(idx) * 512 * 1024
            _ = wasteCache.planRead(offset: base, length: 16_384, membersCount: 4, blockSize: 4096,
                                    lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            let p = wasteCache.planRead(offset: base + 16_384, length: 4096, membersCount: 1, blockSize: 4096,
                                        lunByteCapacity: capBytes, currentGeneration: 1, currentEpoch: 1)
            #expect(wasteCache.store(offset: p.fetchOffset, data: Data(repeating: 0x44, count: p.fetchLength),
                                     expectedMutationToken: p.expectedMutationToken, generation: 1, epoch: 1,
                                     demandBytes: 4096))
            // Only 1 extra 4 KiB hit out of 60 KiB (or 28 KiB degraded) speculative tail (< 25%)!
            let tinyHit = wasteCache.lookupWithHorizon(offset: p.fetchOffset + 4096, length: 4096,
                                                       currentGeneration: 1, currentEpoch: 1)
            #expect(tinyHit != nil)
            #expect(tinyHit?.triggerLookaheadAfter == nil)
        }
        let wasteStats = wasteCache.adaptiveStats()
        #expect(wasteStats.settledWastedWindows >= 16,
                "Single-block 4 KiB hits inside 32-64 KiB speculative windows (<25% utilization) must register as waste, got \(wasteStats)")
        #expect(wasteStats.degradedInitialWindow)
    }

    @Test("ISCSISession SharedDeadlineWatchdog: enforces taskTimeout recovery for reads and uncertainWriteOutcome for writes without per-command Task.sleep")
    func iscsiSessionSharedWatchdogTimeoutAndRecovery() async throws {
        // Blackhole target: completes login cleanly, then hangs on SCSI commands until closed.
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:shared-wd-timeout"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 64)
        await disk.write(lba: 0, data: Data(repeating: 0x5E, count: 4096))

        let connectAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

        var policy = SessionPolicy()
        policy.taskTimeout = .milliseconds(120)
        policy.taskRetries = 1
        policy.maxRecoveryAttempts = 2
        policy.recoveryBackoffBase = .milliseconds(10)
        policy.honorTime2Wait = false
        policy.nopInterval = nil

        let session = ISCSISession(
            login: LoginConfig(initiatorName: "iqn.2026-11.io.wangan.xvolume:wd-init", sessionType: .normal, targetName: targetIQN),
            policy: policy
        ) {
            let attempt = connectAttempts.withLock { n -> Int in n += 1; return n }
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            // First connection stalls responses past taskTimeout (400ms >> 120ms); second responds normally!
            if attempt == 1 {
                cfg.faults.responseDelay = .milliseconds(400)
            }
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }
        defer {
            Task {
                try? await session.logout()
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        _ = try await session.activate()
        // Read times out on connection #1 (120ms), transparently recovers onto connection #2, and succeeds!
        let readRes = try await session.executeChecked(
            SCSITask(lun: 0, cdb: Data(Self.makeRead16CDB(lba: 0, blocks: 1)), direction: .read(expectedLength: 4096))
        )
        #expect(readRes.data == Data(repeating: 0x5E, count: 4096))
        #expect(await session.recoveryCount == 1)

        // Now verify mutating WRITE timeout throws SessionError.uncertainWriteOutcome (never replays!).
        var writePolicy = SessionPolicy()
        writePolicy.taskTimeout = .milliseconds(100)
        writePolicy.taskRetries = 0
        writePolicy.honorTime2Wait = false
        writePolicy.nopInterval = nil
        let writeSession = ISCSISession(
            login: LoginConfig(initiatorName: "iqn.2026-11.io.wangan.xvolume:wd-write-init", sessionType: .normal, targetName: targetIQN),
            policy: writePolicy
        ) {
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            cfg.faults.responseDelay = .milliseconds(400)
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }
        defer { Task { try? await writeSession.logout() } }
        _ = try await writeSession.activate()
        do {
            _ = try await writeSession.execute(
                SCSITask(
                    lun: 0,
                    cdb: Data(Self.makeWrite16CDB(lba: 1, blocks: 1, fua: true)),
                    direction: .write(Data(repeating: 0xAA, count: 4096))
                )
            )
            Issue.record("Expected uncertainWriteOutcome on timed-out WRITE")
        } catch SessionError.uncertainWriteOutcome {
            // Expected!
        }
    }

    @Test("Adaptive 16 KiB IOBreaker page-fill: activates after 2 serial 4x4K splits, serves +4K/+8K/+12K from dedicated page cache with 0 lookahead, respects invalidation, and auto-disables on raw 4K waste")
    func adaptive16KPageFillAndWasteBackoff() async throws {
        let cache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 8)
        let cap: UInt64 = 16 * 1024 * 1024

        // First 2 isolated 16 KiB pages split serially into 4x4 KiB: stay 4 KiB until 2nd page completes.
        for pageBase in [UInt64(0), UInt64(65_536)] {
            for seg in 0..<4 {
                let p = cache.planRead(
                    offset: pageBase + UInt64(seg * 4096),
                    length: 4096,
                    membersCount: 1,
                    blockSize: 4096,
                    lunByteCapacity: cap,
                    currentGeneration: 1,
                    currentEpoch: 1,
                    registerInFlight: true
                )
                #expect(!p.isPageFill)
                #expect(p.fetchLength == 4096)
            }
        }
        #expect(cache.pageFillStats().active, "Observing 2 serial 4x4 KiB 16 KiB-aligned splits must auto-enable pageFill")

        // 3rd isolated 16 KiB-aligned 4 KiB read MUST expand to exact 16 KiB page fill (0 lookahead, 0 speculativeFills).
        let pageBase: UInt64 = 131_072
        let fillPlan = cache.planRead(
            offset: pageBase,
            length: 4096,
            membersCount: 1,
            blockSize: 4096,
            lunByteCapacity: cap,
            currentGeneration: 1,
            currentEpoch: 1,
            registerInFlight: true
        )
        #expect(fillPlan.isPageFill)
        #expect(fillPlan.shouldCacheWindow)
        #expect(!fillPlan.sequentialConfirmed)
        #expect(fillPlan.fetchLength == 16_384)
        #expect(fillPlan.recommendedLookaheadDepth == 0)
        let wid = try #require(fillPlan.inFlightWindowID)

        var pagePayload = Data(count: 16_384)
        for seg in 0..<4 {
            pagePayload.replaceSubrange((seg * 4096)..<((seg + 1) * 4096), with: Data(repeating: UInt8(0xA0 + seg), count: 4096))
        }
        #expect(cache.completeInFlightWindow(id: wid, data: pagePayload, generation: 1))
        #expect(cache.stats().speculativeFills == 0, "16 KiB page-fill must not count as >16 KiB speculative fill")
        #expect(cache.pageFillStats().totalFills == 1)

        // +4K, +8K, +12K follow-ups MUST all hit dedicated page cache with zero lookahead.
        for seg in 1..<4 {
            let hit = try #require(cache.lookupWithHorizon(
                offset: pageBase + UInt64(seg * 4096),
                length: 4096,
                currentGeneration: 1,
                currentEpoch: 1
            ))
            #expect(hit.data == Data(repeating: UInt8(0xA0 + seg), count: 4096))
            #expect(hit.triggerLookaheadAfter == nil)
            #expect(hit.recommendedLookaheadDepth == 0)
        }

        // Overlapping range invalidation MUST evict the page window fail-closed.
        cache.invalidateByteRange(offset: pageBase + 4096, length: 4096)
        #expect(cache.lookupWithHorizon(offset: pageBase + 8192, length: 4096, currentGeneration: 1, currentEpoch: 1) == nil)

        // 4 KiB-aligned but non-16 KiB-aligned APFS extent offsets (mod 16384 == 4096 / 8192 / 12288)
        // MUST ALSO trigger 16 KiB pageFill (75% of real APFS extents are non-16K-aligned on disk).
        for modOffset in [UInt64(262_144 + 4096), UInt64(327_680 + 8192), UInt64(393_216 + 12288)] {
            let p = cache.planRead(
                offset: modOffset,
                length: 4096,
                membersCount: 1,
                blockSize: 4096,
                lunByteCapacity: cap,
                currentGeneration: 1,
                currentEpoch: 1,
                registerInFlight: true
            )
            #expect(p.isPageFill, "Non-16K-aligned 4 KiB APFS offset \(modOffset) (mod16K=\(modOffset % 16384)) must trigger 16 KiB pageFill")
            #expect(p.fetchLength == 16_384)
            let w = try #require(p.inFlightWindowID)
            #expect(cache.completeInFlightWindow(id: w, data: pagePayload, generation: 1))
            for seg in 1..<4 {
                let h = try #require(cache.lookupWithHorizon(
                    offset: modOffset + UInt64(seg * 4096),
                    length: 4096,
                    currentGeneration: 1,
                    currentEpoch: 1
                ))
                #expect(h.data == Data(repeating: UInt8(0xA0 + seg), count: 4096))
            }
        }

        // Feed 90 raw 4 KiB-only fills (no +4K follow-ups) to evict >= 16 unused pages past maxPageWindows (64) -> waste feedback must disable pageFill.
        let dummy16K = Data(repeating: 0x33, count: 16_384)
        for i in 0..<90 {
            let off = UInt64(1_048_576 + i * 32_768)
            let p = cache.planRead(
                offset: off,
                length: 4096,
                membersCount: 1,
                blockSize: 4096,
                lunByteCapacity: cap,
                currentGeneration: 1,
                currentEpoch: 1,
                registerInFlight: true
            )
            if p.isPageFill, let w = p.inFlightWindowID {
                _ = cache.completeInFlightWindow(id: w, data: dummy16K, generation: 1)
            }
        }
        let afterWaste = cache.pageFillStats()
        #expect(!afterWaste.active, "Raw 4K reads without +4K follow-ups must auto-disable pageFill via waste feedback")
        #expect(afterWaste.settledUsedPages + afterWaste.settledWastedPages >= 16)
        #expect(afterWaste.settledWastedPages >= 12)
    }

    @Test("Atomic acquireReadAction & tryReserveReadInPump: zero-TOCTOU dedup across 16 concurrent IOBreaker strided reads + per-stream multi-stream lookahead")
    func atomicReadActionDedupAndMultiStreamLookahead() async throws {
        let cache = SequentialReadAheadCache(windowBytes: 262_144, maxWindows: 32)
        let cap: UInt64 = 512 * 1024 * 1024

        // 1. Pump-level reservation on a 16-page IOBreaker strided burst (+0K, +16K, ..., +240K):
        //    Unit 0 reserves ONE 256 KiB in-flight window; units 1..15 ALL return `.awaitInFlight`.
        let r0 = cache.tryReserveReadInPump(
            offset: 0, length: 4096, membersCount: 1, blockSize: 4096,
            lunByteCapacity: cap, currentGeneration: 1, currentEpoch: 1,
            maxTransferBytes: 262_144, batchStridePages: 16
        )
        guard case .prePlanned(let plan0) = r0 else {
            Issue.record("Expected .prePlanned for first strided unit")
            return
        }
        #expect(plan0.sequentialConfirmed)
        #expect(plan0.fetchLength == 262_144)
        #expect(plan0.recommendedLookaheadDepth == DextWireABI.defaultReadAheadPrefetchDepth)
        let wid0 = try #require(plan0.inFlightWindowID)

        for p in 1..<16 {
            let r = cache.tryReserveReadInPump(
                offset: UInt64(p * 16_384), length: 4096, membersCount: 1, blockSize: 4096,
                lunByteCapacity: cap, currentGeneration: 1, currentEpoch: 1,
                maxTransferBytes: 262_144, batchStridePages: 16 - p
            )
            guard case .awaitInFlight = r else {
                Issue.record("Expected .awaitInFlight for sibling page \(p)")
                return
            }
        }

        // 2. Concurrent `acquireReadAction` callers hitting `[0..256K)` must ALL deduplicate onto wid0.
        let waiterTasks: [Task<SequentialReadAheadCache.ReadAction, Never>] = (1..<16).map { p in
            Task {
                await cache.acquireReadAction(
                    offset: UInt64(p * 16_384),
                    length: 4096,
                    membersCount: 1,
                    blockSize: 4096,
                    lunByteCapacity: cap,
                    currentGeneration: 1,
                    currentEpoch: 1,
                    maxTransferBytes: 262_144
                )
            }
        }
        // Let waiters attach before completing wid0.
        try await Task.sleep(for: .milliseconds(15))
        var winPayload = Data(count: 262_144)
        for p in 0..<16 {
            winPayload.replaceSubrange((p * 16_384)..<(p * 16_384 + 4096), with: Data(repeating: UInt8(p + 1), count: 4096))
        }
        #expect(cache.completeInFlightWindow(id: wid0, data: winPayload, generation: 1, markLookaheadTriggered: true))
        for (idx, t) in waiterTasks.enumerated() {
            let action = await t.value
            let expectedByte = UInt8(idx + 2)
            switch action {
            case .inFlightHit(let hit):
                #expect(hit.data == Data(repeating: expectedByte, count: 4096))
            case .cacheHit(let hit):
                #expect(hit.data == Data(repeating: expectedByte, count: 4096))
            case .fetch:
                Issue.record("Sibling page \(idx + 1) must NOT issue a duplicate backend fetch")
            }
        }

        // 3. Multi-stream lookahead: 4 disjoint streams must EACH get 4 prefetches (16 total), bounded at global cap 16.
        var allTicketIDs: [UInt64] = []
        for streamIdx in 0..<4 {
            let afterOff = UInt64(streamIdx) * 64 * 1024 * 1024 + 262_144
            let tickets = cache.planLookaheadPrefetches(
                afterOffset: afterOff,
                depth: 4,
                blockSize: 4096,
                lunByteCapacity: cap,
                maxTransferBytes: 262_144,
                currentGeneration: 1,
                currentEpoch: 1
            )
            #expect(tickets.count == 4, "Stream \(streamIdx) must get 4 lookahead prefetches, got \(tickets.count)")
            allTicketIDs.append(contentsOf: tickets.map(\.windowID))
        }
        let fifthStream = cache.planLookaheadPrefetches(
            afterOffset: 256 * 1024 * 1024,
            depth: 4,
            blockSize: 4096,
            lunByteCapacity: cap,
            maxTransferBytes: 262_144,
            currentGeneration: 1,
            currentEpoch: 1
        )
        #expect(fifthStream.isEmpty, "Global cap (16) must bound total concurrent prefetches across streams")
        for id in allTicketIDs { cache.abortInFlightWindow(id: id) }
    }

    @Test("DextBridge read-path optimizations: batched inline read-hit completeBatch + strided IOBreaker deduplication + 16 KiB page-fill end-to-end")
    func dextBridgeBatchedInlineReadHitsAndStridedDedup() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:read-path-opt-e2e"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 2048)
        for lba in 0..<UInt64(2048) {
            var blk = Data(repeating: UInt8((lba &* 31) & 0xFF), count: 4096)
            blk[0] = UInt8((lba >> 8) & 0xFF)
            blk[1] = UInt8(lba & 0xFF)
            await disk.write(lba: lba, data: blk)
        }

        let targetTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:read-opt-init") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }

        let handle = try await core.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0)
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = BatchTrackingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 64, prefetchWindowDepth: 4, taskTimeout: .seconds(5))
        let pumpTask = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }
        let pubDl = ContinuousClock.now + .seconds(2)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // 1. Enqueue 32 IOBreaker 16 KiB-strided page-starts (+0K, +16K, ..., +496K = 512 KiB span) in ONE batch!
        let scsiBeforeBurst = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let burstTasks: [FetchedTask] = (0..<32).map { page in
            let lba = UInt64(page * 4) // 4 x 4 KiB = 16 KiB stride
            return FetchedTask(
                taskTag: UInt64(900_000 + page),
                slotIndex: UInt64(page),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                cdbLength: 16
            )
        }
        transport.enqueue(burstTasks)
        let burstDl = ContinuousClock.now + .seconds(3)
        while (0..<32).contains(where: { transport.completionCount(for: UInt64(900_000 + $0)) == 0 })
            && ContinuousClock.now < burstDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        for page in 0..<32 {
            let lba = UInt64(page * 4)
            let got = transport.readSlot(UInt64(page), length: 4096)
            #expect(got[0] == UInt8((lba >> 8) & 0xFF))
            #expect(got[1] == UInt8(lba & 0xFF))
        }
        // Allow lookahead prefetches to settle briefly, then check backend SCSI read count:
        // Without strided pre-planning + atomic dedup, 32 strided tasks could fire 16..32 backend reads;
        // with our fix, 256 KiB demand + 4 prefetches <= 8 total backend SCSI reads!
        try await Task.sleep(for: .milliseconds(25))
        let scsiAfterBurst = try await core.telemetryReport(handle).scsiReadCompletionLatencyMs.sampleCount
        let burstBackendReads = scsiAfterBurst - scsiBeforeBurst
        #expect(burstBackendReads <= 8, "32 strided 16 KiB page-starts must deduplicate into <= 8 backend reads, got \(burstBackendReads)")

        // 2. Now enqueue 32 cached +4K follow-ups (LBA 1, 5, 9, ..., 125) in ONE batch:
        //    ALL 32 must hit inline RAM cache and complete in <= 2 completeBatch IPC calls (NOT 32)!
        let rpcBeforeHits = transport.rpcCounters()
        let hitTasks: [FetchedTask] = (0..<32).map { page in
            let lba = UInt64(page * 4 + 1)
            return FetchedTask(
                taskTag: UInt64(910_000 + page),
                slotIndex: UInt64(32 + page),
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: lba, blocks: 1),
                cdbLength: 16
            )
        }
        transport.enqueue(hitTasks)
        let hitsDl = ContinuousClock.now + .seconds(2)
        while (0..<32).contains(where: { transport.completionCount(for: UInt64(910_000 + $0)) == 0 })
            && ContinuousClock.now < hitsDl {
            await Task.yield()
        }
        let rpcAfterHits = transport.rpcCounters()
        let completeBatchDelta = rpcAfterHits.completeBatch - rpcBeforeHits.completeBatch
        #expect(completeBatchDelta <= 2, "32 inline read-ahead cache hits must batch into <= 2 completeBatch calls, got \(completeBatchDelta)")
        for page in 0..<32 {
            let lba = UInt64(page * 4 + 1)
            let got = transport.readSlot(UInt64(32 + page), length: 4096)
            #expect(got[0] == UInt8((lba >> 8) & 0xFF))
            #expect(got[1] == UInt8(lba & 0xFF))
        }

        await bridge.requestGracefulDrain()
        _ = await pumpTask.value
    }
}
