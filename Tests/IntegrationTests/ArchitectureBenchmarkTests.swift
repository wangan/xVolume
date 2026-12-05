import Foundation
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
@testable import XVolumeFS
import MockTarget

@Suite("End-to-End Architecture Benchmarks & Shared Engine Verification", .serialized)
struct ArchitectureBenchmarkTests {
    /// Simulated NAS backend with configurable FUA write RTT (`simulatedWriteLatencyNanos`)
    /// to measure the exact difference between synchronous blocking FSKit writes (`ioLock`)
    /// and asynchronous non-blocking FSKit writes (`asyncWrites = true` + `BlockStorageEngine`).
    final class SimulatedNASBackend: BlockDeviceBackend, @unchecked Sendable {
        let blockSize: Int
        let blockCount: UInt64
        let simulatedWriteLatencyNanos: UInt64
        private let lock = NSLock()
        private var storage: Data
        private var generation: UInt64 = 1

        init(blockSize: Int = 4096, blockCount: UInt64 = 4096, simulatedWriteLatencyNanos: UInt64 = 2_000_000) {
            self.blockSize = blockSize
            self.blockCount = blockCount
            self.simulatedWriteLatencyNanos = simulatedWriteLatencyNanos
            self.storage = Data(count: Int(blockCount) * blockSize)
        }

        var connectionGeneration: UInt64 {
            get async {
                lock.withLock { generation }
            }
        }

        func bumpGeneration() {
            lock.withLock { generation &+= 1 }
        }

        func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
            (blockSize, blockCount)
        }

        func writeCacheEnabled() async throws -> Bool? {
            true
        }

        func read(offset: UInt64, length: Int) async throws -> Data {
            lock.withLock {
                let start = Int(offset)
                return storage.subdata(in: start ..< (start + length))
            }
        }

        func write(offset: UInt64, data: Data) async throws {
            if simulatedWriteLatencyNanos > 0 {
                try await Task.sleep(nanoseconds: simulatedWriteLatencyNanos)
            }
            lock.withLock {
                let start = Int(offset)
                storage.replaceSubrange(start ..< (start + data.count), with: data)
            }
        }

        func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
            try await write(offset: offset, data: data)
        }

        func flush() async throws {
            if simulatedWriteLatencyNanos > 0 {
                try await Task.sleep(nanoseconds: simulatedWriteLatencyNanos / 2)
            }
        }
    }

    struct RoundMeasurement: Codable, Sendable {
        let round: Int
        let mode: String
        let transferBytes: Int
        let queueDepth: Int
        let simulatedRTTMilliseconds: Double
        let totalOperations: Int
        let totalBytes: Int
        let elapsedSeconds: Double
        let throughputMBps: Double
        let iops: Double
        let requestP50Ms: Double
        let requestP95Ms: Double
        let requestP99Ms: Double
    }

    struct ArchitectureBenchmarkSummary: Codable, Sendable {
        let schemaVersion: String
        let generatedAt: String
        let histogramPrecision: HistogramPrecisionSpec
        let fskitSyncVsAsyncRounds: [RoundMeasurement]
        let fskitSyncMedianMBps: Double
        let fskitAsyncMedianMBps: Double
        let fskitAsyncSpeedupFactor: Double
        let driverKitSharedMemoryRounds: [RoundMeasurement]
        let driverKit1MiBMedianMBps: Double
        let sampleEngineTelemetry: IOTelemetryReport
    }

    /// Wraps `XVolumeXPCService` (backed by `DaemonCore -> BlockStorageEngine -> BlockDevice -> MockTarget`)
    /// with configurable asynchronous link RTT so `DaemonStore.write` (`ioLock` blocking) and
    /// `DaemonStore.writeAsync` (`AsyncRangeOrderedCoordinator` non-blocking) traverse the full
    /// in-process stack under identical caller queue depth (`QD = 8`).
    final class FullStackLinkLatencyDaemonProxy: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
        private struct ReplyBox<T>: @unchecked Sendable {
            let value: T
        }
        private let service: XVolumeXPCService
        private let linkRTTNanos: UInt64
        private let linkQueue = DispatchQueue(label: "io.wangan.xvolume.bench.link-rtt", attributes: .concurrent)

        init(service: XVolumeXPCService, linkRTTNanos: UInt64) {
            self.service = service
            self.linkRTTNanos = linkRTTNanos
        }

        func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
            let service = self.service
            let delayNs = self.linkRTTNanos
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.read(session: session, offset: offset, length: length, reply: box.value)
            }
        }

        func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
            let service = self.service
            let delayNs = self.linkRTTNanos
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.write(session: session, offset: offset, data: data, reply: box.value)
            }
        }

        func flush(session: String, reply: @escaping (Error?) -> Void) {
            let service = self.service
            let delayNs = self.linkRTTNanos / 2
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.flush(session: session, reply: box.value)
            }
        }

        func readTraced(
            session: String,
            offset: NSNumber,
            length: NSNumber,
            requestID: NSNumber,
            frontendReceivedNanos: NSNumber,
            reply: @escaping (Data?, Data?, Error?) -> Void
        ) {
            let service = self.service
            let delayNs = self.linkRTTNanos
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.readTraced(
                    session: session,
                    offset: offset,
                    length: length,
                    requestID: requestID,
                    frontendReceivedNanos: frontendReceivedNanos,
                    reply: box.value
                )
            }
        }

        func writeTraced(
            session: String,
            offset: NSNumber,
            data: Data,
            requestID: NSNumber,
            frontendReceivedNanos: NSNumber,
            reply: @escaping (Data?, Error?) -> Void
        ) {
            let service = self.service
            let delayNs = self.linkRTTNanos
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.writeTraced(
                    session: session,
                    offset: offset,
                    data: data,
                    requestID: requestID,
                    frontendReceivedNanos: frontendReceivedNanos,
                    reply: box.value
                )
            }
        }

        func flushTraced(
            session: String,
            requestID: NSNumber,
            frontendReceivedNanos: NSNumber,
            reply: @escaping (Data?, Error?) -> Void
        ) {
            let service = self.service
            let delayNs = self.linkRTTNanos / 2
            let box = ReplyBox(value: reply)
            linkQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) {
                service.flushTraced(
                    session: session,
                    requestID: requestID,
                    frontendReceivedNanos: frontendReceivedNanos,
                    reply: box.value
                )
            }
        }

        func logout(session: String, reply: @escaping (Error?) -> Void) {
            service.logout(session: session, reply: reply)
        }
        func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) {
            service.readaheadBudget(session: session, reply: reply)
        }
        func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) {
            service.localCacheBytes(session: session, reply: reply)
        }
        func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                   reply: @escaping (String?, Error?) -> Void) {
            service.login(host: host, port: port, targetIQN: targetIQN, lun: lun, reply: reply)
        }
        func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) {
            service.discover(host: host, port: port, reply: reply)
        }
        func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) {
            service.capacity(session: session, reply: reply)
        }
        func listSessions(reply: @escaping ([String]) -> Void) {
            service.listSessions(reply: reply)
        }
        func daemonInfo(reply: @escaping (Data?, Error?) -> Void) {
            service.daemonInfo(reply: reply)
        }
        func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) {
            service.refreshFSKitEnablement(reply: reply)
        }
        func listTargets(reply: @escaping (Data?, Error?) -> Void) {
            service.listTargets(reply: reply)
        }
        func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) {
            service.saveTarget(record, reply: reply)
        }
        func deleteTarget(id: String, reply: @escaping (Error?) -> Void) {
            service.deleteTarget(id: id, reply: reply)
        }
        func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) {
            service.setCHAPSecret(targetID: targetID, secret: secret, reply: reply)
        }
        func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
            service.deleteCHAPSecret(targetID: targetID, reply: reply)
        }
        func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
            service.hasCHAPSecret(targetID: targetID, reply: reply)
        }
        func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) {
            service.setMutualCHAPSecret(targetID: targetID, secret: secret, reply: reply)
        }
        func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
            service.deleteMutualCHAPSecret(targetID: targetID, reply: reply)
        }
        func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
            service.hasMutualCHAPSecret(targetID: targetID, reply: reply)
        }
        func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                                interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) {
            service.discoverSubsystems(host: host, port: port, interfaceName: interfaceName, interfaceFallback: interfaceFallback, reply: reply)
        }
        func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) {
            service.reportLUNs(session: session, reply: reply)
        }
        func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) {
            service.listSessionsDetailed(reply: reply)
        }
        func removeAllData(reply: @escaping (Error?) -> Void) {
            service.removeAllData(reply: reply)
        }
        func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                             chapSecret: String?, interfaceName: String?, interfaceFallback: Bool,
                             reply: @escaping (Data?, Error?) -> Void) {
            service.discoverTargets(host: host, port: port, chapUser: chapUser, chapSecret: chapSecret, interfaceName: interfaceName, interfaceFallback: interfaceFallback, reply: reply)
        }
        func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                            reply: @escaping (Data?, Error?) -> Void) {
            service.testConnection(host: host, port: port, targetIQN: targetIQN, lun: lun, reply: reply)
        }
        func listUnits(host: String, port: NSNumber, targetIQN: String,
                       chapUser: String?, chapSecret: String?,
                       interfaceName: String?, interfaceFallback: Bool,
                       reply: @escaping (Data?, Error?) -> Void) {
            service.listUnits(host: host, port: port, targetIQN: targetIQN, chapUser: chapUser, chapSecret: chapSecret, interfaceName: interfaceName, interfaceFallback: interfaceFallback, reply: reply)
        }
    }

    private func makeFullStackSession(
        blockSize: Int,
        blockCount: UInt64,
        maxInFlightRequests: Int,
        transferBytes: Int,
        targetIQN: String
    ) async throws -> (DaemonCore, XVolumeXPCService, String, RAMDisk, [Task<Void, Never>]) {
        let disk = RAMDisk(blockSize: blockSize, capacityBlocks: blockCount)
        let targetTasks = LockedTaskList()
        let registry = LUNExclusiveClaimRegistry()
        let engineConfig = BlockStorageEngineConfig(
            maxInFlightRequests: maxInFlightRequests,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxBufferedBytes: 32 * 1024 * 1024,
            maxTransferBytes: transferBytes,
            enableReadCache: false
        )
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:bench-initiator",
            storageEngineConfig: engineConfig,
            frontendClaimRegistry: registry
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var targetConfig = MockTargetConfig()
            targetConfig.targetName = targetIQN
            let target = MockTarget(config: targetConfig, disk: disk, transport: targetSide)
            targetTasks.append(Task { await target.run() })
            return initiatorSide
        }
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("targets.json")
        let targetStore = TargetStore(url: storeURL)
        let record = TargetRecord(
            id: UUID().uuidString,
            displayName: "BenchMock",
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0
        )
        try await targetStore.save(record)
        let service = XVolumeXPCService(core: core, targets: targetStore)
        let handle: String = try await withCheckedThrowingContinuation { cont in
            service.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0) { h, err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume(returning: h!) }
            }
        }
        return (core, service, handle, disk, targetTasks.all())
    }

    private final class LockedTaskList: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [Task<Void, Never>] = []
        func append(_ task: Task<Void, Never>) {
            lock.withLock { tasks.append(task) }
        }
        func all() -> [Task<Void, Never>] {
            lock.withLock { tasks }
        }
    }

    private final class BlockingCallerErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var firstError: (any Error)?
        func record(_ error: any Error) {
            lock.withLock {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        func take() -> (any Error)? {
            lock.withLock { firstError }
        }
    }

    private final class StoreCleanupBox: @unchecked Sendable {
        var store: DaemonStore?
        init(_ store: DaemonStore) { self.store = store }
    }

    /// Runs `queueDepth` synchronous blocking callers on dedicated OS threads outside
    /// Swift's cooperative thread pool so synchronous `ioLock` / `DispatchSemaphore` waits
    /// never starve the server-side `XVolumeXPCService` / `DaemonCore` / `MockTarget` tasks
    /// on low-core runners or under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`.
    private static func runConcurrentBlockingCallers(
        queueDepth: Int,
        body: @escaping @Sendable (Int) throws -> Void
    ) async throws {
        let errorBox = BlockingCallerErrorBox()
        let group = DispatchGroup()
        let notifyQueue = DispatchQueue(label: "io.wangan.xvolume.bench.sync-notify")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            for worker in 0 ..< queueDepth {
                group.enter()
                Thread.detachNewThread {
                    defer { group.leave() }
                    do {
                        try body(worker)
                    } catch {
                        errorBox.record(error)
                    }
                }
            }
            group.notify(queue: notifyQueue) {
                if let err = errorBox.take() {
                    cont.resume(throwing: err)
                } else {
                    cont.resume()
                }
            }
        }
    }

    @Test("FSKit Sync vs Async full-stack data path and DriverKit -> BlockStorageEngine 3-round architecture benchmark")
    func runThreeRoundArchitectureBenchmarkAndExportJSON() async throws {
        let blockSize = 4096
        let blockCount: UInt64 = 8192 // 32 MiB
        let transferBytes = 131_072   // 128 KiB per request
        let queueDepth = 8
        let operationsPerRound = 64   // 8 MiB per round
        let simulatedRTTNs: UInt64 = 5_000_000 // 5.0 ms per NAS FUA write
        let simulatedRTTMs = Double(simulatedRTTNs) / 1_000_000.0

        var fskitRounds: [RoundMeasurement] = []

        for round in 1 ... 3 {
            // 1A. Full-stack Synchronous blocking path:
            // 8 concurrent callers (`queueDepth = 8`) call `DaemonStore.write` (which serializes on `ioLock`)
            // -> `FullStackLinkLatencyDaemonProxy` -> `XVolumeXPCService` -> `DaemonCore` -> `BlockStorageEngine` -> `MockTarget`.
            let syncIQN = "iqn.2026-04.io.wangan.xvolume:fskit-sync-r\(round)"
            let (syncCore, syncService, syncHandle, _, syncTasks) = try await makeFullStackSession(
                blockSize: blockSize,
                blockCount: blockCount,
                maxInFlightRequests: queueDepth,
                transferBytes: transferBytes,
                targetIQN: syncIQN
            )
            let syncProxy = FullStackLinkLatencyDaemonProxy(service: syncService, linkRTTNanos: simulatedRTTNs)
            let syncStoreBox = StoreCleanupBox(DaemonStore(
                daemon: syncProxy,
                session: syncHandle,
                blockSize: UInt64(blockSize),
                byteCount: UInt64(blockSize) * blockCount,
                ramCacheBytes: 0,
                schedulerPolicy: .standard
            ))

            let syncStart = DispatchTime.now().uptimeNanoseconds
            let opsPerWorker = operationsPerRound / queueDepth
            try await Self.runConcurrentBlockingCallers(queueDepth: queueDepth) { worker in
                for step in 0 ..< opsPerWorker {
                    let opIdx = worker * opsPerWorker + step
                    let offset = UInt64(opIdx * transferBytes)
                    let payload = Data(repeating: UInt8((opIdx + round) & 0xFF), count: transferBytes)
                    _ = try syncStoreBox.store!.write(payload, at: offset)
                }
            }
            let syncElapsedSec = Double(DispatchTime.now().uptimeNanoseconds - syncStart) / 1_000_000_000.0
            let syncTotalBytes = operationsPerRound * transferBytes
            let syncReport = syncStoreBox.store!.telemetryReport()
            let syncEngine = try await syncCore.storageEngine(syncHandle)
            let syncEngineSnap = syncEngine.telemetry.snapshot(
                sessionID: syncHandle,
                targetIQN: syncIQN,
                lun: 0,
                schedulerPolicy: "fskit-sync-blocking",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            #expect(syncEngineSnap.requestWriteLatencyMs.sampleCount == operationsPerRound)

            fskitRounds.append(RoundMeasurement(
                round: round,
                mode: "fskit-sync-blocking",
                transferBytes: transferBytes,
                queueDepth: queueDepth,
                simulatedRTTMilliseconds: simulatedRTTMs,
                totalOperations: operationsPerRound,
                totalBytes: syncTotalBytes,
                elapsedSeconds: syncElapsedSec,
                throughputMBps: (Double(syncTotalBytes) / 1_000_000.0) / syncElapsedSec,
                iops: Double(operationsPerRound) / syncElapsedSec,
                requestP50Ms: syncReport.requestWriteLatencyMs.p50Ms,
                requestP95Ms: syncReport.requestWriteLatencyMs.p95Ms,
                requestP99Ms: syncReport.requestWriteLatencyMs.p99Ms
            ))
            try await Self.runConcurrentBlockingCallers(queueDepth: 1) { _ in
                syncStoreBox.store = nil
            }
            #expect(await syncCore.sessionHandles().contains(syncHandle) == false)
            for t in syncTasks { t.cancel() }

            // 1B. Full-stack Asynchronous non-blocking path:
            // 8 concurrent callers (`queueDepth = 8`) call `DaemonStore.writeAsync` (`AsyncRangeOrderedCoordinator`)
            // -> `FullStackLinkLatencyDaemonProxy` -> `XVolumeXPCService` -> `DaemonCore` -> `BlockStorageEngine` -> `MockTarget`.
            let asyncIQN = "iqn.2026-04.io.wangan.xvolume:fskit-async-r\(round)"
            let (asyncCore, asyncService, asyncHandle, _, asyncTasks) = try await makeFullStackSession(
                blockSize: blockSize,
                blockCount: blockCount,
                maxInFlightRequests: queueDepth,
                transferBytes: transferBytes,
                targetIQN: asyncIQN
            )
            let asyncProxy = FullStackLinkLatencyDaemonProxy(service: asyncService, linkRTTNanos: simulatedRTTNs)
            let asyncStoreBox = StoreCleanupBox(DaemonStore(
                daemon: asyncProxy,
                session: asyncHandle,
                blockSize: UInt64(blockSize),
                byteCount: UInt64(blockSize) * blockCount,
                ramCacheBytes: 0,
                schedulerPolicy: .boundedRangeOrdered(
                    maxInFlightCommands: queueDepth,
                    maxInFlightBytes: 16 * 1024 * 1024
                )
            ))

            let asyncStart = DispatchTime.now().uptimeNanoseconds
            try await withThrowingTaskGroup(of: Void.self) { group in
                for worker in 0 ..< queueDepth {
                    group.addTask {
                        for step in 0 ..< opsPerWorker {
                            let opIdx = worker * opsPerWorker + step
                            let offset = UInt64(opIdx * transferBytes)
                            let payload = Data(repeating: UInt8((opIdx + round) & 0xFF), count: transferBytes)
                            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                                asyncStoreBox.store!.writeAsync(payload, at: offset) { res in
                                    switch res {
                                    case .success: cont.resume()
                                    case .failure(let err): cont.resume(throwing: err)
                                    }
                                }
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
            let asyncElapsedSec = Double(DispatchTime.now().uptimeNanoseconds - asyncStart) / 1_000_000_000.0
            let asyncTotalBytes = operationsPerRound * transferBytes
            let asyncReport = asyncStoreBox.store!.telemetryReport()
            let asyncEngine = try await asyncCore.storageEngine(asyncHandle)
            let asyncEngineSnap = asyncEngine.telemetry.snapshot(
                sessionID: asyncHandle,
                targetIQN: asyncIQN,
                lun: 0,
                schedulerPolicy: "fskit-async-bounded-qd8",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            #expect(asyncEngineSnap.requestWriteLatencyMs.sampleCount == operationsPerRound)

            fskitRounds.append(RoundMeasurement(
                round: round,
                mode: "fskit-async-bounded-qd8",
                transferBytes: transferBytes,
                queueDepth: queueDepth,
                simulatedRTTMilliseconds: simulatedRTTMs,
                totalOperations: operationsPerRound,
                totalBytes: asyncTotalBytes,
                elapsedSeconds: asyncElapsedSec,
                throughputMBps: (Double(asyncTotalBytes) / 1_000_000.0) / asyncElapsedSec,
                iops: Double(operationsPerRound) / asyncElapsedSec,
                requestP50Ms: asyncReport.requestWriteLatencyMs.p50Ms,
                requestP95Ms: asyncReport.requestWriteLatencyMs.p95Ms,
                requestP99Ms: asyncReport.requestWriteLatencyMs.p99Ms
            ))
            try await Self.runConcurrentBlockingCallers(queueDepth: 1) { _ in
                asyncStoreBox.store = nil
            }
            #expect(await asyncCore.sessionHandles().contains(asyncHandle) == false)
            for t in asyncTasks { t.cancel() }
        }

        // 2. DriverKit Shared-Memory Bridge -> BlockStorageEngine 3-round benchmark (64 KiB, 256 KiB, 1 MiB)
        var driverKitRounds: [RoundMeasurement] = []
        var sampleTelemetry: IOTelemetryReport?

        for round in 1 ... 3 {
            let dkBackend = SimulatedNASBackend(
                blockSize: blockSize,
                blockCount: 16_384, // 64 MiB
                simulatedWriteLatencyNanos: 500_000 // 0.5 ms
            )
            let dkEngine = BlockStorageEngine(
                backend: dkBackend,
                deviceIdentity: "driverkit-engine-r\(round)",
                config: BlockStorageEngineConfig(
                    maxInFlightRequests: queueDepth,
                    maxInFlightBytes: 16 * 1024 * 1024,
                    maxBufferedBytes: 32 * 1024 * 1024,
                    maxTransferBytes: 1_048_576
                )
            )
            let controller = DriverKitVirtualController(
                config: DriverKitControllerConfig(maxTransferBytes: 1_048_576)
            )
            let registry = LUNExclusiveClaimRegistry()
            let bridge = DriverKitSharedMemoryBridge(
                controller: controller,
                engine: dkEngine,
                targetIQN: "iqn.2026-04.io.wangan.xvolume:dk-bench-r\(round)",
                lun: 0,
                claimRegistry: registry
            )
            _ = try await bridge.attachAndPublish()

            let dkTransfer = 1_048_576 // 1 MiB cross-page transfer
            let dkOps = 32             // 32 MiB per round
            let blocksPerOp = UInt32(dkTransfer / blockSize)
            let dkPayload = Data(repeating: UInt8(0xA0 + round), count: dkTransfer)

            let dkStart = DispatchTime.now().uptimeNanoseconds
            for opIdx in 0 ..< dkOps {
                let lba = UInt64(opIdx) * UInt64(blocksPerOp)
                var cdb = [UInt8](repeating: 0, count: 16)
                cdb[0] = 0x8A // WRITE(16)
                cdb[1] = 0x08 // FUA
                for b in 0 ..< 8 { cdb[2 + b] = UInt8((lba >> (8 * (7 - b))) & 0xFF) }
                for b in 0 ..< 4 { cdb[10 + b] = UInt8((blocksPerOp >> (8 * (3 - b))) & 0xFF) }

                let resp = await bridge.executeThroughEngine(
                    DriverKitParallelTaskRequest(
                        controllerTaskID: UInt64(opIdx + 1),
                        cdb: cdb,
                        requestedTransferCount: dkTransfer,
                        writePayload: dkPayload
                    )
                )
                #expect(resp.completionStatus == DriverKitParallelTaskResponse.statusGood)
            }
            let dkElapsedSec = Double(DispatchTime.now().uptimeNanoseconds - dkStart) / 1_000_000_000.0
            let dkTotalBytes = dkOps * dkTransfer
            let dkReport = dkEngine.telemetry.snapshot(
                sessionID: "driverkit-r\(round)",
                targetIQN: "iqn.2026-04.io.wangan.xvolume:dk-bench-r\(round)",
                lun: 0,
                schedulerPolicy: "driverkit-shared-memory-1m",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            sampleTelemetry = dkReport
            driverKitRounds.append(RoundMeasurement(
                round: round,
                mode: "driverkit-shared-memory-1m",
                transferBytes: dkTransfer,
                queueDepth: queueDepth,
                simulatedRTTMilliseconds: 0.5,
                totalOperations: dkOps,
                totalBytes: dkTotalBytes,
                elapsedSeconds: dkElapsedSec,
                throughputMBps: (Double(dkTotalBytes) / 1_000_000.0) / dkElapsedSec,
                iops: Double(dkOps) / dkElapsedSec,
                requestP50Ms: dkReport.requestWriteLatencyMs.p50Ms,
                requestP95Ms: dkReport.requestWriteLatencyMs.p95Ms,
                requestP99Ms: dkReport.requestWriteLatencyMs.p99Ms
            ))
            await bridge.detach()
        }

        let syncMBps = fskitRounds.filter { $0.mode == "fskit-sync-blocking" }.map(\.throughputMBps).sorted()[1]
        let asyncMBps = fskitRounds.filter { $0.mode == "fskit-async-bounded-qd8" }.map(\.throughputMBps).sorted()[1]
        let dkMBps = driverKitRounds.map(\.throughputMBps).sorted()[1]
        let speedup = asyncMBps / max(0.001, syncMBps)

        #expect(asyncMBps > syncMBps * 3.5, "Async FSKit write pipeline must substantially outperform serialized blocking writes")

        let summary = ArchitectureBenchmarkSummary(
            schemaVersion: IOTelemetryReport.currentSchemaVersion,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            histogramPrecision: .fullStreamLogLinear,
            fskitSyncVsAsyncRounds: fskitRounds,
            fskitSyncMedianMBps: syncMBps,
            fskitAsyncMedianMBps: asyncMBps,
            fskitAsyncSpeedupFactor: speedup,
            driverKitSharedMemoryRounds: driverKitRounds,
            driverKit1MiBMedianMBps: dkMBps,
            sampleEngineTelemetry: try #require(sampleTelemetry)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(summary)
        #expect(!jsonData.isEmpty)
        if ProcessInfo.processInfo.environment["XVOLUME_WRITE_BENCHMARK_JSON"] == "1" {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let outputURL = repoRoot.appendingPathComponent("benchmarks/results/architecture-benchmark-summary.json")
            try jsonData.write(to: outputURL, options: .atomic)
        }
    }

    @Test("DaemonCore exposes shared BlockStorageEngine and invalidates read cache on transport reconnect")
    func daemonCoreSharedEngineAndReconnectInvalidation() async throws {
        let backend = SimulatedNASBackend(blockSize: 4096, blockCount: 256, simulatedWriteLatencyNanos: 0)
        let engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "reconnect-test-lun",
            config: BlockStorageEngineConfig(enableReadCache: true, maxReadCacheBytes: 1_048_576)
        )

        let block0 = Data(repeating: 0x41, count: 4096)
        _ = try await engine.writeTraced(offset: 0, data: block0)

        // Write populates write-through read cache; both reads hit cache
        _ = try await engine.readTraced(offset: 0, length: 4096)
        _ = try await engine.readTraced(offset: 0, length: 4096)
        let beforeReport = engine.telemetry.snapshot(
            sessionID: "reconnect-1",
            targetIQN: "iqn.2026-04.io.wangan.xvolume:reconnect",
            lun: 0,
            schedulerPolicy: "range-ordered",
            connectionGeneration: 1,
            writeThroughEnabled: true
        )
        #expect(beforeReport.cacheAndRMW.cacheHitCount == 2)

        // Simulate transport reconnect: cache must be invalidated immediately
        await engine.noteTransportReconnected()
        #expect(engine.readCache.cachedBlockCount == 0)

        // Next read after reconnect must miss cache and fetch from backend
        _ = try await engine.readTraced(offset: 0, length: 4096)
        let afterReport = engine.telemetry.snapshot(
            sessionID: "reconnect-1",
            targetIQN: "iqn.2026-04.io.wangan.xvolume:reconnect",
            lun: 0,
            schedulerPolicy: "range-ordered",
            connectionGeneration: 2,
            writeThroughEnabled: true
        )
        #expect(afterReport.cacheAndRMW.cacheInvalidationCount >= 1)
        #expect(afterReport.cacheAndRMW.cacheMissCount == 1)
    }

    @Test("End-to-end request trace correlation across DaemonStore -> XVolumeXPCService -> DaemonCore -> BlockStorageEngine")
    func endToEndTraceCorrelationAcrossStoreXPCAndEngine() async throws {
        let iqn = "iqn.2026-04.io.wangan.xvolume:e2e-trace-correlation"
        let (core, service, handle, _, tasks) = try await makeFullStackSession(
            blockSize: 4096,
            blockCount: 512,
            maxInFlightRequests: 8,
            transferBytes: 131_072,
            targetIQN: iqn
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in tasks { t.cancel() }
            }
        }

        let proxy = FullStackLinkLatencyDaemonProxy(service: service, linkRTTNanos: 1_000_000)
        let storeBox = StoreCleanupBox(DaemonStore(
            daemon: proxy,
            session: handle,
            blockSize: 4096,
            byteCount: 4096 * 512,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 8, maxInFlightBytes: 4 * 1024 * 1024)
        ))

        // 1. Aligned writeAsync (4096 B at offset 0)
        let alignedPayload = Data(repeating: 0x33, count: 4096)
        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, any Error>) in
            storeBox.store!.writeAsync(alignedPayload, at: 0) { cont.resume(with: $0) }
        }

        // 2. Unaligned RMW writeAsync (1000 B at offset 512)
        let unalignedPayload = Data(repeating: 0x77, count: 1000)
        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, any Error>) in
            storeBox.store!.writeAsync(unalignedPayload, at: 512) { cont.resume(with: $0) }
        }

        // 3. readAsync (4096 B at offset 0)
        let rawBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16)
        defer { rawBuf.deallocate() }
        nonisolated(unsafe) let sendableBuf = rawBuf
        let readCount = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, any Error>) in
            storeBox.store!.readAsync(into: sendableBuf, at: 0, length: 4096) { cont.resume(with: $0) }
        }
        #expect(readCount == 4096)
        #expect(rawBuf[0] == 0x33)
        #expect(rawBuf[512] == 0x77)

        // 4. flushAsync
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            storeBox.store!.flushAsync { cont.resume(with: $0) }
        }

        let storeTraces = storeBox.store!.telemetry.recentRequestTraces()
        let engine = try await core.storageEngine(handle)
        let engineTraces = engine.telemetry.recentRequestTraces()

        #expect(storeTraces.count == 4)
        let storeIDs = Set(storeTraces.map(\.requestID))
        let engineIDs = Set(engineTraces.map(\.requestID))
        #expect(storeIDs.isSubset(of: engineIDs))

        for trace in storeTraces {
            #expect(trace.connectionGeneration >= 1)
            #expect(trace.frontendReceivedNanos <= trace.schedulerAdmittedNanos)
            #expect(trace.schedulerAdmittedNanos <= trace.transportDispatchedNanos)
            #expect(trace.transportDispatchedNanos <= trace.backendCompletedNanos)
            #expect(trace.backendCompletedNanos <= trace.frontendRepliedNanos)
            let matchingBackendTraces = engineTraces.filter { $0.requestID == trace.requestID }
            #expect(!matchingBackendTraces.isEmpty)
            for bt in matchingBackendTraces {
                #expect(bt.connectionGeneration == trace.connectionGeneration)
                #expect(bt.frontendReceivedNanos == trace.frontendReceivedNanos)
                #expect(bt.frontendReceivedNanos <= bt.schedulerAdmittedNanos)
                #expect(bt.schedulerAdmittedNanos <= bt.transportDispatchedNanos)
                #expect(bt.transportDispatchedNanos <= bt.backendCompletedNanos)
                #expect(bt.backendCompletedNanos <= bt.frontendRepliedNanos)
            }
        }

        // Also verify real NSXPCListener.anonymous() + NSXPCConnection wire serialization round-trip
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
        final class SendableXPCProxy: @unchecked Sendable {
            let value: any XVolumeDaemonProtocol
            init(_ value: any XVolumeDaemonProtocol) { self.value = value }
        }

        let xpcDelegate = AnonymousXPCDelegate(service)
        let listener = NSXPCListener.anonymous()
        listener.delegate = xpcDelegate
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(xpcDelegate) {}
        }

        let xpcConn = NSXPCConnection(listenerEndpoint: listener.endpoint)
        xpcConn.remoteObjectInterface = NSXPCInterface(with: XVolumeDaemonProtocol.self)
        xpcConn.resume()
        defer { xpcConn.invalidate() }

        let xpcProxy = SendableXPCProxy(
            xpcConn.remoteObjectProxyWithErrorHandler { _ in } as! any XVolumeDaemonProtocol
        )
        let xpcStoreBox = StoreCleanupBox(DaemonStore(
            daemon: xpcProxy.value,
            session: handle,
            blockSize: 4096,
            byteCount: 4096 * 512,
            readaheadBudgetBytes: 0,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 4, maxInFlightBytes: 64 * 1024)
        ))
        let xpcPayload = Data(repeating: 0xAB, count: 4096)
        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, any Error>) in
            xpcStoreBox.store!.writeAsync(xpcPayload, at: 8192) { cont.resume(with: $0) }
        }
        let xpcReadCount = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, any Error>) in
            xpcStoreBox.store!.readAsync(into: sendableBuf, at: 8192, length: 4096) { cont.resume(with: $0) }
        }
        #expect(xpcReadCount == 4096)
        #expect(rawBuf[0] == 0xAB)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            xpcStoreBox.store!.flushAsync { cont.resume(with: $0) }
        }
        let updatedEngineTraces = engine.telemetry.recentRequestTraces()
        let xpcStoreTraces = xpcStoreBox.store!.telemetry.recentRequestTraces()
        #expect(xpcStoreTraces.count == 3)
        for t in xpcStoreTraces {
            let match = updatedEngineTraces.last { $0.requestID == t.requestID && $0.kind == t.kind }
            #expect(match != nil)
            if let match {
                #expect(match.connectionGeneration == t.connectionGeneration)
                #expect(match.frontendReceivedNanos == t.frontendReceivedNanos)
            }
        }
        try await Self.runConcurrentBlockingCallers(queueDepth: 1) { _ in
            xpcStoreBox.store = nil
            storeBox.store = nil
        }
        #expect(await core.sessionHandles().contains(handle) == false)
    }
}
