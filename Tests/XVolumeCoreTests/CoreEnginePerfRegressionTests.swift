import Foundation
import os
import Testing
@testable import XVolumeCore

@Suite("XVolumeCore Round 2 Performance & Regression Suite", .serialized)
struct CoreEnginePerfRegressionTests {

    private static func elapsedSeconds(_ start: UInt64, _ end: UInt64) -> Double {
        Double(end &- start) / 1_000_000_000.0
    }

    private static func fmt(_ v: Double, decimals: Int = 2) -> String {
        String(format: "%.\(decimals)f", v)
    }

    // MARK: - 1. LRUOrder

    @Test("LRUOrder hot-path touch and eviction churn throughput & correctness")
    func lruOrderHotPathBench() {
        var order = LRUOrder<UInt64>()
        let workingSet = 4096
        for k in 0 ..< UInt64(workingSet) {
            order.touch(k)
        }
        #expect(order.count == workingSet)
        #expect(order.oldest == 0)
        #expect(order.newest == UInt64(workingSet - 1))

        // Verify walking newer(than:) matches exact recency order on a small sample.
        #expect(order.newer(than: 0) == 1)
        #expect(order.newer(than: UInt64(workingSet - 1)) == nil)

        // Warmup
        for i in 0 ..< 4096 {
            order.touch(UInt64((i * 37) % workingSet))
        }

        let ops = 200_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        var nextKey = UInt64(workingSet)
        var liveKeys = Array(0 ..< UInt64(workingSet))
        var keyPos: [UInt64: Int] = Dictionary(uniqueKeysWithValues: liveKeys.enumerated().map { ($0.element, $0.offset) })
        for i in 0 ..< ops {
            if (i & 7) == 0 {
                // 12.5% churn: evict oldest and insert new key
                if let cold = order.oldest {
                    order.remove(cold)
                    if let pos = keyPos.removeValue(forKey: cold) {
                        liveKeys[pos] = nextKey
                        keyPos[nextKey] = pos
                    }
                }
                order.touch(nextKey)
                nextKey &+= 1
            } else {
                // 87.5% touch existing keys (including occasional MRU re-touches)
                let key = (i & 3) == 1
                    ? (order.newest ?? 0)
                    : liveKeys[(i * 131) & (workingSet - 1)]
                order.touch(key)
            }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let sec = Self.elapsedSeconds(t0, t1)
        let nsPerOp = Double(t1 &- t0) / Double(ops)
        let mops = Double(ops) / sec / 1_000_000.0

        #expect(order.count == workingSet)
        #expect(order.oldest != nil)
        #expect(order.newest != nil)
        print("[CoreEngineBench] LRUOrder (200k touch+churn, 4096 keys): \(Self.fmt(nsPerOp, decimals: 1)) ns/op (\(Self.fmt(mops)) Mops/s)")
    }

    // MARK: - 2. ReadAroundController

    @Test("ReadAroundController observe + advance hot-path throughput & correctness")
    func readAroundControllerHotPathBench() {
        let sector = 4096
        let chunk = 256 << 10
        var controller = ReadAroundController(sectorBytes: sector, chunkBytes: chunk, ghostChunks: 128)!

        // Warmup
        for i in 0 ..< 1000 {
            controller.observe(offset: UInt64((i % 64) * chunk + (i % 64) * sector), length: sector)
        }

        let ops = 200_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< ops {
            if (i & 255) == 0 {
                controller.advance(sinceLastReadNanos: 50_000_000)
            }
            if (i & 15) == 0 {
                // Cross-chunk 8 KiB read
                let boundary = UInt64(((i & 127) + 1) * chunk)
                controller.observe(offset: boundary - UInt64(sector), length: 2 * sector)
            } else {
                // Single-chunk 4 KiB scattered read
                let c = (i * 7) & 255
                let s = (i * 13) & 63
                controller.observe(offset: UInt64(c * chunk + s * sector), length: sector)
            }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let sec = Self.elapsedSeconds(t0, t1)
        let nsPerOp = Double(t1 &- t0) / Double(ops)
        let mops = Double(ops) / sec / 1_000_000.0

        #expect(controller.unitBytes >= sector && controller.unitBytes <= chunk)
        print("[CoreEngineBench] ReadAroundController.observe (200k): \(Self.fmt(nsPerOp, decimals: 1)) ns/op (\(Self.fmt(mops)) Mops/s)")
    }

    // MARK: - 3. PrefetchChunkCache

    @Test("PrefetchChunkCache ready hit, full-chunk hit, write-through patch, and miss churn benchmarks")
    func prefetchChunkCacheHotPathsBench() throws {
        let chunk = 256 << 10
        let sector = 4096
        let capacity = UInt64(128 * chunk) // 32 MiB
        let chunkTemplate = Data((0 ..< chunk).map { UInt8($0 & 0xFF) })

        // 3A. Ready 4 KiB hit throughput with ReadAroundController active
        let cacheHit = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: capacity,
            maxCachedBytes: 32 << 20,
            policy: ReadaheadPolicy(budgetBytes: 4 << 20, maxSlots: 16, minStreamBytes: 1 << 20, chunkBytes: chunk),
            timeout: 5,
            adaptiveDepth: true,
            sectorBytes: sector,
            fetchSync: { _, len in len == chunk ? chunkTemplate : Data(chunkTemplate.prefix(len)) },
            fetchAsync: { _, len, done in done(len == chunk ? chunkTemplate : Data(chunkTemplate.prefix(len))) }
        )
        // Populate 64 whole chunks (16 MiB)
        for c in 0 ..< 64 {
            _ = try cacheHit.read(offset: UInt64(c * chunk), length: sector)
        }

        let smallHitOps = 50_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        var checksum: UInt64 = 0
        for i in 0 ..< smallHitOps {
            let c = (i * 7) & 63
            let s = (i * 13) & 63
            let data = try cacheHit.read(offset: UInt64(c * chunk + s * sector), length: sector)
            checksum &+= UInt64(data[data.startIndex])
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let hitNs = Double(t1 &- t0) / Double(smallHitOps)
        let hitIOPS = Double(smallHitOps) / Self.elapsedSeconds(t0, t1)
        #expect(cacheHit.stats.hits >= smallHitOps)
        #expect(checksum == 0) // Every 4 KiB sector starts at offset % 256 == 0 -> byte 0

        // 3B. Full-chunk 256 KiB sequential ready hit throughput
        let fullHitOps = 10_000
        let t2 = DispatchTime.now().uptimeNanoseconds
        var fullBytes = 0
        for i in 0 ..< fullHitOps {
            let c = i & 63
            let data = try cacheHit.read(offset: UInt64(c * chunk), length: chunk)
            fullBytes &+= data.count
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        let fullSec = Self.elapsedSeconds(t2, t3)
        let fullMBps = (Double(fullBytes) / (1024.0 * 1024.0)) / fullSec
        let fullNs = Double(t3 &- t2) / Double(fullHitOps)
        #expect(fullBytes == fullHitOps * chunk)

        // 3C. Write-through didWrite patching (4 KiB writes into cached 256 KiB chunks)
        let patchOps = 10_000
        let patchPayload = Data(repeating: 0x5A, count: sector)
        let t4 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< patchOps {
            let c = i & 31
            let s = (i >> 5) & 63
            let off = UInt64(c * chunk + s * sector)
            cacheHit.willWrite(offset: off, length: sector)
            cacheHit.didWrite(patchPayload, at: off)
        }
        let t5 = DispatchTime.now().uptimeNanoseconds
        let patchNs = Double(t5 &- t4) / Double(patchOps)
        let patchIOPS = Double(patchOps) / Self.elapsedSeconds(t4, t5)
        // Verify patched bytes actually landed
        let patchedRead = try cacheHit.read(offset: 0, length: sector)
        #expect(patchedRead == patchPayload)

        // 3D. 4 KiB miss + LRU eviction churn
        let sectorTemplate = Data(repeating: 0x3C, count: sector)
        let cacheChurn = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: UInt64(4096 * chunk),
            maxCachedBytes: 512 << 10, // 128 x 4 KiB entries before eviction
            policy: ReadaheadPolicy(budgetBytes: 2 << 20, maxSlots: 8, minStreamBytes: .max, chunkBytes: chunk),
            timeout: 5,
            sectorBytes: sector,
            readAroundStartBytes: sector,
            clock: { 1 },
            fetchSync: { _, len in len == sector ? sectorTemplate : Data(repeating: 0x3C, count: len) },
            fetchAsync: { _, len, done in done(Data(repeating: 0x3C, count: len)) }
        )
        let churnOps = 20_000
        let t6 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< churnOps {
            let off = UInt64((i % 2048) * chunk + ((i * 7) & 63) * sector)
            let d = try cacheChurn.read(offset: off, length: sector)
            #expect(d.count == sector)
        }
        let t7 = DispatchTime.now().uptimeNanoseconds
        let churnNs = Double(t7 &- t6) / Double(churnOps)
        let churnIOPS = Double(churnOps) / Self.elapsedSeconds(t6, t7)

        print("[CoreEngineBench] PrefetchChunkCache 4KiB ready hit (50k): \(Self.fmt(hitNs, decimals: 1)) ns/op (\(Self.fmt(hitIOPS, decimals: 0)) IOPS)")
        print("[CoreEngineBench] PrefetchChunkCache 256KiB full-chunk hit (10k): \(Self.fmt(fullNs, decimals: 1)) ns/op (\(Self.fmt(fullMBps, decimals: 1)) MiB/s)")
        print("[CoreEngineBench] PrefetchChunkCache 4KiB didWrite patch (10k): \(Self.fmt(patchNs, decimals: 1)) ns/op (\(Self.fmt(patchIOPS, decimals: 0)) IOPS)")
        print("[CoreEngineBench] PrefetchChunkCache 4KiB miss+evict churn (20k): \(Self.fmt(churnNs, decimals: 1)) ns/op (\(Self.fmt(churnIOPS, decimals: 0)) IOPS)")
    }

    // MARK: - 4. GenerationScopedReadCache

    @Test("GenerationScopedReadCache 4 KiB hit, 64 KiB cold miss, and 64 KiB populate+hit benchmarks")
    func generationScopedReadCacheHotPathsBench() {
        let blockSize = 4096
        let cache = GenerationScopedReadCache(
            deviceIdentity: "bench-lun",
            initialGeneration: 1,
            blockSize: blockSize,
            maxCachedBytes: 8 * 1024 * 1024
        )
        // Populate 1024 blocks (4 MiB)
        let multiBlock = Data((0 ..< (16 * blockSize)).map { UInt8($0 & 0xFF) })
        for i in 0 ..< 64 {
            cache.populate(offset: UInt64(i * 16 * blockSize), data: multiBlock, generation: 1)
        }
        #expect(cache.cachedBlockCount == 1024)

        // 4A. Single-block 4 KiB hit
        let hitOps = 100_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        var hitCount = 0
        for i in 0 ..< hitOps {
            let blk = UInt64((i * 17) & 1023)
            if let d = cache.lookup(offset: blk * UInt64(blockSize), length: blockSize, generation: 1), d.count == blockSize {
                hitCount += 1
            }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        #expect(hitCount == hitOps)
        let hitNs = Double(t1 &- t0) / Double(hitOps)

        // 4B. Multi-block 64 KiB cold miss
        let missOps = 50_000
        let t2 = DispatchTime.now().uptimeNanoseconds
        var missCount = 0
        for i in 0 ..< missOps {
            let off = UInt64((10_000 + (i & 1023)) * blockSize)
            if cache.lookup(offset: off, length: 16 * blockSize, generation: 1) == nil {
                missCount += 1
            }
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        #expect(missCount == missOps)
        let missNs = Double(t3 &- t2) / Double(missOps)

        // 4C. Multi-block 64 KiB hit + populate
        let multiOps = 20_000
        let t4 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< multiOps {
            let off = UInt64(((i & 63) * 16) * blockSize)
            if (i & 3) == 0 {
                cache.populate(offset: off, data: multiBlock, generation: 1)
            } else {
                let d = cache.lookup(offset: off, length: 16 * blockSize, generation: 1)
                #expect(d?.count == 16 * blockSize)
            }
        }
        let t5 = DispatchTime.now().uptimeNanoseconds
        let multiNs = Double(t5 &- t4) / Double(multiOps)

        print("[CoreEngineBench] GenerationScopedReadCache 4KiB hit (100k): \(Self.fmt(hitNs, decimals: 1)) ns/op")
        print("[CoreEngineBench] GenerationScopedReadCache 64KiB miss (50k): \(Self.fmt(missNs, decimals: 1)) ns/op")
        print("[CoreEngineBench] GenerationScopedReadCache 64KiB hit+populate (20k): \(Self.fmt(multiNs, decimals: 1)) ns/op")
    }

    // MARK: - 5. IOScheduler

    @Test("IOScheduler permuted & ascending write coalescing and QD=8 concurrent throughput benchmarks")
    func ioSchedulerCoalescingAndThroughputBench() async throws {
        // 5A. Permuted contiguous write coalescing: 128 x 4 KiB queued writes per round
        let scheduler = IOScheduler(
            maxInFlightCommands: 1,
            maxInFlightReadCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 1024 * 1024,
            blockSize: 4096
        )
        let rounds = 15
        let batchSize = 128
        let payloads = (0 ..< batchSize).map { Data(repeating: UInt8($0 & 0xFF), count: 4096) }
        // Permuted arrival order covering LBAs 0..<128
        let permOrder = (0 ..< batchSize).map { ($0 * 37) % batchSize }
        let mergedSizes = OSAllocatedUnfairLock(initialState: [Int]())

        let t0 = DispatchTime.now().uptimeNanoseconds
        for round in 0 ..< rounds {
            let gate = OSAllocatedUnfairLock(initialState: false)
            let blockerEntered = OSAllocatedUnfairLock(initialState: false)
            let blocker = Task {
                try await scheduler.scheduleWrite(lba: 10_000 + UInt64(round), data: payloads[0], fua: true) { _, _, _ in
                    blockerEntered.withLock { $0 = true }
                    while !gate.withLock({ $0 }) {
                        await Task.yield()
                    }
                }
            }
            while !blockerEntered.withLock({ $0 }) {
                await Task.yield()
            }

            let order = (round & 1) == 0 ? permOrder : Array(0 ..< batchSize)
            var tasks: [Task<Void, any Error>] = []
            tasks.reserveCapacity(batchSize)
            for idx in order {
                let lba = UInt64(idx)
                let data = payloads[idx]
                tasks.append(Task {
                    try await scheduler.scheduleWrite(lba: lba, data: data, fua: true) { startLBA, merged, _ in
                        mergedSizes.withLock { $0.append(merged.count) }
                        // Verify first and last block tags when fully coalesced
                        if merged.count == batchSize * 4096 && startLBA == 0 {
                            precondition(merged[0] == 0 && merged[(batchSize - 1) * 4096] == UInt8((batchSize - 1) & 0xFF))
                        }
                    }
                })
            }
            while await scheduler.queuedEntryCount < batchSize {
                await Task.yield()
            }
            gate.withLock { $0 = true }
            try await blocker.value
            for t in tasks { try await t.value }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let coalTotalOps = rounds * batchSize
        let coalSec = Self.elapsedSeconds(t0, t1)
        let coalUsPerBatch = Double(t1 &- t0) / Double(rounds) / 1000.0
        let allMerged = mergedSizes.withLock { $0 }
        #expect(allMerged.count == rounds)
        #expect(allMerged.allSatisfy { $0 == batchSize * 4096 })

        // 5B. Steady-state QD=8 concurrent 4 KiB read/write throughput
        let rwScheduler = IOScheduler(
            maxInFlightCommands: 8,
            maxInFlightReadCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 256 * 1024,
            blockSize: 4096
        )
        let qd = 8
        let opsPerWorker = 500
        let totalOps = qd * opsPerWorker
        let blockBuf = Data(repeating: 0x42, count: 4096)

        let t2 = DispatchTime.now().uptimeNanoseconds
        try await withThrowingTaskGroup(of: Void.self) { group in
            for w in 0 ..< qd {
                group.addTask {
                    for i in 0 ..< opsPerWorker {
                        let lba = UInt64(w * 1024 + (i & 255))
                        if (i & 1) == 0 {
                            let d = try await rwScheduler.scheduleRead(lba: lba, blocks: 1) { _, _ in blockBuf }
                            precondition(d.count == 4096)
                        } else {
                            try await rwScheduler.scheduleWrite(lba: lba, data: blockBuf, fua: true) { _, _, _ in }
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        let rwSec = Self.elapsedSeconds(t2, t3)
        let rwIOPS = Double(totalOps) / rwSec

        print("[CoreEngineBench] IOScheduler 128x4KiB coalescing (15 rounds = \(coalTotalOps) writes): \(Self.fmt(coalUsPerBatch, decimals: 1)) us/batch (\(Self.fmt(Double(coalTotalOps) / coalSec, decimals: 0)) writes/s)")
        print("[CoreEngineBench] IOScheduler QD=8 4KiB R/W (\(totalOps) ops): \(Self.fmt(rwIOPS, decimals: 0)) IOPS (\(Self.fmt(Double(t3 &- t2) / Double(totalOps) / 1000.0, decimals: 2)) us/op)")
    }

    // MARK: - 6. BlockStorageEngine

    private final class FastLockBackend: BlockDeviceBackend, @unchecked Sendable {
        let blockSize: Int
        let blockCount: UInt64
        private let template: Data

        init(blockSize: Int = 4096, blockCount: UInt64 = 16_384) {
            self.blockSize = blockSize
            self.blockCount = blockCount
            self.template = Data(repeating: 0x7E, count: blockSize)
        }

        var connectionGeneration: UInt64 {
            get async { 1 }
        }

        func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
            (blockSize, blockCount)
        }

        func writeCacheEnabled() async throws -> Bool? { true }

        func read(offset: UInt64, length: Int) async throws -> Data {
            length == blockSize ? template : Data(repeating: 0x7E, count: length)
        }

        func write(offset: UInt64, data: Data) async throws {}
        func flush() async throws {}
    }

    @Test("BlockStorageEngine cached read, uncached QD=8, and per-op timeout throughput benchmarks")
    func blockStorageEngineHotPathsBench() async throws {
        let backend = FastLockBackend()

        // 6A. Cached 4 KiB read throughput
        let cachedEngine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "bench-cached",
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 8,
                maxInFlightReadRequests: 8,
                enableReadCache: true,
                maxReadCacheBytes: 4 * 1024 * 1024
            )
        )
        _ = try await cachedEngine.readCapacity()
        for b in 0 ..< 64 {
            _ = try await cachedEngine.read(offset: UInt64(b * 4096), length: 4096)
        }
        let cachedOps = 5_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< cachedOps {
            let d = try await cachedEngine.read(offset: UInt64((i & 63) * 4096), length: 4096)
            #expect(d.count == 4096)
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let cachedIOPS = Double(cachedOps) / Self.elapsedSeconds(t0, t1)

        // 6B. Uncached QD=8 4 KiB R/W (timeout == nil)
        let directEngine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "bench-direct",
            config: BlockStorageEngineConfig(
                maxInFlightRequests: 8,
                maxInFlightReadRequests: 8,
                enableReadCache: false
            )
        )
        _ = try await directEngine.readCapacity()
        let qd = 8
        let opsPerWorker = 500
        let totalOps = qd * opsPerWorker
        let writeBuf = Data(repeating: 0xAB, count: 4096)

        let t2 = DispatchTime.now().uptimeNanoseconds
        try await withThrowingTaskGroup(of: Void.self) { group in
            for w in 0 ..< qd {
                group.addTask {
                    for i in 0 ..< opsPerWorker {
                        let off = UInt64((w * 512 + (i & 255)) * 4096)
                        if (i & 1) == 0 {
                            let (d, _) = try await directEngine.readTraced(offset: off, length: 4096)
                            precondition(d.count == 4096)
                        } else {
                            _ = try await directEngine.writeTraced(offset: off, data: writeBuf)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        let directIOPS = Double(totalOps) / Self.elapsedSeconds(t2, t3)

        // 6C. Uncached QD=8 4 KiB R/W WITH per-op timeout (.seconds(5))
        let timedOpts = IOPersistenceOptions(forceUnitAccess: true, timeout: .seconds(5))
        let t4 = DispatchTime.now().uptimeNanoseconds
        try await withThrowingTaskGroup(of: Void.self) { group in
            for w in 0 ..< qd {
                group.addTask {
                    for i in 0 ..< opsPerWorker {
                        let off = UInt64((w * 512 + (i & 255)) * 4096)
                        if (i & 1) == 0 {
                            let (d, _) = try await directEngine.readTraced(offset: off, length: 4096, options: timedOpts)
                            precondition(d.count == 4096)
                        } else {
                            _ = try await directEngine.writeTraced(offset: off, data: writeBuf, options: timedOpts)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let t5 = DispatchTime.now().uptimeNanoseconds
        let timedIOPS = Double(totalOps) / Self.elapsedSeconds(t4, t5)

        #expect(await directEngine.inFlightRequestCount == 0)
        #expect(await directEngine.queuedRequestCount == 0)
        #expect(await directEngine.bufferedByteCount == 0)

        print("[CoreEngineBench] BlockStorageEngine 4KiB cached read (5k): \(Self.fmt(cachedIOPS, decimals: 0)) IOPS (\(Self.fmt(Double(t1 &- t0) / Double(cachedOps) / 1000.0, decimals: 2)) us/op)")
        print("[CoreEngineBench] BlockStorageEngine QD=8 4KiB R/W no-timeout (4k): \(Self.fmt(directIOPS, decimals: 0)) IOPS (\(Self.fmt(Double(t3 &- t2) / Double(totalOps) / 1000.0, decimals: 2)) us/op)")
        print("[CoreEngineBench] BlockStorageEngine QD=8 4KiB R/W w/timeout (4k): \(Self.fmt(timedIOPS, decimals: 0)) IOPS (\(Self.fmt(Double(t5 &- t4) / Double(totalOps) / 1000.0, decimals: 2)) us/op)")
    }

    // MARK: - 7. SharedDeadlineWatchdog & withDeadline

    @Test("SharedDeadlineWatchdog register/unregister throughput, accuracy, and withDeadline benchmark")
    func deadlineWatchdogAndWithDeadlineBench() async throws {
        // 7A. Correctness: earlier-deadline preemption + unregister suppression
        let wd = SharedDeadlineWatchdog()
        let fired = OSAllocatedUnfairLock(initialState: [String]())

        let slowID = wd.register(timeout: .seconds(5)) {
            fired.withLock { $0.append("slow") }
        }
        let cancelledID = wd.register(timeout: .milliseconds(25)) {
            fired.withLock { $0.append("cancelled") }
        }
        wd.unregister(cancelledID)

        let fastStart = ContinuousClock.now
        let fastDone = OSAllocatedUnfairLock(initialState: false)
        _ = wd.register(timeout: .milliseconds(30)) {
            fired.withLock { $0.append("fast") }
            fastDone.withLock { $0 = true }
        }
        let waitLimit = ContinuousClock.now.advanced(by: .seconds(2))
        while !fastDone.withLock({ $0 }) && ContinuousClock.now < waitLimit {
            try await Task.sleep(for: .milliseconds(2))
        }
        let fastElapsed = fastStart.duration(to: ContinuousClock.now)
        wd.unregister(slowID)
        #expect(fastDone.withLock { $0 } == true)
        #expect(fastElapsed >= .milliseconds(20) && fastElapsed < .seconds(1))
        #expect(fired.withLock { $0 } == ["fast"])

        // 7B. QD=1 register/unregister microbench (100,000 cycles)
        let qd1Ops = 100_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0 ..< qd1Ops {
            let id = wd.register(timeout: .seconds(30)) {}
            wd.unregister(id)
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let qd1Ns = Double(t1 &- t0) / Double(qd1Ops)

        // 7C. QD=32 sliding window with varying deadlines (100,000 cycles)
        let qd32Ops = 100_000
        var activeIDs = [UInt64](repeating: 0, count: 32)
        for i in 0 ..< 32 {
            activeIDs[i] = wd.register(timeout: .seconds(30)) {}
        }
        let t2 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< qd32Ops {
            let slot = i & 31
            wd.unregister(activeIDs[slot])
            // Vary between 20s and 30s to exercise min-heap ordering
            let timeoutSec = 20 + ((i * 7) & 15)
            activeIDs[slot] = wd.register(timeout: .seconds(timeoutSec)) {}
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        for id in activeIDs { wd.unregister(id) }
        wd.shutdown()
        let qd32Ns = Double(t3 &- t2) / Double(qd32Ops)

        // 7D. withDeadline happy-path throughput (5,000 calls)
        let wdOps = 5_000
        let t4 = DispatchTime.now().uptimeNanoseconds
        var sum = 0
        for i in 0 ..< wdOps {
            sum &+= try await withDeadline(.seconds(5)) { i }
        }
        let t5 = DispatchTime.now().uptimeNanoseconds
        #expect(sum == wdOps * (wdOps - 1) / 2)
        let withDeadlineUs = Double(t5 &- t4) / Double(wdOps) / 1000.0

        print("[CoreEngineBench] SharedDeadlineWatchdog QD=1 reg+unreg (100k): \(Self.fmt(qd1Ns, decimals: 1)) ns/op")
        print("[CoreEngineBench] SharedDeadlineWatchdog QD=32 mixed reg+unreg (100k): \(Self.fmt(qd32Ns, decimals: 1)) ns/op")
        print("[CoreEngineBench] withDeadline happy-path (5k): \(Self.fmt(withDeadlineUs, decimals: 2)) us/op (\(Self.fmt(Double(wdOps) / Self.elapsedSeconds(t4, t5), decimals: 0)) ops/s)")
    }

    // MARK: - 8. BlockAligner & Endian

    @Test("BlockAligner.plan and Data big-endian codec hot-path benchmarks")
    func blockAlignerAndEndianBench() {
        let aligner = BlockAligner(blockSize: 4096, capacity: 42_949_672_960)
        let planOps = 1_000_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        var acc: UInt64 = 0
        for i in 0 ..< planOps {
            let off = UInt64(i) &* 513
            if let p = aligner.plan(offset: off, length: 4096) {
                acc &+= p.alignedOffset &+ UInt64(p.alignedLength)
            }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        #expect(acc != 0)
        let alignNs = Double(t1 &- t0) / Double(planOps)

        // Endian round-trip on a sliced Data (verifying non-zero startIndex too)
        let backing = Data(count: 64)
        var slice = backing[8 ..< 56]
        let endianOps = 500_000
        let t2 = DispatchTime.now().uptimeNanoseconds
        var eAcc: UInt64 = 0
        for i in 0 ..< endianOps {
            let v64 = UInt64(i) &* 0x0102_0304_0506_0708
            let v32 = UInt32(truncatingIfNeeded: i &* 0x1122_3344)
            let v24 = UInt32(i & 0xFF_FFFF)
            let v16 = UInt16(truncatingIfNeeded: i)
            slice.setBE64(v64, 0)
            slice.setBE32(v32, 8)
            slice.setBE24(v24, 12)
            slice.setBE16(v16, 16)
            // Odd unaligned offsets too (must be UBSan-safe)
            slice.setBE64(v64, 19)
            slice.setBE32(v32, 27)
            eAcc &+= slice.beU64(0) ^ UInt64(slice.beU32(8)) ^ UInt64(slice.beU24(12)) ^ UInt64(slice.beU16(16)) ^ slice.beU64(19) ^ UInt64(slice.beU32(27))
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        #expect(slice.beU64(0) == slice.beU64(19))
        #expect(slice.beU32(8) == slice.beU32(27))
        #expect(eAcc != 0 || endianOps == 0)
        let endianNs = Double(t3 &- t2) / Double(endianOps)

        print("[CoreEngineBench] BlockAligner.plan (1M): \(Self.fmt(alignNs, decimals: 1)) ns/op")
        print("[CoreEngineBench] Data BE codec 64/32/24/16 + unaligned (500k): \(Self.fmt(endianNs, decimals: 1)) ns/op")
    }

    // MARK: - 9. Round 2 Fast-Path Safety & Edge-Case Regression Tests

    @Test("PrefetchChunkCache zero-copy full-chunk CoW isolation across in-place didWrite patching")
    func prefetchChunkCacheZeroCopyCoWIsolation() throws {
        let chunk = 64 << 10
        let initial = Data(repeating: 0x11, count: chunk)
        let cache = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: UInt64(4 * chunk),
            maxCachedBytes: 4 * chunk,
            policy: ReadaheadPolicy(budgetBytes: chunk, maxSlots: 4, minStreamBytes: .max, chunkBytes: chunk),
            timeout: 5,
            fetchSync: { _, len in Data(repeating: 0x11, count: len) },
            fetchAsync: { _, len, done in done(Data(repeating: 0x11, count: len)) }
        )
        // Populate via miss and obtain zero-copy full-chunk snapshot
        let snap1 = try cache.read(offset: 0, length: chunk)
        let snap2 = try cache.read(offset: 0, length: chunk)
        #expect(snap1 == initial)
        #expect(snap2 == initial)

        // Patch chunk 0 in-place while snap1/snap2 are still live: CoW MUST clone before mutating
        let patch = Data(repeating: 0xEE, count: 4096)
        cache.willWrite(offset: 4096, length: 4096)
        cache.didWrite(patch, at: 4096)

        // Pre-write snapshots must remain 100% untouched
        #expect(snap1 == initial)
        #expect(snap2 == initial)

        // New read must observe the patched bytes
        let after = try cache.read(offset: 0, length: chunk)
        #expect(after[0 ..< 4096] == Data(repeating: 0x11, count: 4096))
        #expect(after[4096 ..< 8192] == patch)
        #expect(after[8192 ..< chunk] == Data(repeating: 0x11, count: chunk - 8192))
    }

    @Test("GenerationScopedReadCache CoW safety, zero-mutation partial miss, and oversized populate")
    func generationScopedReadCacheEdgeCases() {
        let bs = 4096
        let cache = GenerationScopedReadCache(
            deviceIdentity: "edge-lun",
            initialGeneration: 1,
            blockSize: bs,
            maxCachedBytes: 3 * bs
        )
        // Populate blocks 0, 1, 2 (order: oldest 0 -> 1 -> 2 newest)
        cache.populate(offset: 0, data: Data(repeating: 0xA0, count: bs), generation: 1)
        cache.populate(offset: UInt64(bs), data: Data(repeating: 0xA1, count: bs), generation: 1)
        cache.populate(offset: UInt64(2 * bs), data: Data(repeating: 0xA2, count: bs), generation: 1)

        // Zero-copy single-block lookup: mutating returned Data must not mutate cached copy
        var copy = cache.lookup(offset: 0, length: bs, generation: 1)!
        copy[0] = 0xFF
        let fresh = cache.lookup(offset: 0, length: bs, generation: 1)!
        #expect(fresh[0] == 0xA0)
        // Recency is now: oldest 1 -> 2 -> 0 newest.

        // Partial multi-block miss covering [1, 2, 3] (block 3 absent) must return nil
        // AND must NOT bump block 1's recency!
        #expect(cache.lookup(offset: UInt64(bs), length: 3 * bs, generation: 1) == nil)
        // Inserting block 4 must evict block 1 (still oldest), keeping 2 and 0.
        cache.populate(offset: UInt64(4 * bs), data: Data(repeating: 0xA4, count: bs), generation: 1)
        #expect(cache.lookup(offset: UInt64(bs), length: bs, generation: 1) == nil)
        #expect(cache.lookup(offset: UInt64(2 * bs), length: bs, generation: 1)?[0] == 0xA2)
        #expect(cache.lookup(offset: 0, length: bs, generation: 1)?[0] == 0xA0)

        // Oversized populate (5 blocks into 3-block cache) must retain the last 3 blocks (12, 13, 14).
        var big = Data(capacity: 5 * bs)
        for i in 0 ..< 5 { big.append(Data(repeating: UInt8(0xB0 + i), count: bs)) }
        cache.populate(offset: UInt64(10 * bs), data: big, generation: 1)
        #expect(cache.cachedBlockCount == 3)
        #expect(cache.lookup(offset: UInt64(10 * bs), length: bs, generation: 1) == nil)
        #expect(cache.lookup(offset: UInt64(11 * bs), length: bs, generation: 1) == nil)
        #expect(cache.lookup(offset: UInt64(12 * bs), length: bs, generation: 1)?[0] == 0xB2)
        #expect(cache.lookup(offset: UInt64(13 * bs), length: bs, generation: 1)?[0] == 0xB3)
        #expect(cache.lookup(offset: UInt64(14 * bs), length: bs, generation: 1)?[0] == 0xB4)
    }

    @Test("IOScheduler O(Q) coalescing preserves duplicate-LBA order, FUA boundaries, and intervening reads")
    func ioSchedulerCoalescingSafetyEdgeCases() async throws {
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let disk = OSAllocatedUnfairLock(initialState: [UInt64: UInt8]())
        let invalidations = OSAllocatedUnfairLock(initialState: [(UInt64, Int)]())

        let scheduler = IOScheduler(
            maxInFlightCommands: 1,
            maxInFlightReadCommands: 8,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxCoalesceBytes: 256 * 1024,
            blockSize: 4096,
            invalidateCache: { off, len in invalidations.withLock { $0.append((off, len)) } }
        )

        // 1. Direct fast-path write failure must still invoke invalidateCache
        await #expect(throws: BlockDeviceError.notReady) {
            try await scheduler.scheduleWrite(lba: 5, data: Data(repeating: 0x99, count: 4096), fua: true) { _, _, _ in
                throw BlockDeviceError.notReady
            }
        }
        #expect(invalidations.withLock { $0.count == 1 && $0[0].0 == 5 * 4096 && $0[0].1 == 4096 })

        // 2. Hold write slot, enqueue:
        //    W(LBA 0, 0x11, fua:true), W(LBA 0, 0x22, fua:true) [duplicate!],
        //    W(LBA 1, 0x33, fua:false) [FUA mismatch!],
        //    W(LBA 1, 0x44, fua:true) [conflicts with earlier LBA 1 fua:false!],
        //    R(LBA 2), W(LBA 2, 0x55, fua:true) [conflicts with earlier R(LBA 2)!]
        disk.withLock { $0[2] = 0xAA }
        let gate = OSAllocatedUnfairLock(initialState: false)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let blocker = Task {
            try await scheduler.scheduleWrite(lba: 99, data: Data(repeating: 0xFF, count: 4096), fua: true) { _, _, _ in
                entered.withLock { $0 = true }
                while !gate.withLock({ $0 }) { await Task.yield() }
            }
        }
        while !entered.withLock({ $0 }) { await Task.yield() }

        @Sendable func doWrite(_ lba: UInt64, _ data: Data, _ fua: Bool) {
            let blocks = data.count / 4096
            log.withLock { $0.append("W:\(lba):\(blocks):fua=\(fua)") }
            disk.withLock { d in
                for i in 0 ..< blocks {
                    d[lba + UInt64(i)] = data[data.startIndex + i * 4096]
                }
            }
        }

        let t1 = Task { try await scheduler.scheduleWrite(lba: 0, data: Data(repeating: 0x11, count: 4096), fua: true) { l, d, f in doWrite(l, d, f) } }
        while await scheduler.queuedEntryCount < 1 { await Task.yield() }
        let t2 = Task { try await scheduler.scheduleWrite(lba: 0, data: Data(repeating: 0x22, count: 4096), fua: true) { l, d, f in doWrite(l, d, f) } }
        while await scheduler.queuedEntryCount < 2 { await Task.yield() }
        let t3 = Task { try await scheduler.scheduleWrite(lba: 1, data: Data(repeating: 0x33, count: 4096), fua: false) { l, d, f in doWrite(l, d, f) } }
        while await scheduler.queuedEntryCount < 3 { await Task.yield() }
        let t4 = Task { try await scheduler.scheduleWrite(lba: 1, data: Data(repeating: 0x44, count: 4096), fua: true) { l, d, f in doWrite(l, d, f) } }
        while await scheduler.queuedEntryCount < 4 { await Task.yield() }
        let tRead = Task { () -> UInt8 in
            let d = try await scheduler.scheduleRead(lba: 2, blocks: 1) { lba, _ in
                let b = disk.withLock { $0[lba] ?? 0 }
                log.withLock { $0.append("R:\(lba):\(b)") }
                return Data(repeating: b, count: 4096)
            }
            return d[0]
        }
        // Disjoint read at LBA 2 can admit immediately while write slot is busy!
        let readVal = try await tRead.value
        #expect(readVal == 0xAA)

        let t5 = Task { try await scheduler.scheduleWrite(lba: 2, data: Data(repeating: 0x55, count: 4096), fua: true) { l, d, f in doWrite(l, d, f) } }
        while await scheduler.queuedEntryCount < 5 { await Task.yield() }

        gate.withLock { $0 = true }
        try await blocker.value
        try await t1.value
        try await t2.value
        try await t3.value
        try await t4.value
        try await t5.value

        // Final disk state MUST reflect exact arrival order: LBA 0 == 0x22, LBA 1 == 0x44, LBA 2 == 0x55
        let finalDisk = disk.withLock { $0 }
        #expect(finalDisk[0] == 0x22)
        #expect(finalDisk[1] == 0x44)
        #expect(finalDisk[2] == 0x55)
        // None of the FUA-mismatched or duplicate writes may have merged illegally
        let events = log.withLock { $0 }
        #expect(!events.contains("W:0:2:fua=true"))
    }

    @Test("SharedDeadlineWatchdog handles zero/negative timeout, double unregister, re-entrant callback, and clean deinit")
    func sharedDeadlineWatchdogEdgeCases() async throws {
        let wd = SharedDeadlineWatchdog()
        wd.unregister(0)

        // Zero and negative timeouts fire promptly without deadlocking, and callback can re-enter register/unregister
        let reentrantFired = OSAllocatedUnfairLock(initialState: false)
        let zeroID = wd.register(timeout: .zero) {
            let nested = wd.register(timeout: .seconds(10)) {}
            wd.unregister(nested)
            wd.unregister(nested) // double unregister is a safe no-op
            reentrantFired.withLock { $0 = true }
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !reentrantFired.withLock({ $0 }) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(reentrantFired.withLock { $0 } == true)
        wd.unregister(zeroID) // unregistering an already-fired ID is a safe no-op

        // Dropping a watchdog cancels armed timers immediately in deinit
        let orphanFired = OSAllocatedUnfairLock(initialState: false)
        do {
            let ephemeral = SharedDeadlineWatchdog()
            _ = ephemeral.register(timeout: .milliseconds(30)) {
                orphanFired.withLock { $0 = true }
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(orphanFired.withLock { $0 } == false)
        wd.shutdown()
    }

    @Test("BlockStorageEngine direct fast-path preserves write->flush ordering and stale-gen cache invalidation")
    func blockStorageEngineDirectFastPathSafety() async throws {
        let backend = InMemoryBlockDeviceBackend(blockSize: 4096, blockCount: 256)
        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "direct-safety-lun",
            config: BlockStorageEngineConfig(enableReadCache: true, maxReadCacheBytes: 1 << 20)
        )
        _ = try await engine.readCapacity()

        // Warm direct write -> direct flush -> direct cached read
        let payload = Data(repeating: 0x5D, count: 4096)
        let wTrace = try await engine.writeTraced(offset: 0, data: payload)
        let fTrace = try await engine.flushTraced()
        #expect(wTrace.entrySequence < fTrace.entrySequence)
        #expect(wTrace.frontendReceivedNanos <= wTrace.schedulerAdmittedNanos)
        #expect(wTrace.schedulerAdmittedNanos <= wTrace.transportDispatchedNanos)
        #expect(wTrace.transportDispatchedNanos <= wTrace.backendCompletedNanos)
        #expect(fTrace.frontendReceivedNanos <= fTrace.backendCompletedNanos)

        let readsBefore = await backend.readCallCount
        let (cached, rTrace) = try await engine.readTraced(offset: 0, length: 4096)
        #expect(cached == payload)
        #expect(rTrace.byteLength == 4096)
        #expect(await backend.readCallCount == readsBefore)

        // Direct write error must invalidate cached block
        await backend.injectNextWriteError(BlockDeviceError.notReady)
        await #expect(throws: BlockDeviceError.notReady) {
            _ = try await engine.writeTraced(offset: 0, data: Data(repeating: 0xAA, count: 4096))
        }
        let (reloaded, _) = try await engine.readTraced(offset: 0, length: 4096)
        #expect(reloaded == payload)
        #expect(await backend.readCallCount == readsBefore + 1)
        #expect(await engine.inFlightRequestCount == 0)
        #expect(await engine.bufferedByteCount == 0)
    }
}
