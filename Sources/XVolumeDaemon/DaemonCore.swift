import Foundation
import XVolumeCore
import NVMeKit
import iSCSIKit
import os

/// Low-overhead runtime state shared between `DaemonCore` and `DirectSessionContext`
/// so native DriverKit `DextBridge` I/O can inspect FUA policy, generation counters,
/// and trace sequence numbers without hopping onto `DaemonCore` or `BlockStorageEngine`.
final class DirectSessionRuntimeState: Sendable {
    struct Values: Sendable {
        var forceWriteThrough: Bool
        var maxCoalesceBytes: Int
        var transferLimitsProbed: Bool
        var closed: Bool = false
        var writeGeneration: UInt64 = 0
        var flushedGeneration: UInt64 = 0
        var nextTraceSequence: UInt64 = 0
        var frontend: VolumeStorageBackend? = nil
        var barrierManagedWriteCache: Bool = false
        var recoveryCount: Int = 0
        var linkState: SessionLinkState = .connected
        var inFlight: Int = 0
        var peakInFlight: Int = 0
        var slowOperations: Int = 0
        var longestOperation: Duration = .zero
        var trackWriteDirtiness: Bool = false
    }

    private let state: OSAllocatedUnfairLock<Values>

    init(
        forceWriteThrough: Bool,
        maxCoalesceBytes: Int,
        transferLimitsProbed: Bool = false,
        frontend: VolumeStorageBackend? = nil,
        trackWriteDirtiness: Bool = false
    ) {
        self.state = OSAllocatedUnfairLock(initialState: Values(
            forceWriteThrough: forceWriteThrough,
            maxCoalesceBytes: max(512, maxCoalesceBytes),
            transferLimitsProbed: transferLimitsProbed,
            frontend: frontend,
            trackWriteDirtiness: trackWriteDirtiness
        ))
    }

    func snapshot() -> Values {
        state.withLock { $0 }
    }

    func setBarrierManagedWriteCache(_ enabled: Bool) {
        state.withLock { s in
            s.barrierManagedWriteCache = enabled
            if enabled { s.trackWriteDirtiness = false }
        }
    }

    func recordSessionEvent(_ event: SessionEvent) {
        state.withLock { s in
            switch event {
            case .connectionLost, .recoveryAttempt:
                s.linkState = .recovering
            case .recovered(let total):
                s.recoveryCount = max(s.recoveryCount, total)
                s.linkState = .connected
            case .recoveryExhausted:
                s.linkState = .degraded
            }
        }
    }

    var forceWriteThrough: Bool {
        state.withLock { $0.forceWriteThrough }
    }

    var maxCoalesceBytes: Int {
        state.withLock { $0.maxCoalesceBytes }
    }

    var transferLimitsProbed: Bool {
        state.withLock { $0.transferLimitsProbed }
    }

    func updateTransferLimits(maxCoalesceBytes: Int) {
        state.withLock { s in
            s.maxCoalesceBytes = max(512, min(s.maxCoalesceBytes, maxCoalesceBytes))
            s.transferLimitsProbed = true
        }
    }

    var isClosed: Bool {
        state.withLock { $0.closed }
    }

    func markClosed() {
        state.withLock { $0.closed = true }
    }

    func setForceWriteThrough(_ enabled: Bool) {
        state.withLock { $0.forceWriteThrough = enabled }
    }

    func bumpWriteGeneration() {
        state.withLock { $0.writeGeneration &+= 1 }
    }

    func dirtyWriteGoal() -> UInt64? {
        state.withLock { s in
            s.writeGeneration > s.flushedGeneration ? s.writeGeneration : nil
        }
    }

    func markFlushed(upTo goal: UInt64) {
        state.withLock { s in
            if s.flushedGeneration < goal {
                s.flushedGeneration = goal
            }
        }
    }

    func allocateTraceSequences(count: Int) -> UInt64 {
        let step = UInt64(max(1, count))
        return state.withLock { s in
            let first = s.nextTraceSequence &+ 1
            s.nextTraceSequence &+= step
            return first
        }
    }

    func readStartState() -> (closed: Bool, maxCoalesceBytes: Int) {
        state.withLock { ($0.closed, $0.maxCoalesceBytes) }
    }

    func writeStartState() -> (closed: Bool, forceWriteThrough: Bool, maxCoalesceBytes: Int) {
        state.withLock { ($0.closed, $0.forceWriteThrough, $0.maxCoalesceBytes) }
    }

    func recordWriteCompletedAndAllocateTraceSequences(count: Int) -> UInt64 {
        state.withLock { s in
            s.writeGeneration &+= 1
            guard count > 0 else { return 0 }
            let first = s.nextTraceSequence &+ 1
            s.nextTraceSequence &+= UInt64(count)
            return first
        }
    }

    func beginTimedOperation() -> Int {
        state.withLock { s in
            let ahead = s.inFlight
            s.inFlight += 1
            if s.inFlight > s.peakInFlight {
                s.peakInFlight = s.inFlight
            }
            return ahead
        }
    }

    func endTimedOperation(took: Duration, slowThreshold: Duration) {
        state.withLock { s in
            s.inFlight = max(0, s.inFlight - 1)
            if took > s.longestOperation {
                s.longestOperation = took
            }
            if took >= slowThreshold {
                s.slowOperations += 1
            }
        }
    }
}

/// Zero-actor-hop session execution context for `DextBridge`.
///
/// Executes coalesced `READ`, `WRITE`, and `SYNCHRONIZE CACHE` commands directly
/// against the session's `BlockDeviceBackend` while maintaining full persistence
/// policy (`forceWriteThrough`), periodic flush dirtiness, and `IOTelemetryRecorder`
/// request traces/counters on `engine.telemetry`.
public struct DirectSessionContext: Sendable {
    public let targetIQN: String
    public let lun: UInt64
    public let engine: BlockStorageEngine
    public let backend: any BlockDeviceBackend
    public let telemetry: IOTelemetryRecorder
    private let runtimeState: DirectSessionRuntimeState
    private let generationSnapshotReader: (@Sendable () -> UInt64)?
    private let trackWriteDirtiness: Bool

    init(
        targetIQN: String,
        lun: UInt64,
        engine: BlockStorageEngine,
        backend: any BlockDeviceBackend,
        runtimeState: DirectSessionRuntimeState
    ) {
        self.targetIQN = targetIQN
        self.lun = lun
        self.engine = engine
        self.backend = backend
        self.telemetry = engine.telemetry
        self.runtimeState = runtimeState
        self.trackWriteDirtiness = runtimeState.snapshot().trackWriteDirtiness
        if let iscsi = backend as? ISCSIBlockDevice {
            self.generationSnapshotReader = { iscsi.connectionGenerationSnapshot }
        } else if let nvme = backend as? NVMeBlockDevice {
            self.generationSnapshotReader = { nvme.connectionGenerationSnapshot }
        } else {
            self.generationSnapshotReader = nil
        }
    }

    public var forceWriteThrough: Bool {
        runtimeState.forceWriteThrough
    }

    public var barrierManagedWriteCache: Bool {
        runtimeState.snapshot().barrierManagedWriteCache
    }

    /// True ONLY when kernel `WriteCacheState == true` (`WCE=1`) barrier management
    /// has been verified AND device-level write-through (`FUA` on every write) is off.
    /// Gates volatile write-back coalescing fail-closed.
    public var allowsWriteBackCoalescing: Bool {
        let s = runtimeState.snapshot()
        return !s.forceWriteThrough && s.barrierManagedWriteCache
    }

    public var maxCoalesceBytes: Int {
        runtimeState.maxCoalesceBytes
    }

    public func currentGenerationSnapshot() -> UInt64? {
        generationSnapshotReader?()
    }

    public func resolveConnectionGeneration() async -> UInt64 {
        if let snap = generationSnapshotReader?() {
            return snap
        }
        return await backend.connectionGeneration
    }

    public func recordServedFromReadAheadCache(
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64
    ) {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            let item = items[0]
            recordServedFromReadAheadCacheSingle(
                taskTag: item.taskTag,
                offset: item.offset,
                length: item.length,
                connectionGeneration: connectionGeneration,
                frontendReceivedNanos: frontendReceivedNanos
            )
            return
        }
        let now = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        telemetry.recordReadAheadCacheHitMappedAutoSequence(
            items,
            connectionGeneration: connectionGeneration,
            frontendReceivedNanos: frontendReceivedNanos,
            repliedNanos: now,
            project: { $0 }
        )
    }

    internal func recordServedFromReadAheadCacheSingle(
        taskTag: UInt64,
        offset: UInt64,
        length: Int,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64
    ) {
        let now = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        telemetry.recordReadAheadCacheHitAutoSequence(
            taskTag: taskTag,
            offset: offset,
            length: length,
            connectionGeneration: connectionGeneration,
            frontendReceivedNanos: frontendReceivedNanos,
            repliedNanos: now
        )
    }

    internal func recordServedFromReadAheadCacheMapped<C: RandomAccessCollection>(
        _ items: C,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let count = items.count
        guard count > 0 else { return }
        if count == 1, let only = items.first {
            let item = project(only)
            recordServedFromReadAheadCacheSingle(
                taskTag: item.taskTag,
                offset: item.offset,
                length: item.length,
                connectionGeneration: connectionGeneration,
                frontendReceivedNanos: frontendReceivedNanos
            )
            return
        }
        let now = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        telemetry.recordReadAheadCacheHitMappedAutoSequence(
            items,
            connectionGeneration: connectionGeneration,
            frontendReceivedNanos: frontendReceivedNanos,
            repliedNanos: now,
            project: project
        )
    }

    public func readDirect(
        offset: UInt64,
        length: Int,
        fua: Bool,
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        recordCacheMiss: Bool,
        recordRequestCounters: Bool = true,
        frontendReceivedNanos: UInt64
    ) async throws -> (data: Data, generation: UInt64) {
        try await readDirectMapped(
            offset: offset,
            length: length,
            fua: fua,
            items: items,
            recordCacheMiss: recordCacheMiss,
            recordRequestCounters: recordRequestCounters,
            frontendReceivedNanos: frontendReceivedNanos,
            project: { $0 }
        )
    }

    internal func readDirectSingle(
        offset: UInt64,
        length: Int,
        fua: Bool,
        taskTag: UInt64,
        itemOffset: UInt64,
        itemLength: Int,
        recordCacheMiss: Bool,
        recordRequestCounters: Bool = true,
        frontendReceivedNanos: UInt64
    ) async throws -> (data: Data, generation: UInt64) {
        let startState = runtimeState.readStartState()
        guard !startState.closed else { throw BlockDeviceError.notReady }
        telemetry.recordDirectReadStart(
            length: itemLength,
            recordCacheMiss: recordCacheMiss,
            recordRequestCounters: recordRequestCounters,
            inFlightBytes: length
        )
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: length)
            }
        }

        let admittedNanos = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        let dispatchedNanos = admittedNanos
        let readOptions = IOPersistenceOptions(
            forceUnitAccess: fua,
            maxTransferCapBytes: startState.maxCoalesceBytes,
            recordBackendTelemetry: false
        )
        let data = try await backend.read(offset: offset, length: length, options: readOptions)
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        let gen = await resolveConnectionGeneration()

        telemetry.recordDirectOperationCompleteAutoSequence(
            kind: .read,
            scsiNanoseconds: completedNanos &- dispatchedNanos,
            fua: fua,
            taskTag: taskTag,
            offset: itemOffset,
            length: itemLength,
            connectionGeneration: gen,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: completedNanos,
            leaveInFlightCommands: 1,
            leaveInFlightBytes: length
        )
        leftInFlight = true
        return (data, gen)
    }

    internal func readDirectMapped<C: RandomAccessCollection>(
        offset: UInt64,
        length: Int,
        fua: Bool,
        items: C,
        recordCacheMiss: Bool,
        recordRequestCounters: Bool = true,
        frontendReceivedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) async throws -> (data: Data, generation: UInt64) {
        let count = items.count
        if count == 1, let only = items.first {
            let item = project(only)
            return try await readDirectSingle(
                offset: offset,
                length: length,
                fua: fua,
                taskTag: item.taskTag,
                itemOffset: item.offset,
                itemLength: item.length,
                recordCacheMiss: recordCacheMiss,
                recordRequestCounters: recordRequestCounters,
                frontendReceivedNanos: frontendReceivedNanos
            )
        }
        let startState = runtimeState.readStartState()
        guard !startState.closed else { throw BlockDeviceError.notReady }
        telemetry.recordDirectReadMappedStart(
            items,
            recordCacheMiss: recordCacheMiss,
            recordRequestCounters: recordRequestCounters,
            inFlightBytes: length,
            lengthOf: { project($0).length }
        )
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: length)
            }
        }

        let admittedNanos = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        let dispatchedNanos = admittedNanos
        let readOptions = IOPersistenceOptions(
            forceUnitAccess: fua,
            maxTransferCapBytes: startState.maxCoalesceBytes,
            recordBackendTelemetry: false
        )
        let data = try await backend.read(offset: offset, length: length, options: readOptions)
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        let gen = await resolveConnectionGeneration()

        telemetry.recordDirectOperationMappedCompleteAutoSequence(
            kind: .read,
            scsiNanoseconds: completedNanos &- dispatchedNanos,
            fua: fua,
            items: items,
            connectionGeneration: gen,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: completedNanos,
            leaveInFlightCommands: 1,
            leaveInFlightBytes: length,
            project: project
        )
        leftInFlight = true
        return (data, gen)
    }

    /// Executes a background speculative read-ahead window fetch (`FUA=0`) bounded
    /// by `maxCoalesceBytes`, recording backend in-flight and SCSI completion
    /// metrics honestly without synthesizing fake frontend request counts.
    public func prefetchDirect(
        offset: UInt64,
        length: Int
    ) async throws -> (data: Data, generation: UInt64) {
        let startState = runtimeState.readStartState()
        guard !startState.closed else { throw BlockDeviceError.notReady }
        telemetry.enterInFlight(commands: 1, bytes: length)
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: length)
            }
        }

        let dispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let readOptions = IOPersistenceOptions(
            forceUnitAccess: false,
            maxTransferCapBytes: startState.maxCoalesceBytes,
            recordBackendTelemetry: false
        )
        let data = try await backend.read(offset: offset, length: length, options: readOptions)
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        let gen = await resolveConnectionGeneration()
        telemetry.recordSCSICompletionAndLeaveInFlight(
            kind: .read,
            nanoseconds: completedNanos &- dispatchedNanos,
            commands: 1,
            bytes: length
        )
        leftInFlight = true
        return (data, gen)
    }

    public func writeDirect(
        offset: UInt64,
        data: Data,
        cdbFUA: Bool,
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        frontendReceivedNanos: UInt64
    ) async throws {
        try await writeDirectMapped(
            offset: offset,
            data: data,
            cdbFUA: cdbFUA,
            items: items,
            frontendReceivedNanos: frontendReceivedNanos,
            project: { $0 }
        )
    }

    internal func writeDirectSingle(
        offset: UInt64,
        data: Data,
        cdbFUA: Bool,
        taskTag: UInt64,
        itemOffset: UInt64,
        itemLength: Int,
        frontendReceivedNanos: UInt64
    ) async throws {
        let startState = runtimeState.writeStartState()
        guard !startState.closed else { throw BlockDeviceError.notReady }
        let effectiveFUA = cdbFUA || startState.forceWriteThrough
        telemetry.recordDirectWriteStart(
            length: itemLength,
            inFlightBytes: data.count
        )
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: data.count)
            }
        }

        let admittedNanos = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        let dispatchedNanos = admittedNanos
        let capBytes = startState.maxCoalesceBytes
        let options = IOPersistenceOptions(
            forceUnitAccess: effectiveFUA,
            preferredMaxTransferBytes: min(max(data.count, capBytes), capBytes),
            maxTransferCapBytes: capBytes,
            recordBackendTelemetry: false
        )
        try await backend.write(offset: offset, data: data, options: options)
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        if trackWriteDirtiness {
            runtimeState.bumpWriteGeneration()
        }
        let gen = await resolveConnectionGeneration()

        telemetry.recordDirectOperationCompleteAutoSequence(
            kind: .write,
            scsiNanoseconds: completedNanos &- dispatchedNanos,
            fua: effectiveFUA,
            taskTag: taskTag,
            offset: itemOffset,
            length: itemLength,
            connectionGeneration: gen,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: completedNanos,
            leaveInFlightCommands: 1,
            leaveInFlightBytes: data.count
        )
        leftInFlight = true
    }

    internal func writeDirectMapped<C: RandomAccessCollection>(
        offset: UInt64,
        data: Data,
        cdbFUA: Bool,
        items: C,
        frontendReceivedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) async throws {
        let count = items.count
        if count == 1, let only = items.first {
            let item = project(only)
            try await writeDirectSingle(
                offset: offset,
                data: data,
                cdbFUA: cdbFUA,
                taskTag: item.taskTag,
                itemOffset: item.offset,
                itemLength: item.length,
                frontendReceivedNanos: frontendReceivedNanos
            )
            return
        }
        let startState = runtimeState.writeStartState()
        guard !startState.closed else { throw BlockDeviceError.notReady }
        let effectiveFUA = cdbFUA || startState.forceWriteThrough
        telemetry.recordDirectWriteMappedStart(
            items,
            inFlightBytes: data.count,
            lengthOf: { project($0).length }
        )
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: data.count)
            }
        }

        let admittedNanos = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        let dispatchedNanos = admittedNanos
        let capBytes = startState.maxCoalesceBytes
        let options = IOPersistenceOptions(
            forceUnitAccess: effectiveFUA,
            preferredMaxTransferBytes: min(max(data.count, capBytes), capBytes),
            maxTransferCapBytes: capBytes,
            recordBackendTelemetry: false
        )
        try await backend.write(offset: offset, data: data, options: options)
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        if trackWriteDirtiness {
            runtimeState.bumpWriteGeneration()
        }
        let gen = await resolveConnectionGeneration()

        telemetry.recordDirectOperationMappedCompleteAutoSequence(
            kind: .write,
            scsiNanoseconds: completedNanos &- dispatchedNanos,
            fua: effectiveFUA,
            items: items,
            connectionGeneration: gen,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: completedNanos,
            leaveInFlightCommands: 1,
            leaveInFlightBytes: data.count,
            project: project
        )
        leftInFlight = true
    }

    public func flushDirect(
        taskTag: UInt64,
        frontendReceivedNanos: UInt64
    ) async throws {
        guard !runtimeState.isClosed else { throw BlockDeviceError.notReady }
        telemetry.enterInFlight(commands: 1, bytes: 0)
        var leftInFlight = false
        defer {
            if !leftInFlight {
                telemetry.leaveInFlight(commands: 1, bytes: 0)
            }
        }

        let admittedNanos = max(frontendReceivedNanos, DispatchTime.now().uptimeNanoseconds)
        let dispatchedNanos = admittedNanos
        try await backend.flush()
        let completedNanos = max(dispatchedNanos, DispatchTime.now().uptimeNanoseconds)
        let gen = await resolveConnectionGeneration()

        telemetry.recordDirectOperationCompleteAutoSequence(
            kind: .flush,
            scsiNanoseconds: completedNanos &- dispatchedNanos,
            fua: false,
            taskTag: taskTag,
            offset: 0,
            length: 0,
            connectionGeneration: gen,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: completedNanos,
            leaveInFlightCommands: 1,
            leaveInFlightBytes: 0
        )
        leftInFlight = true
    }
}

/// The daemon's session registry and block-I/O engine, independent of the XPC
/// transport so it can be unit-tested directly. Each session handle maps to a
/// live session (iSCSI or NVMe/TCP) and the block device over it. Which
/// protocol a login speaks is decided in exactly one place, `login`, from
/// the target name's prefix.
public actor DaemonCore {
    struct SessionEntry {
        let session: any FabricSession
        var device: any BlockDeviceBackend
        var engine: BlockStorageEngine
        let targetIQN: String
        let lun: UInt64
        var flushPolicy: FlushPolicy
        /// Where the session's connection runs now, for `sessionDetails`.
        let path: ConnectedPathBox
        /// Cached WCE/VWC result probed at login so `sessionDetails()` never
        /// blocks on a wedged session issuing live MODE SENSE(10).
        let cachedWriteCacheEnabled: Bool?
        var maximumWriteCommandBytes: Int? = nil
        let runtimeState: DirectSessionRuntimeState
        /// The periodic SYNCHRONIZE CACHE loop; only `.interval` sessions
        /// have one.
        var flushTask: Task<Void, Never>?
        /// Reads, writes and flushes in progress on this session right now,
        /// and the most there have been at once.
        var inFlight = 0
        var peakInFlight = 0
        /// Operations at least `slowOperationThreshold` long, and the longest.
        var slowOperations = 0
        var longestOperation: Duration = .zero
        /// The unit this session holds for a filesystem, released at logout.
        var claim: UnitKey?
        /// Wall-clock timestamp when the session was established.
        let createdAt: Date = Date()
    }

    /// One LUN or namespace, named the way a mount of it is: by target name
    /// and unit, not portal — a NAS reached by address and by hostname, or
    /// through a group address, is still one disk. Lowercased because IQNs
    /// compare case-insensitively, and refusing too much here costs a retry
    /// where refusing too little costs a filesystem.
    struct UnitKey: Hashable, Sendable {
        let name: String
        let unit: UInt64
        init(targetIQN: String, lun: UInt64) {
            name = targetIQN.lowercased()
            unit = lun
        }
    }

    /// Units held by a filesystem's session, and by which handle ("" while
    /// that login is still in progress). At most one per unit, from any user,
    /// app or mount: two sessions writing one filesystem each believe they
    /// own it, and corrupt it. The app checks the mount table before attaching
    /// and says why; this is the backstop for whatever gets past that — a
    /// race, another account, a mount made by hand.
    private var claimedUnits: [UnitKey: String] = [:]
    /// How long a login waits for a claimed unit before refusing. A detach
    /// releases its claim only once RunningBoard has terminated the extension
    /// and the connection drops (docs/resilience.md, "A dead client leaked its
    /// session"), so an attach right behind a detach finds the claim still
    /// held for a moment.
    private let unitClaimWait: Duration
    private struct FastSessionDescriptor: Sendable {
        let engine: BlockStorageEngine
        let targetIQN: String
        let runtimeState: DirectSessionRuntimeState
        let maximumWriteCommandBytes: Int?
        let trackWriteDirtiness: Bool
    }

    private var sessions: [String: SessionEntry] = [:]
    /// Lock-mirrored session fast-path table so `read`/`write`/`flush`/`unmap`
    /// execute `nonisolated` without hopping onto `DaemonCore`'s actor twice per I/O.
    private nonisolated let fastSessions = OSAllocatedUnfairLock<[String: FastSessionDescriptor]>(initialState: [:])
    private var handleCounter: UInt64 = 0
    /// The iSCSI initiator name presented in every login. `nonisolated`, like
    /// `hostIdentity`, so `daemonInfo` can read it without hopping onto the
    /// actor — that call must answer even when the engine is wedged.
    public nonisolated let initiatorName: String
    /// The NVMe host NQN and HOSTID presented in every Connect.
    private nonisolated let hostIdentity: NVMeHostIdentity
    /// How to build a transport to a portal. Injected so tests can use
    /// MemoryPipe and production uses NetworkTransport. NVMe calls it twice
    /// per attach (admin queue, I/O queue) and twice per recovery; the
    /// binding is the target's interface pin, nil for macOS routing.
    private let transportFactory: @Sendable (String, UInt16, InterfaceBinding?) async throws -> any ConnectionTransport
    /// Whether writes carry FUA. See the note at the call site in `login`.
    private let writeThrough: Bool
    /// Keepalive cadence, recovery backoff, and the per-task deadline. One
    /// policy for both protocols: NVMe's Keep Alive runs on `nopInterval`.
    private let policy: SessionPolicy
    /// An operation at least this long is logged with how many others were in
    /// flight on its session when it started — whether it waited in a queue
    /// or the target was slow. A FreeBSD guest panicked when a disk command
    /// took over 10 s on a DiskImages2 volume (docs/open-questions.md item 17).
    private nonisolated let slowOperationThreshold: Duration
    /// Optional explicit configuration override for the shared `BlockStorageEngine` created per session.
    private let customStorageEngineConfig: BlockStorageEngineConfig?
    /// Cross-frontend single-writer LUN claim registry (FSKit vs DriverKit).
    private let frontendClaimRegistry: LUNExclusiveClaimRegistry

    public init(
        initiatorName: String,
        writeThrough: Bool = true,
        policy: SessionPolicy = SessionPolicy(),
        hostIdentity: NVMeHostIdentity? = nil,
        slowOperationThreshold: Duration = .seconds(1),
        unitClaimWait: Duration = .seconds(10),
        storageEngineConfig: BlockStorageEngineConfig? = nil,
        frontendClaimRegistry: LUNExclusiveClaimRegistry = .shared,
        transportFactory: @escaping @Sendable (String, UInt16, InterfaceBinding?) async throws -> any ConnectionTransport
    ) {
        self.slowOperationThreshold = slowOperationThreshold
        self.unitClaimWait = unitClaimWait
        self.initiatorName = initiatorName
        self.hostIdentity = hostIdentity ?? HostIdentity.nvmeHost()
        self.writeThrough = writeThrough
        self.policy = policy
        self.customStorageEngineConfig = storageEngineConfig
        self.frontendClaimRegistry = frontendClaimRegistry
        self.transportFactory = transportFactory
    }

    /// Cross-frontend single-writer LUN claim registry shared between FSKit and DriverKit.
    public nonisolated var claimRegistry: LUNExclusiveClaimRegistry { frontendClaimRegistry }

    /// Test seam allowing integration tests to inject deterministic failing or
    /// gated `BlockDeviceBackend` doubles without altering production login flow.
    internal func replaceBackendForTesting(_ handle: String, backend: any BlockDeviceBackend) {
        guard var entry = sessions[handle] else { return }
        entry.device = backend
        entry.engine = BlockStorageEngine(
            backend: backend,
            deviceIdentity: "\(entry.targetIQN.lowercased())#lun\(entry.lun)",
            config: BlockStorageEngineConfig(enableReadCache: false)
        )
        sessions[handle] = entry
        let desc = FastSessionDescriptor(
            engine: entry.engine,
            targetIQN: entry.targetIQN,
            runtimeState: entry.runtimeState,
            maximumWriteCommandBytes: entry.maximumWriteCommandBytes,
            trackWriteDirtiness: {
                if case .interval = entry.flushPolicy { return true }
                return false
            }()
        )
        fastSessions.withLock { $0[handle] = desc }
    }

    /// The host NQN this daemon presents, for the app to show.
    public nonisolated var hostNQN: String { hostIdentity.nqn }

    /// The default iSCSI initiator IQN for this host, wrapping `IQN.defaultInitiatorName(hostIdentifier:)`
    /// so `xvold` does not need a direct `iSCSIKit` dependency.
    public static func defaultInitiatorName(hostIdentifier: String) -> String {
        IQN.defaultInitiatorName(hostIdentifier: hostIdentifier)
    }

    /// iSCSIKit narrates the login exchange through a closure rather than a
    /// logger of its own — see `LoginConfig.trace`. This is where the daemon
    /// supplies one.
    static let authTrace: @Sendable (String) -> Void = { DaemonLog.auth($0) }

    public func discover(host: String, port: UInt16, chap: CHAP.Credentials? = nil,
                         binding: InterfaceBinding? = nil) async throws -> [DiscoveredTarget] {
        let transport = try await transportFactory(host, port, binding)
        return try await Discovery.sendTargets(
            transport: transport,
            initiatorName: initiatorName,
            chap: chap,
            trace: Self.authTrace
        )
    }

    /// NVMe/TCP discovery at a portal: the discovery log page's subsystems.
    public func discoverSubsystems(host: String, port: UInt16,
                                   binding: InterfaceBinding? = nil) async throws -> [DiscoveredTarget] {
        let transport = try await transportFactory(host, port, binding)
        return try await NVMeDiscovery.getLogPage(transport: transport, host: hostIdentity)
    }

    /// Everything behind a target, with its geometry: a session the daemon
    /// opens, asks (REPORT LUNS, or the active namespace list), probes each
    /// unit's capacity on, and closes. For the target sheet's LUN picker —
    /// the one place a user can learn that a Synology maps its first LUN at
    /// 1 before attaching 0 and meeting LIO's 32 KiB placeholder (GitHub #3).
    /// Geometry is best effort per unit: one that refuses READ CAPACITY is
    /// still listed, without a size. Probing stops at `maxUnitsProbed` so a
    /// target with hundreds of LUNs does not hold the sheet.
    public func listUnits(host: String, port: UInt16, targetIQN: String,
                          chap: CHAP.Credentials? = nil,
                          protocolKind: VolumeProtocolKind? = nil,
                          binding: InterfaceBinding? = nil) async throws -> [LUNInfo] {
        let path = ConnectedPathBox(label: targetIQN)
        // The unit named here only shapes a device that is discarded; the
        // list and the probes run on the session.
        let kind = protocolKind ?? VolumeProtocolKind.infer(targetName: targetIQN)
        let session: any FabricSession
        switch kind {
        case .nvmeTCP:
            (session, _) = try await attachNVMe(host: host, port: port, subsystemNQN: targetIQN,
                                                nsid: 1, chap: chap, writeThrough: true,
                                                binding: binding, path: path)
        case .iscsi:
            (session, _) = try await attachISCSI(host: host, port: port, targetIQN: targetIQN,
                                                 lun: 0, chap: chap, writeThrough: true,
                                                 binding: binding, path: path)
        default:
            throw UnsupportedProtocolError(protocolKind: kind)
        }
        do {
            var units = try await session.listUnits()
            for index in units.indices.prefix(Self.maxUnitsProbed) {
                guard let device = Self.device(for: units[index].lun, on: session),
                      let geometry = try? await device.readCapacity() else { continue }
                units[index].blockSize = geometry.blockSize
                units[index].blockCount = geometry.blockCount
            }
            try? await session.logout()
            return units
        } catch {
            try? await session.logout()
            throw error
        }
    }

    static let maxUnitsProbed = 64

    /// A block device over an existing session for one more unit — what
    /// `listUnits` reads each capacity through.
    private static func device(for unit: UInt64, on session: any FabricSession)
        -> (any BlockDeviceBackend)? {
        switch session {
        case let iscsi as ISCSIFabricSession:
            return ISCSIBlockDevice(session: iscsi.session, lun: unit, writeThrough: true)
        case let nvme as NVMeFabricSession:
            guard let nsid = UInt32(exactly: unit) else { return nil }
            return NVMeBlockDevice(controller: nvme.controller, nsid: nsid, writeThrough: true)
        default:
            return nil
        }
    }

    public func login(
        host: String,
        port: UInt16,
        targetIQN: String,
        lun: UInt64,
        chap: CHAP.Credentials? = nil,
        protocolKind: VolumeProtocolKind? = nil,
        flushPolicy: FlushPolicy? = nil,
        binding: InterfaceBinding? = nil,
        claimingUnit: Bool = false,
        optimizeSequentialWrites: Bool = false,
        sequentialWriteMaxInFlightCommands: Int? = nil,
        storageEngineConfigOverride: BlockStorageEngineConfig? = nil,
        frontend: VolumeStorageBackend? = nil
    ) async throws -> String {
        // A session that will carry a filesystem holds its unit for its whole
        // life (`claimedUnits`). Reserved before the first suspension, or a
        // second login could pass the check while this one is still connecting.
        let claim = claimingUnit ? UnitKey(targetIQN: targetIQN, lun: lun) : nil
        if let claim { try await reserve(claim) }
        var registered = false
        defer { if let claim, !registered { claimedUnits[claim] = nil } }

        let kind = protocolKind ?? VolumeProtocolKind.infer(targetName: targetIQN)
        let isNVMe = kind.isNVMe

        // A record's stored policy wins; nil is a record-less login
        // (xvolctl direct), which follows the XVOLUME_WRITE_THROUGH default.
        let durability = flushPolicy ?? (writeThrough ? FlushPolicy.writeThrough : FlushPolicy.never)
        // Write-through by default: FSKit delivers no barrier signal, so a
        // volatile target cache can lose an acknowledged write APFS believes
        // was barriered. FUA trades throughput for crash consistency; it is a
        // no-op when the target's cache is already disabled.
        let writeThrough = durability == .writeThrough
        let useSequentialWrites = optimizeSequentialWrites && writeThrough && !isNVMe

        // The one place the protocol is decided: explicit `protocolKind`
        // (from `TargetRecord.effectiveProtocolKind`) or inferred from name.
        let path = ConnectedPathBox(label: targetIQN)
        let session: any FabricSession
        let device: any BlockDeviceBackend
        switch kind {
        case .nvmeTCP:
            (session, device) = try await attachNVMe(host: host, port: port, subsystemNQN: targetIQN,
                                                     nsid: lun, chap: chap, writeThrough: writeThrough,
                                                     binding: binding, path: path)
        case .iscsi:
            (session, device) = try await attachISCSI(host: host, port: port, targetIQN: targetIQN,
                                                      lun: lun, chap: chap, writeThrough: writeThrough,
                                                      binding: binding, path: path,
                                                      optimizeSequentialWrites: useSequentialWrites,
                                                      sequentialWriteMaxInFlightCommands: sequentialWriteMaxInFlightCommands)
        case .nvmeRDMA, .nbd, .rbd, .aoe, .smb, .nfs, .s3, .virtualDisk:
            throw UnsupportedProtocolError(protocolKind: kind)
        }
        // Two checks before the session is anyone's: that the unit is one the
        // target reports, and that its geometry parses. A session that fails
        // either is logged out here — nothing else holds a handle to it.
        do {
            try await Self.confirmUnitReported(lun, by: session, isNVMe: isNVMe)
            _ = try await device.readCapacity() // fail fast if the LUN is bad
        } catch {
            try? await session.logout()
            throw error
        }

        // Log the cache policy once per session: WCE set without
        // write-through means durability depends on flushes we never receive.
        // Built in pieces — the type checker chokes on one interpolation.
        let wce = try? await device.writeCacheEnabled()
        let cacheLabel: String
        switch wce {
        case .some(true): cacheLabel = "ENABLED"
        case .some(false): cacheLabel = "disabled"
        case nil: cacheLabel = "unknown (target returned no caching page)"
        }
        let policyLabel: String
        switch durability {
        case .writeThrough: policyLabel = "write-through (FUA)"
        case .interval(let seconds): policyLabel = "flush every \(seconds)s"
        case .never: policyLabel = "no periodic flush (cache declared non-volatile)"
        }
        var line = "xvold: " + targetIQN + (isNVMe ? " nsid " : " lun ") + String(lun)
        line += ": write cache " + cacheLabel + ", " + policyLabel
        DaemonLog.session(line)

        let explicitEngineConfig = storageEngineConfigOverride ?? customStorageEngineConfig
        var sessionEngineConfig = explicitEngineConfig ?? BlockStorageEngineConfig(enableReadCache: false)
        sessionEngineConfig.defaultPersistence = IOPersistenceOptions(forceUnitAccess: writeThrough)
        if useSequentialWrites,
           let scsi = device as? ISCSIBlockDevice,
           case .boundedRangeOrdered(let maxCmds, let maxReadCmds, let maxBytes, let maxCoalesce) = scsi.schedulerPolicy {
            // `BlockStorageEngine` sits in front of `ISCSIBlockDevice`/`IOScheduler` on
            // FSKit XPC calls. Keep its frontend admission envelope wide enough that
            // default `.standard` `DaemonStore` (`512` write slots / `32 MiB` active write
            // bytes) can stream constituent `64 KiB..1 MiB` writes into `IOScheduler` to
            // fill all `maxCmds` coalesced write slots (`2 x 8 MiB = 16 MiB`) plus `8 MiB`
            // next-batch coalescing and `8 MiB` XPC transit headroom, while admitting all
            // `maxReadCmds` (`8`) demand reads and up to `32` `PrefetchChunkCache` speculative
            // reads without stalling on `BlockStorageEngine` request or byte caps.
            let writeSlots = max(1, maxCmds)
            let readSlots = max(1, maxReadCmds ?? max(8, writeSlots))
            let minEngineRequests = max(640, (writeSlots + readSlots) * 64)
            let minEngineReadRequests = max(64, readSlots * 8)
            let minEngineInFlightBytes = max(64 * 1024 * 1024, maxBytes + maxCoalesce + 32 * 1024 * 1024)
            let minEngineBufferedBytes = max(96 * 1024 * 1024, minEngineInFlightBytes + 32 * 1024 * 1024)
            sessionEngineConfig.maxInFlightRequests = max(sessionEngineConfig.maxInFlightRequests, minEngineRequests)
            sessionEngineConfig.maxInFlightReadRequests = max(sessionEngineConfig.maxInFlightReadRequests ?? 0, minEngineReadRequests)
            sessionEngineConfig.maxInFlightBytes = max(sessionEngineConfig.maxInFlightBytes, minEngineInFlightBytes)
            if let explicitWriteBytes = sessionEngineConfig.maxInFlightWriteBytes {
                sessionEngineConfig.maxInFlightWriteBytes = max(explicitWriteBytes, minEngineInFlightBytes)
            }
            sessionEngineConfig.maxBufferedBytes = max(sessionEngineConfig.maxBufferedBytes, minEngineBufferedBytes)
        } else if explicitEngineConfig == nil {
            // Baseline (`optimizeSequentialWrites == false`), non-VPD (`maximumTransferBlocks == nil`
            // or `< 2 MiB`), relaxed-durability, and NVMe sessions still face the FSKit extension's
            // default `.standard` `DaemonStore` (`32 MiB` active writes + `8 MiB` demand reads + up to
            // `8 MiB` / `32` chunks of `PrefetchChunkCache` read-ahead). Keep standard backend write
            // concurrency bounded at `8` (`<= 32 MiB` active write bytes) while decoupling `40` read
            // slots and sizing byte/buffer ceilings (`64 MiB` / `96 MiB`) so concurrent reads and
            // speculative read-ahead neither starve behind queued writes nor trigger spurious
            // `IOSchedulerError.bufferBudgetExceeded` (`EIO`).
            sessionEngineConfig.maxInFlightRequests = 8
            sessionEngineConfig.maxInFlightReadRequests = 40
            sessionEngineConfig.maxInFlightBytes = 64 * 1024 * 1024
            sessionEngineConfig.maxInFlightWriteBytes = 32 * 1024 * 1024
            sessionEngineConfig.maxBufferedBytes = 96 * 1024 * 1024
        }
        let engine = BlockStorageEngine(
            backend: device,
            deviceIdentity: "\(targetIQN.lowercased())#lun\(lun)",
            config: sessionEngineConfig
        )

        let maxWriteBytes = useSequentialWrites
            ? (device as? ISCSIBlockDevice)?.maxTransferBytes
            : nil
        let coalesceCap = min(
            262_144,
            maxWriteBytes ?? (device as? ISCSIBlockDevice)?.maxTransferBytes ?? 262_144
        )
        let effectiveFrontend = frontend ?? (claimingUnit ? .fskit : nil)
        let isIntervalFlush: Bool = {
            if case .interval = durability { return true }
            return false
        }()
        let runtimeState = DirectSessionRuntimeState(
            forceWriteThrough: durability == .writeThrough,
            maxCoalesceBytes: coalesceCap,
            frontend: effectiveFrontend,
            trackWriteDirtiness: isIntervalFlush
        )

        // Route recovery events into the unified log and runtimeState;
        // otherwise a session can drop, rebuild, and give up with nothing
        // behind but the login banner and an I/O that never returns.
        let logTarget = targetIQN
        await session.setEventHandler { [weak engine, runtimeState] event in
            runtimeState.recordSessionEvent(event)
            switch event {
            case .connectionLost(let reason):
                DaemonLog.session("\(logTarget): connection lost (\(reason)); recovering")
                if let engine { Task { await engine.noteTransportReconnected() } }
            case .recoveryAttempt(let number, let total):
                DaemonLog.session("\(logTarget): recovery attempt \(number)/\(total)")
            case .recovered(let total):
                DaemonLog.session("\(logTarget): recovered (\(total) time(s) so far)")
                if let engine { Task { await engine.noteTransportReconnected() } }
            case .recoveryExhausted(let lastError):
                DaemonLog.error("\(logTarget): RECOVERY EXHAUSTED after \(lastError). "
                                + "Every I/O on this session will now fail, and anything "
                                + "already waiting on it stays blocked until it does.")
                if let engine { Task { await engine.noteTransportReconnected() } }
            }
        }

        handleCounter += 1
        let handle = "s\(handleCounter)"
        if let claim {
            do {
                _ = try frontendClaimRegistry.acquire(
                    targetIQN: claim.name,
                    lun: claim.unit,
                    frontend: .fskit,
                    ownerID: handle
                )
            } catch {
                await session.clearEventHandler()
                try? await session.logout()
                throw UnitInUseError(targetIQN: claim.name, lun: claim.unit)
            }
        }
        sessions[handle] = SessionEntry(session: session, device: device, engine: engine,
                                        targetIQN: targetIQN, lun: lun,
                                        flushPolicy: durability, path: path,
                                        cachedWriteCacheEnabled: wce ?? nil,
                                        maximumWriteCommandBytes: maxWriteBytes,
                                        runtimeState: runtimeState,
                                        claim: claim)
        let fastDesc = FastSessionDescriptor(
            engine: engine,
            targetIQN: targetIQN,
            runtimeState: runtimeState,
            maximumWriteCommandBytes: maxWriteBytes,
            trackWriteDirtiness: isIntervalFlush
        )
        fastSessions.withLock { $0[handle] = fastDesc }
        if let claim { claimedUnits[claim] = handle }
        registered = true
        if case .interval(let seconds) = durability {
            sessions[handle]?.flushTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
                    await self?.flushIfDirty(handle)
                }
            }
        }
        return handle
    }

    private func attachISCSI(
        host: String, port: UInt16, targetIQN: String, lun: UInt64,
        chap: CHAP.Credentials?, writeThrough: Bool,
        binding: InterfaceBinding?, path: ConnectedPathBox,
        optimizeSequentialWrites: Bool = false,
        sequentialWriteMaxInFlightCommands: Int? = nil
    ) async throws -> (any FabricSession, any BlockDeviceBackend) {
        var config = LoginConfig(
            initiatorName: initiatorName,
            sessionType: .normal,
            targetName: targetIQN,
            chap: chap,
            trace: Self.authTrace
        )
        // Resolved credentials must be used: a nil `chap` downstream means
        // "offer AuthMethod=None", so dropping them would silently downgrade
        // the session rather than fail.
        config.requiresAuthentication = chap != nil
        config.desired.offerDigests = true
        let factory = transportFactory
        let session = ISCSISession(login: config, policy: policy, transportFactory: {
            path.record(try await factory(host, port, binding))
        }, redirectTransportFactory: { portal in
            // Same pin as the first connect: a redirect followed over whatever
            // interface macOS chose would quietly undo it.
            path.record(try await factory(portal.host, portal.port, binding))
        })
        try await session.activate()
        let device = ISCSIBlockDevice(session: session, lun: lun, writeThrough: writeThrough)
        if optimizeSequentialWrites && writeThrough {
            let advertised = try? await device.advertisedMaximumTransferBytes()
            if let cap = SequentialWriteProfile.transferBytes(reportedMaximum: advertised) {
                let optimized = ISCSIBlockDevice(
                    session: session, lun: lun, maxTransferBytes: cap, writeThrough: true,
                    schedulerPolicy: SequentialWriteProfile.schedulerPolicy(
                        transferBytes: cap,
                        maxInFlightCommands: sequentialWriteMaxInFlightCommands
                            ?? SequentialWriteProfile.defaultMaxInFlightWriteCommands
                    )
                )
                return (ISCSIFabricSession(session: session), optimized)
            }
        }
        return (ISCSIFabricSession(session: session), device)
    }

    private func attachNVMe(
        host: String, port: UInt16, subsystemNQN: String, nsid: UInt64,
        chap: CHAP.Credentials?, writeThrough: Bool,
        binding: InterfaceBinding?, path: ConnectedPathBox
    ) async throws -> (any FabricSession, any BlockDeviceBackend) {
        // NSIDs are 32-bit; a larger value is a bad record, not a wire
        // request, and 0xFFFFFFFF clamped from it would mean "every namespace".
        guard let namespace = UInt32(exactly: nsid) else {
            throw NVMeBlockDeviceError.nvmeStatus(sct: 0, sc: 0x0B, opcode: NVMeOpcode.Admin.identify)
        }
        if chap != nil {
            // There is no CHAP on NVMe-oF; the editor never stores one for an
            // NQN, so this is a hand-edited record. Say so rather than fail.
            DaemonLog.auth("\(subsystemNQN): ignoring CHAP credentials — access to an NVMe "
                           + "subsystem is by host NQN (\(hostIdentity.nqn)), not CHAP")
        }
        var config = NVMeControllerConfig(host: hostIdentity, subsystemNQN: subsystemNQN)
        config.requestDigests = true
        let factory = transportFactory
        let controller = NVMeController(config: config, policy: policy) {
            path.record(try await factory(host, port, binding))
        }
        try await controller.activate()
        let device = NVMeBlockDevice(controller: controller, nsid: namespace, writeThrough: writeThrough)
        return (NVMeFabricSession(controller: controller), device)
    }

    /// One tick of an `.interval` session's timer: SYNCHRONIZE CACHE, but only
    /// if something was written since the last one — an idle session should
    /// not keep a network round trip on a metronome.
    private func flushIfDirty(_ handle: String) async {
        guard let entry = sessions[handle],
              let goal = entry.runtimeState.dirtyWriteGoal() else { return }
        do {
            try await timed(handle, "periodic flush") { try await entry.engine.flush() }
            // Only advance to what this flush provably covered; a write that
            // landed while the flush was in flight stays dirty.
            entry.runtimeState.markFlushed(upTo: goal)
        } catch {
            // The next tick retries. A failing flush must not tear the session
            // down by itself — the death latch decides that from the I/O path.
            DaemonLog.error("\(entry.targetIQN): periodic SYNCHRONIZE CACHE failed (\(error)); retrying next tick")
        }
    }

    /// Take `unit`, waiting up to `unitClaimWait` for a holder to let go.
    private func reserve(_ unit: UnitKey) async throws {
        let deadline = ContinuousClock.now.advanced(by: unitClaimWait)
        while let holder = claimedUnits[unit] {
            guard ContinuousClock.now < deadline else {
                DaemonLog.error("""
                    refusing a second session for \(unit.name) unit \(unit.unit): \
                    \(holder.isEmpty ? "another login of it is in progress" : "held by \(holder)")
                    """)
                throw UnitInUseError(targetIQN: unit.name, lun: unit.unit)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        claimedUnits[unit] = ""
    }

    public func logout(_ handle: String) async throws {
        guard let entry = sessions.removeValue(forKey: handle) else { return }
        _ = fastSessions.withLock { $0.removeValue(forKey: handle) }
        // Released once the session is down, not before: a relaxed flush
        // policy's last SYNCHRONIZE CACHE below still belongs to this holder.
        defer {
            if let claim = entry.claim {
                if claimedUnits[claim] == handle { claimedUnits[claim] = nil }
                frontendClaimRegistry.release(targetIQN: claim.name, lun: claim.unit, ownerID: handle)
            }
        }
        let timing = mergedIOTiming(handle: handle, entry: entry)
        DaemonLog.session("""
            \(entry.targetIQN): I/O timing — \(timing.slowOperations) slow operation(s), \
            longest \(Self.milliseconds(timing.longestOperation)) ms, \
            at most \(timing.peakInFlight) in flight
            """)
        entry.flushTask?.cancel()
        entry.runtimeState.markClosed()
        // Under FUA every acknowledged write is already durable. In either
        // relaxed mode the target's cache may hold acknowledged writes, and
        // this detach is the last chance to commit them.
        if entry.flushPolicy != .writeThrough {
            do {
                try await entry.engine.flush()
            } catch {
                DaemonLog.error("\(entry.targetIQN): SYNCHRONIZE CACHE on detach failed (\(error)); "
                                + "writes acknowledged since the last flush may not be on stable media")
            }
        }
        await entry.session.clearEventHandler()
        try await entry.session.logout()
    }

    /// Gracefully flushes and logs out every active session (used on daemon
    /// SIGTERM/SIGINT shutdown so relaxed-durability sessions commit caches).
    public func logoutAll() async {
        let handles = Array(sessions.keys)
        for handle in handles {
            do {
                try await logout(handle)
            } catch {
                DaemonLog.error("shutdown logout failed for \(handle): \(error)")
            }
        }
    }

    public func capacity(_ handle: String) async throws -> (blockSize: Int, blockCount: UInt64) {
        try await storageEngine(handle).readCapacity()
    }

    public func sessionUnitInfo(_ handle: String) throws -> (targetIQN: String, lun: UInt64, engine: BlockStorageEngine) {
        guard let entry = sessions[handle] else { throw BlockDeviceError.notReady }
        return (entry.targetIQN, entry.lun, entry.engine)
    }

    public func directSessionContext(_ handle: String) async throws -> DirectSessionContext {
        guard let entry = sessions[handle] else { throw BlockDeviceError.notReady }
        if !entry.runtimeState.transferLimitsProbed,
           let iscsi = entry.device as? ISCSIBlockDevice {
            var cap = min(262_144, iscsi.maxTransferBytes)
            if let vpdMax = try? await iscsi.advertisedMaximumTransferBytes(), vpdMax > 0 {
                cap = min(cap, vpdMax)
            }
            if let burstMax = await iscsi.negotiatedMaxBurstLength(), burstMax > 0 {
                cap = min(cap, burstMax)
            }
            entry.runtimeState.updateTransferLimits(maxCoalesceBytes: cap)
        }
        return DirectSessionContext(
            targetIQN: entry.targetIQN,
            lun: entry.lun,
            engine: entry.engine,
            backend: entry.device,
            runtimeState: entry.runtimeState
        )
    }

    /// Transitions an active session from fail-closed per-command FUA
    /// (`.writeThrough`) to kernel-barrier-managed write caching (`.never`),
    /// preserving explicit CDB `FUA` flags, `SYNCHRONIZE CACHE` barriers, and
    /// the final `SYNCHRONIZE CACHE` on `logout`.
    ///
    /// Call ONLY after verifying in `IORegistry` that the kernel block-storage
    /// stack has latched `"WriteCacheState" == true` for this LUN.
    public func enableBarrierManagedWriteCache(_ handle: String) async throws {
        guard var entry = sessions[handle] else {
            throw BlockDeviceError.notReady
        }
        entry.flushTask?.cancel()
        entry.flushTask = nil
        entry.flushPolicy = .never
        entry.runtimeState.setForceWriteThrough(false)
        entry.runtimeState.setBarrierManagedWriteCache(true)
        sessions[handle] = entry
        let updatedDesc = FastSessionDescriptor(
            engine: entry.engine,
            targetIQN: entry.targetIQN,
            runtimeState: entry.runtimeState,
            maximumWriteCommandBytes: entry.maximumWriteCommandBytes,
            trackWriteDirtiness: false
        )
        fastSessions.withLock { $0[handle] = updatedDesc }
        await entry.engine.setDefaultForceUnitAccess(false)
        if let iscsi = entry.device as? ISCSIBlockDevice {
            await iscsi.setWriteThrough(false)
        }
        DaemonLog.session(
            "xvold: \(entry.targetIQN) lun \(entry.lun): kernel WriteCacheState=true verified; "
            + "enabled barrier-managed write cache (CDB FUA + SYNCHRONIZE CACHE barriers)"
        )
    }

    public func telemetryReport(_ handle: String) async throws -> IOTelemetryReport {
        guard let entry = sessions[handle] else { throw BlockDeviceError.notReady }
        let gen = await entry.engine.connectionGeneration
        return entry.engine.telemetry.snapshot(
            sessionID: handle,
            targetIQN: entry.targetIQN,
            lun: entry.lun,
            schedulerPolicy: "block-storage-engine",
            connectionGeneration: gen,
            writeThroughEnabled: entry.flushPolicy == .writeThrough
        )
    }

    private nonisolated func fastSession(_ handle: String) throws -> FastSessionDescriptor {
        guard let desc = fastSessions.withLock({ $0[handle] }) else {
            throw BlockDeviceError.notReady
        }
        return desc
    }

    public nonisolated func read(_ handle: String, offset: UInt64, length: Int) async throws -> Data {
        let (data, _) = try await readTraced(handle, offset: offset, length: length)
        return data
    }

    public nonisolated func readTraced(
        _ handle: String,
        offset: UInt64,
        length: Int,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> (Data, IORequestTrace) {
        let desc = try fastSession(handle)
        return try await timedFast(desc, "read of \(length) B at \(offset)") {
            try await desc.engine.readTraced(
                offset: offset,
                length: length,
                options: options,
                frontendReceivedNanos: frontendReceivedNanos,
                correlatedRequestID: correlatedRequestID
            )
        }
    }

    public nonisolated func write(_ handle: String, offset: UInt64, data: Data) async throws {
        _ = try await writeTraced(handle, offset: offset, data: data)
    }

    public nonisolated func write(_ handle: String, offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        _ = try await writeTraced(handle, offset: offset, data: data, options: options)
    }

    public nonisolated func writeTraced(
        _ handle: String,
        offset: UInt64,
        data: Data,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        let desc = try fastSession(handle)
        var effectiveOptions = options
        if let cap = desc.maximumWriteCommandBytes {
            // Only expand/hint single WRITE(16) transfer sizes when VPD 0xB0
            // has been probed and bounded by `maximumWriteCommandBytes`.
            // Baseline (`optimizeSequentialWrites == false`) sessions keep the
            // safe 256 KiB default instead of issuing unprobed 1 MiB WRITE(16)s.
            let entryWriteThrough = desc.runtimeState.forceWriteThrough
            var bounded = effectiveOptions ?? IOPersistenceOptions(
                forceUnitAccess: entryWriteThrough,
                preferredMaxTransferBytes: (correlatedRequestID ?? 0) > 0 ? min(1_048_576, cap) : nil
            )
            bounded.preferredMaxTransferBytes = min(bounded.preferredMaxTransferBytes ?? cap, cap)
            effectiveOptions = bounded
        }
        let trace = try await timedFast(desc, "write of \(data.count) B at \(offset)") {
            try await desc.engine.writeTraced(
                offset: offset,
                data: data,
                options: effectiveOptions,
                frontendReceivedNanos: frontendReceivedNanos,
                correlatedRequestID: correlatedRequestID
            )
        }
        if desc.trackWriteDirtiness {
            desc.runtimeState.bumpWriteGeneration()
        }
        return trace
    }

    public nonisolated func flush(_ handle: String) async throws {
        _ = try await flushTraced(handle)
    }

    public nonisolated func flushTraced(
        _ handle: String,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        // Deliberately does not advance `flushedGeneration`: this path has no
        // proof of which writes it covered relative to the counter. The worst
        // case is one redundant SYNCHRONIZE CACHE on an interval session's
        // next tick, which is cheaper than reasoning about the race.
        let desc = try fastSession(handle)
        return try await timedFast(desc, "flush") {
            try await desc.engine.flushTraced(
                options: options,
                frontendReceivedNanos: frontendReceivedNanos,
                correlatedRequestID: correlatedRequestID
            )
        }
    }

    public nonisolated func unmap(_ handle: String, descriptors: [BlockUnmapDescriptor]) async throws {
        _ = try await unmapTraced(handle, descriptors: descriptors)
    }

    public nonisolated func unmapTraced(
        _ handle: String,
        descriptors: [BlockUnmapDescriptor],
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        let desc = try fastSession(handle)
        let trace = try await timedFast(desc, "unmap of \(descriptors.count) descriptor(s)") {
            try await desc.engine.unmapTraced(
                descriptors,
                options: options,
                frontendReceivedNanos: frontendReceivedNanos,
                correlatedRequestID: correlatedRequestID
            )
        }
        if desc.trackWriteDirtiness {
            desc.runtimeState.bumpWriteGeneration()
        }
        return trace
    }

    /// Per-session I/O timing, for tests and diagnostics.
    struct IOTiming: Equatable {
        var inFlight: Int
        var peakInFlight: Int
        var slowOperations: Int
        var longestOperation: Duration
    }

    func ioTiming(_ handle: String) -> IOTiming? {
        sessions[handle].map { mergedIOTiming(handle: handle, entry: $0) }
    }

    private func mergedIOTiming(handle: String, entry: SessionEntry) -> IOTiming {
        let rt = entry.runtimeState.snapshot()
        let live = buildLiveMetrics(
            handle: handle,
            entry: entry,
            sampledAtUptimeNanos: DispatchTime.now().uptimeNanoseconds
        )
        let longestTelemetryNanos = max(
            live.counters.readLatencyMaxNanos,
            max(live.counters.writeLatencyMaxNanos, live.counters.flushLatencyMaxNanos)
        )
        let longestTelemetryDuration = Duration.nanoseconds(
            Int64(min(longestTelemetryNanos, UInt64(Int64.max)))
        )
        return IOTiming(
            inFlight: max(max(entry.inFlight, rt.inFlight), live.counters.currentInFlightCommands),
            peakInFlight: max(max(entry.peakInFlight, rt.peakInFlight), live.counters.maxInFlightCommands),
            slowOperations: live.slowOperationCount,
            longestOperation: max(max(entry.longestOperation, rt.longestOperation), longestTelemetryDuration)
        )
    }

    private nonisolated func timedFast<T: Sendable>(
        _ desc: FastSessionDescriptor,
        _ what: @autoclosure () -> String,
        _ body: () async throws -> T
    ) async throws -> T {
        let ahead = desc.runtimeState.beginTimedOperation()
        let startedNanos = DispatchTime.now().uptimeNanoseconds
        var failed = false
        defer {
            let elapsedNanos = DispatchTime.now().uptimeNanoseconds &- startedNanos
            let took = Duration.nanoseconds(Int64(min(elapsedNanos, UInt64(Int64.max))))
            desc.runtimeState.endTimedOperation(took: took, slowThreshold: slowOperationThreshold)
            if took >= slowOperationThreshold {
                DaemonLog.error("""
                    \(desc.targetIQN): slow \(what()): \(Self.milliseconds(took)) ms, \
                    \(ahead) other operation(s) in flight when it started\(failed ? ", failed" : "")
                    """)
            }
        }
        do {
            return try await body()
        } catch {
            failed = true
            throw error
        }
    }

    /// Run one operation, counting it in flight on its session while it runs;
    /// log it if it took at least `slowOperationThreshold`, with how many
    /// others were already in flight when it started. Runs on the actor, which
    /// `body`'s awaits leave free, so concurrent operations each count.
    private func timed<T: Sendable>(_ handle: String, _ what: @autoclosure () -> String,
                                    _ body: () async throws -> T) async throws -> T {
        let ahead = sessions[handle]?.inFlight ?? 0
        if sessions[handle] != nil {
            sessions[handle]!.inFlight += 1
            sessions[handle]!.peakInFlight = max(sessions[handle]!.peakInFlight, sessions[handle]!.inFlight)
        }
        let clock = ContinuousClock()
        let started = clock.now
        var failed = false
        defer {
            let took = started.duration(to: clock.now)
            if sessions[handle] != nil {
                sessions[handle]!.inFlight -= 1
                sessions[handle]!.longestOperation = max(sessions[handle]!.longestOperation, took)
                if took >= slowOperationThreshold { sessions[handle]!.slowOperations += 1 }
            }
            if took >= slowOperationThreshold {
                let target = sessions[handle]?.targetIQN ?? handle
                DaemonLog.error("""
                    \(target): slow \(what()): \(Self.milliseconds(took)) ms, \
                    \(ahead) other operation(s) in flight when it started\(failed ? ", failed" : "")
                    """)
            }
        }
        do {
            return try await body()
        } catch {
            failed = true
            throw error
        }
    }

    static func milliseconds(_ d: Duration) -> String {
        let (seconds, attoseconds) = d.components
        return String(format: "%.1f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }

    private static func durationMilliseconds(_ d: Duration) -> Double {
        let (seconds, attoseconds) = d.components
        return Double(seconds) * 1000.0 + Double(attoseconds) / 1e15
    }

    private func buildLiveMetrics(
        handle: String,
        entry: SessionEntry,
        sampledAtUptimeNanos: UInt64,
        recoveryOverride: Int? = nil
    ) -> SessionLiveMetrics {
        let rt = entry.runtimeState.snapshot()
        let path = entry.path.current
        let scsi = entry.device as? ISCSIBlockDevice
        let eng = entry.engine.telemetry.liveCounters(sampledAtUptimeNanos: sampledAtUptimeNanos)
        let counters: IOTelemetryLiveCounters
        if let scsi {
            let dev = scsi.telemetry.liveCounters(sampledAtUptimeNanos: sampledAtUptimeNanos)
            let useDevAsPrimary = eng.readOps == 0 && eng.writeOps == 0 && (dev.readOps > 0 || dev.writeOps > 0)
            if useDevAsPrimary {
                counters = dev
            } else {
                let coalescedGroups = max(eng.coalescedWriteGroupCount, dev.coalescedWriteGroupCount)
                let coalescedReqs = max(eng.coalescedWriteRequestCount, dev.coalescedWriteRequestCount)
                let fuaWrites = eng.fuaWriteCount > 0 ? eng.fuaWriteCount : dev.fuaWriteCount
                let nonFuaWrites = eng.nonFuaWriteCount > 0 ? eng.nonFuaWriteCount : dev.nonFuaWriteCount
                let flushes = max(eng.flushOps, dev.flushOps)
                let useDevFlushLatency = eng.flushLatencyCount == 0 && dev.flushLatencyCount > 0
                counters = IOTelemetryLiveCounters(
                    sampledAtUptimeNanos: sampledAtUptimeNanos,
                    readOps: eng.readOps,
                    readBytes: eng.readBytes,
                    writeOps: eng.writeOps,
                    writeBytes: eng.writeBytes,
                    flushOps: flushes,
                    currentInFlightCommands: max(eng.currentInFlightCommands, dev.currentInFlightCommands),
                    maxInFlightCommands: max(eng.maxInFlightCommands, dev.maxInFlightCommands),
                    currentInFlightBytes: max(eng.currentInFlightBytes, dev.currentInFlightBytes),
                    maxInFlightBytes: max(eng.maxInFlightBytes, dev.maxInFlightBytes),
                    readLatencyCount: eng.readLatencyCount,
                    readLatencySumNanos: eng.readLatencySumNanos,
                    readLatencyMaxNanos: max(eng.readLatencyMaxNanos, dev.readLatencyMaxNanos),
                    writeLatencyCount: eng.writeLatencyCount,
                    writeLatencySumNanos: eng.writeLatencySumNanos,
                    writeLatencyMaxNanos: max(eng.writeLatencyMaxNanos, dev.writeLatencyMaxNanos),
                    flushLatencyCount: useDevFlushLatency ? dev.flushLatencyCount : eng.flushLatencyCount,
                    flushLatencySumNanos: useDevFlushLatency ? dev.flushLatencySumNanos : eng.flushLatencySumNanos,
                    flushLatencyMaxNanos: max(eng.flushLatencyMaxNanos, dev.flushLatencyMaxNanos),
                    slowOperationCount: max(eng.slowOperationCount, dev.slowOperationCount),
                    fuaWriteCount: fuaWrites,
                    nonFuaWriteCount: nonFuaWrites,
                    cacheHitCount: eng.cacheHitCount,
                    cacheMissCount: eng.cacheMissCount,
                    coalescedWriteGroupCount: coalescedGroups,
                    coalescedWriteRequestCount: coalescedReqs,
                    backpressureWaitCount: max(eng.backpressureWaitCount, dev.backpressureWaitCount),
                    rangeConflictWaitCount: max(eng.rangeConflictWaitCount, dev.rangeConflictWaitCount),
                    alignedWriteCount: eng.alignedWriteCount,
                    partialBlockRMWCount: eng.partialBlockRMWCount
                )
            }
        } else {
            counters = eng
        }
        let gen = scsi?.connectionGenerationSnapshot
            ?? (entry.device as? NVMeBlockDevice)?.connectionGenerationSnapshot
            ?? 0
        let totalSlowOps = max(
            max(entry.slowOperations, rt.slowOperations),
            Int(min(counters.slowOperationCount, UInt64(Int.max)))
        )
        let longestMs = max(
            max(Self.durationMilliseconds(entry.longestOperation), Self.durationMilliseconds(rt.longestOperation)),
            counters.longestLatencyMs
        )
        return SessionLiveMetrics(
            handle: handle,
            targetIQN: entry.targetIQN,
            lun: entry.lun,
            backend: rt.frontend,
            linkState: rt.linkState,
            connectionGeneration: gen,
            recoveryCount: recoveryOverride ?? rt.recoveryCount,
            writeThrough: entry.flushPolicy == .writeThrough,
            barrierManagedWriteCache: rt.barrierManagedWriteCache,
            interfaceName: path?.interfaceName,
            interfaceFallbackFrom: path?.fallback?.from,
            startedAt: entry.createdAt,
            slowOperationCount: totalSlowOps,
            longestOperationMs: longestMs,
            counters: counters
        )
    }

    /// Zero-CoW, non-blocking live metrics snapshot across all active sessions.
    /// Deliberately avoids awaiting `ISCSISession`/`ISCSIBlockDevice` actors and
    /// avoids copying telemetry histogram arrays so frequent monitoring ticks
    /// have zero measurable impact on active I/O.
    public func liveSessionMetrics(
        sampledAtUptimeNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> [SessionLiveMetrics] {
        sessions.map { handle, entry in
            buildLiveMetrics(handle: handle, entry: entry, sampledAtUptimeNanos: sampledAtUptimeNanos)
        }
        .sorted { $0.handle < $1.handle }
    }

    /// Every live session with everything the diagnostics pane needs.
    public func sessionDetails() async -> [SessionInfo] {
        var out: [SessionInfo] = []
        let sampledAt = DispatchTime.now().uptimeNanoseconds
        for (handle, entry) in sessions {
            // Deliberately tolerant: a wedged session is exactly when someone
            // opens this pane, so one unavailable field must not cost them the
            // rest of the row.
            let wce = entry.cachedWriteCacheEnabled
            let blockSize = await entry.device.blockSize
            let blockCount = await entry.device.blockCount
            let recoveries = await entry.session.recoveryCount
            let negotiated = await entry.session.displayPairs
            let path = entry.path.current
            let rt = entry.runtimeState.snapshot()
            let scsi = entry.device as? ISCSIBlockDevice
            let backendTelemetry: IOTelemetryReport?
            if rt.frontend == .driverKit || scsi == nil {
                let gen = await entry.engine.connectionGeneration
                backendTelemetry = entry.engine.telemetry.snapshot(
                    sessionID: handle,
                    targetIQN: entry.targetIQN,
                    lun: entry.lun,
                    schedulerPolicy: rt.frontend == .driverKit
                        ? "driverkit-direct-coalescing"
                        : "block-storage-engine",
                    connectionGeneration: gen,
                    writeThroughEnabled: entry.flushPolicy == .writeThrough
                )
            } else {
                backendTelemetry = await scsi?.telemetryReport(targetIQN: entry.targetIQN)
            }
            let live = buildLiveMetrics(
                handle: handle,
                entry: entry,
                sampledAtUptimeNanos: sampledAt,
                recoveryOverride: recoveries
            )
            out.append(SessionInfo(
                handle: handle,
                targetIQN: entry.targetIQN,
                lun: entry.lun,
                blockSize: blockSize,
                blockCount: blockCount,
                writeCacheEnabled: wce,
                writeThrough: entry.flushPolicy == .writeThrough,
                recoveryCount: recoveries,
                negotiated: negotiated,
                interfaceName: path?.interfaceName,
                interfaceFallbackFrom: path?.fallback?.from,
                backendSchedulerPolicy: rt.frontend == .driverKit
                    ? "driverkit-direct-coalescing"
                    : scsi?.schedulerPolicy.description,
                maximumWriteCommandBytes: entry.maximumWriteCommandBytes,
                backendTelemetry: backendTelemetry,
                backend: rt.frontend,
                barrierManagedWriteCache: rt.barrierManagedWriteCache,
                startedAt: entry.createdAt,
                slowOperationCount: live.slowOperationCount,
                longestOperationMs: live.longestOperationMs,
                liveMetrics: live
            ))
        }
        return out.sorted { $0.handle < $1.handle }
    }

    /// REPORT LUNS (or the active namespace list) against an established
    /// session, for the GUI's LUN picker.
    public func reportLUNs(_ handle: String) async throws -> [LUNInfo] {
        guard let entry = sessions[handle] else { throw SessionError.notActive }
        return try await entry.session.listUnits()
    }

    /// Refuse a LUN the target does not list. READ CAPACITY alone cannot tell:
    /// a Linux LIO target (Synology, TrueNAS) answers LUN 0 with a 32 KiB
    /// placeholder ramdisk when nothing is mapped there, and that placeholder
    /// has a perfectly valid geometry — GitHub #3 attached it as a 64-block
    /// disk and offered to format it. The list is advisory where the target
    /// cannot produce one: a failed or empty REPORT LUNS lets the geometry
    /// check decide, as it always has.
    static func confirmUnitReported(_ lun: UInt64, by session: any FabricSession,
                                    isNVMe: Bool) async throws {
        guard let units = try? await session.listUnits(), !units.isEmpty else { return }
        let available = units.map(\.lun).sorted()
        guard !available.contains(lun) else { return }
        DaemonLog.session("refusing \(isNVMe ? "namespace" : "LUN") \(lun): the target reports "
                          + available.map(String.init).joined(separator: ", "))
        throw DaemonUnitError.notPresent(requested: lun, available: available, isNVMe: isNVMe)
    }

    /// Decode one 8-byte REPORT LUNS entry (SAM-2 first-level field):
    /// peripheral addressing (00b, bus 0) or flat-space addressing (01b).
    /// Entries in other formats are skipped rather than misread.
    static func lunNumber(fromReportLUNsEntry entry: Data) -> UInt64? {
        guard entry.count >= 8 else { return nil }
        let b0 = entry.u8(0)
        switch b0 & 0xC0 {
        case 0x00:
            guard b0 & 0x3F == 0 else { return nil } // multi-level: unsupported
            return UInt64(entry.u8(1))
        case 0x40:
            return (UInt64(b0 & 0x3F) << 8) | UInt64(entry.u8(1))
        default:
            return nil
        }
    }

    public func sessionHandles() -> [String] {
        Array(sessions.keys).sorted()
    }

    /// Returns the shared `BlockStorageEngine` for an active session handle.
    public func storageEngine(_ handle: String) throws -> BlockStorageEngine {
        guard let entry = sessions[handle] else { throw BlockDeviceError.notReady }
        return entry.engine
    }

    private func device(_ handle: String) throws -> any BlockDeviceBackend {
        guard let entry = sessions[handle] else { throw BlockDeviceError.notReady }
        return entry.device
    }
}

/// A filesystem session for a unit that already has one (`DaemonCore.claimedUnits`).
public struct UnitInUseError: LocalizedError, Equatable, Sendable {
    public let targetIQN: String
    public let lun: UInt64

    public var errorDescription: String? {
        "\(targetIQN) \(VolumeProtocolKind.infer(targetName: targetIQN).isNVMe ? "namespace" : "LUN") \(lun) is already attached on this Mac."
    }

    public var recoverySuggestion: String? {
        "Detach it where it is attached first — in this account or another one on this Mac. "
            + "Two attachments of one disk each write its filesystem without knowing about "
            + "the other, which corrupts it. If nothing has it attached, try again in half a "
            + "minute: an attach that failed partway lets go of it by then."
    }
}

/// Protocol plugin is declared in `VolumeProtocolKind` but has no active
/// transport/session plugin registered in this build yet.
public struct UnsupportedProtocolError: Error, LocalizedError, XVolumeErrorConvertible, Equatable, Sendable {
    public let protocolKind: VolumeProtocolKind

    public init(protocolKind: VolumeProtocolKind) {
        self.protocolKind = protocolKind
    }

    public var errorDescription: String? {
        "Protocol '\(protocolKind.rawValue)' is not yet supported in this build."
    }

    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        XVolumeError.Classification(
            code: .daemonInternal,
            description: errorDescription ?? "Unsupported protocol '\(protocolKind.rawValue)'.",
            recovery: "Configure an iSCSI or NVMe/TCP target."
        )
    }
}
