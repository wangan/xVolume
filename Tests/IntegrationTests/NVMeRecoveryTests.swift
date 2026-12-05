import Foundation
import Testing
@testable import MockTarget
@testable import NVMeKit
@testable import XVolumeCore

/// Connection loss on either queue destroys the controller and the next
/// command rebuilds a fresh admin + I/O pair — the `SessionRecoveryTests`
/// twin. Fault scripts are per connection, in the order the controller
/// opens them: admin first, then I/O, then the recovered pair.
@Suite("Integration: NVMe/TCP controller recovery", .timeLimit(.minutes(1)))
struct NVMeRecoveryTests {
    static let healthy = MockTargetFaults()

    static func dropping(after pdus: Int) -> MockTargetFaults {
        var faults = MockTargetFaults()
        faults.dropAfterSentPDUs = pdus
        return faults
    }

    @Test func controllerRecoversAfterTheIOQueueDrops() async throws {
        // The I/O queue dies right after its first completion; the next
        // command must transparently bring up a new pair.
        let fleet = NVMeFleet(faultScripts: [Self.healthy, Self.dropping(after: 1), Self.healthy])
        let controller = try await activatedController(fleet: fleet)
        let device = NVMeBlockDevice(controller: controller, nsid: 1)
        _ = try await device.readCapacity()

        let pattern = Data(repeating: 0x77, count: 4096)
        try await device.write(offset: 4096, data: pattern)
        #expect(try await device.read(offset: 4096, length: 4096) == pattern)   // RAMDisk shared across "reboot"
        #expect(await controller.recoveryCount == 1)
        #expect(await fleet.connectionsServed == 4)
        await fleet.shutdown()
    }

    @Test func controllerRecoversAfterTheAdminQueueDrops() async throws {
        // Admin queue dies after Set Features (its last bring-up command);
        // the I/O queue was healthy, but the pair goes down as a unit.
        let fleet = NVMeFleet(faultScripts: [Self.dropping(after: 10), Self.healthy, Self.healthy])
        let controller = try await activatedController(fleet: fleet)
        let device = NVMeBlockDevice(controller: controller, nsid: 1)
        // Drive admin traffic until the drop lands, then I/O must recover.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, await controller.recoveryCount == 0 {
            _ = try? await controller.activeNamespaces()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await controller.recoveryCount >= 1)
        #expect(try await device.readCapacity().blockSize == 4096)
        await fleet.shutdown()
    }

    @Test func dataSurvivesTargetReboot() async throws {
        let fleet = NVMeFleet()
        let controller = try await activatedController(fleet: fleet)
        let device = NVMeBlockDevice(controller: controller, nsid: 1)
        let pattern = Data((0 ..< 8192).map { UInt8(($0 &* 13) & 0xFF) })
        try await device.write(offset: 0, data: pattern)

        await fleet.shutdown()   // both connections torn down out from under us
        #expect(try await device.read(offset: 0, length: 8192) == pattern)
        #expect(await controller.recoveryCount >= 1)
        await fleet.shutdown()
    }

    static let rejecting: MockTargetFaults = {
        var f = MockTargetFaults(); f.rejectLoginStatus = (class: 3, detail: 1); return f
    }()

    // The log promises "every I/O on this session will now fail" once recovery
    // is exhausted. It must mean it: a dead controller latches, and later
    // commands fail at once rather than each re-running the full recovery
    // budget — the loop that kept the extension and app hung for 15 minutes
    // against an unreachable NAS on 2026-09-11.
    @Test func aDeadControllerLatchesInsteadOfRetryingEveryCommand() async throws {
        let fleet = NVMeFleet(faultScripts: [Self.healthy, Self.healthy, Self.rejecting])
        let controller = try await activatedController(
            fleet: fleet, policy: testPolicy(retries: 1, recoveryAttempts: 2))
        let counter = RecoveryCoalescingTests.EventCounter()
        await controller.setEventHandler { counter.note($0) }
        await fleet.shutdown()
        await #expect(throws: (any Error).self) { _ = try await controller.activeNamespaces() }
        let attemptsAfterFirst = counter.recoveryAttempts
        #expect(attemptsAfterFirst > 0)
        await #expect(throws: (any Error).self) { _ = try await controller.activeNamespaces() }
        #expect(counter.recoveryAttempts == attemptsAfterFirst)
        await fleet.shutdown()
    }

    @Test func recoveryExhaustionSurfaces() async throws {
        var rejecting = MockTargetFaults()
        rejecting.rejectLoginStatus = (class: 3, detail: 1)   // any rejection: Connect Invalid Host
        let fleet = NVMeFleet(faultScripts: [rejecting])
        let controller = NVMeController(config: testControllerConfig(),
                                        policy: testPolicy(recoveryAttempts: 2)) {
            await fleet.makeTransport()
        }
        await #expect(throws: (any Error).self) { try await controller.activate() }
        await fleet.shutdown()
    }

    @Test func keepAliveDetectsAMutePeerAndTheControllerRecovers() async throws {
        // The first admin connection swallows Keep Alive: only the keepalive
        // can notice the peer is dead, and it must take the I/O queue with it.
        var mute = MockTargetFaults()
        mute.swallowNops = true
        let fleet = NVMeFleet(faultScripts: [mute, Self.healthy, Self.healthy])
        let controller = try await activatedController(
            fleet: fleet, policy: testPolicy(nopInterval: .milliseconds(50)))

        // Polled with a real admin command each time (a cached geometry read
        // would never touch the wire): it succeeds against the mute
        // controller until the keepalive kills the pair, and the exit
        // condition is the recovered pair, not a successful command.
        let deadline = ContinuousClock.now + .seconds(10)
        var recovered: [UInt32]?
        while ContinuousClock.now < deadline {
            let attempt = try? await controller.activeNamespaces()
            if await fleet.connectionsServed >= 4 {
                recovered = attempt
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await fleet.connectionsServed >= 4, "the keepalive never noticed the mute peer within 10s")
        #expect(recovered == [1], "no command completed after recovery")
        await fleet.shutdown()
    }

    @Test func logoutStopsRecovery() async throws {
        let fleet = NVMeFleet()
        let controller = try await activatedController(fleet: fleet)
        try await controller.logout()
        await #expect(throws: SessionError.self) { _ = try await controller.activeNamespaces() }
        #expect(await fleet.connectionsServed == 2)
        await fleet.shutdown()
    }

    @Test func recoveryOntoABrokenTargetSurfacesAnError() async throws {
        var rejecting = MockTargetFaults()
        rejecting.rejectLoginStatus = (class: 3, detail: 1)
        let fleet = NVMeFleet(faultScripts: [Self.healthy, Self.healthy, rejecting])
        let controller = try await activatedController(
            fleet: fleet, policy: testPolicy(retries: 1, recoveryAttempts: 2))
        await fleet.shutdown()
        await #expect(throws: (any Error).self) { _ = try await controller.activeNamespaces() }
        await fleet.shutdown()
    }

    // MARK: - Uncertain Mutation No-Replay & DNR Regression Suite (R6-P1-NESTED-REPLAY)

    final class NVMeFaultControl: @unchecked Sendable {
        enum Mode {
            case dropResponse(opcode: UInt8, closeOnDrop: Bool)
            case replaceCapsuleRespStatus(status: NVMeStatus)
        }
        let mode: Mode
        private let lock = NSLock()
        private var armed = false
        private var interceptedCount = 0
        private var connections = 0
        private var observedCommandOpcodes: [UInt8] = []

        init(mode: Mode) {
            self.mode = mode
        }

        func arm() { lock.lock(); armed = true; lock.unlock() }
        func nextConnection() { lock.lock(); connections += 1; lock.unlock() }

        func recordClientToServerPDU(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            // CapsuleCmd PDU has type 0x04 at byte 0; SQE starts at byte 8 (opcode at byte 8).
            if data.count >= 12, data[0] == 0x04 {
                observedCommandOpcodes.append(data[8])
            }
        }

        func interceptServerToClientPDU(_ data: Data) -> (intercepted: Bool, replacement: Data?, closeWire: Bool) {
            lock.lock(); defer { lock.unlock() }
            guard armed, let first = data.first else { return (false, nil, false) }
            switch mode {
            case .dropResponse(let expectedOpcode, let closeOnDrop):
                guard first == expectedOpcode else { return (false, nil, false) }
                armed = false
                interceptedCount += 1
                return (true, nil, closeOnDrop)
            case .replaceCapsuleRespStatus(let status):
                // Intercept the genuine CapsuleResp (0x05, 24-byte header+CQE [+ 4-byte HDGST]),
                // preserving original CQE CID/SQID/SQHead/DW0/DW1 and negotiated digest flags.
                guard first == 0x05, data.count >= 24,
                      let origCQE = try? CQE(bytes: data.subdata(in: 8..<24)) else {
                    return (false, nil, false)
                }
                armed = false
                interceptedCount += 1
                var patchedCQE = origCQE
                patchedCQE.statusField = status.field | (origCQE.statusField & 1)
                let hasHdgst = (data[1] & 0x01) != 0
                let hasDdgst = (data[1] & 0x02) != 0
                let serializer = NVMeTCPSerializer(digests: NVMeTCPDigests(header: hasHdgst, data: hasDdgst))
                let encoded = serializer.serialize(CapsuleRespPDU(cqe: patchedCQE.encoded).encode())
                return (true, encoded, false)
            }
        }

        func snapshot() -> (intercepted: Int, connections: Int, opcodes: [UInt8]) {
            lock.lock(); defer { lock.unlock() }
            return (interceptedCount, connections, observedCommandOpcodes)
        }
    }

    struct NVMeFaultTransport: ConnectionTransport {
        let base: any ConnectionTransport
        let control: NVMeFaultControl

        func send(_ data: Data) async throws {
            let decision = control.interceptServerToClientPDU(data)
            if decision.intercepted {
                if let replacement = decision.replacement {
                    try await base.send(replacement)
                    return
                }
                if decision.closeWire {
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

    @Test(arguments: ["write", "flush"], [true, false])
    func mutatingNVMeOperationsNeverReplayOnLostResponse(operation: String, closeOnDrop: Bool) async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 8192)
        let seed = Data(repeating: 0x31, count: 4096)
        _ = await disk.write(lba: 0, data: seed, fua: true)

        let control = NVMeFaultControl(mode: .dropResponse(opcode: 0x05, closeOnDrop: closeOnDrop))
        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskTimeout = .milliseconds(120)
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(1)
        policy.recoveryBackoffCap = .milliseconds(5)

        let before = operation == "flush" ? await disk.flushCount : await disk.fuaWrites
        let expected = operation == "flush" ? seed : Data(repeating: 0x6A, count: 4096)

        var config = MockNVMeConfig()
        config.subsystemNQN = "nqn.2026-11.test:no-mutation-replay"
        let subsystem = MockNVMeSubsystem(config: config, disk: disk)
        let controller = NVMeController(
            config: NVMeControllerConfig(host: NVMeHostIdentity(uuid: UUID()), subsystemNQN: config.subsystemNQN),
            policy: policy
        ) {
            control.nextConnection()
            let (client, server) = MemoryPipe.pair()
            let wire = NVMeFaultTransport(base: server, control: control)
            Task { await subsystem.serve(wire) }
            return client
        }

        try await controller.activate()
        let device = NVMeBlockDevice(controller: controller, nsid: 1, writeThrough: true)
        _ = try await device.readCapacity()

        control.arm()
        var caughtError: (any Error)?
        do {
            if operation == "flush" {
                try await device.flush()
            } else {
                try await device.write(offset: 0, data: expected)
            }
        } catch {
            caughtError = error
        }

        let errorDesc = String(describing: caughtError)
        #expect(caughtError != nil, "Expected uncertainWriteOutcome for NVMe \(operation) (closeOnDrop=\(closeOnDrop))")
        #expect(errorDesc.contains("uncertainWriteOutcome"), "Expected uncertainWriteOutcome, got \(errorDesc)")

        let after = operation == "flush" ? await disk.flushCount : await disk.fuaWrites
        #expect(after - before == 1, "NVMe \(operation) must commit exactly once, got \(after - before)")

        let readBack = try await device.read(offset: 0, length: 4096)
        #expect(readBack == expected, "Post-recovery readback must match committed data")

        let snap = control.snapshot()
        #expect(snap.intercepted == 1)
        #expect(snap.connections == 4)
        try await controller.logout()
        await subsystem.stop()
    }

    @Test(arguments: [true, false])
    func unknownNVMeOpcodeIsFailClosedAndReadAutomaticallyRetries(closeOnDrop: Bool) async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 8192)
        let expected = Data(repeating: 0x4E, count: 4096)
        _ = await disk.write(lba: 0, data: expected, fua: true)

        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskTimeout = .milliseconds(120)
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(1)
        policy.recoveryBackoffCap = .milliseconds(5)

        // 1. Unknown/vendor NVMe I/O opcode (0x80) must never replay on lost response / timeout:
        do {
            let control = NVMeFaultControl(mode: .dropResponse(opcode: 0x05, closeOnDrop: closeOnDrop))
            var config = MockNVMeConfig()
            config.subsystemNQN = "nqn.2026-11.test:unknown-opcode"
            let subsystem = MockNVMeSubsystem(config: config, disk: disk)
            let controller = NVMeController(
                config: NVMeControllerConfig(host: NVMeHostIdentity(uuid: UUID()), subsystemNQN: config.subsystemNQN),
                policy: policy
            ) {
                control.nextConnection()
                let (client, server) = MemoryPipe.pair()
                let wire = NVMeFaultTransport(base: server, control: control)
                Task { await subsystem.serve(wire) }
                return client
            }
            try await controller.activate()
            control.arm()

            var unknownSQE = SQE()
            unknownSQE.opcode = 0x80
            unknownSQE.nsid = 1
            unknownSQE.sgl = .transport(length: 0)

            var caught: (any Error)?
            do {
                _ = try await controller.execute(unknownSQE)
            } catch {
                caught = error
            }
            #expect(caught != nil)
            #expect(String(describing: caught).contains("uncertainWriteOutcome"))
            let snap = control.snapshot()
            #expect(snap.opcodes.filter { $0 == 0x80 }.count == 1)
            try await controller.logout()
            await subsystem.stop()
        }

        // 2. Safe NVMe Read (0x02) automatically retries and succeeds after lost final CapsuleResp (0x05)
        //    under both socket close (closeOnDrop=true) and genuine taskTimeout (closeOnDrop=false):
        do {
            let control = NVMeFaultControl(mode: .dropResponse(opcode: 0x05, closeOnDrop: closeOnDrop))
            var config = MockNVMeConfig()
            config.subsystemNQN = "nqn.2026-11.test:read-retry"
            let subsystem = MockNVMeSubsystem(config: config, disk: disk)
            let controller = NVMeController(
                config: NVMeControllerConfig(host: NVMeHostIdentity(uuid: UUID()), subsystemNQN: config.subsystemNQN),
                policy: policy
            ) {
                control.nextConnection()
                let (client, server) = MemoryPipe.pair()
                let wire = NVMeFaultTransport(base: server, control: control)
                Task { await subsystem.serve(wire) }
                return client
            }
            try await controller.activate()
            let device = NVMeBlockDevice(controller: controller, nsid: 1, writeThrough: true)
            _ = try await device.readCapacity()

            let t0 = ContinuousClock.now
            control.arm()
            let data = try await device.read(offset: 0, length: 4096)
            let elapsed = t0.duration(to: ContinuousClock.now)
            #expect(data == expected)
            if !closeOnDrop {
                // Confirm that closeOnDrop=false genuinely waited for policy.taskTimeout (120ms),
                // rather than failing immediately on a protocol error.
                #expect(elapsed >= .milliseconds(90))
            }
            let snap = control.snapshot()
            #expect(snap.intercepted == 1)
            #expect(snap.opcodes.filter { $0 == NVMeOpcode.NVM.read }.count == 2)
            try await controller.logout()
            await subsystem.stop()
        }
    }

    @Test func transientTransportErrorRespectsDNRAndNeverRetriesMutatingCommands() async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 8192)
        let expected = Data(repeating: 0x9B, count: 4096)
        _ = await disk.write(lba: 0, data: expected, fua: true)

        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskRetries = 2

        // Case 1: Read (0x02) with transientTransportError (sct=0, sc=0x22) and DNR=false retries in-place and succeeds.
        do {
            let statusDNR0 = NVMeStatus(sct: 0, sc: 0x22, dnr: false)
            let control = NVMeFaultControl(mode: .replaceCapsuleRespStatus(status: statusDNR0))
            let subsystem = MockNVMeSubsystem(config: MockNVMeConfig(), disk: disk)
            let controller = NVMeController(
                config: NVMeControllerConfig(host: testHost, subsystemNQN: MockNVMeConfig().subsystemNQN),
                policy: policy
            ) {
                control.nextConnection()
                let (client, server) = MemoryPipe.pair()
                Task { await subsystem.serve(NVMeFaultTransport(base: server, control: control)) }
                return client
            }
            try await controller.activate()
            let device = NVMeBlockDevice(controller: controller, nsid: 1)
            _ = try await device.readCapacity()

            control.arm()
            let readBack = try await device.read(offset: 0, length: 4096)
            #expect(readBack == expected)
            #expect(await controller.recoveryCount == 0, "transientTransportError with DNR=0 must retry in-place without tearing down the queue")
            let snap = control.snapshot()
            #expect(snap.intercepted == 1)
            #expect(snap.connections == 2)
            #expect(snap.opcodes.filter { $0 == NVMeOpcode.NVM.read }.count == 2)
            try await controller.logout()
            await subsystem.stop()
        }

        // Case 2: Read (0x02) with transientTransportError (sct=0, sc=0x22) and DNR=true MUST NOT retry.
        do {
            let statusDNR1 = NVMeStatus(sct: 0, sc: 0x22, dnr: true)
            let control = NVMeFaultControl(mode: .replaceCapsuleRespStatus(status: statusDNR1))
            let subsystem = MockNVMeSubsystem(config: MockNVMeConfig(), disk: disk)
            let controller = NVMeController(
                config: NVMeControllerConfig(host: testHost, subsystemNQN: MockNVMeConfig().subsystemNQN),
                policy: policy
            ) {
                control.nextConnection()
                let (client, server) = MemoryPipe.pair()
                Task { await subsystem.serve(NVMeFaultTransport(base: server, control: control)) }
                return client
            }
            try await controller.activate()
            let device = NVMeBlockDevice(controller: controller, nsid: 1)
            _ = try await device.readCapacity()

            control.arm()
            await #expect(throws: NVMeBlockDeviceError.nvmeStatus(sct: 0, sc: 0x22, opcode: NVMeOpcode.NVM.read)) {
                _ = try await device.read(offset: 0, length: 4096)
            }
            #expect(await controller.recoveryCount == 0)
            let snap = control.snapshot()
            #expect(snap.intercepted == 1)
            #expect(snap.connections == 2)
            #expect(snap.opcodes.filter { $0 == NVMeOpcode.NVM.read }.count == 1, "DNR=1 must forbid retry even for Read")
            try await controller.logout()
            await subsystem.stop()
        }

        // Case 3: Write (0x01) with transientTransportError (sct=0, sc=0x22) and DNR=false MUST NOT retry.
        do {
            let statusDNR0 = NVMeStatus(sct: 0, sc: 0x22, dnr: false)
            let control = NVMeFaultControl(mode: .replaceCapsuleRespStatus(status: statusDNR0))
            let subsystem = MockNVMeSubsystem(config: MockNVMeConfig(), disk: disk)
            let controller = NVMeController(
                config: NVMeControllerConfig(host: testHost, subsystemNQN: MockNVMeConfig().subsystemNQN),
                policy: policy
            ) {
                control.nextConnection()
                let (client, server) = MemoryPipe.pair()
                Task { await subsystem.serve(NVMeFaultTransport(base: server, control: control)) }
                return client
            }
            try await controller.activate()
            let device = NVMeBlockDevice(controller: controller, nsid: 1, writeThrough: true)
            _ = try await device.readCapacity()

            let beforeWrites = await disk.fuaWrites
            let writePattern = Data(repeating: 0xAA, count: 4096)
            control.arm()
            await #expect(throws: NVMeBlockDeviceError.nvmeStatus(sct: 0, sc: 0x22, opcode: NVMeOpcode.NVM.write)) {
                try await device.write(offset: 0, data: writePattern)
            }
            let afterWrites = await disk.fuaWrites
            #expect(afterWrites - beforeWrites == 1, "Mutating Write must not retry on transientTransportError")
            #expect(try await device.read(offset: 0, length: 4096) == writePattern)
            #expect(await controller.recoveryCount == 0)
            let snap = control.snapshot()
            #expect(snap.intercepted == 1)
            #expect(snap.connections == 2)
            #expect(snap.opcodes.filter { $0 == NVMeOpcode.NVM.write }.count == 1)
            try await controller.logout()
            await subsystem.stop()
        }
    }
}
