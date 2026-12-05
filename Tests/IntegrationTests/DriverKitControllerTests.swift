import Foundation
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
import MockTarget

@Suite("SCSIControllerDriverKit Virtual Controller & Shared Engine Integration Tests", .serialized)
struct DriverKitControllerTests {
    final class MockStorageBackend: BlockDeviceBackend, @unchecked Sendable {
        let blockSize: Int
        let blockCount: UInt64
        private let lock = NSLock()
        private var storage: Data
        private(set) var readCalls = 0
        private(set) var writeCalls = 0
        private(set) var fuaWriteCalls = 0
        private(set) var flushCalls = 0
        private(set) var unmapCalls: [(offset: UInt64, length: Int)] = []

        init(blockSize: Int = 4096, blockCount: UInt64 = 1024) {
            self.blockSize = blockSize
            self.blockCount = blockCount
            self.storage = Data(count: Int(blockCount) * blockSize)
        }

        func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
            (blockSize, blockCount)
        }

        func writeCacheEnabled() async throws -> Bool? {
            true
        }

        func read(offset: UInt64, length: Int) async throws -> Data {
            lock.withLock {
                readCalls += 1
                let start = Int(offset)
                return storage.subdata(in: start ..< (start + length))
            }
        }

        func write(offset: UInt64, data: Data) async throws {
            lock.withLock {
                writeCalls += 1
                let start = Int(offset)
                storage.replaceSubrange(start ..< (start + data.count), with: data)
            }
        }

        func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
            lock.withLock {
                writeCalls += 1
                if options.forceUnitAccess { fuaWriteCalls += 1 }
                let start = Int(offset)
                storage.replaceSubrange(start ..< (start + data.count), with: data)
            }
        }

        func flush() async throws {
            lock.withLock {
                flushCalls += 1
            }
        }

        func unmapCapability() async throws -> BlockUnmapCapability {
            BlockUnmapCapability(
                isSupported: true,
                maxUnmapLbaCount: 65_536,
                maxUnmapBlockDescriptorCount: 16,
                optimalUnmapGranularity: 1
            )
        }

        func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
            lock.withLock {
                for desc in descriptors {
                    let offset = desc.lba * UInt64(blockSize)
                    let length = Int(desc.blockCount) * blockSize
                    unmapCalls.append((offset, length))
                    let start = Int(offset)
                    storage.resetBytes(in: start ..< (start + length))
                }
            }
        }
    }

    private func makeRead16CDB(lba: UInt64, blocks: UInt32) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88
        for i in 0 ..< 8 {
            cdb[2 + i] = UInt8((lba >> (8 * (7 - i))) & 0xFF)
        }
        for i in 0 ..< 4 {
            cdb[10 + i] = UInt8((blocks >> (8 * (3 - i))) & 0xFF)
        }
        return cdb
    }

    private func makeWrite16CDB(lba: UInt64, blocks: UInt32, fua: Bool = false) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x8A
        if fua { cdb[1] = 0x08 }
        for i in 0 ..< 8 {
            cdb[2 + i] = UInt8((lba >> (8 * (7 - i))) & 0xFF)
        }
        for i in 0 ..< 4 {
            cdb[10 + i] = UInt8((blocks >> (8 * (3 - i))) & 0xFF)
        }
        return cdb
    }

    @Test("Cross-page 64KiB / 256KiB / 1MiB transfers, runtime page size alignment, and truncated segment rejection")
    func crossPageTransfersAndTruncationRejection() async throws {
        let registry = LUNExclusiveClaimRegistry()
        let backend = MockStorageBackend(blockSize: 4096, blockCount: 1024) // 4 MiB
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(maxTransferBytes: 1_048_576, enableReadCache: false)
        )
        let harness = DriverKitVirtualController(
            config: DriverKitControllerConfig(maxTransferBytes: 1_048_576)
        )
        #expect(harness.isArenaPageAligned)
        #expect(harness.runtimePageSize >= 4096)

        let bridge = DriverKitSharedMemoryBridge(
            controller: harness,
            engine: engine,
            targetIQN: "iqn.2026-04.io.wangan.xvolume:driverkit-test",
            lun: 0,
            claimRegistry: registry
        )
        _ = try await bridge.attachAndPublish()
        defer { Task { await bridge.detach() } }

        for (index, sizeBytes) in [65_536, 262_144, 1_048_576].enumerated() {
            let blocks = UInt32(sizeBytes / 4096)
            let lba = UInt64(index * 260)
            var payload = Data(count: sizeBytes)
            for b in stride(from: 0, to: sizeBytes, by: 64) {
                payload[b] = UInt8((b / 64 + index * 17) & 0xFF)
            }

            let writeReq = DriverKitParallelTaskRequest(
                cdb: makeWrite16CDB(lba: lba, blocks: blocks, fua: true),
                requestedTransferCount: sizeBytes,
                writePayload: payload
            )
            let writeResp = await bridge.executeThroughEngine(writeReq)
            #expect(writeResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
            #expect(writeResp.bytesTransferred == sizeBytes)
            #expect(writeResp.spannedPageCount >= sizeBytes / harness.runtimePageSize)

            let readReq = DriverKitParallelTaskRequest(
                cdb: makeRead16CDB(lba: lba, blocks: blocks),
                requestedTransferCount: sizeBytes
            )
            let readResp = await bridge.executeThroughEngine(readReq)
            #expect(readResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
            #expect(readResp.bytesTransferred == sizeBytes)
            #expect(readResp.readData == payload)
        }

        // Verify that a truncated single-segment transfer (e.g. 4 KiB mapped for a 64 KiB write)
        // is rejected with CHECK CONDITION (0x05/0x24/0x00) and bumps `truncated`.
        let truncatedReq = DriverKitParallelTaskRequest(
            cdb: makeWrite16CDB(lba: 0, blocks: 16),
            requestedTransferCount: 65_536,
            mappedSegmentLength: 4096,
            writePayload: Data(repeating: 0xEE, count: 65_536)
        )
        let truncatedResp = await harness.executeParallelTask(truncatedReq)
        #expect(truncatedResp.completionStatus == DriverKitParallelTaskResponse.statusCheckCondition)
        #expect(truncatedResp.senseData[2] == 0x05)
        #expect(truncatedResp.senseData[12] == 0x24)
        let stats = harness.getStats()
        #expect(stats.truncated == 1)
    }

    @Test("SCSI inquiry RMB=0 vs RMB=1, WCE, DPOFUA, SYNCHRONIZE CACHE, VPD 0x00/0x80/0x83/0xB0/0xB2, and capability-gated UNMAP")
    func scsiSemanticsAndVPDPages() async throws {
        let registry = LUNExclusiveClaimRegistry()
        let backend = MockStorageBackend(blockSize: 4096, blockCount: 512)
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(
                maxTransferBytes: 262_144,
                enableReadCache: true
            )
        )
        let harness = DriverKitVirtualController(
            config: DriverKitControllerConfig(
                removableMedia: false,
                writeCacheEnabled: true,
                supportFUA: true,
                supportUnmap: false,
                maxTransferBytes: 262_144,
                unitSerialNumber: "SN-DEXT-001"
            )
        )
        let bridge = DriverKitSharedMemoryBridge(
            controller: harness,
            engine: engine,
            targetIQN: "iqn.2026-04.io.wangan.xvolume:vpd-test",
            lun: 0,
            claimRegistry: registry
        )
        _ = try await bridge.attachAndPublish()
        defer { Task { await bridge.detach() } }

        // 1. Standard INQUIRY with RMB=0 (fixed disk) and 8-byte T10 Vendor ID "XVOLUME "
        let inqFixed = await harness.executeParallelTask(
            DriverKitParallelTaskRequest(cdb: [0x12, 0, 0, 0, 36, 0], requestedTransferCount: 36)
        )
        #expect(inqFixed.completionStatus == DriverKitParallelTaskResponse.statusGood)
        #expect((inqFixed.readData[1] & 0x80) == 0x00)
        #expect(String(decoding: inqFixed.readData[8..<16], as: UTF8.self) == "XVOLUME ")
        #expect(String(decoding: inqFixed.readData[16..<32], as: UTF8.self) == "xVolume Virtual ")

        // Toggle RMB=1 (removable medium)
        harness.updateConfig(DriverKitControllerConfig(
            removableMedia: true,
            writeCacheEnabled: false,
            supportFUA: true,
            supportUnmap: true,
            maxTransferBytes: 262_144,
            unitSerialNumber: "SN-DEXT-001"
        ))
        let inqRemovable = await harness.executeParallelTask(
            DriverKitParallelTaskRequest(cdb: [0x12, 0, 0, 0, 36, 0], requestedTransferCount: 36)
        )
        #expect((inqRemovable.readData[1] & 0x80) == 0x80)
        #expect(String(decoding: inqRemovable.readData[8..<16], as: UTF8.self) == "XVOLUME ")

        // 2. EVPD 0x00, 0x80, 0x83, 0xB0, 0xB2
        for page: UInt8 in [0x00, 0x80, 0x83, 0xB0, 0xB2] {
            let vpdResp = await harness.executeParallelTask(
                DriverKitParallelTaskRequest(cdb: [0x12, 0x01, page, 0, 64, 0], requestedTransferCount: 64)
            )
            #expect(vpdResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
            #expect(vpdResp.readData[1] == page)
            if page == 0x80 {
                let serialLen = Int(vpdResp.readData[3])
                #expect(String(decoding: vpdResp.readData[4..<(4 + serialLen)], as: UTF8.self) == "SN-DEXT-001")
            } else if page == 0x83 {
                let desigLen = Int(vpdResp.readData[7])
                #expect(String(decoding: vpdResp.readData[8..<(8 + desigLen)], as: UTF8.self) == "XVOLUME xVolume Virtual SN-DEXT-001")
            }
        }

        // 3. MODE SENSE(6) Caching page (0x08): verify DPOFUA (0x10) and WCE=0
        let modeResp = await harness.executeParallelTask(
            DriverKitParallelTaskRequest(cdb: [0x1A, 0x00, 0x08, 0, 48, 0], requestedTransferCount: 48)
        )
        #expect(modeResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
        #expect(modeResp.readData[2] == 0x10) // DPOFUA
        #expect((modeResp.readData[14] & 0x04) == 0x00) // WCE=0 at header(4)+bd(8)+offset(2)

        // 4. SYNCHRONIZE CACHE(10) and UNMAP(0x42) routed through BlockStorageEngine
        let syncResp = await bridge.executeThroughEngine(
            DriverKitParallelTaskRequest(cdb: [0x35, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        )
        #expect(syncResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
        #expect(backend.flushCalls == 1)

        var unmapParam = Data(count: 24)
        unmapParam[1] = 22
        unmapParam[3] = 16
        // LBA = 10, blocks = 4
        unmapParam[15] = 10
        unmapParam[19] = 4
        let unmapResp = await bridge.executeThroughEngine(
            DriverKitParallelTaskRequest(
                cdb: [0x42, 0, 0, 0, 0, 0, 0, 0, 24, 0],
                requestedTransferCount: 24,
                writePayload: unmapParam
            )
        )
        #expect(unmapResp.completionStatus == DriverKitParallelTaskResponse.statusGood)
        #expect(backend.unmapCalls.count == 1)
        #expect(backend.unmapCalls.first?.offset == 10 * 4096)
        #expect(backend.unmapCalls.first?.length == 4 * 4096)
    }

    @Test("Slot state machine: Free -> Parking -> Parked -> Fetched -> Zombie quarantine -> late completion & expiry + TMF abort")
    func slotStateMachineAndWatchdogQuarantine() async throws {
        let harness = DriverKitVirtualController(
            config: DriverKitControllerConfig(watchdogTimeoutTicks: 4)
        )
        harness.publishLUN(blockSize: 4096, blockCount: 1024)

        // 1. Submit task 1: transitions Free -> Parking -> Parked
        let box1 = LockedBox<DriverKitParallelTaskResponse?>(nil)
        harness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 101,
                cdb: makeRead16CDB(lba: 0, blocks: 1),
                requestedTransferCount: 4096
            )
        ) { resp in
            box1.withLock { $0 = resp }
        }
        #expect(harness.slotState(at: 0) == .parked)

        // 2. Fetch task 1: transitions Parked -> Fetched
        let fetched1 = try #require(harness.fetchPendingTask())
        #expect(fetched1.slotIndex == 0)
        #expect(harness.slotState(at: 0) == .fetched)

        // 3. Advance watchdog 4 ticks: Fetched task times out -> delivery failure + slot quarantined as Zombie!
        harness.advanceWatchdog(ticks: 4)
        #expect(harness.slotState(at: 0) == .zombie)
        let failedResp1 = try #require(box1.withLock { $0 })
        #expect(failedResp1.completionStatus == DriverKitParallelTaskResponse.statusDeliveryFailure)
        #expect(harness.getStats().watchdogFail == 1)
        #expect(harness.getStats().zombies == 1)

        // 4. Even if the daemon is paused/stalled across multiple full watchdog timeouts (e.g. 12 ticks),
        //    slot 0 MUST remain quarantined in .zombie so the kernel cannot assign slot 0 to a new WRITE!
        harness.advanceWatchdog(ticks: 12)
        #expect(harness.slotState(at: 0) == .zombie)
        #expect(harness.getStats().zombieExpired == 0)

        // While slot 0 is quarantined for paused task 1, submit a new 4 KiB WRITE (task 1b):
        // it must be parked in slot 1, not slot 0!
        let newWritePayload = Data(repeating: 0xEE, count: 4096)
        let boxWrite = LockedBox<DriverKitParallelTaskResponse?>(nil)
        harness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 1011,
                cdb: makeWrite16CDB(lba: 5, blocks: 1, fua: true),
                requestedTransferCount: 4096,
                writePayload: newWritePayload
            )
        ) { resp in
            boxWrite.withLock { $0 = resp }
        }
        #expect(harness.slotState(at: 0) == .zombie)
        #expect(harness.slotState(at: 1) == .parked)
        let fetchedWrite = try #require(harness.fetchPendingTask())
        #expect(fetchedWrite.slotIndex == 1)

        // Now the paused daemon wakes up on task 1, overwrites slot 0 with stale READ/sense bytes (0xAA),
        // and calls completeTask(taskTag: fetched1.taskTag):
        // - Slot 1's WRITE payload (0xEE) is 100% preserved!
        // - Slot 0's quarantine is lifted (Zombie -> Free) and zombieLate is incremented!
        harness.writeArenaSlice(slotIndex: 0, data: Data(repeating: 0xAA, count: 4096))
        #expect(harness.readArenaSlice(slotIndex: 1, length: 4096) == newWritePayload)
        harness.completeTask(taskTag: fetched1.taskTag, scsiStatus: 0x00, dataLength: 4096)
        #expect(harness.slotState(at: 0) == .free)
        #expect(harness.getStats().zombieLate == 1)
        #expect(harness.getStats().zombies == 0)

        // Complete the new WRITE in slot 1 normally
        harness.completeTask(taskTag: fetchedWrite.taskTag, scsiStatus: 0x00, dataLength: 4096)
        #expect(harness.slotState(at: 1) == .free)
        #expect(boxWrite.withLock { $0 }?.completionStatus == DriverKitParallelTaskResponse.statusGood)

        // 5. Submit task 2, fetch it, let watchdog quarantine it, and then disconnect the daemon:
        //    quarantine is lifted only upon daemon disconnect (Zombie -> Free via zombieExpired)!
        harness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 102,
                cdb: makeRead16CDB(lba: 1, blocks: 1),
                requestedTransferCount: 4096
            )
        ) { _ in }
        _ = try #require(harness.fetchPendingTask())
        harness.advanceWatchdog(ticks: 4)
        #expect(harness.slotState(at: 0) == .zombie)
        harness.advanceWatchdog(ticks: 8)
        #expect(harness.slotState(at: 0) == .zombie)
        harness.handleDaemonDisconnect()
        #expect(harness.slotState(at: 0) == .free)
        #expect(harness.getStats().zombieExpired == 1)

        // 6. Submit task 3 and abort via LUN RESET (`abortTasks`)
        let box3 = LockedBox<DriverKitParallelTaskResponse?>(nil)
        harness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 103,
                cdb: makeRead16CDB(lba: 2, blocks: 1),
                requestedTransferCount: 4096
            )
        ) { resp in
            box3.withLock { $0 = resp }
        }
        let aborted = harness.abortTasks(targetID: 0, lun: 0)
        #expect(aborted == 1)
        #expect(harness.slotState(at: 0) == .free)
        #expect(box3.withLock { $0 }?.completionStatus == DriverKitParallelTaskResponse.statusDeliveryFailure)
    }

    @Test("100,000-task zero-leak soak test across all 256 ring slots")
    func hundredThousandTaskZeroLeakSoak() async throws {
        let harness = DriverKitVirtualController()
        harness.publishLUN(blockSize: 4096, blockCount: 1_048_576)
        let totalTasks = 100_000
        let batchSize = 256
        let readCDB = makeRead16CDB(lba: 0, blocks: 1)

        let completedCallbacks = LockedBox<Int>(0)
        for batchStart in stride(from: 0, to: totalTasks, by: batchSize) {
            let count = min(batchSize, totalTasks - batchStart)
            for idx in 0 ..< count {
                harness.submitParallelTask(
                    DriverKitParallelTaskRequest(
                        controllerTaskID: UInt64(batchStart + idx + 1),
                        cdb: readCDB,
                        requestedTransferCount: 4096
                    )
                ) { resp in
                    if resp.completionStatus == DriverKitParallelTaskResponse.statusGood {
                        completedCallbacks.withLock { $0 += 1 }
                    }
                }
            }
            while let fetched = harness.fetchPendingTask() {
                harness.completeTask(taskTag: fetched.taskTag, scsiStatus: 0x00, dataLength: 4096)
            }
        }

        let stats = harness.getStats()
        #expect(completedCallbacks.withLock { $0 } == totalTasks)
        #expect(stats.parked == UInt64(totalTasks))
        #expect(stats.fetched == UInt64(totalTasks))
        #expect(stats.completed == UInt64(totalTasks))
        #expect(stats.parkFull == 0)
        #expect(stats.inflight == 0)
        #expect(stats.zombies == 0)
        for slotIdx in 0 ..< DriverKitVirtualController.slotCount {
            #expect(harness.slotState(at: slotIdx) == .free)
        }
    }

    @Test("Single-writer LUN exclusivity prevents simultaneous FSKit and DriverKit claims on the same LUN")
    func singleWriterLUNExclusivityBetweenFSKitAndDriverKit() async throws {
        let registry = LUNExclusiveClaimRegistry()
        let backend = MockStorageBackend(blockSize: 4096, blockCount: 256)
        let engine = BlockStorageEngine(backend: backend)
        let harness = DriverKitVirtualController()
        let iqn = "iqn.2026-04.io.wangan.xvolume:exclusive-lun"

        // 1. FSKit claims (iqn, lun 0) first
        _ = try registry.acquire(targetIQN: iqn, lun: 0, frontend: .fskit, ownerID: "fskit-volume-1")

        // 2. DriverKit bridge attempting to attach to the same (iqn, lun 0) must fail with unitAlreadyClaimed
        let bridge = DriverKitSharedMemoryBridge(
            controller: harness,
            engine: engine,
            targetIQN: iqn,
            lun: 0,
            ownerID: "driverkit-bridge-1",
            claimRegistry: registry
        )
        await #expect(throws: DriverKitControllerError.self) {
            _ = try await bridge.attachAndPublish()
        }

        // 3. Once FSKit releases its claim, DriverKit can attach and publish
        registry.release(targetIQN: iqn, lun: 0, ownerID: "fskit-volume-1")
        let claim = try await bridge.attachAndPublish()
        #expect(claim.frontend == .driverKit)

        // 4. While DriverKit holds the claim, FSKit cannot re-acquire it
        #expect(throws: DriverKitControllerError.self) {
            _ = try registry.acquire(targetIQN: iqn, lun: 0, frontend: .fskit, ownerID: "fskit-volume-2")
        }

        await bridge.detach()
        #expect(registry.activeClaim(targetIQN: iqn, lun: 0) == nil)
    }

    @Test("Real DriverKit ABI contract: clang -fsyntax-only on xVolumeUserClientShared.h, DextWireABI parity, and xVolumeDext.cpp safety invariants")
    func realDriverKitABIAndSourceContractVerification() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sharedHeaderURL = repoRoot.appendingPathComponent("apps/Shared/xVolumeUserClientShared.h")
        let dextSourceURL = repoRoot.appendingPathComponent("apps/xVolumeDext/xVolumeDext.cpp")

        #expect(FileManager.default.fileExists(atPath: sharedHeaderURL.path))
        #expect(FileManager.default.fileExists(atPath: dextSourceURL.path))

        // 1. Compile apps/Shared/xVolumeUserClientShared.h with clang++ -std=c++17 -fsyntax-only
        //    to execute all C++ static_assert ABI layout checks.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        proc.arguments = [
            "-x", "c++",
            "-std=c++17",
            "-fsyntax-only",
            "-Wall",
            "-Wextra",
            sharedHeaderURL.path,
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let clangErr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "clang -fsyntax-only failed: \(clangErr)")

        // 2. Verify DextWireABI and selector/scalar constants match xVolumeUserClientShared.h
        #expect(DextWireABI.ringSlotCount == 256)
        #expect(DextWireABI.maxAdvertisedTaskCount == 192)
        #expect(DextWireABI.slotPayloadBytes == 65_536)
        #expect(DextWireABI.dataRegionBytes == 16 * 1024 * 1024)
        #expect(DextWireABI.softwareIOMaxSegmentCount == 16)
        #expect(DextWireABI.pre27_3SafeMaxSegmentCount == 2)
        #expect(DextWireABI.maxSegmentCount == 16)
        #expect(DextWireABI.maxSegmentByteCount == 65_536)
        #expect(DextWireABI.maxTransferByteCount == 65_536)
        #expect(DextWireABI.ringHeaderBytes == 64)
        #expect(DextWireABI.requestSlotBytes == 56)
        #expect(DextWireABI.completionSlotBytes == 120)

        #expect(DextSelector.publishLUN == 0)
        #expect(DextSelector.unpublishLUN == 1)
        #expect(DextSelector.setRingBuffer == 2)
        #expect(DextSelector.fetchTask == 3)
        #expect(DextSelector.completeTask == 4)
        #expect(DextSelector.teardownNub == 5)
        #expect(DextSelector.getStats == 6)
        #expect(DextSelector.fetchTaskBatch == 7)
        #expect(DextSelector.completeTaskBatch == 8)
        #expect(DextSelector.armTaskNotify == 9)
        #expect(FetchScalar.count == 9)
        #expect(CompleteScalar.count == 4)
        #expect(StatsScalar.count == 12)

        // 3. Verify apps/xVolumeDext/xVolumeDext.cpp and xVolumeUserClient.cpp enforce real-daemon defaults,
        //    arenaMD release, non-truncating transfer checks, CompleteTaskFromDaemon forwarding,
        //    and kSlotZombie quarantine retention until matching CompleteTaskFromDaemonEx or disconnect.
        let userClientURL = repoRoot.appendingPathComponent("apps/xVolumeDext/xVolumeUserClient.cpp")
        let dextSource = try String(contentsOf: dextSourceURL, encoding: .utf8)
        let userClientSource = try String(contentsOf: userClientURL, encoding: .utf8)
        #expect(dextSource.contains("#if defined(XVOLUME_DEXT_SCRATCH_DISK) && !defined(XVOLUME_DEXT_RAM_DISK)"))
        #expect(dextSource.contains("#ifndef XVOLUME_DEXT_RAM_DISK\n#define XVOLUME_DEXT_RAM_DISK 0"))
        #expect(dextSource.contains("#if defined(XVOLUME_DEXT_FIXED_DISK_PROBE) && !defined(XVOLUME_DEXT_PREPUBLISH_MEDIA)"))
        #expect(dextSource.contains("#ifndef XVOLUME_DEXT_PREPUBLISH_MEDIA\n#define XVOLUME_DEXT_PREPUBLISH_MEDIA 0"))
        #expect(dextSource.contains("OSSafeReleaseNULL(ivars->arenaMD);"))
        #expect(!dextSource.contains("if (length > avail) length = avail;"))
        #expect(dextSource.contains("if (length > avail || length > maxTransferBytes || length > kXVolumeSlotPayloadBytes)"))
        #expect(dextSource.contains("if (segmentTruncated || length > avail)"))
        #expect(dextSource.contains("SetConstraint(byteLimits, kIOMaximumByteCountReadKey, limits.maxTransferBytes, 64)"))
        #expect(dextSource.contains("SetConstraint(byteLimits, kIOMaximumByteCountWriteKey, limits.maxTransferBytes, 64)"))
        #expect(dextSource.contains("SetConstraint(constraints, kIOMaximumSegmentCountReadKey, limits.maxSegmentCount, 32)"))
        #expect(dextSource.contains("SetConstraint(constraints, kIOMaximumSegmentCountWriteKey, limits.maxSegmentCount, 32)"))
        #expect(dextSource.contains("SetProperties(byteLimits)"))
        #expect(dextSource.contains("*count = kXVolumeMaxAdvertisedTaskCount;"))
        #expect(dextSource.contains("CompleteTaskFromDaemonEx(taskTag, scsiStatus, dataLength, 0);"))
        #expect(!dextSource.contains("if (tick - t->zombieTick >= kWatchdogTimeoutTicks)"))
        #expect(userClientSource.contains("ivars->holdsDaemonSession = true;"))
        #expect(userClientSource.contains("if (ivars->controller != nullptr && (ivars->didPublish || ivars->holdsDaemonSession))"))
        #expect(userClientSource.contains("VerifyTrustedPeerEntitlements(this)"))
        #expect(userClientSource.contains("return kIOReturnNotPermitted;"))

        // 4. Verify entitlements files via structured PropertyList parsing (not raw comment text):
        //    xVolumeDext.entitlements MUST NOT contain allow-any-userclient-access,
        //    and apps/xvold/xvold.entitlements MUST only grant userclient-access to io.wangan.xvolume.dext.
        let dextEntitlementsURL = repoRoot.appendingPathComponent("apps/xVolumeDext/xVolumeDext.entitlements")
        let xvoldEntitlementsURL = repoRoot.appendingPathComponent("apps/xvold/xvold.entitlements")
        let dextInfoPlistURL = repoRoot.appendingPathComponent("apps/xVolumeDext/Info.plist")

        let dextPlist = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: dextEntitlementsURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        let xvoldPlist = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: xvoldEntitlementsURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        let infoPlist = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: dextInfoPlistURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )

        #expect(dextPlist["com.apple.developer.driverkit.allow-any-userclient-access"] == nil)
        #expect(xvoldPlist["com.apple.developer.driverkit.allow-any-userclient-access"] == nil)
        let allowedDexts = try #require(
            xvoldPlist["com.apple.developer.driverkit.userclient-access"] as? [String]
        )
        #expect(allowedDexts == ["io.wangan.xvolume.dext"])
        #expect(allowedDexts.allSatisfy { !$0.contains("*") })

        let personalities = try #require(infoPlist["IOKitPersonalities"] as? [String: Any])
        let controllerPersonality = try #require(personalities["xVolumeController"] as? [String: Any])
        let userClientProps = try #require(controllerPersonality["UserClientProperties"] as? [String: Any])
        let serviceDextEntitlements = try #require(
            userClientProps["IOServiceDEXTEntitlements"] as? [String]
        )
        #expect(serviceDextEntitlements == ["com.apple.developer.driverkit.userclient-access"])
        #expect((infoPlist["CFBundleIdentifier"] as? String) == "io.wangan.xvolume.dext")
        #expect(DextWireABI.dextBundleID == "io.wangan.xvolume.dext")
        #expect(DextWireABI.userClientAccessEntitlementKey == "com.apple.developer.driverkit.userclient-access")

        // 5. Verify TN3125 app-like daemon bundle Info.plist and project.yml target contract
        let xvoldInfoPlistURL = repoRoot.appendingPathComponent("apps/xvold/Info.plist")
        let xvoldInfoPlist = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: xvoldInfoPlistURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        #expect((xvoldInfoPlist["CFBundleIdentifier"] as? String) == "$(PRODUCT_BUNDLE_IDENTIFIER)")
        #expect((xvoldInfoPlist["CFBundleExecutable"] as? String) == "$(EXECUTABLE_NAME)")
        #expect((xvoldInfoPlist["CFBundlePackageType"] as? String) == "APPL")
        #expect((xvoldInfoPlist["LSBackgroundOnly"] as? Bool) == true)

        let projectYMLURL = repoRoot.appendingPathComponent("apps/project.yml")
        let projectYML = try String(contentsOf: projectYMLURL, encoding: .utf8)
        #expect(projectYML.contains("xVolumeDaemonBundle:"))
        #expect(projectYML.contains("PRODUCT_BUNDLE_IDENTIFIER: io.wangan.xvolume.daemon"))
        #expect(projectYML.contains("INFOPLIST_FILE: xvold/Info.plist"))
    }

    @Test("DriverKit safety policy rejects unsupported hosts and executes the actual C++ completion regression")
    func driverKitSafetyPolicyPanicRegression() throws {
        #expect(NativeBackendSafetyError.unsupportedHost == DriverKitSafetyError.unsupportedHost)
        #expect(NativeBackendSafetyPolicy.supportsHost(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
            isVirtualMachine: false
        ))
        for (major, minor, expected) in [(26, 6, false), (27, 0, false), (27, 2, false), (27, 3, true), (28, 0, true)] {
            let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
            #expect(DriverKitSafetyPolicy.supportsHost(version, isVirtualMachine: false) == expected)
            #expect(DriverKitSafetyPolicy.supportsHost(version, isVirtualMachine: true) == expected)
            let expectedDevUnmounted = major >= 27
            let expectedDevAutomountBareMetal = expected
            let expectedDevAutomountVM = major >= 27
            #expect(DriverKitSafetyPolicy.supportsHost(
                version, allowExplicit27_2Host: true, allowApfsAutomount: false, isVirtualMachine: false
            ) == expectedDevUnmounted)
            #expect(DriverKitSafetyPolicy.supportsHost(
                version, allowExplicit27_2Host: true, allowApfsAutomount: true, isVirtualMachine: false
            ) == expectedDevAutomountBareMetal)
            #expect(DriverKitSafetyPolicy.supportsHost(
                version, allowExplicit27_2Host: true, allowApfsAutomount: true, isVirtualMachine: true
            ) == expectedDevAutomountVM)
            if !expected {
                #expect(throws: DriverKitSafetyError.unsupportedHost) {
                    try DriverKitSafetyPolicy.requireSupportedHost(version, isVirtualMachine: false)
                }
                #expect(throws: DriverKitSafetyError.unsupportedHost) {
                    try DriverKitSafetyPolicy.requireSupportedHost(version, isVirtualMachine: true)
                }
            }
            if !expectedDevUnmounted {
                #expect(throws: DriverKitSafetyError.unsupportedHost) {
                    try DriverKitSafetyPolicy.requireSupportedHost(
                        version, allowExplicit27_2Host: true, allowApfsAutomount: false, isVirtualMachine: false
                    )
                }
            }
            if major == 27 && minor < 3 {
                #expect(throws: DriverKitSafetyError.bareMetal27_2ApfsAutomountForbidden) {
                    try DriverKitSafetyPolicy.requireSupportedHost(
                        version, allowExplicit27_2Host: true, allowApfsAutomount: true, isVirtualMachine: false
                    )
                }
                try DriverKitSafetyPolicy.requireSupportedHost(
                    version, allowExplicit27_2Host: true, allowApfsAutomount: true, isVirtualMachine: true
                )
            }
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [root.appendingPathComponent("scripts/tests/test_dext_completion.py").path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(String(decoding: data, as: UTF8.self))")
    }

    @Test("DriverKit peer authorization logic model: exact production C++ functions + Start/CopyClientMemoryForType/ExternalMethod with fake OS types (not real DriverKit SDK or loaded kernel peer)")
    func driverKitUserClientPeerAuthorizationModelVerification() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let userClientCPP = repoRoot.appendingPathComponent("apps/xVolumeDext/xVolumeUserClient.cpp")
        let sharedDir = repoRoot.appendingPathComponent("apps/Shared")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-dext-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Extract the exact production implementation from `struct xVolumeUserClient_IVars` through EOF
        // in `apps/xVolumeDext/xVolumeUserClient.cpp` and compile it with `-Wall -Wextra -Werror` against
        // explicit fake OSContainer/IOUserClient types.
        // Scope note: This verifies C++ branch/ownership/gate logic only; real `DriverKit27.0.sdk` + `iig`
        // compilation runs in the CI `DriverKit dext build` job, and real loaded-kernel peer tests
        // remain PENDING Apple DriverKit entitlement provisioning.
        let fullSource = try String(contentsOf: userClientCPP, encoding: .utf8)
        let marker = "struct xVolumeUserClient_IVars"
        let startRange = try #require(fullSource.range(of: marker), "Missing \(marker) in xVolumeUserClient.cpp")
        let exactProductionBody = String(fullSource[startRange.lowerBound...])

        let modelCPP = """
        #include <cstdint>
        #include <cstdio>
        #include <cstdlib>
        #include <cstring>
        #include <string>
        #include <map>
        #include <vector>
        #include <initializer_list>
        #include "xVolumeUserClientShared.h"

        #define Log(fmt, ...) do {} while (0)
        using kern_return_t = int;
        constexpr kern_return_t kIOReturnSuccess = 0;
        constexpr kern_return_t kIOReturnNoMemory = 0x2bd;
        constexpr kern_return_t kIOReturnNoDevice = 0x2c0;
        constexpr kern_return_t kIOReturnBadArgument = 0x2c2;
        constexpr kern_return_t kIOReturnUnsupported = 0x2c7;
        constexpr kern_return_t kIOReturnNotPrivileged = 0x2c1;
        constexpr kern_return_t kIOReturnNotPermitted = 0x2e2;
        using IOUserClientAsyncArgumentsArray = uint64_t[16];

        struct OSObject {
            int retains = 0;
            int releases = 0;
            virtual ~OSObject() = default;
            void retain() { ++retains; }
            void release() { ++releases; }
        };
        struct OSAction : OSObject {};
        struct OSString : OSObject {
            std::string value;
            explicit OSString(const char* s): value(s ? s : "") {}
            bool isEqualTo(const char* s) const { return s != nullptr && value == s; }
        };
        struct OSBoolean : OSObject {};
        struct OSNumber : OSObject {};
        struct OSArray : OSObject {
            std::vector<OSObject*> values;
            OSArray(std::initializer_list<OSObject*> v): values(v) {}
            uint32_t getCount() const { return static_cast<uint32_t>(values.size()); }
            OSObject* getObject(uint32_t i) const { return i < values.size() ? values[i] : nullptr; }
        };
        struct OSDictionary : OSObject {
            std::map<std::string, OSObject*> values;
            OSDictionary() = default;
            OSDictionary(const char* key, OSObject* value) { values.emplace(key, value); }
            OSObject* getObject(const char* key) const {
                if (!key) return nullptr;
                auto i = values.find(key);
                return i == values.end() ? nullptr : i->second;
            }
        };
        struct IOMemoryDescriptor : OSObject {};
        struct IOBufferMemoryDescriptor : IOMemoryDescriptor {};
        struct IOService : OSObject {
            virtual bool init() { return true; }
            virtual void free() {}
            kern_return_t Start(IOService*, int) { return kIOReturnSuccess; }
            kern_return_t Stop(IOService*, int) { return kIOReturnSuccess; }
        };
        struct IOUserClientMethodArguments {
            const uint64_t* scalarInput = nullptr;
            uint32_t scalarInputCount = 0;
            uint64_t* scalarOutput = nullptr;
            uint32_t scalarOutputCount = 0;
            OSAction* completion = nullptr;
        };
        struct IOUserClientMethodDispatch {};
        struct IOUserClient : IOService {
            OSDictionary* entitlementResponse = nullptr;
            kern_return_t entitlementStatus = kIOReturnSuccess;
            uint32_t asyncCompletionCalls = 0;
            kern_return_t lastAsyncStatus = kIOReturnSuccess;
            IOUserClient() = default;
            IOUserClient(OSDictionary* r, kern_return_t s): entitlementResponse(r), entitlementStatus(s) {}
            kern_return_t CopyClientEntitlements(OSDictionary** out) {
                *out = entitlementResponse;
                return entitlementStatus;
            }
            virtual void AsyncCompletion(OSAction*, kern_return_t status, const IOUserClientAsyncArgumentsArray, uint32_t) {
                ++asyncCompletionCalls;
                lastAsyncStatus = status;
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
            uint32_t publishedBlockSize = 0;
            uint64_t publishedBlockCount = 0;
            uint32_t abortCount = 0;
            uint32_t completedCount = 0;
            bool armReturnsArmed = true;
            uint32_t armCalls = 0;
            uint32_t disarmCalls = 0;
            IOBufferMemoryDescriptor* CopyPayloadArena() { return &arena; }
            bool safeDataBuffers = true;
            bool SupportsSafeDataBuffers() { return safeDataBuffers; }
            void SetLUNGeometry(uint32_t bs, uint64_t bc) { publishedBlockSize = bs; publishedBlockCount = bc; }
            void CopyStats(uint64_t* out, uint32_t count) {
                for (uint32_t i = 0; i < count; ++i) out[i] = 100 + i;
            }
            bool FetchPendingTask(uint64_t* tag, uint32_t* slot, uint32_t* tgt, uint32_t* lun,
                                  uint32_t* dir, uint32_t* len, uint64_t* cdbL, uint64_t* cdbH, uint32_t* cdbLen) {
                *tag = 42; *slot = 1; *tgt = 0; *lun = 0; *dir = 1; *len = 4096; *cdbL = 0x88; *cdbH = 0; *cdbLen = 16;
                return true;
            }
            bool ArmTaskNotification(IOUserClient*, OSAction*) {
                ++armCalls;
                return armReturnsArmed;
            }
            void DisarmTaskNotification(IOUserClient*) { ++disarmCalls; }
            void AbortAllParkedTasks(const char*) { ++abortCount; }
            void CompleteTaskFromDaemonEx(uint64_t, uint32_t, uint32_t, uint32_t) { ++completedCount; }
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

        \(exactProductionBody)

        int main() {
            int failures = 0, cases = 0;
            auto check = [&](const char* name, bool value) {
                ++cases;
                if (!value) ++failures;
                std::printf("%s=%s\\n", name, value ? "PASS" : "FAIL");
            };
            const char* key = kXVolumeUserClientAccessEntitlementKey;
            OSString exact(kXVolumeDextBundleID), other("com.example.other-initiator.dext"),
                     suffix("io.wangan.xvolume.dext.attacker"), arbitrary("unrelated.example.driver");
            OSBoolean boolean; OSNumber number;
            OSArray empty{}, right{&exact}, wrong{&other, &arbitrary}, mixed{&other, &boolean, &exact}, nested{&right};
            OSDictionary absent, stringYes(key, &exact), stringOther(key, &other), stringSuffix(key, &suffix),
                         booleanNo(key, &boolean), numberNo(key, &number), emptyNo(key, &empty),
                         arrayYes(key, &right), arrayWrong(key, &wrong), arrayMixed(key, &mixed),
                         nestedNo(key, &nested), unrelated("caller-supplied-id", &exact);

            // 1. Direct EntitlementsAuthorizeUserClient & VerifyTrustedPeerEntitlements (22 cases)
            check("null_dictionary_denied", !EntitlementsAuthorizeUserClient(nullptr));
            check("missing_key_denied", !EntitlementsAuthorizeUserClient(&absent));
            check("exact_string_allowed", EntitlementsAuthorizeUserClient(&stringYes));
            check("other_driver_id_denied", !EntitlementsAuthorizeUserClient(&stringOther));
            check("bundle_prefix_suffix_denied", !EntitlementsAuthorizeUserClient(&stringSuffix));
            check("boolean_denied", !EntitlementsAuthorizeUserClient(&booleanNo));
            check("number_denied", !EntitlementsAuthorizeUserClient(&numberNo));
            check("empty_array_denied", !EntitlementsAuthorizeUserClient(&emptyNo));
            check("exact_array_allowed", EntitlementsAuthorizeUserClient(&arrayYes));
            check("wrong_array_denied", !EntitlementsAuthorizeUserClient(&arrayWrong));
            check("array_containing_exact_id_allowed", EntitlementsAuthorizeUserClient(&arrayMixed));
            check("nested_array_denied", !EntitlementsAuthorizeUserClient(&nestedNo));
            check("untrusted_property_name_denied", !EntitlementsAuthorizeUserClient(&unrelated));
            check("null_client_denied", !VerifyTrustedPeerEntitlements(nullptr));

            IOUserClient nilSuccess(nullptr, kIOReturnSuccess), nilError(nullptr, kIOReturnNotPrivileged),
                         valid(&arrayYes, kIOReturnSuccess), invalid(&arrayWrong, kIOReturnSuccess),
                         failedWithDictionary(&arrayYes, kIOReturnNotPrivileged);
            check("success_with_null_dictionary_denied", !VerifyTrustedPeerEntitlements(&nilSuccess));
            check("failed_copy_denied", !VerifyTrustedPeerEntitlements(&nilError));
            check("copied_exact_entitlement_allowed", VerifyTrustedPeerEntitlements(&valid));
            check("success_copy_dictionary_released_once", arrayYes.releases == 1);
            check("copied_wrong_entitlement_denied", !VerifyTrustedPeerEntitlements(&invalid));
            check("denied_copy_dictionary_released_once", arrayWrong.releases == 1);
            check("failed_copy_with_dictionary_denied", !VerifyTrustedPeerEntitlements(&failedWithDictionary));
            check("failed_copy_dictionary_released_once", arrayYes.releases == 2);

            // 2. End-to-end xVolumeUserClient::Start_Impl / CopyClientMemoryForType_Impl / ExternalMethod / Stop_Impl gates
            xVolumeDext controller;
            {
                xVolumeUserClient unauthClient;
                check("unauth_init", unauthClient.init());
                unauthClient.entitlementResponse = &arrayWrong;
                unauthClient.entitlementStatus = kIOReturnSuccess;
                check("unauth_start_denied", unauthClient.Start_Impl(&controller) == kIOReturnNotPermitted);
                IOMemoryDescriptor* mem = nullptr;
                uint64_t opts = 0;
                check("unauth_memory_denied",
                      unauthClient.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts, &mem) == kIOReturnNotPermitted && mem == nullptr);
                uint64_t pubIn[2] = {4096, 1024};
                IOUserClientMethodArguments args{pubIn, 2, nullptr, 0};
                check("unauth_external_method_denied",
                      unauthClient.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnNotPermitted &&
                      controller.publishedBlockSize == 0);
                unauthClient.free();
            }
            {
                xVolumeUserClient authClient;
                check("auth_init", authClient.init());
                authClient.entitlementResponse = &arrayYes;
                authClient.entitlementStatus = kIOReturnSuccess;
                check("auth_start_allowed", authClient.Start_Impl(&controller) == kIOReturnSuccess);
                IOMemoryDescriptor* mem = nullptr;
                uint64_t opts = 0;
                check("auth_memory_allowed",
                      authClient.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts, &mem) == kIOReturnSuccess &&
                      mem == &controller.arena);
                uint64_t pubIn[2] = {4096, 2048};
                IOUserClientMethodArguments args{pubIn, 2, nullptr, 0};
                controller.safeDataBuffers = false;
                check("authorized_peer_unsafe_data_path_denied",
                      authClient.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnUnsupported &&
                      controller.publishedBlockSize == 0);
                controller.safeDataBuffers = true;
                check("auth_publish_allowed",
                      authClient.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                      controller.publishedBlockSize == 4096 && controller.publishedBlockCount == 2048);
                // ArmTaskNotify validation: missing completion -> BadArgument; pending task -> immediate AsyncCompletion; idle -> armed.
                IOUserClientMethodArguments noCompArgs{nullptr, 0, nullptr, 0, nullptr};
                check("arm_notify_missing_completion_bad_arg",
                      authClient.ExternalMethod(kXVolumeUserClientArmTaskNotify, &noCompArgs, nullptr, nullptr, nullptr) == kIOReturnBadArgument);
                OSAction wakeAct;
                IOUserClientMethodArguments armArgs{nullptr, 0, nullptr, 0, &wakeAct};
                controller.armReturnsArmed = false;
                check("arm_notify_immediate_wake_when_pending",
                      authClient.ExternalMethod(kXVolumeUserClientArmTaskNotify, &armArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                      authClient.asyncCompletionCalls == 1 && authClient.lastAsyncStatus == kIOReturnSuccess);
                controller.armReturnsArmed = true;
                check("arm_notify_arms_when_idle",
                      authClient.ExternalMethod(kXVolumeUserClientArmTaskNotify, &armArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                      authClient.asyncCompletionCalls == 1 && controller.armCalls == 2);
                // Revoke entitlement mid-session: subsequent ExternalMethod & CopyClientMemoryForType must fail-closed
                authClient.entitlementResponse = &absent;
                check("revoked_external_method_denied",
                      authClient.ExternalMethod(kXVolumeUserClientUnpublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
                check("revoked_memory_denied",
                      authClient.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts, &mem) == kIOReturnNotPermitted);
                check("auth_stop_cleans_up",
                      authClient.Stop_Impl(&controller) == kIOReturnSuccess &&
                      controller.abortCount == 1 && controller.publishedBlockSize == 0);
                check("auth_stop_disarms_notification", controller.disarmCalls >= 1);
                authClient.free();
            }

            std::printf("cases=%d failures=%d\\n", cases, failures);
            return failures ? 2 : 0;
        }
        """

        let harnessFile = tempDir.appendingPathComponent("driverkit_auth_model.cpp")
        try modelCPP.write(to: harnessFile, atomically: true, encoding: .utf8)
        let binFile = tempDir.appendingPathComponent("driverkit_auth_model_bin")
        let compileLogFile = tempDir.appendingPathComponent("compile.log")
        let runOutFile = tempDir.appendingPathComponent("run.out")
        let runErrFile = tempDir.appendingPathComponent("run.err")
        FileManager.default.createFile(atPath: compileLogFile.path, contents: nil)
        FileManager.default.createFile(atPath: runOutFile.path, contents: nil)
        FileManager.default.createFile(atPath: runErrFile.path, contents: nil)

        let compileProc = Process()
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/clang++")
        compileProc.arguments = [
            "-std=c++17",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-I\(sharedDir.path)",
            harnessFile.path,
            "-o", binFile.path,
        ]
        let compileLogHandle = try FileHandle(forWritingTo: compileLogFile)
        compileProc.standardOutput = compileLogHandle
        compileProc.standardError = compileLogHandle
        try compileProc.run()
        compileProc.waitUntilExit()
        try? compileLogHandle.close()
        let errText = (try? String(contentsOf: compileLogFile, encoding: .utf8)) ?? ""
        try #require(compileProc.terminationStatus == 0, "clang++ DriverKit auth model compile failed: \(errText)")
        try #require(FileManager.default.isExecutableFile(atPath: binFile.path), "Compiled binary missing at \(binFile.path)")

        let runProc = Process()
        runProc.executableURL = binFile
        let runOutHandle = try FileHandle(forWritingTo: runOutFile)
        let runErrHandle = try FileHandle(forWritingTo: runErrFile)
        runProc.standardOutput = runOutHandle
        runProc.standardError = runErrHandle
        try runProc.run()
        runProc.waitUntilExit()
        try? runOutHandle.close()
        try? runErrHandle.close()
        let outText = (try? String(contentsOf: runOutFile, encoding: .utf8)) ?? ""
        let runErrText = (try? String(contentsOf: runErrFile, encoding: .utf8)) ?? ""
        #expect(runProc.terminationStatus == 0, "DriverKit peer auth model binary failed: \(runErrText)")
        #expect(outText.contains("cases=38 failures=0"))

        // Compile the same production functions with the explicit development
        // opt-in too. This models policy, not OS validation of signatures or
        // profiles; physical positive/forged-identity peers remain mandatory.
        let developmentMain = """
        int main() {
            int cases = 0, failures = 0;
            auto check = [&](const char* name, bool ok) {
                ++cases;
                if (!ok) { ++failures; std::printf("FAIL %s\\n", name); }
            };
            OSString team(kXVolumeUserClientTeamID), app(kXVolumeUserClientAppID);
            OSString otherTeam("0000000000"), otherApp("TEAM123456.io.wangan.xvolume");
            OSString suffix("TEAM123456.io.wangan.xvolume.daemon.evil");
            OSBoolean boolean;
            OSDictionary valid, absent;
            valid.values["com.apple.developer.team-identifier"] = &team;
            valid.values["com.apple.application-identifier"] = &app;
            check("exact_dev_identity", EntitlementsAuthorizeUserClient(&valid));
            check("null", !EntitlementsAuthorizeUserClient(nullptr));
            check("missing", !EntitlementsAuthorizeUserClient(&absent));
            auto wrong = valid;
            wrong.values.erase("com.apple.developer.team-identifier");
            check("missing_team", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values.erase("com.apple.application-identifier");
            check("missing_app", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["com.apple.developer.team-identifier"] = &otherTeam;
            check("other_team", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["com.apple.application-identifier"] = &otherApp;
            check("same_team_other_app", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["com.apple.application-identifier"] = &suffix;
            check("suffix", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["com.apple.application-identifier"] = &boolean;
            check("non_string_app", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["com.apple.developer.team-identifier"] = &boolean;
            check("non_string_team", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["application-identifier"] = &otherApp;
            check("conflicting_alias", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["application-identifier"] = &boolean;
            check("wrong_alias_type", !EntitlementsAuthorizeUserClient(&wrong));
            wrong = valid; wrong.values["application-identifier"] = &app;
            check("consistent_alias", EntitlementsAuthorizeUserClient(&wrong));
            OSString dext(kXVolumeDextBundleID);
            OSDictionary accessOnly(kXVolumeUserClientAccessEntitlementKey, &dext);
            check("userclient_access_cannot_bypass_dev_identity", !EntitlementsAuthorizeUserClient(&accessOnly));
            xVolumeUserClient client; xVolumeDext controller;
            check("init", client.init());
            client.entitlementResponse = &absent;
            check("start_denied", client.Start_Impl(&controller) == kIOReturnNotPermitted);
            client.entitlementResponse = &valid;
            check("start_allowed", client.Start_Impl(&controller) == kIOReturnSuccess);
            IOMemoryDescriptor* memory = nullptr; uint64_t options = 0;
            check("memory_allowed", client.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &options, &memory) == kIOReturnSuccess);
            uint64_t geometry[2] = {4096, 2048};
            IOUserClientMethodArguments args{geometry, 2, nullptr, 0};
            controller.safeDataBuffers = false;
            check("host_unsafe_data_path_denied", client.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnUnsupported && controller.publishedBlockSize == 0);
            controller.safeDataBuffers = true;
            check("publish_allowed", client.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            client.entitlementResponse = &absent;
            check("revoked_method_denied", client.ExternalMethod(kXVolumeUserClientUnpublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
            check("revoked_memory_denied", client.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &options, &memory) == kIOReturnNotPermitted);
            check("stop_cleanup", client.Stop_Impl(&controller) == kIOReturnSuccess && controller.abortCount == 1 && controller.publishedBlockSize == 0);
            client.free();
            // A statistics-only peer must not claim the mapped arena. Its
            // disconnect must preserve another daemon's published geometry.
            xVolumeUserClient owner;
            owner.entitlementResponse = &valid;
            check("owner_init_start", owner.init() && owner.Start_Impl(&controller) == kIOReturnSuccess);
            check("owner_maps", owner.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &options, &memory) == kIOReturnSuccess);
            check("owner_publishes", owner.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            xVolumeUserClient observer;
            check("observer_init", observer.init());
            observer.entitlementResponse = &valid;
            check("observer_start", observer.Start_Impl(&controller) == kIOReturnSuccess);
            check("second_mapping_denied", observer.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &options, &memory) == kIOReturnNotPermitted);
            check("second_publish_denied", observer.ExternalMethod(kXVolumeUserClientPublishLUN, &args, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
            uint64_t counters[kXVolumeStatsScalarCount] = {};
            IOUserClientMethodArguments statsArgs{nullptr, 0, counters, kXVolumeStatsScalarCount};
            check("observer_stats", observer.ExternalMethod(kXVolumeUserClientGetStats, &statsArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            check("observer_disconnect_preserves_owner", observer.Stop_Impl(&controller) == kIOReturnSuccess && controller.abortCount == 1 && controller.publishedBlockSize == 4096 && controller.publishedBlockCount == 2048);
            observer.free();
            check("owner_stop_releases", owner.Stop_Impl(&controller) == kIOReturnSuccess && controller.abortCount == 2 && controller.publishedBlockSize == 0);
            owner.free();
            xVolumeUserClient nextOwner; nextOwner.entitlementResponse = &valid;
            check("next_owner_can_map", nextOwner.init() && nextOwner.Start_Impl(&controller) == kIOReturnSuccess && nextOwner.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &options, &memory) == kIOReturnSuccess);
            check("next_owner_stops", nextOwner.Stop_Impl(&controller) == kIOReturnSuccess);
            nextOwner.free();
            std::printf("development cases=%d failures=%d\\n", cases, failures);
            return failures ? 2 : 0;
        }
        """
        let developmentCPP = modelCPP.replacingOccurrences(of: "int main() {", with: "int production_model_main() {")
            + developmentMain
        try developmentCPP.write(to: harnessFile, atomically: true, encoding: .utf8)
        let developmentCompile = Process()
        developmentCompile.executableURL = compileProc.executableURL
        developmentCompile.arguments = try #require(compileProc.arguments) + [
            "-DXVOLUME_TEAM_PINNED_USERCLIENT=1",
            "-DXVOLUME_USERCLIENT_TEAM_ID=\"TEAM123456\"",
        ]
        let developmentLog = Pipe()
        developmentCompile.standardOutput = developmentLog
        developmentCompile.standardError = developmentLog
        try developmentCompile.run()
        let developmentErrors = developmentLog.fileHandleForReading.readDataToEndOfFile()
        developmentCompile.waitUntilExit()
        try #require(developmentCompile.terminationStatus == 0,
                     "Dev authorization model compile: \(String(decoding: developmentErrors, as: UTF8.self))")
        let developmentRun = Process()
        developmentRun.executableURL = binFile
        let developmentOutput = Pipe()
        developmentRun.standardOutput = developmentOutput
        developmentRun.standardError = developmentOutput
        try developmentRun.run()
        let developmentResult = developmentOutput.fileHandleForReading.readDataToEndOfFile()
        developmentRun.waitUntilExit()
        let developmentText = String(decoding: developmentResult, as: UTF8.self)
        #expect(developmentRun.terminationStatus == 0, "\(developmentText)")
        #expect(developmentText.contains("development cases=35 failures=0"))
    }

    @Test("Real DextBridge + DaemonCore + BlockStorageEngine end-to-end 64KiB slot transfer, short-transfer rejection, exclusive claim, and taskTag trace correlation")
    func realDextBridgeDaemonCoreIntegration() async throws {
        let targetIQN = "iqn.2026-04.io.wangan.xvolume:dext-bridge-e2e"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 1024) // 4 MiB, 4096B blocks
        let targetTasks = LockedBox<[Task<Void, Never>]>([])
        let core = DaemonCore(
            initiatorName: "iqn.2026-04.io.wangan.xvolume:initiator-dext-e2e"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var targetConfig = MockTargetConfig()
            targetConfig.targetName = targetIQN
            let target = MockTarget(config: targetConfig, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }
        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        let transport = InMemoryDextTransport()
        defer { transport.close() }
        let bridge = DextBridge(
            transport: transport,
            maxInFlight: 8,
            taskTimeout: .seconds(5)
        )

        // Stage a 64 KiB WRITE(16) with FUA=1 in slot 0 (taskTag 1001),
        // followed by SYNCHRONIZE CACHE(16) (taskTag 1002),
        // a 64 KiB READ(16) into slot 1 (taskTag 1003),
        // and a short-mapped WRITE(16) (taskTag 1004: CDB asks for 64 KiB, mapped transferLength is 4096 B).
        var expectedPayload = Data(count: DextWireABI.slotPayloadBytes)
        for i in stride(from: 0, to: expectedPayload.count, by: 32) {
            expectedPayload[i] = UInt8((i / 32 + 0x5A) & 0xFF)
        }
        transport.writeSlot(slot: 0, data: expectedPayload)

        var sync16CDB = [UInt8](repeating: 0, count: 16)
        sync16CDB[0] = 0x91

        transport.enqueueTasks([
            FetchedTask(
                taskTag: 1001,
                slotIndex: 0,
                direction: DextDirection.write,
                transferLength: DextWireABI.slotPayloadBytes,
                cdb: makeWrite16CDB(lba: 4, blocks: 16, fua: true),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 1002,
                slotIndex: 2,
                direction: DextDirection.none,
                transferLength: 0,
                cdb: sync16CDB,
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 1003,
                slotIndex: 1,
                direction: DextDirection.read,
                transferLength: DextWireABI.slotPayloadBytes,
                cdb: makeRead16CDB(lba: 4, blocks: 16),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 1004,
                slotIndex: 3,
                direction: DextDirection.write,
                transferLength: 4096, // short mapping for 16 blocks (65,536 B)
                cdb: makeWrite16CDB(lba: 32, blocks: 16, fua: false),
                cdbLength: 16
            ),
        ])

        let runTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }

        // Wait until all 4 tasks are completed by DextBridge
        let deadline = ContinuousClock.now + .seconds(5)
        while transport.completedTasks().count < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Verify exclusive claim is held by .driverKit while bridge.run is active
        let activeClaim = core.claimRegistry.activeClaim(targetIQN: targetIQN, lun: 0)
        #expect(activeClaim?.frontend == .driverKit)
        #expect(throws: DriverKitControllerError.self) {
            _ = try core.claimRegistry.acquire(
                targetIQN: targetIQN,
                lun: 0,
                frontend: .fskit,
                ownerID: "fskit-contender"
            )
        }

        runTask.cancel()
        await runTask.value

        // Claim released on exit
        #expect(core.claimRegistry.activeClaim(targetIQN: targetIQN, lun: 0) == nil)

        // Verify publishLUN scalar was sent with (4096, 1024)
        let published = transport.publishedGeometry()
        #expect(published?.blockSize == 4096)
        #expect(published?.blockCount == 1024)

        let completions = transport.completedTasks()
        #expect(completions[1001]?.status == 0x00)
        #expect(completions[1001]?.dataLength == DextWireABI.slotPayloadBytes)
        #expect(completions[1002]?.status == 0x00)
        #expect(completions[1003]?.status == 0x00)
        #expect(completions[1003]?.dataLength == DextWireABI.slotPayloadBytes)
        #expect(transport.readSlot(slot: 1, length: DextWireABI.slotPayloadBytes) == expectedPayload)

        // Short transfer (1004) must fail with CHECK CONDITION (0x02) + senseLength 18 (key 0x05, asc 0x20)
        #expect(completions[1004]?.status == 0x02)
        #expect(completions[1004]?.senseLength == 18)
        let senseBytes = transport.readSlot(slot: 3, length: 18)
        #expect((senseBytes[2] & 0x0F) == 0x05)
        #expect(senseBytes[12] == 0x20)

        // Verify end-to-end trace correlation in BlockStorageEngine: requestID matches taskTag (1001, 1002, 1003)
        let engine = try await core.storageEngine(handle)
        let traces = engine.telemetry.recentRequestTraces()
        let traceIDs = Set(traces.map(\.requestID))
        #expect(traceIDs.contains(1001))
        #expect(traceIDs.contains(1002))
        #expect(traceIDs.contains(1003))
        for trace in traces where [1001, 1002, 1003].contains(trace.requestID) {
            #expect(trace.connectionGeneration >= 1)
            #expect(trace.frontendReceivedNanos <= trace.schedulerAdmittedNanos)
            #expect(trace.schedulerAdmittedNanos <= trace.transportDispatchedNanos)
            #expect(trace.transportDispatchedNanos <= trace.backendCompletedNanos)
            #expect(trace.backendCompletedNanos <= trace.frontendRepliedNanos)
        }
    }

    @Test("Arena copy failures and short copies fail once without writing partial data or waiting for watchdog")
    func arenaCopyFailuresCompletePromptly() async throws {
        let iqn = "iqn.2026-11.io.wangan.xvolume:arena-failure-regression"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 64)
        let targetTasks = LockedBox<[Task<Void, Never>]>([])
        let core = DaemonCore(initiatorName: "iqn.2026-11.io.wangan.xvolume:test") { _, _, _ in
            let (initiator, targetSide) = MemoryPipe.pair()
            var config = MockTargetConfig()
            config.targetName = iqn
            let target = MockTarget(config: config, disk: disk, transport: targetSide)
            let task = Task { await target.run() }
            targetTasks.withLock { $0.append(task) }
            return initiator
        }
        let handle = try await core.login(host: "mock", port: 3260, targetIQN: iqn, lun: 0)
        for (index, fault) in InMemoryDextTransport.CopyFault.allCases.filter({ $0 != .none }).enumerated() {
            let transport = InMemoryDextTransport(copyFault: fault)
            let write = fault == .fromUnavailable || fault == .fromShort
            transport.writeSlot(slot: 0, data: Data(repeating: 0xA5, count: 4096))
            let tag = UInt64(8000 + index)
            transport.enqueueTasks([FetchedTask(
                taskTag: tag, slotIndex: 0,
                direction: write ? DextDirection.write : DextDirection.read,
                transferLength: 4096,
                cdb: write ? makeWrite16CDB(lba: 10, blocks: 1) : makeRead16CDB(lba: 10, blocks: 1),
                cdbLength: 16
            )])
            let bridge = DextBridge(transport: transport, taskTimeout: .seconds(5))
            let pump = Task { await bridge.run(handle: handle, core: core) }
            let until = ContinuousClock.now + .milliseconds(500)
            while transport.completionCount(for: tag) == 0 && ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(2))
            }
            let beforeCancellation = transport.completedTasks()[tag]
            pump.cancel()
            await pump.value
            #expect(beforeCancellation?.status == 0x02, "fault \(fault) must fail before watchdog/cancellation")
            #expect(beforeCancellation?.dataLength == 0)
            #expect(transport.completionCount(for: tag) == 1)
            #expect(await disk.read(lba: 10, blocks: 1) == Data(count: 4096))
            transport.close()
        }
        try await core.logout(handle)
        for task in targetTasks.withLock({ $0 }) { task.cancel() }
    }

    @Test("DextBridge concurrency boundaries: timeout vs late read completion preserves recycled slot, and in-flight slot copy coordinates with close() unmap")
    func dextBridgeTimeoutSlotReuseAndCloseLeaseBoundaries() async throws {
        let targetIQN = "iqn.2026-04.io.wangan.xvolume:dext-race-boundaries"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
        // Seed LBA 10 with 0xAA so a slow read from LBA 10 returns 4096 bytes of 0xAA
        await disk.write(lba: 10, data: Data(repeating: 0xAA, count: 4096))

        let targetTasks = LockedBox<[Task<Void, Never>]>([])
        let core = DaemonCore(
            initiatorName: "iqn.2026-04.io.wangan.xvolume:initiator-race-test"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var targetConfig = MockTargetConfig()
            targetConfig.targetName = targetIQN
            targetConfig.faults.responseDelay = .milliseconds(80)
            let target = MockTarget(config: targetConfig, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0
        )
        defer {
            Task {
                try? await core.logout(handle)
                for t in targetTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        // Part 1: Timeout vs Late Read Completion -> Slot Reuse Protection
        let transport1 = InMemoryDextTransport()
        defer { transport1.close() }
        let recycledPayload = Data(repeating: 0xBB, count: 4096)
        let timeoutFiredAndRecycled = LockedBox<Bool>(false)
        transport1.setOnComplete { tag, record, tx in
            if tag == 2001 && record.status == 0x02 {
                // Immediately after timeout completes tag 2001 and stages sense into slot 0,
                // simulate the dext recycling slot 0 for a new write request with 0xBB!
                _ = tx.copyToSlot(0, data: recycledPayload)
                timeoutFiredAndRecycled.withLock { $0 = true }
            }
        }

        transport1.enqueueTasks([
            FetchedTask(
                taskTag: 2001,
                slotIndex: 0,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: makeRead16CDB(lba: 10, blocks: 1),
                cdbLength: 16
            )
        ])

        let bridge1 = DextBridge(
            transport: transport1,
            maxInFlight: 4,
            taskTimeout: .milliseconds(35)
        )
        let pumpTask1 = Task {
            await bridge1.run(handle: handle, core: core, publishLUN: true)
        }

        // Wait for timeout completion (at ~35ms) AND for the late read (at ~160ms) to finish and attempt its post-await path
        try await Task.sleep(for: .milliseconds(320))
        pumpTask1.cancel()
        _ = await pumpTask1.result

        #expect(timeoutFiredAndRecycled.withLock { $0 })
        #expect(transport1.completionCount(for: 2001) == 1)
        #expect(transport1.completedTasks()[2001]?.status == 0x02)
        // Crucial invariant: the late read of 0xAA must NOT overwrite recycled slot 0 (0xBB)!
        #expect(transport1.readSlot(slot: 0, length: 4096) == recycledPayload)

        // Part 2: In-Flight Slot Copy vs Explicit close() Lease Coordination
        let transport2 = InMemoryDextTransport()
        let copyEntered = LockedBox<Bool>(false)
        let allowCopyProceed = LockedBox<Bool>(false)
        let closeFinishedBeforeCopyExited = LockedBox<Bool>(false)
        let copyCompletedWhileOpen = LockedBox<Bool>(false)

        transport2.setOnCopyToSlot {
            copyEntered.withLock { $0 = true }
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while !allowCopyProceed.withLock({ $0 }), DispatchTime.now().uptimeNanoseconds < deadline {
                usleep(1_000)
            }
        }

        // Start a copyToSlot on a background thread that holds the arena lease
        let copyThreadTask = Task.detached {
            let copied = transport2.copyToSlot(2, data: Data(repeating: 0xCC, count: 4096))
            if copied == 4096 {
                copyCompletedWhileOpen.withLock { $0 = true }
            }
        }

        let waitDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while !copyEntered.withLock({ $0 }), DispatchTime.now().uptimeNanoseconds < waitDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(copyEntered.withLock { $0 })

        // Launch close() concurrently while copyToSlot is mid-lease
        let closeTask = Task.detached {
            transport2.close()
            closeFinishedBeforeCopyExited.withLock { $0 = (transport2.completedCopyToSlotCount() == 0) }
        }

        // Give close() 30ms to block on activeLeases > 0
        try await Task.sleep(for: .milliseconds(30))
        allowCopyProceed.withLock { $0 = true }
        await copyThreadTask.value
        await closeTask.value

        #expect(copyCompletedWhileOpen.withLock { $0 })
        #expect(!closeFinishedBeforeCopyExited.withLock { $0 })
        // After close() finishes, all slot operations safely return nil / 0 without touching unmapped memory
        #expect(transport2.copyToSlot(2, data: Data(repeating: 0xDD, count: 4096)) == nil)
        #expect(transport2.copyFromSlot(2, length: 4096) == nil)
        #expect(transport2.stageSense(slot: 2, key: 0x05, asc: 0x20, ascq: 0x00) == 0)

        // Part 3: Dext Watchdog Quarantine vs Paused/Slow Daemon + Concurrent Kernel WRITE
        // Verify that when the dext watchdog times out a Fetched READ (slot 0) and advances
        // across multiple watchdog cycles while DextBridge still holds the old taskTag,
        // slot 0 remains quarantined (.zombie), a new kernel WRITE is allocated to slot 1,
        // and when DextBridge wakes up and writes 0xAA into slot 0 before CompleteTaskFromDaemonEx,
        // slot 1's new WRITE payload (0xFF) is never overwritten and completes cleanly!
        let dextHarness = DriverKitVirtualController(
            config: DriverKitControllerConfig(watchdogTimeoutTicks: 4)
        )
        dextHarness.publishLUN(blockSize: 4096, blockCount: 256)

        // Kernel submits READ(16) of LBA 10 -> parks in slot 0
        let kernelReadResp = LockedBox<DriverKitParallelTaskResponse?>(nil)
        dextHarness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 3001,
                cdb: makeRead16CDB(lba: 10, blocks: 1),
                requestedTransferCount: 4096
            )
        ) { resp in
            kernelReadResp.withLock { $0 = resp }
        }
        #expect(dextHarness.slotState(at: 0) == .parked)

        let transport3 = InMemoryDextTransport(backingHarness: dextHarness)
        defer { transport3.close() }
        let bridge3 = DextBridge(
            transport: transport3,
            maxInFlight: 4,
            taskTimeout: .seconds(5)
        )
        let pumpTask3 = Task {
            await bridge3.run(handle: handle, core: core, publishLUN: false)
        }

        // Wait until DextBridge fetches the READ task (slot 0 transitions Parked -> Fetched),
        // while the target's 80ms responseDelay keeps the READ in-flight inside DextBridge!
        let fetchDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while dextHarness.slotState(at: 0) != .fetched, DispatchTime.now().uptimeNanoseconds < fetchDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(dextHarness.slotState(at: 0) == .fetched)

        // Simulate the dext watchdog advancing 12 ticks (3x watchdogTimeoutTicks) while DextBridge is still in-flight:
        // - At tick 4, slot 0 fails to the kernel with statusDeliveryFailure and enters .zombie quarantine.
        // - At ticks 8 and 12, slot 0 MUST remain .zombie (never expiring to .free while daemon is connected!).
        dextHarness.advanceWatchdog(ticks: 12)
        #expect(dextHarness.slotState(at: 0) == .zombie)
        #expect(kernelReadResp.withLock { $0 }?.completionStatus == DriverKitParallelTaskResponse.statusDeliveryFailure)
        #expect(dextHarness.getStats().zombieExpired == 0)

        // While slot 0 is quarantined and DextBridge hasn't finished the old READ yet,
        // the kernel submits a new 4 KiB WRITE of 0xFF to LBA 20: it MUST be assigned slot 1!
        let freshWritePayload = Data(repeating: 0xFF, count: 4096)
        let kernelWriteResp = LockedBox<DriverKitParallelTaskResponse?>(nil)
        dextHarness.submitParallelTask(
            DriverKitParallelTaskRequest(
                controllerTaskID: 3002,
                cdb: makeWrite16CDB(lba: 20, blocks: 1, fua: true),
                requestedTransferCount: 4096,
                writePayload: freshWritePayload
            )
        ) { resp in
            kernelWriteResp.withLock { $0 = resp }
        }
        #expect(dextHarness.slotState(at: 0) == .zombie)

        // Wait for both the late READ (slot 0 -> zombieLate) and the new WRITE (slot 1 -> completed) to finish
        let settleDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while (dextHarness.getStats().zombieLate < 1 || dextHarness.getStats().completed < 1),
              DispatchTime.now().uptimeNanoseconds < settleDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        pumpTask3.cancel()
        _ = await pumpTask3.result

        #expect(dextHarness.getStats().zombieLate == 1)
        #expect(dextHarness.getStats().completed == 1)
        #expect(dextHarness.slotState(at: 0) == .free)
        #expect(dextHarness.slotState(at: 1) == .free)
        #expect(kernelWriteResp.withLock { $0 }?.completionStatus == DriverKitParallelTaskResponse.statusGood)
        // Verify that LBA 20 on the target disk received the exact 0xFF WRITE payload, uncorrupted by the late 0xAA READ!
        let writtenOnDisk = await disk.read(lba: 20, blocks: 1)
        #expect(writtenOnDisk == freshWritePayload)
    }

    @Test("DextWireABI pre-27.3 4KiB bounce-safe limits vs 27.3+ Software-IO 64KiB limits and bare-metal safety policy")
    func dextWireABITransferLimitsAndSafetyPolicy() {
        #expect(DextWireABI.pre27_3SafeMaxSegmentCount == 2)
        #expect(DextWireABI.pre27_3SafeMaxSegmentByteCount == 4096)
        #expect(DextWireABI.pre27_3SafeMaxTransferByteCount == 4096)
        #expect(DextWireABI.pre27_3SafeDMAAlignmentBytes == 1)
        #expect(DextWireABI.pre27_3SafeMinSegmentAlignmentBytes == 4096)
        #expect(DextWireABI.softwareIOMaxSegmentCount == 16)
        #expect(DextWireABI.maxSegmentByteCount == 65_536)
        #expect(DextWireABI.maxTransferByteCount == 65_536)
        #expect(DextWireABI.softwareIODMAAlignmentBytes == 1)
        #expect(DextWireABI.softwareIOMinSegmentAlignmentBytes == 1)
        #expect(DextWireABI.dmaSpecAlignmentPropertyKey == "XVolumeDMASpecAlignmentByteCount")
        #expect(DextWireABI.hbaDataAlignmentMask == 0xFFFF_FFFF_FFFF_F000)

        #expect(DextWireABI.effectiveMaxSegmentCount(softwareIOEnabled: false) == 2)
        #expect(DextWireABI.effectiveMaxTransferBytes(softwareIOEnabled: false) == 4096)
        #expect(DextWireABI.effectiveDMAAlignmentBytes(softwareIOEnabled: false) == 1)
        #expect(DextWireABI.effectiveMinSegmentAlignmentBytes(softwareIOEnabled: false) == 4096)
        #expect(DextWireABI.effectiveMaxSegmentCount(softwareIOEnabled: true) == 16)
        #expect(DextWireABI.effectiveMaxTransferBytes(softwareIOEnabled: true) == 65_536)
        #expect(DextWireABI.effectiveDMAAlignmentBytes(softwareIOEnabled: true) == 1)
        #expect(DextWireABI.effectiveMinSegmentAlignmentBytes(softwareIOEnabled: true) == 1)

        // build 9+ bare-metal < 27.3 controller preflight accepts coordinated S>=2, 4 KiB cap, minAlign=4096, dmaAlign=1
        #expect(DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 4096,
            maxByteWrite: 4096,
            maxSegByteRead: 4096,
            maxSegByteWrite: 4096,
            maxSegCountRead: 2,
            maxSegCountWrite: 2,
            minSegmentAlignment: 4096,
            dmaSpecAlignment: 1
        ))
        // Reject build 8 (maxSegCount == 1 -> XNU cluster_io w26 = 0 unsigned b.hs infinite alloc_io_buf loop)
        #expect(!DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 4096,
            maxByteWrite: 4096,
            maxSegByteRead: 4096,
            maxSegByteWrite: 4096,
            maxSegCountRead: 1,
            maxSegCountWrite: 1,
            minSegmentAlignment: 4096,
            dmaSpecAlignment: 1
        ))
        // Reject asymmetric segment counts
        #expect(!DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 4096,
            maxByteWrite: 4096,
            maxSegByteRead: 4096,
            maxSegByteWrite: 4096,
            maxSegCountRead: 2,
            maxSegCountWrite: 1,
            minSegmentAlignment: 4096,
            dmaSpecAlignment: 1
        ))
        // Reject build 7 (minSegmentAlignment == 1 -> +0x20 PyBytesObject direct UPL page-crossing leak)
        #expect(!DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 4096,
            maxByteWrite: 4096,
            maxSegByteRead: 4096,
            maxSegByteWrite: 4096,
            maxSegCountRead: 2,
            maxSegCountWrite: 2,
            minSegmentAlignment: 1,
            dmaSpecAlignment: 1
        ))
        // Reject build 6 (dmaSpecAlignment == 4096 -> fCopyMD 512 B GPT zero-clobber)
        #expect(!DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 4096,
            maxByteWrite: 4096,
            maxSegByteRead: 4096,
            maxSegByteWrite: 4096,
            maxSegCountRead: 2,
            maxSegCountWrite: 2,
            minSegmentAlignment: 4096,
            dmaSpecAlignment: 4096
        ))
        // Reject build 3 (64 KiB transfer size on < 27.3 -> IOMapper::gSystem multi-page truncation storm)
        #expect(!DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: 65_536,
            maxByteWrite: 65_536,
            maxSegByteRead: 65_536,
            maxSegByteWrite: 65_536,
            maxSegCountRead: 2,
            maxSegCountWrite: 2,
            minSegmentAlignment: 4096,
            dmaSpecAlignment: 1
        ))

        #expect(DextWireABI.vpdBlockLimitsMaxBlocks(maxTransferBytes: 4096, blockSize: 512) == 8)
        #expect(DextWireABI.vpdBlockLimitsMaxBlocks(maxTransferBytes: 4096, blockSize: 4096) == 1)
        #expect(DextWireABI.vpdBlockLimitsMaxBlocks(maxTransferBytes: 65_536, blockSize: 512) == 128)
        #expect(DextWireABI.vpdBlockLimitsMaxBlocks(maxTransferBytes: 65_536, blockSize: 4096) == 16)
        #expect(DextWireABI.vpdBlockLimitsMaxBlocks(maxTransferBytes: 512, blockSize: 4096) == 1)

        let macOS27_2 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)
        #expect(!DriverKitSafetyPolicy.supportsHost(
            macOS27_2,
            allowExplicit27_2Host: true,
            allowApfsAutomount: true,
            isVirtualMachine: false
        ))
        #expect(throws: DriverKitSafetyError.bareMetal27_2ApfsAutomountForbidden) {
            try DriverKitSafetyPolicy.requireSupportedHost(
                macOS27_2,
                allowExplicit27_2Host: true,
                allowApfsAutomount: true,
                isVirtualMachine: false
            )
        }
        #expect(DriverKitSafetyPolicy.supportsHost(
            macOS27_2,
            allowExplicit27_2Host: true,
            allowApfsAutomount: true,
            isVirtualMachine: true
        ))
        #expect(DriverKitSafetyPolicy.supportsHost(
            macOS27_2,
            allowExplicit27_2Host: true,
            allowApfsAutomount: true,
            allowBareMetal27_2Bounce4K: true,
            isVirtualMachine: false
        ))
        #expect(!DriverKitSafetyPolicy.supportsHost(
            macOS27_2,
            allowExplicit27_2Host: false,
            allowApfsAutomount: true,
            allowBareMetal27_2Bounce4K: true,
            isVirtualMachine: false
        ))
        #expect(throws: Never.self) {
            try DriverKitSafetyPolicy.requireSupportedHost(
                macOS27_2,
                allowExplicit27_2Host: true,
                allowApfsAutomount: true,
                allowBareMetal27_2Bounce4K: true,
                isVirtualMachine: false
            )
        }
    }

    @Test("Fail-closed write-through startup + enableBarrierManagedWriteCache preserves CDB FUA, SYNCHRONIZE CACHE barriers, and detach flush crash safety")
    func barrierManagedWriteCacheCrashConsistencyGate() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:barrier-write-cache-gate"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 64)
        let targetTasks = LockedBox<[Task<Void, Never>]>([])
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:initiator-barrier-gate",
            storageEngineConfig: BlockStorageEngineConfig(
                maxInFlightRequests: 128,
                maxInFlightBytes: 16 * 1024 * 1024,
                maxBufferedBytes: 32 * 1024 * 1024,
                enableReadCache: false
            )
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var targetConfig = MockTargetConfig()
            targetConfig.targetName = targetIQN
            let target = MockTarget(config: targetConfig, disk: disk, transport: targetSide)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return initiatorSide
        }
        defer {
            for t in targetTasks.withLock({ $0 }) { t.cancel() }
        }

        let handle = try await core.login(
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0,
            optimizeSequentialWrites: true,
            sequentialWriteMaxInFlightCommands: 16
        )

        let transport = InMemoryDextTransport()
        defer { transport.close() }
        let bridge = DextBridge(transport: transport, maxInFlight: 16, taskTimeout: .seconds(5))
        let pump = Task { await bridge.run(handle: handle, core: core, publishLUN: true) }

        let block0 = Data(repeating: 0xB0, count: 4096)
        let block1 = Data(repeating: 0xB1, count: 4096)
        let block2 = Data(repeating: 0xB2, count: 4096)
        let block3 = Data(repeating: 0xB3, count: 4096)
        transport.writeSlot(slot: 0, data: block0)
        transport.writeSlot(slot: 1, data: block1)
        transport.writeSlot(slot: 2, data: block2)
        transport.writeSlot(slot: 3, data: block3)

        // 1. Before enableBarrierManagedWriteCache: non-FUA CDB still executes fail-closed as FUA=1.
        transport.enqueueTasks([
            FetchedTask(
                taskTag: 9101,
                slotIndex: 0,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: makeWrite16CDB(lba: 0, blocks: 1, fua: false),
                cdbLength: 16
            )
        ])
        let d1 = ContinuousClock.now + .seconds(5)
        while transport.completionCount(for: 9101) == 0 && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedTasks()[9101]?.status == 0x00)
        #expect(await disk.fuaWrites == 1)
        #expect(await disk.cachedWrites == 0)
        #expect(await disk.crash() == 0)
        #expect(await disk.read(lba: 0, blocks: 1) == block0)

        let reportBeforeEnable = try await core.telemetryReport(handle)
        #expect(reportBeforeEnable.persistence.writeThroughEnabled)

        // 2. Enable barrier-managed write cache (simulating verified IORegistry WriteCacheState == true).
        try await core.enableBarrierManagedWriteCache(handle)
        let reportAfterEnable = try await core.telemetryReport(handle)
        #expect(!reportAfterEnable.persistence.writeThroughEnabled)

        var sync16CDB = [UInt8](repeating: 0, count: 16)
        sync16CDB[0] = 0x91
        transport.enqueueTasks([
            FetchedTask(
                taskTag: 9102,
                slotIndex: 1,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: makeWrite16CDB(lba: 1, blocks: 1, fua: false),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 9103,
                slotIndex: 2,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: makeWrite16CDB(lba: 2, blocks: 1, fua: true),
                cdbLength: 16
            ),
            FetchedTask(
                taskTag: 9104,
                slotIndex: 4,
                direction: DextDirection.none,
                transferLength: 0,
                cdb: sync16CDB,
                cdbLength: 16
            ),
        ])
        let d2 = ContinuousClock.now + .seconds(5)
        while (transport.completionCount(for: 9102) == 0 ||
               transport.completionCount(for: 9103) == 0 ||
               transport.completionCount(for: 9104) == 0) && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedTasks()[9102]?.status == 0x00)
        #expect(transport.completedTasks()[9103]?.status == 0x00)
        #expect(transport.completedTasks()[9104]?.status == 0x00)
        #expect(await disk.cachedWrites == 1)
        #expect(await disk.fuaWrites == 2)
        #expect(await disk.flushCount == 1)
        #expect(await disk.crash() == 0)
        #expect(await disk.read(lba: 1, blocks: 1) == block1)
        #expect(await disk.read(lba: 2, blocks: 1) == block2)

        // 3. Cached write followed by clean logout must execute final SYNCHRONIZE CACHE before logout.
        transport.enqueueTasks([
            FetchedTask(
                taskTag: 9105,
                slotIndex: 3,
                direction: DextDirection.write,
                transferLength: 4096,
                cdb: makeWrite16CDB(lba: 3, blocks: 1, fua: false),
                cdbLength: 16
            )
        ])
        let d3 = ContinuousClock.now + .seconds(5)
        while transport.completionCount(for: 9105) == 0 && ContinuousClock.now < d3 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedTasks()[9105]?.status == 0x00)
        // Under barrier-managed write-back coalescing (WCE=1), non-FUA 4 KiB
        // writes complete promptly and flush asynchronously to the target's
        // volatile cache after `extentIdleFlushAge` (4 ms). Wait for that
        // bounded flush before verifying cached-write delivery and clean logout.
        while await disk.cachedWrites < 2 && ContinuousClock.now < d3 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await disk.cachedWrites == 2)
        #expect(await disk.fuaWrites == 2)
        #expect(await bridge.failedTaskCount == 0)

        // 4. Verify live unpublish -> republish while pump is active (used by
        //    macOS 27.2 pre-IORPC probe read self-healing) and failedTaskCount
        //    tracking on non-GOOD task completions.
        try await bridge.unpublish()
        #expect(transport.publishedGeometry() == nil)
        try await bridge.publish(blockSize: 4096, blockCount: 64)
        #expect(transport.publishedGeometry()?.blockSize == 4096)
        #expect(transport.publishedGeometry()?.blockCount == 64)

        var badCDB = [UInt8](repeating: 0, count: 16)
        badCDB[0] = 0xFF
        transport.enqueueTasks([
            FetchedTask(
                taskTag: 9106,
                slotIndex: 5,
                direction: DextDirection.none,
                transferLength: 0,
                cdb: badCDB,
                cdbLength: 16
            )
        ])
        let d4 = ContinuousClock.now + .seconds(5)
        while transport.completionCount(for: 9106) == 0 && ContinuousClock.now < d4 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.completedTasks()[9106]?.status == 0x02)
        #expect(await bridge.failedTaskCount == 1)

        pump.cancel()
        await pump.value
        try await core.logout(handle)
        #expect(await disk.flushCount == 2)
        #expect(await disk.crash() == 0)
        #expect(await disk.read(lba: 3, blocks: 1) == block3)
    }
}

private final class InMemoryDextTransport: DextTaskTransport, @unchecked Sendable {
    enum CopyFault: CaseIterable { case none, toUnavailable, toShort, fromUnavailable, fromShort }
    struct CompletionRecord: Sendable, Equatable {
        let status: UInt8
        let dataLength: Int
        let senseLength: Int
    }

    let arenaSize: Int = DextWireABI.dataRegionBytes
    private let arena: UnsafeMutableRawPointer
    private let backingHarness: DriverKitVirtualController?
    private let copyFault: CopyFault
    private let gate = NSCondition()
    private var pending: [FetchedTask] = []
    private var completed: [UInt64: CompletionRecord] = [:]
    private var completionCounts: [UInt64: Int] = [:]
    private var failedCount: UInt64 = 0
    private var published: (blockSize: UInt64, blockCount: UInt64)?

    var failedTaskCompletions: UInt64 {
        gate.lock()
        defer { gate.unlock() }
        return failedCount
    }
    private var isOpen = true
    private var activeLeases = 0
    private var completedSlotCopies = 0
    private var onCompleteHook: (@Sendable (UInt64, CompletionRecord, InMemoryDextTransport) -> Void)?
    private var onCopyToSlotHook: (@Sendable () -> Void)?

    init(backingHarness: DriverKitVirtualController? = nil, copyFault: CopyFault = .none) {
        self.backingHarness = backingHarness
        self.copyFault = copyFault
        var addr: vm_address_t = 0
        let kr = vm_allocate(mach_task_self_, &addr, vm_size_t(DextWireABI.dataRegionBytes), VM_FLAGS_ANYWHERE)
        precondition(kr == KERN_SUCCESS && addr != 0)
        self.arena = UnsafeMutableRawPointer(bitPattern: UInt(addr))!
    }

    deinit {
        close()
    }

    private func withArenaLease<T>(_ body: () -> T) -> T? {
        gate.lock()
        guard isOpen else {
            gate.unlock()
            return nil
        }
        activeLeases += 1
        gate.unlock()
        defer {
            gate.lock()
            activeLeases -= 1
            if activeLeases == 0 {
                gate.broadcast()
            }
            gate.unlock()
        }
        return body()
    }

    func setOnComplete(_ hook: @escaping @Sendable (UInt64, CompletionRecord, InMemoryDextTransport) -> Void) {
        gate.lock()
        onCompleteHook = hook
        gate.unlock()
    }

    func setOnCopyToSlot(_ hook: @escaping @Sendable () -> Void) {
        gate.lock()
        onCopyToSlotHook = hook
        gate.unlock()
    }

    func enqueueTasks(_ tasks: [FetchedTask]) {
        gate.lock()
        pending.append(contentsOf: tasks)
        gate.unlock()
    }

    func writeSlot(slot: UInt64, data: Data) {
        _ = copyToSlot(slot, data: data)
    }

    func readSlot(slot: UInt64, length: Int) -> Data {
        copyFromSlot(slot, length: length) ?? Data()
    }

    func completedTasks() -> [UInt64: CompletionRecord] {
        gate.lock()
        defer { gate.unlock() }
        return completed
    }

    func completionCount(for tag: UInt64) -> Int {
        gate.lock()
        defer { gate.unlock() }
        return completionCounts[tag, default: 0]
    }

    func publishedGeometry() -> (blockSize: UInt64, blockCount: UInt64)? {
        gate.lock()
        defer { gate.unlock() }
        return published
    }

    func callScalar(_ selector: UInt32, input: [UInt64]) throws {
        guard withArenaLease({ () -> Bool in
            gate.lock()
            defer { gate.unlock() }
            if selector == DextSelector.publishLUN, input.count >= 2 {
                published = (input[0], input[1])
            } else if selector == DextSelector.unpublishLUN {
                published = nil
            }
            return true
        }) != nil else {
            throw DextBridgeError.notConnected
        }
    }

    func stats() throws -> DextStats {
        guard let doneCount = withArenaLease({ () -> UInt64 in
            gate.lock()
            defer { gate.unlock() }
            return UInt64(completed.count)
        }) else {
            throw DextBridgeError.notConnected
        }
        return DextStats(
            parked: doneCount,
            parkFull: 0,
            fetched: doneCount,
            completed: doneCount,
            watchdogFail: 0,
            aborted: 0,
            zombieLate: 0,
            zombieExpired: 0,
            inflight: 0,
            zombies: 0,
            watchdogTick: 1,
            truncated: 0
        )
    }

    func fetch() throws -> FetchedTask? {
        guard let result = withArenaLease({ () -> FetchedTask? in
            if let backingHarness {
                guard let ft = backingHarness.fetchPendingTask() else { return nil }
                return FetchedTask(
                    taskTag: ft.taskTag,
                    slotIndex: UInt64(ft.slotIndex),
                    targetID: ft.targetID,
                    lun: ft.lun,
                    direction: UInt64(ft.direction),
                    transferLength: ft.transferLength,
                    cdb: ft.cdb,
                    cdbLength: ft.cdbLength
                )
            }
            gate.lock()
            defer { gate.unlock() }
            guard !pending.isEmpty else { return nil }
            return pending.removeFirst()
        }) else {
            throw DextBridgeError.notConnected
        }
        return result
    }

    func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
        let record = CompletionRecord(status: status, dataLength: dataLength, senseLength: senseLength)
        var hook: (@Sendable (UInt64, CompletionRecord, InMemoryDextTransport) -> Void)?
        let recorded: Bool? = withArenaLease {
            if let backingHarness {
                backingHarness.completeTask(
                    taskTag: taskTag,
                    scsiStatus: status,
                    dataLength: dataLength,
                    senseLength: senseLength
                )
            }
            gate.lock()
            completed[taskTag] = record
            completionCounts[taskTag, default: 0] += 1
            if status != 0x00 {
                failedCount &+= 1
            }
            hook = onCompleteHook
            gate.unlock()
            return true
        }
        if recorded != nil {
            hook?(taskTag, record, self)
        }
    }

    private func slotOffset(for slot: UInt64) -> Int? {
        guard slot < UInt64(Int.max / DextWireABI.slotPayloadBytes) else { return nil }
        let offset = Int(slot) * DextWireABI.slotPayloadBytes
        guard offset >= 0, offset + DextWireABI.slotPayloadBytes <= arenaSize else { return nil }
        return offset
    }

    func isSlotValid(_ slot: UInt64) -> Bool {
        withArenaLease {
            slotOffset(for: slot) != nil
        } ?? false
    }

    func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
        if copyFault == .fromUnavailable { return nil }
        let count = max(0, min(length, DextWireABI.slotPayloadBytes) - (copyFault == .fromShort ? 1 : 0))
        return withArenaLease { () -> Data? in
            guard let offset = slotOffset(for: slot) else { return nil }
            guard count > 0 else { return Data() }
            if let backingHarness {
                return backingHarness.readArenaSlice(slotIndex: Int(slot), length: count)
            }
            return Data(bytes: arena.advanced(by: offset), count: count)
        } ?? nil
    }

    func completedCopyToSlotCount() -> Int {
        gate.lock()
        defer { gate.unlock() }
        return completedSlotCopies
    }

    func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
        if copyFault == .toUnavailable { return nil }
        let count = max(0, min(data.count, DextWireABI.slotPayloadBytes) - (copyFault == .toShort ? 1 : 0))
        return withArenaLease { () -> Int? in
            guard let offset = slotOffset(for: slot) else { return nil }
            let hook: (@Sendable () -> Void)? = {
                gate.lock()
                defer { gate.unlock() }
                return onCopyToSlotHook
            }()
            hook?()
            if let backingHarness {
                backingHarness.writeArenaSlice(slotIndex: Int(slot), data: Data(data.prefix(count)))
                gate.lock()
                completedSlotCopies += 1
                gate.unlock()
                return count
            }
            let dst = arena.advanced(by: offset)
            if count > 0 {
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        dst.copyMemory(from: base, byteCount: count)
                    }
                }
            }
            gate.lock()
            completedSlotCopies += 1
            gate.unlock()
            return count
        } ?? nil
    }

    func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int {
        withArenaLease { () -> Int in
            guard let offset = slotOffset(for: slot) else { return 0 }
            var sense = [UInt8](repeating: 0, count: 18)
            sense[0] = 0x70
            sense[2] = key & 0x0F
            sense[7] = 10
            sense[12] = asc
            sense[13] = ascq
            if let backingHarness {
                backingHarness.writeArenaSlice(slotIndex: Int(slot), data: Data(sense))
                return sense.count
            }
            let dst = arena.advanced(by: offset)
            sense.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    dst.copyMemory(from: base, byteCount: sense.count)
                }
            }
            return sense.count
        } ?? 0
    }

    func close() {
        gate.lock()
        guard isOpen else {
            gate.unlock()
            return
        }
        isOpen = false
        while activeLeases > 0 {
            gate.wait()
        }
        gate.unlock()
        vm_deallocate(
            mach_task_self_,
            vm_address_t(UInt(bitPattern: arena)),
            vm_size_t(arenaSize)
        )
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
