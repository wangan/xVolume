import Foundation
import os
import Testing
@testable import MockTarget
@testable import NVMeKit
@testable import XVolumeCore
@testable import XVolumeFS

/// Dedicated performance & regression tests for FSKit (`XVolumeFS`) and
/// end-to-end NVMe-oF hot-path optimizations:
/// - `AsyncRangeOrderedCoordinator` uncontended fast paths (`enterSync` & `submit`),
///   O(1) read conflict bypass, O(1) `activeBufferedBytesCount`, guarded `cond.broadcast()`
/// - `DaemonStore` `DispatchDeadlineWatchdog` timeout + late-reply + `flushAsync` queue-wait timeout
/// - `DaemonStore` direct-copy unaligned sync `read(into:)`
/// - `DiskChunkTier` zero-copy single-chunk hit, stack nonce/AAD, page-aligned `UnlinkedFile.read`,
///   and `SegmentedLRU` MRU fast path
/// - End-to-end `NVMeBlockDevice` -> `NVMeController` -> `NVMeQueue` -> `MockNVMeSubsystem` benchmark
@Suite("FSKit and NVMe perf regression", .serialized, .timeLimit(.minutes(1)))
struct FSKitPerfRegressionTests {

    private static func pattern(_ count: Int, seed: UInt8) -> Data {
        Data((0 ..< count).map { UInt8(truncatingIfNeeded: ($0 &* 37) &+ Int(seed)) })
    }

    // MARK: - AsyncRangeOrderedCoordinator fast-path & invariants

    @Test("AsyncRangeOrderedCoordinator enterSync fast path, O(1) activeBufferedBytes, and waitForAllWrites wakeup")
    func coordinatorFastPathsAndWaitForAllWrites() throws {
        let telemetry = IOTelemetryRecorder()
        let coord = AsyncRangeOrderedCoordinator(
            maxInFlightRequests: 8,
            maxInFlightReadRequests: 16,
            maxInFlightBytes: 4 << 20,
            maxBufferedBytes: 8 << 20,
            telemetry: telemetry
        )

        // 1. Uncontended enterSync read & write fast paths + idempotent finish closure
        let finishR1 = try coord.enterSync(
            range: LBARange(startLBA: 0, blockCount: 1),
            isWriteLike: false,
            isFlush: false,
            inFlightBytes: 4096
        )
        let finishR2 = try coord.enterSync(
            range: LBARange(startLBA: 0, blockCount: 1), // concurrent overlapping reads allowed!
            isWriteLike: false,
            isFlush: false,
            inFlightBytes: 4096
        )
        #expect(coord.currentInFlightRequests == 2)
        #expect(coord.currentInFlightBytes == 8192)
        finishR1()
        finishR1() // idempotent second call must not underflow
        #expect(coord.currentInFlightRequests == 1)
        finishR2()
        #expect(coord.currentInFlightRequests == 0)
        #expect(coord.currentInFlightBytes == 0)

        // 2. Submit with bufferedBytes + releaseActiveBufferedBytes + waitForAllWrites wakeup
        let finishWriteLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let seq = coord.submit(
            range: LBARange(startLBA: 10, blockCount: 4),
            isWriteLike: true,
            isFlush: false,
            inFlightBytes: 16384,
            bufferedBytes: 16384,
            frontendReceivedNanos: DispatchTime.now().uptimeNanoseconds,
            onCancel: { _ in }
        ) { _, _, _, finishSlot in
            finishWriteLock.withLock { $0 = finishSlot }
        }
        let writeSeq = try #require(seq)
        #expect(coord.currentInFlightRequests == 1)
        #expect(coord.currentBufferedBytes == 16384)

        coord.releaseActiveBufferedBytes(entrySequence: writeSeq, bytes: 8192)
        #expect(coord.currentBufferedBytes == 8192)

        // Spawn waiter thread on waitForAllWrites; completing the write must wake it immediately
        let waitedSem = DispatchSemaphore(value: 0)
        let waitDurationNanos = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        Thread {
            let t0 = DispatchTime.now().uptimeNanoseconds
            coord.waitForAllWrites(timeout: 5.0)
            waitDurationNanos.withLock { $0 = DispatchTime.now().uptimeNanoseconds &- t0 }
            waitedSem.signal()
        }.start()

        Thread.sleep(forTimeInterval: 0.02)
        finishWriteLock.withLock { $0 }?()
        #expect(waitedSem.wait(timeout: .now() + 2) == .success)
        #expect(waitDurationNanos.withLock { $0 } < 1_000_000_000, "waitForAllWrites did not wake promptly on write completion")
        #expect(coord.currentInFlightRequests == 0)
        #expect(coord.currentBufferedBytes == 0)
    }

    // MARK: - DaemonStore unaligned direct-copy & SharedDeadlineWatchdog regressions

    @Test("DaemonStore sync read(into:) direct-copy matches byte-for-byte across unaligned offsets")
    func daemonStoreSyncDirectCopyUnalignedReads() throws {
        let capacity = 1 << 20
        let daemon = FakeDaemon(byteCount: capacity)
        let store = DaemonStore(
            daemon: daemon,
            session: "s-direct-copy",
            blockSize: 4096,
            byteCount: UInt64(capacity)
        )

        let seed = Self.pattern(32768, seed: 0x29)
        _ = try store.write(seed, at: 4096)

        // Exercise unaligned offsets and lengths spanning single & multiple 4 KiB blocks
        let cases: [(offset: Int, length: Int)] = [
            (4096 + 512, 512),
            (4096 + 1000, 1536),
            (4096 + 3584, 5120),
            (4096, 32768),
            (4096 + 17, 137),
        ]
        for (off, len) in cases {
            var buf = [UInt8](repeating: 0xAA, count: len)
            let got = try buf.withUnsafeMutableBytes { raw in
                try store.read(into: raw, at: UInt64(off), length: len)
            }
            #expect(got == len)
            let expected = Data(seed[(off - 4096) ..< (off - 4096 + len)])
            #expect(Data(buf) == expected, "Mismatch at offset \(off), length \(len)")
        }
    }

    @Test("DaemonStore flushAsync queue-wait timeout fires via DispatchDeadlineWatchdog without deadlocking")
    func daemonStoreFlushQueueTimeoutViaWatchdog() throws {
        let daemon = AsyncFakeDaemon(byteCount: 65536)
        daemon.holdNextReply = true
        let store = DaemonStore(
            daemon: daemon,
            session: "s-flush-q-timeout",
            blockSize: 4096,
            byteCount: 65536,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 1, maxInFlightBytes: 4096),
            callTimeout: 5.0,
            flushQueueTimeout: 0.08
        )
        defer {
            daemon.releaseHeldReply()
            store.shutdownAsync(reason: POSIXError(.ECANCELED))
        }

        let writeDone = DispatchSemaphore(value: 0)
        store.writeAsync(Data(repeating: 0x11, count: 4096), at: 0) { _ in
            writeDone.signal()
        }
        #expect(daemon.operationEntered.wait(timeout: .now() + 2) == .success)

        // Flush queues behind the held write and must time out via flushQueueTimeout (~80 ms).
        let flushDone = DispatchSemaphore(value: 0)
        let flushError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        let t0 = ContinuousClock.now
        store.flushAsync { res in
            if case .failure(let err) = res {
                flushError.withLock { $0 = err }
            }
            flushDone.signal()
        }
        #expect(flushDone.wait(timeout: .now() + 2) == .success)
        let elapsed = t0.duration(to: ContinuousClock.now)
        #expect(elapsed < .seconds(2))
        let err = try #require(flushError.withLock { $0 })
        #expect((err as? POSIXError)?.code == .ETIMEDOUT)

        daemon.releaseHeldReply()
        #expect(writeDone.wait(timeout: .now() + 2) == .success)
    }

    // MARK: - DiskChunkTier & SegmentedLRU regressions & benchmark

    @Test("DiskChunkTier zero-copy single-chunk hit, page-aligned UnlinkedFile read, and SegmentedLRU MRU fast path")
    func diskChunkTierZeroCopyAndUnlinkedFileAndLRU() throws {
        // 1. SegmentedLRU MRU fast path + protection semantics
        var lru = SegmentedLRU<Int>(protectedCapacity: 2)
        lru.insert(1)
        lru.insert(2)
        lru.insert(3)
        lru.hit(1)
        lru.hit(1) // hits protectedList.head fast path
        #expect(lru.segment(of: 1) == .protected)
        lru.hit(2)
        lru.hit(2) // hits protectedList.head fast path
        #expect(lru.segment(of: 2) == .protected)
        #expect(lru.evict() == 3)

        // 2. Real UnlinkedFile (page-aligned read) + 256 KiB single-chunk and multi-chunk lookups
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvol-disktier-perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chunk = 256 << 10
        let stride = chunk + DiskChunkTier.tagRoom
        let spillQueue = DispatchQueue(label: "test.disktier.perf.spill")
        let file = try UnlinkedFile(directory: dir)
        let tier = DiskChunkTier(file: file, budgetBytes: 64 * stride, chunkBytes: chunk, spillQueue: spillQueue)

        let chunks = (0 ..< 16).map { Self.pattern(chunk, seed: UInt8($0 + 1)) }
        for i in 0 ..< chunks.count {
            tier.spill(offset: UInt64(i * chunk), data: chunks[i])
        }
        spillQueue.sync {}
        #expect(tier.stats.spilled == 16)

        // Single-chunk whole-chunk zero-copy lookup
        for i in 0 ..< chunks.count {
            let got = tier.lookup(offset: UInt64(i * chunk), length: chunk)
            #expect(got == chunks[i])
        }
        // Single-chunk partial slice lookup
        #expect(tier.lookup(offset: 4096, length: 8192) == Data(chunks[0][4096 ..< 12288]))
        // Multi-chunk spanning lookup
        let span = tier.lookup(offset: UInt64(chunk - 4096), length: 8192)
        #expect(span == Data(chunks[0][(chunk - 4096) ..< chunk]) + Data(chunks[1][0 ..< 4096]))

        // Short tail chunk exercises the non-contiguous UnlinkedFile fallback path
        let shortTail = Self.pattern(12_345, seed: 0xAB)
        let tailOffset = UInt64(20 * chunk)
        tier.spill(offset: tailOffset, data: shortTail)
        spillQueue.sync {}
        #expect(tier.lookup(offset: tailOffset, length: shortTail.count) == shortTail)
        #expect(tier.lookup(offset: tailOffset + 512, length: 4096) == Data(shortTail[512 ..< 4608]))
        #expect(tier.lookup(offset: tailOffset, length: chunk) == nil)

        // Micro-benchmark: 256 x 256 KiB (64 MiB) AES-GCM decrypted single-chunk disk hits
        let t0 = ContinuousClock.now
        var acc: UInt8 = 0
        for i in 0 ..< 256 {
            let idx = i % chunks.count
            let got = try #require(tier.lookup(offset: UInt64(idx * chunk), length: chunk))
            acc ^= got[got.startIndex]
        }
        let elapsed = t0.duration(to: ContinuousClock.now)
        let sec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let mbps = 64.0 / max(sec, 1e-6)
        print(String(format: "[FSKitPerfBench] DiskChunkTier 256K AES-GCM lookup=%.1f MiB/s (%.1f ms, acc=%u)",
                     mbps, sec * 1000.0, acc))
        #expect(mbps > 50.0, "Expected >50 MiB/s DiskChunkTier encrypted lookup, got \(mbps) MiB/s")
        tier.release()
    }

    // MARK: - End-to-end benchmarks (DaemonStore & NVMeBlockDevice)

    @Test("Micro-benchmark: DaemonStore QD=32 async writes & cached sync reads")
    func daemonStoreHotPathBenchmark() throws {
        let capacity = 8 << 20
        let daemon = FakeDaemon(byteCount: capacity)
        let store = DaemonStore(
            daemon: daemon,
            session: "s-bench",
            blockSize: 4096,
            byteCount: UInt64(capacity)
        )

        // 1. 2,048 async 4 KiB writes submitted concurrently
        let totalWrites = 2048
        let payload4K = Self.pattern(4096, seed: 0x42)
        let group = DispatchGroup()
        let errCount = OSAllocatedUnfairLock(initialState: 0)
        let wStart = ContinuousClock.now
        for i in 0 ..< totalWrites {
            group.enter()
            let off = UInt64((i % 1024) * 4096)
            store.writeAsync(payload4K, at: off) { res in
                if case .failure = res { errCount.withLock { $0 += 1 } }
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 15) == .success)
        let wElapsed = wStart.duration(to: ContinuousClock.now)
        #expect(errCount.withLock { $0 } == 0)

        // 2. 4,096 sync 4 KiB cached reads via enterSync fast path + direct copy
        var readBuf = [UInt8](repeating: 0, count: 4096)
        let rStart = ContinuousClock.now
        for i in 0 ..< 4096 {
            let off = UInt64((i % 256) * 4096)
            let got = try readBuf.withUnsafeMutableBytes { raw in
                try store.read(into: raw, at: off, length: 4096)
            }
            #expect(got == 4096)
        }
        let rElapsed = rStart.duration(to: ContinuousClock.now)

        let wSec = Double(wElapsed.components.seconds) + Double(wElapsed.components.attoseconds) / 1e18
        let rSec = Double(rElapsed.components.seconds) + Double(rElapsed.components.attoseconds) / 1e18
        print(String(format: "[FSKitPerfBench] DaemonStore writeAsync=%.0f IOPS (%.1f ms), sync cached read=%.0f IOPS (%.1f ms)",
                     Double(totalWrites) / max(wSec, 1e-6), wSec * 1000.0,
                     4096.0 / max(rSec, 1e-6), rSec * 1000.0))
    }

    @Test("Micro-benchmark: End-to-end NVMeBlockDevice -> NVMeController -> NVMeQueue -> MockNVMeSubsystem")
    func nvmeEndToEndBlockDeviceBenchmark() async throws {
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 4096)
        let fleet = NVMeFleet(disk: disk)
        let controller = try await activatedController(fleet: fleet) { $0.requestDigests = true }
        let device = NVMeBlockDevice(controller: controller, nsid: 1, writeThrough: true)
        _ = try await device.readCapacity()

        // Seed 4 MiB with 256 KiB writes
        let block256K = Self.pattern(256 << 10, seed: 0x7E)
        let wStart = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0 ..< 16 {
                group.addTask {
                    try await device.write(offset: UInt64(i * (256 << 10)), data: block256K)
                }
            }
            try await group.waitForAll()
        }
        let wElapsed = wStart.duration(to: ContinuousClock.now)

        // QD=16 4 KiB random reads (1,024 ops) through nonisolated NVMeBlockDevice + NVMeController + SharedDeadlineWatchdog
        let totalReads = 1024
        let qd = 16
        let perWorker = totalReads / qd
        let rStart = ContinuousClock.now
        try await withThrowingTaskGroup(of: Int.self) { group in
            for w in 0 ..< qd {
                group.addTask {
                    var ok = 0
                    for i in 0 ..< perWorker {
                        let lba = UInt64((w * perWorker + i) % 1024)
                        let got = try await device.read(offset: lba * 4096, length: 4096)
                        if got.count == 4096 { ok += 1 }
                    }
                    return ok
                }
            }
            var total = 0
            for try await n in group { total += n }
            #expect(total == totalReads)
        }
        let rElapsed = rStart.duration(to: ContinuousClock.now)
        let wSec = Double(wElapsed.components.seconds) + Double(wElapsed.components.attoseconds) / 1e18
        let rSec = Double(rElapsed.components.seconds) + Double(rElapsed.components.attoseconds) / 1e18
        print(String(format: "[NVMeE2EBench] 4 MiB write=%.1f MiB/s (%.1f ms), QD=16 4K read=%.0f IOPS (%.1f ms)",
                     4.0 / max(wSec, 1e-6), wSec * 1000.0,
                     Double(totalReads) / max(rSec, 1e-6), rSec * 1000.0))

        try await controller.logout()
        await fleet.shutdown()
    }

    // MARK: - Round 2 regression tests

    @Test("R2: Lock-free InFlightGauge concurrent enter/leave/peak and SegmentedLRU in-place hit/demotion")
    func r2InFlightGaugeAndSegmentedLRU() throws {
        // 1. InFlightGauge concurrent contention test
        let gauge = InFlightGauge()
        let workers = 8
        let iters = 2000
        let group = DispatchGroup()
        let q = DispatchQueue(label: "test.r2.gauge", attributes: .concurrent)
        for _ in 0 ..< workers {
            group.enter()
            q.async {
                for _ in 0 ..< iters {
                    let prev = gauge.enterReturningPrevious()
                    #expect(prev >= 0)
                    gauge.leave()
                }
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 10) == .success)
        #expect(gauge.current == 0)
        #expect(gauge.peak >= 1 && gauge.peak <= workers)

        // 2. SegmentedLRU edge cases: protectedCapacity == 0, 1, and in-place hit churn
        var lru0 = SegmentedLRU<Int>(protectedCapacity: 0, initialCapacity: 8)
        for k in 1 ... 4 { lru0.insert(k) }
        lru0.hit(1) // stays on probation at MRU (no protected segment)
        #expect(lru0.segment(of: 1) == .probation)
        #expect(lru0.evict() == 2)
        #expect(lru0.evict() == 3)
        #expect(lru0.evict() == 4)
        #expect(lru0.evict() == 1)
        #expect(lru0.evict() == nil)

        var lru1 = SegmentedLRU<Int>(protectedCapacity: 1, initialCapacity: 16)
        for k in 1 ... 5 { lru1.insert(k) }
        lru1.hit(1) // promoted to protected (sole protected entry)
        lru1.hit(1) // already protected MRU fast path
        #expect(lru1.segment(of: 1) == .protected)
        lru1.hit(2) // promotes 2, demotes 1 to probation MRU
        #expect(lru1.segment(of: 2) == .protected)
        #expect(lru1.segment(of: 1) == .probation)
        #expect(lru1.evict() == 3)
        #expect(lru1.evict() == 4)
        #expect(lru1.evict() == 5)
        #expect(lru1.evict() == 1)
        #expect(lru1.evict() == 2)
    }

    @Test("R2: AsyncRangeOrderedCoordinator >16 active slab-to-index transition, withSyncSlot, and waitForAllWrites timeout")
    func r2CoordinatorHighQDAndWithSyncSlot() throws {
        let telemetry = IOTelemetryRecorder()
        let coord = AsyncRangeOrderedCoordinator(
            maxInFlightRequests: 40,
            maxInFlightReadRequests: 40,
            maxInFlightBytes: 16 << 20,
            maxBufferedBytes: 16 << 20,
            telemetry: telemetry
        )

        // Admit 32 non-overlapping writes concurrently (> 16 lazy activeIndexBySeq threshold)
        let finishes = OSAllocatedUnfairLock<[(@Sendable () -> Void)]>(initialState: [])
        var seqs: [UInt64] = []
        for i in 0 ..< 32 {
            let seq = coord.submit(
                range: LBARange(startLBA: UInt64(i * 4), blockCount: 4),
                isWriteLike: true,
                isFlush: false,
                inFlightBytes: 16384,
                bufferedBytes: 16384,
                frontendReceivedNanos: DispatchTime.now().uptimeNanoseconds,
                onCancel: { _ in }
            ) { _, _, _, finish in
                finishes.withLock { $0.append(finish) }
            }
            seqs.append(try #require(seq))
        }
        #expect(coord.currentInFlightRequests == 32)
        #expect(coord.currentBufferedBytes == 32 * 16384)

        // Release active buffered bytes on middle/tail entries while activeIndexBySeq is active
        coord.releaseActiveBufferedBytes(entrySequence: seqs[0], bytes: 8192)
        coord.releaseActiveBufferedBytes(entrySequence: seqs[17], bytes: 16384)
        coord.releaseActiveBufferedBytes(entrySequence: seqs[31], bytes: 4096)
        #expect(coord.currentBufferedBytes == 32 * 16384 - 8192 - 16384 - 4096)

        // waitForAllWrites times out cleanly when writes remain active
        let t0 = ContinuousClock.now
        coord.waitForAllWrites(timeout: 0.03)
        let waitElapsed = t0.duration(to: ContinuousClock.now)
        #expect(waitElapsed >= .milliseconds(20) && waitElapsed < .seconds(2))

        // Complete in reverse/interleaved order to exercise swap-remove index fixup
        let allFinishes = finishes.withLock { $0 }
        #expect(allFinishes.count == 32)
        for idx in stride(from: 31, through: 0, by: -2) {
            allFinishes[idx]()
        }
        #expect(coord.currentInFlightRequests == 16)
        for idx in stride(from: 0, to: 32, by: 2) {
            allFinishes[idx]()
        }
        #expect(coord.currentInFlightRequests == 0)
        #expect(coord.currentBufferedBytes == 0)

        // withSyncSlot scoped admission releases cleanly on both normal return and throw
        let val = try coord.withSyncSlot(
            range: LBARange(startLBA: 0, blockCount: 1),
            isWriteLike: false,
            isFlush: false,
            inFlightBytes: 4096
        ) {
            #expect(coord.currentInFlightRequests == 1)
            return 42
        }
        #expect(val == 42)
        #expect(coord.currentInFlightRequests == 0)

        #expect(throws: POSIXError.self) {
            _ = try coord.withSyncSlot(
                range: LBARange(startLBA: 0, blockCount: 1),
                isWriteLike: true,
                isFlush: false,
                inFlightBytes: 4096
            ) { () -> Int in
                #expect(coord.currentInFlightRequests == 1)
                throw POSIXError(.EINVAL)
            }
        }
        #expect(coord.currentInFlightRequests == 0)
    }

    @Test("R2: DaemonStore in-place RMW (sync & async), BackingStore concurrent I/O, and UnlinkedFile concurrent scratch pool")
    func r2InPlaceRMWBackingStoreAndDiskTierPool() throws {
        // 1. DaemonStore sync + async partial-block RMW byte-for-byte integrity
        let cap = 256 * 1024
        let daemon = FakeDaemon(byteCount: cap)
        let store = DaemonStore(
            daemon: daemon,
            session: "s-r2-rmw",
            blockSize: 4096,
            byteCount: UInt64(cap)
        )
        var oracle = Self.pattern(16384, seed: 0x33)
        _ = try store.write(oracle, at: 0)

        // Sync partial-block RMW across two 4 KiB blocks (offset 3000, len 2500)
        let patchSync = Self.pattern(2500, seed: 0x77)
        _ = try store.write(patchSync, at: 3000)
        oracle.replaceSubrange(3000 ..< 5500, with: patchSync)

        // Async partial-block RMW across blocks 2..3 (offset 8000, len 1500)
        let patchAsync = Self.pattern(1500, seed: 0xBB)
        let sem = DispatchSemaphore(value: 0)
        let asyncErr = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        store.writeAsync(patchAsync, at: 8000) { res in
            if case .failure(let e) = res { asyncErr.withLock { $0 = e } }
            sem.signal()
        }
        #expect(sem.wait(timeout: .now() + 5) == .success)
        #expect(asyncErr.withLock { $0 } == nil)
        oracle.replaceSubrange(8000 ..< 9500, with: patchAsync)

        // Uncached verification via fresh store sharing same FakeDaemon
        let verifyStore = DaemonStore(
            daemon: daemon,
            session: "s-r2-rmw-verify",
            blockSize: 4096,
            byteCount: UInt64(cap),
            ramCacheBytes: 0
        )
        var actual = [UInt8](repeating: 0, count: 16384)
        let n = try actual.withUnsafeMutableBytes { raw in
            try verifyStore.read(into: raw, at: 0, length: 16384)
        }
        #expect(n == 16384)
        #expect(Data(actual) == oracle)

        // 2. Concurrent UnlinkedFile scratch pool lookups across 8 threads
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvol-r2-pool-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chunk = 256 << 10
        let strideBytes = chunk + DiskChunkTier.tagRoom
        let spillQueue = DispatchQueue(label: "test.r2.pool.spill")
        let file = try UnlinkedFile(directory: dir)
        let tier = DiskChunkTier(file: file, budgetBytes: 16 * strideBytes, chunkBytes: chunk, spillQueue: spillQueue)
        let chunks = (0 ..< 8).map { Self.pattern(chunk, seed: UInt8(0x50 + $0)) }
        for i in 0 ..< chunks.count {
            tier.spill(offset: UInt64(i * chunk), data: chunks[i])
        }
        spillQueue.sync {}

        let readGroup = DispatchGroup()
        let mismatchCount = OSAllocatedUnfairLock(initialState: 0)
        let readQ = DispatchQueue(label: "test.r2.pool.read", attributes: .concurrent)
        for worker in 0 ..< 8 {
            readGroup.enter()
            readQ.async {
                for iter in 0 ..< 16 {
                    let idx = (worker + iter) % chunks.count
                    let got = tier.lookup(offset: UInt64(idx * chunk), length: chunk)
                    if got != chunks[idx] {
                        mismatchCount.withLock { $0 += 1 }
                    }
                }
                readGroup.leave()
            }
        }
        #expect(readGroup.wait(timeout: .now() + 10) == .success)
        #expect(mismatchCount.withLock { $0 } == 0)
        #expect(tier.stats.hits == 128)
        tier.release()

        // 3. BackingStore concurrent non-overlapping writeAsync + read integrity
        let localPath = dir.appendingPathComponent("backing.img").path
        let backing = try BackingStore(path: localPath, size: 256 * 1024)
        let bGroup = DispatchGroup()
        let bErrs = OSAllocatedUnfairLock(initialState: 0)
        let blocks = (0 ..< 16).map { Self.pattern(4096, seed: UInt8(0xA0 + $0)) }
        for i in 0 ..< 16 {
            bGroup.enter()
            backing.writeAsync(blocks[i], at: UInt64(i * 4096)) { res in
                if case .failure = res { bErrs.withLock { $0 += 1 } }
                bGroup.leave()
            }
        }
        #expect(bGroup.wait(timeout: .now() + 10) == .success)
        #expect(bErrs.withLock { $0 } == 0)
        for i in 0 ..< 16 {
            var buf = [UInt8](repeating: 0, count: 4096)
            let got = try buf.withUnsafeMutableBytes { raw in
                try backing.read(into: raw, at: UInt64(i * 4096), length: 4096)
            }
            #expect(got == 4096)
            #expect(Data(buf) == blocks[i])
        }
        backing.shutdownAsync(reason: POSIXError(.ECANCELED))
    }

    @Test("R2: Sync read/write/flush XPC timeouts do not double-count consecutiveTimeouts (2 survive, 3rd trips death latch)")
    func r2SyncTimeoutsDoNotDoubleCountDeathLatch() throws {
        func verifyThreeTimeouts(
            label: String,
            op: (DaemonStore, Int) throws -> Void
        ) throws {
            let daemon = AsyncFakeDaemon(byteCount: 65536)
            let store = DaemonStore(
                daemon: daemon,
                session: "s-r2-timeout-\(label)",
                blockSize: 4096,
                byteCount: 65536,
                ramCacheBytes: 0,
                callTimeout: 0.05,
                flushQueueTimeout: 2.0
            )
            defer {
                daemon.releaseHeldReply()
                store.shutdownAsync(reason: POSIXError(.ECANCELED))
            }

            // 1st and 2nd consecutive XPC timeouts must return ETIMEDOUT and NOT kill the volume.
            for attempt in 1 ... 2 {
                daemon.holdNextReply = true
                do {
                    try op(store, attempt)
                    Issue.record("\(label) attempt \(attempt) unexpectedly succeeded")
                } catch let err as POSIXError {
                    #expect(err.code == .ETIMEDOUT, "\(label) attempt \(attempt) expected ETIMEDOUT, got \(err.code)")
                }
                #expect(!store.hasFailed, "\(label) tripped death latch prematurely on timeout #\(attempt)")
                daemon.releaseHeldReply()
            }

            // 3rd consecutive XPC timeout must trip timeoutsBeforeDead (3) -> EIO and hasFailed == true.
            daemon.holdNextReply = true
            do {
                try op(store, 3)
                Issue.record("\(label) attempt 3 unexpectedly succeeded")
            } catch let err as POSIXError {
                #expect(err.code == .EIO, "\(label) attempt 3 expected EIO, got \(err.code)")
            }
            #expect(store.hasFailed, "\(label) did not trip death latch on 3rd consecutive timeout")
            daemon.releaseHeldReply()
        }

        try verifyThreeTimeouts(label: "sync-read") { store, attempt in
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = try buf.withUnsafeMutableBytes { raw in
                try store.read(into: raw, at: UInt64((attempt - 1) * 4096), length: 4096)
            }
        }

        try verifyThreeTimeouts(label: "sync-write") { store, attempt in
            _ = try store.write(Data(repeating: UInt8(attempt), count: 4096), at: UInt64((attempt - 1) * 4096))
        }

        try verifyThreeTimeouts(label: "sync-flush") { store, _ in
            try store.flush()
        }
    }
}
