import Foundation
import Testing
@testable import MockTarget
@testable import XVolumeCore
@testable import iSCSIKit
@testable import XVolumeFS

@Suite("End-to-End Scheduler, RMW, Cache Coherence, and Reconnect Stability")
struct IOSchedulerIntegrationTests {
    @Test("MockTarget + ISCSIBlockDevice with boundedRangeOrdered scheduler, RMW, and telemetry")
    func mockTargetEndToEndWithRangeOrderedScheduler() async throws {
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
        let harness = TargetHarness.start(disk: disk)
        defer { harness.serveTask.cancel() }

        let session = ISCSISession(
            login: standardLogin(),
            policy: testPolicy(),
            transportFactory: { harness.transport }
        )
        try await session.activate()
        let device = ISCSIBlockDevice(
            session: session,
            lun: 0,
            maxTransferBytes: 65536,
            writeThrough: true,
            schedulerPolicy: .defaultRangeOrdered
        )

        // Issue 8 concurrent aligned writes to disjoint LBAs
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                let offset = UInt64(i * 16384)
                let payload = Data(repeating: UInt8(0x10 + i), count: 8192)
                group.addTask {
                    try await device.write(offset: offset, data: payload)
                }
            }
            try await group.waitForAll()
        }

        // Partial-block RMW at offset 500 (inside LBA 0)
        let patch = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let written = try await device.writeUnaligned(offset: 500, data: patch)
        #expect(written == 4)
        try await device.flush()

        let readBack = try await device.read(offset: 0, length: 4096)
        #expect(readBack[0] == 0x10)
        #expect(readBack.subdata(in: 500..<504) == patch)
        #expect(readBack[504] == 0x10)

        let report = await device.telemetryReport(targetIQN: "iqn.2026-08.test.example:disk0")
        #expect(report.persistence.fuaWriteCount >= 9)
        #expect(report.persistence.flushCount == 1)
        #expect(report.cacheAndRMW.partialBlockRMWCount == 1)
        #expect(report.connectionGeneration == 1)
        #expect(report.requestWriteLatencyMs.sampleCount >= 9)
        #expect(report.requestReadLatencyMs.sampleCount >= 1)

        try await session.logout()
    }

    @Test("Cold-start concurrent first-access writes share a single IOScheduler and strictly enforce maxInFlightCommands=1 and LBA serialization")
    func coldStartConcurrentFirstAccessEnforcesSingletonScheduler() async throws {
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024)
        let harness = TargetHarness.start(disk: disk)
        defer { harness.serveTask.cancel() }

        let session = ISCSISession(
            login: standardLogin(),
            policy: testPolicy(),
            transportFactory: { harness.transport }
        )
        try await session.activate()

        // Create a brand-new cold ISCSIBlockDevice with maxInFlightCommands = 1
        // and coalescing disabled so every write is its own command at LBA 0.
        let policy = IOSchedulerPolicy.boundedRangeOrdered(
            maxInFlightCommands: 1,
            maxInFlightBytes: 256 << 10,
            maxCoalesceBytes: 4096
        )
        let device = ISCSIBlockDevice(
            session: session,
            lun: 0,
            maxTransferBytes: 65536,
            writeThrough: true,
            schedulerPolicy: policy
        )
        #expect(await device.schedulerObjectIdentifier == nil)

        // Fire 16 concurrent writes to the exact same address (offset: 0) on the cold device.
        let writerCount = 16
        let observedSchedulerIDs = try await withThrowingTaskGroup(of: ObjectIdentifier?.self, returning: Set<ObjectIdentifier>.self) { group in
            for i in 0..<writerCount {
                let payload = Data(repeating: UInt8(0x30 + i), count: 4096)
                group.addTask {
                    try await device.write(offset: 0, data: payload)
                    return await device.schedulerObjectIdentifier
                }
            }
            var ids = Set<ObjectIdentifier>()
            for try await id in group {
                if let id { ids.insert(id) }
            }
            return ids
        }

        // Exactly one IOScheduler instance must have been created and shared by all 16 concurrent cold callers.
        #expect(observedSchedulerIDs.count == 1)

        let report = await device.telemetryReport(targetIQN: "iqn.2026-08.test.example:disk0")
        // Max in-flight commands must strictly obey maxInFlightCommands = 1 (never 8..14).
        #expect(report.concurrency.maxInFlightCommands == 1)
        // Because all 16 writes targeted LBA 0 with cap=1, 15 writes had to wait in the scheduler.
        #expect(report.concurrency.backpressureWaitCount + report.concurrency.rangeConflictWaitCount >= UInt64(writerCount - 1))
        #expect(report.requestWriteLatencyMs.sampleCount == writerCount)
        #expect(report.scsiWriteCompletionLatencyMs.sampleCount == writerCount)

        try await session.logout()
    }

    @Test("DaemonStore boundedRangeOrdered RMW, error cache invalidation, and generation isolation")
    func daemonStoreRangeOrderedRMWAndGenerationIsolation() throws {
        let daemon = FakeDaemon(byteCount: 4 << 20)
        let store = DaemonStore(
            daemon: daemon,
            session: "s-range-ordered",
            blockSize: 4096,
            byteCount: UInt64(4 << 20),
            schedulerPolicy: .defaultRangeOrdered
        )

        // 1. Write initial block and populate cache via read
        let initial = Data(repeating: 0x22, count: 4096)
        _ = try store.write(initial, at: 0)
        var readBuf = Data(count: 4096)
        _ = try readBuf.withUnsafeMutableBytes { try store.read(into: $0, at: 0, length: 4096) }
        #expect(readBuf == initial)

        // 2. Partial-block RMW updates middle of LBA 0 and updates cache
        let subPatch = Data(repeating: 0x7F, count: 512)
        _ = try store.write(subPatch, at: 512)
        _ = try readBuf.withUnsafeMutableBytes { try store.read(into: $0, at: 0, length: 4096) }
        #expect(readBuf[0..<512] == initial[0..<512])
        #expect(readBuf[512..<1024] == subPatch)

        // 3. Simulate connection generation advance mid-write (late completion from old connection)
        daemon.onWrite = {
            _ = store.advanceConnectionGeneration()
        }
        #expect(throws: IOSchedulerError.staleConnectionGeneration(expected: 1, actual: 2)) {
            _ = try store.write(Data(repeating: 0xCC, count: 4096), at: 4096)
        }
        daemon.onWrite = nil

        // 4. Subsequent write on generation 2 succeeds
        let gen2Data = Data(repeating: 0x99, count: 4096)
        _ = try store.write(gen2Data, at: 4096)
        _ = try readBuf.withUnsafeMutableBytes { try store.read(into: $0, at: 4096, length: 4096) }
        #expect(readBuf == gen2Data)

        let report = store.telemetryReport(targetIQN: "iqn.test:daemonstore", lun: 0)
        #expect(report.connectionGeneration == 2)
        #expect(report.cacheAndRMW.partialBlockRMWCount == 1)
        #expect(report.cacheAndRMW.cacheInvalidationCount >= 1)
        #expect(report.xpcDurationMs.sampleCount >= 3)
        #expect(report.lockWaitLatencyMs.sampleCount >= 3)
    }
}
