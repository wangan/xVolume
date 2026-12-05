import Foundation
import Testing
@testable import MockTarget
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit

/// A transport factory that "reboots" the MockTarget: every call spins up a
/// fresh target connection sharing one RAMDisk, so state survives like a real
/// NAS reboot. Configs are consumed in order; the last one repeats.
actor TargetFleet {
    let disk: RAMDisk
    private var configs: [MockTargetConfig]
    private(set) var connectionsServed = 0
    private var harnesses: [TargetHarness] = []

    init(disk: RAMDisk = RAMDisk(), configs: [MockTargetConfig]) {
        precondition(!configs.isEmpty)
        self.disk = disk
        self.configs = configs
    }

    func makeTransport() -> any ConnectionTransport {
        let config = configs.count > 1 ? configs.removeFirst() : configs[0]
        let harness = TargetHarness.start(config: config, disk: disk)
        harnesses.append(harness)
        connectionsServed += 1
        return harness.transport
    }

    func shutdown() async {
        for h in harnesses {
            await h.target.stop()
            h.serveTask.cancel()
        }
        harnesses = []
    }
}

@Suite("Integration: session recovery (ERL0)", .timeLimit(.minutes(1)))
struct SessionRecoveryTests {
    func makeSession(
        fleet: TargetFleet,
        policy: SessionPolicy = testPolicy(),
        chap: CHAP.Credentials? = nil
    ) -> ISCSISession {
        ISCSISession(
            login: standardLogin(chap: chap),
            policy: policy,
            transportFactory: { await fleet.makeTransport() }
        )
    }

    @Test func sessionRecoversAfterTargetDrop() async throws {
        var dropping = MockTargetConfig()
        dropping.faults.dropAfterSentPDUs = 1 // dies right after the first response
        let fleet = TargetFleet(configs: [dropping, MockTargetConfig()])
        let session = makeSession(fleet: fleet)
        try await session.activate()

        // First target completes the write, then drops the connection; the
        // subsequent read must transparently recover onto the second target.
        let pattern = Data(repeating: 0x77, count: 512)
        let write = try await session.execute(SCSITask(
            lun: 0, cdb: CDB.write16(lba: 9, blocks: 1), direction: .write(pattern)
        ))
        #expect(write.isGood)

        let read = try await session.execute(SCSITask(
            lun: 0, cdb: CDB.read16(lba: 9, blocks: 1), direction: .read(expectedLength: 512)
        ))
        #expect(read.data == pattern) // RAMDisk shared across "reboot"
        #expect(await session.recoveryCount >= 1)
        #expect(await fleet.connectionsServed == 2)
        await fleet.shutdown()
    }

    @Test func dataSurvivesTargetReboot() async throws {
        let fleet = TargetFleet(configs: [MockTargetConfig(), MockTargetConfig()])
        let session = makeSession(fleet: fleet)
        try await session.activate()

        let pattern = Data((0 ..< 2048).map { UInt8(($0 &* 13) & 0xFF) })
        _ = try await session.executeChecked(SCSITask(
            lun: 0, cdb: CDB.write16(lba: 100, blocks: 4), direction: .write(pattern)
        ))

        // Simulated reboot: current connection torn down out from under us.
        await fleet.shutdown()
        let read = try await session.execute(SCSITask(
            lun: 0, cdb: CDB.read16(lba: 100, blocks: 4), direction: .read(expectedLength: 2048)
        ))
        #expect(read.data == pattern) // RAMDisk persisted across "reboot"
        #expect(await session.recoveryCount >= 1)
        await fleet.shutdown()
    }

    @Test func recoveryExhaustionSurfaces() async throws {
        var rejecting = MockTargetConfig()
        rejecting.faults.rejectLoginStatus = (class: 3, detail: 1) // target error
        let fleet = TargetFleet(configs: [rejecting])
        let session = makeSession(fleet: fleet, policy: testPolicy(recoveryAttempts: 2))
        await #expect(throws: (any Error).self) {
            try await session.activate()
        }
        await fleet.shutdown()
    }

    @Test func keepaliveDetectsDeadPeerAndSessionRecovers() async throws {
        // First target keeps TCP up but silently swallows NOPs: only the
        // keepalive can notice the peer is dead.
        var mute = MockTargetConfig()
        mute.faults.swallowNops = true
        let fleet = TargetFleet(configs: [mute, MockTargetConfig()])
        let session = makeSession(
            fleet: fleet,
            policy: testPolicy(nopInterval: .milliseconds(50))
        )
        try await session.activate()

        // Keepalive ping times out (250 ms) → connection closed → the next
        // execute() recovers onto the healthy target.
        //
        // Polled, not slept: fixed waits fail on loaded CI runners. execute()
        // is inside the loop because it drives recovery and succeeds against
        // the mute target until the keepalive kills that connection — the exit
        // condition is the second connection, not a successful command.
        let deadline = ContinuousClock.now + .seconds(10)
        var recovered: SCSITaskResult?
        while ContinuousClock.now < deadline {
            let attempt = try? await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
            if await fleet.connectionsServed >= 2 {
                recovered = attempt
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(await fleet.connectionsServed >= 2,
                "the keepalive never noticed the mute peer within 10s")
        let result = try #require(recovered, "no command completed after recovery")
        #expect(result.isGood)
        await fleet.shutdown()
    }

    @Test func logoutStopsRecovery() async throws {
        let fleet = TargetFleet(configs: [MockTargetConfig()])
        let session = makeSession(fleet: fleet)
        try await session.activate()
        try await session.logout()
        await #expect(throws: SessionError.self) {
            _ = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        // No sneaky reconnect after explicit logout.
        #expect(await fleet.connectionsServed == 1)
        await fleet.shutdown()
    }

    @Test func chapSurvivesRecovery() async throws {
        var chapTarget = MockTargetConfig()
        chapTarget.requireChap = true
        chapTarget.chapUser = "u"
        chapTarget.chapSecret = "s"
        var droppingChap = chapTarget
        droppingChap.faults.dropAfterSentPDUs = 1
        let fleet = TargetFleet(configs: [droppingChap, chapTarget])
        let session = makeSession(fleet: fleet, chap: CHAP.Credentials(name: "u", secret: "s"))
        try await session.activate()
        // First command succeeds, then the connection drops; the second must
        // re-run the whole CHAP login during recovery.
        _ = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        let result = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        #expect(result.isGood)
        #expect(await session.recoveryCount >= 1)
        await fleet.shutdown()
    }

    // The iSCSI twin of aDeadControllerLatches: once ERL0 recovery is
    // exhausted the session is dead, and later tasks must fail at once rather
    // than each re-running the whole recovery budget.
    @Test func aDeadSessionLatchesInsteadOfRetryingEveryCommand() async throws {
        var rejecting = MockTargetConfig()
        rejecting.faults.rejectLoginStatus = (class: 3, detail: 1)
        let fleet = TargetFleet(configs: [MockTargetConfig(), rejecting])
        let session = makeSession(fleet: fleet, policy: testPolicy(retries: 1, recoveryAttempts: 2))
        let counter = RecoveryCoalescingTests.EventCounter()
        await session.setEventHandler { counter.note($0) }
        try await session.activate()
        await fleet.shutdown()
        await #expect(throws: (any Error).self) {
            _ = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        let attemptsAfterFirst = counter.recoveryAttempts
        #expect(attemptsAfterFirst > 0)
        await #expect(throws: (any Error).self) {
            _ = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        #expect(counter.recoveryAttempts == attemptsAfterFirst)
        await fleet.shutdown()
    }

    @Test func recoveryOntoBrokenTargetSurfacesError() async throws {
        // Healthy target dies; every replacement refuses login. The retry +
        // recovery budget must run out and surface an error, not spin forever.
        var rejecting = MockTargetConfig()
        rejecting.faults.rejectLoginStatus = (class: 3, detail: 1)
        let fleet = TargetFleet(configs: [MockTargetConfig(), rejecting])
        let session = makeSession(
            fleet: fleet,
            policy: testPolicy(retries: 1, recoveryAttempts: 2)
        )
        try await session.activate()
        await fleet.shutdown() // kill the healthy connection
        await #expect(throws: (any Error).self) {
            _ = try await session.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        await fleet.shutdown()
    }

    // MARK: - Uncertain Mutation No-Replay Regression Suite (R6-P1-NESTED-REPLAY)

    final class LostResponseControl: @unchecked Sendable {
        let responseOpcode: UInt8
        let closeOnDrop: Bool
        private let lock = NSLock()
        private var armed = false
        private var dropped = 0
        private var connections = 0
        private var observedCommandOpcodes: [UInt8] = []

        init(responseOpcode: UInt8 = 0x21, closeOnDrop: Bool) {
            self.responseOpcode = responseOpcode
            self.closeOnDrop = closeOnDrop
        }

        func arm() { lock.lock(); armed = true; lock.unlock() }
        func nextConnection() { lock.lock(); connections += 1; lock.unlock() }

        func recordClientToServerPDU(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            // iSCSI SCSI Command PDU has opcode 0x01 in byte 0 (masked with 0x3F);
            // CDB starts at byte 32.
            if data.count >= 33, (data[0] & 0x3F) == 0x01 {
                observedCommandOpcodes.append(data[32])
            }
        }

        func shouldDropServerToClientPDU(_ data: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard armed, data.first == responseOpcode else { return false }
            armed = false
            dropped += 1
            return true
        }

        func snapshot() -> (dropped: Int, connections: Int, opcodes: [UInt8]) {
            lock.lock(); defer { lock.unlock() }
            return (dropped, connections, observedCommandOpcodes)
        }
    }

    struct LostResponseTransport: ConnectionTransport {
        let base: any ConnectionTransport
        let control: LostResponseControl

        func send(_ data: Data) async throws {
            if control.shouldDropServerToClientPDU(data) {
                if control.closeOnDrop {
                    await base.close()
                    throw TransportError.closed
                }
                return
            }
            try await base.send(data)
        }

        func receive() async throws -> Data? {
            let received = try await base.receive()
            if let received {
                control.recordClientToServerPDU(received)
            }
            return received
        }

        func close() async { await base.close() }
    }

    @Test(arguments: ["write", "rmw", "flush"], [true, false])
    func mutatingOperationsNeverReplayOnLostResponse(operation: String, closeOnDrop: Bool) async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 8192)
        let seed = Data(repeating: 0x31, count: 4096)
        _ = await disk.write(lba: 0, data: seed, fua: true)

        let control = LostResponseControl(responseOpcode: 0x21, closeOnDrop: closeOnDrop)
        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskTimeout = .milliseconds(120)
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(1)
        policy.recoveryBackoffCap = .milliseconds(5)

        let before = operation == "flush" ? await disk.flushCount : await disk.fuaWrites
        let expected: Data = {
            if operation == "rmw" {
                var d = seed
                d.replaceSubrange(1..<4095, with: Data(repeating: 0x6A, count: 4094))
                return d
            }
            return operation == "flush" ? seed : Data(repeating: 0x6A, count: 4096)
        }()

        let iqn = "iqn.2026-11.test:no-mutation-replay"
        let core = DaemonCore(
            initiatorName: "iqn.2026-11.test:initiator",
            writeThrough: true,
            policy: policy,
            frontendClaimRegistry: LUNExclusiveClaimRegistry()
        ) { _, _, _ in
            control.nextConnection()
            let (client, server) = MemoryPipe.pair()
            var config = MockTargetConfig()
            config.targetName = iqn
            let target = MockTarget(
                config: config,
                disk: disk,
                transport: LostResponseTransport(base: server, control: control)
            )
            Task { await target.run() }
            return client
        }

        let handle = try await core.login(
            host: "isolated-memory",
            port: 3260,
            targetIQN: iqn,
            lun: 0,
            claimingUnit: true
        )

        control.arm()
        var caughtError: (any Error)?
        do {
            if operation == "flush" {
                try await core.flush(handle)
            } else if operation == "rmw" {
                let engine = try await core.storageEngine(handle)
                _ = try await engine.writeUnalignedTraced(
                    offset: 1,
                    data: Data(repeating: 0x6A, count: 4094)
                )
            } else {
                try await core.write(handle, offset: 0, data: expected)
            }
        } catch {
            caughtError = error
        }

        let errorDesc = String(describing: caughtError)
        #expect(caughtError != nil, "Expected uncertainWriteOutcome error for \(operation) (closeOnDrop=\(closeOnDrop))")
        #expect(errorDesc.contains("uncertainWriteOutcome"), "Expected uncertainWriteOutcome, got \(errorDesc)")

        let after = operation == "flush" ? await disk.flushCount : await disk.fuaWrites
        #expect(after - before == 1, "Mutating operation \(operation) must execute exactly once, got \(after - before)")

        let readBack = try await core.read(handle, offset: 0, length: 4096)
        #expect(readBack == expected, "Post-recovery readback must match committed data")

        let snap = control.snapshot()
        #expect(snap.dropped == 1)
        #expect(snap.connections == 2)
        try await core.logout(handle)
    }

    @Test(arguments: [true, false])
    func unmapAndUnknownScsiOpcodesAreFailClosedNoReplay(closeOnDrop: Bool) async throws {
        // Explicit check on SCSITask.isSafeToRetryAfterDispatch whitelist:
        let unmapTask = SCSITask(
            lun: 0,
            cdb: CDB.unmap(parameterListLength: 24),
            direction: .write(Data(count: 24))
        )
        let unknownVendorTask = SCSITask(
            lun: 0,
            cdb: Data([0xE0, 0x00, 0x00, 0x00, 0x00, 0x00]),
            direction: .none
        )
        let readTask = SCSITask(
            lun: 0,
            cdb: CDB.read16(lba: 0, blocks: 1),
            direction: .read(expectedLength: 512)
        )
        let inquiryTask = SCSITask(
            lun: 0,
            cdb: CDB.inquiry(allocationLength: 36),
            direction: .read(expectedLength: 36)
        )
        #expect(!unmapTask.isSafeToRetryAfterDispatch)
        #expect(!unknownVendorTask.isSafeToRetryAfterDispatch)
        #expect(readTask.isSafeToRetryAfterDispatch)
        #expect(inquiryTask.isSafeToRetryAfterDispatch)

        // Verify UNMAP (0x42) and unknown opcode (0xE0) are sent at most once
        // when the connection drops or times out before the response is delivered.
        for (cdbOpcode, task) in [(UInt8(0x42), unmapTask), (UInt8(0xE0), unknownVendorTask)] {
            let disk = RAMDisk(blockSize: 512, capacityBlocks: 1024)
            let control = LostResponseControl(responseOpcode: 0x21, closeOnDrop: closeOnDrop)
            var policy = SessionPolicy()
            policy.nopInterval = nil
            policy.taskTimeout = .milliseconds(120)
            policy.honorTime2Wait = false
            policy.recoveryBackoffBase = .milliseconds(1)
            policy.recoveryBackoffCap = .milliseconds(5)

            let session = ISCSISession(
                login: standardLogin(),
                policy: policy,
                transportFactory: {
                    control.nextConnection()
                    let (client, server) = MemoryPipe.pair()
                    let target = MockTarget(
                        config: MockTargetConfig(),
                        disk: disk,
                        transport: LostResponseTransport(base: server, control: control)
                    )
                    Task { await target.run() }
                    return client
                }
            )
            try await session.activate()
            control.arm()

            var caught: (any Error)?
            do {
                _ = try await session.execute(task)
            } catch {
                caught = error
            }
            #expect(caught != nil)
            #expect(String(describing: caught).contains("uncertainWriteOutcome"))

            let snap = control.snapshot()
            let matchingOpcodes = snap.opcodes.filter { $0 == cdbOpcode }
            #expect(matchingOpcodes.count == 1, "Opcode 0x\(String(cdbOpcode, radix: 16)) must not be replayed; sent \(matchingOpcodes.count) times")
            try await session.logout()
        }
    }

    @Test(arguments: [true, false])
    func readAndReadOnlyMetadataAutomaticallyRetryOnLostResponse(closeOnDrop: Bool) async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 1024)
        let expected = Data(repeating: 0x5C, count: 4096)
        _ = await disk.write(lba: 0, data: expected, fua: true)

        // Data-In opcode is 0x25 (for READ / INQUIRY with phase collapse) or SCSI Response 0x21 (for TUR).
        let readControl = LostResponseControl(responseOpcode: 0x25, closeOnDrop: closeOnDrop)
        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskTimeout = .milliseconds(120)
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(1)
        policy.recoveryBackoffCap = .milliseconds(5)

        let session = ISCSISession(
            login: standardLogin(),
            policy: policy,
            transportFactory: {
                readControl.nextConnection()
                let (client, server) = MemoryPipe.pair()
                let target = MockTarget(
                    config: MockTargetConfig(),
                    disk: disk,
                    transport: LostResponseTransport(base: server, control: readControl)
                )
                Task { await target.run() }
                return client
            }
        )
        try await session.activate()

        // 1. Safe READ(16) (0x88) retries transparently after lost Data-In / timeout:
        readControl.arm()
        let readRes = try await session.execute(SCSITask(
            lun: 0,
            cdb: CDB.read16(lba: 0, blocks: 8),
            direction: .read(expectedLength: 4096)
        ))
        #expect(readRes.isGood)
        #expect(readRes.data == expected)
        let afterRead = readControl.snapshot()
        #expect(afterRead.dropped == 1)
        #expect(afterRead.opcodes.filter { $0 == 0x88 }.count == 2)

        // 2. Read-only metadata INQUIRY (0x12) retries transparently after lost Data-In / timeout:
        readControl.arm()
        let inqRes = try await session.execute(SCSITask(
            lun: 0,
            cdb: CDB.inquiry(allocationLength: 36),
            direction: .read(expectedLength: 36)
        ))
        #expect(inqRes.isGood)
        #expect(inqRes.data.count == 36)
        let afterInq = readControl.snapshot()
        #expect(afterInq.dropped == 2)
        #expect(afterInq.opcodes.filter { $0 == 0x12 }.count == 2)
        try await session.logout()
    }
}
