import Foundation
import os
import Testing
@testable import XVolumeCore

@Suite("Bounded Range-Ordered IO Scheduler")
struct IOSchedulerTests {
    private actor DiskTracker {
        var activeCount = 0
        var maxActiveCount = 0
        var activeBytes = 0
        var maxActiveBytes = 0
        var events: [String] = []
        var blocks: [UInt64: Data] = [:]
        var fuaFlags: [Bool] = []
        var invalidatedRanges: [(UInt64, Int)] = []
        var cachedRanges: [(UInt64, Data, UInt64)] = []
        var generation: UInt64 = 1

        func setGeneration(_ gen: UInt64) {
            generation = gen
        }

        func getGeneration() -> UInt64 {
            generation
        }

        func begin(bytes: Int, event: String? = nil) {
            activeCount += 1
            activeBytes += bytes
            maxActiveCount = max(maxActiveCount, activeCount)
            maxActiveBytes = max(maxActiveBytes, activeBytes)
            if let event { events.append(event) }
        }

        func end(bytes: Int, event: String? = nil) {
            activeCount -= 1
            activeBytes -= bytes
            if let event { events.append(event) }
        }

        func write(lba: UInt64, data: Data, blockSize: Int, fua: Bool) {
            fuaFlags.append(fua)
            let count = data.count / blockSize
            for i in 0..<count {
                let slice = data.subdata(in: (i * blockSize)..<((i + 1) * blockSize))
                blocks[lba + UInt64(i)] = slice
            }
        }

        func read(lba: UInt64, count: Int, blockSize: Int) -> Data {
            var out = Data(capacity: count * blockSize)
            for i in 0..<count {
                out.append(blocks[lba + UInt64(i)] ?? Data(repeating: 0, count: blockSize))
            }
            return out
        }

        func recordInvalidation(offset: UInt64, length: Int) {
            invalidatedRanges.append((offset, length))
        }

        func recordCacheUpdate(offset: UInt64, data: Data, gen: UInt64) {
            cachedRanges.append((offset, data, gen))
        }
    }

    @Test("Enforces 8 in-flight command cap and 16 MiB byte cap with backpressure")
    func enforcesConcurrencyAndByteCaps() async throws {
        let tracker = DiskTracker()
        let telemetry = IOTelemetryRecorder()
        let scheduler = IOScheduler(
            maxInFlightCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 4096, // disable coalescing to test command cap directly
            blockSize: 4096,
            telemetry: telemetry
        )

        // Issue 20 non-overlapping writes concurrently.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                let lba = UInt64(i * 10)
                let payload = Data(repeating: UInt8(i), count: 4096)
                group.addTask {
                    try await scheduler.scheduleWrite(lba: lba, data: payload, fua: true) { writeLBA, data, fua in
                        await tracker.begin(bytes: data.count)
                        try await Task.sleep(for: .milliseconds(15))
                        await tracker.write(lba: writeLBA, data: data, blockSize: 4096, fua: fua)
                        await tracker.end(bytes: data.count)
                    }
                }
            }
            try await group.waitForAll()
        }

        let maxActive = await tracker.maxActiveCount
        #expect(maxActive <= 8)
        #expect(maxActive >= 2)
        let snap = telemetry.snapshot(
            sessionID: "s1",
            targetIQN: "iqn.test",
            lun: 0,
            schedulerPolicy: "range-ordered",
            connectionGeneration: 1,
            writeThroughEnabled: true
        )
        #expect(snap.concurrency.maxInFlightCommands <= 8)
        #expect(snap.concurrency.backpressureWaitCount > 0)
        #expect(snap.persistence.fuaWriteCount == 20)
    }

    @Test("Serializes overlapping writes, partial-block RMWs, and conflicting reads in arrival order")
    func serializesOverlappingRangesAndRMW() async throws {
        let tracker = DiskTracker()
        let telemetry = IOTelemetryRecorder()
        let scheduler = IOScheduler(
            maxInFlightCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 4096,
            blockSize: 4096,
            telemetry: telemetry
        )

        // Write 1: LBA 0 (slow, fills with 0xAA)
        let t1 = Task {
            try await scheduler.scheduleWrite(
                lba: 0,
                data: Data(repeating: 0xAA, count: 4096),
                fua: true
            ) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "w1-start")
                while await scheduler.queuedEntryCount < 2 {
                    try await Task.sleep(for: .milliseconds(2))
                }
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count, event: "w1-end")
            }
        }

        while await scheduler.activeEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        // RMW 2: LBA 0, bytes 100..<200 (must wait for Write 1, patches 0xBB)
        let t2 = Task {
            try await scheduler.scheduleRMW(
                lbaRange: LBARange(startLBA: 0, blockCount: 1),
                byteOffset: 100,
                data: Data(repeating: 0xBB, count: 100),
                fua: true
            ) { range, offset, rmwData, fua in
                await tracker.begin(bytes: 4096, event: "rmw2-start")
                var blk = await tracker.read(lba: range.startLBA, count: 1, blockSize: 4096)
                let start = Int(offset % 4096)
                blk.replaceSubrange(start..<(start + rmwData.count), with: rmwData)
                await tracker.write(lba: range.startLBA, data: blk, blockSize: 4096, fua: fua)
                await tracker.end(bytes: 4096, event: "rmw2-end")
            }
        }

        while await scheduler.queuedEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        // Read 3: LBA 0 (must wait for RMW 2 to finish, sees both 0xAA and 0xBB)
        let t3 = Task { () -> Data in
            try await scheduler.scheduleRead(lba: 0, blocks: 1) { lba, blocks in
                await tracker.begin(bytes: 4096, event: "r3-start")
                let d = await tracker.read(lba: lba, count: Int(blocks), blockSize: 4096)
                await tracker.end(bytes: 4096, event: "r3-end")
                return d
            }
        }

        try await t1.value
        try await t2.value
        let finalRead = try await t3.value

        let events = await tracker.events
        #expect(events == ["w1-start", "w1-end", "rmw2-start", "rmw2-end", "r3-start", "r3-end"])
        #expect(finalRead[0] == 0xAA)
        #expect(finalRead[100] == 0xBB)
        #expect(finalRead[199] == 0xBB)
        #expect(finalRead[200] == 0xAA)
    }

    @Test("Flush waits for prior writes and blocks subsequent writes from crossing barrier")
    func flushBarrierSemantics() async throws {
        let tracker = DiskTracker()
        let scheduler = IOScheduler(blockSize: 4096)

        let w1 = Task {
            try await scheduler.scheduleWrite(lba: 0, data: Data(repeating: 1, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "w1-start")
                while await scheduler.queuedEntryCount < 2 {
                    try await Task.sleep(for: .milliseconds(2))
                }
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count, event: "w1-end")
            }
        }
        while await scheduler.activeEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        let fl = Task {
            try await scheduler.scheduleFlush {
                await tracker.begin(bytes: 0, event: "flush-start")
                try await Task.sleep(for: .milliseconds(10))
                await tracker.end(bytes: 0, event: "flush-end")
            }
        }
        while await scheduler.queuedEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        let w2 = Task {
            try await scheduler.scheduleWrite(lba: 10, data: Data(repeating: 2, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "w2-start")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count, event: "w2-end")
            }
        }

        try await w1.value
        try await fl.value
        try await w2.value

        let events = await tracker.events
        #expect(events == ["w1-start", "w1-end", "flush-start", "flush-end", "w2-start", "w2-end"])
    }

    @Test("Coalesces already-queued contiguous writes with matching FUA without waiting")
    func coalescesQueuedContiguousWrites() async throws {
        let tracker = DiskTracker()
        let telemetry = IOTelemetryRecorder()
        // maxInFlightCommands = 1 so while slot 0 is occupied, 3 contiguous writes queue up
        let scheduler = IOScheduler(
            maxInFlightCommands: 1,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 64 * 1024,
            blockSize: 4096,
            telemetry: telemetry
        )

        // Blocker on LBA 100 waits deterministically until all 3 contiguous writes are queued
        let blocker = Task {
            try await scheduler.scheduleWrite(lba: 100, data: Data(repeating: 0xFF, count: 4096), fua: true) { lba, data, fua in
                while await scheduler.queuedEntryCount < 3 {
                    try await Task.sleep(for: .milliseconds(2))
                }
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
            }
        }
        while await scheduler.activeEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        // Queue 3 contiguous writes at LBA 0, 1, 2 in deterministic FIFO order
        let c0 = Task {
            try await scheduler.scheduleWrite(lba: 0, data: Data(repeating: 0x11, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "coalesced-\(lba)-\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        while await scheduler.queuedEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let c1 = Task {
            try await scheduler.scheduleWrite(lba: 1, data: Data(repeating: 0x22, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "c1-\(lba)-\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        while await scheduler.queuedEntryCount < 2 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let c2 = Task {
            try await scheduler.scheduleWrite(lba: 2, data: Data(repeating: 0x33, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "c2-\(lba)-\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }

        try await blocker.value
        try await c0.value
        try await c1.value
        try await c2.value

        let events = await tracker.events
        #expect(events == ["coalesced-0-12288"])
        let readBack = await tracker.read(lba: 0, count: 3, blockSize: 4096)
        #expect(readBack[0] == 0x11)
        #expect(readBack[4096] == 0x22)
        #expect(readBack[8192] == 0x33)

        let snap = telemetry.snapshot(
            sessionID: "s1",
            targetIQN: "iqn.test",
            lun: 0,
            schedulerPolicy: "range-ordered",
            connectionGeneration: 1,
            writeThroughEnabled: true
        )
        #expect(snap.concurrency.coalescedWriteGroupCount == 1)
        #expect(snap.concurrency.coalescedWriteRequestCount == 3)
    }

    @Test("Invalidates affected cache on write error and isolates stale connection generations")
    func errorInvalidationAndConnectionGenerationIsolation() async throws {
        let tracker = DiskTracker()
        let telemetry = IOTelemetryRecorder()
        let scheduler = IOScheduler(
            maxInFlightCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 256 * 1024,
            blockSize: 4096,
            telemetry: telemetry,
            generationProvider: { await tracker.getGeneration() },
            invalidateCache: { off, len in
                Task { await tracker.recordInvalidation(offset: off, length: len) }
            },
            updateCache: { off, data, gen in
                Task { await tracker.recordCacheUpdate(offset: off, data: data, gen: gen) }
            }
        )

        // 1. Failing write invalidates cache and does not update cache.
        await #expect(throws: BlockDeviceError.notReady) {
            try await scheduler.scheduleWrite(lba: 2, data: Data(repeating: 0x55, count: 8192), fua: true) { _, _, _ in
                throw BlockDeviceError.notReady
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        let invalidationsAfterError = await tracker.invalidatedRanges
        #expect(invalidationsAfterError.count == 1)
        #expect(invalidationsAfterError[0].0 == 8192)
        #expect(invalidationsAfterError[0].1 == 8192)
        #expect(await tracker.cachedRanges.isEmpty)

        // 2. Late completion from old connection generation (gen 1) after session moved to gen 2.
        let staleTask = Task {
            try await scheduler.scheduleWrite(lba: 4, data: Data(repeating: 0x77, count: 4096), fua: true) { _, _, _ in
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        await tracker.setGeneration(2)

        await #expect(throws: IOSchedulerError.staleConnectionGeneration(expected: 1, actual: 2)) {
            try await staleTask.value
        }
        try await Task.sleep(for: .milliseconds(10))
        let invalidationsAfterStale = await tracker.invalidatedRanges
        #expect(invalidationsAfterStale.count == 2)
        #expect(await tracker.cachedRanges.isEmpty)

        // 3. New write on generation 2 succeeds and updates cache with generation 2.
        try await scheduler.scheduleWrite(lba: 4, data: Data(repeating: 0x88, count: 4096), fua: true) { lba, data, fua in
            await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
        }
        try await Task.sleep(for: .milliseconds(10))
        let cached = await tracker.cachedRanges
        #expect(cached.count == 1)
        #expect(cached[0].0 == 4 * 4096)
        #expect(cached[0].2 == 2)
    }

    @Test("Coalesces out-of-arrival-order contiguous 4 KiB writes without crossing Read/Flush barriers")
    func coalescesPermutedContiguousWritesRespectingBarriers() async throws {
        let tracker = DiskTracker()
        let scheduler = IOScheduler(
            maxInFlightCommands: 1,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 256 * 1024,
            blockSize: 512,
            generationProvider: { 1 }
        )

        // Hold the single in-flight slot on LBA 100 so queued writes accumulate.
        let gateOpen = OSAllocatedUnfairLock(initialState: false)
        let blocker = Task {
            try await scheduler.scheduleWrite(lba: 100, data: Data(repeating: 0xEE, count: 4096), fua: true) { lba, data, fua in
                while !gateOpen.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(2))
                }
                await tracker.begin(bytes: data.count, event: "W:\(lba):\(data.count):fua=\(fua)")
                await tracker.write(lba: lba, data: data, blockSize: 512, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        try await Task.sleep(for: .milliseconds(15))

        // Enqueue 4 contiguous 4 KiB blocks (8 x 512 B LBAs each) in permuted order:
        // LBA 16..24 ('C'), LBA 0..8 ('A'), LBA 24..32 ('D'), LBA 8..16 ('B'),
        // followed by a Flush barrier, followed by LBA 32..40 ('E') which MUST NOT cross Flush.
        let blockA = Data(repeating: 0x41, count: 4096)
        let blockB = Data(repeating: 0x42, count: 4096)
        let blockC = Data(repeating: 0x43, count: 4096)
        let blockD = Data(repeating: 0x44, count: 4096)
        let blockE = Data(repeating: 0x45, count: 4096)

        @Sendable func recordWrite(_ l: UInt64, _ d: Data, _ f: Bool) async {
            await tracker.begin(bytes: d.count, event: "W:\(l):\(d.count):fua=\(f)")
            await tracker.write(lba: l, data: d, blockSize: 512, fua: f)
            await tracker.end(bytes: d.count)
        }

        let tC = Task { try await scheduler.scheduleWrite(lba: 16, data: blockC, fua: true) { l, d, f in await recordWrite(l, d, f) } }
        try await Task.sleep(for: .milliseconds(3))
        let tA = Task { try await scheduler.scheduleWrite(lba: 0, data: blockA, fua: true) { l, d, f in await recordWrite(l, d, f) } }
        try await Task.sleep(for: .milliseconds(3))
        let tD = Task { try await scheduler.scheduleWrite(lba: 24, data: blockD, fua: true) { l, d, f in await recordWrite(l, d, f) } }
        try await Task.sleep(for: .milliseconds(3))
        let tB = Task { try await scheduler.scheduleWrite(lba: 8, data: blockB, fua: true) { l, d, f in await recordWrite(l, d, f) } }
        try await Task.sleep(for: .milliseconds(3))
        let tFlush = Task { try await scheduler.scheduleFlush { await tracker.begin(bytes: 0, event: "FLUSH"); await tracker.end(bytes: 0) } }
        try await Task.sleep(for: .milliseconds(3))
        let tE = Task { try await scheduler.scheduleWrite(lba: 32, data: blockE, fua: true) { l, d, f in await recordWrite(l, d, f) } }
        try await Task.sleep(for: .milliseconds(10))

        gateOpen.withLock { $0 = true }
        try await blocker.value
        try await tA.value
        try await tB.value
        try await tC.value
        try await tD.value
        try await tFlush.value
        try await tE.value

        let events = await tracker.events
        // Expected: blocker write (LBA 100), ONE merged 16 KiB write (LBA 0, 32 blocks), flush, LBA 32 write.
        #expect(events == [
            "W:100:4096:fua=true",
            "W:0:16384:fua=true",
            "FLUSH",
            "W:32:4096:fua=true",
        ])
        let mergedRead = await tracker.read(lba: 0, count: 32, blockSize: 512)
        #expect(mergedRead == blockA + blockB + blockC + blockD)
    }

    @Test("Sequential-write profile (maxInFlightCommands=1) dispatches 8 concurrent reads while preserving write coalescing and LBA conflict serialization")
    func decoupledReadConcurrencyUnderSequentialWriteProfile() async throws {
        let tracker = DiskTracker()
        let scheduler = IOScheduler(
            maxInFlightCommands: 1,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 256 * 1024,
            blockSize: 4096,
            generationProvider: { 1 }
        )

        #expect(scheduler.maxInFlightWriteCommands == 1)
        #expect(scheduler.maxInFlightReadCommands == 8)

        // 1. Prove all 8 read slots admit concurrently even though maxInFlightCommands == 1.
        try await withThrowingTaskGroup(of: Data.self) { group in
            for idx in 0..<8 {
                let lba = UInt64((idx + 1) * 16)
                group.addTask {
                    try await scheduler.scheduleRead(lba: lba, blocks: 1) { rLBA, blocks in
                        await tracker.begin(bytes: 4096)
                        let deadline = ContinuousClock.now + .seconds(2)
                        while await tracker.maxActiveCount < 8 && ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(1))
                        }
                        let out = await tracker.read(lba: rLBA, count: Int(blocks), blockSize: 4096)
                        await tracker.end(bytes: 4096)
                        return out
                    }
                }
            }
            for try await _ in group {}
        }
        #expect(await tracker.maxActiveCount == 8)

        // 2. While the single write slot is occupied on LBA 500 and 3 contiguous writes queue on LBA 0..3:
        //    - A disjoint read on LBA 900 bypasses write-slot backpressure and completes immediately.
        //    - An overlapping read on LBA 1 waits for the coalesced LBA 0..3 write and observes the new bytes.
        await tracker.write(lba: 900, data: Data(repeating: 0x99, count: 4096), blockSize: 4096, fua: true)
        let writeGate = OSAllocatedUnfairLock(initialState: false)

        let blockerWrite = Task {
            try await scheduler.scheduleWrite(lba: 500, data: Data(repeating: 0xEE, count: 4096), fua: true) { lba, data, fua in
                while !writeGate.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
            }
        }
        while await scheduler.activeEntryCount < 1 {
            try await Task.sleep(for: .milliseconds(1))
        }

        let w0 = Task {
            try await scheduler.scheduleWrite(lba: 0, data: Data(repeating: 0xA0, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "W:\(lba):\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        while await scheduler.queuedEntryCount < 1 { try await Task.sleep(for: .milliseconds(1)) }

        let w1 = Task {
            try await scheduler.scheduleWrite(lba: 1, data: Data(repeating: 0xA1, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "W:\(lba):\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        while await scheduler.queuedEntryCount < 2 { try await Task.sleep(for: .milliseconds(1)) }

        let w2 = Task {
            try await scheduler.scheduleWrite(lba: 2, data: Data(repeating: 0xA2, count: 4096), fua: true) { lba, data, fua in
                await tracker.begin(bytes: data.count, event: "W:\(lba):\(data.count)")
                await tracker.write(lba: lba, data: data, blockSize: 4096, fua: fua)
                await tracker.end(bytes: data.count)
            }
        }
        while await scheduler.queuedEntryCount < 3 { try await Task.sleep(for: .milliseconds(1)) }

        let overlappingRead = Task { () -> Data in
            try await scheduler.scheduleRead(lba: 1, blocks: 1) { rLBA, blocks in
                await tracker.begin(bytes: 4096, event: "R-overlap:\(rLBA)")
                let d = await tracker.read(lba: rLBA, count: Int(blocks), blockSize: 4096)
                await tracker.end(bytes: 4096)
                return d
            }
        }
        while await scheduler.queuedEntryCount < 4 { try await Task.sleep(for: .milliseconds(1)) }

        // Disjoint read at LBA 900 must complete BEFORE we release writeGate!
        let disjointRead = try await scheduler.scheduleRead(lba: 900, blocks: 1) { rLBA, blocks in
            await tracker.begin(bytes: 4096, event: "R-disjoint:\(rLBA)")
            let d = await tracker.read(lba: rLBA, count: Int(blocks), blockSize: 4096)
            await tracker.end(bytes: 4096)
            return d
        }
        #expect(disjointRead == Data(repeating: 0x99, count: 4096))

        writeGate.withLock { $0 = true }
        try await blockerWrite.value
        try await w0.value
        try await w1.value
        try await w2.value
        let overlapData = try await overlappingRead.value

        #expect(overlapData == Data(repeating: 0xA1, count: 4096))
        let events = await tracker.events
        #expect(events == ["R-disjoint:900", "W:0:12288", "R-overlap:1"])
    }

    @Test("Decoupled write/read profile (2 writes + 8 reads, 24 MiB budget) admits all 10 commands simultaneously without writes stealing read slots")
    func twoWritesPlusEightReadsRunConcurrentlyWithoutSlotStealing() async throws {
        let tracker = DiskTracker()
        let scheduler = IOScheduler(
            maxInFlightCommands: 2,
            maxInFlightReadCommands: 8,
            maxInFlightBytes: 24 * 1024 * 1024,
            maxCoalesceBytes: 8 * 1024 * 1024,
            blockSize: 4096,
            generationProvider: { 1 }
        )

        #expect(scheduler.maxInFlightWriteCommands == 2)
        #expect(scheduler.maxInFlightReadCommands == 8)

        let holdWrites = OSAllocatedUnfairLock(initialState: true)
        // Occupy BOTH write slots (2 x 4 MiB = 8 MiB) on disjoint LBAs 100_000 and 200_000.
        let wA = Task {
            try await scheduler.scheduleWrite(
                lba: 100_000,
                data: Data(repeating: 0x11, count: 4 * 1024 * 1024),
                fua: true
            ) { _, data, _ in
                await tracker.begin(bytes: data.count)
                while holdWrites.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                await tracker.end(bytes: data.count)
            }
        }
        let wB = Task {
            try await scheduler.scheduleWrite(
                lba: 200_000,
                data: Data(repeating: 0x22, count: 4 * 1024 * 1024),
                fua: true
            ) { _, data, _ in
                await tracker.begin(bytes: data.count)
                while holdWrites.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                await tracker.end(bytes: data.count)
            }
        }

        let writeAdmitDeadline = ContinuousClock.now + .seconds(2)
        while await tracker.maxActiveCount < 2 && ContinuousClock.now < writeAdmitDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await tracker.maxActiveCount == 2)

        // While BOTH write slots are active, ALL 8 read slots must still enter flight simultaneously (10 total active)!
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                let lba = UInt64(idx * 64)
                group.addTask {
                    _ = try await scheduler.scheduleRead(lba: lba, blocks: 16) { _, _ in
                        await tracker.begin(bytes: 65_536)
                        let dl = ContinuousClock.now + .seconds(2)
                        while await tracker.maxActiveCount < 10 && ContinuousClock.now < dl {
                            try await Task.sleep(for: .milliseconds(1))
                        }
                        await tracker.end(bytes: 65_536)
                        return Data(count: 65_536)
                    }
                }
            }
            try await group.waitForAll()
        }

        #expect(await tracker.maxActiveCount == 10)
        holdWrites.withLock { $0 = false }
        try await wA.value
        try await wB.value
    }

    @Test("IOSchedulerPolicy.resolve handles primary names, backwards-compatible aliases, whitespace, empty input, and unknown fallbacks")
    func schedulerPolicyResolveEdgeCases() {
        let suiteName = "io.wangan.xvolume.scheduler-test.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer {
            isolatedDefaults.removePersistentDomain(forName: suiteName)
            isolatedDefaults.synchronize()
            let plistURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plistURL)
        }

        func resolveEnv(_ value: String?) -> IOSchedulerPolicy {
            var env: [String: String] = [:]
            if let value { env[IOSchedulerPolicy.envKey] = value }
            return IOSchedulerPolicy.resolve(environment: env, defaults: isolatedDefaults)
        }

        #expect(IOSchedulerPolicy.standard.description == "standard")
        #expect(resolveEnv(nil) == .standard)
        #expect(resolveEnv("standard") == .standard)
        #expect(resolveEnv("  STANDARD  ") == .standard)
        #expect(resolveEnv("legacy") == .standard)
        #expect(resolveEnv("range-ordered") == .defaultRangeOrdered)
        #expect(resolveEnv("bounded-range-ordered") == .defaultRangeOrdered)
        #expect(resolveEnv("bounded") == .defaultRangeOrdered)
        #expect(resolveEnv("experimental") == .defaultRangeOrdered)
        #expect(resolveEnv("  Range-Ordered\n") == .defaultRangeOrdered)
        #expect(resolveEnv("") == .standard)
        #expect(resolveEnv("   ") == .standard)
        #expect(resolveEnv("unknown-policy-name") == .standard)

        isolatedDefaults.set("range-ordered", forKey: IOSchedulerPolicy.preferenceKey)
        #expect(IOSchedulerPolicy.resolve(environment: [:], defaults: isolatedDefaults) == .defaultRangeOrdered)
        isolatedDefaults.set("experimental", forKey: IOSchedulerPolicy.preferenceKey)
        #expect(IOSchedulerPolicy.resolve(environment: [:], defaults: isolatedDefaults) == .defaultRangeOrdered)
        isolatedDefaults.set("standard", forKey: IOSchedulerPolicy.preferenceKey)
        #expect(IOSchedulerPolicy.resolve(environment: [:], defaults: isolatedDefaults) == .standard)
        #expect(FSKitMountProbe.testURL == "iscsi://local/setup-probe")
    }
}
