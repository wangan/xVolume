import Foundation
import os
import XVolumeCore

/// Who we are and what we are attaching to.
public struct NVMeControllerConfig: Sendable {
    public var host: NVMeHostIdentity
    public var subsystemNQN: String
    /// Offer header and data digests in ICReq; the controller picks.
    public var requestDigests = true
    /// I/O queue depth to ask for, clamped to CAP.MQES.
    public var ioQueueEntries: UInt16 = 128
    public var adminQueueEntries: UInt16 = 32
    /// KATO for the admin Connect, in ms. nil derives twice the keepalive
    /// interval from the session policy (0, i.e. no timer, when the policy
    /// runs no keepalive).
    public var keepAliveMS: UInt32?

    public init(host: NVMeHostIdentity, subsystemNQN: String) {
        self.host = host
        self.subsystemNQN = subsystemNQN
    }
}

/// One NVMe-oF controller: an admin queue and one I/O queue, each its own
/// TCP connection, brought up together and torn down together. Owns
/// keepalive and recovery the way `ISCSISession` does: any loss of either
/// queue destroys the pair, and the next command rebuilds a fresh one.
public actor NVMeController {
    public typealias TransportFactory = @Sendable () async throws -> any ConnectionTransport

    private enum QueueKind { case admin, io }

    /// The largest inbound I/O PDU: nvmet answers a read with a single
    /// C2HData for the whole transfer, so this bounds the transfer size.
    static let ioPDULimit = (1 << 20) + 4096
    static let adminPDULimit = 64 << 10
    /// The largest single Read a block device may issue: what fits in one
    /// inbound PDU with room for the header and digests.
    public static let maxIOTransferBytes = ioPDULimit - 4096

    private let makeTransport: TransportFactory
    private let config: NVMeControllerConfig
    private let policy: SessionPolicy

    private var admin: NVMeQueue?
    private var io: NVMeQueue?
    private var controllerID: UInt16 = 0
    private var capabilities: ControllerCapabilities?
    public private(set) var identity: IdentifyController?
    public private(set) var digests = NVMeTCPDigests()
    private var keepaliveTask: Task<Void, Never>?
    private var activateTask: Task<Void, any Error>?
    private var activateTaskID: UInt64 = 0
    private var recoveryTask: Task<Void, any Error>?
    private var recoveryTaskID: UInt64 = 0
    private var loggedOut = false
    /// Latched when recovery gives up: the controller is dead until an
    /// explicit `activate()`. Without it every later command re-ran the whole
    /// recovery budget (5 attempts × the connect timeout), so a caller behind
    /// a dead target waited a full cycle only to fail — and the daemon's
    /// periodic flush tick re-triggered it forever. The iSCSI `ISCSISession`
    /// twin carries the same latch.
    private var recoveryFailed: SessionError?
    /// Diagnostics for tests and status reporting.
    public private(set) var recoveryCount = 0
    /// Monotonically increasing generation counter, incremented each time the
    /// admin + I/O queue pair is established so late completions from a
    /// superseded connection pair can be isolated and rejected.
    public private(set) var connectionGeneration: UInt64 = 0
    /// Lock-protected hot-path mirror of active queues and immutable-between-
    /// reconnects metadata so steady-state `execute(_:)` and `NVMeBlockDevice`
    /// avoid actor hops to `NVMeController` on every I/O command.
    private struct FastState: Sendable {
        var admin: NVMeQueue? = nil
        var io: NVMeQueue? = nil
        var generation: UInt64 = 0
        var loggedOut: Bool = false
        var recoveryFailed: SessionError? = nil
        var maxTransferBytes: Int? = nil
    }
    private let fastState = OSAllocatedUnfairLock<FastState>(initialState: FastState())
    /// The last `logout()` saw CSTS.SHST report the shutdown complete.
    public private(set) var shutdownAcknowledged = false
    private var onEvent: (@Sendable (SessionEvent) -> Void)?

    public nonisolated var connectionGenerationSnapshot: UInt64 {
        fastState.withLock { $0.generation }
    }

    package nonisolated var maxTransferBytesSnapshot: Int? {
        fastState.withLock { $0.maxTransferBytes }
    }

    public init(config: NVMeControllerConfig, policy: SessionPolicy = SessionPolicy(),
                transportFactory: @escaping TransportFactory) {
        self.config = config
        self.policy = policy
        self.makeTransport = transportFactory
    }

    public func setEventHandler(_ handler: @escaping @Sendable (SessionEvent) -> Void) {
        onEvent = handler
    }

    public func clearEventHandler() {
        onEvent = nil
    }

    public var subsystemNQN: String { config.subsystemNQN }

    /// VWC from Identify Controller: whether FUA and Flush mean anything.
    public var volatileWriteCachePresent: Bool? { identity?.volatileWriteCachePresent }

    /// SQ entries the live I/O queue was connected with; nil when down.
    public var ioQueueEntries: UInt16? { io?.entries }

    /// MDTS in bytes; nil when the controller sets no limit.
    public var maxTransferBytes: Int? {
        guard let identity, let capabilities else { return nil }
        return identity.maxTransferBytes(pageBytes: capabilities.minPageBytes)
    }

    var keepAliveMS: UInt32 {
        if let explicit = config.keepAliveMS { return explicit }
        guard let interval = policy.nopInterval else { return 0 }
        return UInt32(clamping: Self.milliseconds(interval) * 2)
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Lifecycle

    public func activate() async throws {
        recoveryFailed = nil
        fastState.withLock { $0.recoveryFailed = nil }
        if let existing = activateTask {
            try await existing.value
            return
        }
        guard io == nil else { return }
        loggedOut = false
        fastState.withLock { $0.loggedOut = false }
        activateTaskID &+= 1
        let myID = activateTaskID
        let task = Task {
            try await self.establish()
        }
        activateTask = task
        defer {
            if activateTaskID == myID { activateTask = nil }
        }
        try await task.value
    }

    public func logout() async throws {
        loggedOut = true
        fastState.withLock { $0.loggedOut = true }
        onEvent = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryTaskID &+= 1
        activateTask?.cancel()
        activateTask = nil
        activateTaskID &+= 1
        keepaliveTask?.cancel()
        keepaliveTask = nil
        // Best effort: a normal shutdown notification (CC.SHN = 01b), then
        // wait for CSTS.SHST to report it complete, so a controller with a
        // volatile cache gets its chance to flush. nvmet frees the
        // controller when the admin connection closes anyway.
        shutdownAcknowledged = false
        if let admin {
            shutdownAcknowledged = (try? await withDeadline(.seconds(2)) {
                _ = try await admin.submitChecked(NVMeCommands.propertySet(
                    commandID: 0, offset: NVMeProperty.cc,
                    value: NVMeCommands.controllerConfigurationEnable | NVMeCommands.shutdownNormal))
                while true {
                    let raw = try await admin.submitChecked(
                        NVMeCommands.propertyGet(commandID: 0, offset: NVMeProperty.csts, wide: false)).cqe.dw0
                    if ControllerStatus(raw: raw).shutdownComplete { return true }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }) ?? false
        }
        await dropQueues()
    }

    // MARK: - Command execution

    /// Whether an NVMe command is a read-only / non-mutating operation that is
    /// safe to automatically re-issue after a transport drop, timeout, or
    /// non-DNR transient transport error.
    ///
    /// Mutating commands (NVM Write, Flush, Dataset Management / Deallocate,
    /// Admin Set Features, Fabrics Property Set, etc.) and any unknown opcodes
    /// return `false` (fail-closed) so uncertain mutations are never replayed.
    private static func isSafeToRetryAfterDispatch(kind: QueueKind, sqe: SQE, data: Data) -> Bool {
        guard data.isEmpty else { return false }
        switch kind {
        case .io:
            switch sqe.opcode {
            case NVMeOpcode.NVM.read: // 0x02
                return true
            default:
                // NVMe Write (0x01), Flush (0x00), Dataset Management / Deallocate (0x09),
                // Write Zeroes (0x08), and any unknown NVM opcode are never auto-retried.
                return false
            }
        case .admin:
            switch sqe.opcode {
            case NVMeOpcode.Admin.getLogPage,   // 0x02
                 NVMeOpcode.Admin.identify,     // 0x06
                 NVMeOpcode.Admin.getFeatures,  // 0x0A
                 NVMeOpcode.Admin.keepAlive:    // 0x18
                return true
            case NVMeOpcode.Admin.fabrics:      // 0x7F
                return sqe.fabricsType == FabricsCommandType.propertyGet // 0x04
            default:
                // setFeatures (0x09), fabrics propertySet (0x00) / connect (0x01),
                // and any unknown admin opcode are never auto-retried.
                return false
            }
        }
    }

    /// Run an I/O command to a successful completion. Read-only commands
    /// transparently rebuild the controller and retry on connection loss or
    /// timeout, and retry in place on a non-DNR Transient Transport Error (a
    /// data digest failure, which costs the command and not the connection).
    /// Mutating commands (Write, Flush, and any unknown opcode) are never
    /// automatically replayed after dispatch.
    public nonisolated func execute(_ sqe: SQE, data: Data = Data(), expectedRead: Int = 0) async throws -> NVMeCompletion {
        try await execute(on: .io, sqe, data: data, expectedRead: expectedRead)
    }

    /// Zero-SQE-allocation block I/O hot path for NVM Read, Write, and Flush,
    /// preserving identical generation isolation, retry, DNR, and
    /// `uncertainWriteOutcome` semantics as `execute(_:data:expectedRead:)`.
    package nonisolated func executeBlockIO(
        opcode: UInt8,
        nsid: UInt32,
        slba: UInt64,
        blocks: UInt32,
        fua: Bool,
        data: Data = Data(),
        expectedRead: Int = 0
    ) async throws -> NVMeCompletion {
        let canRetryAfterDispatch = data.isEmpty && opcode == NVMeOpcode.NVM.read
        var attempt = 0
        while true {
            let (queue, attemptGeneration) = try await acquireQueueFast(.io)
            do {
                let completion = try await queue.submitBlockIO(
                    opcode: opcode,
                    nsid: nsid,
                    slba: slba,
                    blocks: blocks,
                    fua: fua,
                    data: data,
                    expectedRead: expectedRead,
                    timeout: policy.taskTimeout
                )
                let currentGen = fastState.withLock { $0.generation }
                guard currentGen == attemptGeneration else {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: attemptGeneration,
                        actual: currentGen
                    )
                }
                let status = completion.cqe.status
                guard status.isSuccess else {
                    if status.sct == NVMeQueue.transientTransportError.sct,
                       status.sc == NVMeQueue.transientTransportError.sc {
                        try Task.checkCancellation()
                        let isLoggedOut = fastState.withLock { $0.loggedOut }
                        guard canRetryAfterDispatch, !status.dnr, !isLoggedOut, attempt < policy.taskRetries else {
                            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: opcode)
                        }
                        attempt += 1
                        continue
                    }
                    throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: opcode)
                }
                return completion
            } catch let error as NVMeConnectionError {
                try Task.checkCancellation()
                if case .protocolError = error, policy.taskRetries == 0 {
                    throw error
                }
                let isLoggedOut = fastState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: error, failedGeneration: attemptGeneration)
                    } else {
                        await dropQueues(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: opcode,
                        reason: "connection lost before completion delivery (\(error)); mutating NVMe command not replayed"
                    )
                }
                guard !isLoggedOut, attempt < policy.taskRetries else { throw error }
                attempt += 1
                try await recover(after: error, failedGeneration: attemptGeneration)
            } catch is DeadlineError {
                try Task.checkCancellation()
                let isLoggedOut = fastState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: nil, failedGeneration: attemptGeneration)
                    } else {
                        await dropQueues(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: opcode,
                        reason: "command timed out before completion delivery; mutating NVMe command not replayed"
                    )
                }
                guard !isLoggedOut, attempt < policy.taskRetries else {
                    await dropQueues(ifGeneration: attemptGeneration)
                    throw SessionError.taskTimedOut
                }
                attempt += 1
                try await recover(after: nil, failedGeneration: attemptGeneration)
            }
        }
    }

    /// The same for admin commands.
    public nonisolated func executeAdmin(_ sqe: SQE, expectedRead: Int = 0) async throws -> NVMeCompletion {
        try await execute(on: .admin, sqe, data: Data(), expectedRead: expectedRead)
    }

    private nonisolated func acquireQueueFast(_ kind: QueueKind) async throws -> (queue: NVMeQueue, generation: UInt64) {
        let fast: Result<(NVMeQueue, UInt64)?, any Error> = fastState.withLock { s in
            if s.loggedOut { return .failure(SessionError.loggedOut) }
            if let fail = s.recoveryFailed { return .failure(fail) }
            if let q = (kind == .admin ? s.admin : s.io) {
                return .success((q, s.generation))
            }
            return .success(nil)
        }
        if let hit = try fast.get() {
            return hit
        }
        return try await ensureActiveWithGeneration(kind)
    }

    private nonisolated func execute(on kind: QueueKind, _ sqe: SQE, data: Data, expectedRead: Int) async throws -> NVMeCompletion {
        let canRetryAfterDispatch = Self.isSafeToRetryAfterDispatch(kind: kind, sqe: sqe, data: data)
        var attempt = 0
        while true {
            let (queue, attemptGeneration) = try await acquireQueueFast(kind)
            do {
                let completion = try await queue.submit(
                    sqe,
                    data: data,
                    expectedRead: expectedRead,
                    timeout: policy.taskTimeout
                )
                let currentGen = fastState.withLock { $0.generation }
                guard currentGen == attemptGeneration else {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: attemptGeneration,
                        actual: currentGen
                    )
                }
                let status = completion.cqe.status
                guard status.isSuccess else {
                    if status.sct == NVMeQueue.transientTransportError.sct,
                       status.sc == NVMeQueue.transientTransportError.sc {
                        try Task.checkCancellation()
                        // Respect DNR (Do Not Retry, bit 14) and never auto-retry
                        // mutating commands on a transient transport status.
                        let isLoggedOut = fastState.withLock { $0.loggedOut }
                        guard canRetryAfterDispatch, !status.dnr, !isLoggedOut, attempt < policy.taskRetries else {
                            throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: sqe.opcode)
                        }
                        attempt += 1
                        continue
                    }
                    throw NVMeBlockDeviceError.nvmeStatus(sct: status.sct, sc: status.sc, opcode: sqe.opcode)
                }
                return completion
            } catch let error as NVMeConnectionError {
                try Task.checkCancellation()
                if case .protocolError = error, policy.taskRetries == 0 {
                    throw error
                }
                let isLoggedOut = fastState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: error, failedGeneration: attemptGeneration)
                    } else {
                        await dropQueues(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: sqe.opcode,
                        reason: "connection lost before completion delivery (\(error)); mutating NVMe command not replayed"
                    )
                }
                guard !isLoggedOut, attempt < policy.taskRetries else { throw error }
                attempt += 1
                try await recover(after: error, failedGeneration: attemptGeneration)
            } catch is DeadlineError {
                try Task.checkCancellation()
                let isLoggedOut = fastState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: nil, failedGeneration: attemptGeneration)
                    } else {
                        await dropQueues(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: sqe.opcode,
                        reason: "command timed out before completion delivery; mutating NVMe command not replayed"
                    )
                }
                // No usable Abort on NVMe-oF: drop the pair rather than let a
                // wedge be inherited, and rebuild on the next attempt.
                guard !isLoggedOut, attempt < policy.taskRetries else {
                    await dropQueues(ifGeneration: attemptGeneration)
                    throw SessionError.taskTimedOut
                }
                attempt += 1
                try await recover(after: nil, failedGeneration: attemptGeneration)
            }
        }
    }

    /// Identify Active Namespace ID list.
    public func activeNamespaces() async throws -> [UInt32] {
        let completion = try await executeAdmin(
            NVMeCommands.identify(commandID: 0, cns: IdentifyCNS.activeNamespaces, nsid: 0),
            expectedRead: IdentifyNamespace.size)
        return ActiveNamespaceList.parse(completion.data)
    }

    /// Identify Namespace, reduced to the geometry a block device needs.
    public func identifyNamespace(_ nsid: UInt32) async throws -> (blockSize: Int, blockCount: UInt64) {
        let completion = try await executeAdmin(
            NVMeCommands.identify(commandID: 0, cns: IdentifyCNS.namespace, nsid: nsid),
            expectedRead: IdentifyNamespace.size)
        return try IdentifyNamespace.geometry(from: completion.data)
    }

    /// Label/value pairs for the Sessions pane, the `OperationalParameters.
    /// displayPairs` twin.
    public var displayPairs: [String: String] {
        var out: [String: String] = [
            "HeaderDigest": digests.header ? "CRC32C" : "None",
            "DataDigest": digests.data ? "CRC32C" : "None",
            "KATO": "\(keepAliveMS) ms",
            "CNTLID": String(controllerID),
        ]
        if let identity {
            out["Model"] = identity.model
            out["Serial"] = identity.serial
            out["Firmware"] = identity.firmware
            out["VWC"] = identity.volatileWriteCachePresent ? "present" : "absent"
            out["MDTS"] = maxTransferBytes.map { "\($0) bytes" } ?? "unlimited"
            out["IOCCSZ"] = "\(identity.inCapsuleDataBytes) bytes in-capsule"
            out["MAXCMD"] = String(identity.maxOutstandingCommands)
        }
        if let capabilities {
            out["MQES"] = String(capabilities.maxQueueEntries)
        }
        if let io {
            out["IOQueueEntries"] = String(io.entries)
        }
        return out
    }

    // MARK: - Bring-up

    private func ensureActiveWithGeneration(_ kind: QueueKind) async throws -> (queue: NVMeQueue, generation: UInt64) {
        if loggedOut { throw SessionError.loggedOut }
        if let recoveryFailed { throw recoveryFailed }
        if let queue = (kind == .admin ? admin : io) { return (queue, connectionGeneration) }
        let missingGeneration = connectionGeneration
        try await recover(after: nil, failedGeneration: missingGeneration)
        if loggedOut { throw SessionError.loggedOut }
        guard let queue = (kind == .admin ? admin : io) else { throw SessionError.notActive }
        return (queue, connectionGeneration)
    }

    /// Admin queue up and the controller enabled — shared with discovery,
    /// which stops here.
    ///
    /// Nothing on a queue has an answer timeout of its own, so bring-up runs
    /// in bounded steps: the IC exchange through CC.EN within `timeout`
    /// (`SessionPolicy.loginTimeout`), then the CSTS.RDY wait within CAP.TO,
    /// which the controller states and can legitimately exceed the login
    /// timeout. A step that runs out closes the queue — the only thing that
    /// ends its parked read — and throws `DeadlineError.timedOut`.
    static func bringUpAdminQueue(
        _ queue: NVMeQueue, host: NVMeHostIdentity, subsystemNQN: String, keepAliveMS: UInt32,
        timeout: Duration? = SessionPolicy().loginTimeout
    ) async throws -> (controllerID: UInt16, capabilities: ControllerCapabilities) {
        let (controllerID, cap) = try await withDeadline(timeout, onTimeout: { await queue.close() }) {
            let (controllerID, authRequired) = try await queue.connect(
                host: host, subsystemNQN: subsystemNQN, controllerID: 0xFFFF, keepAliveMS: keepAliveMS)
            if authRequired {
                // Surfaced as the status the spec assigns it, so the error text
                // can say what to switch off on the NAS.
                throw NVMeBlockDeviceError.nvmeStatus(sct: 1, sc: 0x91, opcode: NVMeOpcode.Admin.fabrics)
            }
            let cap = ControllerCapabilities(raw: try await queue.submitChecked(
                NVMeCommands.propertyGet(commandID: 0, offset: NVMeProperty.cap, wide: true)).cqe.result64)
            guard cap.supportsNVMCommandSet else {
                throw NVMeConnectionError.protocolError("controller does not support the NVM command set")
            }
            _ = try await queue.submitChecked(NVMeCommands.propertySet(
                commandID: 0, offset: NVMeProperty.cc, value: NVMeCommands.controllerConfigurationEnable))
            return (controllerID, cap)
        }
        // CSTS.RDY follows CC.EN within CAP.TO; CFS means it never will.
        try await withDeadline(.milliseconds(max(cap.readyTimeoutMS, 500))) {
            while true {
                let raw = try await queue.submitChecked(
                    NVMeCommands.propertyGet(commandID: 0, offset: NVMeProperty.csts, wide: false)).cqe.dw0
                let csts = ControllerStatus(raw: raw)
                if csts.fatal { throw BlockDeviceError.notReady }
                if csts.ready { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        return (controllerID, cap)
    }

    private func establish() async throws {
        if loggedOut { throw SessionError.loggedOut }
        let adminQueue = NVMeQueue(
            transport: try await makeTransport(), queueID: 0, entries: config.adminQueueEntries,
            requestDigests: config.requestDigests, maxPDUBytes: Self.adminPDULimit)
        do {
            let (cntlid, cap) = try await Self.bringUpAdminQueue(
                adminQueue, host: config.host, subsystemNQN: config.subsystemNQN, keepAliveMS: keepAliveMS,
                timeout: policy.loginTimeout)
            if loggedOut { throw SessionError.loggedOut }
            controllerID = cntlid
            capabilities = cap
            digests = await adminQueue.digests

            let id = try await withDeadline(policy.loginTimeout, onTimeout: { await adminQueue.close() }) {
                let id = try IdentifyController(data: try await adminQueue.submitChecked(
                    NVMeCommands.identify(commandID: 0, cns: IdentifyCNS.controller),
                    expectedRead: IdentifyController.size).data)
                // One I/O submission queue and one completion queue (0's based).
                _ = try await adminQueue.submitChecked(NVMeCommands.setFeatures(
                    commandID: 0, featureID: NVMeFeature.numberOfQueues, dword11: 0))
                return id
            }
            if loggedOut { throw SessionError.loggedOut }
            identity = id

            // Never deeper than CAP.MQES allows, nor than MAXCMD says the
            // controller will process per queue (0 = unstated).
            var entries = UInt16(clamping: min(Int(config.ioQueueEntries), cap.maxQueueEntries))
            if id.maxOutstandingCommands > 0 {
                entries = min(entries, UInt16(clamping: id.maxOutstandingCommands))
            }
            let ioQueue = NVMeQueue(
                transport: try await makeTransport(), queueID: 1, entries: max(entries, 2),
                requestDigests: config.requestDigests, maxPDUBytes: Self.ioPDULimit)
            do {
                let host = config.host, subsystemNQN = config.subsystemNQN
                _ = try await withDeadline(policy.loginTimeout, onTimeout: { await ioQueue.close() }) {
                    try await ioQueue.connect(host: host, subsystemNQN: subsystemNQN,
                                              controllerID: cntlid, keepAliveMS: 0)
                }
                // In-capsule data is addressed from ICDOFF, which this
                // initiator only supports at 0 (nvmet's value); anything
                // else means every write is solicited instead.
                await ioQueue.setInCapsuleLimit(id.inCapsuleDataOffsetBytes == 0 ? id.inCapsuleDataBytes : 0)
                if loggedOut { throw SessionError.loggedOut }
                if Task.isCancelled { throw CancellationError() }
            } catch {
                await ioQueue.close()
                throw error
            }
            admin = adminQueue
            io = ioQueue
            connectionGeneration &+= 1
            let newGen = connectionGeneration
            let newMaxTransfer = id.maxTransferBytes(pageBytes: cap.minPageBytes)
            fastState.withLock { s in
                s.admin = adminQueue
                s.io = ioQueue
                s.generation = newGen
                s.maxTransferBytes = newMaxTransfer
            }
            startKeepalive(on: adminQueue)
            watchForClose(of: adminQueue)
            watchForClose(of: ioQueue)
        } catch {
            await adminQueue.close()
            throw error
        }
    }

    /// Tear both queues down without rebuilding. The next `ensureActive`
    /// starts fresh, so a wedge is not inherited by whoever comes next.
    /// When `expectedGeneration` is supplied, a newer already-recovered queue
    /// pair is never torn down by a stale caller.
    private func dropQueues(ifGeneration expectedGeneration: UInt64? = nil) async {
        if let expected = expectedGeneration, connectionGeneration != expected { return }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        let oldAdmin = admin
        let oldIO = io
        admin = nil
        io = nil
        fastState.withLock { s in
            s.admin = nil
            s.io = nil
        }
        await oldIO?.close()
        await oldAdmin?.close()
    }

    /// Recovery: tear the pair down, back off, bring a fresh pair up.
    /// Coalesces concurrent callers onto a single recovery task and ignores
    /// stale-generation requests after a newer healthy queue pair is live.
    private func recover(after error: NVMeConnectionError?, failedGeneration: UInt64) async throws {
        if loggedOut { throw SessionError.loggedOut }
        if let recoveryFailed { throw recoveryFailed }
        if let existing = recoveryTask {
            try await existing.value
            return
        }
        // If another caller already recovered past `failedGeneration` and both
        // queues are active, do NOT tear down the healthy new controller.
        if failedGeneration != connectionGeneration, admin != nil, io != nil {
            return
        }
        // `recoveryTask` MUST be assigned before the first suspension point.
        // Actor isolation does not span an `await`: with the teardown out here,
        // a second caller reaching the guard while this one was inside
        // `dropQueues()` also saw nil, and both rebuilt the controller —
        // double-counting the recovery and tearing down a pair the other was
        // bringing up. Everything that suspends therefore lives inside the
        // task, which is published synchronously below.
        // Observed in production 2026-09-02; see docs/resilience.md.
        recoveryTaskID &+= 1
        let myID = recoveryTaskID
        let task = Task { [policy] in
            if self.loggedOut { throw SessionError.loggedOut }
            self.onEvent?(.connectionLost(reason: error.map { "\($0)" } ?? "no active controller"))
            await self.dropQueues(ifGeneration: failedGeneration)

            var lastError = error.map { "\($0)" } ?? "initial"
            for attempt in 0 ..< policy.maxRecoveryAttempts {
                try Task.checkCancellation()
                if self.loggedOut { throw SessionError.loggedOut }
                self.onEvent?(.recoveryAttempt(number: attempt + 1, of: policy.maxRecoveryAttempts))
                if attempt > 0 || error != nil {
                    try await Task.sleep(for: Self.recoveryDelay(attempt: attempt, policy: policy))
                }
                try Task.checkCancellation()
                if self.loggedOut { throw SessionError.loggedOut }
                do {
                    try await self.establishForRecovery()
                    self.onEvent?(.recovered(totalRecoveries: self.recoveryCount))
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch SessionError.loggedOut {
                    throw SessionError.loggedOut
                } catch {
                    lastError = "\(error)"
                }
            }
            self.onEvent?(.recoveryExhausted(lastError: lastError))
            throw SessionError.recoveryExhausted(lastError: lastError)
        }
        recoveryTask = task
        defer {
            if recoveryTaskID == myID { recoveryTask = nil }
        }
        do {
            try await task.value
        } catch let failure as SessionError {
            if case .recoveryExhausted = failure {
                recoveryFailed = failure
                fastState.withLock { $0.recoveryFailed = failure }
            }
            throw failure
        }
    }

    /// Plain exponential backoff; NVMe-oF has no DefaultTime2Wait to honour.
    static func recoveryDelay(attempt: Int, policy: SessionPolicy) -> Duration {
        let factor = 1 << min(attempt, 8)
        return min(policy.recoveryBackoffBase * factor, policy.recoveryBackoffCap)
    }

    private func establishForRecovery() async throws {
        try await establish()
        recoveryCount += 1
    }

    private func startKeepalive(on queue: NVMeQueue) {
        guard let interval = policy.nopInterval else { return }
        keepaliveTask = Task { [policy] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                do {
                    try await withDeadline(policy.nopTimeout) {
                        _ = try await queue.submitChecked(NVMeCommands.keepAlive(commandID: 0))
                    }
                } catch {
                    // Dead peer: kill the queue; execute() paths recover.
                    await queue.close()
                    return
                }
            }
        }
    }

    private func watchForClose(of queue: NVMeQueue) {
        Task { [weak self] in
            _ = await queue.waitClosed()
            await self?.noteClosed(queue)
        }
    }

    /// Either queue closing ends the controller: nvmet frees it when the
    /// admin connection goes, and an I/O queue cannot outlive its admin
    /// queue's identity in any way this initiator wants to reason about.
    private func noteClosed(_ closed: NVMeQueue) async {
        guard closed === admin || closed === io else { return }
        await dropQueues()
    }
}
