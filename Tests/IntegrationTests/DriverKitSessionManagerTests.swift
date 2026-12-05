//
//  DriverKitSessionManagerTests.swift
//  End-to-end offline tests for daemon-hosted DriverKit lifecycle, safety gates,
//  busy-volume hold vs explicit force detach, single-target slot contention,
//  XPC least-privilege separation, Codable backward compatibility, and
//  production vs team-pinned signing script gates.
//

#if canImport(IOKit) && canImport(DiskArbitration) && canImport(Network)
import Darwin
import Foundation
import IOKit
import os
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
import MockTarget

@Suite("DriverKit Session Manager & Default Backend Tests", .serialized)
struct DriverKitSessionManagerTests {

    // MARK: - Minimal deterministic DextTaskTransport double

    private final class MockDextTransport: DextTaskTransport, @unchecked Sendable {
        let arenaSize: Int = DextWireABI.dataRegionBytes
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var open = true
            var published = false
            var publishCount = 0
            var unpublishCount = 0
            var closeCount = 0
            var stats = DextStats(
                parked: 12,
                parkFull: 0,
                fetched: 12,
                completed: 12,
                watchdogFail: 0,
                aborted: 0,
                zombieLate: 0,
                zombieExpired: 0,
                inflight: 0,
                zombies: 0,
                watchdogTick: 42,
                truncated: 0
            )
        }

        var isPublished: Bool { lock.withLock { $0.published } }
        var publishCount: Int { lock.withLock { $0.publishCount } }
        var unpublishCount: Int { lock.withLock { $0.unpublishCount } }
        var closeCount: Int { lock.withLock { $0.closeCount } }

        func callScalar(_ selector: UInt32, input: [UInt64]) throws {
            try lock.withLock { s in
                guard s.open else { throw DextBridgeError.notConnected }
                if selector == DextSelector.publishLUN {
                    s.published = true
                    s.publishCount += 1
                } else if selector == DextSelector.unpublishLUN {
                    s.published = false
                    s.unpublishCount += 1
                }
            }
        }

        func stats() throws -> DextStats {
            try lock.withLock { s in
                guard s.open else { throw DextBridgeError.notConnected }
                return s.stats
            }
        }

        func fetch() throws -> FetchedTask? {
            try lock.withLock { s in
                guard s.open else { throw DextBridgeError.notConnected }
                return nil
            }
        }

        func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {}
        func isSlotValid(_ slot: UInt64) -> Bool { slot < UInt64(DextWireABI.ringSlotCount) }
        func copyFromSlot(_ slot: UInt64, length: Int) -> Data? { Data(count: length) }
        func copyToSlot(_ slot: UInt64, data: Data) -> Int? { data.count }
        func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int { 18 }

        func close() {
            lock.withLock { s in
                s.open = false
                s.closeCount += 1
            }
        }
    }

    private final class MockMountState: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: State())
        private struct State {
            var mounts: [DextControllerOwnedMount] = []
            var politeBusy = false
            var forceUnmountCount = 0
            var politeUnmountCount = 0
        }

        func setMounts(_ mounts: [DextControllerOwnedMount], politeBusy: Bool = false) {
            lock.withLock { s in
                s.mounts = mounts
                s.politeBusy = politeBusy
            }
        }

        func currentMounts() -> [DextControllerOwnedMount] {
            lock.withLock { $0.mounts }
        }

        var counts: (polite: Int, force: Int) {
            lock.withLock { ($0.politeUnmountCount, $0.forceUnmountCount) }
        }

        func unmount(_ mount: DextControllerOwnedMount, force: Bool) -> DextVolumeUnmountOutcome {
            lock.withLock { s in
                if force {
                    s.forceUnmountCount += 1
                    s.mounts.removeAll { $0.mountPoint == mount.mountPoint }
                    return .unmounted
                }
                s.politeUnmountCount += 1
                if s.politeBusy {
                    return .busy(detail: "Finder holds open files on \(mount.mountPoint)")
                }
                s.mounts.removeAll { $0.mountPoint == mount.mountPoint }
                return .unmounted
            }
        }
    }

    private struct MockUnmounter: DextVolumeUnmounting {
        let state: MockMountState
        func unmount(
            _ mount: DextControllerOwnedMount,
            force: Bool,
            timeout: Duration
        ) async -> DextVolumeUnmountOutcome {
            state.unmount(mount, force: force)
        }
    }

    private static let safe27_2Controller = DriverKitControllerProperties(
        matchedCount: 1,
        softwareIOEnabled: false,
        maxByteRead: 4096,
        maxByteWrite: 4096,
        maxSegByteRead: 4096,
        maxSegByteWrite: 4096,
        maxSegCountRead: 2,
        maxSegCountWrite: 2,
        minSegmentAlignment: 4096,
        dmaSpecAlignment: 1
    )

    private static let unsafe27_2Controller = DriverKitControllerProperties(
        matchedCount: 1,
        softwareIOEnabled: false,
        maxByteRead: 65_536,
        maxByteWrite: 65_536,
        maxSegByteRead: 65_536,
        maxSegByteWrite: 65_536,
        maxSegCountRead: 1,
        maxSegCountWrite: 1,
        minSegmentAlignment: 1,
        dmaSpecAlignment: 1
    )

    private static let softwareIOController = DriverKitControllerProperties(
        matchedCount: 1,
        softwareIOEnabled: true,
        maxByteRead: 65_536,
        maxByteWrite: 65_536,
        maxSegByteRead: 65_536,
        maxSegByteWrite: 65_536,
        maxSegCountRead: 16,
        maxSegCountWrite: 16,
        minSegmentAlignment: 1,
        dmaSpecAlignment: 1
    )

    private func makeCoreWithTarget(
        targetIQN: String = "iqn.2026-11.test.xvolume:lun0"
    ) async throws -> (DaemonCore, TargetStore, TargetRecord, OSAllocatedUnfairLock<[Task<Void, Never>]>) {
        let disk = RAMDisk()
        let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        var config = MockTargetConfig()
        config.targetName = targetIQN
        let immutableConfig = config
        let registry = LUNExclusiveClaimRegistry()
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:test",
            frontendClaimRegistry: registry
        ) { _, _, _ in
            let (clientSide, targetSide) = MemoryPipe.pair()
            let target = MockTarget(config: immutableConfig, disk: disk, transport: targetSide)
            let serveTask = Task { await target.run() }
            tasks.withLock { $0.append(serveTask) }
            return clientSide
        }
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-dk-test-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("targets.json")
        let store = TargetStore(url: storeURL)
        let record = TargetRecord(
            id: UUID().uuidString,
            displayName: "DriverKit Test Volume",
            host: "127.0.0.1",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0
        )
        try await store.save(record)
        return (core, store, record, tasks)
    }

    private func makeTestEnvironment(
        osVersion: OperatingSystemVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1),
        isVM: Bool = false,
        authMode: String = "team-pinned",
        allow27_2: Bool = true,
        controller: DriverKitControllerProperties? = DriverKitSessionManagerTests.safe27_2Controller,
        probeStatsResult: Result<DextStats, Error> = .success(DextStats(
            parked: 0, parkFull: 0, fetched: 0, completed: 0,
            watchdogFail: 0, aborted: 0, zombieLate: 0, zombieExpired: 0,
            inflight: 0, zombies: 0, watchdogTick: 7, truncated: 0
        )),
        transport: MockDextTransport = MockDextTransport(),
        mountState: MockMountState = MockMountState()
    ) -> DriverKitSessionManager.Environment {
        DriverKitSessionManager.Environment(
            osVersion: { osVersion },
            isVirtualMachine: { isVM },
            authMode: { authMode },
            allow27_2Bounce4KByBuild: { allow27_2 },
            inspectController: { controller },
            probeStats: { probeStatsResult },
            makeBridge: { DextBridge(transport: transport, maxInFlight: 16, taskTimeout: .seconds(5)) },
            inspectMounts: { mountState.currentMounts() },
            isVolumeMediaOpen: { _ in false },
            inspectOpenLeafBSDNames: { ([], true) },
            unmounter: MockUnmounter(state: mountState),
            snapshotMedia: { expected in
                .success(DriverKitControllerMediaSnapshot(
                    sawController: true,
                    hasActiveTargetNodes: transport.isPublished,
                    writeCacheState: true,
                    wholeDiskBSDName: transport.isPublished ? "disk9" : nil,
                    wholeDiskRemovable: false,
                    wholeDiskSize: expected,
                    blockStorageReadErrors: 0,
                    sawAPFSStorePartition: true,
                    sawAPFSContainer: true
                ))
            },
            waitForTargetAbsent: { _ in true },
            waitForWriteCacheBarrier: { _, _ in .verified(summary: "disk=disk9 WriteCacheState=true") },
            acquireLease: { _, _ in nil },
            requireNoFSKitMount: { _, _ in },
            diskDiscoveryTimeout: .milliseconds(80),
            diskDiscoveryPollInterval: .milliseconds(10),
            politeRetryWindow: .milliseconds(40),
            politeRetryInterval: .milliseconds(10),
            mountTableSettleWindow: .milliseconds(20)
        )
    }

    // MARK: - Status & safety gate tests

    @Test("status reports dextNotLoaded when controller is absent from IORegistry")
    func statusDextNotLoaded() async throws {
        let (core, _, _, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let env = makeTestEnvironment(controller: nil)
        let manager = DriverKitSessionManager(core: core, environment: env)
        let status = await manager.status()

        #expect(!status.dextLoaded)
        #expect(!status.isReadyForAttach)
        #expect(status.unavailableReason == .dextNotLoaded)
    }

    @Test("status classifies 0xe00002e2 IOServiceOpen refusal as entitlementDenied")
    func statusEntitlementDenied() async throws {
        let (core, _, _, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let env = makeTestEnvironment(
            authMode: "userclient-access",
            probeStatsResult: .failure(DextBridgeError.openFailed(kIOReturnNotPermitted))
        )
        let manager = DriverKitSessionManager(core: core, environment: env)
        let status = await manager.status()

        #expect(status.dextLoaded)
        #expect(!status.userClientOpenable)
        #expect(!status.isReadyForAttach)
        #expect(status.unavailableReason == .entitlementDenied)
    }

    @Test("macOS 27.2.1 bare metal allows team-pinned 4K-safe controller, rejects unsafe constraints and production builds")
    func statusHostSafetyGates() async throws {
        let (core, _, _, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        // 1. 27.2.1 + team-pinned + 4K bounce-safe constraints -> READY
        let teamPinnedReady = DriverKitSessionManager(
            core: core,
            environment: makeTestEnvironment(authMode: "team-pinned", allow27_2: true, controller: Self.safe27_2Controller)
        )
        let s1 = await teamPinnedReady.status()
        #expect(s1.isReadyForAttach)
        #expect(s1.unavailableReason == nil)
        #expect(!s1.softwareIOEnabled)
        #expect(s1.controllerConstraintsSafe)

        // 2. 27.2.1 + team-pinned + UNSAFE constraints -> unsafeControllerConstraints
        let unsafeMgr = DriverKitSessionManager(
            core: core,
            environment: makeTestEnvironment(authMode: "team-pinned", allow27_2: true, controller: Self.unsafe27_2Controller)
        )
        let s2 = await unsafeMgr.status()
        #expect(!s2.isReadyForAttach)
        #expect(s2.unavailableReason == .unsafeControllerConstraints)

        // 3. 27.2.1 + production build (allow27_2 = false) -> unsupportedHostOS
        let prod272 = DriverKitSessionManager(
            core: core,
            environment: makeTestEnvironment(authMode: "userclient-access", allow27_2: false, controller: Self.safe27_2Controller)
        )
        let s3 = await prod272.status()
        #expect(!s3.isReadyForAttach)
        #expect(s3.unavailableReason == .unsupportedHostOS)

        // 4. 27.3+ + Software I/O -> READY even in production
        let prod273 = DriverKitSessionManager(
            core: core,
            environment: makeTestEnvironment(
                osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
                authMode: "userclient-access",
                allow27_2: false,
                controller: Self.softwareIOController
            )
        )
        let s4 = await prod273.status()
        #expect(s4.isReadyForAttach)
        #expect(s4.softwareIOEnabled)
        #expect(s4.unavailableReason == nil)
    }

    // MARK: - Full Attach, Slot Contention, Busy-Hold, and Explicit Force Detach

    @Test("attach -> slot contention -> polite busy hold (repeated polite stays non-forced) -> explicit force detach")
    func fullLifecycleAndBusyDetachProtection() async throws {
        let (core, _, record, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let transport = MockDextTransport()
        let mountState = MockMountState()
        mountState.setMounts([
            DextControllerOwnedMount(
                bsdName: "disk10s1",
                mountFromName: "/dev/disk10s1",
                mountPoint: "/Volumes/DriverKitTest"
            )
        ], politeBusy: true)

        let env = makeTestEnvironment(transport: transport, mountState: mountState)
        let manager = DriverKitSessionManager(core: core, environment: env)

        // 1. Attach first target
        let attached = try await manager.attach(target: record, chap: nil)
        #expect(attached.targetID == record.id)
        #expect(attached.wholeDiskBSDName == "disk9")
        #expect(attached.volumePaths == ["/Volumes/DriverKitTest"])
        #expect(transport.isPublished)
        #expect(transport.publishCount == 1)

        // 2. Idempotent re-attach of same target succeeds without republishing
        let reattached = try await manager.attach(target: record, chap: nil)
        #expect(reattached.targetID == record.id)
        #expect(transport.publishCount == 1)

        // 3. Second distinct target gets slotOccupied (letting GUI Auto mode fall back to FSKit)
        let second = TargetRecord(
            id: UUID().uuidString,
            displayName: "Second Volume",
            host: "127.0.0.1",
            port: 3260,
            targetIQN: "iqn.2026-11.test.xvolume:lun1",
            lun: 0
        )
        do {
            _ = try await manager.attach(target: second, chap: nil)
            Issue.record("Expected second target attach to fail with slotOccupied")
        } catch let error as DriverKitSessionError {
            guard case .slotOccupied(let activeID, _) = error else {
                Issue.record("Expected slotOccupied, got \(error)")
                return
            }
            #expect(activeID == record.id)
        }

        // Status reflects active attachment & slotOccupied
        let busyStatus = await manager.status()
        #expect(busyStatus.activeAttachment?.targetID == record.id)
        #expect(busyStatus.unavailableReason == .slotOccupied)

        // 4. First polite detach while busy -> EBUSY, keeps Target 0 published & pump alive
        do {
            try await manager.detach(targetID: record.id, force: false)
            Issue.record("Expected volumeBusy on polite detach while volume is open")
        } catch let error as DriverKitSessionError {
            guard case .volumeBusy = error else {
                Issue.record("Expected volumeBusy, got \(error)")
                return
            }
            #expect(error.toNSError().domain == NSPOSIXErrorDomain)
            #expect(error.toNSError().code == Int(EBUSY))
        }
        #expect(transport.isPublished)
        #expect(transport.unpublishCount == 0)
        #expect(mountState.counts.force == 0)

        // 5. Repeated polite detach (force: false) STILL refuses to force-unmount
        do {
            try await manager.detach(targetID: record.id, force: false)
            Issue.record("Expected second polite detach to remain non-forced")
        } catch let error as DriverKitSessionError {
            guard case .volumeBusy = error else {
                Issue.record("Expected volumeBusy, got \(error)")
                return
            }
        }
        #expect(mountState.counts.force == 0)
        #expect(transport.isPublished)

        // 6. Explicit force detach unmounts while pump is live, unpublishes Target 0, and releases slot
        try await manager.detach(targetID: record.id, force: true)
        #expect(mountState.counts.force == 1)
        #expect(!transport.isPublished)
        #expect(transport.unpublishCount == 1)
        #expect(await manager.listAttachments().isEmpty)
        #expect(core.claimRegistry.activeClaim(targetIQN: record.targetIQN, lun: record.lun) == nil)
    }

    @Test("detachAllForShutdown drains an active DriverKit attachment cleanly")
    func shutdownDrainDetachesCleanly() async throws {
        let (core, _, record, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let transport = MockDextTransport()
        let mountState = MockMountState()
        mountState.setMounts([
            DextControllerOwnedMount(
                bsdName: "disk10s1",
                mountFromName: "/dev/disk10s1",
                mountPoint: "/Volumes/ShutdownTest"
            )
        ], politeBusy: false)

        let manager = DriverKitSessionManager(
            core: core,
            environment: makeTestEnvironment(transport: transport, mountState: mountState)
        )
        _ = try await manager.attach(target: record, chap: nil)
        #expect(transport.isPublished)

        await manager.detachAllForShutdown(force: true)
        #expect(!transport.isPublished)
        #expect(await manager.listAttachments().isEmpty)
    }

    // MARK: - XPC Role Separation & Backward-Compatible Codable Models

    @Test("XVolumeXPCService rejects DriverKit management RPCs from fskitExtension and non-admin callers")
    func xpcRoleSeparationForDriverKit() async throws {
        let (core, store, record, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let manager = DriverKitSessionManager(core: core, environment: makeTestEnvironment())

        // 1. Sandboxed FSKit extension must be rejected from all 4 DriverKit RPCs
        let fskitSvc = XVolumeXPCService(core: core, targets: store, driverKit: manager, role: .fskitExtension, isAdminPeer: true)
        let statusErr: Error? = await withCheckedContinuation { cont in
            fskitSvc.driverKitStatus { _, err in cont.resume(returning: err) }
        }
        #expect(statusErr != nil)
        let listErr: Error? = await withCheckedContinuation { cont in
            fskitSvc.listDriverKitAttachments { _, err in cont.resume(returning: err) }
        }
        #expect(listErr != nil)
        let attachErr: Error? = await withCheckedContinuation { cont in
            fskitSvc.attachDriverKit(targetID: record.id) { _, err in cont.resume(returning: err) }
        }
        #expect(attachErr != nil)
        let detachErr: Error? = await withCheckedContinuation { cont in
            fskitSvc.detachDriverKit(targetID: record.id, force: false) { err in cont.resume(returning: err) }
        }
        #expect(detachErr != nil)

        // 2. Non-admin management app can inspect read-only status/attachments, but cannot attach/detach
        let nonAdminSvc = XVolumeXPCService(core: core, targets: store, driverKit: manager, role: .managementApp, isAdminPeer: false)
        let (statusData, nonAdminStatusErr): (Data?, Error?) = await withCheckedContinuation { cont in
            nonAdminSvc.driverKitStatus { data, err in cont.resume(returning: (data, err)) }
        }
        #expect(nonAdminStatusErr == nil)
        #expect(statusData != nil)
        let nonAdminAttachErr: Error? = await withCheckedContinuation { cont in
            nonAdminSvc.attachDriverKit(targetID: record.id) { _, err in cont.resume(returning: err) }
        }
        #expect(nonAdminAttachErr != nil)
    }

    @Test("TargetRecord and DaemonInfo remain backward-compatible with legacy JSON payloads")
    func codableBackwardCompatibility() throws {
        let legacyTargetJSON = """
        {
          "id": "legacy-1",
          "displayName": "Old NAS",
          "host": "192.168.1.10",
          "port": 3260,
          "targetIQN": "iqn.2026-01.example:disk0",
          "lun": 0,
          "autoAttach": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(TargetRecord.self, from: Data(legacyTargetJSON.utf8))
        #expect(decodedLegacy.preferredBackend == nil)

        var updated = decodedLegacy
        updated.preferredBackend = .driverKitOnly
        let roundTripped = try JSONDecoder().decode(TargetRecord.self, from: try JSONEncoder().encode(updated))
        #expect(roundTripped.preferredBackend == .driverKitOnly)

        let legacyDaemonJSON = """
        {
          "version": "0.9.0",
          "build": "53",
          "pid": 1234,
          "authorizationRelaxed": false
        }
        """
        let decodedDaemon = try JSONDecoder().decode(DaemonInfo.self, from: Data(legacyDaemonJSON.utf8))
        #expect(decodedDaemon.driverKitCompiled == nil)
        #expect(decodedDaemon.driverKitAuthMode == nil)
    }

    // MARK: - Production vs Team-Pinned Script Guardrails

    @Test("stage-and-sign-app.sh enforces strict separation between production and team-pinned modes")
    func stageAndSignAuthModeSeparation() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let stageScript = repoRoot.appendingPathComponent("scripts/stage-and-sign-app.sh")

        func runStage(_ args: [String]) throws -> (status: Int32, stderr: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [stageScript.path] + args
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, errStr)
        }

        // 1. --allow-27-2-databuffer must NEVER be accepted in production mode
        let prod272 = try runStage([
            "--backend", "driverkit",
            "--driverkit-auth", "production",
            "--allow-27-2-databuffer",
            "--team-id", "TEAM123456",
            "--signing-identity", "1111111111111111111111111111111111111111",
            "--output-dir", "/tmp/xvolume-should-fail-prod272",
        ])
        #expect(prod272.status != 0)
        #expect(prod272.stderr.contains("never production"))

        // 2. --driverkit-auth team-pinned must require --apple-dev-pin-sha1
        let teamPinnedNoPin = try runStage([
            "--backend", "driverkit",
            "--driverkit-auth", "team-pinned",
            "--team-id", "TEAM123456",
            "--signing-identity", "1111111111111111111111111111111111111111",
            "--output-dir", "/tmp/xvolume-should-fail-nopin",
        ])
        #expect(teamPinnedNoPin.status != 0)
        #expect(teamPinnedNoPin.stderr.contains("--apple-dev-pin-sha1"))
    }

    // MARK: - Automatic Volume Permission Normalization Tests

    @Test("DriverKitVolumeMountNormalizer applies noowners+noatime via mount -u fast path and falls back to diskutil when needed")
    func volumeMountNormalizerFastPathAndDiskutilFallback() async {
        let apfsMount = DextControllerOwnedMount(
            bsdName: "disk10s1",
            mountFromName: "/dev/disk10s1",
            mountPoint: "/Volumes/XVolumeData",
            mountFlags: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED),
            fsTypeName: "apfs"
        )

        // 1. Fast path: `/sbin/mount -u -o noatime,noowners /Volumes/XVolumeData` succeeds immediately.
        do {
            let flagsBox = OSAllocatedUnfairLock<UInt32>(initialState: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED))
            let commands = OSAllocatedUnfairLock<[(String, [String])]>(initialState: [])
            let normalizer = DriverKitVolumeMountNormalizer(dependencies: .init(
                verifyBSDOwnership: { $0 == "disk10s1" },
                readStatFS: { path in
                    DriverKitVolumeMountNormalizer.StatSnapshot(
                        mountFromName: "/dev/disk10s1",
                        mountPoint: path,
                        fsTypeName: "apfs",
                        flags: flagsBox.withLock { $0 }
                    )
                },
                runCommand: { exe, args, _ in
                    commands.withLock { $0.append((exe, args)) }
                    flagsBox.withLock { $0 |= UInt32(bitPattern: MNT_NOATIME | MNT_IGNORE_OWNERSHIP) }
                    return .init(exitStatus: 0)
                }
            ))
            let outcome = await normalizer.normalize(apfsMount)
            #expect(outcome == .remounted(options: "noatime,noowners"))
            let ran = commands.withLock { $0 }
            #expect(ran.count == 1)
            #expect(ran[0].0 == "/sbin/mount")
            #expect(ran[0].1 == ["-u", "-o", "noatime,noowners", "/Volumes/XVolumeData"])
        }

        // 2. Fallback path: `mount -u` fails/ignores noowners -> falls back to `diskutil disableOwnership` + `mount -u noatime`.
        do {
            let flagsBox = OSAllocatedUnfairLock<UInt32>(initialState: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED))
            let commands = OSAllocatedUnfairLock<[(String, [String])]>(initialState: [])
            let normalizer = DriverKitVolumeMountNormalizer(dependencies: .init(
                verifyBSDOwnership: { $0 == "disk10s1" },
                readStatFS: { path in
                    DriverKitVolumeMountNormalizer.StatSnapshot(
                        mountFromName: "/dev/disk10s1",
                        mountPoint: path,
                        fsTypeName: "apfs",
                        flags: flagsBox.withLock { $0 }
                    )
                },
                runCommand: { exe, args, _ in
                    commands.withLock { $0.append((exe, args)) }
                    if exe == "/sbin/mount" {
                        if args.contains("noatime,noowners") && (flagsBox.withLock { $0 } & UInt32(bitPattern: MNT_IGNORE_OWNERSHIP)) == 0 {
                            return .init(exitStatus: 1, output: "Operation not permitted")
                        }
                        flagsBox.withLock { $0 |= UInt32(bitPattern: MNT_NOATIME) }
                        return .init(exitStatus: 0)
                    }
                    if exe == "/usr/sbin/diskutil" && args == ["disableOwnership", "disk10s1"] {
                        flagsBox.withLock { $0 |= UInt32(bitPattern: MNT_IGNORE_OWNERSHIP) }
                        return .init(exitStatus: 0)
                    }
                    return .init(exitStatus: 1)
                }
            ))
            let outcome = await normalizer.normalize(apfsMount)
            #expect(outcome == .ownershipDisabledViaDiskutil(alsoSetNoATime: true))
            let ran = commands.withLock { $0 }
            #expect(ran.count == 3)
            #expect(ran[1].0 == "/usr/sbin/diskutil")
            #expect(ran[1].1 == ["disableOwnership", "disk10s1"])
        }

        // 3. ExFAT: only applies noatime, never passes noowners or diskutil disableOwnership.
        do {
            let exfatMount = DextControllerOwnedMount(
                bsdName: "disk10s1",
                mountFromName: "/dev/disk10s1",
                mountPoint: "/Volumes/ExFATDisk",
                mountFlags: UInt32(bitPattern: MNT_LOCAL),
                fsTypeName: "exfat"
            )
            let flagsBox = OSAllocatedUnfairLock<UInt32>(initialState: UInt32(bitPattern: MNT_LOCAL))
            let commands = OSAllocatedUnfairLock<[(String, [String])]>(initialState: [])
            let normalizer = DriverKitVolumeMountNormalizer(dependencies: .init(
                verifyBSDOwnership: { $0 == "disk10s1" },
                readStatFS: { path in
                    DriverKitVolumeMountNormalizer.StatSnapshot(
                        mountFromName: "/dev/disk10s1",
                        mountPoint: path,
                        fsTypeName: "exfat",
                        flags: flagsBox.withLock { $0 }
                    )
                },
                runCommand: { exe, args, _ in
                    commands.withLock { $0.append((exe, args)) }
                    flagsBox.withLock { $0 |= UInt32(bitPattern: MNT_NOATIME) }
                    return .init(exitStatus: 0)
                }
            ))
            let outcome = await normalizer.normalize(exfatMount)
            #expect(outcome == .remounted(options: "noatime"))
            #expect(commands.withLock { $0.count } == 1)
        }

        // 4. Safety guards: protected system mount, FSKit, snapshot, quarantined, and non-controller disk are skipped with zero commands.
        do {
            let ranAny = OSAllocatedUnfairLock<Bool>(initialState: false)
            let normalizer = DriverKitVolumeMountNormalizer(dependencies: .init(
                verifyBSDOwnership: { $0 == "disk10s1" },
                readStatFS: { path in
                    DriverKitVolumeMountNormalizer.StatSnapshot(
                        mountFromName: "/dev/disk10s1",
                        mountPoint: path,
                        fsTypeName: "apfs",
                        flags: UInt32(bitPattern: MNT_LOCAL | MNT_QUARANTINE)
                    )
                },
                runCommand: { _, _, _ in
                    ranAny.withLock { $0 = true }
                    return .init(exitStatus: 0)
                }
            ))
            let sysOut = await normalizer.normalize(DextControllerOwnedMount(bsdName: "disk10s1", mountFromName: "/dev/disk10s1", mountPoint: "/System/Volumes/Data"))
            let snapOut = await normalizer.normalize(DextControllerOwnedMount(bsdName: "disk10s1", mountFromName: "snap@/dev/disk10s1", mountPoint: "/Volumes/Snap", isSnapshot: true))
            let foreignOut = await normalizer.normalize(DextControllerOwnedMount(bsdName: "disk3s5", mountFromName: "/dev/disk3s5", mountPoint: "/Volumes/Other"))
            let quarOut = await normalizer.normalize(apfsMount)
            #expect(!sysOut.succeededOrCompliant)
            #expect(!snapOut.succeededOrCompliant)
            #expect(!foreignOut.succeededOrCompliant)
            #expect(!quarOut.succeededOrCompliant)
            #expect(!ranAny.withLock { $0 })
        }
    }

    @Test("DriverKitSessionManager normalizes initial volume permissions before attach returns and exposes live metrics via XPC")
    func attachNormalizesPermissionsAndLiveMetricsXPC() async throws {
        let (core, store, record, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let transport = MockDextTransport()
        let mountState = MockMountState()
        mountState.setMounts([
            DextControllerOwnedMount(
                bsdName: "disk10s1",
                mountFromName: "/dev/disk10s1",
                mountPoint: "/Volumes/PermTest",
                mountFlags: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED),
                fsTypeName: "apfs"
            )
        ], politeBusy: false)

        let normalizedMounts = OSAllocatedUnfairLock<[String]>(initialState: [])
        var env = makeTestEnvironment(transport: transport, mountState: mountState)
        env.normalizeVolumeMount = { mount in
            normalizedMounts.withLock { $0.append(mount.mountPoint) }
            // Simulate kernel flags updating to noowners + noatime after remount.
            mountState.setMounts([
                DextControllerOwnedMount(
                    bsdName: mount.bsdName,
                    mountFromName: mount.mountFromName,
                    mountPoint: mount.mountPoint,
                    mountFlags: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED | MNT_IGNORE_OWNERSHIP | MNT_NOATIME),
                    fsTypeName: "apfs"
                )
            ], politeBusy: false)
            return .remounted(options: "noatime,noowners")
        }

        let manager = DriverKitSessionManager(core: core, environment: env)
        let attached = try await manager.attach(target: record, chap: nil)

        // Normalization happened synchronously before attach() returned, and live flags reflect it.
        #expect(normalizedMounts.withLock { $0 } == ["/Volumes/PermTest"])
        #expect(attached.ownersIgnored == true)
        #expect(attached.noATime == true)

        // Re-listing attachments does NOT re-run normalization on the same mount (respects manual user overrides).
        _ = await manager.listAttachments()
        #expect(normalizedMounts.withLock { $0.count } == 1)

        // Verify live session metrics RPC: blocked for fskitExtension, allowed for read-only managementApp.
        let fskitSvc = XVolumeXPCService(core: core, targets: store, driverKit: manager, role: .fskitExtension, isAdminPeer: true)
        let fskitErr: Error? = await withCheckedContinuation { cont in
            fskitSvc.listSessionLiveMetrics { _, err in cont.resume(returning: err) }
        }
        #expect(fskitErr != nil)

        let mgmtSvc = XVolumeXPCService(core: core, targets: store, driverKit: manager, role: .managementApp, isAdminPeer: false)
        let (metricsData, metricsErr): (Data?, Error?) = await withCheckedContinuation { cont in
            mgmtSvc.listSessionLiveMetrics { data, err in cont.resume(returning: (data, err)) }
        }
        #expect(metricsErr == nil)
        let rawMetrics = try #require(metricsData)
        let snapshot = try JSONDecoder().decode(SessionMonitorSnapshot.self, from: rawMetrics)
        #expect(snapshot.sessions.count == 1)
        #expect(snapshot.sessions[0].backend == .driverKit)
        #expect(snapshot.driverKitAttachment?.targetID == record.id)
        #expect(snapshot.driverKitAttachment?.ownersIgnored == true)
        #expect(snapshot.driverKitStats?.completed == 12)
        #expect(snapshot.driverKitSoftwareIOEnabled == false)

        // SessionInfo also carries backend + liveMetrics + engine telemetry for DriverKit.
        let detailed = await core.sessionDetails()
        #expect(detailed.count == 1)
        #expect(detailed[0].backend == .driverKit)
        #expect(detailed[0].backendTelemetry != nil)
        #expect(detailed[0].liveMetrics != nil)

        try await manager.detach(targetID: record.id, force: false)
    }

    @Test("attach awaits concurrent watcher normalization, retries transient failures, re-normalizes after unmount/remount, and reports DriverKit slow ops")
    func normalizationRaceRetryUnmountRemountAndDriverKitSlowOps() async throws {
        let (core, _, record, tasks) = try await makeCoreWithTarget()
        defer { tasks.withLock { $0.forEach { $0.cancel() } } }

        let transport = MockDextTransport()
        let mountState = MockMountState()
        let rawMount = DextControllerOwnedMount(
            bsdName: "disk10s1",
            mountFromName: "/dev/disk10s1",
            mountPoint: "/Volumes/RaceTest",
            mountFlags: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED),
            fsTypeName: "apfs"
        )
        let normalizedMount = DextControllerOwnedMount(
            bsdName: "disk10s1",
            mountFromName: "/dev/disk10s1",
            mountPoint: "/Volumes/RaceTest",
            mountFlags: UInt32(bitPattern: MNT_LOCAL | MNT_JOURNALED | MNT_IGNORE_OWNERSHIP | MNT_NOATIME),
            fsTypeName: "apfs"
        )
        mountState.setMounts([rawMount], politeBusy: false)

        let watcherCallbackBox = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let attemptCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        var env = makeTestEnvironment(transport: transport, mountState: mountState)
        env.startVolumeMountWatcher = { onMounted in
            watcherCallbackBox.withLock { $0 = onMounted }
            // Fire immediately on startup to simulate DiskArbitration racing attach().
            onMounted()
            return nil
        }
        env.normalizeVolumeMount = { mount in
            let n = attemptCount.withLock { c -> Int in
                c += 1
                return c
            }
            // Delay so attach() definitely enters normalizePendingMounts while the watcher task is in flight.
            try? await Task.sleep(for: .milliseconds(45))
            if n == 1 {
                // First attempt simulates a transient EBUSY failure right at mount handoff.
                return .failed(detail: "transient EBUSY")
            }
            mountState.setMounts([normalizedMount], politeBusy: false)
            return .remounted(options: "noatime,noowners")
        }

        let manager = DriverKitSessionManager(core: core, environment: env)
        let attached = try await manager.attach(target: record, chap: nil)

        // Even though the watcher raced attach() AND attempt 1 failed transiently,
        // attach() awaited the in-flight normalization + retry and returned normalized!
        #expect(attached.ownersIgnored == true)
        #expect(attached.noATime == true)
        #expect(attemptCount.withLock { $0 } == 2)

        // Verify DriverKit slow-op & longestOperationMs parity (including >1s flush latency).
        let ctx = try await core.directSessionContext(attached.sessionHandle)
        let slowFlushTrace = IORequestTrace(
            requestID: 99,
            entrySequence: 1,
            connectionGeneration: 1,
            kind: .flush,
            byteOffset: 0,
            byteLength: 0,
            fua: false,
            frontendReceivedNanos: 1_000_000_000,
            schedulerAdmittedNanos: 1_001_000_000,
            transportDispatchedNanos: 1_002_000_000,
            backendCompletedNanos: 2_250_000_000,
            frontendRepliedNanos: 2_250_000_000
        )
        ctx.telemetry.recordSCSICompletion(kind: .flush, nanoseconds: 1_248_000_000)
        ctx.telemetry.recordRequestTrace(slowFlushTrace, updateDistributions: true)

        let liveAfterFlush = await core.liveSessionMetrics()
        #expect(liveAfterFlush.count == 1)
        #expect(liveAfterFlush[0].slowOperationCount == 1)
        #expect(liveAfterFlush[0].longestOperationMs >= 1250.0)
        let detailsAfterFlush = await core.sessionDetails()
        #expect(detailsAfterFlush[0].slowOperationCount == 1)
        #expect((detailsAfterFlush[0].longestOperationMs ?? 0) >= 1250.0)

        // Simulate unmount -> watcher event clears cached volumePaths and prunes normalized key.
        mountState.setMounts([], politeBusy: false)
        watcherCallbackBox.withLock { $0 }?()
        try? await Task.sleep(for: .milliseconds(80))
        let monitorAfterUnmount = await manager.liveMonitorState()
        #expect(monitorAfterUnmount.attachment?.volumePaths.isEmpty == true)

        // Simulate remount with Owners: Enabled -> watcher re-normalizes cleanly!
        mountState.setMounts([rawMount], politeBusy: false)
        watcherCallbackBox.withLock { $0 }?()
        try? await Task.sleep(for: .milliseconds(120))
        let monitorAfterRemount = await manager.liveMonitorState()
        #expect(monitorAfterRemount.attachment?.volumePaths == ["/Volumes/RaceTest"])
        #expect(monitorAfterRemount.attachment?.ownersIgnored == true)
        #expect(monitorAfterRemount.attachment?.noATime == true)
        #expect(attemptCount.withLock { $0 } == 3)

        try await manager.detach(targetID: record.id, force: false)
    }

    @Test("detectedDaemonAuthMode and detectedBuildAllows27_2Bounce4K do not misclassify FSKit-only Apple Development bundles")
    func detectedDaemonAuthModeDistinguishesFSKitAndDriverKitBundles() {
        let certPinKey = ClientAuthorization.appleDevelopmentCertSHA1InfoPlistKey
        let sampleSHA1 = "1111111111111111111111111111111111111111"
        let fskitAppBundle = "/Applications/xVolume.app"
        let daemonHelperBundle = "/Applications/xVolume.app/Contents/Helpers/io.wangan.xvolume.daemon.app"

        // 1. FSKit-only Apple Development bundle carries the XPC cert pin in Info.plist
        //    but no XVolumeDriverKitAuthMode and no io.wangan.xvolume.daemon.app helper.
        let fskitAppleDevInfo: [String: Any] = [certPinKey: sampleSHA1]
        #expect(DriverKitSessionManager.detectedDaemonAuthMode(
            infoDictionary: fskitAppleDevInfo,
            bundlePath: fskitAppBundle
        ) == "none")
        #expect(DriverKitSessionManager.detectedBuildAllows27_2Bounce4K(
            infoDictionary: fskitAppleDevInfo,
            bundlePath: fskitAppBundle,
            environment: [:]
        ) == false)

        // 2. Explicit XVolumeDriverKitAuthMode always wins.
        let explicitProduction: [String: Any] = [
            "XVolumeDriverKitAuthMode": "userclient-access",
            certPinKey: sampleSHA1,
        ]
        #expect(DriverKitSessionManager.detectedDaemonAuthMode(
            infoDictionary: explicitProduction,
            bundlePath: daemonHelperBundle
        ) == "userclient-access")
        #expect(DriverKitSessionManager.detectedBuildAllows27_2Bounce4K(
            infoDictionary: explicitProduction,
            bundlePath: daemonHelperBundle,
            environment: [:]
        ) == false)

        // 3. Fallback inference only applies inside io.wangan.xvolume.daemon.app.
        #expect(DriverKitSessionManager.detectedDaemonAuthMode(
            infoDictionary: fskitAppleDevInfo,
            bundlePath: daemonHelperBundle
        ) == "team-pinned")
        #expect(DriverKitSessionManager.detectedBuildAllows27_2Bounce4K(
            infoDictionary: fskitAppleDevInfo,
            bundlePath: daemonHelperBundle,
            environment: [:]
        ) == true)
        #expect(DriverKitSessionManager.detectedDaemonAuthMode(
            infoDictionary: [:],
            bundlePath: daemonHelperBundle
        ) == "userclient-access")
    }
}
#endif
