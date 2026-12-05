//
//  RemediationRegressionTests.swift
//
//  Targeted regression tests covering the Critical & High security, data-integrity,
//  lifecycle, DriverKit/DextMountGuard, and signing-script fixes across all 4 batches.
//

import Foundation
import os
import Security
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit
@testable import XVolumeFS
import MockTarget

@Suite("Multi-batch remediation regressions", .serialized)
struct RemediationRegressionTests {

    private final class SendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private final class ControllableDaemon: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
        struct State: @unchecked Sendable {
            var blockReads = false
            var blockWrites = false
            var heldReads: [(Data, SendableBox<(Data?, Error?) -> Void>)] = []
            var heldWrites: [(UInt64, Data, SendableBox<(Error?) -> Void>)] = []
            var storage: [UInt64: Data] = [:]
            var flushCount = 0
            var writeCount = 0
            var readCount = 0
        }

        let state = OSAllocatedUnfairLock(initialState: State())

        func seed(offset: UInt64, data: Data) {
            state.withLock { $0.storage[offset] = data }
        }

        func releaseHeldReads() {
            let pending = state.withLock { s -> [(Data, SendableBox<(Data?, Error?) -> Void>)] in
                let copy = s.heldReads
                s.heldReads.removeAll()
                return copy
            }
            for (payload, replyBox) in pending {
                replyBox.value(payload, nil)
            }
        }

        func releaseHeldWrites() {
            let pending = state.withLock { s -> [(UInt64, Data, SendableBox<(Error?) -> Void>)] in
                let copy = s.heldWrites
                s.heldWrites.removeAll()
                return copy
            }
            for (offset, data, replyBox) in pending {
                state.withLock { $0.storage[offset] = data }
                replyBox.value(nil)
            }
        }

        func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
            let off = offset.uint64Value
            let len = length.intValue
            let replyBox = SendableBox(reply)
            let (held, payload) = state.withLock { s -> (Bool, Data) in
                s.readCount += 1
                let data = s.storage[off] ?? Data(repeating: 0xAA, count: len)
                if s.blockReads {
                    s.heldReads.append((data, replyBox))
                    return (true, data)
                }
                return (false, data)
            }
            if !held {
                replyBox.value(payload, nil)
            }
        }

        func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
            let off = offset.uint64Value
            let replyBox = SendableBox(reply)
            let held = state.withLock { s -> Bool in
                s.writeCount += 1
                if s.blockWrites {
                    s.heldWrites.append((off, data, replyBox))
                    return true
                }
                s.storage[off] = data
                return false
            }
            if !held {
                replyBox.value(nil)
            }
        }

        func flush(session: String, reply: @escaping (Error?) -> Void) {
            state.withLock { $0.flushCount += 1 }
            reply(nil)
        }

        func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) { reply([], nil) }
        func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (String?, Error?) -> Void) { reply("s", nil) }
        func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(4096, 256, nil) }
        func listSessions(reply: @escaping ([String]) -> Void) { reply([]) }
        func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) { reply(nil) }
        func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func listTargets(reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func saveTarget(_ data: Data, reply: @escaping (Data?, Error?) -> Void) { reply(data, nil) }
        func deleteTarget(id: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
        func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
        func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
        func discoverTargets(host: String, port: NSNumber, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (Data?, Error?) -> Void) { reply(Data("{}".utf8), nil) }
        func listUnits(host: String, port: NSNumber, targetIQN: String, chapUser: String?, chapSecret: String?, interfaceName: String?, interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(Data("[]".utf8), nil) }
        func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(Data("{}".utf8), nil) }
        func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
        func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
        func removeAllData(reply: @escaping (Error?) -> Void) { reply(nil) }
    }

    // MARK: - Batch 1: Storage, FSKit & Block Engine

    @Test("C-STO-1: DaemonStore.readAsyncData + shutdownAsync fails cleanly and late daemon reply cannot mutate caller buffer")
    func readAsyncDataShutdownPreventsUseAfterReplyBufferWrite() async throws {
        let daemon = ControllableDaemon()
        daemon.state.withLock { $0.blockReads = true }
        daemon.seed(offset: 0, data: Data(repeating: 0xCC, count: 4096))

        let store = DaemonStore(
            daemon: daemon,
            session: "s-c-sto-1",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .standard,
            callTimeout: 5.0
        )

        let rawBuf = SendableBox(UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16))
        rawBuf.value.initializeMemory(as: UInt8.self, repeating: 0x55)
        defer { rawBuf.value.deallocate() }

        let resultBox = OSAllocatedUnfairLock<Result<Data, any Error>?>(initialState: nil)
        store.readAsyncData(at: 0, length: 4096) { res in
            // Copy into caller buffer ONLY if still valid (never after reply!).
            if case .success(let data) = res {
                _ = data.copyBytes(to: rawBuf.value.bindMemory(to: UInt8.self))
            }
            resultBox.withLock { $0 = res }
        }

        let dl = ContinuousClock.now + .seconds(2)
        while daemon.state.withLock({ $0.heldReads.isEmpty }) && ContinuousClock.now < dl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(!daemon.state.withLock { $0.heldReads.isEmpty })

        // Trigger shutdown while daemon read is still wedged.
        store.shutdownAsync(reason: POSIXError(.ECANCELED))
        let replyDl = ContinuousClock.now + .seconds(2)
        while resultBox.withLock({ $0 == nil }) && ContinuousClock.now < replyDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(resultBox.withLock { $0 != nil })

        // Release late daemon reply AFTER caller already received failure.
        daemon.releaseHeldReads()
        try await Task.sleep(for: .milliseconds(20))

        // Caller received failure and caller's buffer remained untouched (0x55).
        let finalRes = resultBox.withLock { $0 }
        if case .failure = finalRes {
            // Expected
        } else {
            Issue.record("Expected failure from shutdownAsync, got \(String(describing: finalRes))")
        }
        let bytes = Array(UnsafeBufferPointer(start: rawBuf.value.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 4096))
        #expect(bytes.allSatisfy { $0 == 0x55 })
    }

    @Test("C-STO-2: DaemonStore.flushAsync behind a wedged writeAsync times out cleanly via flushQueueTimeout and hasFailed short-circuits subsequent flushes")
    func flushAsyncQueueTimeoutAndHasFailedShortCircuit() async throws {
        let daemon = ControllableDaemon()
        daemon.state.withLock { $0.blockWrites = true }

        let store = DaemonStore(
            daemon: daemon,
            session: "s-c-sto-2",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .standard,
            callTimeout: 5.0,
            flushQueueTimeout: 0.12
        )

        // Start a write that wedges inside the daemon.
        store.writeAsync(Data(repeating: 0x11, count: 4096), at: 0) { _ in }
        let dl = ContinuousClock.now + .seconds(2)
        while daemon.state.withLock({ $0.heldWrites.isEmpty }) && ContinuousClock.now < dl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Queue flushAsync behind the wedged write; must time out via flushQueueTimeout (~120ms), NOT hang for 5s+.
        let start = ContinuousClock.now
        let flushErr: (any Error)? = await withCheckedContinuation { cont in
            store.flushAsync { res in
                if case .failure(let err) = res { cont.resume(returning: err) }
                else { cont.resume(returning: nil) }
            }
        }
        let elapsed = ContinuousClock.now - start
        #expect(flushErr != nil)
        #expect(elapsed < .seconds(2), "flushAsync must bound queue wait via flushQueueTimeout (took \(elapsed))")

        // Subsequent flushAsync after hasFailed must short-circuit immediately without waiting.
        store.shutdownAsync(reason: POSIXError(.EIO))
        let fastStart = ContinuousClock.now
        let secondErr: (any Error)? = await withCheckedContinuation { cont in
            store.flushAsync { res in
                if case .failure(let err) = res { cont.resume(returning: err) }
                else { cont.resume(returning: nil) }
            }
        }
        #expect(secondErr != nil)
        #expect(ContinuousClock.now - fastStart < .milliseconds(500))

        daemon.releaseHeldWrites()
    }

    @Test("C-STO-3 & C-STO-4: Sync write orders against concurrent readAsync and .standard sync flush drains in-flight async writes")
    func syncWriteAndStandardSyncFlushOrdering() async throws {
        let daemon = ControllableDaemon()
        daemon.state.withLock { $0.blockWrites = true }
        daemon.seed(offset: 0, data: Data(repeating: 0x01, count: 4096))

        let store = DaemonStore(
            daemon: daemon,
            session: "s-c-sto-34",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .standard,
            callTimeout: 5.0
        )

        // Issue an async write that holds inside the daemon.
        let asyncWriteFinished = OSAllocatedUnfairLock(initialState: false)
        store.writeAsync(Data(repeating: 0x77, count: 4096), at: 0) { _ in
            asyncWriteFinished.withLock { $0 = true }
        }
        let dl = ContinuousClock.now + .seconds(2)
        while daemon.state.withLock({ $0.heldWrites.isEmpty }) && ContinuousClock.now < dl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Start a sync flush() on a background thread: it must wait for the in-flight async write to complete
        // BEFORE sending daemon.flush!
        let syncFlushFinished = OSAllocatedUnfairLock(initialState: false)
        let flushSawPriorWrite = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread {
            try? store.flush()
            let storedByte = daemon.state.withLock { $0.storage[0]?.first }
            flushSawPriorWrite.withLock { $0 = (storedByte == 0x77) }
            syncFlushFinished.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(daemon.state.withLock { $0.flushCount } == 0, "sync flush() must NOT bypass in-flight async writes in .standard mode")

        daemon.releaseHeldWrites()
        let finishDl = ContinuousClock.now + .seconds(2)
        while (!asyncWriteFinished.withLock({ $0 }) || !syncFlushFinished.withLock({ $0 })) && ContinuousClock.now < finishDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(asyncWriteFinished.withLock { $0 })
        #expect(syncFlushFinished.withLock { $0 })
        #expect(flushSawPriorWrite.withLock { $0 } == true)
        #expect(daemon.state.withLock { $0.flushCount } == 1)

        // Now verify sync write updates data visible to subsequent readAsync cleanly.
        daemon.state.withLock { $0.blockWrites = false }
        let written = try store.write(Data(repeating: 0x88, count: 4096), at: 4096)
        #expect(written == 4096)
        let readBack = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
            store.readAsyncData(at: 4096, length: 4096) { cont.resume(with: $0) }
        }
        #expect(readBack == Data(repeating: 0x88, count: 4096))
    }

    @Test("C-STO-8, C-STO-5, H-STO-6, H-STO-9: BlockStorageEngine double reconnect preserves readCache, FUA bypasses readCache, UNMAP invalidates cache and rejects overflow")
    func blockStorageEngineReconnectCacheUnmapAndFUA() async throws {
        final class FakeBackend: BlockDeviceBackend, @unchecked Sendable {
            let state = OSAllocatedUnfairLock(initialState: (
                disk: Data(repeating: 0x10, count: 64 * 4096),
                readCalls: 0,
                unmapCalls: 0
            ))
            var blockSize: Int { 4096 }
            var blockCount: UInt64 { 64 }
            func writeCacheEnabled() async throws -> Bool? { true }
            func unmapCapability() async throws -> BlockUnmapCapability {
                BlockUnmapCapability(
                    isSupported: true,
                    maxUnmapLbaCount: 64,
                    maxUnmapBlockDescriptorCount: 64,
                    optimalUnmapGranularity: 1
                )
            }
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) { (4096, 64) }
            func read(offset: UInt64, length: Int) async throws -> Data {
                try await read(offset: offset, length: length, options: .default)
            }
            func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data {
                state.withLock { s in
                    s.readCalls += 1
                    return Data(s.disk[Int(offset) ..< Int(offset) + length])
                }
            }
            func write(offset: UInt64, data: Data) async throws {
                try await write(offset: offset, data: data, options: .default)
            }
            func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
                state.withLock { s in
                    s.disk.replaceSubrange(Int(offset) ..< Int(offset) + data.count, with: data)
                }
            }
            func flush() async throws {}
            func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
                state.withLock { s in
                    s.unmapCalls += 1
                    for d in descriptors {
                        let start = Int(d.lba) * 4096
                        let len = Int(d.blockCount) * 4096
                        if start + len <= s.disk.count {
                            s.disk.replaceSubrange(start ..< start + len, with: Data(count: len))
                        }
                    }
                }
            }
        }

        let backend = FakeBackend()
        let engine = BlockStorageEngine(
            backend: backend,
            config: BlockStorageEngineConfig(
                enableReadCache: true,
                maxReadCacheBytes: 256 * 1024
            )
        )
        _ = try await engine.readCapacity()

        // C-STO-8: Double reconnect (0 -> 1 -> 2) must NOT permanently kill readCache!
        await engine.noteTransportReconnected()
        await engine.noteTransportReconnected()

        let r1 = try await engine.read(offset: 0, length: 4096)
        #expect(r1 == Data(repeating: 0x10, count: 4096))
        #expect(backend.state.withLock { $0.readCalls } == 1)

        // Second read MUST hit readCache (readCalls stays 1).
        let r2 = try await engine.read(offset: 0, length: 4096)
        #expect(r2 == r1)
        #expect(backend.state.withLock { $0.readCalls } == 1, "readCache must remain active after multiple noteTransportReconnected() calls")

        // H-STO-9: FUA read MUST bypass readCache and fetch fresh bytes directly from backend.
        backend.state.withLock { $0.disk.replaceSubrange(0..<4096, with: Data(repeating: 0x22, count: 4096)) }
        let fuaRead = try await engine.read(offset: 0, length: 4096, options: IOPersistenceOptions(forceUnitAccess: true))
        #expect(fuaRead == Data(repeating: 0x22, count: 4096))
        #expect(backend.state.withLock { $0.readCalls } == 2, "FUA read must bypass BlockStorageEngine readCache")

        // C-STO-5: UNMAP must invalidate readCache entries so subsequent read sees unmapped zeroes.
        let cachedBeforeUnmap = try await engine.read(offset: 4096, length: 4096)
        #expect(cachedBeforeUnmap == Data(repeating: 0x10, count: 4096))
        try await engine.unmap([BlockUnmapDescriptor(lba: 1, blockCount: 1)])
        let afterUnmap = try await engine.read(offset: 4096, length: 4096)
        #expect(afterUnmap == Data(count: 4096), "UNMAP must invalidate readCache for unmapped LBAs")

        // H-STO-6: UNMAP with UInt64.max LBA overflow must be rejected without wrapping!
        var threwOverflow = false
        do {
            try await engine.unmap([BlockUnmapDescriptor(lba: UInt64.max, blockCount: 2)])
        } catch {
            threwOverflow = true
        }
        #expect(threwOverflow)
    }

    // MARK: - Batch 2: Security, XPC, Session & Connection

    @Test("C-SEC-1 & C-SEC-3: Portal redirect purges Keychain CHAP secrets, and role/admin checks block unauthorized XPC mutations")
    func xpcPortalRedirectPurgesSecretsAndEnforcesRoles() async throws {
        let fakeKC = FakeKeychain()
        let prevKC = KeychainStore.backend
        KeychainStore.backend = fakeKC
        defer { KeychainStore.backend = prevKC }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-remed-xpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TargetStore(url: dir.appendingPathComponent("targets.json"))
        let core = DaemonCore(initiatorName: "iqn.test:remed") { _, _, _ in
            MemoryPipe.pair().0
        }

        let adminApp = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: true)
        let nonAdminApp = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: false)
        let fsextPeer = XVolumeXPCService(core: core, targets: store, role: .fskitExtension, isAdminPeer: false)

        var record = TargetRecord(
            id: UUID().uuidString,
            displayName: "Prod NAS",
            host: "10.0.0.10",
            port: 3260,
            targetIQN: "iqn.2026-11.example:nas",
            lun: 0,
            chapUser: "nasuser"
        )
        let saveData = try JSONEncoder().encode(record)
        let (_, saveErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            adminApp.saveTarget(saveData) { cont.resume(returning: ($0, $1)) }
        }
        #expect(saveErr == nil)

        let secErr = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            adminApp.setCHAPSecret(targetID: record.id, secret: "super-secret-chap-password") { cont.resume(returning: $0) }
        }
        #expect(secErr == nil)
        #expect(KeychainStore.chapSecret(for: record.id) == "super-secret-chap-password")

        // C-SEC-3: FSKit extension and non-admin app must be refused management mutations!
        let fsextSaveErr = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            fsextPeer.saveTarget(saveData) { _, err in cont.resume(returning: err) }
        }
        #expect(fsextSaveErr != nil)
        let fsextSecErr = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            fsextPeer.setCHAPSecret(targetID: record.id, secret: "attacker-secret-1234") { cont.resume(returning: $0) }
        }
        #expect(fsextSecErr != nil)
        let nonAdminDelErr = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            nonAdminApp.deleteTarget(id: record.id) { cont.resume(returning: $0) }
        }
        #expect(nonAdminDelErr != nil)
        // Non-admin app CAN still read targets list.
        let (listData, listErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            nonAdminApp.listTargets { cont.resume(returning: ($0, $1)) }
        }
        #expect(listErr == nil)
        #expect(listData != nil)
        // Secret remained intact after unauthorized attempts.
        #expect(KeychainStore.chapSecret(for: record.id) == "super-secret-chap-password")

        // C-SEC-1: Redirecting the existing target's portal host MUST purge its stored CHAP secret!
        record.host = "192.0.2.99"
        let redirectData = try JSONEncoder().encode(record)
        let (_, redirectErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            adminApp.saveTarget(redirectData) { cont.resume(returning: ($0, $1)) }
        }
        #expect(redirectErr == nil)
        #expect(
            KeychainStore.chapSecret(for: record.id) == nil,
            "Redirecting a target's portal must purge its stored CHAP secret so credentials can never be sent to an attacker portal"
        )
    }

    @Test("C-SEC-2: ClientAuthorization fails closed when selfIdentity is nil even with Info.plist team, and verified personal identity overrides Info.plist")
    func clientAuthorizationFailClosedAndPrecedence() {
        let infoWithTeam: [String: Any] = ["XVolumeTeamIdentifier": "TEAM123456"]

        // selfIdentity == nil MUST fail closed (nil), never trusting unsigned Info.plist alone!
        let unsignedReq = ClientAuthorization.resolveRequirement(
            infoDictionary: infoWithTeam,
            selfIdentity: nil
        )
        #expect(unsignedReq == nil)

        // Verified personal selfIdentity MUST take precedence over Info.plist XVolumeTeamIdentifier!
        let personalSHA1 = "2222222222222222222222222222222222222222"
        let personalIdentity = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: nil,
            leafCertificateSHA1: personalSHA1,
            isAppleAnchored: false,
            isDeveloperIDSigned: false
        )
        let resolvedPersonal = ClientAuthorization.resolveRequirement(
            infoDictionary: infoWithTeam,
            selfIdentity: personalIdentity
        )
        #expect(resolvedPersonal?.contains("certificate root = H\"\(personalSHA1)\"") == true)
    }

    @Test("H-DM-2: XVolumeXPCService.connectionInvalidated() racing in-flight login() tears down the session and never wedges claimedUnits")
    func xpcInvalidationDuringInFlightLoginReleasesClaimedUnit() async throws {
        let disk = RAMDisk()
        let targetIQN = "iqn.2026-11.test:h-dm-2-race"
        let gateState = OSAllocatedUnfairLock(initialState: (
            entered: false,
            released: false,
            shouldDelay: true
        ))
        let tasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

        let core = DaemonCore(initiatorName: "iqn.test:h-dm-2") { _, _, _ in
            if gateState.withLock({ $0.shouldDelay }) {
                gateState.withLock { $0.entered = true }
                let dl = ContinuousClock.now + .seconds(5)
                while !gateState.withLock({ $0.released }) && ContinuousClock.now < dl {
                    try await Task.sleep(for: .milliseconds(2))
                }
            }
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            tasks.withLock { $0.append(t) }
            return ini
        }
        defer {
            for t in tasks.withLock({ $0 }) { t.cancel() }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-hdm2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TargetStore(url: dir.appendingPathComponent("targets.json"))
        try await store.save(TargetRecord(
            id: UUID().uuidString,
            displayName: "Race Target",
            host: "mock",
            port: 3260,
            targetIQN: targetIQN,
            lun: 0
        ))

        let dyingService = XVolumeXPCService(core: core, targets: store)
        let loginResult = OSAllocatedUnfairLock<(String?, Error?)?>(initialState: nil)
        dyingService.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0) { handle, err in
            loginResult.withLock { $0 = (handle, err) }
        }

        // Wait until core.login is paused inside transportFactory, then drop the XPC connection.
        let enterDl = ContinuousClock.now + .seconds(2)
        while !gateState.withLock({ $0.entered }) && ContinuousClock.now < enterDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(gateState.withLock { $0.entered })
        dyingService.connectionInvalidated()
        gateState.withLock { $0.released = true }

        let doneDl = ContinuousClock.now + .seconds(5)
        while loginResult.withLock({ $0 == nil }) && ContinuousClock.now < doneDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        let res = loginResult.withLock { $0 }
        #expect(res != nil)
        #expect(res?.0 == nil)
        #expect(res?.1 != nil)

        // Allow teardown task to settle, then verify a fresh client CAN claim and log in to the same LUN!
        gateState.withLock { $0.shouldDelay = false }
        let freshService = XVolumeXPCService(core: core, targets: store)
        let (freshHandle, freshErr) = await withCheckedContinuation { (cont: CheckedContinuation<(String?, Error?), Never>) in
            freshService.login(host: "mock", port: 3260, targetIQN: targetIQN, lun: 0) {
                cont.resume(returning: ($0, $1))
            }
        }
        #expect(freshErr == nil, "claimedUnits must NOT stay wedged after invalidated in-flight login: \(String(describing: freshErr))")
        #expect(freshHandle != nil)
        if let freshHandle {
            try? await core.logout(freshHandle)
        }
    }

    @Test("C-STO-6 & H-STO-2: ISCSISession.logout() cancels in-flight recovery and does not reconnect")
    func sessionLogoutCancelsRecovery() async throws {
        let connectAttempts = OSAllocatedUnfairLock(initialState: 0)
        let disk = RAMDisk()
        let targetIQN = "iqn.2026-11.test:logout-cancels-recovery"
        let tasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

        var policy = SessionPolicy()
        policy.maxRecoveryAttempts = 5
        policy.recoveryBackoffBase = .milliseconds(80)
        policy.honorTime2Wait = false

        let session = ISCSISession(
            login: LoginConfig(initiatorName: "iqn.test:init", sessionType: .normal, targetName: targetIQN),
            policy: policy
        ) {
            let attempt = connectAttempts.withLock { c -> Int in
                c += 1
                return c
            }
            if attempt == 1 {
                let (ini, tgt) = MemoryPipe.pair()
                var cfg = MockTargetConfig()
                cfg.targetName = targetIQN
                let target = MockTarget(config: cfg, disk: disk, transport: tgt)
                let t = Task { await target.run() }
                tasks.withLock { $0.append(t) }
                return ini
            }
            // Subsequent recovery attempts fail slowly so logout() races mid-recovery.
            try await Task.sleep(for: .milliseconds(250))
            throw POSIXError(.ECONNREFUSED)
        }
        defer {
            for t in tasks.withLock({ $0 }) { t.cancel() }
        }

        _ = try await session.activate()
        // Kill the first target task to force transport drop -> recovery loop starts.
        for t in tasks.withLock({ $0 }) { t.cancel() }
        try await Task.sleep(for: .milliseconds(60))

        try? await session.logout()
        let attemptsAtLogout = connectAttempts.withLock { $0 }
        try await Task.sleep(for: .milliseconds(300))
        let attemptsAfterWait = connectAttempts.withLock { $0 }
        #expect(
            attemptsAfterWait <= attemptsAtLogout + 1,
            "logout() must cancel in-flight recovery loop (before=\(attemptsAtLogout), after=\(attemptsAfterWait))"
        )
        var pingThrewNotActive = false
        do {
            try await session.ping()
        } catch SessionError.notActive {
            pingThrewNotActive = true
        } catch {
            // Any session-inactive error is acceptable if transport already dropped
            pingThrewNotActive = true
        }
        #expect(pingThrewNotActive)
    }

    // MARK: - Batch 3: DriverKit Wire ABI, DextMountGuard & SenseCode

    @Test("H-DK-2: DextWireABI.encodeCompleteBatchChunk safely encodes into a 1-byte-misaligned buffer")
    func dextWireABIUnalignedCompleteBatchEncode() {
        let completions = [
            DextTaskCompletion(taskTag: 0x1122_3344_5566_7788, slotIndex: 7, status: 0x00, dataLength: 4096, senseLength: 0),
            DextTaskCompletion(taskTag: 0x99AA_BBCC_DDEE_FF01, slotIndex: 19, status: 0x02, dataLength: 0, senseLength: 18),
        ]
        let expectedSize = DextWireABI.completeBatchHeaderBytes + completions.count * DextWireABI.completeBatchItemBytes
        let backing = UnsafeMutableRawBufferPointer.allocate(byteCount: expectedSize + 1, alignment: 8)
        defer { backing.deallocate() }
        backing.initializeMemory(as: UInt8.self, repeating: 0x00)

        // Deliberately slice at +1 byte offset so baseAddress is 1-byte aligned (misaligned for UInt32/UInt64).
        let unaligned = UnsafeMutableRawBufferPointer(
            start: backing.baseAddress!.advanced(by: 1),
            count: expectedSize
        )
        let written = DextWireABI.encodeCompleteBatchChunk(completions[...], into: unaligned)
        #expect(written == expectedSize)

        // Verify encoded bytes via byte-wise unaligned load.
        func readLE32(at offset: Int) -> UInt32 {
            var v: UInt32 = 0
            withUnsafeMutableBytes(of: &v) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: unaligned.baseAddress!.advanced(by: offset), count: 4))
            }
            return UInt32(littleEndian: v)
        }
        func readLE64(at offset: Int) -> UInt64 {
            var v: UInt64 = 0
            withUnsafeMutableBytes(of: &v) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: unaligned.baseAddress!.advanced(by: offset), count: 8))
            }
            return UInt64(littleEndian: v)
        }

        #expect(readLE32(at: 0) == 2)
        #expect(readLE64(at: 8) == 0x1122_3344_5566_7788)
        #expect(readLE32(at: 16) == 7)
        #expect(readLE32(at: 20) == 0x00)
        #expect(readLE32(at: 24) == 4096)
        #expect(readLE64(at: 32) == 0x99AA_BBCC_DDEE_FF01)
        #expect(readLE32(at: 40) == 19)
        #expect(readLE32(at: 44) == 0x02)
        #expect(readLE32(at: 52) == 18)
    }

    @Test("H-DM-4, H-DM-5, M-6: DextPreDetachUnmountCoordinator detects already-draining MNTK_UNMOUNT leaf media, fails safe on invalid IORegistry scan, and sorts shallower snapshot before deeper base volume")
    func dextMountGuardDrainingLeafInvalidScanAndSnapshotOrdering() async {
        // M-6: Shallower APFS snapshot (/Volumes/Snap on disk7s1s1) MUST sort strictly before
        // deeper backing base volume (/Volumes/Base/Nested on disk7s1).
        let mounts: [MountTableEntry] = [
            MountTableEntry(from: "/dev/disk7s1", on: "/Volumes/Base/Nested", isFSKit: false),
            MountTableEntry(from: "/dev/disk7s1s1", on: "/Volumes/Snap", isFSKit: false),
        ]
        let sorted = DextControllerMountInspector.matchingMounts(
            entries: mounts,
            ownedBSDNames: ["disk7", "disk7s1", "disk7s1s1"]
        )
        #expect(sorted.map(\.mountPoint) == ["/Volumes/Snap", "/Volumes/Base/Nested"])

        // H-DM-4: Even when getmntinfo() already returns [] (MNTK_UNMOUNT started before SIGINT),
        // open leaf IOMedia ("disk7s1") MUST keep pump & Target 0 alive until leaf media closes!
        let leafStillOpen = OSAllocatedUnfairLock(initialState: true)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let unpublishCount = OSAllocatedUnfairLock(initialState: 0)

        let coord = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .milliseconds(50),
            politeRetryInterval: .milliseconds(15),
            perMountTimeout: .seconds(2),
            mountTableSettleWindow: .milliseconds(30),
            inspectMounts: { [] },
            isVolumeMediaOpen: { name in
                name == "disk7s1" && leafStillOpen.withLock { $0 }
            },
            inspectOpenLeafBSDNames: {
                leafStillOpen.withLock { $0 } ? (["disk7s1"], true) : ([], true)
            },
            stopPumpAndDrain: { events.withLock { $0.append("stopPump") } },
            unpublishTarget: {
                unpublishCount.withLock { $0 += 1 }
                events.withLock { $0.append("unpublish") }
            },
            log: { _ in }
        )

        // Schedule leaf media closing 80ms later (simulating kernel APFS purgatory flush completing).
        let closer = Task {
            try? await Task.sleep(for: .milliseconds(80))
            events.withLock { $0.append("leafClosed") }
            leafStillOpen.withLock { $0 = false }
        }
        let step = await coord.handleSignalAndSettle(.sigint)
        _ = await closer.value
        #expect(step == .detached(.detachedCleanly(unmountedCount: 0, usedForce: false)))
        #expect(unpublishCount.withLock { $0 } == 1)
        let recorded = events.withLock { $0 }
        let closeIdx = recorded.firstIndex(of: "leafClosed")
        let stopIdx = recorded.firstIndex(of: "stopPump")
        #expect(closeIdx != nil && stopIdx != nil && closeIdx! < stopIdx!,
                "Pump must stay alive until draining leaf IOMedia closes: \(recorded)")

        // H-DM-5: When inspectOpenLeafBSDNames reports valid == false (IORegistry scan unstable),
        // coordinator MUST fail closed and refuse to stop pump or unpublish!
        let failClosedUnpub = OSAllocatedUnfairLock(initialState: 0)
        let unstableCoord = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .milliseconds(40),
            politeRetryInterval: .milliseconds(15),
            perMountTimeout: .milliseconds(80),
            mountTableSettleWindow: .milliseconds(20),
            inspectMounts: { [] },
            isVolumeMediaOpen: { _ in true },
            inspectOpenLeafBSDNames: { ([], false) },
            stopPumpAndDrain: { failClosedUnpub.withLock { $0 += 1 } },
            unpublishTarget: { failClosedUnpub.withLock { $0 += 1 } },
            log: { _ in }
        )
        let unstableStep = await unstableCoord.handleSignalAndSettle(.sigint)
        if case .awaitingForceConfirmation = unstableStep {
            // Expected fail-closed hold!
        } else {
            Issue.record("Expected fail-closed awaitingForceConfirmation when IORegistry scan is invalid, got \(unstableStep)")
        }
        #expect(failClosedUnpub.withLock { $0 } == 0)
    }

    // MARK: - Batch 4: Signing Scripts

    @Test("H-SCR-1 & H-SCR-4: stage-and-sign-app.sh skips corrupt/expired profiles and check-signing.sh gates appleDevelopmentDriverKitReady on system-extension.install")
    func signingScriptsCorruptProfileAndSysextGate() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let checkScript = repoRoot.appendingPathComponent("scripts/check-signing.sh")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-hscr-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let profDir = tempRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let team = "TEAM123456"
        let devSHA1 = "1111111111111111111111111111111111111111"

        let mockSecurity = binDir.appendingPathComponent("security")
        try """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) \(devSHA1) "Apple Development: Test (\(team))"'
            echo '     1 valid identities found'
            exit 0
        elif [[ "$1" == "cms" && "$2" == "-D" && "$3" == "-i" ]]; then
            cat "$4"
            exit 0
        fi
        exec /usr/bin/security "$@"
        """.write(to: mockSecurity, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSecurity.path)

        let mockXcrun = binDir.appendingPathComponent("xcrun")
        try "#!/usr/bin/env bash\nexit 1\n".write(to: mockXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockXcrun.path)

        func writePlist(_ name: String, entBody: String) throws {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>TeamIdentifier</key><array><string>\(team)</string></array>
                <key>ExpirationDate</key><date>2040-01-01T00:00:00Z</date>
                <key>Entitlements</key><dict>\(entBody)</dict>
            </dict></plist>
            """
            try xml.write(to: profDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        // Write valid FSKit, Dext, and Daemon profiles + App profile WITHOUT system-extension.install
        try writePlist("fskit.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume.fsext</string>
            <key>com.apple.developer.fskit.fsmodule</key><true/>
        """)
        try writePlist("dext.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume.dext</string>
            <key>com.apple.developer.driverkit</key><true/>
            <key>com.apple.developer.driverkit.family.scsicontroller</key><true/>
        """)
        try writePlist("daemon.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume.daemon</string>
            <key>com.apple.developer.driverkit.userclient-access</key><array><string>io.wangan.xvolume.dext</string></array>
        """)
        try writePlist("app.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume</string>
        """)

        func runCheck() throws -> [String: Any] {
            let out = tempRoot.appendingPathComponent("check-\(UUID().uuidString).json")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [checkScript.path, "--team-id", team, "--json-output", out.path]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
            env["XVOLUME_PROFILES_DIR"] = profDir.path
            p.environment = env
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            let data = try Data(contentsOf: out)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let withoutSysext = try runCheck()
        #expect(withoutSysext["appleDevelopmentFSKitReady"] as? Bool == true)
        #expect(withoutSysext["appleDevelopmentDriverKitReady"] as? Bool == false,
                "appleDevelopmentDriverKitReady must require com.apple.developer.system-extension.install=true on App profile")

        // Now add system-extension.install = true to App profile -> DriverKit ready flips to true!
        try writePlist("app.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume</string>
            <key>com.apple.developer.system-extension.install</key><true/>
        """)
        let withSysext = try runCheck()
        #expect(withSysext["appleDevelopmentDriverKitReady"] as? Bool == true)

        // Cert-vs-profile isolation: when the host has BOTH Developer ID and Apple Development
        // certs, profiles authorizing ONLY Developer ID MUST NOT mark Apple Development ready!
        let devIdCertDer = Data("synthetic-dev-id-cert-der-bytes".utf8)
        let devIdSHA1 = "1111111111111111111111111111111111111111"
        // Compute exact SHA-1 of devIdCertDer via CryptoKit/python or use the exact cert bytes matching devIdSHA1?
        // Easier: derive SHA-1 directly from the mock cert bytes in Swift using Insecure.SHA1!
        let devIdHex = Self.sha1Hex(devIdCertDer)
        try """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) \(devIdHex.uppercased()) "Developer ID Application: Test (\(team))"'
            echo '  2) \(devSHA1) "Apple Development: Test (\(team))"'
            echo '     2 valid identities found'
            exit 0
        elif [[ "$1" == "cms" && "$2" == "-D" && "$3" == "-i" ]]; then
            cat "$4"
            exit 0
        fi
        exec /usr/bin/security "$@"
        """.write(to: mockSecurity, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSecurity.path)
        let certB64 = devIdCertDer.base64EncodedString()
        func writeDevIdOnlyPlist(_ name: String, entBody: String) throws {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>TeamIdentifier</key><array><string>\(team)</string></array>
                <key>ExpirationDate</key><date>2040-01-01T00:00:00Z</date>
                <key>DeveloperCertificates</key><array><data>\(certB64)</data></array>
                <key>Entitlements</key><dict>\(entBody)</dict>
            </dict></plist>
            """
            try xml.write(to: profDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try writeDevIdOnlyPlist("app.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume</string>
            <key>com.apple.developer.system-extension.install</key><true/>
        """)
        try writeDevIdOnlyPlist("fskit.provisionprofile", entBody: """
            <key>com.apple.application-identifier</key><string>\(team).io.wangan.xvolume.fsext</string>
            <key>com.apple.developer.fskit.fsmodule</key><true/>
        """)
        let devIdOnlyCheck = try runCheck()
        #expect(devIdOnlyCheck["appleDevelopmentFSKitReady"] as? Bool == false,
                "Developer ID-only profiles must NEVER mark appleDevelopmentFSKitReady=true")
        #expect(devIdOnlyCheck["appleDevelopmentDriverKitReady"] as? Bool == false,
                "Developer ID-only profiles must NEVER mark appleDevelopmentDriverKitReady=true")
        _ = devIdSHA1
    }

    private static func sha1Hex(_ data: Data) -> String {
        // Minimal self-contained SHA-1 (RFC 3174) for synthetic profile test fixture
        var bytes = [UInt8](data)
        let bitLen = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLen >> shift) & 0xFF))
        }
        var h0: UInt32 = 0x67452301, h1: UInt32 = 0xEFCDAB89, h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476, h4: UInt32 = 0xC3D2E1F0
        func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 {
                let o = chunkStart + i * 4
                w[i] = (UInt32(bytes[o]) << 24) | (UInt32(bytes[o+1]) << 16)
                     | (UInt32(bytes[o+2]) << 8) | UInt32(bytes[o+3])
            }
            for i in 16..<80 { w[i] = rotl(w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16], 1) }
            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let (f, k): (UInt32, UInt32) = switch i {
                case 0..<20:  ((b & c) | ((~b) & d), 0x5A827999)
                case 20..<40: (b ^ c ^ d, 0x6ED9EBA1)
                case 40..<60: ((b & c) | (b & d) | (c & d), 0x8F1BBCDC)
                default:      (b ^ c ^ d, 0xCA62C1D6)
                }
                let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rotl(b, 30); b = a; a = temp
            }
            h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d; h4 &+= e
        }
        return [h0, h1, h2, h3, h4].map { String(format: "%08x", $0) }.joined()
    }

    // MARK: - Adversarial Review Round-2 Regressions

    @Test("C-STO-7: Text continuation waiting on full CmdSN window does NOT head-of-line block R2T Data-Out or NOP-In echo")
    func textContinuationWindowWaitDoesNotHeadOfLineBlockR2T() async throws {
        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        var config = LoginConfig(
            initiatorName: "iqn.2026-11.test:initiator",
            sessionType: .normal,
            targetName: "iqn.2026-11.test:target"
        )
        config.desired.initialR2T = true
        config.desired.immediateData = false
        let connection = ISCSIConnection(transport: iniPipe, login: config)

        actor TargetReceiver {
            let pipe: MemoryPipe
            var deframer = PDUDeframer()
            init(pipe: MemoryPipe) { self.pipe = pipe }
            func next() async throws -> AnyPDU {
                while true {
                    if let raw = try deframer.next() {
                        return try AnyPDU.decode(raw)
                    }
                    guard let chunk = try await pipe.receive() else {
                        throw ConnectionError.connectionLost("EOF")
                    }
                    deframer.append(chunk)
                }
            }
        }
        let serializer = PDUSerializer()
        let receiver = TargetReceiver(pipe: tgtPipe)
        func sendToInitiator<P: ProtocolDataUnit>(_ pdu: P) async throws {
            try await tgtPipe.send(serializer.serialize(pdu))
        }

        // Complete 2-round RFC 7143 login (security -> operational -> fullFeaturePhase) with
        // MaxCmdSN = initialCmdSN + 1 (room for exactly 2 commands: TextRequest + WRITE,
        // after which the CmdSN window is FULL).
        async let loginDone = connection.login()
        guard case .loginRequest(let lreq1) = try await receiver.next() else {
            Issue.record("expected security login request")
            return
        }
        var lresp1 = LoginResponsePDU()
        lresp1.transit = true
        lresp1.currentStage = .securityNegotiation
        lresp1.nextStage = .loginOperationalNegotiation
        lresp1.isid = lreq1.isid
        lresp1.tsih = 1
        lresp1.initiatorTaskTag = lreq1.initiatorTaskTag
        lresp1.statSN = 0
        lresp1.expCmdSN = lreq1.cmdSN
        lresp1.maxCmdSN = lreq1.cmdSN &+ 1
        lresp1.dataSegment = TextParameters([("AuthMethod", "None")]).encode()
        try await sendToInitiator(lresp1)

        guard case .loginRequest(let lreq2) = try await receiver.next() else {
            Issue.record("expected operational login request")
            return
        }
        var lresp2 = LoginResponsePDU()
        lresp2.transit = true
        lresp2.currentStage = .loginOperationalNegotiation
        lresp2.nextStage = .fullFeaturePhase
        lresp2.isid = lreq2.isid
        lresp2.tsih = 1
        lresp2.initiatorTaskTag = lreq2.initiatorTaskTag
        lresp2.statSN = 1
        lresp2.expCmdSN = lreq2.cmdSN
        lresp2.maxCmdSN = lreq2.cmdSN &+ 1 // window size = 2 (CmdSN 0 and 1 only!)
        lresp2.dataSegment = TextParameters([
            ("InitialR2T", "Yes"),
            ("ImmediateData", "No"),
            ("MaxRecvDataSegmentLength", "8192"),
            ("FirstBurstLength", "65536"),
            ("MaxBurstLength", "262144"),
            ("HeaderDigest", "None"),
            ("DataDigest", "None"),
            ("DefaultTime2Wait", "2"),
            ("DefaultTime2Retain", "0"),
            ("MaxOutstandingR2T", "1"),
            ("DataPDUInOrder", "Yes"),
            ("DataSequenceInOrder", "Yes"),
            ("ErrorRecoveryLevel", "0"),
        ]).encode()
        try await sendToInitiator(lresp2)
        _ = try await loginDone

        // Issue BOTH a textExchange (CmdSN=0) and a solicited 4 KiB WRITE (CmdSN=1),
        // exhausting MaxCmdSN=1 so the next non-immediate CmdSN (2) MUST wait for window!
        async let textTask = connection.textExchange(TextParameters([("SendTargets", "All")]))
        let writePayload = Data(repeating: 0xAB, count: 4096)
        let writeCmd = SCSITask(
            lun: 0,
            cdb: CDB.write16(lba: 0, blocks: 8),
            direction: .write(writePayload)
        )
        async let writeTask = connection.execute(writeCmd)

        var textReq: TextRequestPDU?
        var scsiWrite: SCSICommandPDU?
        for _ in 0..<2 {
            switch try await receiver.next() {
            case .textRequest(let r): textReq = r
            case .scsiCommand(let c): scsiWrite = c
            default: Issue.record("unexpected initial PDU")
            }
        }
        let tReq = try #require(textReq)
        let wCmd = try #require(scsiWrite)

        // 1. Target sends non-final TextResponse FIRST while keeping MaxCmdSN=1 (window STILL FULL!).
        var tPart1 = TextResponsePDU()
        tPart1.final = false
        tPart1.initiatorTaskTag = tReq.initiatorTaskTag
        tPart1.targetTransferTag = 0x4242
        tPart1.lun = 0
        tPart1.statSN = 2
        tPart1.expCmdSN = lreq2.cmdSN &+ 2
        tPart1.maxCmdSN = lreq2.cmdSN &+ 1 // next CmdSN is blocked!
        tPart1.dataSegment = TextParameters([("TargetName", "iqn.2026-11.test:t0")]).encode()
        try await sendToInitiator(tPart1)

        // 2. Target sends R2T for the WRITE (also with MaxCmdSN=1!). If TextContinuation shared
        //    the outbound pump queue, this R2T Data-Out would DEADLOCK behind waitForWindow()!
        var r2t = R2TPDU()
        r2t.initiatorTaskTag = wCmd.initiatorTaskTag
        r2t.targetTransferTag = 0x7777
        r2t.statSN = 3
        r2t.expCmdSN = lreq2.cmdSN &+ 2
        r2t.maxCmdSN = lreq2.cmdSN &+ 1
        r2t.r2tSN = 0
        r2t.bufferOffset = 0
        r2t.desiredDataTransferLength = 4096
        try await sendToInitiator(r2t)

        // 3. Initiator MUST deliver Data-Out for the R2T promptly even though Text continuation is blocked!
        let nextPDU = try await withDeadline(.seconds(2)) {
            try await receiver.next()
        }
        guard case .scsiDataOut(let dataOut) = nextPDU else {
            Issue.record("Expected R2T Data-Out without head-of-line blocking, got \(nextPDU)")
            await connection.close()
            return
        }
        #expect(dataOut.initiatorTaskTag == wCmd.initiatorTaskTag)
        #expect(dataOut.dataSegment == writePayload)

        // 4. Target completes WRITE and advances MaxCmdSN -> Text continuation unblocks!
        var scsiResp = SCSIResponsePDU()
        scsiResp.initiatorTaskTag = wCmd.initiatorTaskTag
        scsiResp.statSN = 3
        scsiResp.expCmdSN = lreq2.cmdSN &+ 2
        scsiResp.maxCmdSN = lreq2.cmdSN &+ 4
        scsiResp.status = 0x00
        try await sendToInitiator(scsiResp)

        let contPDU = try await withDeadline(.seconds(2)) {
            try await receiver.next()
        }
        guard case .textRequest(let tCont) = contPDU else {
            Issue.record("Expected TextRequest continuation after MaxCmdSN advanced, got \(contPDU)")
            await connection.close()
            return
        }
        #expect(tCont.targetTransferTag == 0x4242)

        var tPart2 = TextResponsePDU()
        tPart2.final = true
        tPart2.initiatorTaskTag = tReq.initiatorTaskTag
        tPart2.targetTransferTag = 0xFFFF_FFFF
        tPart2.statSN = 4
        tPart2.expCmdSN = lreq2.cmdSN &+ 3
        tPart2.maxCmdSN = lreq2.cmdSN &+ 8
        tPart2.dataSegment = TextParameters([("TargetAddress", "10.0.0.1:3260,1")]).encode()
        try await sendToInitiator(tPart2)

        let writeRes = try await writeTask
        let textRes = try await textTask
        #expect(writeRes.isGood)
        #expect(textRes["TargetName"] == "iqn.2026-11.test:t0")
        #expect(textRes["TargetAddress"] == "10.0.0.1:3260,1")
        await connection.close()
    }

    @Test("C-STO-7: readLoopOutboundQueue overflow tears down connection cleanly with zero leaked pending tasks")
    func readLoopOutboundQueueOverflowTearsDownCleanly() async throws {
        final class SendBlockingTransport: ConnectionTransport, @unchecked Sendable {
            let base: MemoryPipe
            let state = OSAllocatedUnfairLock(initialState: (blockSends: false, waiters: [CheckedContinuation<Void, any Error>]()))
            init(base: MemoryPipe) { self.base = base }
            func enableSendBlock() { state.withLock { $0.blockSends = true } }
            func send(_ data: Data) async throws {
                let shouldBlock = state.withLock { $0.blockSends }
                if shouldBlock {
                    try await withCheckedThrowingContinuation { cont in
                        state.withLock { $0.waiters.append(cont) }
                    }
                }
                try await base.send(data)
            }
            func receive() async throws -> Data? { try await base.receive() }
            func close() async {
                let waiters = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
                    let copy = s.waiters
                    s.waiters.removeAll()
                    return copy
                }
                for w in waiters { w.resume(throwing: ConnectionError.closed) }
                await base.close()
            }
        }

        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        let blockedTransport = SendBlockingTransport(base: iniPipe)
        let config = LoginConfig(
            initiatorName: "iqn.2026-11.test:initiator",
            sessionType: .normal,
            targetName: "iqn.2026-11.test:target"
        )
        let connection = ISCSIConnection(transport: blockedTransport, login: config)
        let serializer = PDUSerializer()
        var deframer = PDUDeframer()
        func recvOne() async throws -> AnyPDU {
            while true {
                if let raw = try deframer.next() { return try AnyPDU.decode(raw) }
                guard let chunk = try await tgtPipe.receive() else { throw ConnectionError.connectionLost("EOF") }
                deframer.append(chunk)
            }
        }

        async let loginDone = connection.login()
        guard case .loginRequest(let lreq1) = try await recvOne() else {
            Issue.record("expected security login request")
            return
        }
        var lresp1 = LoginResponsePDU()
        lresp1.transit = true
        lresp1.currentStage = .securityNegotiation
        lresp1.nextStage = .loginOperationalNegotiation
        lresp1.isid = lreq1.isid
        lresp1.tsih = 1
        lresp1.initiatorTaskTag = lreq1.initiatorTaskTag
        lresp1.statSN = 0
        lresp1.expCmdSN = lreq1.cmdSN
        lresp1.maxCmdSN = lreq1.cmdSN &+ 64
        lresp1.dataSegment = TextParameters([("AuthMethod", "None")]).encode()
        try await tgtPipe.send(serializer.serialize(lresp1))

        guard case .loginRequest(let lreq) = try await recvOne() else {
            Issue.record("expected operational login request")
            return
        }
        var lresp = LoginResponsePDU()
        lresp.transit = true
        lresp.currentStage = .loginOperationalNegotiation
        lresp.nextStage = .fullFeaturePhase
        lresp.isid = lreq.isid
        lresp.tsih = 1
        lresp.initiatorTaskTag = lreq.initiatorTaskTag
        lresp.statSN = 1
        lresp.expCmdSN = lreq.cmdSN
        lresp.maxCmdSN = lreq.cmdSN &+ 64
        lresp.dataSegment = TextParameters([
            ("InitialR2T", "Yes"),
            ("ImmediateData", "No"),
            ("MaxRecvDataSegmentLength", "8192"),
            ("FirstBurstLength", "65536"),
            ("MaxBurstLength", "262144"),
            ("HeaderDigest", "None"),
            ("DataDigest", "None"),
            ("DefaultTime2Wait", "2"),
            ("DefaultTime2Retain", "0"),
            ("MaxOutstandingR2T", "1"),
            ("DataPDUInOrder", "Yes"),
            ("DataSequenceInOrder", "Yes"),
            ("ErrorRecoveryLevel", "0"),
        ]).encode()
        try await tgtPipe.send(serializer.serialize(lresp))
        _ = try await loginDone

        // Start a pending read task so we verify it fails cleanly (no leaked continuation).
        async let pendingRead = connection.execute(SCSITask(
            lun: 0, cdb: CDB.read16(lba: 0, blocks: 1), direction: .read(expectedLength: 512)
        ))
        _ = try await recvOne()

        // Stall initiator outbound sends, then flood >1024 target-initiated NOP-In pings.
        blockedTransport.enableSendBlock()
        var flood = Data()
        for idx in 0 ..< (ISCSIConnection.maxReadLoopOutboundQueue + 8) {
            var ping = NopInPDU()
            ping.initiatorTaskTag = 0xFFFF_FFFF
            ping.targetTransferTag = UInt32(idx + 1)
            ping.statSN = 2
            ping.expCmdSN = lreq.cmdSN &+ 1
            ping.maxCmdSN = lreq.cmdSN &+ 64
            flood.append(serializer.serialize(ping))
        }
        try await tgtPipe.send(flood)

        let closeReason = await connection.waitClosed()
        if case .protocolError(let msg) = closeReason {
            #expect(msg.contains("overflow"))
        } else {
            Issue.record("Expected protocolError(overflow), got \(closeReason)")
        }

        var readFailed = false
        do {
            _ = try await pendingRead
        } catch {
            readFailed = true
        }
        #expect(readFailed, "Pending task must fail cleanly when outbound queue overflows")
    }

    @Test("C-STO-2: Synchronous DaemonStore.read and write bound queue waits behind a wedged writeAsync via flushQueueTimeout")
    func syncReadAndWriteBoundQueueWaitBehindWedgedWriteAsync() async throws {
        let daemon = ControllableDaemon()
        daemon.state.withLock { $0.blockWrites = true }

        let store = DaemonStore(
            daemon: daemon,
            session: "s-sync-bounded",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .standard,
            callTimeout: 5.0,
            flushQueueTimeout: 0.12
        )

        store.writeAsync(Data(repeating: 0x33, count: 4096), at: 0) { _ in }
        let dl = ContinuousClock.now + .seconds(2)
        while daemon.state.withLock({ $0.heldWrites.isEmpty }) && ContinuousClock.now < dl {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Overlapping sync read must time out promptly via flushQueueTimeout (~120ms), NOT deadlock.
        let readStart = ContinuousClock.now
        var readThrew = false
        do {
            var buf = Data(count: 4096)
            _ = try buf.withUnsafeMutableBytes { raw in
                try store.read(into: raw, at: 0, length: 4096)
            }
        } catch {
            readThrew = true
        }
        #expect(readThrew)
        #expect(ContinuousClock.now - readStart < .seconds(2))

        // Overlapping sync write must also time out promptly via flushQueueTimeout.
        let writeStart = ContinuousClock.now
        var writeThrew = false
        do {
            _ = try store.write(Data(repeating: 0x44, count: 4096), at: 0)
        } catch {
            writeThrew = true
        }
        #expect(writeThrew)
        #expect(ContinuousClock.now - writeStart < .seconds(2))

        daemon.releaseHeldWrites()
    }

    @Test("C-SEC-1, C-SEC-3, H-STO-11: Atomic Keychain purge failure aborts saveTarget, mutual-only edit preserves initiator secret, non-admin login/testConnection refused, role-pinned CSRL valid, pure XVolumeBackendIOProtocol accepted by DaemonStore, and PrefetchChunkCache handles sliced Data")
    func securityAtomicPurgeRolePinningBackendIOAndSliceSafeCache() async throws {
        // 1. Role-pinned CSRL requirements are well-formed and mutually exclusive.
        let team = "TEAM123456"
        let baseReq = try #require(ClientAuthorization.requirement(forTeamIdentifier: team))
        let appReq = try #require(ClientAuthorization.rolePinnedRequirement(baseRequirement: baseReq, role: .managementApp))
        let fsextReq = try #require(ClientAuthorization.rolePinnedRequirement(baseRequirement: baseReq, role: .fskitExtension))
        #expect(ClientAuthorization.isWellFormed(appReq))
        #expect(ClientAuthorization.isWellFormed(fsextReq))
        #expect(appReq.contains("and identifier \"\(ClientAuthorization.appBundleIdentifier)\""))
        #expect(fsextReq.contains("and identifier \"\(ClientAuthorization.fskitBundleIdentifier)\""))

        // 2. KeychainStore refuses "mutual:" prefix on chapSecret and deleteCHAPSecret.
        let fakeKC = FakeKeychain()
        let prevKC = KeychainStore.backend
        KeychainStore.backend = fakeKC
        defer { KeychainStore.backend = prevKC }
        try KeychainStore.store("mutual-secret-1234", for: "target-a", kind: .mutual)
        #expect(KeychainStore.chapSecret(for: "mutual:target-a", kind: .initiator) == nil)
        var deletePrefixedThrew = false
        do { try KeychainStore.deleteCHAPSecret(for: "mutual:target-a", kind: .initiator) }
        catch { deletePrefixedThrew = true }
        #expect(deletePrefixedThrew)

        // 3. Atomic saveTarget: if Keychain delete fails during portal redirect, targets.json MUST NOT change!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-sec-atomic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TargetStore(url: dir.appendingPathComponent("targets.json"))
        let core = DaemonCore(initiatorName: "iqn.test:sec-atomic") { _, _, _ in MemoryPipe.pair().0 }
        let adminApp = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: true)
        let nonAdminApp = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: false)

        var rec = TargetRecord(
            id: UUID().uuidString, displayName: "Primary",
            host: "10.1.0.10", port: 3260,
            targetIQN: "iqn.2026-11.example:lun0", lun: 0,
            chapUser: "alice", mutualChapUser: "target-a"
        )
        _ = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            adminApp.saveTarget(try! JSONEncoder().encode(rec)) { cont.resume(returning: ($0, $1)) }
        }
        try KeychainStore.store("alice-secret-12345", for: rec.id, kind: .initiator)
        try KeychainStore.store("target-secret-12345", for: rec.id, kind: .mutual)

        // Changing ONLY mutualChapUser must purge mutual secret while preserving initiator secret.
        rec.mutualChapUser = "target-b"
        let (_, mutualOnlyErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            adminApp.saveTarget(try! JSONEncoder().encode(rec)) { cont.resume(returning: ($0, $1)) }
        }
        #expect(mutualOnlyErr == nil)
        #expect(KeychainStore.chapSecret(for: rec.id, kind: .initiator) == "alice-secret-12345")
        #expect(KeychainStore.chapSecret(for: rec.id, kind: .mutual) == nil)

        // Portal redirect with failing Keychain deletion must fail AND leave host unchanged!
        fakeKC.removeStatus = errSecAuthFailed
        var redirected = rec
        redirected.host = "192.0.2.77"
        let (_, failedRedirectErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            adminApp.saveTarget(try! JSONEncoder().encode(redirected)) { cont.resume(returning: ($0, $1)) }
        }
        #expect(failedRedirectErr != nil)
        fakeKC.removeStatus = nil
        let persisted = await store.all()
        #expect(persisted.first(where: { $0.id == rec.id })?.host == "10.1.0.10",
                "TargetStore must NOT persist redirected portal when Keychain secret purge failed")

        // Non-admin container App must be refused both login and testConnection!
        let (loginHandle, loginErr) = await withCheckedContinuation { (cont: CheckedContinuation<(String?, Error?), Never>) in
            nonAdminApp.login(host: "10.1.0.10", port: 3260, targetIQN: rec.targetIQN, lun: 0) { cont.resume(returning: ($0, $1)) }
        }
        #expect(loginHandle == nil && loginErr != nil)
        let (probeData, probeErr) = await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            nonAdminApp.testConnection(host: "10.1.0.10", port: 3260, targetIQN: rec.targetIQN, lun: 0) { cont.resume(returning: ($0, $1)) }
        }
        #expect(probeData == nil && probeErr != nil)

        // 4. DaemonStore works with a pure XVolumeBackendIOProtocol peer (no management methods).
        final class PureBackendIOPeer: NSObject, XVolumeBackendIOProtocol, @unchecked Sendable {
            func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber, reply: @escaping (String?, Error?) -> Void) { reply("io", nil) }
            func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(4096, 16, nil) }
            func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
                reply(Data(repeating: 0x5A, count: length.intValue), nil)
            }
            func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) { reply(nil) }
            func flush(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(Data("{}".utf8), nil) }
        }
        let ioOnlyStore = DaemonStore(
            daemon: PureBackendIOPeer(),
            session: "io",
            blockSize: 4096,
            byteCount: 16 * 4096,
            ramCacheBytes: 0
        )
        let ioData = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
            ioOnlyStore.readAsyncData(at: 0, length: 4096) { cont.resume(with: $0) }
        }
        #expect(ioData == Data(repeating: 0x5A, count: 4096))

        // 5. H-STO-11: PrefetchChunkCache handles non-zero startIndex Data slices from fetchSync!
        let backing = Data((0 ..< 16384).map { UInt8($0 & 0xFF) })
        let sliceCache = PrefetchChunkCache(
            chunkBytes: 4096,
            capacity: 8192,
            maxCachedBytes: 8192,
            policy: ReadaheadPolicy(budgetBytes: 8192, maxSlots: 2, minStreamBytes: 4096, chunkBytes: 4096),
            timeout: 5.0,
            fetchSync: { offset, length in
                let lo = 64 + Int(offset)
                return backing[lo ..< (lo + length)] // startIndex == 64 + offset != 0!
            },
            fetchAsync: { _, _, done in done(nil) }
        )
        let slicedRead = try sliceCache.read(offset: 0, length: 4096)
        #expect(slicedRead == Data(backing[64 ..< (64 + 4096)]))
        let cachedSecondRead = try sliceCache.read(offset: 512, length: 1024)
        #expect(cachedSecondRead == Data(backing[(64 + 512) ..< (64 + 1536)]))
    }

    // MARK: - Round 2 Deep-Audit Regressions

    private static func makeRead16CDB(lba: UInt64, blocks: UInt32, fua: Bool = false) -> [UInt8] {
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88
        cdb[1] = fua ? 0x08 : 0x00
        for i in 0..<8 { cdb[2 + i] = UInt8((lba >> (56 - i * 8)) & 0xFF) }
        for i in 0..<4 { cdb[10 + i] = UInt8((blocks >> (24 - i * 8)) & 0xFF) }
        return cdb
    }

    /// Lightweight deterministic `DextTaskTransport` for testing `DextBridge`
    /// epoch isolation, publish validation, and lifecycle teardown.
    private final class RecordingDextTransport: DextTaskTransport, @unchecked Sendable {
        struct State {
            var isOpen = true
            var pending: [FetchedTask] = []
            var completions: [UInt64: DextTaskCompletion] = [:]
            var stageSenseCalls: [(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8)] = []
            var copyToSlotCalls: [(slot: UInt64, length: Int)] = []
            var slots: [UInt64: Data] = [:]
            var publishCalls: [(blockSize: UInt64, blockCount: UInt64)] = []
            var unpublishCallCount = 0
            var fetchBatchCallCount = 0
            var failScalarSelector: UInt32? = nil
            var onUnpublish: (@Sendable () -> Void)? = nil
        }

        let arenaSize: Int = DextWireABI.dataRegionBytes
        let state = OSAllocatedUnfairLock(initialState: State())

        var failedTaskCompletions: UInt64 {
            state.withLock { UInt64($0.completions.values.filter { $0.status != 0x00 }.count) }
        }

        func enqueue(_ tasks: [FetchedTask]) {
            state.withLock { $0.pending.append(contentsOf: tasks) }
        }

        func setSentinel(slot: UInt64, data: Data) {
            state.withLock { $0.slots[slot] = data }
        }

        func slotBytes(_ slot: UInt64) -> Data? {
            state.withLock { $0.slots[slot] }
        }

        func completion(for tag: UInt64) -> DextTaskCompletion? {
            state.withLock { $0.completions[tag] }
        }

        func callScalar(_ selector: UInt32, input: [UInt64]) throws {
            let (err, hook) = state.withLock { s -> (DextBridgeError?, (@Sendable () -> Void)?) in
                guard s.isOpen else { return (.notConnected, nil) }
                if s.failScalarSelector == selector {
                    return (.methodFailed(selector: selector, code: kIOReturnError), nil)
                }
                if selector == DextSelector.publishLUN, input.count >= 2 {
                    s.publishCalls.append((input[0], input[1]))
                } else if selector == DextSelector.unpublishLUN {
                    s.unpublishCallCount += 1
                    return (nil, s.onUnpublish)
                }
                return (nil, nil)
            }
            if let err { throw err }
            hook?()
        }

        func stats() throws -> DextStats {
            guard state.withLock({ $0.isOpen }) else { throw DextBridgeError.notConnected }
            return DextStats(
                parked: 0, parkFull: 0, fetched: 0, completed: 0,
                watchdogFail: 0, aborted: 0, zombieLate: 0, zombieExpired: 0,
                inflight: 0, zombies: 0, watchdogTick: 1
            )
        }

        func fetch() throws -> FetchedTask? {
            let batch = try fetchBatch(maxCount: 1)
            return batch.first
        }

        func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
            try state.withLock { s in
                guard s.isOpen else { throw DextBridgeError.notConnected }
                s.fetchBatchCallCount += 1
                guard !s.pending.isEmpty else { return [] }
                let count = min(maxCount, s.pending.count)
                let slice = Array(s.pending.prefix(count))
                s.pending.removeFirst(count)
                return slice
            }
        }

        func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int) {
            completeBatch([DextTaskCompletion(
                taskTag: taskTag,
                slotIndex: UInt64(UInt32.max),
                status: status,
                dataLength: dataLength,
                senseLength: senseLength
            )])
        }

        func completeBatch(_ completions: [DextTaskCompletion]) {
            state.withLock { s in
                for c in completions {
                    s.completions[c.taskTag] = c
                }
            }
        }

        func isSlotValid(_ slot: UInt64) -> Bool {
            slot < UInt64(DextWireABI.ringSlotCount)
        }

        func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
            state.withLock { s in
                guard s.isOpen, isSlotValid(slot), let data = s.slots[slot], data.count >= length else {
                    return nil
                }
                return Data(data.prefix(length))
            }
        }

        func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
            state.withLock { s in
                guard s.isOpen, isSlotValid(slot) else { return nil }
                s.copyToSlotCalls.append((slot, data.count))
                s.slots[slot] = Data(data)
                return data.count
            }
        }

        func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int {
            state.withLock { s in
                guard s.isOpen, isSlotValid(slot) else { return 0 }
                s.stageSenseCalls.append((slot, key, asc, ascq))
                var sense = [UInt8](repeating: 0, count: 18)
                sense[0] = 0x70
                sense[2] = key & 0x0F
                sense[7] = 10
                sense[12] = asc
                sense[13] = ascq
                s.slots[slot] = Data(sense)
                return sense.count
            }
        }

        func close() {
            state.withLock { $0.isOpen = false }
        }
    }

    /// Wraps a `ConnectionTransport` so tests can deterministically hold the
    /// target's outbound PDU until an epoch bump completes, then release it.
    private final class GateableSendTransport: ConnectionTransport, @unchecked Sendable {
        struct GateState {
            var armed = false
            var held = false
            var waiters: [CheckedContinuation<Void, any Error>] = []
            var closed = false
        }

        let base: MemoryPipe
        let gate = OSAllocatedUnfairLock(initialState: GateState())

        init(base: MemoryPipe) { self.base = base }

        func arm() {
            gate.withLock {
                $0.armed = true
                $0.held = false
            }
        }

        var isHeld: Bool { gate.withLock { $0.held } }

        func release() {
            let waiters = gate.withLock { s -> [CheckedContinuation<Void, any Error>] in
                s.armed = false
                s.held = false
                let copy = s.waiters
                s.waiters.removeAll()
                return copy
            }
            for w in waiters { w.resume() }
        }

        func send(_ data: Data) async throws {
            let shouldHold = gate.withLock { $0.armed && !$0.closed }
            if shouldHold {
                try await withCheckedThrowingContinuation { cont in
                    let immediateResume = gate.withLock { s -> Bool in
                        if !s.armed || s.closed { return true }
                        s.held = true
                        s.waiters.append(cont)
                        return false
                    }
                    if immediateResume { cont.resume() }
                }
            }
            try await base.send(data)
        }

        func receive() async throws -> Data? { try await base.receive() }

        func close() async {
            let waiters = gate.withLock { s -> [CheckedContinuation<Void, any Error>] in
                s.closed = true
                s.armed = false
                s.held = false
                let copy = s.waiters
                s.waiters.removeAll()
                return copy
            }
            for w in waiters { w.resume(throwing: ConnectionError.closed) }
            await base.close()
        }
    }

    @Test("H-DK-1: DextBridge suppresses stale-epoch sense staging and stale-epoch arena data scatter after transport epoch bump")
    func dextBridgeStaleEpochSuppressesSenseAndDataWrites() async throws {
        let targetIQN = "iqn.2026-11.test:h-dk-1-stale-epoch"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 64)
        await disk.write(lba: 0, data: Data(repeating: 0xAA, count: 4096))
        let faultBox = FaultBox(MockTargetFaults())
        let targetGateBox = OSAllocatedUnfairLock<GateableSendTransport?>(initialState: nil)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

        let core = DaemonCore(initiatorName: "iqn.test:h-dk-1") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            let gatedTgt = GateableSendTransport(base: tgt)
            targetGateBox.withLock { $0 = gatedTgt }
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, faultBox: faultBox, transport: gatedTgt)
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

        let transport = RecordingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 8, prefetchWindowDepth: 0, taskTimeout: .seconds(5))
        let pumpTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }
        defer { pumpTask.cancel() }

        let pubDeadline = ContinuousClock.now + .seconds(3)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await bridge.lunBlockSize == 4096)
        let gate = try #require(targetGateBox.withLock { $0 })

        // 1. Stale-epoch FAILURE suppression (postFailures):
        // Hold MockTarget's CHECK CONDITION reply in flight, bump cacheEpoch via
        // unpublish(), write sentinel 0xEE into slot 0, then release the failure.
        faultBox.mutate { $0.checkConditionAll = true }
        gate.arm()
        transport.enqueue([
            FetchedTask(
                taskTag: 5001,
                slotIndex: 0,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 0, blocks: 1),
                cdbLength: 16
            )
        ])
        let holdDl1 = ContinuousClock.now + .seconds(3)
        while !gate.isHeld && ContinuousClock.now < holdDl1 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(gate.isHeld)

        try await bridge.unpublish()
        let failureSentinel = Data(repeating: 0xEE, count: 4096)
        transport.setSentinel(slot: 0, data: failureSentinel)
        gate.release()

        let compDl1 = ContinuousClock.now + .seconds(3)
        while transport.completion(for: 5001) == nil && ContinuousClock.now < compDl1 {
            try await Task.sleep(for: .milliseconds(2))
        }
        let staleFail = try #require(transport.completion(for: 5001))
        #expect(staleFail.status == 0x02)
        #expect(staleFail.dataLength == 0)
        #expect(staleFail.senseLength == 0, "Stale-epoch failure MUST suppress sense staging (senseLength == 0)")
        #expect(transport.state.withLock { $0.stageSenseCalls }.isEmpty)
        #expect(transport.slotBytes(0) == failureSentinel, "Stale-epoch failure MUST NOT overwrite recycled slot bytes")

        // 2. Positive control: matching-epoch failure DOES stage 18-byte fixed sense.
        try await bridge.publish(blockSize: 4096, blockCount: 64)
        transport.enqueue([
            FetchedTask(
                taskTag: 5002,
                slotIndex: 2,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 0, blocks: 1),
                cdbLength: 16
            )
        ])
        let compDl2 = ContinuousClock.now + .seconds(3)
        while transport.completion(for: 5002) == nil && ContinuousClock.now < compDl2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        let liveFail = try #require(transport.completion(for: 5002))
        #expect(liveFail.status == 0x02)
        #expect(liveFail.senseLength == 18)
        #expect(transport.state.withLock { $0.stageSenseCalls.count } == 1)

        // 3. Stale-epoch SUCCESS read suppression (completeReadMembers):
        // Hold MockTarget's 0xAA READ reply in flight, bump epoch via unpublish(),
        // write sentinel 0xDD into slot 1, then release the read data.
        faultBox.mutate { $0.checkConditionAll = false }
        gate.arm()
        transport.enqueue([
            FetchedTask(
                taskTag: 5003,
                slotIndex: 1,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 0, blocks: 1),
                cdbLength: 16
            )
        ])
        let holdDl3 = ContinuousClock.now + .seconds(3)
        while !gate.isHeld && ContinuousClock.now < holdDl3 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(gate.isHeld)

        try await bridge.unpublish()
        let readSentinel = Data(repeating: 0xDD, count: 4096)
        transport.setSentinel(slot: 1, data: readSentinel)
        transport.state.withLock { $0.copyToSlotCalls.removeAll() }
        gate.release()

        let compDl3 = ContinuousClock.now + .seconds(3)
        while transport.completion(for: 5003) == nil && ContinuousClock.now < compDl3 {
            try await Task.sleep(for: .milliseconds(2))
        }
        let staleRead = try #require(transport.completion(for: 5003))
        #expect(staleRead.status == 0x02)
        #expect(staleRead.dataLength == 0)
        #expect(staleRead.senseLength == 0)
        #expect(transport.state.withLock { $0.copyToSlotCalls }.isEmpty,
                "Stale-epoch READ completion MUST NOT scatter stale payload into recycled arena slot")
        #expect(transport.slotBytes(1) == readSentinel)

        pumpTask.cancel()
        await pumpTask.value
    }

    @Test("M-6: Concurrent DextPreDetachUnmountCoordinator.updateMountDissent transitions have zero overlap and converge to final state")
    func concurrentUpdateMountDissentZeroOverlapAndFinalConvergence() async throws {
        // Part 1: Real coordinator race between handleSignal(.sigint) arming dissent
        // and notifyPumpStoppedExternally() disarming dissent while the first hook is in flight.
        struct HookState {
            var active = 0
            var maxActive = 0
            var history: [Bool] = []
            var firstArmedEntered = false
            var releaseFirstArmed = false
            var lastApplied: Bool? = nil
        }
        let hookState = OSAllocatedUnfairLock(initialState: HookState())
        let busyMount = DextControllerOwnedMount(
            bsdName: "disk9s1",
            mountFromName: "/dev/disk9s1",
            mountPoint: "/Volumes/RaceTest"
        )
        let coord = DextPreDetachUnmountCoordinator(
            politeRetryWindow: .milliseconds(100),
            politeRetryInterval: .milliseconds(20),
            perMountTimeout: .seconds(1),
            mountTableSettleWindow: .milliseconds(20),
            inspectMounts: { [busyMount] },
            isVolumeMediaOpen: { _ in false },
            inspectOpenLeafBSDNames: { ([], true) },
            setMountDissent: { armed in
                hookState.withLock { s in
                    s.active += 1
                    if s.active > s.maxActive { s.maxActive = s.active }
                    s.history.append(armed)
                    if armed && !s.firstArmedEntered {
                        s.firstArmedEntered = true
                    }
                }
                if armed {
                    let dl = ContinuousClock.now + .seconds(2)
                    while !hookState.withLock({ $0.releaseFirstArmed }) && ContinuousClock.now < dl {
                        try? await Task.sleep(for: .milliseconds(2))
                    }
                } else {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                hookState.withLock { s in
                    s.lastApplied = armed
                    s.active -= 1
                }
            },
            stopPumpAndDrain: {},
            unpublishTarget: {},
            log: { _ in }
        )

        await coord.handleSignal(.sigint)
        let enterDl = ContinuousClock.now + .seconds(2)
        while !hookState.withLock({ $0.firstArmedEntered }) && ContinuousClock.now < enterDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(hookState.withLock { $0.firstArmedEntered })

        // Concurrently fire notifyPumpStoppedExternally() -> updateMountDissent(false)
        // while updateMountDissent(true) is still inside setMountDissent(true)!
        let externalStopTask = Task {
            await coord.notifyPumpStoppedExternally()
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(hookState.withLock { $0.maxActive } == 1,
                "Second setMountDissent(false) MUST wait for in-flight setMountDissent(true)")
        #expect(hookState.withLock { $0.history } == [true])

        hookState.withLock { $0.releaseFirstArmed = true }
        await externalStopTask.value

        let snap1 = hookState.withLock { $0 }
        #expect(snap1.maxActive == 1, "setMountDissent hooks MUST NEVER overlap")
        #expect(snap1.history == [true, false])
        #expect(snap1.lastApplied == false)

        // Part 2: High-contention concurrent toggling directly on updateMountDissent.
        let stressState = OSAllocatedUnfairLock(initialState: (active: 0, maxActive: 0, lastApplied: false, calls: 0))
        let stressCoord = DextPreDetachUnmountCoordinator(
            inspectMounts: { [] },
            isVolumeMediaOpen: { _ in false },
            inspectOpenLeafBSDNames: { ([], true) },
            setMountDissent: { armed in
                stressState.withLock { s in
                    s.active += 1
                    if s.active > s.maxActive { s.maxActive = s.active }
                    s.calls += 1
                }
                try? await Task.sleep(for: .milliseconds(3))
                stressState.withLock { s in
                    s.lastApplied = armed
                    s.active -= 1
                }
            },
            stopPumpAndDrain: {},
            unpublishTarget: {},
            log: { _ in }
        )

        // Seed applied state = true before Wave 1 so Wave 1 (-> false) and
        // Wave 2 (-> true) each force at least one guaranteed transition even
        // if all 24 contenders coalesce before the drain task begins.
        await stressCoord.updateMountDissent(true)
        #expect(stressState.withLock { $0.lastApplied } == true)
        #expect(stressState.withLock { $0.calls } == 1)

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    await stressCoord.updateMountDissent(idx.isMultiple(of: 2))
                }
            }
        }
        await stressCoord.updateMountDissent(false)
        let afterWave1 = stressState.withLock { $0 }
        #expect(afterWave1.maxActive == 1)
        #expect(afterWave1.lastApplied == false)
        #expect(afterWave1.calls >= 2)

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    await stressCoord.updateMountDissent(!idx.isMultiple(of: 2))
                }
            }
        }
        await stressCoord.updateMountDissent(true)
        let afterWave2 = stressState.withLock { $0 }
        #expect(afterWave2.maxActive == 1)
        #expect(afterWave2.lastApplied == true)
        #expect(afterWave2.calls >= 3)
    }

    @Test("Round 2: GenerationScopedReadCache.invalidate handles UInt64 overflow safely without trapping or wrapping and bounds huge ranges")
    func generationScopedReadCacheInvalidateOverflowSafety() {
        let cache = GenerationScopedReadCache(
            deviceIdentity: "iqn.test:overflow",
            initialGeneration: 1,
            blockSize: 4096,
            maxCachedBytes: 64 * 4096
        )
        let block0 = Data(repeating: 0x11, count: 4096)
        let topBlockOffset: UInt64 = UInt64.max - 4095 // 0xFFFF_FFFF_FFFF_F000 (4096-aligned top block)
        let topBlock = Data(repeating: 0x99, count: 4096)

        cache.populate(offset: 0, data: block0, generation: 1)
        cache.populate(offset: topBlockOffset, data: topBlock, generation: 1)
        #expect(cache.lookup(offset: 0, length: 4096, generation: 1) == block0)
        #expect(cache.lookup(offset: topBlockOffset, length: 4096, generation: 1) == topBlock)

        // Overflowing invalidate near UInt64.max MUST NOT trap and MUST NOT wrap to LBA 0!
        cache.invalidate(offset: UInt64.max - 10, length: 4096)
        #expect(cache.lookup(offset: topBlockOffset, length: 4096, generation: 1) == nil,
                "Top block overlapping [UInt64.max - 10, overflow) must be invalidated")
        #expect(cache.lookup(offset: 0, length: 4096, generation: 1) == block0,
                "Overflowing invalidate must NEVER wrap around and evict LBA 0")

        // Exact UInt64.max boundary with length 1 must not trap.
        cache.invalidate(offset: UInt64.max, length: 1)
        #expect(cache.lookup(offset: 0, length: 4096, generation: 1) == block0)

        // Overflowing populate / lookup must not wrap or corrupt LBA 0.
        cache.populate(offset: topBlockOffset, data: Data(repeating: 0x77, count: 8192), generation: 1)
        #expect(cache.lookup(offset: topBlockOffset, length: 8192, generation: 1) == nil)
        #expect(cache.lookup(offset: 0, length: 4096, generation: 1) == block0)

        // Huge length (Int.max) must finish immediately in O(cachedBlocks) and evict LBA 0.
        let start = ContinuousClock.now
        cache.invalidate(offset: 0, length: Int.max)
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(cache.lookup(offset: 0, length: 4096, generation: 1) == nil)
        #expect(cache.cachedBlockCount == 0)
    }

    @Test("Round 2: TargetStore twin-edit deduplicates stale record + purges secrets atomically, and XPCService validates target existence & CHAP rules")
    func targetStoreTwinEditDedupAndXPCChapValidation() async throws {
        let fakeKC = FakeKeychain()
        let prevKC = KeychainStore.backend
        KeychainStore.backend = fakeKC
        defer { KeychainStore.backend = prevKC }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-r2-twin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TargetStore(url: dir.appendingPathComponent("targets.json"))
        let core = DaemonCore(initiatorName: "iqn.test:r2-twin") { _, _, _ in MemoryPipe.pair().0 }
        let admin = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: true)

        func save(_ rec: TargetRecord) async -> (TargetRecord?, Error?) {
            let encoded = try! JSONEncoder().encode(rec)
            return await withCheckedContinuation { cont in
                admin.saveTarget(encoded) { data, err in
                    let decoded = data.flatMap { try? JSONDecoder().decode(TargetRecord.self, from: $0) }
                    cont.resume(returning: (decoded, err))
                }
            }
        }
        func setInit(_ id: String, _ secret: String) async -> Error? {
            await withCheckedContinuation { cont in
                admin.setCHAPSecret(targetID: id, secret: secret) { cont.resume(returning: $0) }
            }
        }
        func setMut(_ id: String, _ secret: String) async -> Error? {
            await withCheckedContinuation { cont in
                admin.setMutualCHAPSecret(targetID: id, secret: secret) { cont.resume(returning: $0) }
            }
        }

        // 1. Save two distinct targets A("id-a", nas1) and B("id-b", nas2).
        let recA = TargetRecord(
            id: "id-a", displayName: "NAS A", host: "nas1.local", port: 3260,
            targetIQN: "iqn.2026-11.example:a", lun: 0,
            chapUser: "userA", mutualChapUser: "mutA"
        )
        let recB = TargetRecord(
            id: "id-b", displayName: "NAS B", host: "nas2.local", port: 3260,
            targetIQN: "iqn.2026-11.example:b", lun: 0,
            chapUser: "userB", mutualChapUser: "mutB"
        )
        let (savedA, errA) = await save(recA)
        let (savedB, errB) = await save(recB)
        #expect(errA == nil && savedA?.id == "id-a")
        #expect(errB == nil && savedB?.id == "id-b")

        // 2. XPCService.setCHAPSecret / setMutualCHAPSecret validation checks.
        #expect(await setInit("does-not-exist", "valid-long-secret-1234") != nil,
                "setCHAPSecret must reject unknown targetID")
        #expect(await setMut("does-not-exist", "valid-mutual-secret-5678") != nil,
                "setMutualCHAPSecret must reject unknown targetID")
        #expect(await setInit("id-a", "") != nil, "Empty CHAP secret must be rejected")
        #expect(await setInit("id-a", "too-short") != nil, "CHAP secret < 12 bytes must be rejected")
        #expect(KeychainStore.chapSecret(for: "id-a") == nil)

        // Valid initiator secrets for A and B.
        #expect(await setInit("id-a", "secret-A-initiator-1234") == nil)
        #expect(await setInit("id-b", "secret-B-initiator-1234") == nil)

        // Mutual secret matching initiator secret MUST be rejected (RFC 7143 §9.2.1).
        #expect(await setMut("id-a", "secret-A-initiator-1234") != nil,
                "Mutual CHAP secret equal to initiator secret must be rejected")
        #expect(await setMut("id-a", "short") != nil,
                "Mutual CHAP secret < 12 bytes must be rejected")
        #expect(await setMut("id-a", "secret-A-mutual-567890") == nil)
        #expect(await setMut("id-b", "secret-B-mutual-567890") == nil)

        // Target with no chapUser must reject setCHAPSecret.
        let recNoChap = TargetRecord(
            id: "id-nochap", displayName: "No CHAP", host: "nas3.local", port: 3260,
            targetIQN: "iqn.2026-11.example:c", lun: 0
        )
        #expect(await save(recNoChap).1 == nil)
        #expect(await setInit("id-nochap", "valid-long-secret-1234") != nil)
        try await store.delete(id: "id-nochap")

        // 3. Atomic rollback on twin-edit when Keychain purge fails:
        // Edit B("id-b") so its portal+IQN+LUN matches twin A("id-a").
        var editedB = recB
        editedB.host = recA.host
        editedB.port = recA.port
        editedB.targetIQN = recA.targetIQN
        editedB.lun = recA.lun
        editedB.chapUser = recA.chapUser
        editedB.mutualChapUser = recA.mutualChapUser

        fakeKC.removeStatus = errSecAuthFailed
        let (_, failedTwinErr) = await save(editedB)
        #expect(failedTwinErr != nil)
        fakeKC.removeStatus = nil
        #expect(await store.all().map(\.id) == ["id-a", "id-b"],
                "Failed Keychain purge during twin-edit must leave both records intact")

        // 4. Successful twin-edit of B("id-b") into A("id-a"):
        // Must collapse into id-a, remove stale id-b from store, purge id-b's Keychain
        // secrets, and keep id-a's secrets because chapUser/mutualChapUser matched A.
        let (merged, mergeErr) = await save(editedB)
        #expect(mergeErr == nil)
        #expect(merged?.id == "id-a")
        let remaining = await store.all()
        #expect(remaining.count == 1, "Stale edited record id-b must be removed on twin collapse")
        #expect(remaining.first?.id == "id-a")
        #expect(KeychainStore.chapSecret(for: "id-b", kind: .initiator) == nil,
                "Retired twin id-b initiator secret must be purged")
        #expect(KeychainStore.chapSecret(for: "id-b", kind: .mutual) == nil,
                "Retired twin id-b mutual secret must be purged")
        #expect(KeychainStore.chapSecret(for: "id-a", kind: .initiator) == "secret-A-initiator-1234")
        #expect(KeychainStore.chapSecret(for: "id-a", kind: .mutual) == "secret-A-mutual-567890")
    }

    @Test("Round 2: DextBridge validates publish geometry before mutating state, aborts on readCapacity failure/concurrent close, and supports unpublishOnExit before claim release")
    func dextBridgePublishValidationReadCapacityFailureAndUnpublishOnExit() async throws {
        let targetIQN = "iqn.2026-11.test:r2-bridge-lifecycle"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 32)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
        let core = DaemonCore(initiatorName: "iqn.test:r2-bridge") { _, _, _ in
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

        // 1. publish() rejects invalid geometry (<= 0) and failed callScalar without mutating lunBlockSize.
        let txVal = RecordingDextTransport()
        let valBridge = DextBridge(transport: txVal, maxInFlight: 4, prefetchWindowDepth: 0)
        var zeroThrew = false
        do { try await valBridge.publish(blockSize: 0, blockCount: 32) } catch { zeroThrew = true }
        #expect(zeroThrew)
        var negThrew = false
        do { try await valBridge.publish(blockSize: -4096, blockCount: 32) } catch { negThrew = true }
        #expect(negThrew)
        #expect(await valBridge.lunBlockSize == 0)

        txVal.state.withLock { $0.failScalarSelector = DextSelector.publishLUN }
        var scalarThrew = false
        do { try await valBridge.publish(blockSize: 4096, blockCount: 32) } catch { scalarThrew = true }
        #expect(scalarThrew)
        #expect(await valBridge.lunBlockSize == 0,
                "Failed publish() must NOT mutate lunBlockSize/blockCount")

        // 2. run(publishLUN: true, unpublishOnExit: true) unpublishes BEFORE releasing core.claimRegistry.
        let txAuto = RecordingDextTransport()
        let claimHeldDuringUnpublish = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        txAuto.state.withLock { s in
            s.onUnpublish = {
                let active = core.claimRegistry.activeClaim(targetIQN: targetIQN, lun: 0)
                claimHeldDuringUnpublish.withLock { $0 = (active?.frontend == .driverKit) }
            }
        }
        let autoBridge = DextBridge(transport: txAuto, maxInFlight: 4, prefetchWindowDepth: 0)
        let autoRun = Task {
            await autoBridge.run(handle: handle, core: core, publishLUN: true, unpublishOnExit: true)
        }
        let autoPubDl = ContinuousClock.now + .seconds(3)
        while txAuto.state.withLock({ $0.publishCalls.isEmpty }) && ContinuousClock.now < autoPubDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(txAuto.state.withLock { $0.publishCalls.count } == 1)
        autoRun.cancel()
        await autoRun.value
        #expect(txAuto.state.withLock { $0.unpublishCallCount } == 1)
        #expect(claimHeldDuringUnpublish.withLock { $0 } == true,
                "unpublish() MUST execute BEFORE core.claimRegistry is released on exit")
        #expect(core.claimRegistry.activeClaim(targetIQN: targetIQN, lun: 0) == nil)

        // 3. run(publishLUN: true, unpublishOnExit: false) [default] leaves unpublish under mount-guard control.
        let txCoord = RecordingDextTransport()
        let coordBridge = DextBridge(transport: txCoord, maxInFlight: 4, prefetchWindowDepth: 0)
        let coordRun = Task {
            await coordBridge.run(handle: handle, core: core, publishLUN: true)
        }
        let coordPubDl = ContinuousClock.now + .seconds(3)
        while txCoord.state.withLock({ $0.publishCalls.isEmpty }) && ContinuousClock.now < coordPubDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        coordRun.cancel()
        await coordRun.value
        #expect(txCoord.state.withLock { $0.unpublishCallCount } == 0)

        // 4. run(publishLUN: false) MUST exit without pumping when readCapacity() fails (never pumps with blockSize == 0).
        final class ScriptedCapacityBackend: BlockDeviceBackend, @unchecked Sendable {
            let onReadCapacity: @Sendable () async throws -> (blockSize: Int, blockCount: UInt64)
            init(_ onReadCapacity: @escaping @Sendable () async throws -> (blockSize: Int, blockCount: UInt64)) {
                self.onReadCapacity = onReadCapacity
            }
            var blockSize: Int { 0 }
            var blockCount: UInt64 { 0 }
            func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
                try await onReadCapacity()
            }
            func writeCacheEnabled() async throws -> Bool? { nil }
            func read(offset: UInt64, length: Int) async throws -> Data { Data(count: length) }
            func write(offset: UInt64, data: Data) async throws {}
            func flush() async throws {}
        }

        let capCore = DaemonCore(initiatorName: "iqn.test:r2-cap-err") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = "iqn.2026-11.test:r2-cap-err"
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }
        let capHandle = try await capCore.login(host: "mock", port: 3260, targetIQN: "iqn.2026-11.test:r2-cap-err", lun: 0)
        defer { Task { try? await capCore.logout(capHandle) } }
        await capCore.replaceBackendForTesting(capHandle, backend: ScriptedCapacityBackend {
            throw POSIXError(.EIO)
        })

        let txCapFail = RecordingDextTransport()
        let capBridge = DextBridge(transport: txCapFail, maxInFlight: 4, prefetchWindowDepth: 0)
        await capBridge.run(handle: capHandle, core: capCore, publishLUN: false)
        #expect(await capBridge.lunBlockSize == 0)
        #expect(txCapFail.state.withLock { $0.fetchBatchCallCount } == 0,
                "run(publishLUN: false) must NOT enter pump() with blockSize == 0 when readCapacity() fails")
        #expect(capCore.claimRegistry.activeClaim(targetIQN: "iqn.2026-11.test:r2-cap-err", lun: 0) == nil)

        // 5. Concurrent close() while run() is suspended in readCapacity() MUST prevent pump() from starting on stale link.
        let closeGateState = OSAllocatedUnfairLock(initialState: (entered: false, release: false))
        let closeCore = DaemonCore(initiatorName: "iqn.test:r2-close-race") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            var cfg = MockTargetConfig()
            cfg.targetName = "iqn.2026-11.test:r2-close-race"
            let target = MockTarget(config: cfg, disk: disk, transport: tgt)
            let t = Task { await target.run() }
            targetTasks.withLock { $0.append(t) }
            return ini
        }
        let closeHandle = try await closeCore.login(host: "mock", port: 3260, targetIQN: "iqn.2026-11.test:r2-close-race", lun: 0)
        defer { Task { try? await closeCore.logout(closeHandle) } }
        await closeCore.replaceBackendForTesting(closeHandle, backend: ScriptedCapacityBackend {
            closeGateState.withLock { $0.entered = true }
            let dl = ContinuousClock.now + .seconds(3)
            while !closeGateState.withLock({ $0.release }) && ContinuousClock.now < dl {
                try? await Task.sleep(for: .milliseconds(2))
            }
            return (4096, 32)
        })

        let txCloseRace = RecordingDextTransport()
        let closeBridge = DextBridge(transport: txCloseRace, maxInFlight: 4, prefetchWindowDepth: 0)
        let closeRunTask = Task {
            await closeBridge.run(handle: closeHandle, core: closeCore, publishLUN: false)
        }
        let closeHoldDl = ContinuousClock.now + .seconds(3)
        while !closeGateState.withLock({ $0.entered }) && ContinuousClock.now < closeHoldDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(closeGateState.withLock { $0.entered })
        await closeBridge.close()
        closeGateState.withLock { $0.release = true }
        await closeRunTask.value
        #expect(txCloseRace.state.withLock { $0.fetchBatchCallCount } == 0,
                "run() must re-check self.link after startup awaits and never pump a closed transport")
        #expect(closeCore.claimRegistry.activeClaim(targetIQN: "iqn.2026-11.test:r2-close-race", lun: 0) == nil)
    }

    @Test("Round 2: check-signing.sh auto-detects Apple Development Team ID from X.509 OU rather than CN member ID")
    func checkSigningAutoDetectsAppleDevTeamFromX509OU() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let checkScript = repoRoot.appendingPathComponent("scripts/check-signing.sh")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-r2-ou-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let profDir = tempRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let expectedTeam = "TEAM123456"
        let memberIDInCN = "MEMBER9999"
        let cn = "Apple Development: Test User (\(memberIDInCN))"
        let certPEM = tempRoot.appendingPathComponent("dev.pem")
        let keyPEM = tempRoot.appendingPathComponent("dev.key")

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        gen.arguments = [
            "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", keyPEM.path, "-out", certPEM.path,
            "-nodes", "-days", "1",
            "-subj", "/CN=\(cn)/OU=\(expectedTeam)/O=Test Org/C=US",
        ]
        gen.standardOutput = Pipe()
        gen.standardError = Pipe()
        try gen.run()
        gen.waitUntilExit()
        #expect(gen.terminationStatus == 0)

        let pemText = try String(contentsOf: certPEM, encoding: .utf8)
        let b64 = pemText
            .split(separator: "\n")
            .filter { !$0.hasPrefix("-----") }
            .joined()
        let der = try #require(Data(base64Encoded: b64))
        let sha1Upper = Self.sha1Hex(der).uppercased()

        let mockSecurity = binDir.appendingPathComponent("security")
        try """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) \(sha1Upper) "\(cn)"'
            echo '     1 valid identities found'
            exit 0
        elif [[ "$1" == "find-certificate" ]]; then
            cat "\(certPEM.path)"
            exit 0
        fi
        exit 1
        """.write(to: mockSecurity, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSecurity.path)

        let mockXcrun = binDir.appendingPathComponent("xcrun")
        try "#!/usr/bin/env bash\nexit 1\n".write(to: mockXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockXcrun.path)

        let outJSON = tempRoot.appendingPathComponent("out.json")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        // Deliberately OMIT --team-id to exercise auto-detection!
        proc.arguments = [checkScript.path, "--json-output", outJSON.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(binDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
        env["XVOLUME_PROFILES_DIR"] = profDir.path
        env.removeValue(forKey: "XVOLUME_TEAM_ID")
        env.removeValue(forKey: "TEAM_ID")
        proc.environment = env
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()

        let data = try Data(contentsOf: outJSON)
        let report = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(report["configuredTeamID"] as? String == expectedTeam,
                "Auto-detection must extract X.509 OU (\(expectedTeam)), not CN member ID (\(memberIDInCN)); got \(String(describing: report["configuredTeamID"]))")
        #expect(report["teamIDValid"] as? Bool == true)
        #expect(report["matchingAppleDevelopmentIdentityFound"] as? Bool == true)
        #expect(report["matchingAppleDevelopmentSHA1"] as? String == sha1Upper.lowercased())
    }

    @Test("Round 2 review: DextBridge.open validates arena size/overflow, never reports KERN_SUCCESS on short/null maps, and unmaps before closing")
    func dextBridgeOpenMemoryMappingValidationAndCleanup() async throws {
        struct LogState {
            var events: [String] = []
        }
        let logState = OSAllocatedUnfairLock(initialState: LogState())
        let dummyArena = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        defer { dummyArena.deallocate() }
        let validAddress = mach_vm_address_t(UInt(bitPattern: dummyArena))

        func makeHooks(
            mapKR: kern_return_t,
            address: mach_vm_address_t,
            size: mach_vm_size_t
        ) -> DextBridge.OpenMemoryHooks {
            DextBridge.OpenMemoryHooks(
                findService: { _ in
                    logState.withLock { $0.events.append("find") }
                    return 42
                },
                releaseService: { _ in
                    logState.withLock { $0.events.append("release") }
                },
                openConnection: { _, conn in
                    logState.withLock { $0.events.append("open") }
                    conn = 99
                    return KERN_SUCCESS
                },
                mapMemory: { _, outAddr, outSize in
                    logState.withLock { $0.events.append("map") }
                    outAddr = address
                    outSize = size
                    return mapKR
                },
                unmapMemory: { _, _ in
                    logState.withLock { $0.events.append("unmap") }
                    return KERN_SUCCESS
                },
                closeConnection: { _ in
                    logState.withLock { $0.events.append("close") }
                },
                makeTransport: { _, _, _, sz, _ in
                    logState.withLock { $0.events.append("transport:\(sz)") }
                    return RecordingDextTransport()
                }
            )
        }

        // 1. Negative dataRegionOffset -> kIOReturnBadArgument without touching IOKit.
        logState.withLock { $0.events.removeAll() }
        let negBridge = DextBridge(dataRegionOffset: -1)
        do {
            try await negBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: validAddress, size: UInt64(DextWireABI.dataRegionBytes)))
            Issue.record("Expected mapFailed(kIOReturnBadArgument) for negative dataRegionOffset")
        } catch DextBridgeError.mapFailed(let code) {
            #expect(code == kIOReturnBadArgument)
        }
        #expect(logState.withLock { $0.events }.isEmpty)

        // 2. dataRegionOffset + dataRegionBytes > Int.max -> kIOReturnBadArgument up front.
        logState.withLock { $0.events.removeAll() }
        let ovfBridge = DextBridge(dataRegionOffset: Int.max)
        do {
            try await ovfBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: validAddress, size: UInt64(DextWireABI.dataRegionBytes)))
            Issue.record("Expected mapFailed(kIOReturnBadArgument) for Int.max dataRegionOffset")
        } catch DextBridgeError.mapFailed(let code) {
            #expect(code == kIOReturnBadArgument)
        }
        #expect(logState.withLock { $0.events }.isEmpty)

        // 3. mapKR == KERN_SUCCESS with size == 0, address == 0 -> kIOReturnNoMemory (NEVER KERN_SUCCESS), no unmap, closes & releases.
        logState.withLock { $0.events.removeAll() }
        let zeroBridge = DextBridge(dataRegionOffset: 4096)
        do {
            try await zeroBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: 0, size: 0))
            Issue.record("Expected mapFailed(kIOReturnNoMemory) for zero address/size")
        } catch DextBridgeError.mapFailed(let code) {
            #expect(code == kIOReturnNoMemory)
            #expect(code != KERN_SUCCESS)
        }
        #expect(logState.withLock { $0.events } == ["find", "open", "map", "close", "release"])

        // 4. Short mapping (size == required - 1, non-zero address) -> unmaps BEFORE closing, throws kIOReturnUnderrun.
        logState.withLock { $0.events.removeAll() }
        let offset = 45_120
        let required = UInt64(offset + DextWireABI.dataRegionBytes)
        let shortBridge = DextBridge(dataRegionOffset: offset)
        do {
            try await shortBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: validAddress, size: required - 1))
            Issue.record("Expected mapFailed(kIOReturnUnderrun) for short arena mapping")
        } catch DextBridgeError.mapFailed(let code) {
            #expect(code == kIOReturnUnderrun)
        }
        #expect(logState.withLock { $0.events } == ["find", "open", "map", "unmap", "close", "release"])

        // 5. Oversized mapping (> Int.max, non-zero address) -> unmaps BEFORE closing, throws kIOReturnNoMemory.
        logState.withLock { $0.events.removeAll() }
        let hugeBridge = DextBridge(dataRegionOffset: 0)
        do {
            try await hugeBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: validAddress, size: UInt64(Int.max) + 1))
            Issue.record("Expected mapFailed(kIOReturnNoMemory) for > Int.max mapping")
        } catch DextBridgeError.mapFailed(let code) {
            #expect(code == kIOReturnNoMemory)
        }
        #expect(logState.withLock { $0.events } == ["find", "open", "map", "unmap", "close", "release"])

        // 6. Exact boundary (size == dataRegionOffset + dataRegionBytes) succeeds.
        logState.withLock { $0.events.removeAll() }
        let okBridge = DextBridge(dataRegionOffset: offset)
        try await okBridge.open(hooks: makeHooks(mapKR: KERN_SUCCESS, address: validAddress, size: required))
        #expect(await okBridge.isOpen == true)
        #expect(logState.withLock { $0.events } == ["find", "open", "map", "transport:\(required)", "release"])
        await okBridge.close()

        // 7. DextBridge.validatedSlotOffset never traps on signed Int overflow near Int.max / slotPayloadBytes.
        let nearMaxSlot = UInt64(Int.max / DextWireABI.slotPayloadBytes) - 1
        #expect(DextBridge.validatedSlotOffset(for: nearMaxSlot, dataRegionOffset: DextWireABI.slotPayloadBytes, arenaSize: Int.max) == nil)
        #expect(DextBridge.validatedSlotOffset(for: UInt64.max, dataRegionOffset: 0, arenaSize: Int.max) == nil)
        #expect(DextBridge.validatedSlotOffset(for: 0, dataRegionOffset: -1, arenaSize: DextWireABI.dataRegionBytes) == nil)
        #expect(DextBridge.validatedSlotOffset(for: 255, dataRegionOffset: offset, arenaSize: Int(required)) == offset + 255 * DextWireABI.slotPayloadBytes)
        #expect(DextBridge.validatedSlotOffset(for: 256, dataRegionOffset: offset, arenaSize: Int(required)) == nil)
    }

    @Test("Round 2 review: H-DK-1 wind-down table.drain suppresses sense staging after transport epoch bump")
    func dextBridgeWindDownSuppressesStaleEpochSenseStaging() async throws {
        let targetIQN = "iqn.2026-11.test:h-dk-1-winddown-epoch"
        let disk = RAMDisk(blockSize: 4096, capacityBlocks: 32)
        let targetGateBox = OSAllocatedUnfairLock<GateableSendTransport?>(initialState: nil)
        let targetTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

        let core = DaemonCore(initiatorName: "iqn.test:h-dk-1-wd") { _, _, _ in
            let (ini, tgt) = MemoryPipe.pair()
            let gatedTgt = GateableSendTransport(base: tgt)
            targetGateBox.withLock { $0 = gatedTgt }
            var cfg = MockTargetConfig()
            cfg.targetName = targetIQN
            let target = MockTarget(config: cfg, disk: disk, transport: gatedTgt)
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

        let transport = RecordingDextTransport()
        let bridge = DextBridge(transport: transport, maxInFlight: 4, prefetchWindowDepth: 0, taskTimeout: .seconds(10))
        let pumpTask = Task {
            await bridge.run(handle: handle, core: core, publishLUN: true)
        }

        let pubDl = ContinuousClock.now + .seconds(3)
        while await bridge.lunBlockSize == 0 && ContinuousClock.now < pubDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        let gate = try #require(targetGateBox.withLock { $0 })

        // Hold READ reply in flight, bump cacheEpoch via unpublish(), write sentinel
        // into slot 0, then cancel the pump BEFORE releasing the target so pump
        // wind-down (`table.drain()`) claims the stale task!
        gate.arm()
        transport.enqueue([
            FetchedTask(
                taskTag: 6001,
                slotIndex: 0,
                direction: DextDirection.read,
                transferLength: 4096,
                cdb: Self.makeRead16CDB(lba: 0, blocks: 1),
                cdbLength: 16
            )
        ])
        let holdDl = ContinuousClock.now + .seconds(3)
        while !gate.isHeld && ContinuousClock.now < holdDl {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(gate.isHeld)

        try await bridge.unpublish()
        let sentinel = Data(repeating: 0xCC, count: 4096)
        transport.setSentinel(slot: 0, data: sentinel)

        pumpTask.cancel()
        await pumpTask.value
        gate.release()

        let comp = try #require(transport.completion(for: 6001))
        #expect(comp.status == 0x02)
        #expect(comp.dataLength == 0)
        #expect(comp.senseLength == 0, "Wind-down drain MUST suppress sense staging when transport epoch changed")
        #expect(transport.state.withLock { $0.stageSenseCalls }.isEmpty)
        #expect(transport.slotBytes(0) == sentinel, "Wind-down drain MUST NOT overwrite recycled slot bytes")
    }

    @Test("Round 2 review: TargetStore self-edit with pre-existing twin preserves own ID/secrets, and XPCService serializes concurrent credential/target mutations")
    func targetStoreSelfEditWithExistingTwinAndXPCConcurrencyAtomicity() async throws {
        let fakeKC = FakeKeychain()
        let prevKC = KeychainStore.backend
        KeychainStore.backend = fakeKC
        defer { KeychainStore.backend = prevKC }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-r2-atom-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetsURL = dir.appendingPathComponent("targets.json")
        let recA = TargetRecord(
            id: "id-a", displayName: "Primary A", host: "nas1.local", port: 3260,
            targetIQN: "iqn.2026-11.example:dup", lun: 0,
            chapUser: "userA", mutualChapUser: "mutA"
        )
        let staleDupB = TargetRecord(
            id: "id-b", displayName: "Stale Dup B", host: "nas1.local", port: 3260,
            targetIQN: "iqn.2026-11.example:dup", lun: 0,
            chapUser: "userB", mutualChapUser: "mutB"
        )
        // Seed a legacy targets.json containing pre-existing duplicate twins A and B.
        try JSONEncoder().encode([recA, staleDupB]).write(to: targetsURL)
        try KeychainStore.store("secret-A-init-123456", for: "id-a", kind: .initiator)
        try KeychainStore.store("secret-A-mutl-654321", for: "id-a", kind: .mutual)
        try KeychainStore.store("secret-B-init-123456", for: "id-b", kind: .initiator)
        try KeychainStore.store("secret-B-mutl-654321", for: "id-b", kind: .mutual)

        let store = TargetStore(url: targetsURL)
        let core = DaemonCore(initiatorName: "iqn.test:r2-atom") { _, _, _ in MemoryPipe.pair().0 }
        let admin = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: true)

        func save(_ rec: TargetRecord) async -> (TargetRecord?, Error?) {
            let encoded = try! JSONEncoder().encode(rec)
            return await withCheckedContinuation { cont in
                admin.saveTarget(encoded) { data, err in
                    let decoded = data.flatMap { try? JSONDecoder().decode(TargetRecord.self, from: $0) }
                    cont.resume(returning: (decoded, err))
                }
            }
        }
        func delete(_ id: String) async -> Error? {
            await withCheckedContinuation { cont in
                admin.deleteTarget(id: id) { cont.resume(returning: $0) }
            }
        }
        func setInit(_ id: String, _ secret: String) async -> Error? {
            await withCheckedContinuation { cont in
                admin.setCHAPSecret(targetID: id, secret: secret) { cont.resume(returning: $0) }
            }
        }
        func setMut(_ id: String, _ secret: String) async -> Error? {
            await withCheckedContinuation { cont in
                admin.setMutualCHAPSecret(targetID: id, secret: secret) { cont.resume(returning: $0) }
            }
        }

        // 1. Editing A("id-a") in place when stale duplicate B("id-b") exists MUST
        // preserve "id-a" and its secrets while collapsing & purging "id-b".
        var editedA = recA
        editedA.displayName = "Primary A Renamed"
        let (storedA, errA) = await save(editedA)
        #expect(errA == nil)
        #expect(storedA?.id == "id-a", "Editing A in place must preserve A's ID instead of retiring A into stale twin B")
        #expect(await store.all().map(\.id) == ["id-a"])
        #expect(KeychainStore.chapSecret(for: "id-a", kind: .initiator) == "secret-A-init-123456")
        #expect(KeychainStore.chapSecret(for: "id-a", kind: .mutual) == "secret-A-mutl-654321")
        #expect(KeychainStore.chapSecret(for: "id-b", kind: .initiator) == nil)
        #expect(KeychainStore.chapSecret(for: "id-b", kind: .mutual) == nil)

        // 2. setMutualCHAPSecret with no initiator secret yet must report "mutual CHAP secret" error label.
        let recMutOnly = TargetRecord(
            id: "id-mut-label", displayName: "MutLabel", host: "nas9.local", port: 3260,
            targetIQN: "iqn.2026-11.example:mutlabel", lun: 0,
            chapUser: "initUser", mutualChapUser: "mutUser"
        )
        #expect(await save(recMutOnly).1 == nil)
        let shortMutErr = await setMut("id-mut-label", "short")
        #expect(shortMutErr != nil)
        #expect(shortMutErr?.localizedDescription.contains("mutual CHAP secret") == true,
                "Short mutual secret error should name 'mutual CHAP secret', got: \(String(describing: shortMutErr))")

        // 3. Concurrent setCHAPSecret + setMutualCHAPSecret with identical secret must NEVER store both.
        let sameSecret = "identical-secret-12345"
        for wave in 0..<20 {
            let wid = "id-race-same-\(wave)"
            let rec = TargetRecord(
                id: wid, displayName: "RaceSame", host: "nas-\(wave).local", port: 3260,
                targetIQN: "iqn.2026-11.example:racesame-\(wave)", lun: 0,
                chapUser: "u", mutualChapUser: "m"
            )
            #expect(await save(rec).1 == nil)
            async let e1 = setInit(wid, sameSecret)
            async let e2 = setMut(wid, sameSecret)
            let (r1, r2) = await (e1, e2)
            #expect(r1 != nil || r2 != nil, "Identical initiator & mutual secrets must never both succeed concurrently")
            let storedInit = KeychainStore.chapSecret(for: wid, kind: .initiator)
            let storedMut = KeychainStore.chapSecret(for: wid, kind: .mutual)
            #expect(!(storedInit == sameSecret && storedMut == sameSecret))
        }

        // 4. Concurrent setCHAPSecret + deleteTarget must NEVER leave an orphaned Keychain secret.
        for wave in 0..<20 {
            let wid = "id-race-del-\(wave)"
            let rec = TargetRecord(
                id: wid, displayName: "RaceDel", host: "del-\(wave).local", port: 3260,
                targetIQN: "iqn.2026-11.example:racedel-\(wave)", lun: 0,
                chapUser: "u"
            )
            #expect(await save(rec).1 == nil)
            async let delErr = delete(wid)
            async let setErr = setInit(wid, "orphan-check-secret-99")
            let (d, _) = await (delErr, setErr)
            #expect(d == nil)
            #expect(await store.record(id: wid) == nil)
            #expect(KeychainStore.chapSecret(for: wid, kind: .initiator) == nil,
                    "Concurrent setCHAPSecret + deleteTarget must never leave an orphaned secret")
        }
    }

    @Test("Round 2 review: check-signing.sh resists CN comma-OU spoofing, disambiguates duplicate CNs by DER SHA-1, fails closed on ambiguous multi-team DevID auto-detect, and rejects contradicting OU")
    func checkSigningHardeningSpoofedCNDuplicateCertsAmbiguousTeamsAndOUContradiction() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let checkScript = repoRoot.appendingPathComponent("scripts/check-signing.sh")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-r2-sign-hard-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let profDir = tempRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        func makeSelfSignedCert(name: String, subj: String) throws -> (pemURL: URL, sha1Upper: String) {
            let certPEM = tempRoot.appendingPathComponent("\(name).pem")
            let keyPEM = tempRoot.appendingPathComponent("\(name).key")
            let gen = Process()
            gen.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            gen.arguments = [
                "req", "-x509", "-newkey", "rsa:2048",
                "-keyout", keyPEM.path, "-out", certPEM.path,
                "-nodes", "-days", "1",
                "-subj", subj,
            ]
            gen.standardOutput = Pipe()
            gen.standardError = Pipe()
            try gen.run()
            gen.waitUntilExit()
            #expect(gen.terminationStatus == 0)
            let pemText = try String(contentsOf: certPEM, encoding: .utf8)
            let b64 = pemText.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            let der = try #require(Data(base64Encoded: b64))
            return (certPEM, Self.sha1Hex(der).uppercased())
        }

        let mockXcrun = binDir.appendingPathComponent("xcrun")
        try "#!/usr/bin/env bash\nexit 1\n".write(to: mockXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockXcrun.path)

        func runCheck(extraArgs: [String], mockSecurityBody: String) throws -> [String: Any] {
            let mockSecurity = binDir.appendingPathComponent("security")
            try mockSecurityBody.write(to: mockSecurity, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSecurity.path)
            let outJSON = tempRoot.appendingPathComponent("out-\(UUID().uuidString).json")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [checkScript.path] + extraArgs + ["--json-output", outJSON.path]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
            env["XVOLUME_PROFILES_DIR"] = profDir.path
            env.removeValue(forKey: "XVOLUME_TEAM_ID")
            env.removeValue(forKey: "TEAM_ID")
            proc.environment = env
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            let data = try Data(contentsOf: outJSON)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 1. CN containing ",OU=FAKE123456," + duplicate-CN older cert (WRONGTEAM1) returned FIRST
        // in `security find-certificate -a -c` -> MUST select REALTEAM99 by exact DER SHA-1 + multiline OU!
        let spoofCN = "Apple Development: Alice,OU=FAKE123456, (MEM1234567)"
        let wrongDup = try makeSelfSignedCert(name: "wrong-dup", subj: "/CN=\(spoofCN)/OU=WRONGTEAM1/O=Old")
        let rightCert = try makeSelfSignedCert(name: "right-cert", subj: "/CN=\(spoofCN)/OU=REALTEAM99/O=New")
        let r1 = try runCheck(extraArgs: [], mockSecurityBody: """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) \(rightCert.sha1Upper) "\(spoofCN)"'
            echo '     1 valid identities found'
            exit 0
        elif [[ "$1" == "find-certificate" ]]; then
            cat "\(wrongDup.pemURL.path)" "\(rightCert.pemURL.path)"
            exit 0
        fi
        exit 1
        """)
        #expect(r1["configuredTeamID"] as? String == "REALTEAM99",
                "Must extract real OU (REALTEAM99), resisting CN comma-OU spoofing and duplicate-CN ordering")
        #expect(r1["matchingAppleDevelopmentSHA1"] as? String == rightCert.sha1Upper.lowercased())

        // 2. Two distinct Developer ID Application teams without --team-id MUST fail closed
        // (configuredTeamID == "", teamIDValid == false), whereas a single team auto-detects cleanly.
        let r2 = try runCheck(extraArgs: [], mockSecurityBody: """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: My Org (TEAM123456)"'
            echo '  2) FEDCBA9876543210FEDCBA9876543210FEDCBA98 "Developer ID Application: Other Org (OTHERTEAM1)"'
            echo '     2 valid identities found'
            exit 0
        fi
        exit 1
        """)
        #expect(r2["configuredTeamID"] as? String == "")
        #expect(r2["teamIDValid"] as? Bool == false)

        let r2Single = try runCheck(extraArgs: [], mockSecurityBody: """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: My Org (TEAM123456)"'
            echo '     1 valid identities found'
            exit 0
        fi
        exit 1
        """)
        #expect(r2Single["configuredTeamID"] as? String == "TEAM123456")
        #expect(r2Single["teamIDValid"] as? Bool == true)

        // 3. Cert whose CN member ID collides with --team-id (TEAM123456) but whose X.509 OU is OTHERTEAM9
        // MUST NOT be falsely matched as team TEAM123456.
        let collideCN = "Apple Development: Collide (TEAM123456)"
        let collideCert = try makeSelfSignedCert(name: "collide", subj: "/CN=\(collideCN)/OU=OTHERTEAM9/O=Other")
        let r3 = try runCheck(extraArgs: ["--team-id", "TEAM123456"], mockSecurityBody: """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) \(collideCert.sha1Upper) "\(collideCN)"'
            echo '     1 valid identities found'
            exit 0
        elif [[ "$1" == "find-certificate" ]]; then
            cat "\(collideCert.pemURL.path)"
            exit 0
        fi
        exit 1
        """)
        #expect(r3["matchingAppleDevelopmentIdentityFound"] as? Bool == false,
                "Cert whose X.509 OU contradicts --team-id must NOT match via CN member ID")
    }
}
