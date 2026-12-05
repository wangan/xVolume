#if canImport(IOKit) && canImport(DiskArbitration)
import Darwin
import DiskArbitration
import Foundation
import IOKit
import os
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
import MockTarget

@Suite("DriverKit Dext Graceful Exit Volume Unmount Protection Tests", .serialized)
struct DextGracefulExitUnmountTests {

    // MARK: - Helpers

    private final class TransportForUnmountE2E: DextTaskTransport, @unchecked Sendable {
        struct CompletionRecord: Sendable, Equatable {
            let status: UInt8
            let dataLength: Int
            let senseLength: Int
        }

        let arenaSize: Int = DextWireABI.dataRegionBytes
        private let arena: UnsafeMutableRawPointer
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var isOpen = true
            var publishedGeometry: (blockSize: UInt64, blockCount: UInt64)?
            var publishCallCount = 0
            var unpublishCallCount = 0
            var parkedCount: UInt64 = 0
            var fetchedCount: UInt64 = 0
            var pending: [FetchedTask] = []
            var completed: [UInt64: CompletionRecord] = [:]
        }

        init() {
            var addr: vm_address_t = 0
            let kr = vm_allocate(
                mach_task_self_,
                &addr,
                vm_size_t(DextWireABI.dataRegionBytes),
                VM_FLAGS_ANYWHERE
            )
            precondition(kr == KERN_SUCCESS && addr != 0)
            self.arena = UnsafeMutableRawPointer(bitPattern: UInt(addr))!
        }

        deinit {
            close()
        }

        func close() {
            let shouldFree = lock.withLock { state -> Bool in
                guard state.isOpen else { return false }
                state.isOpen = false
                return true
            }
            if shouldFree {
                vm_deallocate(
                    mach_task_self_,
                    vm_address_t(UInt(bitPattern: arena)),
                    vm_size_t(arenaSize)
                )
            }
        }

        var isPublished: Bool {
            lock.withLock { $0.publishedGeometry != nil }
        }

        var unpublishCallCount: Int {
            lock.withLock { $0.unpublishCallCount }
        }

        func enqueue(_ tasks: [FetchedTask]) {
            lock.withLock { state in
                state.parkedCount += UInt64(tasks.count)
                state.pending.append(contentsOf: tasks)
            }
        }

        func completion(for tag: UInt64) -> CompletionRecord? {
            lock.withLock { $0.completed[tag] }
        }

        func writeSlot(_ slot: UInt64, data: Data) {
            _ = copyToSlot(slot, data: data)
        }

        func callScalar(_ selector: UInt32, input: [UInt64]) throws {
            try lock.withLock { state in
                guard state.isOpen else { throw DextBridgeError.notConnected }
                if selector == DextSelector.publishLUN, input.count >= 2 {
                    state.publishedGeometry = (input[0], input[1])
                    state.publishCallCount += 1
                } else if selector == DextSelector.unpublishLUN {
                    state.publishedGeometry = nil
                    state.unpublishCallCount += 1
                }
            }
        }

        func stats() throws -> DextStats {
            try lock.withLock { state in
                guard state.isOpen else { throw DextBridgeError.notConnected }
                let done = UInt64(state.completed.count)
                let inFlight: UInt64 = state.parkedCount >= done ? (state.parkedCount - done) : 0
                return DextStats(
                    parked: state.parkedCount,
                    parkFull: 0,
                    fetched: state.fetchedCount,
                    completed: done,
                    watchdogFail: 0,
                    aborted: 0,
                    zombieLate: 0,
                    zombieExpired: 0,
                    inflight: inFlight,
                    zombies: 0,
                    watchdogTick: 1,
                    truncated: 0
                )
            }
        }

        func fetch() throws -> FetchedTask? {
            try lock.withLock { state in
                guard state.isOpen else { throw DextBridgeError.notConnected }
                guard !state.pending.isEmpty else { return nil }
                state.fetchedCount += 1
                return state.pending.removeFirst()
            }
        }

        func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
            lock.withLock { state in
                guard state.isOpen else { return }
                state.completed[taskTag] = CompletionRecord(
                    status: status,
                    dataLength: dataLength,
                    senseLength: senseLength
                )
            }
        }

        func isSlotValid(_ slot: UInt64) -> Bool {
            lock.withLock { state in
                guard state.isOpen else { return false }
                return Int(slot) * DextWireABI.slotPayloadBytes + DextWireABI.slotPayloadBytes <= arenaSize
            }
        }

        func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
            lock.withLock { state in
                guard state.isOpen else { return nil }
                let offset = Int(slot) * DextWireABI.slotPayloadBytes
                let count = max(0, min(length, DextWireABI.slotPayloadBytes))
                guard offset >= 0, offset + DextWireABI.slotPayloadBytes <= arenaSize else { return nil }
                guard count > 0 else { return Data() }
                return Data(bytes: arena.advanced(by: offset), count: count)
            }
        }

        func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
            lock.withLock { state in
                guard state.isOpen else { return nil }
                let offset = Int(slot) * DextWireABI.slotPayloadBytes
                let count = max(0, min(data.count, DextWireABI.slotPayloadBytes))
                guard offset >= 0, offset + DextWireABI.slotPayloadBytes <= arenaSize else { return nil }
                if count > 0 {
                    let dst = arena.advanced(by: offset)
                    data.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            dst.copyMemory(from: base, byteCount: count)
                        }
                    }
                }
                return count
            }
        }

        func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int {
            lock.withLock { state in
                guard state.isOpen else { return 0 }
                let offset = Int(slot) * DextWireABI.slotPayloadBytes
                guard offset >= 0, offset + DextWireABI.slotPayloadBytes <= arenaSize else { return 0 }
                var sense = [UInt8](repeating: 0, count: 18)
                sense[0] = 0x70
                sense[2] = key & 0x0F
                sense[7] = 10
                sense[12] = asc
                sense[13] = ascq
                let dst = arena.advanced(by: offset)
                sense.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        dst.copyMemory(from: base, byteCount: sense.count)
                    }
                }
                return sense.count
            }
        }
    }

    private struct ScriptedUnmounter: DextVolumeUnmounting {
        let handler: @Sendable (DextControllerOwnedMount, Bool, Duration) async -> DextVolumeUnmountOutcome

        func unmount(
            _ mount: DextControllerOwnedMount,
            force: Bool,
            timeout: Duration
        ) async -> DextVolumeUnmountOutcome {
            await handler(mount, force, timeout)
        }
    }

    private static func makeWrite16CDB(lba: UInt64, blocks: UInt32, fua: Bool) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x8A
        if fua { cdb[1] = 0x08 }
        for i in 0..<8 {
            cdb[2 + i] = UInt8((lba >> ((7 - i) * 8)) & 0xFF)
        }
        for i in 0..<4 {
            cdb[10 + i] = UInt8((blocks >> ((3 - i) * 8)) & 0xFF)
        }
        return cdb
    }

    // MARK: - Unit Tests: BSD Parsing, Prefix Collisions, Protected Paths & Ordering

    @Test("BSD name parsing, prefix collision rejection (disk6 vs disk60, disk7s1 vs disk7s10), protected paths, and snapshot/nested ordering")
    func bsdMatchingAndSafeUnmountOrdering() {
        #expect(DextControllerMountInspector.isValidDiskBSDName("disk0"))
        #expect(DextControllerMountInspector.isValidDiskBSDName("disk6"))
        #expect(DextControllerMountInspector.isValidDiskBSDName("disk7s1"))
        #expect(DextControllerMountInspector.isValidDiskBSDName("disk7s1s1"))
        #expect(DextControllerMountInspector.isValidDiskBSDName("disk128s12"))

        #expect(!DextControllerMountInspector.isValidDiskBSDName(""))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("disk"))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("disk6s"))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("disk6s1a"))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("rdisk6"))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("disk6/foo"))
        #expect(!DextControllerMountInspector.isValidDiskBSDName("/dev/disk6"))

        #expect(
            DextControllerMountInspector.extractBSDDeviceName(from: "/dev/disk7s1")?
                .bsdName == "disk7s1"
        )
        #expect(
            DextControllerMountInspector.extractBSDDeviceName(from: "/dev/disk7s1")?
                .isSnapshot == false
        )
        let snap = DextControllerMountInspector.extractBSDDeviceName(
            from: "com.apple.TimeMachine.2026-11-13-000000.local@/dev/disk7s1"
        )
        #expect(snap?.bsdName == "disk7s1")
        #expect(snap?.isSnapshot == true)

        let snapWithAt = DextControllerMountInspector.extractBSDDeviceName(
            from: "backup@host@/dev/disk7s1s1"
        )
        #expect(snapWithAt?.bsdName == "disk7s1s1")
        #expect(snapWithAt?.isSnapshot == true)

        #expect(DextControllerMountInspector.extractBSDDeviceName(from: "iscsi://portal/iqn.test/0") == nil)
        #expect(DextControllerMountInspector.extractBSDDeviceName(from: "//guest@nas/share") == nil)
        #expect(DextControllerMountInspector.extractBSDDeviceName(from: "/dev/rdisk7s1") == nil)
        #expect(DextControllerMountInspector.extractBSDDeviceName(from: "devfs") == nil)

        // Prefix collision safety: owning disk6/disk7s1 must NEVER match disk60 or disk7s10.
        let ownedWhole: Set<String> = ["disk6"]
        #expect(DextControllerMountInspector.bsdName("disk6", belongsToOwnedBSDNames: ownedWhole))
        #expect(DextControllerMountInspector.bsdName("disk6s1", belongsToOwnedBSDNames: ownedWhole))
        #expect(DextControllerMountInspector.bsdName("disk6s2s1", belongsToOwnedBSDNames: ownedWhole))
        #expect(!DextControllerMountInspector.bsdName("disk60", belongsToOwnedBSDNames: ownedWhole))
        #expect(!DextControllerMountInspector.bsdName("disk60s1", belongsToOwnedBSDNames: ownedWhole))

        let ownedSlice: Set<String> = ["disk7s1"]
        #expect(DextControllerMountInspector.bsdName("disk7s1", belongsToOwnedBSDNames: ownedSlice))
        #expect(DextControllerMountInspector.bsdName("disk7s1s1", belongsToOwnedBSDNames: ownedSlice))
        #expect(!DextControllerMountInspector.bsdName("disk7s10", belongsToOwnedBSDNames: ownedSlice))
        #expect(!DextControllerMountInspector.bsdName("disk7s2", belongsToOwnedBSDNames: ownedSlice))
        #expect(!DextControllerMountInspector.bsdName("disk7", belongsToOwnedBSDNames: ownedSlice))
        #expect(!DextControllerMountInspector.bsdName("disk7s1", belongsToOwnedBSDNames: []))

        #expect(DextControllerMountInspector.bsdSliceCount("disk6") == 0)
        #expect(DextControllerMountInspector.bsdSliceCount("disk7s1") == 1)
        #expect(DextControllerMountInspector.bsdSliceCount("disk7s1s1") == 2)

        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/"))
        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/Volumes"))
        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/Volumes/"))
        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/private"))
        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/private/var/vm"))
        #expect(DextControllerMountInspector.isProtectedSystemMountPoint("/private/var/db"))
        #expect(!DextControllerMountInspector.isProtectedSystemMountPoint("/Volumes/XVolumeData"))

        // Full mount table filtering + ordering (including `/dev/disk7s1s1` snapshot
        // IOMedia slice at a shorter path `/Volumes/Snap`, which MUST unmount before
        // base volume `/dev/disk7s1` at longer path `/Volumes/XVolumeData`):
        let table: [MountTableEntry] = [
            MountTableEntry(from: "/dev/disk3s1s1", on: "/"),
            MountTableEntry(from: "/dev/disk3s5", on: "/System/Volumes/Data"),
            // Synthetic defence-in-depth checks: even if owned BSD appeared on a system path, reject it:
            MountTableEntry(from: "/dev/disk7s9", on: "/System/Volumes/Preboot"),
            MountTableEntry(from: "/dev/disk7s8", on: "/Volumes"),
            MountTableEntry(from: "/dev/disk7s7", on: "/private/var/vm"),
            MountTableEntry(from: "/dev/disk60s1", on: "/Volumes/UnrelatedDisk60"),
            MountTableEntry(from: "iscsi://10.0.0.1/iqn.test/0", on: "/Volumes/FSKitMount", isFSKit: true),
            MountTableEntry(from: "/dev/disk7s1", on: "/Volumes/XVolumeData/"),
            MountTableEntry(from: "/dev/disk7s1s1", on: "/Volumes/Snap"),
            MountTableEntry(from: "com.apple.TimeMachine.snap@/dev/disk7s1", on: "/Volumes/XVolumeData-Snap"),
            MountTableEntry(from: "/dev/disk7s2", on: "/Volumes/XVolumeData/SubVolume"),
        ]
        let matched = DextControllerMountInspector.matchingMounts(
            entries: table,
            ownedBSDNames: ["disk6", "disk7", "disk7s1", "disk7s2"]
        )
        #expect(matched.map(\.mountPoint) == [
            "/Volumes/XVolumeData/SubVolume",
            "/Volumes/Snap",
            "/Volumes/XVolumeData-Snap",
            "/Volumes/XVolumeData",
        ])
        #expect(matched.map(\.isSnapshot) == [false, false, true, false])
    }

    @Test("DADissenter status classification handles both kDAReturn codes and Mach unix_err(errno)")
    func dissenterAndPosixClassification() {
        #expect(
            DextControllerMountInspector.classifyDissenter(
                status: DAReturn(kDAReturnSuccess),
                statusString: nil
            ) == .unmounted
        )
        if case .busy = DextControllerMountInspector.classifyDissenter(
            status: DAReturn(kDAReturnBusy),
            statusString: "Volume is in use"
        ) {} else {
            Issue.record("Expected kDAReturnBusy to classify as .busy")
        }

        // <mach/error.h>: unix_err(errno) = err_kern | err_sub(3) | errno = 0xC000 | errno
        let machUnixBusy = DAReturn(0x0000_C000 | EBUSY)
        if case .busy = DextControllerMountInspector.classifyDissenter(
            status: machUnixBusy,
            statusString: nil
        ) {} else {
            Issue.record("Expected unix_err(EBUSY) (0xC010) to classify as .busy")
        }

        #expect(
            DextControllerMountInspector.classifyDissenter(
                status: DAReturn(kDAReturnNotMounted),
                statusString: nil
            ) == .notMounted
        )
        #expect(
            DextControllerMountInspector.classifyDissenter(
                status: DAReturn(0x0000_C000 | EINVAL),
                statusString: nil
            ) == .notMounted
        )
        #expect(
            DextControllerMountInspector.classifyDissenter(
                status: DAReturn(0x0000_C000 | ENOENT),
                statusString: nil
            ) == .notMounted
        )
        if case .failed = DextControllerMountInspector.classifyDissenter(
            status: DAReturn(kDAReturnNotPrivileged),
            statusString: "Not privileged"
        ) {} else {
            Issue.record("Expected kDAReturnNotPrivileged to classify as .failed")
        }

        #expect(DextControllerMountInspector.classifyPosixUnmountError(0) == .unmounted)
        if case .busy = DextControllerMountInspector.classifyPosixUnmountError(EBUSY) {} else {
            Issue.record("Expected POSIX EBUSY to classify as .busy")
        }
        #expect(DextControllerMountInspector.classifyPosixUnmountError(EINVAL) == .notMounted)
        #expect(DextControllerMountInspector.classifyPosixUnmountError(ENOENT) == .notMounted)
    }

    // MARK: - Integration Tests: Live DextBridge Pump + Shutdown Coordinator

    @Test("End-to-end DextBridge + DaemonCore + MockTarget: SIGINT keeps SCSI pump alive during APFS unmount checkpoint write + SYNCHRONIZE CACHE before unpublishing Target 0")
    func endToEndLivePumpServicesUnmountWritesBeforeUnpublish() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:dext-graceful-unmount-e2e"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 256)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:initiator-graceful-unmount"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let task = Task { await target.run() }
            targetTasks.withLock { $0.append(task) }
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
                for task in targetTasks.withLock({ $0 }) { task.cancel() }
            }
        }

        let transport = TransportForUnmountE2E()
        defer { transport.close() }
        let bridge = DextBridge(transport: transport, maxInFlight: 16, taskTimeout: .seconds(5))
        let pumpTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }

        // Wait for bridge.run to publish Target 0.
        let publishDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !transport.isPublished && ContinuousClock.now < publishDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.isPublished)
        #expect(transport.unpublishCallCount == 0)

        let mountedState = OSAllocatedUnfairLock(initialState: [
            DextControllerOwnedMount(
                bsdName: "disk7s1",
                mountFromName: "/dev/disk7s1",
                mountPoint: "/Volumes/XVolumeData"
            )
        ])
        let timeline = OSAllocatedUnfairLock(initialState: [String]())
        let checkpointPayload = Data(repeating: 0xA7, count: 4096)

        let unmounter = ScriptedUnmounter { mount, force, _ in
            timeline.withLock { $0.append("unmountStart(\(mount.mountPoint),force=\(force))") }
            // Critical invariant: Target 0 MUST still be published and the DextBridge
            // SCSI pump MUST still be alive while APFS flushes its superblock/journal!
            guard transport.isPublished, transport.unpublishCallCount == 0 else {
                return .failed(detail: "Target 0 was unpublished before volume finished unmounting!")
            }

            transport.writeSlot(0, data: checkpointPayload)
            var sync16 = [UInt8](repeating: 0, count: 16)
            sync16[0] = 0x91
            transport.enqueue([
                FetchedTask(
                    taskTag: 9001,
                    slotIndex: 0,
                    direction: DextDirection.write,
                    transferLength: 4096,
                    cdb: Self.makeWrite16CDB(lba: 12, blocks: 1, fua: true),
                    cdbLength: 16
                ),
                FetchedTask(
                    taskTag: 9002,
                    slotIndex: 1,
                    direction: DextDirection.none,
                    transferLength: 0,
                    cdb: sync16,
                    cdbLength: 16
                ),
            ])

            let ioDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (transport.completion(for: 9001) == nil || transport.completion(for: 9002) == nil)
                && ContinuousClock.now < ioDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }

            guard transport.completion(for: 9001)?.status == 0x00,
                  transport.completion(for: 9002)?.status == 0x00 else {
                return .failed(detail: "Live DextBridge pump failed to service unmount SCSI checkpoint I/O")
            }

            timeline.withLock { $0.append("apfsUnmountFlushServicedByLivePump") }
            mountedState.withLock { $0.removeAll() }
            timeline.withLock { $0.append("mountRemovedFromKernelTable") }
            return .unmounted
        }

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .seconds(1),
            politeRetryInterval: .milliseconds(25),
            inspectMounts: { mountedState.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                mountedState.withLock { $0.contains { $0.bsdName == bsd } }
            },
            inspectOpenLeafBSDNames: {
                (Set(mountedState.withLock { $0.map(\.bsdName) }), true)
            },
            unmounter: unmounter,
            setMountDissent: { armed in
                timeline.withLock { $0.append("mountDissent(\(armed))") }
            },
            prepareForShutdown: {
                timeline.withLock { $0.append("prepareForShutdown") }
            },
            stopPumpAndDrain: {
                timeline.withLock { $0.append("stopPumpAndDrain") }
                pumpTask.cancel()
                await pumpTask.value
            },
            flushAfterPumpDrain: {
                timeline.withLock { $0.append("flushAfterPumpDrain") }
                try? await core.flush(handle)
            },
            unpublishTarget: {
                timeline.withLock { $0.append("unpublishTarget") }
                try? await bridge.unpublish()
            },
            log: { _ in }
        )

        let step = await coordinator.handleSignalAndSettle(.sigint)
        let finalResult = await coordinator.waitUntilFinished()

        #expect(step == .detached(.detachedCleanly(unmountedCount: 1, usedForce: false)))
        #expect(finalResult == .detachedCleanly(unmountedCount: 1, usedForce: false))
        #expect(!transport.isPublished)
        #expect(transport.unpublishCallCount == 1)

        let recordedEvents = timeline.withLock { $0 }
        #expect(recordedEvents == [
            "prepareForShutdown",
            "mountDissent(true)",
            "unmountStart(/Volumes/XVolumeData,force=false)",
            "apfsUnmountFlushServicedByLivePump",
            "mountRemovedFromKernelTable",
            "stopPumpAndDrain",
            "flushAfterPumpDrain",
            "unpublishTarget",
        ])

        // Verify the APFS checkpoint block written during unmount landed on the target LUN.
        let readBack = try await core.read(handle, offset: 12 * 4096, length: 4096)
        #expect(readBack == checkpointPayload)
    }

    @Test("Zero mounted volumes fast-exits without invoking DiskArbitration or arming mount dissent")
    func zeroMountsFastPathSkipsDiskArbitration() async {
        let unmountCalls = OSAllocatedUnfairLock(initialState: 0)
        let dissentCalls = OSAllocatedUnfairLock(initialState: [Bool]())
        let unpublished = OSAllocatedUnfairLock(initialState: false)

        let coordinator = DextPreDetachUnmountCoordinator(
            inspectMounts: { [] },
            isVolumeMediaOpen: { _ in false },
            inspectOpenLeafBSDNames: { ([], true) },
            unmounter: ScriptedUnmounter { _, _, _ in
                unmountCalls.withLock { $0 += 1 }
                return .unmounted
            },
            setMountDissent: { armed in
                dissentCalls.withLock { $0.append(armed) }
            },
            stopPumpAndDrain: {},
            unpublishTarget: {
                unpublished.withLock { $0 = true }
            },
            log: { _ in }
        )

        let result = await coordinator.handleSignalAndSettle(.sigint)
        #expect(result == .detached(.detachedCleanly(unmountedCount: 0, usedForce: false)))
        #expect(unmountCalls.withLock { $0 } == 0)
        #expect(dissentCalls.withLock { $0 }.isEmpty)
        #expect(unpublished.withLock { $0 } == true)
    }

    @Test("Transient busy (e.g. Spotlight/fseventsd open fd) retries politely and detaches cleanly without MNT_FORCE")
    func transientBusyRetriesPolitelyWithoutForce() async {
        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mounted = OSAllocatedUnfairLock(initialState: [mount])
        let attempts = OSAllocatedUnfairLock(initialState: [Bool]())
        let unpublished = OSAllocatedUnfairLock(initialState: false)

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .seconds(2),
            politeRetryInterval: .milliseconds(20),
            mountTableSettleWindow: .milliseconds(25),
            inspectMounts: { mounted.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                mounted.withLock { $0.contains { $0.bsdName == bsd } }
            },
            inspectOpenLeafBSDNames: {
                (Set(mounted.withLock { $0.map(\.bsdName) }), true)
            },
            unmounter: ScriptedUnmounter { _, force, _ in
                let attemptNumber = attempts.withLock { list -> Int in
                    list.append(force)
                    return list.count
                }
                if attemptNumber < 3 {
                    return .busy(detail: "mds_stores transient open fd")
                }
                mounted.withLock { $0.removeAll() }
                return .unmounted
            },
            stopPumpAndDrain: {},
            unpublishTarget: { unpublished.withLock { $0 = true } },
            log: { _ in }
        )

        let outcome = await coordinator.handleSignalAndSettle(.sigint)
        #expect(outcome == .detached(.detachedCleanly(unmountedCount: 1, usedForce: false)))
        #expect(attempts.withLock { $0 } == [false, false, false])
        #expect(unpublished.withLock { $0 } == true)
    }

    @Test("Persistent busy on 1st SIGINT holds pump & LUN alive (unpublish == 0); 2nd SIGINT unmounts cleanly if closed or escalates to force while pump stays active")
    func persistentBusyHoldAndSecondSignalEscalation() async {
        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )

        // Case A: User closes open file after 1st Ctrl-C hold, then presses Ctrl-C again -> clean non-forced unmount!
        do {
            let mounted = OSAllocatedUnfairLock(initialState: [mount])
            let fileStillOpen = OSAllocatedUnfairLock(initialState: true)
            let pumpStopped = OSAllocatedUnfairLock(initialState: false)
            let unpublishCount = OSAllocatedUnfairLock(initialState: 0)
            let dissentStates = OSAllocatedUnfairLock(initialState: [Bool]())

            let coordinator = DextPreDetachUnmountCoordinator(
                politeRetryWindow: .milliseconds(60),
                politeRetryInterval: .milliseconds(20),
                mountTableSettleWindow: .milliseconds(20),
                inspectMounts: { mounted.withLock { $0 } },
                isVolumeMediaOpen: { bsd in
                    mounted.withLock { $0.contains { $0.bsdName == bsd } }
                },
                inspectOpenLeafBSDNames: {
                    (Set(mounted.withLock { $0.map(\.bsdName) }), true)
                },
                unmounter: ScriptedUnmounter { _, force, _ in
                    #expect(!pumpStopped.withLock { $0 })
                    if !force && fileStillOpen.withLock({ $0 }) {
                        return .busy(detail: "open file on /Volumes/XVolumeData")
                    }
                    mounted.withLock { $0.removeAll() }
                    return .unmounted
                },
                setMountDissent: { armed in dissentStates.withLock { $0.append(armed) } },
                stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
                unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
                log: { _ in }
            )

            let firstStep = await coordinator.handleSignalAndSettle(.sigint)
            if case .awaitingForceConfirmation(let busyMounts, _) = firstStep {
                #expect(busyMounts == [mount])
            } else {
                Issue.record("Expected 1st SIGINT on busy volume to hold session in .awaitingForceConfirmation")
            }
            // Pump MUST still be running and Target 0 MUST NOT be unpublished!
            #expect(pumpStopped.withLock { $0 } == false)
            #expect(unpublishCount.withLock { $0 } == 0)
            #expect(dissentStates.withLock { $0 } == [true, false])

            // User closes open file and presses Ctrl-C a second time.
            fileStillOpen.withLock { $0 = false }
            let secondStep = await coordinator.handleSignalAndSettle(.sigint)
            #expect(secondStep == .detached(.detachedCleanly(unmountedCount: 1, usedForce: false)))
            #expect(pumpStopped.withLock { $0 } == true)
            #expect(unpublishCount.withLock { $0 } == 1)
        }

        // Case B: File stays open on 2nd Ctrl-C -> retries non-forced first, then escalates to force=true WHILE pump is still active!
        do {
            let mounted = OSAllocatedUnfairLock(initialState: [mount])
            let pumpStopped = OSAllocatedUnfairLock(initialState: false)
            let unpublishCount = OSAllocatedUnfairLock(initialState: 0)
            let recordedForceFlags = OSAllocatedUnfairLock(initialState: [Bool]())

            let coordinator = DextPreDetachUnmountCoordinator(
                politeRetryWindow: .milliseconds(50),
                politeRetryInterval: .milliseconds(20),
                mountTableSettleWindow: .milliseconds(20),
                inspectMounts: { mounted.withLock { $0 } },
                isVolumeMediaOpen: { bsd in
                    mounted.withLock { $0.contains { $0.bsdName == bsd } }
                },
                inspectOpenLeafBSDNames: {
                    (Set(mounted.withLock { $0.map(\.bsdName) }), true)
                },
                unmounter: ScriptedUnmounter { _, force, _ in
                    // Every unmount (including force=true) MUST execute while the SCSI pump is still running!
                    #expect(pumpStopped.withLock { $0 } == false)
                    #expect(unpublishCount.withLock { $0 } == 0)
                    recordedForceFlags.withLock { $0.append(force) }
                    if !force {
                        return .busy(detail: "still busy")
                    }
                    mounted.withLock { $0.removeAll() }
                    return .unmounted
                },
                stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
                unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
                log: { _ in }
            )

            let first = await coordinator.handleSignalAndSettle(.sigint)
            if case .awaitingForceConfirmation = first {} else {
                Issue.record("Expected 1st SIGINT to pause awaiting confirmation")
            }
            #expect(unpublishCount.withLock { $0 } == 0)

            let second = await coordinator.handleSignalAndSettle(.sigint)
            #expect(second == .detached(.detachedCleanly(unmountedCount: 1, usedForce: true)))
            #expect(recordedForceFlags.withLock { $0 }.last == true)
            #expect(recordedForceFlags.withLock { $0 }.contains(false))
            #expect(pumpStopped.withLock { $0 } == true)
            #expect(unpublishCount.withLock { $0 } == 1)
        }

        // Case C: SIGTERM escalates automatically after polite window while keeping SCSI pump active during force unmount.
        do {
            let mounted = OSAllocatedUnfairLock(initialState: [mount])
            let pumpStopped = OSAllocatedUnfairLock(initialState: false)
            let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

            let coordinator = DextPreDetachUnmountCoordinator(
                politeRetryWindow: .milliseconds(40),
                politeRetryInterval: .milliseconds(20),
                mountTableSettleWindow: .milliseconds(20),
                inspectMounts: { mounted.withLock { $0 } },
                isVolumeMediaOpen: { bsd in
                    mounted.withLock { $0.contains { $0.bsdName == bsd } }
                },
                inspectOpenLeafBSDNames: {
                    (Set(mounted.withLock { $0.map(\.bsdName) }), true)
                },
                unmounter: ScriptedUnmounter { _, force, _ in
                    #expect(pumpStopped.withLock { $0 } == false)
                    if !force { return .busy(detail: "busy") }
                    mounted.withLock { $0.removeAll() }
                    return .unmounted
                },
                stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
                unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
                log: { _ in }
            )

            let step = await coordinator.handleSignalAndSettle(.sigterm)
            #expect(step == .detached(.detachedCleanly(unmountedCount: 1, usedForce: true)))
            #expect(pumpStopped.withLock { $0 } == true)
            #expect(unpublishCount.withLock { $0 } == 1)
        }
    }

    @Test("Fail-closed safety: if even forced unmount times out and mount remains in kernel table, coordinator refuses to stop pump or unpublish")
    func refusesUnpublishWhenForcedUnmountTimesOut() async {
        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let pumpStopped = OSAllocatedUnfairLock(initialState: false)
        let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

        let coordinator = DextPreDetachUnmountCoordinator(
            forceUnmountOnExit: true,
            politeRetryWindow: .milliseconds(30),
            politeRetryInterval: .milliseconds(15),
            mountTableSettleWindow: .milliseconds(30),
            inspectMounts: { [mount] },
            isVolumeMediaOpen: { $0 == mount.bsdName },
            inspectOpenLeafBSDNames: { ([mount.bsdName], true) },
            unmounter: ScriptedUnmounter { _, _, _ in .timedOut },
            stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
            unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
            log: { _ in }
        )

        let step = await coordinator.handleSignalAndSettle(.sigterm)
        if case .awaitingForceConfirmation(let stuck, _) = step {
            #expect(stuck == [mount])
        } else {
            Issue.record("Expected coordinator to hold open when forced unmount times out with live mount")
        }
        #expect(pumpStopped.withLock { $0 } == false)
        #expect(unpublishCount.withLock { $0 } == 0)
    }

    @Test("Second SIGINT arriving mid-polite-backoff interrupts 10s retry window and escalates to force immediately")
    func midWindowSecondSigintInterruptsPoliteBackoffAndEscalatesImmediately() async throws {
        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mounted = OSAllocatedUnfairLock(initialState: [mount])
        let pumpStopped = OSAllocatedUnfairLock(initialState: false)
        let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .seconds(10),
            politeRetryInterval: .seconds(2),
            mountTableSettleWindow: .milliseconds(25),
            inspectMounts: { mounted.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                mounted.withLock { $0.contains { $0.bsdName == bsd } }
            },
            inspectOpenLeafBSDNames: {
                (Set(mounted.withLock { $0.map(\.bsdName) }), true)
            },
            unmounter: ScriptedUnmounter { _, force, _ in
                #expect(pumpStopped.withLock { $0 } == false)
                if !force { return .busy(detail: "busy") }
                mounted.withLock { $0.removeAll() }
                return .unmounted
            },
            stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
            unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
            log: { _ in }
        )

        let start = ContinuousClock.now
        await coordinator.handleSignal(.sigint)
        // Allow the first non-forced unmount attempt to enter polite backoff.
        try await Task.sleep(for: .milliseconds(60))
        let outcome = await coordinator.handleSignalAndSettle(.sigint)
        let elapsed = ContinuousClock.now - start

        #expect(outcome == .detached(.detachedCleanly(unmountedCount: 1, usedForce: true)))
        #expect(elapsed < .seconds(2))
        #expect(pumpStopped.withLock { $0 } == true)
        #expect(unpublishCount.withLock { $0 } == 1)
    }

    @Test("Multi-volume nested + snapshot + base APFS partial-busy recovery unmounts in strict order without repeating unmounted slices")
    func multiVolumeNestedAndSnapshotPartialBusyRecovery() async {
        let nested = DextControllerOwnedMount(
            bsdName: "disk7s2",
            mountFromName: "/dev/disk7s2",
            mountPoint: "/Volumes/XVolumeData/Nested"
        )
        let snap = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "com.apple.TimeMachine.snap@/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData-Snap",
            isSnapshot: true
        )
        let base = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mounted = OSAllocatedUnfairLock(initialState: [nested, snap, base])
        let callLog = OSAllocatedUnfairLock(initialState: [String]())
        let baseBusyOnce = OSAllocatedUnfairLock(initialState: true)

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .seconds(1),
            politeRetryInterval: .milliseconds(20),
            mountTableSettleWindow: .milliseconds(20),
            inspectMounts: { mounted.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                mounted.withLock { $0.contains { $0.bsdName == bsd } }
            },
            inspectOpenLeafBSDNames: {
                (Set(mounted.withLock { $0.map(\.bsdName) }), true)
            },
            unmounter: ScriptedUnmounter { targetMount, force, _ in
                callLog.withLock { $0.append("\(targetMount.mountPoint)(force=\(force))") }
                if targetMount == base, baseBusyOnce.withLock({
                    let cur = $0
                    $0 = false
                    return cur
                }) {
                    return .busy(detail: "transient base busy")
                }
                mounted.withLock { list in
                    list.removeAll { $0 == targetMount }
                }
                return .unmounted
            },
            stopPumpAndDrain: {},
            unpublishTarget: {},
            log: { _ in }
        )

        let result = await coordinator.handleSignalAndSettle(.sigint)
        #expect(result == .detached(.detachedCleanly(unmountedCount: 3, usedForce: false)))
        #expect(callLog.withLock { $0 } == [
            "/Volumes/XVolumeData/Nested(force=false)",
            "/Volumes/XVolumeData-Snap(force=false)",
            "/Volumes/XVolumeData(force=false)",
            "/Volumes/XVolumeData(force=false)",
        ])
    }

    @Test("Unexpected external pump exit unpublishes when unmounted, but skips voluntary unpublish when a volume remains mounted")
    func unexpectedExternalPumpExitSkipsUnpublishOnlyWhenMounted() async {
        // Case 1: Unmounted -> unpublishes cleanly
        do {
            let unpublished = OSAllocatedUnfairLock(initialState: false)
            let flushed = OSAllocatedUnfairLock(initialState: false)
            let coordinator = DextPreDetachUnmountCoordinator(
                inspectMounts: { [] },
                isVolumeMediaOpen: { _ in false },
                inspectOpenLeafBSDNames: { ([], true) },
                unmounter: ScriptedUnmounter { _, _, _ in .unmounted },
                stopPumpAndDrain: {},
                flushAfterPumpDrain: { flushed.withLock { $0 = true } },
                unpublishTarget: { unpublished.withLock { $0 = true } },
                log: { _ in }
            )
            await coordinator.notifyPumpStoppedExternally()
            let res = await coordinator.waitUntilFinished()
            #expect(res == .pumpExitedUnexpectedly(remainingMounts: []))
            #expect(flushed.withLock { $0 } == true)
            #expect(unpublished.withLock { $0 } == true)
        }

        // Case 2: Mounted -> refuses voluntary unpublish
        do {
            let mount = DextControllerOwnedMount(
                bsdName: "disk7s1",
                mountFromName: "/dev/disk7s1",
                mountPoint: "/Volumes/XVolumeData"
            )
            let unpublished = OSAllocatedUnfairLock(initialState: false)
            let coordinator = DextPreDetachUnmountCoordinator(
                inspectMounts: { [mount] },
                isVolumeMediaOpen: { $0 == mount.bsdName },
                inspectOpenLeafBSDNames: { ([mount.bsdName], true) },
                unmounter: ScriptedUnmounter { _, _, _ in .unmounted },
                stopPumpAndDrain: {},
                unpublishTarget: { unpublished.withLock { $0 = true } },
                log: { _ in }
            )
            await coordinator.notifyPumpStoppedExternally()
            let res = await coordinator.waitUntilFinished()
            #expect(res == .pumpExitedUnexpectedly(remainingMounts: [mount]))
            #expect(unpublished.withLock { $0 } == false)
        }
    }

    @Test("DiskArbitrationVolumeUnmounter never blocks cooperative pool on wedged DA RPCs and falls back to kernel unmount while DextBridge pump services I/O")
    func diskArbitrationUnmounterNeverStarvesCooperativePoolAndFallsBackToPosix() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:dext-da-unmounter-strict-coop"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 128)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:initiator-da-unmounter"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let task = Task { await target.run() }
            targetTasks.withLock { $0.append(task) }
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
                for task in targetTasks.withLock({ $0 }) { task.cancel() }
            }
        }

        let transport = TransportForUnmountE2E()
        defer { transport.close() }
        let bridge = DextBridge(transport: transport, maxInFlight: 8, taskTimeout: .seconds(5))
        let pumpTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }
        defer { pumpTask.cancel() }

        let publishDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !transport.isPublished && ContinuousClock.now < publishDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.isPublished)

        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mountedState = OSAllocatedUnfairLock(initialState: [mount])
        let daTargets = OSAllocatedUnfairLock(initialState: [DiskArbitrationVolumeUnmounter.DiskArbitrationTarget]())
        let flushPayload = Data(repeating: 0x5C, count: 4096)

        let unmounter = DiskArbitrationVolumeUnmounter(
            serverBundleID: "io.wangan.xvolume.dext",
            inspectMounts: { mountedState.withLock { $0 } },
            verifyBSDOwnership: { $0 == "disk7s1" },
            diskArbitrationBackend: { target, _, _, _, _ in
                daTargets.withLock { $0.append(target) }
                // Simulate `diskarbitrationd` wedged in `Us`: synchronous MIG RPC block
                // on the GCD queue that never invokes the DiskArbitration callback.
                Thread.sleep(forTimeInterval: 1.5)
            },
            posixUnmount: { path, flags in
                guard path == "/Volumes/XVolumeData", flags == 0 else {
                    return EINVAL
                }
                // Prove that Swift's cooperative pool (even with 1 thread under
                // LIBDISPATCH_COOPERATIVE_POOL_STRICT=1) is completely unblocked and
                // servicing SCSI WRITE(16) + SYNCHRONIZE CACHE(16) concurrently!
                transport.writeSlot(0, data: flushPayload)
                var sync16 = [UInt8](repeating: 0, count: 16)
                sync16[0] = 0x91
                transport.enqueue([
                    FetchedTask(
                        taskTag: 9101,
                        slotIndex: 0,
                        direction: DextDirection.write,
                        transferLength: 4096,
                        cdb: Self.makeWrite16CDB(lba: 7, blocks: 1, fua: true),
                        cdbLength: 16
                    ),
                    FetchedTask(
                        taskTag: 9102,
                        slotIndex: 1,
                        direction: DextDirection.none,
                        transferLength: 0,
                        cdb: sync16,
                        cdbLength: 16
                    ),
                ])
                let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                while (transport.completion(for: 9101) == nil || transport.completion(for: 9102) == nil)
                    && DispatchTime.now().uptimeNanoseconds < deadline {
                    usleep(2_000)
                }
                guard transport.completion(for: 9101)?.status == 0x00,
                      transport.completion(for: 9102)?.status == 0x00 else {
                    return EIO
                }
                mountedState.withLock { $0.removeAll() }
                return 0
            }
        )

        let start = ContinuousClock.now
        let outcome = await unmounter.unmount(mount, force: false, timeout: .milliseconds(320))
        let elapsed = ContinuousClock.now - start

        #expect(outcome == .unmounted)
        #expect(elapsed < .seconds(1))
        #expect(daTargets.withLock { $0 } == [.bsdName("disk7s1")])

        pumpTask.cancel()
        await pumpTask.value
        let verifyRead = try await core.read(handle, offset: 7 * 4096, length: 4096)
        #expect(verifyRead == flushPayload)
    }

    @Test("DiskArbitrationVolumeUnmounter escalates root-owned snapshot EPERM to volume-path DiskArbitration and enforces ownership/protected-path guards")
    func snapshotEpermEscalationAndOwnershipGuards() async {
        // 1. Root-owned snapshot (`EPERM` from `Darwin.unmount`) escalates to
        //    `.volumePath(mountPoint)` (NEVER `.bsdName(mount.bsdName)`).
        let snapMount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "com.apple.TimeMachine.2026-11-13.local@/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData-Snap/",
            isSnapshot: true
        )
        let mounted = OSAllocatedUnfairLock(initialState: [snapMount])
        let recordedDATargets = OSAllocatedUnfairLock(
            initialState: [DiskArbitrationVolumeUnmounter.DiskArbitrationTarget]()
        )
        let posixCalls = OSAllocatedUnfairLock(initialState: 0)

        let snapUnmounter = DiskArbitrationVolumeUnmounter(
            serverBundleID: "io.wangan.xvolume.dext",
            inspectMounts: { mounted.withLock { $0 } },
            verifyBSDOwnership: { $0 == "disk7s1" },
            diskArbitrationBackend: { target, _, _, _, box in
                recordedDATargets.withLock { $0.append(target) }
                mounted.withLock { $0.removeAll() }
                box.complete(.unmounted)
            },
            posixUnmount: { _, _ in
                posixCalls.withLock { $0 += 1 }
                return EPERM
            }
        )

        let snapOutcome = await snapUnmounter.unmount(snapMount, force: false, timeout: .milliseconds(400))
        #expect(snapOutcome == .unmounted)
        #expect(posixCalls.withLock { $0 } == 1)
        #expect(recordedDATargets.withLock { $0 } == [.volumePath("/Volumes/XVolumeData-Snap")])

        // 2. Controller ancestry mismatch refuses to touch DiskArbitration or POSIX unmount.
        let regularMount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let backendInvocations = OSAllocatedUnfairLock(initialState: 0)
        let mismatchUnmounter = DiskArbitrationVolumeUnmounter(
            serverBundleID: "io.wangan.xvolume.dext",
            inspectMounts: { [regularMount] },
            verifyBSDOwnership: { _ in false },
            diskArbitrationBackend: { _, _, _, _, box in
                backendInvocations.withLock { $0 += 1 }
                box.complete(.unmounted)
            },
            posixUnmount: { _, _ in
                backendInvocations.withLock { $0 += 1 }
                return 0
            }
        )
        let mismatchOutcome = await mismatchUnmounter.unmount(regularMount, force: true, timeout: .milliseconds(200))
        if case .failed(let detail) = mismatchOutcome {
            #expect(detail.contains("does not descend"))
        } else {
            Issue.record("Expected ownership mismatch to fail closed, got \(mismatchOutcome)")
        }
        #expect(backendInvocations.withLock { $0 } == 0)

        // 3. Protected system path refuses immediately with 0 backend invocations.
        let protectedMount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes"
        )
        let protectedOutcome = await mismatchUnmounter.unmount(protectedMount, force: true, timeout: .milliseconds(200))
        if case .failed(let detail) = protectedOutcome {
            #expect(detail.contains("protected"))
        } else {
            Issue.record("Expected protected mount point to fail closed, got \(protectedOutcome)")
        }
        #expect(backendInvocations.withLock { $0 } == 0)
    }

    @Test("SIGHUP auto-escalates when terminal closes, and 2nd SIGINT after busy-hold uses bounded <=500ms confirmation window instead of repeating full polite window")
    func sighupEscalationAndBoundedPostHoldConfirmationWindow() async {
        let mount = DextControllerOwnedMount(
            bsdName: "disk7s1",
            mountFromName: "/dev/disk7s1",
            mountPoint: "/Volumes/XVolumeData"
        )

        // Part 1: SIGHUP (terminal tab closed / SSH dropped) escalates automatically while pump stays alive.
        do {
            let mounted = OSAllocatedUnfairLock(initialState: [mount])
            let pumpStopped = OSAllocatedUnfairLock(initialState: false)
            let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

            let coordinator = DextPreDetachUnmountCoordinator(
                politeRetryWindow: .milliseconds(40),
                politeRetryInterval: .milliseconds(20),
                mountTableSettleWindow: .milliseconds(20),
                inspectMounts: { mounted.withLock { $0 } },
                isVolumeMediaOpen: { bsd in
                    mounted.withLock { $0.contains { $0.bsdName == bsd } }
                },
                inspectOpenLeafBSDNames: {
                    (Set(mounted.withLock { $0.map(\.bsdName) }), true)
                },
                unmounter: ScriptedUnmounter { _, force, _ in
                    #expect(pumpStopped.withLock { $0 } == false)
                    if !force { return .busy(detail: "busy") }
                    mounted.withLock { $0.removeAll() }
                    return .unmounted
                },
                stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
                unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
                log: { _ in }
            )

            let step = await coordinator.handleSignalAndSettle(.sighup)
            #expect(step == .detached(.detachedCleanly(unmountedCount: 1, usedForce: true)))
            #expect(pumpStopped.withLock { $0 } == true)
            #expect(unpublishCount.withLock { $0 } == 1)
        }

        // Part 2: After 1st SIGINT pauses in `.awaitingForceConfirmation`, 2nd SIGINT
        // caps its polite recheck at <= 500ms even when `politeRetryWindow` is 1.5s.
        do {
            let mounted = OSAllocatedUnfairLock(initialState: [mount])
            let pumpStopped = OSAllocatedUnfairLock(initialState: false)
            let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

            let coordinator = DextPreDetachUnmountCoordinator(
                politeRetryWindow: .milliseconds(1500),
                politeRetryInterval: .milliseconds(100),
                mountTableSettleWindow: .milliseconds(20),
                inspectMounts: { mounted.withLock { $0 } },
                isVolumeMediaOpen: { bsd in
                    mounted.withLock { $0.contains { $0.bsdName == bsd } }
                },
                inspectOpenLeafBSDNames: {
                    (Set(mounted.withLock { $0.map(\.bsdName) }), true)
                },
                unmounter: ScriptedUnmounter { _, force, _ in
                    #expect(pumpStopped.withLock { $0 } == false)
                    if !force { return .busy(detail: "busy") }
                    mounted.withLock { $0.removeAll() }
                    return .unmounted
                },
                stopPumpAndDrain: { pumpStopped.withLock { $0 = true } },
                unpublishTarget: { unpublishCount.withLock { $0 += 1 } },
                log: { _ in }
            )

            let first = await coordinator.handleSignalAndSettle(.sigint)
            if case .awaitingForceConfirmation = first {} else {
                Issue.record("Expected 1st SIGINT to pause in .awaitingForceConfirmation")
            }
            let confirmStart = ContinuousClock.now
            let second = await coordinator.handleSignalAndSettle(.sigint)
            let confirmElapsed = ContinuousClock.now - confirmStart

            #expect(second == .detached(.detachedCleanly(unmountedCount: 1, usedForce: true)))
            #expect(confirmElapsed < .milliseconds(1000))
            #expect(pumpStopped.withLock { $0 } == true)
            #expect(unpublishCount.withLock { $0 } == 1)
        }
    }

    @Test("Kernel IORegistry + MNT_NOWAIT mount inspection and live APFS multi-parent traversal complete without touching diskarbitrationd")
    func kernelIORegistryAndLiveAPFSHierarchySmokeCheck() {
        let nonexistentID = "io.wangan.xvolume.unit-test.nonexistent.dext"
        let owned = DextControllerMountInspector.ownedBSDNames(serverBundleID: nonexistentID)
        #expect(owned.isEmpty)
        let mounts = DextControllerMountInspector.mountedVolumes(serverBundleID: nonexistentID)
        #expect(mounts.isEmpty)
        let state = DextControllerMountInspector.controllerTargetNodeState(serverBundleID: nonexistentID)
        #expect(!state.sawController)
        #expect(!state.hasActiveTargetNodes)

        // Query the real controller bundle ID without hanging even if
        // `diskarbitrationd` is wedged in `Us`.
        let dextStart = ContinuousClock.now
        let dextBundleID = "io.wangan.xvolume.dext"
        let dextState = DextControllerMountInspector.controllerTargetNodeState(serverBundleID: dextBundleID)
        let dextMounts = DextControllerMountInspector.mountedVolumes(serverBundleID: dextBundleID)
        let dextElapsed = ContinuousClock.now - dextStart
        #expect(dextElapsed < .milliseconds(500))
        if dextState.sawController && !dextState.hasActiveTargetNodes {
            #expect(dextMounts.isEmpty)
        }

        // Verify real XNU `kIOServicePlane` APFS volume -> container -> physical store
        // traversal on the host's live `/System/Volumes/Data` (or `/`) APFS volume:
        let entries = MountTable.read()
        if let dataMount = entries.first(where: { $0.on == "/System/Volumes/Data" })
            ?? entries.first(where: { $0.on == "/" }),
           let extracted = DextControllerMountInspector.extractBSDDeviceName(from: dataMount.from),
           let matching = IOBSDNameMatching(kIOMainPortDefault, 0, extracted.bsdName) {
            let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if media != 0 {
                defer { IOObjectRelease(media) }
                // System boot volume MUST NEVER match our iSCSI DriverKit controller:
                #expect(!DextControllerMountInspector.belongsToController(mediaEntry: media, serverBundleID: dextBundleID))

                // Multi-parent upward search in `kIOServicePlane` must locate its
                // ancestor `AppleAPFSMedia` container AND physical `IOBlockStorageDevice`:
                var containerEntry: io_registry_entry_t = 0
                let foundAPFSContainer = DextControllerMountInspector.entryDescendsFrom(entry: media) { candidate in
                    if IOObjectConformsTo(candidate, "AppleAPFSMedia") != 0 {
                        IOObjectRetain(candidate)
                        containerEntry = candidate
                        return true
                    }
                    return false
                }
                #expect(foundAPFSContainer)
                if containerEntry != 0 {
                    defer { IOObjectRelease(containerEntry) }
                    let containerOwnedBSDs = DextControllerMountInspector.ownedBSDNames(underRoot: containerEntry)
                    #expect(
                        DextControllerMountInspector.bsdName(
                            extracted.bsdName,
                            belongsToOwnedBSDNames: containerOwnedBSDs
                        )
                    )
                }
            }
        }
    }

    @Test("XNU MNTK_UNMOUNT + APFS purgatory cleaner + trailing container SYNCHRONIZE CACHE regression: waits for IOMedia Open=false and controller quiescence before stopping pump")
    func mntkUnmountPurgatoryDrainAndContainerQuiescenceGuard() async throws {
        let targetIQN = "iqn.2026-11.io.wangan.xvolume:dext-mntk-unmount-purgatory-regression"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 128)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:initiator-mntk-purgatory"
        ) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: targetSide)
            let task = Task { await target.run() }
            targetTasks.withLock { $0.append(task) }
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
                for task in targetTasks.withLock({ $0 }) { task.cancel() }
            }
        }

        let transport = TransportForUnmountE2E()
        defer { transport.close() }
        let bridge = DextBridge(transport: transport, maxInFlight: 8, taskTimeout: .seconds(5))
        let pumpTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }
        defer { pumpTask.cancel() }

        let publishDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !transport.isPublished && ContinuousClock.now < publishDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.isPublished)

        let mount = DextControllerOwnedMount(
            bsdName: "disk5s1",
            mountFromName: "/dev/disk5s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mountedState = OSAllocatedUnfairLock(initialState: [mount])
        let mediaOpen = OSAllocatedUnfairLock(initialState: true)
        let pumpStopped = OSAllocatedUnfairLock(initialState: false)
        let timeline = OSAllocatedUnfairLock(initialState: [String]())
        let purgatoryBlock = Data(repeating: 0xE3, count: 4096)

        // Simulates XNU `dounmount()` setting `MNTK_UNMOUNT` (hiding `/Volumes/XVolumeData`
        // from `getmntinfo_r_np` immediately) while `apfs_vfsop_unmount` is still running
        // its purgatory cleaner beyond the 75% `daNanos` DiskArbitration sub-budget!
        let unmounter = DiskArbitrationVolumeUnmounter(
            serverBundleID: "io.wangan.xvolume.dext",
            inspectMounts: { mountedState.withLock { $0 } },
            verifyBSDOwnership: { $0 == "disk5s1" },
            isVolumeMediaOpen: { bsd in
                bsd == "disk5s1" ? mediaOpen.withLock { $0 } : false
            },
            diskArbitrationBackend: { _, _, _, _, _ in
                // XNU `dounmount()` sets `MNTK_UNMOUNT`, removing the mount from
                // `getmntinfo_r_np` while `IOMedia("disk5s1")["Open"]` stays `true`.
                mountedState.withLock { $0.removeAll() }
                timeline.withLock { $0.append("mntkUnmountHidMountFromGetmntinfo") }

                Task.detached {
                    // Hold `IOMedia["Open"] == true` past the 75% DA sub-timeout (~300ms of 400ms)
                    // and emit APFS purgatory write + volume tx_flush SYNCHRONIZE CACHE(10).
                    try? await Task.sleep(for: .milliseconds(330))
                    transport.writeSlot(0, data: purgatoryBlock)
                    var sync10 = [UInt8](repeating: 0, count: 16)
                    sync10[0] = 0x35
                    transport.enqueue([
                        FetchedTask(
                            taskTag: 9201,
                            slotIndex: 0,
                            direction: DextDirection.write,
                            transferLength: 4096,
                            cdb: Self.makeWrite16CDB(lba: 21, blocks: 1, fua: true),
                            cdbLength: 16
                        ),
                        FetchedTask(
                            taskTag: 9202,
                            slotIndex: 1,
                            direction: DextDirection.none,
                            transferLength: 0,
                            cdb: sync10,
                            cdbLength: 10
                        ),
                    ])
                    let flushDeadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while (transport.completion(for: 9201) == nil || transport.completion(for: 9202) == nil)
                        && ContinuousClock.now < flushDeadline {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    timeline.withLock { $0.append("volumeVNOPCloseMediaOpenFalse") }
                    mediaOpen.withLock { $0 = false }

                    // Immediately after VNOP_CLOSE on disk5s1, parent AppleAPFSMedia container
                    // emits trailing container superblock SYNCHRONIZE CACHE(10) (`tag=9203`),
                    // which MUST be protected by `waitForControllerTaskQuiescence`!
                    transport.enqueue([
                        FetchedTask(
                            taskTag: 9203,
                            slotIndex: 2,
                            direction: DextDirection.none,
                            transferLength: 0,
                            cdb: sync10,
                            cdbLength: 10
                        )
                    ])
                }
                // Simulate diskarbitrationd still waiting on kernel unmount syscall past `daNanos`.
                Thread.sleep(forTimeInterval: 0.45)
            },
            posixUnmount: { _, _ in EINVAL }
        )

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .milliseconds(100),
            politeRetryInterval: .milliseconds(25),
            perMountTimeout: .milliseconds(600),
            mountTableSettleWindow: .milliseconds(25),
            inspectMounts: { mountedState.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                bsd == "disk5s1" ? mediaOpen.withLock { $0 } : false
            },
            inspectOpenLeafBSDNames: {
                mediaOpen.withLock { $0 } ? (["disk5s1"], true) : ([], true)
            },
            unmounter: unmounter,
            quiesceBeforePumpStop: {
                let quiet = await DextControllerMountInspector.waitForControllerTaskQuiescence(
                    statsProvider: { try await bridge.stats() },
                    quietWindow: .milliseconds(80),
                    pollInterval: .milliseconds(10),
                    timeout: .seconds(2)
                )
                #expect(quiet)
                timeline.withLock { $0.append("controllerQuiesced") }
            },
            stopPumpAndDrain: {
                #expect(mediaOpen.withLock { $0 } == false)
                timeline.withLock { $0.append("stopPumpAndDrain") }
                pumpStopped.withLock { $0 = true }
                pumpTask.cancel()
                await pumpTask.value
            },
            flushAfterPumpDrain: {
                try? await core.flush(handle)
            },
            unpublishTarget: {
                timeline.withLock { $0.append("unpublishTarget") }
                try? await bridge.unpublish()
            },
            log: { _ in }
        )

        let step = await coordinator.handleSignalAndSettle(.sigint)
        #expect(step == .detached(.detachedCleanly(unmountedCount: 1, usedForce: false)))
        #expect(pumpStopped.withLock { $0 } == true)
        #expect(transport.unpublishCallCount == 1)

        // All three SCSI tasks (purgatory write 9201, volume flush 9202, and trailing
        // container flush 9203) MUST have completed with SAMStatus.good (0x00)!
        #expect(transport.completion(for: 9201)?.status == 0x00)
        #expect(transport.completion(for: 9202)?.status == 0x00)
        #expect(transport.completion(for: 9203)?.status == 0x00)

        let events = timeline.withLock { $0 }
        #expect(events == [
            "mntkUnmountHidMountFromGetmntinfo",
            "volumeVNOPCloseMediaOpenFalse",
            "controllerQuiesced",
            "stopPumpAndDrain",
            "unpublishTarget",
        ])

        let verifyBlock = try await core.read(handle, offset: 21 * 4096, length: 4096)
        #expect(verifyBlock == purgatoryBlock)
    }

    @Test("Fail-closed MNTK_UNMOUNT hold: if IOMedia Open stays true past perMountTimeout even after getmntinfo clears, coordinator keeps pump & LUN alive until media closes")
    func coordinatorHoldsPumpAliveWhenMntkUnmountOutlivesTimeout() async {
        let mount = DextControllerOwnedMount(
            bsdName: "disk5s1",
            mountFromName: "/dev/disk5s1",
            mountPoint: "/Volumes/XVolumeData"
        )
        let mountedState = OSAllocatedUnfairLock(initialState: [mount])
        let mediaOpen = OSAllocatedUnfairLock(initialState: true)
        let pumpStopped = OSAllocatedUnfairLock(initialState: false)
        let quiesced = OSAllocatedUnfairLock(initialState: false)
        let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

        let coordinator = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .milliseconds(30),
            politeRetryInterval: .milliseconds(15),
            perMountTimeout: .milliseconds(120),
            mountTableSettleWindow: .milliseconds(20),
            inspectMounts: { mountedState.withLock { $0 } },
            isVolumeMediaOpen: { bsd in
                bsd == "disk5s1" ? mediaOpen.withLock { $0 } : false
            },
            inspectOpenLeafBSDNames: {
                mediaOpen.withLock { $0 } ? (["disk5s1"], true) : ([], true)
            },
            unmounter: ScriptedUnmounter { _, _, _ in
                // Simulate MNTK_UNMOUNT hiding the volume from getmntinfo while kernel
                // apfs_vfsop_unmount is still actively flushing (IOMedia Open=true).
                mountedState.withLock { $0.removeAll() }
                return .timedOut
            },
            quiesceBeforePumpStop: {
                quiesced.withLock { $0 = true }
            },
            stopPumpAndDrain: {
                pumpStopped.withLock { $0 = true }
            },
            unpublishTarget: {
                unpublishCount.withLock { $0 += 1 }
            },
            log: { _ in }
        )

        let firstStep = await coordinator.handleSignalAndSettle(.sigint)
        if case .awaitingForceConfirmation(let draining, let reason) = firstStep {
            #expect(draining == [mount])
            #expect(reason.contains("IOMedia Open=true"))
        } else {
            Issue.record("Expected coordinator to hold pump alive while IOMedia Open=true, got \(firstStep)")
        }
        #expect(pumpStopped.withLock { $0 } == false)
        #expect(unpublishCount.withLock { $0 } == 0)

        // Kernel finishes VNOP_CLOSE (`Open = false`), and user sends second signal -> clean detach!
        mediaOpen.withLock { $0 = false }
        let secondStep = await coordinator.handleSignalAndSettle(.sigint)
        #expect(secondStep == .detached(.detachedCleanly(unmountedCount: 0, usedForce: false)))
        #expect(quiesced.withLock { $0 } == true)
        #expect(pumpStopped.withLock { $0 } == true)
        #expect(unpublishCount.withLock { $0 } == 1)
    }
}
#endif
