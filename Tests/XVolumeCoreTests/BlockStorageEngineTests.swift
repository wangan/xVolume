import Foundation
import os
import Testing
@testable import XVolumeCore

@Suite("BlockStorageEngine Core Concurrency & Coherence Tests")
struct BlockStorageEngineTests {
    @Test("Non-overlapping ranges execute concurrently while overlapping writes serialize in entry order")
    func rangeOrderingAndConcurrency() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 1024)
        await backend.setSimulatedDelays(read: .milliseconds(15), write: .milliseconds(20))
        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "test-iqn:lun0",
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 8,
                maxInFlightBytes: 1024 * 1024,
                maxBufferedBytes: 2 * 1024 * 1024,
                enableReadCache: true
            )
        )

        // 1. Issue 4 disjoint writes concurrently and verify peak concurrency > 1.
        try await withThrowingTaskGroup(of: IORequestTrace.self) { group in
            for i in 0..<4 {
                let offset = UInt64(i * 4096 * 4)
                let payload = Data(repeating: UInt8(0x10 + i), count: 4096)
                group.addTask {
                    try await engine.writeTraced(offset: offset, data: payload)
                }
            }
            for try await trace in group {
                #expect(trace.frontendReceivedNanos <= trace.schedulerAdmittedNanos)
                #expect(trace.schedulerAdmittedNanos <= trace.transportDispatchedNanos)
                #expect(trace.transportDispatchedNanos <= trace.backendCompletedNanos)
                #expect(trace.backendCompletedNanos <= trace.frontendRepliedNanos)
            }
        }
        let snap1 = engine.telemetry.snapshot(
            sessionID: "s1",
            targetIQN: "iqn.test",
            lun: 0,
            schedulerPolicy: "engine",
            connectionGeneration: 1,
            writeThroughEnabled: false
        )
        #expect(snap1.concurrency.maxInFlightCommands >= 2)

        // 2. Issue 6 overlapping writes + partial-block RMWs on LBA 0 sequentially queued
        // and verify the final block content matches the exact entry order.
        await backend.setSimulatedDelays(read: .milliseconds(5), write: .milliseconds(5))
        let t1 = Task {
            try await engine.writeTraced(offset: 0, data: Data(repeating: 0xAA, count: 4096))
        }
        try await Task.sleep(for: .milliseconds(1))
        let t2 = Task {
            try await engine.writeTraced(offset: 0, data: Data(repeating: 0xBB, count: 4096))
        }
        try await Task.sleep(for: .milliseconds(1))
        let t3 = Task {
            try await engine.writeUnalignedTraced(offset: 100, data: Data(repeating: 0xCC, count: 200))
        }
        let tr1 = try await t1.value
        let tr2 = try await t2.value
        let (_, tr3) = try await t3.value
        #expect(tr1.entrySequence < tr2.entrySequence)
        #expect(tr2.entrySequence < tr3.entrySequence)

        let readBack = try await engine.read(offset: 0, length: 4096)
        #expect(readBack[0..<100] == Data(repeating: 0xBB, count: 100))
        #expect(readBack[100..<300] == Data(repeating: 0xCC, count: 200))
        #expect(readBack[300..<4096] == Data(repeating: 0xBB, count: 4096 - 300))
    }

    @Test("Flush barrier waits for prior writes and blocks subsequent writes until completion")
    func flushBarrierOrdering() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 512)
        await backend.setSimulatedDelays(write: .milliseconds(25))
        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "test-iqn:lun0"
        )

        let w1 = Task {
            try await engine.writeTraced(offset: 0, data: Data(repeating: 0x01, count: 4096))
        }
        let w2 = Task {
            try await engine.writeTraced(offset: 4096, data: Data(repeating: 0x02, count: 4096))
        }
        try await Task.sleep(for: .milliseconds(3))
        let f1 = Task {
            try await engine.flushTraced()
        }
        try await Task.sleep(for: .milliseconds(3))
        let w3 = Task {
            try await engine.writeTraced(offset: 8192, data: Data(repeating: 0x03, count: 4096))
        }

        _ = try await w1.value
        _ = try await w2.value
        _ = try await f1.value
        _ = try await w3.value

        let log = await backend.operationLog
        let flushIdx = try #require(log.firstIndex(of: "flush"))
        let w1Idx = try #require(log.firstIndex(of: "write:0:1:fua=false"))
        let w2Idx = try #require(log.firstIndex(of: "write:1:1:fua=false"))
        let w3Idx = try #require(log.firstIndex(of: "write:2:1:fua=false"))
        #expect(w1Idx < flushIdx)
        #expect(w2Idx < flushIdx)
        #expect(flushIdx < w3Idx)
    }

    @Test("Generation-scoped read cache invalidates on write, error, and connection generation change")
    func generationScopedReadCacheCoherency() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 256)
        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "test-iqn:lun0",
            config: BlockStorageEngineConfig(enableReadCache: true, maxReadCacheBytes: 1024 * 1024)
        )

        let initial = Data(repeating: 0x42, count: 4096)
        try await engine.write(offset: 0, data: initial)
        let readsBefore = await backend.readCallCount

        // Cached read should hit without calling backend.read
        let r1 = try await engine.read(offset: 0, length: 4096)
        #expect(r1 == initial)
        #expect(await backend.readCallCount == readsBefore)

        // Inject write error on offset 0 -> must invalidate cached block
        await backend.injectNextWriteError(BlockDeviceError.notReady)
        await #expect(throws: BlockDeviceError.notReady) {
            try await engine.write(offset: 0, data: Data(repeating: 0x99, count: 4096))
        }

        // Next read must miss cache and go to backend
        let r2 = try await engine.read(offset: 0, length: 4096)
        #expect(r2 == initial)
        #expect(await backend.readCallCount == readsBefore + 1)

        // Bump connection generation on backend (simulating reconnect) -> cache must purge old generation
        _ = await backend.bumpConnectionGeneration()
        let r3 = try await engine.read(offset: 0, length: 4096)
        #expect(r3 == initial)
        #expect(await backend.readCallCount == readsBefore + 2)
    }

    @Test("Capability-gated UNMAP refuses when unsupported and invalidates cache when supported")
    func capabilityGatedUnmap() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 256, unmapCapability: .unsupported)
        let engine = BlockStorageEngine(backend: backend, deviceIdentity: "test-iqn:lun0")

        let cap0 = try await engine.unmapCapability()
        #expect(!cap0.isSupported)
        await #expect(throws: BlockDeviceError.unmapNotSupported) {
            try await engine.unmap([BlockUnmapDescriptor(lba: 0, blockCount: 1)])
        }

        // Enable UNMAP on backend
        await backend.setUnmapCapability(BlockUnmapCapability(
            isSupported: true,
            maxUnmapLbaCount: 1024,
            maxUnmapBlockDescriptorCount: 64
        ))
        try await engine.write(offset: 0, data: Data(repeating: 0x77, count: 4096))
        let unmapTrace = try await engine.unmapTraced([BlockUnmapDescriptor(lba: 0, blockCount: 1)])
        #expect(unmapTrace.kind == .unmap)
        #expect(await backend.unmapCallCount == 1)

        // Reading unmapped block must not return stale cached 0x77
        let afterUnmap = try await engine.read(offset: 0, length: 4096)
        #expect(afterUnmap == Data(count: 4096))
    }

    @Test("Per-request timeout and telemetry histogram precision spec")
    func requestTimeoutAndTelemetryPrecisionSpec() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 128)
        await backend.setSimulatedDelays(write: .milliseconds(120))
        let engine = BlockStorageEngine(backend: backend, deviceIdentity: "test-iqn:lun0")

        await #expect(throws: BlockDeviceError.self) {
            _ = try await engine.writeTraced(
                offset: 0,
                data: Data(repeating: 0x55, count: 4096),
                options: IOPersistenceOptions(forceUnitAccess: true, timeout: .milliseconds(20))
            )
        }

        let report = engine.telemetry.snapshot(
            sessionID: "s-timeout",
            targetIQN: "iqn.test",
            lun: 0,
            schedulerPolicy: "engine",
            connectionGeneration: 1,
            writeThroughEnabled: true
        )
        #expect(report.histogramPrecision == .fullStreamLogLinear)
        #expect(report.histogramPrecision.maxTotalBuckets == 3776)
        #expect(report.histogramPrecision.maxRelativeBucketWidthFraction == 0.015625)
        #expect(engine.telemetry.totalTracedRequestCount == 1)
    }

    @Test("R1/R2/R3/R5: Cold entry sequence ordering, queued cancellation, uncooperative timeout deadline, and timed-out write range retention")
    func coldEntryOrderQueuedCancelUncooperativeTimeoutAndTimedOutWriteIsolation() async throws {
        struct GateWaitTimeoutError: Error, CustomStringConvertible {
            let description: String
        }

        func waitUntil(
            timeout: Duration = .seconds(5),
            _ description: String,
            condition: @Sendable () async -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while await !condition() {
                try Task.checkCancellation()
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out after \(timeout) waiting for: \(description)")
                    throw GateWaitTimeoutError(description: description)
                }
                await Task.yield()
            }
        }

        actor ProbeBackend: BlockDeviceBackend {
            let blockSize = 4096
            let blockCount: UInt64 = 64
            var capCalls = 0
            var storage: [UInt64: Data] = [:]
            var writeOrder: [UInt8] = []
            var flushAfterWrites: [Int] = []
            var gateFirstCapacity = false
            var firstCapacityEntered = false
            var capacityWaiters: [CheckedContinuation<Void, Never>] = []
            var gateFirstWrite = false
            var firstWriteEntered = false
            var firstWriteGateOpen = true
            var firstWriteWaiters: [CheckedContinuation<Void, Never>] = []

            func armFirstCapacityGate() {
                self.gateFirstCapacity = true
                self.firstCapacityEntered = false
            }

            func releaseCapacityGate() {
                self.gateFirstCapacity = false
                let waiters = self.capacityWaiters
                self.capacityWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }

            func armFirstWriteGate() {
                self.gateFirstWrite = true
                self.firstWriteEntered = false
                self.firstWriteGateOpen = false
            }

            func releaseFirstWriteGate() {
                self.gateFirstWrite = false
                self.firstWriteGateOpen = true
                let waiters = self.firstWriteWaiters
                self.firstWriteWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }

            func releaseAllGates() {
                releaseCapacityGate()
                releaseFirstWriteGate()
            }

            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
                capCalls += 1
                if capCalls == 1 && gateFirstCapacity {
                    firstCapacityEntered = true
                    await withCheckedContinuation { cont in
                        if gateFirstCapacity {
                            capacityWaiters.append(cont)
                        } else {
                            cont.resume()
                        }
                    }
                }
                return (blockSize, blockCount)
            }

            func writeCacheEnabled() async throws -> Bool? { false }

            func read(offset: UInt64, length: Int) async throws -> Data {
                storage[offset / 4096] ?? Data(count: length)
            }

            func write(offset: UInt64, data: Data) async throws {
                let tag = data.first ?? 0
                if tag == 0xAA && gateFirstWrite {
                    gateFirstWrite = false
                    firstWriteEntered = true
                    if !firstWriteGateOpen {
                        await withCheckedContinuation { cont in
                            if !firstWriteGateOpen {
                                firstWriteWaiters.append(cont)
                            } else {
                                cont.resume()
                            }
                        }
                    }
                }
                writeOrder.append(tag)
                storage[offset / 4096] = data
            }

            func flush() async throws {
                flushAfterWrites.append(writeOrder.count)
            }
        }

        // 1. R2: Cold entry ordering when readCapacity() is slower for entrant A than entrant B
        let coldBackend = ProbeBackend()
        await coldBackend.armFirstCapacityGate()
        let coldEngine = BlockStorageEngine(
            backend: coldBackend,
            config: BlockStorageEngineConfig(maxInFlightRequests: 4, enableReadCache: false)
        )
        var coldTaskA: Task<IORequestTrace, any Error>?
        var coldTaskB: Task<IORequestTrace, any Error>?
        do {
            let taskA = Task { try await coldEngine.writeTraced(offset: 0, data: Data(repeating: 0xAA, count: 4096)) }
            coldTaskA = taskA
            try await waitUntil("coldBackend.firstCapacityEntered") {
                await coldBackend.firstCapacityEntered
            }
            let taskB = Task { try await coldEngine.writeTraced(offset: 0, data: Data(repeating: 0xBB, count: 4096)) }
            coldTaskB = taskB
            try await waitUntil("coldBackend.capCalls >= 2") {
                await coldBackend.capCalls >= 2
            }
            await coldBackend.releaseCapacityGate()
            let (traceA, traceB) = try await (taskA.value, taskB.value)
            #expect(traceA.entrySequence == 1)
            #expect(traceB.entrySequence == 2)
            #expect(await coldBackend.writeOrder == [0xAA, 0xBB])
            #expect(try await coldEngine.read(offset: 0, length: 4096).first == 0xBB)
        } catch {
            await coldBackend.releaseAllGates()
            coldTaskA?.cancel()
            coldTaskB?.cancel()
            _ = try? await coldTaskA?.value
            _ = try? await coldTaskB?.value
            throw error
        }

        // 2. R3: Cancelled queued write must not execute on backend
        let cancelBackend = ProbeBackend()
        _ = try await cancelBackend.readCapacity()
        await cancelBackend.armFirstWriteGate()
        let cancelEngine = BlockStorageEngine(
            backend: cancelBackend,
            config: BlockStorageEngineConfig(maxInFlightRequests: 1, enableReadCache: false)
        )
        var cancelFirstTask: Task<IORequestTrace, any Error>?
        var cancelQueuedTask: Task<IORequestTrace, any Error>?
        do {
            let firstTask = Task { try await cancelEngine.writeTraced(offset: 0, data: Data(repeating: 0xAA, count: 4096)) }
            cancelFirstTask = firstTask
            try await waitUntil("cancelBackend.firstWriteEntered") {
                await cancelBackend.firstWriteEntered
            }
            let queuedTask = Task { try await cancelEngine.writeTraced(offset: 0, data: Data(repeating: 0xBB, count: 4096)) }
            cancelQueuedTask = queuedTask
            try await waitUntil("cancelEngine.queuedRequestCount >= 1") {
                await cancelEngine.queuedRequestCount >= 1
            }
            queuedTask.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await queuedTask.value
            }
            await cancelBackend.releaseFirstWriteGate()
            _ = try await firstTask.value
            #expect(await cancelBackend.writeOrder == [0xAA])
        } catch {
            await cancelBackend.releaseAllGates()
            cancelQueuedTask?.cancel()
            cancelFirstTask?.cancel()
            _ = try? await cancelQueuedTask?.value
            _ = try? await cancelFirstTask?.value
            throw error
        }

        // 3. R1 + R5: Uncooperative backend write held by explicit gate returns operationTimedOut
        // at its 20ms request deadline BEFORE the gate is released, while retaining its LBA range
        // lease until the gate is explicitly released, preventing overlapping write B (0xBB) and
        // flush from overtaking A (0xAA).
        let timeoutBackend = ProbeBackend()
        _ = try await timeoutBackend.readCapacity()
        await timeoutBackend.armFirstWriteGate()
        let timeoutEngine = BlockStorageEngine(
            backend: timeoutBackend,
            config: BlockStorageEngineConfig(maxInFlightRequests: 2, enableReadCache: true)
        )
        var overlappingWriteBTask: Task<IORequestTrace, any Error>?
        do {
            let t0 = ContinuousClock.now
            let timedOutError: BlockDeviceError? = try await withDeadline(.seconds(5)) {
                do {
                    _ = try await timeoutEngine.writeTraced(
                        offset: 0,
                        data: Data(repeating: 0xAA, count: 4096),
                        options: IOPersistenceOptions(timeout: .milliseconds(20))
                    )
                    return nil
                } catch let error as BlockDeviceError {
                    return error
                }
            }
            let elapsed = t0.duration(to: ContinuousClock.now)
            if case .operationTimedOut = timedOutError {
                // expected
            } else {
                Issue.record("Expected BlockDeviceError.operationTimedOut, got \(String(describing: timedOutError))")
            }
            #expect(elapsed >= .milliseconds(15))
            // Prove deadline return is decoupled from wire completion: caller already got operationTimedOut
            // while the backend write is STILL held on the gate and its range lease is STILL active.
            #expect(await timeoutBackend.firstWriteEntered == true)
            #expect(await timeoutBackend.writeOrder.isEmpty)
            #expect(await timeoutEngine.inFlightRequestCount == 1)

            // Issue overlapping write B (0xBB) while A is still held on the backend gate;
            // verify B stays queued behind A's retained range lease until we release the gate.
            let writeBTask = Task {
                try await timeoutEngine.writeTraced(offset: 0, data: Data(repeating: 0xBB, count: 4096))
            }
            overlappingWriteBTask = writeBTask
            try await waitUntil("timeoutEngine.queuedRequestCount >= 1") {
                await timeoutEngine.queuedRequestCount >= 1
            }
            #expect(await timeoutBackend.writeOrder.isEmpty)

            // Release the backend gate for A (0xAA) and verify strict [0xAA, 0xBB] completion order.
            await timeoutBackend.releaseFirstWriteGate()
            _ = try await writeBTask.value
            _ = try await timeoutEngine.flushTraced()
            #expect(await timeoutBackend.writeOrder == [0xAA, 0xBB])
            #expect(await timeoutBackend.flushAfterWrites == [2])
            let finalBlock = try await timeoutEngine.read(offset: 0, length: 4096)
            #expect(finalBlock.first == 0xBB)
        } catch {
            await timeoutBackend.releaseAllGates()
            overlappingWriteBTask?.cancel()
            _ = try? await overlappingWriteBTask?.value
            try? await waitUntil(timeout: .seconds(1), "timeoutEngine drain on error") {
                let inFlight = await timeoutEngine.inFlightRequestCount
                let queued = await timeoutEngine.queuedRequestCount
                return inFlight == 0 && queued == 0
            }
            throw error
        }
    }

    @Test("R4 + preparation-followup + retained-followup: Entry-time buffer budget, preparation deadline/cancellation, and zero leaked payload across repeated timeout waves")
    func preparationBudgetDeadlineAndZeroLeakedPayloadAcrossWaves() async throws {
        final class LivePayloadTracker: Sendable {
            private let state = OSAllocatedUnfairLock(initialState: (live: 0, peak: 0))

            func allocate(_ count: Int, byte: UInt8) -> Data {
                let ptr = malloc(count)!
                memset(ptr, Int32(byte), count)
                state.withLock {
                    $0.live += count
                    $0.peak = max($0.live, $0.peak)
                }
                return Data(bytesNoCopy: ptr, count: count, deallocator: .custom { [self] p, n in
                    state.withLock { $0.live -= n }
                    free(p)
                })
            }

            var live: Int { state.withLock { $0.live } }
            var peak: Int { state.withLock { $0.peak } }
        }

        actor HeldGeometryBackend: BlockDeviceBackend {
            let blockSize = 4096
            let blockCount: UInt64 = 16384
            var waiters: [CheckedContinuation<Void, Never>] = []
            var calls = 0
            var writes = 0

            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
                calls += 1
                await withCheckedContinuation { waiters.append($0) }
                return (blockSize, blockCount)
            }

            func writeCacheEnabled() async throws -> Bool? { false }
            func read(offset: UInt64, length: Int) async throws -> Data { Data(count: length) }
            func write(offset: UInt64, data: Data) async throws { writes += 1 }
            func flush() async throws {}

            func releaseAll() {
                let current = waiters
                waiters.removeAll()
                for w in current { w.resume() }
            }
        }

        let backend = HeldGeometryBackend()
        let tracker = LivePayloadTracker()
        let cap = 1_048_576
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 1,
                maxInFlightBytes: cap,
                maxBufferedBytes: cap,
                enableReadCache: false
            )
        )

        // 1. 12 waves of 2 x 512 KiB writes with 20ms timeout while readCapacity() is uncooperatively held
        for wave in 0..<12 {
            let a = Task {
                try? await engine.writeTraced(
                    offset: 0,
                    data: tracker.allocate(524_288, byte: UInt8(wave)),
                    options: IOPersistenceOptions(timeout: .milliseconds(20))
                )
            }
            let b = Task {
                try? await engine.writeTraced(
                    offset: 524_288,
                    data: tracker.allocate(524_288, byte: UInt8(wave)),
                    options: IOPersistenceOptions(timeout: .milliseconds(20))
                )
            }
            _ = await (a.value, b.value)
        }

        #expect(await engine.bufferedByteCount == 0)
        #expect(tracker.live == 0)
        #expect(tracker.peak <= cap)
        #expect(await backend.calls == 24)

        await backend.releaseAll()
        try await Task.sleep(for: .milliseconds(50))
        #expect(tracker.live == 0)
        #expect(await backend.writes == 0)

        // 2. Known-geometry burst of 64 x 512 KiB writes with 1 MiB cap: at most 2 admitted/queued, 62 rejected
        actor SlowWriteBackend: BlockDeviceBackend {
            let blockSize = 4096
            let blockCount: UInt64 = 65536
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) { (blockSize, blockCount) }
            func writeCacheEnabled() async throws -> Bool? { false }
            func read(offset: UInt64, length: Int) async throws -> Data { Data(count: length) }
            func write(offset: UInt64, data: Data) async throws {
                try await Task.sleep(for: .milliseconds(120))
            }
            func flush() async throws {}
        }

        let burstBackend = SlowWriteBackend()
        let burstEngine = BlockStorageEngine(
            backend: burstBackend,
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 1,
                maxInFlightBytes: cap,
                maxBufferedBytes: cap,
                enableReadCache: false
            )
        )
        _ = try await burstEngine.readCapacity()

        var burstTasks: [Task<Bool, Never>] = []
        for i in 0..<64 {
            burstTasks.append(Task {
                do {
                    _ = try await burstEngine.writeTraced(
                        offset: UInt64(i * 524_288),
                        data: Data(repeating: UInt8(i & 0xFF), count: 524_288)
                    )
                    return true
                } catch {
                    return false
                }
            })
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await burstEngine.bufferedByteCount <= cap)
        #expect(await burstEngine.queuedRequestCount <= 1)

        var successes = 0
        var rejections = 0
        for t in burstTasks {
            if await t.value { successes += 1 } else { rejections += 1 }
        }
        #expect(successes == 2)
        #expect(rejections == 62)
        #expect(await burstEngine.bufferedByteCount == 0)
        #expect(await burstEngine.maxObservedBufferedBytes <= cap)
    }

    @Test("R4 follow-up: RMW accounts for coexisting input + aligned working block and frees input before backend write")
    func rmwCoexistingBufferBudgetAndInputDeallocation() async throws {
        final class LiveBuffers: Sendable {
            private let s = OSAllocatedUnfairLock(initialState: (live: 0, peak: 0))
            func allocate(_ n: Int, byte: UInt8) -> Data {
                let p = malloc(n)!
                memset(p, Int32(byte), n)
                s.withLock {
                    $0.live += n
                    $0.peak = max($0.live, $0.peak)
                }
                return Data(bytesNoCopy: p, count: n, deallocator: .custom { [self] ptr, count in
                    s.withLock { $0.live -= count }
                    free(ptr)
                })
            }
            var live: Int { s.withLock { $0.live } }
            var peak: Int { s.withLock { $0.peak } }
        }

        actor HeldRMWBackend: BlockDeviceBackend {
            let blockSize = 4096
            let blockCount: UInt64 = 4096
            var waiter: CheckedContinuation<Void, Never>?
            var outputBytes = 0
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) { (blockSize, blockCount) }
            func writeCacheEnabled() async throws -> Bool? { false }
            func read(offset: UInt64, length: Int) async throws -> Data {
                Data(repeating: 0x11, count: length)
            }
            func write(offset: UInt64, data: Data) async throws {
                outputBytes = data.count
                await withCheckedContinuation { waiter = $0 }
                withExtendedLifetime(data) {}
                outputBytes = 0
            }
            func flush() async throws {}
            func releaseAll() {
                waiter?.resume()
                waiter = nil
            }
        }

        // Case 1: cap = 512 KiB, unaligned write of 512 KiB - 1 at offset 1 requires
        // 524,287 (input) + 524,288 (aligned RMW working block) = 1,048,575 > 524,288.
        let backend1 = HeldRMWBackend()
        let buffers1 = LiveBuffers()
        let cap1 = 524_288
        let engine1 = BlockStorageEngine(
            backend: backend1,
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 1,
                maxInFlightBytes: cap1,
                maxBufferedBytes: cap1,
                enableReadCache: false
            )
        )

        var rejectedError: (any Error)?
        do {
            _ = try await engine1.writeUnalignedTraced(
                offset: 1,
                data: buffers1.allocate(cap1 - 1, byte: 0xAA),
                options: IOPersistenceOptions(timeout: .milliseconds(40))
            )
        } catch {
            rejectedError = error
        }
        #expect(rejectedError is IOSchedulerError)
        #expect(await engine1.bufferedByteCount == 0)
        #expect(buffers1.live == 0)
        #expect(await backend1.outputBytes == 0)

        // Case 2: cap = 1 MiB, in-flight RMW A (offset 1, 524,287B -> 524,287 + 524,288 = 1,048,575B)
        // suspended in backend.write while caller A has NOT returned (150ms timeout), followed by
        // queued write B (524,288B). Because A retains its full 1,048,575B budget until slot settlement,
        // B is rejected immediately, keeping live input + RMW output <= 1 MiB cap at all times.
        let cap2 = 1_048_576
        let backend2 = HeldRMWBackend()
        let buffers2 = LiveBuffers()
        let engine2 = BlockStorageEngine(
            backend: backend2,
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 1,
                maxInFlightBytes: cap2,
                maxBufferedBytes: cap2,
                enableReadCache: false
            )
        )
        let taskA = Task {
            try? await engine2.writeUnalignedTraced(
                offset: 1,
                data: buffers2.allocate(524_287, byte: 0xAA),
                options: IOPersistenceOptions(timeout: .milliseconds(150))
            )
        }
        while await backend2.outputBytes == 0 {
            await Task.yield()
        }
        let taskB = Task {
            try? await engine2.writeTraced(
                offset: 1_048_576,
                data: buffers2.allocate(524_288, byte: 0xBB),
                options: IOPersistenceOptions(timeout: .milliseconds(150))
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        let accountedBeforeReturn = await engine2.bufferedByteCount
        let liveInputBeforeReturn = buffers2.live
        let rmwOutputBeforeReturn = await backend2.outputBytes
        let queuedBeforeReturn = await engine2.queuedRequestCount
        #expect(accountedBeforeReturn == 1_048_575)
        #expect(liveInputBeforeReturn == 524_287)
        #expect(rmwOutputBeforeReturn == 524_288)
        #expect(liveInputBeforeReturn + rmwOutputBeforeReturn <= cap2)
        #expect(queuedBeforeReturn == 0)

        _ = await taskA.value
        _ = await taskB.value
        #expect(buffers2.live == 0)
        #expect(await backend2.outputBytes == 524_288)
        #expect(await engine2.bufferedByteCount == 1_048_575)

        await backend2.releaseAll()
        try await Task.sleep(for: .milliseconds(50))
        #expect(buffers2.live == 0)
        #expect(await backend2.outputBytes == 0)
        #expect(await engine2.bufferedByteCount == 0)
    }

    @Test("Late old-generation read completion does not pollute new-generation read cache")
    func lateOldGenerationReadDoesNotPolluteNewGenerationReadCache() async throws {
        actor EpochBackend: BlockDeviceBackend {
            let blockSize = 4096
            let blockCount: UInt64 = 16
            var gen: UInt64 = 1
            var value: UInt8 = 0xAA
            var reads = 0
            var waiter: CheckedContinuation<Void, Never>?
            var connectionGeneration: UInt64 { gen }
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) { (blockSize, blockCount) }
            func writeCacheEnabled() async throws -> Bool? { false }
            func read(offset: UInt64, length: Int) async throws -> Data {
                reads += 1
                let snapshot = Data(repeating: value, count: length)
                if reads == 1 {
                    await withCheckedContinuation { waiter = $0 }
                }
                return snapshot
            }
            func write(offset: UInt64, data: Data) async throws {}
            func flush() async throws {}
            func reconnectAndReleaseOldRead() {
                gen += 1
                value = 0xBB
                waiter?.resume()
                waiter = nil
            }
        }

        let backend = EpochBackend()
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(enableReadCache: true)
        )
        let readTask = Task { try await engine.readTraced(offset: 0, length: 4096) }
        while await backend.reads == 0 {
            await Task.yield()
        }
        await backend.reconnectAndReleaseOldRead()

        let (data, trace) = try await readTask.value
        #expect(data.first == 0xBB)
        #expect(trace.connectionGeneration == 2)

        let fresh = try await engine.read(offset: 0, length: 4096)
        #expect(fresh.first == 0xBB)
        #expect(await backend.reads == 2)
    }

    @Test("read retry across generation change releases stale buffer before awaiting retry allocation")
    func readRetryAcrossGenerationReleasesStaleBufferBeforeAwaitingRetry() async throws {
        final class RetryBufferTracker: Sendable {
            private let state = OSAllocatedUnfairLock(initialState: (live: 0, peak: 0))
            func allocate(_ n: Int, byte: UInt8) -> Data {
                let p = malloc(n)!
                memset(p, Int32(byte), n)
                state.withLock {
                    $0.live += n
                    $0.peak = max($0.live, $0.peak)
                }
                return Data(bytesNoCopy: p, count: n, deallocator: .custom { [self] ptr, count in
                    state.withLock { $0.live -= count }
                    free(ptr)
                })
            }
            var live: Int { state.withLock { $0.live } }
            var peak: Int { state.withLock { $0.peak } }
        }

        actor RetryBackend: BlockDeviceBackend {
            let buffers: RetryBufferTracker
            let blockSize = 4096
            let blockCount: UInt64 = 4096
            var generation: UInt64 = 1
            var secondReadWaiter: CheckedContinuation<Void, Never>?
            var reads = 0
            init(buffers: RetryBufferTracker) { self.buffers = buffers }
            var connectionGeneration: UInt64 { generation }
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) { (blockSize, blockCount) }
            func writeCacheEnabled() async throws -> Bool? { false }
            func read(offset: UInt64, length: Int) async throws -> Data {
                reads += 1
                let data = buffers.allocate(length, byte: reads == 1 ? 0xAA : 0xBB)
                if reads == 1 {
                    generation = 2
                } else {
                    await withCheckedContinuation { secondReadWaiter = $0 }
                }
                return data
            }
            func write(offset: UInt64, data: Data) async throws {}
            func flush() async throws {}
            func releaseSecondRead() {
                secondReadWaiter?.resume()
                secondReadWaiter = nil
            }
        }

        let buffers = RetryBufferTracker()
        let backend = RetryBackend(buffers: buffers)
        let cap = 524_288
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 1,
                maxInFlightBytes: cap,
                maxBufferedBytes: cap,
                enableReadCache: false
            )
        )
        let task = Task { try await engine.read(offset: 0, length: cap) }
        while await backend.secondReadWaiter == nil {
            await Task.yield()
        }
        #expect(await engine.bufferedByteCount == cap)
        #expect(buffers.live == cap)
        #expect(buffers.peak == cap)
        await backend.releaseSecondRead()
        let data = try await task.value
        #expect(data.first == 0xBB)
        #expect(await backend.reads == 2)
    }

    @Test("R5: Late settlement after absolute deadline rejects success across read/write/RMW/flush/unmap and post-op generation boundary when timer delivery is delayed")
    func lateSettlementRejectsSuccessAcrossAllOperationsWhenTimerIsDelayed() async throws {
        struct SettlementWaitTimeoutError: Error, CustomStringConvertible {
            let description: String
        }

        func waitUntil(
            timeout: Duration = .seconds(5),
            _ description: String,
            condition: @Sendable () async -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while await !condition() {
                try Task.checkCancellation()
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out after \(timeout) waiting for: \(description)")
                    throw SettlementWaitTimeoutError(description: description)
                }
                await Task.yield()
            }
        }

        enum DelayedPhase: CaseIterable, Sendable {
            case read
            case write
            case rmwRead
            case rmwWrite
            case flush
            case unmap
            case postWriteGeneration
        }

        final class WorkerDelayBackend: BlockDeviceBackend, @unchecked Sendable {
            let blockSize = 4096
            let blockCount: UInt64 = 64
            let phase: DelayedPhase
            private let lock = OSAllocatedUnfairLock(initialState: (armed: false, postWriteGenDelay: false))

            init(phase: DelayedPhase) {
                self.phase = phase
            }

            func arm() {
                lock.withLock { $0.armed = true }
            }

            private func occupyWorker() {
                Thread.sleep(forTimeInterval: 0.08)
            }

            var connectionGeneration: UInt64 {
                get async {
                    let shouldDelay = lock.withLock { state -> Bool in
                        if state.postWriteGenDelay {
                            state.postWriteGenDelay = false
                            return true
                        }
                        return false
                    }
                    if shouldDelay {
                        occupyWorker()
                    }
                    return 1
                }
            }

            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
                (blockSize, blockCount)
            }

            func writeCacheEnabled() async throws -> Bool? { true }

            func read(offset: UInt64, length: Int) async throws -> Data {
                let isArmed = lock.withLock { $0.armed }
                if isArmed && (phase == .read || phase == .rmwRead) {
                    occupyWorker()
                }
                return Data(repeating: isArmed ? 0x77 : 0x11, count: length)
            }

            func write(offset: UInt64, data: Data) async throws {
                let isArmed = lock.withLock { $0.armed }
                guard isArmed else { return }
                if phase == .write || phase == .rmwWrite {
                    occupyWorker()
                } else if phase == .postWriteGeneration {
                    lock.withLock { $0.postWriteGenDelay = true }
                }
            }

            func flush() async throws {
                let isArmed = lock.withLock { $0.armed }
                if isArmed && phase == .flush {
                    occupyWorker()
                }
            }

            func unmapCapability() async throws -> BlockUnmapCapability {
                BlockUnmapCapability(isSupported: true, maxUnmapLbaCount: 64, maxUnmapBlockDescriptorCount: 8)
            }

            func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
                let isArmed = lock.withLock { $0.armed }
                if isArmed && phase == .unmap {
                    occupyWorker()
                }
            }
        }

        for phase in DelayedPhase.allCases {
            let backend = WorkerDelayBackend(phase: phase)
            let engine = BlockStorageEngine(
                backend: backend,
                config: BlockStorageEngineConfig(enableReadCache: true)
            )
            _ = try await engine.readCapacity()
            if phase != .read {
                // Prime read cache at LBA 0 so mutation timeout must invalidate it
                let primed = try await engine.read(offset: 0, length: 4096)
                #expect(primed.first == 0x11)
                #expect(engine.readCache.lookup(
                    offset: 0,
                    length: 4096,
                    generation: 1,
                    deviceIdentity: "default-lun"
                ) != nil)
            }
            let tracesBefore = engine.telemetry.totalTracedRequestCount
            backend.arm()

            let opts = IOPersistenceOptions(timeout: .milliseconds(20))
            var timedOut = false
            do {
                switch phase {
                case .read:
                    _ = try await engine.readTraced(offset: 0, length: 4096, options: opts)
                case .write, .postWriteGeneration:
                    _ = try await engine.writeTraced(offset: 0, data: Data(repeating: 0x99, count: 4096), options: opts)
                case .rmwRead, .rmwWrite:
                    _ = try await engine.writeUnalignedTraced(offset: 1, data: Data(repeating: 0x99, count: 4095), options: opts)
                case .flush:
                    _ = try await engine.flushTraced(options: opts)
                case .unmap:
                    _ = try await engine.unmapTraced([BlockUnmapDescriptor(lba: 0, blockCount: 1)], options: opts)
                }
                Issue.record("Expected operationTimedOut for \(phase), but operation succeeded")
            } catch BlockDeviceError.operationTimedOut {
                timedOut = true
            }

            #expect(timedOut)
            #expect(engine.telemetry.totalTracedRequestCount == tracesBefore + 1)
            #expect(engine.readCache.lookup(
                offset: 0,
                length: 4096,
                generation: 1,
                deviceIdentity: "default-lun"
            ) == nil)

            try await waitUntil("backend and engine slot settlement for \(phase)") {
                let inFlight = await engine.inFlightRequestCount
                let queued = await engine.queuedRequestCount
                let buffered = await engine.bufferedByteCount
                return inFlight == 0 && queued == 0 && buffered == 0
            }

            #expect(await engine.inFlightRequestCount == 0)
            #expect(await engine.queuedRequestCount == 0)
            #expect(await engine.bufferedByteCount == 0)
            #expect(engine.telemetry.totalTracedRequestCount == tracesBefore + 1)
            #expect(engine.readCache.lookup(
                offset: 0,
                length: 4096,
                generation: 1,
                deviceIdentity: "default-lun"
            ) == nil)
        }
    }

    @Test("Decoupled maxInFlightReadRequests and maxInFlightWriteBytes isolate read slots and byte headroom under saturated write queues")
    func decoupledReadSlotsAndWriteByteCapPreventBackendStarvation() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 4096)
        await backend.setSimulatedDelays(read: .milliseconds(2), write: .milliseconds(60))
        for idx in 0..<8 {
            try await backend.write(
                offset: UInt64((512 + idx * 4) * 4096),
                data: Data(repeating: UInt8(0xD0 + idx), count: 4096),
                options: .default
            )
        }
        await backend.setSimulatedDelays(read: .milliseconds(2), write: .milliseconds(60))

        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "decoupled-test:lun0",
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 2,
                maxInFlightReadRequests: 8,
                maxInFlightBytes: 65_536,
                maxInFlightWriteBytes: 16_384,
                maxBufferedBytes: 262_144,
                enableReadCache: false
            )
        )
        _ = try await engine.readCapacity()

        // 1. Single write > maxInFlightWriteBytes (20 KiB > 16 KiB) must reject with limit == 16_384,
        //    whereas a single 20 KiB read (<= 64 KiB maxInFlightBytes) succeeds.
        do {
            _ = try await engine.writeTraced(offset: 0, data: Data(count: 20_480))
            Issue.record("Expected 20 KiB write > 16 KiB maxInFlightWriteBytes to throw bufferBudgetExceeded")
        } catch let err as IOSchedulerError {
            #expect(err == .bufferBudgetExceeded(requested: 20_480, limit: 16_384))
        }
        let (bigRead, _) = try await engine.readTraced(offset: 0, length: 20_480)
        #expect(bigRead.count == 20_480)

        // 2. Saturate both write slots (2 x 8 KiB = 16 KiB == maxInFlightWriteBytes) and queue 6 more writes
        //    behind them; 8 disjoint reads must bypass the 6 FIFO-queued writes and complete before writes drain.
        let completedWrites = OSAllocatedUnfairLock(initialState: 0)
        let writeTasks = (0..<8).map { wIdx in
            Task {
                _ = try await engine.writeTraced(
                    offset: UInt64(wIdx * 8192),
                    data: Data(repeating: UInt8(0x20 + wIdx), count: 8192)
                )
                completedWrites.withLock { $0 += 1 }
            }
        }
        let admitDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < admitDeadline {
            let activeW = await engine.inFlightWriteRequestCount
            let queued = await engine.queuedRequestCount
            if activeW == 2 && queued >= 4 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await engine.inFlightWriteRequestCount == 2)
        #expect(await engine.queuedRequestCount >= 4)
        #expect(await engine.inFlightWriteByteCount == 16_384)

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for rIdx in 0..<8 {
                let off = UInt64((512 + rIdx * 4) * 4096)
                group.addTask {
                    let (d, _) = try await engine.readTraced(offset: off, length: 4096)
                    return (rIdx, d)
                }
            }
            for try await (rIdx, got) in group {
                #expect(got == Data(repeating: UInt8(0xD0 + rIdx), count: 4096))
            }
        }
        #expect(completedWrites.withLock { $0 } < 8)
        for t in writeTasks { try await t.value }
        #expect(completedWrites.withLock { $0 } == 8)
    }
}
