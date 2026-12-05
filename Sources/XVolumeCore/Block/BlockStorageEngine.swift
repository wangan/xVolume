//
//  BlockStorageEngine.swift
//  Reusable shared block storage engine for both FSKit (Path A) and
//  SCSIControllerDriverKit (Path B) frontends.
//
//  Provides:
//  - Unified admission control bounding concurrent request count, in-flight
//    transfer bytes, and total buffered payload memory simultaneously.
//  - Entry-order LBA range serialization for overlapping writes, partial-block
//    RMWs, unmaps, and conflicting reads/writes while allowing non-overlapping
//    ranges to execute concurrently.
//  - Strict SYNCHRONIZE CACHE (Flush) barriers that wait for prior writes and
//    prevent subsequent writes from crossing the barrier.
//  - Generation-scoped read cache coherency keyed by (deviceIdentity,
//    connectionGeneration) with immediate invalidation on writes, errors,
//    timeouts, and reconnects.
//  - Capability-gated UNMAP that never advertises support unless explicitly
//    supported and enabled by the underlying backend.
//  - End-to-end `IORequestTrace` propagation across frontend -> admission ->
//    transport -> backend -> reply.
//

import Foundation
import os

/// Thread-safe, generation-scoped block read cache.
///
/// Keyed by `(deviceIdentity, connectionGeneration)` so any connection
/// recovery or target identity change atomically invalidates prior cached blocks,
/// and any write/RMW/unmap/error invalidates overlapping block entries.
public final class GenerationScopedReadCache: Sendable {
    private struct State {
        var deviceIdentity: String
        var activeGeneration: UInt64
        var blockSize: Int
        var maxCachedBlocks: Int
        var blocks: [UInt64: Data] = [:]
        var lru = LRUOrder<UInt64>()
        var invalidationEvents: UInt64 = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(
        deviceIdentity: String,
        initialGeneration: UInt64 = 1,
        blockSize: Int = 4096,
        maxCachedBytes: Int = 8 * 1024 * 1024
    ) {
        let bs = max(512, blockSize)
        let maxBlocks = max(1, maxCachedBytes / bs)
        self.state = OSAllocatedUnfairLock(initialState: State(
            deviceIdentity: deviceIdentity,
            activeGeneration: initialGeneration,
            blockSize: bs,
            maxCachedBlocks: maxBlocks
        ))
    }

    public func configureGeometry(blockSize: Int, maxCachedBytes: Int? = nil) {
        let bs = max(512, blockSize)
        state.withLock { s in
            if s.blockSize != bs {
                let totalBytes = maxCachedBytes ?? (s.maxCachedBlocks * s.blockSize)
                s.blockSize = bs
                s.maxCachedBlocks = max(1, totalBytes / bs)
                s.blocks.removeAll()
                s.lru = LRUOrder<UInt64>()
                s.invalidationEvents &+= 1
            } else if let maxCachedBytes {
                s.maxCachedBlocks = max(1, maxCachedBytes / bs)
                while s.blocks.count > s.maxCachedBlocks, let oldest = s.lru.oldest {
                    s.lru.remove(oldest)
                    s.blocks.removeValue(forKey: oldest)
                }
            }
        }
    }

    /// Look up a contiguous aligned byte range. Returns `Data` only if every
    /// constituent block is cached under the exact `(deviceIdentity, generation)`.
    public func lookup(
        offset: UInt64,
        length: Int,
        generation: UInt64,
        deviceIdentity: String? = nil
    ) -> Data? {
        guard length > 0 else { return Data() }
        return state.withLock { s in
            if let deviceIdentity, deviceIdentity != s.deviceIdentity {
                s.deviceIdentity = deviceIdentity
                s.activeGeneration = generation
                s.blocks.removeAll()
                s.lru = LRUOrder<UInt64>()
                s.invalidationEvents &+= 1
                return nil
            }
            if generation != s.activeGeneration {
                if generation > s.activeGeneration {
                    s.activeGeneration = generation
                    s.blocks.removeAll()
                    s.lru = LRUOrder<UInt64>()
                    s.invalidationEvents &+= 1
                }
                return nil
            }
            let bs = s.blockSize
            guard bs > 0,
                  offset % UInt64(bs) == 0,
                  length % bs == 0,
                  !offset.addingReportingOverflow(UInt64(length - 1)).overflow
            else {
                return nil
            }
            let startLBA = offset / UInt64(bs)
            let blockCount = length / bs
            var out = Data(capacity: length)
            for i in 0..<blockCount {
                let lba = startLBA + UInt64(i)
                guard let blockData = s.blocks[lba] else {
                    return nil
                }
                s.lru.touch(lba)
                out.append(blockData)
            }
            return out
        }
    }

    /// Populate cache blocks for `data` at `offset` if and only if `generation`
    /// matches the current active generation (never resurrects stale generations).
    public func populate(
        offset: UInt64,
        data: Data,
        generation: UInt64,
        deviceIdentity: String? = nil
    ) {
        guard !data.isEmpty else { return }
        state.withLock { s in
            if let deviceIdentity, deviceIdentity != s.deviceIdentity {
                s.deviceIdentity = deviceIdentity
                s.activeGeneration = generation
                s.blocks.removeAll()
                s.lru = LRUOrder<UInt64>()
                s.invalidationEvents &+= 1
            }
            if generation < s.activeGeneration {
                // Reject completion from a stale connection generation.
                return
            }
            if generation > s.activeGeneration {
                s.activeGeneration = generation
                s.blocks.removeAll()
                s.lru = LRUOrder<UInt64>()
                s.invalidationEvents &+= 1
            }
            let bs = s.blockSize
            guard bs > 0,
                  offset % UInt64(bs) == 0,
                  data.count % bs == 0,
                  !offset.addingReportingOverflow(UInt64(data.count - 1)).overflow
            else {
                // If unaligned or overflowing, invalidate overlapping blocks instead of storing partial blocks.
                Self.invalidateLocked(&s, offset: offset, length: data.count)
                return
            }
            let startLBA = offset / UInt64(bs)
            let blockCount = data.count / bs
            var cursor = data.startIndex
            for i in 0..<blockCount {
                let lba = startLBA + UInt64(i)
                let slice = Data(data[cursor ..< cursor + bs])
                cursor += bs
                if s.blocks[lba] == nil && s.blocks.count >= s.maxCachedBlocks {
                    if let oldest = s.lru.oldest {
                        s.lru.remove(oldest)
                        s.blocks.removeValue(forKey: oldest)
                    }
                }
                s.blocks[lba] = slice
                s.lru.touch(lba)
            }
        }
    }

    /// Invalidate any cached block overlapping `[offset, offset + length)`.
    public func invalidate(offset: UInt64, length: Int) {
        guard length > 0 else { return }
        state.withLock { s in
            Self.invalidateLocked(&s, offset: offset, length: length)
        }
    }

    /// Advance to `newGeneration` and purge all cached blocks from older generations.
    public func invalidateAll(newGeneration: UInt64? = nil) {
        state.withLock { s in
            if let newGeneration, newGeneration > s.activeGeneration {
                s.activeGeneration = newGeneration
            }
            if !s.blocks.isEmpty {
                s.blocks.removeAll()
                s.lru = LRUOrder<UInt64>()
            }
            s.invalidationEvents &+= 1
        }
    }

    public var cachedBlockCount: Int {
        state.withLock { $0.blocks.count }
    }

    public var invalidationCount: UInt64 {
        state.withLock { $0.invalidationEvents }
    }

    private static func invalidateLocked(_ s: inout State, offset: UInt64, length: Int) {
        guard length > 0, s.blockSize > 0, !s.blocks.isEmpty else { return }
        let bs = UInt64(s.blockSize)
        let firstLBA = offset / bs
        let (rawLastByte, overflow) = offset.addingReportingOverflow(UInt64(length - 1))
        let lastByte = overflow ? UInt64.max : rawLastByte
        let lastLBA = lastByte / bs // inclusive; guaranteed >= firstLBA
        var removedAny = false
        let spanBlocks = lastLBA - firstLBA
        if spanBlocks < UInt64(s.blocks.count) {
            for lba in firstLBA ... lastLBA {
                if s.blocks.removeValue(forKey: lba) != nil {
                    s.lru.remove(lba)
                    removedAny = true
                }
            }
        } else {
            let matching = s.blocks.keys.filter { $0 >= firstLBA && $0 <= lastLBA }
            for lba in matching {
                s.blocks.removeValue(forKey: lba)
                s.lru.remove(lba)
                removedAny = true
            }
        }
        if removedAny {
            s.invalidationEvents &+= 1
        }
    }
}

/// Configuration for `BlockStorageEngine`.
public struct BlockStorageEngineConfig: Sendable, Equatable {
    public var maxInFlightRequests: Int
    public var maxInFlightReadRequests: Int?
    public var maxInFlightBytes: Int
    public var maxInFlightWriteBytes: Int?
    public var maxBufferedBytes: Int
    public var maxTransferBytes: Int
    public var enableReadCache: Bool
    public var maxReadCacheBytes: Int
    public var defaultPersistence: IOPersistenceOptions

    public init(
        maxInFlightRequests: Int = 8,
        maxInFlightReadRequests: Int? = nil,
        maxInFlightBytes: Int = 16 * 1024 * 1024,
        maxInFlightWriteBytes: Int? = nil,
        maxBufferedBytes: Int = 32 * 1024 * 1024,
        maxTransferBytes: Int = 256 * 1024,
        enableReadCache: Bool = true,
        maxReadCacheBytes: Int = 8 * 1024 * 1024,
        defaultPersistence: IOPersistenceOptions = .default
    ) {
        self.maxInFlightRequests = max(1, maxInFlightRequests)
        self.maxInFlightReadRequests = maxInFlightReadRequests.map { max(1, $0) }
        let clampedInFlightBytes = max(4096, maxInFlightBytes)
        self.maxInFlightBytes = clampedInFlightBytes
        self.maxInFlightWriteBytes = maxInFlightWriteBytes.map { max(4096, min(clampedInFlightBytes, $0)) }
        self.maxBufferedBytes = max(clampedInFlightBytes, maxBufferedBytes)
        self.maxTransferBytes = max(4096, maxTransferBytes)
        self.enableReadCache = enableReadCache
        self.maxReadCacheBytes = max(0, maxReadCacheBytes)
        self.defaultPersistence = defaultPersistence
    }
}

/// Reusable shared block storage engine consumed by both FSKit (`LUNStore` /
/// `DaemonCore`) and DriverKit (`DriverKitBridge` / `DextBridge`).
public actor BlockStorageEngine: BlockDeviceBackend {
    private final class OnceContinuation<T: Sendable>: Sendable {
        private let state: OSAllocatedUnfairLock<(@Sendable (Result<T, any Error>) -> Void)?>

        init(_ continuation: CheckedContinuation<T, any Error>) {
            self.state = OSAllocatedUnfairLock(initialState: { result in
                continuation.resume(with: result)
            })
        }

        init(_ handler: @escaping @Sendable (Result<T, any Error>) -> Void) {
            self.state = OSAllocatedUnfairLock(initialState: handler)
        }

        @discardableResult
        func resume(with result: Result<T, any Error>) -> Bool {
            let fn = state.withLock { stored -> (@Sendable (Result<T, any Error>) -> Void)? in
                let f = stored
                stored = nil
                return f
            }
            guard let fn else { return false }
            fn(result)
            return true
        }

        @discardableResult
        func resume(returning value: T) -> Bool {
            resume(with: .success(value))
        }

        @discardableResult
        func resume(throwing error: any Error) -> Bool {
            resume(with: .failure(error))
        }
    }

    private final class PayloadBox: Sendable {
        private let lock: OSAllocatedUnfairLock<Data?>
        let byteCount: Int

        init(_ data: Data) {
            self.byteCount = data.count
            self.lock = OSAllocatedUnfairLock(initialState: data)
        }

        @discardableResult
        func take() -> Data? {
            lock.withLock { storage in
                guard let data = storage else { return nil }
                storage = nil
                return data
            }
        }
    }

    private struct PreparingSlot {
        let entrySequence: UInt64
        let requestID: UInt64
        let isWriteLike: Bool
        let isFlush: Bool
        let isUnaligned: Bool
        let rawOffset: UInt64
        let rawLength: Int
        let descriptors: [BlockUnmapDescriptor]
        let deadlineNanos: UInt64?
        let timeoutLabel: String
        let initialTrace: IORequestTrace
        var reservedBufferedBytes: Int
        var payload: Data? = nil
        let resumeFailure: @Sendable (any Error) -> Void
        var prepTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private enum PendingOperation {
        case read(
            range: LBARange,
            offset: UInt64,
            length: Int,
            options: IOPersistenceOptions,
            trace: IORequestTrace,
            continuation: OnceContinuation<(Data, IORequestTrace)>
        )
        case write(
            range: LBARange,
            offset: UInt64,
            payloadBox: PayloadBox,
            options: IOPersistenceOptions,
            trace: IORequestTrace,
            continuation: OnceContinuation<IORequestTrace>
        )
        case rmw(
            range: LBARange,
            offset: UInt64,
            payloadBox: PayloadBox,
            options: IOPersistenceOptions,
            trace: IORequestTrace,
            continuation: OnceContinuation<(Int, IORequestTrace)>
        )
        case flush(
            options: IOPersistenceOptions,
            trace: IORequestTrace,
            continuation: OnceContinuation<IORequestTrace>
        )
        case unmap(
            ranges: [LBARange],
            descriptors: [BlockUnmapDescriptor],
            options: IOPersistenceOptions,
            trace: IORequestTrace,
            continuation: OnceContinuation<IORequestTrace>
        )
    }

    private struct WaitQueueEntry {
        let entrySequence: UInt64
        let requestID: UInt64
        let bufferedBytes: Int
        let inFlightCostBytes: Int
        let deadlineNanos: UInt64?
        let op: PendingOperation
        var timeoutTask: Task<Void, Never>?
        var experiencedBackpressure: Bool = false
        var experiencedRangeConflict: Bool = false

        var isWriteLike: Bool {
            switch op {
            case .write, .rmw, .unmap: return true
            case .read, .flush: return false
            }
        }

        var isFlush: Bool {
            if case .flush = op { return true }
            return false
        }

        var lbaRanges: [LBARange] {
            switch op {
            case .read(let r, _, _, _, _, _): return [r]
            case .write(let r, _, _, _, _, _): return [r]
            case .rmw(let r, _, _, _, _, _): return [r]
            case .flush: return []
            case .unmap(let ranges, _, _, _, _): return ranges
            }
        }

        var entryWaitStartNanos: UInt64 {
            switch op {
            case .read(_, _, _, _, let t, _): return t.frontendReceivedNanos
            case .write(_, _, _, _, let t, _): return t.frontendReceivedNanos
            case .rmw(_, _, _, _, let t, _): return t.frontendReceivedNanos
            case .flush(_, let t, _): return t.frontendReceivedNanos
            case .unmap(_, _, _, let t, _): return t.frontendReceivedNanos
            }
        }

        var timeout: Duration? {
            switch op {
            case .read(_, _, _, let opts, _, _): return opts.timeout
            case .write(_, _, _, let opts, _, _): return opts.timeout
            case .rmw(_, _, _, let opts, _, _): return opts.timeout
            case .flush(let opts, _, _): return opts.timeout
            case .unmap(_, _, let opts, _, _): return opts.timeout
            }
        }

        var timeoutLabel: String {
            switch op {
            case .read(_, let offset, let length, _, _, _):
                return "read(\(length)B @ \(offset))"
            case .write(_, let offset, let box, _, _, _):
                return "write(\(box.byteCount)B @ \(offset))"
            case .rmw(_, let offset, let box, _, _, _):
                return "rmw(\(box.byteCount)B @ \(offset))"
            case .flush:
                return "flush"
            case .unmap(_, let descriptors, _, _, _):
                return "unmap(\(descriptors.count) descriptors)"
            }
        }

        var initialTrace: IORequestTrace {
            switch op {
            case .read(_, _, _, _, let t, _): return t
            case .write(_, _, _, _, let t, _): return t
            case .rmw(_, _, _, _, let t, _): return t
            case .flush(_, let t, _): return t
            case .unmap(_, _, _, let t, _): return t
            }
        }

        func releasePayload() {
            switch op {
            case .write(_, _, let box, _, _, _):
                _ = box.take()
            case .rmw(_, _, let box, _, _, _):
                _ = box.take()
            case .read, .flush, .unmap:
                break
            }
        }

        func resumeFailure(_ error: any Error) {
            releasePayload()
            switch op {
            case .read(_, _, _, _, _, let cont):
                cont.resume(throwing: error)
            case .write(_, _, _, _, _, let cont):
                cont.resume(throwing: error)
            case .rmw(_, _, _, _, _, let cont):
                cont.resume(throwing: error)
            case .flush(_, _, let cont):
                cont.resume(throwing: error)
            case .unmap(_, _, _, _, let cont):
                cont.resume(throwing: error)
            }
        }
    }

    private struct ActiveSlot {
        let entrySequence: UInt64
        let requestID: UInt64
        let ranges: [LBARange]
        let isWriteLike: Bool
        let isFlush: Bool
        let inFlightCostBytes: Int
        var bufferedBytes: Int
        let op: PendingOperation
        var backendTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var abandonedByCaller: Bool = false
    }

    public nonisolated let deviceIdentity: String
    public nonisolated let config: BlockStorageEngineConfig
    public nonisolated let telemetry: IOTelemetryRecorder
    public nonisolated let readCache: GenerationScopedReadCache

    private let backend: any BlockDeviceBackend
    private var defaultForceUnitAccessOverride: Bool? = nil
    private var cachedBlockSize: Int = 0
    private var cachedBlockCount: UInt64 = 0
    private var geometryLoaded: Bool = false

    private var nextRequestID: UInt64 = 1
    private var nextEntrySequence: UInt64 = 1
    private var lastObservedBackendGeneration: UInt64 = 1
    private var cacheEpoch: UInt64 = 1

    private var preparingSlots: [UInt64: PreparingSlot] = [:]
    private var liveEntrySequences: Set<UInt64> = []
    private var cancelledEntrySequences: Set<UInt64> = []
    private var waitQueue: [WaitQueueEntry] = []
    private var activeSlots: [UInt64: ActiveSlot] = [:]
    private var currentInFlightRequests: Int = 0
    private var currentInFlightWriteRequests: Int = 0
    private var currentInFlightReadRequests: Int = 0
    private var currentInFlightBytes: Int = 0
    private var currentInFlightWriteBytes: Int = 0
    private var currentBufferedBytes: Int = 0
    private var peakBufferedBytes: Int = 0

    private var effectiveMaxWriteBytes: Int {
        config.maxInFlightWriteBytes.map { max(4096, min(config.maxInFlightBytes, $0)) }
            ?? config.maxInFlightBytes
    }

    public init(
        backend: any BlockDeviceBackend,
        deviceIdentity: String = "default-lun",
        config: BlockStorageEngineConfig = BlockStorageEngineConfig(),
        telemetry: IOTelemetryRecorder = IOTelemetryRecorder()
    ) {
        self.backend = backend
        self.deviceIdentity = deviceIdentity
        self.config = config
        self.telemetry = telemetry
        self.readCache = GenerationScopedReadCache(
            deviceIdentity: deviceIdentity,
            initialGeneration: 1,
            blockSize: 4096,
            maxCachedBytes: config.enableReadCache ? config.maxReadCacheBytes : 0
        )
    }

    public var inFlightRequestCount: Int { currentInFlightRequests }
    public var inFlightWriteRequestCount: Int { currentInFlightWriteRequests }
    public var inFlightReadRequestCount: Int { currentInFlightReadRequests }
    public var inFlightByteCount: Int { currentInFlightBytes }
    public var inFlightWriteByteCount: Int { currentInFlightWriteBytes }
    public var bufferedByteCount: Int { currentBufferedBytes }
    public var maxObservedBufferedBytes: Int { peakBufferedBytes }
    public var queuedRequestCount: Int { waitQueue.count }

    public var connectionGeneration: UInt64 {
        get async {
            let gen = await backend.connectionGeneration
            syncGeneration(gen)
            return gen
        }
    }

    /// Returns both the raw backend connection generation (for traces/checks)
    /// and the monotonic `cacheEpoch` (for `readCache.lookup` / `populate`) so
    /// `noteTransportReconnected()` never advances `readCache.activeGeneration`
    /// past the generation passed to lookups and populates.
    private func effectiveGenerations() async -> (backendGen: UInt64, cacheGen: UInt64) {
        let gen = await backend.connectionGeneration
        syncGeneration(gen)
        return (gen, cacheEpoch)
    }

    private func syncGeneration(_ gen: UInt64) {
        if gen != lastObservedBackendGeneration {
            lastObservedBackendGeneration = gen
            cacheEpoch = max(gen, cacheEpoch &+ 1)
            readCache.invalidateAll(newGeneration: cacheEpoch)
            telemetry.recordCacheInvalidation()
        }
    }

    /// Explicitly notify the engine that a transport reconnect or recovery event occurred,
    /// invalidating any generation-scoped read cache immediately.
    public func noteTransportReconnected() async {
        let backendGen = await backend.connectionGeneration
        lastObservedBackendGeneration = backendGen
        cacheEpoch = max(backendGen, cacheEpoch &+ 1)
        readCache.invalidateAll(newGeneration: cacheEpoch)
        telemetry.recordCacheInvalidation()
    }

    public func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
        if geometryLoaded {
            return (cachedBlockSize, cachedBlockCount)
        }
        let (bs, count) = try await backend.readCapacity()
        cachedBlockSize = bs
        cachedBlockCount = count
        geometryLoaded = true
        if config.enableReadCache {
            readCache.configureGeometry(blockSize: bs, maxCachedBytes: config.maxReadCacheBytes)
        }
        return (bs, count)
    }

    public var blockSize: Int {
        get async {
            geometryLoaded ? cachedBlockSize : ((try? await readCapacity().blockSize) ?? 0)
        }
    }

    public var blockCount: UInt64 {
        get async {
            geometryLoaded ? cachedBlockCount : ((try? await readCapacity().blockCount) ?? 0)
        }
    }

    public func writeCacheEnabled() async throws -> Bool? {
        try await backend.writeCacheEnabled()
    }

    public func unmapCapability() async throws -> BlockUnmapCapability {
        try await backend.unmapCapability()
    }

    private var effectiveDefaultPersistence: IOPersistenceOptions {
        guard let override = defaultForceUnitAccessOverride else {
            return config.defaultPersistence
        }
        var updated = config.defaultPersistence
        updated.forceUnitAccess = override
        return updated
    }

    /// Overrides the fallback `forceUnitAccess` option used when callers omit
    /// explicit `IOPersistenceOptions`.
    public func setDefaultForceUnitAccess(_ enabled: Bool) {
        defaultForceUnitAccessOverride = enabled
    }

    // MARK: - BlockDeviceBackend Conformance

    public func read(offset: UInt64, length: Int) async throws -> Data {
        let (data, _) = try await readTraced(
            offset: offset,
            length: length,
            options: effectiveDefaultPersistence
        )
        return data
    }

    public func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data {
        let (data, _) = try await readTraced(
            offset: offset,
            length: length,
            options: options
        )
        return data
    }

    public func write(offset: UInt64, data: Data) async throws {
        _ = try await writeTraced(
            offset: offset,
            data: data,
            options: effectiveDefaultPersistence
        )
    }

    public func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        _ = try await writeTraced(offset: offset, data: data, options: options)
    }

    public func flush() async throws {
        _ = try await flushTraced(options: effectiveDefaultPersistence)
    }

    public func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
        _ = try await unmapTraced(descriptors, options: effectiveDefaultPersistence)
    }

    // MARK: - Traced Entry Points

    private static func durationToNanos(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        if seconds <= 0 && attoseconds <= 0 {
            return 0
        }
        let secNanos = UInt64(max(0, seconds)) &* 1_000_000_000
        let attoNanos = UInt64(max(0, attoseconds) / 1_000_000_000)
        return secNanos &+ attoNanos
    }

    private static func computeDeadlineNanos(receivedAt: UInt64, timeout: Duration?) -> UInt64? {
        guard let timeout else { return nil }
        return receivedAt &+ durationToNanos(timeout)
    }

    private static func checkDeadline(
        _ deadlineNanos: UInt64?,
        label: String,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) throws {
        if let deadlineNanos, now >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(label)
        }
    }

    private func startTimeoutTask(
        entrySequence: UInt64,
        timeout: Duration,
        label: String
    ) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self.handleOperationTimeout(entrySequence: entrySequence, label: label)
        }
    }

    public func readTraced(
        offset: UInt64,
        length: Int,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> (Data, IORequestTrace) {
        let receivedAt = frontendReceivedNanos ?? DispatchTime.now().uptimeNanoseconds
        let opts = options ?? effectiveDefaultPersistence
        let timeoutLabel = "read(\(length)B @ \(offset))"
        let deadlineNanos = Self.computeDeadlineNanos(receivedAt: receivedAt, timeout: opts.timeout)

        try Task.checkCancellation()
        if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(timeoutLabel)
        }
        let initialBuffered = max(0, length)
        try validateSubmissionBudget(bufferedBytes: initialBuffered, inFlightCostBytes: initialBuffered)

        let reqID = allocateRequestID(correlated: correlatedRequestID)
        let entrySeq = allocateEntrySequence()
        reserveBufferedBytes(initialBuffered)

        let initialTrace = IORequestTrace(
            requestID: reqID,
            entrySequence: entrySeq,
            connectionGeneration: lastObservedBackendGeneration,
            kind: .read,
            byteOffset: offset,
            byteLength: max(0, length),
            fua: opts.forceUnitAccess,
            frontendReceivedNanos: receivedAt
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rawContinuation in
                let continuation = OnceContinuation(rawContinuation)
                if cancelledEntrySequences.remove(entrySeq) != nil || Task.isCancelled {
                    retireEntrySequence(entrySeq)
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: CancellationError())
                    drainQueue()
                    return
                }
                if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: BlockDeviceError.operationTimedOut(timeoutLabel))
                    drainQueue()
                    return
                }
                let timeoutTask = opts.timeout.map {
                    startTimeoutTask(entrySequence: entrySeq, timeout: $0, label: timeoutLabel)
                }
                preparingSlots[entrySeq] = PreparingSlot(
                    entrySequence: entrySeq,
                    requestID: reqID,
                    isWriteLike: false,
                    isFlush: false,
                    isUnaligned: false,
                    rawOffset: offset,
                    rawLength: initialBuffered,
                    descriptors: [],
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    initialTrace: initialTrace,
                    reservedBufferedBytes: initialBuffered,
                    resumeFailure: { error in
                        continuation.resume(throwing: error)
                    },
                    prepTask: nil,
                    timeoutTask: timeoutTask
                )
                let task = Task {
                    await self.prepareAndEnqueueRead(
                        entrySequence: entrySeq,
                        requestID: reqID,
                        offset: offset,
                        length: length,
                        options: opts,
                        receivedAt: receivedAt,
                        deadlineNanos: deadlineNanos,
                        timeoutLabel: timeoutLabel,
                        continuation: continuation
                    )
                }
                preparingSlots[entrySeq]?.prepTask = task
            }
        } onCancel: {
            Task {
                await self.handleCallerCancellation(entrySequence: entrySeq)
            }
        }
    }

    private func prepareAndEnqueueRead(
        entrySequence: UInt64,
        requestID: UInt64,
        offset: UInt64,
        length: Int,
        options: IOPersistenceOptions,
        receivedAt: UInt64,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        continuation: OnceContinuation<(Data, IORequestTrace)>
    ) async {
        let bs: Int
        let count: UInt64
        let gen: UInt64
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            (bs, count) = try await readCapacity()
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            try Self.validateAligned(offset: offset, length: length, blockSize: bs, capacity: count)
            gen = await connectionGeneration
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if cancelledEntrySequences.remove(entrySequence) != nil {
                throw CancellationError()
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        guard let prep = preparingSlots.removeValue(forKey: entrySequence) else {
            return
        }

        telemetry.recordReadRequest(bytes: length)
        let range = LBARange(
            startLBA: offset / UInt64(bs),
            blockCount: UInt32(length / bs)
        )
        let initialTrace = IORequestTrace(
            requestID: requestID,
            entrySequence: entrySequence,
            connectionGeneration: gen,
            kind: .read,
            byteOffset: offset,
            byteLength: length,
            fua: false,
            frontendReceivedNanos: receivedAt
        )

        if length == 0 {
            prep.timeoutTask?.cancel()
            releaseBufferedBytes(prep.reservedBufferedBytes)
            let now = DispatchTime.now().uptimeNanoseconds
            let doneTrace = IORequestTrace(
                requestID: requestID,
                entrySequence: entrySequence,
                connectionGeneration: gen,
                kind: .read,
                byteOffset: offset,
                byteLength: 0,
                fua: false,
                frontendReceivedNanos: receivedAt,
                schedulerAdmittedNanos: now,
                transportDispatchedNanos: now,
                backendCompletedNanos: now,
                frontendRepliedNanos: now
            )
            telemetry.recordRequestTrace(doneTrace, updateDistributions: true)
            continuation.resume(returning: (Data(), doneTrace))
            drainQueue()
            return
        }

        let entry = WaitQueueEntry(
            entrySequence: entrySequence,
            requestID: requestID,
            bufferedBytes: length,
            inFlightCostBytes: length,
            deadlineNanos: deadlineNanos,
            op: .read(
                range: range,
                offset: offset,
                length: length,
                options: options,
                trace: initialTrace,
                continuation: continuation
            ),
            timeoutTask: prep.timeoutTask
        )
        enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
    }

    public func writeTraced(
        offset: UInt64,
        data: Data,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        let receivedAt = frontendReceivedNanos ?? DispatchTime.now().uptimeNanoseconds
        let opts = options ?? effectiveDefaultPersistence
        let timeoutLabel = "write(\(data.count)B @ \(offset))"
        let deadlineNanos = Self.computeDeadlineNanos(receivedAt: receivedAt, timeout: opts.timeout)

        try Task.checkCancellation()
        if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(timeoutLabel)
        }
        let initialBuffered = data.count
        try validateSubmissionBudget(
            bufferedBytes: initialBuffered,
            inFlightCostBytes: initialBuffered,
            isWriteLike: true
        )

        let reqID = allocateRequestID(correlated: correlatedRequestID)
        let entrySeq = allocateEntrySequence()
        reserveBufferedBytes(initialBuffered)

        let initialTrace = IORequestTrace(
            requestID: reqID,
            entrySequence: entrySeq,
            connectionGeneration: lastObservedBackendGeneration,
            kind: .write,
            byteOffset: offset,
            byteLength: data.count,
            fua: opts.forceUnitAccess,
            frontendReceivedNanos: receivedAt
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rawContinuation in
                let continuation = OnceContinuation(rawContinuation)
                if cancelledEntrySequences.remove(entrySeq) != nil || Task.isCancelled {
                    retireEntrySequence(entrySeq)
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: CancellationError())
                    drainQueue()
                    return
                }
                if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: BlockDeviceError.operationTimedOut(timeoutLabel))
                    drainQueue()
                    return
                }
                let timeoutTask = opts.timeout.map {
                    startTimeoutTask(entrySequence: entrySeq, timeout: $0, label: timeoutLabel)
                }
                let byteCount = data.count
                preparingSlots[entrySeq] = PreparingSlot(
                    entrySequence: entrySeq,
                    requestID: reqID,
                    isWriteLike: true,
                    isFlush: false,
                    isUnaligned: false,
                    rawOffset: offset,
                    rawLength: byteCount,
                    descriptors: [],
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    initialTrace: initialTrace,
                    reservedBufferedBytes: initialBuffered,
                    payload: data,
                    resumeFailure: { error in
                        continuation.resume(throwing: error)
                    },
                    prepTask: nil,
                    timeoutTask: timeoutTask
                )
                let task = Task {
                    await self.prepareAndEnqueueWrite(
                        entrySequence: entrySeq,
                        requestID: reqID,
                        offset: offset,
                        byteCount: byteCount,
                        options: opts,
                        receivedAt: receivedAt,
                        deadlineNanos: deadlineNanos,
                        timeoutLabel: timeoutLabel,
                        continuation: continuation
                    )
                }
                preparingSlots[entrySeq]?.prepTask = task
            }
        } onCancel: {
            Task {
                await self.handleCallerCancellation(entrySequence: entrySeq)
            }
        }
    }

    private func prepareAndEnqueueWrite(
        entrySequence: UInt64,
        requestID: UInt64,
        offset: UInt64,
        byteCount: Int,
        options: IOPersistenceOptions,
        receivedAt: UInt64,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        let bs: Int
        let count: UInt64
        let gen: UInt64
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            (bs, count) = try await readCapacity()
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            try Self.validateAligned(offset: offset, length: byteCount, blockSize: bs, capacity: count)
            gen = await connectionGeneration
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if cancelledEntrySequences.remove(entrySequence) != nil {
                throw CancellationError()
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        guard let prep = preparingSlots.removeValue(forKey: entrySequence),
              let data = prep.payload else {
            return
        }

        telemetry.recordWriteRequest(bytes: data.count, isRMW: false)
        let range = LBARange(
            startLBA: offset / UInt64(bs),
            blockCount: UInt32(data.count / bs)
        )
        let initialTrace = IORequestTrace(
            requestID: requestID,
            entrySequence: entrySequence,
            connectionGeneration: gen,
            kind: .write,
            byteOffset: offset,
            byteLength: data.count,
            fua: options.forceUnitAccess,
            frontendReceivedNanos: receivedAt
        )

        // Immediately invalidate overlapping read cache entries upon write submission
        // so concurrent or subsequent reads cannot observe pre-write cached data.
        if config.enableReadCache && !data.isEmpty {
            readCache.invalidate(offset: offset, length: data.count)
        }

        if data.isEmpty {
            prep.timeoutTask?.cancel()
            releaseBufferedBytes(prep.reservedBufferedBytes)
            let now = DispatchTime.now().uptimeNanoseconds
            let doneTrace = IORequestTrace(
                requestID: requestID,
                entrySequence: entrySequence,
                connectionGeneration: gen,
                kind: .write,
                byteOffset: offset,
                byteLength: 0,
                fua: options.forceUnitAccess,
                frontendReceivedNanos: receivedAt,
                schedulerAdmittedNanos: now,
                transportDispatchedNanos: now,
                backendCompletedNanos: now,
                frontendRepliedNanos: now
            )
            telemetry.recordRequestTrace(doneTrace, updateDistributions: true)
            continuation.resume(returning: doneTrace)
            drainQueue()
            return
        }

        let entry = WaitQueueEntry(
            entrySequence: entrySequence,
            requestID: requestID,
            bufferedBytes: data.count,
            inFlightCostBytes: data.count,
            deadlineNanos: deadlineNanos,
            op: .write(
                range: range,
                offset: offset,
                payloadBox: PayloadBox(data),
                options: options,
                trace: initialTrace,
                continuation: continuation
            ),
            timeoutTask: prep.timeoutTask
        )
        enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
    }

    @discardableResult
    public func writeUnalignedTraced(
        offset: UInt64,
        data: Data,
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> (Int, IORequestTrace) {
        let receivedAt = frontendReceivedNanos ?? DispatchTime.now().uptimeNanoseconds
        let opts = options ?? effectiveDefaultPersistence
        let timeoutLabel = "rmw(\(data.count)B @ \(offset))"
        let deadlineNanos = Self.computeDeadlineNanos(receivedAt: receivedAt, timeout: opts.timeout)

        try Task.checkCancellation()
        if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(timeoutLabel)
        }
        let initialBuffered: Int
        let initialInFlight: Int
        if geometryLoaded && cachedBlockSize > 0 {
            let aligner = BlockAligner(
                blockSize: UInt64(cachedBlockSize),
                capacity: UInt64(cachedBlockSize) * cachedBlockCount
            )
            if let plan = aligner.plan(offset: offset, length: data.count) {
                initialBuffered = plan.isExact ? plan.count : (plan.count + plan.alignedLength)
                initialInFlight = plan.isExact ? plan.count : plan.alignedLength
            } else {
                initialBuffered = 0
                initialInFlight = 0
            }
        } else {
            initialBuffered = data.count
            initialInFlight = data.count
        }
        try validateSubmissionBudget(
            bufferedBytes: initialBuffered,
            inFlightCostBytes: initialInFlight,
            isWriteLike: true
        )

        let reqID = allocateRequestID(correlated: correlatedRequestID)
        let entrySeq = allocateEntrySequence()
        reserveBufferedBytes(initialBuffered)

        let initialTrace = IORequestTrace(
            requestID: reqID,
            entrySequence: entrySeq,
            connectionGeneration: lastObservedBackendGeneration,
            kind: .rmw,
            byteOffset: offset,
            byteLength: data.count,
            fua: opts.forceUnitAccess,
            frontendReceivedNanos: receivedAt
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rawContinuation in
                let continuation = OnceContinuation(rawContinuation)
                if cancelledEntrySequences.remove(entrySeq) != nil || Task.isCancelled {
                    retireEntrySequence(entrySeq)
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: CancellationError())
                    drainQueue()
                    return
                }
                if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    releaseBufferedBytes(initialBuffered)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: BlockDeviceError.operationTimedOut(timeoutLabel))
                    drainQueue()
                    return
                }
                let timeoutTask = opts.timeout.map {
                    startTimeoutTask(entrySequence: entrySeq, timeout: $0, label: timeoutLabel)
                }
                let byteCount = data.count
                preparingSlots[entrySeq] = PreparingSlot(
                    entrySequence: entrySeq,
                    requestID: reqID,
                    isWriteLike: true,
                    isFlush: false,
                    isUnaligned: true,
                    rawOffset: offset,
                    rawLength: byteCount,
                    descriptors: [],
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    initialTrace: initialTrace,
                    reservedBufferedBytes: initialBuffered,
                    payload: data,
                    resumeFailure: { error in
                        continuation.resume(throwing: error)
                    },
                    prepTask: nil,
                    timeoutTask: timeoutTask
                )
                let task = Task {
                    await self.prepareAndEnqueueWriteUnaligned(
                        entrySequence: entrySeq,
                        requestID: reqID,
                        offset: offset,
                        byteCount: byteCount,
                        options: opts,
                        receivedAt: receivedAt,
                        deadlineNanos: deadlineNanos,
                        timeoutLabel: timeoutLabel,
                        continuation: continuation
                    )
                }
                preparingSlots[entrySeq]?.prepTask = task
            }
        } onCancel: {
            Task {
                await self.handleCallerCancellation(entrySequence: entrySeq)
            }
        }
    }

    private func prepareAndEnqueueWriteUnaligned(
        entrySequence: UInt64,
        requestID: UInt64,
        offset: UInt64,
        byteCount: Int,
        options: IOPersistenceOptions,
        receivedAt: UInt64,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        continuation: OnceContinuation<(Int, IORequestTrace)>
    ) async {
        let bs: Int
        let count: UInt64
        let gen: UInt64
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            (bs, count) = try await readCapacity()
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            gen = await connectionGeneration
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if cancelledEntrySequences.remove(entrySequence) != nil {
                throw CancellationError()
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        let capacityBytes = UInt64(bs) * count
        let aligner = BlockAligner(blockSize: UInt64(bs), capacity: capacityBytes)
        guard let plan = aligner.plan(offset: offset, length: byteCount) else {
            guard var prep = preparingSlots.removeValue(forKey: entrySequence) else { return }
            prep.payload = nil
            prep.timeoutTask?.cancel()
            releaseBufferedBytes(prep.reservedBufferedBytes)
            let now = DispatchTime.now().uptimeNanoseconds
            let trace = IORequestTrace(
                requestID: requestID,
                entrySequence: entrySequence,
                connectionGeneration: gen,
                kind: .rmw,
                byteOffset: offset,
                byteLength: 0,
                fua: options.forceUnitAccess,
                frontendReceivedNanos: receivedAt,
                schedulerAdmittedNanos: now,
                transportDispatchedNanos: now,
                backendCompletedNanos: now,
                frontendRepliedNanos: now
            )
            continuation.resume(returning: (0, trace))
            drainQueue()
            return
        }

        guard let reservedBufferedBytes = preparingSlots[entrySequence]?.reservedBufferedBytes else { return }
        let requiredBufferedBytes = plan.isExact ? plan.count : (plan.count + plan.alignedLength)
        let requiredInFlightBytes = plan.isExact ? plan.count : plan.alignedLength
        let extraBytes = max(0, requiredBufferedBytes - reservedBufferedBytes)
        do {
            if requiredBufferedBytes > config.maxBufferedBytes {
                telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
                throw IOSchedulerError.bufferBudgetExceeded(requested: requiredBufferedBytes, limit: config.maxBufferedBytes)
            }
            let writeByteLimit = effectiveMaxWriteBytes
            if requiredInFlightBytes > writeByteLimit {
                telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
                throw IOSchedulerError.bufferBudgetExceeded(requested: requiredInFlightBytes, limit: writeByteLimit)
            }
            if extraBytes > 0 && (currentBufferedBytes + extraBytes) > config.maxBufferedBytes {
                telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
                throw IOSchedulerError.bufferBudgetExceeded(
                    requested: currentBufferedBytes + extraBytes,
                    limit: config.maxBufferedBytes
                )
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        guard var prep = preparingSlots.removeValue(forKey: entrySequence),
              let data = prep.payload else { return }
        prep.payload = nil
        let payload = plan.count == data.count ? data : Data(data.prefix(plan.count))

        let range = LBARange(
            startLBA: plan.alignedOffset / UInt64(bs),
            blockCount: UInt32(plan.alignedLength / bs)
        )
        if config.enableReadCache {
            readCache.invalidate(offset: plan.alignedOffset, length: plan.alignedLength)
        }

        if plan.isExact {
            telemetry.recordWriteRequest(bytes: payload.count, isRMW: false)
            let initialTrace = IORequestTrace(
                requestID: requestID,
                entrySequence: entrySequence,
                connectionGeneration: gen,
                kind: .write,
                byteOffset: plan.alignedOffset,
                byteLength: payload.count,
                fua: options.forceUnitAccess,
                frontendReceivedNanos: receivedAt
            )
            let writeCont = OnceContinuation<IORequestTrace> { result in
                switch result {
                case .success(let trace):
                    continuation.resume(returning: (plan.count, trace))
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            let entry = WaitQueueEntry(
                entrySequence: entrySequence,
                requestID: requestID,
                bufferedBytes: payload.count,
                inFlightCostBytes: payload.count,
                deadlineNanos: deadlineNanos,
                op: .write(
                    range: range,
                    offset: plan.alignedOffset,
                    payloadBox: PayloadBox(payload),
                    options: options,
                    trace: initialTrace,
                    continuation: writeCont
                ),
                timeoutTask: prep.timeoutTask
            )
            enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
            return
        }

        telemetry.recordWriteRequest(bytes: plan.count, isRMW: true)
        let initialTrace = IORequestTrace(
            requestID: requestID,
            entrySequence: entrySequence,
            connectionGeneration: gen,
            kind: .rmw,
            byteOffset: offset,
            byteLength: plan.count,
            fua: options.forceUnitAccess,
            frontendReceivedNanos: receivedAt
        )

        let entry = WaitQueueEntry(
            entrySequence: entrySequence,
            requestID: requestID,
            bufferedBytes: requiredBufferedBytes,
            inFlightCostBytes: requiredInFlightBytes,
            deadlineNanos: deadlineNanos,
            op: .rmw(
                range: range,
                offset: offset,
                payloadBox: PayloadBox(payload),
                options: options,
                trace: initialTrace,
                continuation: continuation
            ),
            timeoutTask: prep.timeoutTask
        )
        enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
    }

    public func flushTraced(
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        let receivedAt = frontendReceivedNanos ?? DispatchTime.now().uptimeNanoseconds
        let opts = options ?? effectiveDefaultPersistence
        let timeoutLabel = "flush"
        let deadlineNanos = Self.computeDeadlineNanos(receivedAt: receivedAt, timeout: opts.timeout)

        try Task.checkCancellation()
        if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(timeoutLabel)
        }

        let reqID = allocateRequestID(correlated: correlatedRequestID)
        let entrySeq = allocateEntrySequence()
        let initialTrace = IORequestTrace(
            requestID: reqID,
            entrySequence: entrySeq,
            connectionGeneration: lastObservedBackendGeneration,
            kind: .flush,
            byteOffset: 0,
            byteLength: 0,
            fua: true,
            frontendReceivedNanos: receivedAt
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rawContinuation in
                let continuation = OnceContinuation(rawContinuation)
                if cancelledEntrySequences.remove(entrySeq) != nil || Task.isCancelled {
                    retireEntrySequence(entrySeq)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: CancellationError())
                    drainQueue()
                    return
                }
                if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: BlockDeviceError.operationTimedOut(timeoutLabel))
                    drainQueue()
                    return
                }
                let timeoutTask = opts.timeout.map {
                    startTimeoutTask(entrySequence: entrySeq, timeout: $0, label: timeoutLabel)
                }
                preparingSlots[entrySeq] = PreparingSlot(
                    entrySequence: entrySeq,
                    requestID: reqID,
                    isWriteLike: false,
                    isFlush: true,
                    isUnaligned: false,
                    rawOffset: 0,
                    rawLength: 0,
                    descriptors: [],
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    initialTrace: initialTrace,
                    reservedBufferedBytes: 0,
                    resumeFailure: { error in
                        continuation.resume(throwing: error)
                    },
                    prepTask: nil,
                    timeoutTask: timeoutTask
                )
                let task = Task {
                    await self.prepareAndEnqueueFlush(
                        entrySequence: entrySeq,
                        requestID: reqID,
                        options: opts,
                        receivedAt: receivedAt,
                        deadlineNanos: deadlineNanos,
                        timeoutLabel: timeoutLabel,
                        continuation: continuation
                    )
                }
                preparingSlots[entrySeq]?.prepTask = task
            }
        } onCancel: {
            Task {
                await self.handleCallerCancellation(entrySequence: entrySeq)
            }
        }
    }

    private func prepareAndEnqueueFlush(
        entrySequence: UInt64,
        requestID: UInt64,
        options: IOPersistenceOptions,
        receivedAt: UInt64,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        let gen: UInt64
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            gen = await connectionGeneration
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if cancelledEntrySequences.remove(entrySequence) != nil {
                throw CancellationError()
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        guard let prep = preparingSlots.removeValue(forKey: entrySequence) else {
            return
        }

        let initialTrace = IORequestTrace(
            requestID: requestID,
            entrySequence: entrySequence,
            connectionGeneration: gen,
            kind: .flush,
            byteOffset: 0,
            byteLength: 0,
            fua: true,
            frontendReceivedNanos: receivedAt
        )

        let entry = WaitQueueEntry(
            entrySequence: entrySequence,
            requestID: requestID,
            bufferedBytes: 0,
            inFlightCostBytes: 0,
            deadlineNanos: deadlineNanos,
            op: .flush(
                options: options,
                trace: initialTrace,
                continuation: continuation
            ),
            timeoutTask: prep.timeoutTask
        )
        enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
    }

    public func unmapTraced(
        _ descriptors: [BlockUnmapDescriptor],
        options: IOPersistenceOptions? = nil,
        frontendReceivedNanos: UInt64? = nil,
        correlatedRequestID: UInt64? = nil
    ) async throws -> IORequestTrace {
        let receivedAt = frontendReceivedNanos ?? DispatchTime.now().uptimeNanoseconds
        let opts = options ?? effectiveDefaultPersistence
        let timeoutLabel = "unmap(\(descriptors.count) descriptors)"
        let deadlineNanos = Self.computeDeadlineNanos(receivedAt: receivedAt, timeout: opts.timeout)

        try Task.checkCancellation()
        if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            throw BlockDeviceError.operationTimedOut(timeoutLabel)
        }
        let descBufferedBytes = descriptors.count * 16
        try validateSubmissionBudget(bufferedBytes: descBufferedBytes, inFlightCostBytes: 0)

        let reqID = allocateRequestID(correlated: correlatedRequestID)
        let entrySeq = allocateEntrySequence()
        reserveBufferedBytes(descBufferedBytes)

        let initialTrace = IORequestTrace(
            requestID: reqID,
            entrySequence: entrySeq,
            connectionGeneration: lastObservedBackendGeneration,
            kind: .unmap,
            byteOffset: 0,
            byteLength: 0,
            fua: true,
            frontendReceivedNanos: receivedAt
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rawContinuation in
                let continuation = OnceContinuation(rawContinuation)
                if cancelledEntrySequences.remove(entrySeq) != nil || Task.isCancelled {
                    retireEntrySequence(entrySeq)
                    releaseBufferedBytes(descBufferedBytes)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: CancellationError())
                    drainQueue()
                    return
                }
                if let deadlineNanos, DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                    releaseBufferedBytes(descBufferedBytes)
                    recordAbortedTrace(initialTrace)
                    continuation.resume(throwing: BlockDeviceError.operationTimedOut(timeoutLabel))
                    drainQueue()
                    return
                }
                let timeoutTask = opts.timeout.map {
                    startTimeoutTask(entrySequence: entrySeq, timeout: $0, label: timeoutLabel)
                }
                preparingSlots[entrySeq] = PreparingSlot(
                    entrySequence: entrySeq,
                    requestID: reqID,
                    isWriteLike: true,
                    isFlush: false,
                    isUnaligned: false,
                    rawOffset: 0,
                    rawLength: 0,
                    descriptors: descriptors,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    initialTrace: initialTrace,
                    reservedBufferedBytes: descBufferedBytes,
                    resumeFailure: { error in
                        continuation.resume(throwing: error)
                    },
                    prepTask: nil,
                    timeoutTask: timeoutTask
                )
                let task = Task {
                    await self.prepareAndEnqueueUnmap(
                        entrySequence: entrySeq,
                        requestID: reqID,
                        descriptors: descriptors,
                        options: opts,
                        receivedAt: receivedAt,
                        deadlineNanos: deadlineNanos,
                        timeoutLabel: timeoutLabel,
                        continuation: continuation
                    )
                }
                preparingSlots[entrySeq]?.prepTask = task
            }
        } onCancel: {
            Task {
                await self.handleCallerCancellation(entrySequence: entrySeq)
            }
        }
    }

    private func prepareAndEnqueueUnmap(
        entrySequence: UInt64,
        requestID: UInt64,
        descriptors: [BlockUnmapDescriptor],
        options: IOPersistenceOptions,
        receivedAt: UInt64,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        let bs: Int
        let count: UInt64
        let gen: UInt64
        var ranges: [LBARange] = []
        var totalBytes = 0
        let descBufferedBytes = descriptors.count * 16
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            let cap = try await unmapCapability()
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            guard cap.isSupported else {
                throw BlockDeviceError.unmapNotSupported
            }
            (bs, count) = try await readCapacity()
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            for desc in descriptors {
                guard desc.lba <= count, UInt64(desc.blockCount) <= count - desc.lba else {
                    throw BlockDeviceError.outOfRange(
                        lba: desc.lba,
                        blocks: desc.blockCount,
                        capacity: count
                    )
                }
                if desc.blockCount > 0 {
                    ranges.append(LBARange(startLBA: desc.lba, blockCount: desc.blockCount))
                    let (byteLen64, mulOverflow) = UInt64(desc.blockCount).multipliedReportingOverflow(by: UInt64(bs))
                    if !mulOverflow, byteLen64 <= UInt64(Int.max) {
                        totalBytes &+= Int(byteLen64)
                    }
                }
            }
            gen = await connectionGeneration
            guard preparingSlots[entrySequence] != nil else { return }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if cancelledEntrySequences.remove(entrySequence) != nil {
                throw CancellationError()
            }
            if config.enableReadCache {
                invalidateCacheForUnmapDescriptors(descriptors, blockSize: bs)
            }
        } catch {
            failPreparingSlot(entrySequence: entrySequence, error: error)
            return
        }

        guard let prep = preparingSlots.removeValue(forKey: entrySequence) else {
            return
        }

        let initialTrace = IORequestTrace(
            requestID: requestID,
            entrySequence: entrySequence,
            connectionGeneration: gen,
            kind: .unmap,
            byteOffset: descriptors.first.map { $0.lba * UInt64(bs) } ?? 0,
            byteLength: totalBytes,
            fua: true,
            frontendReceivedNanos: receivedAt
        )

        let entry = WaitQueueEntry(
            entrySequence: entrySequence,
            requestID: requestID,
            bufferedBytes: descBufferedBytes,
            inFlightCostBytes: 0,
            deadlineNanos: deadlineNanos,
            op: .unmap(
                ranges: ranges,
                descriptors: descriptors,
                options: options,
                trace: initialTrace,
                continuation: continuation
            ),
            timeoutTask: prep.timeoutTask
        )
        enqueuePrepared(entry, reservedBufferedBytes: prep.reservedBufferedBytes)
    }

    // MARK: - Admission & Range-Ordered Scheduling

    private func allocateRequestID(correlated: UInt64? = nil) -> UInt64 {
        if let correlated, correlated > 0 {
            if correlated >= nextRequestID {
                nextRequestID = correlated &+ 1
            }
            return correlated
        }
        defer { nextRequestID &+= 1 }
        return nextRequestID
    }

    private func invalidateCacheForUnmapDescriptors(_ descriptors: [BlockUnmapDescriptor], blockSize bs: Int) {
        let bs64 = UInt64(bs)
        for desc in descriptors where desc.blockCount > 0 {
            let (byteLen, lenOverflow) = UInt64(desc.blockCount).multipliedReportingOverflow(by: bs64)
            let (byteOffset, offOverflow) = desc.lba.multipliedReportingOverflow(by: bs64)
            if !lenOverflow, !offOverflow, byteLen <= UInt64(Int.max) {
                readCache.invalidate(offset: byteOffset, length: Int(byteLen))
                telemetry.recordCacheInvalidation()
            } else {
                readCache.invalidateAll()
                telemetry.recordCacheInvalidation()
                return
            }
        }
    }

    private func allocateEntrySequence() -> UInt64 {
        let seq = nextEntrySequence
        nextEntrySequence &+= 1
        liveEntrySequences.insert(seq)
        return seq
    }

    private func retireEntrySequence(_ entrySequence: UInt64) {
        liveEntrySequences.remove(entrySequence)
        cancelledEntrySequences.remove(entrySequence)
    }

    private func reserveBufferedBytes(_ bytes: Int) {
        guard bytes > 0 else { return }
        currentBufferedBytes += bytes
        if currentBufferedBytes > peakBufferedBytes {
            peakBufferedBytes = currentBufferedBytes
        }
    }

    private func releaseBufferedBytes(_ bytes: Int) {
        guard bytes > 0 else { return }
        currentBufferedBytes = max(0, currentBufferedBytes - bytes)
    }

    private func recordAbortedTrace(_ initialTrace: IORequestTrace) {
        var trace = initialTrace
        let now = DispatchTime.now().uptimeNanoseconds
        trace.backendCompletedNanos = now
        trace.frontendRepliedNanos = now
        telemetry.recordRequestTrace(trace, updateDistributions: true)
    }

    private func failPreparingSlot(entrySequence: UInt64, error: any Error) {
        retireEntrySequence(entrySequence)
        guard var prep = preparingSlots.removeValue(forKey: entrySequence) else {
            return
        }
        prep.payload = nil
        prep.timeoutTask?.cancel()
        prep.prepTask?.cancel()
        releaseBufferedBytes(prep.reservedBufferedBytes)
        recordAbortedTrace(prep.initialTrace)
        prep.resumeFailure(error)
        drainQueue()
    }

    private func validateSubmissionBudget(
        bufferedBytes: Int,
        inFlightCostBytes: Int,
        isWriteLike: Bool = false
    ) throws {
        if bufferedBytes > config.maxBufferedBytes {
            telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
            throw IOSchedulerError.bufferBudgetExceeded(
                requested: bufferedBytes,
                limit: config.maxBufferedBytes
            )
        }
        let inFlightLimit = isWriteLike ? effectiveMaxWriteBytes : config.maxInFlightBytes
        if inFlightCostBytes > inFlightLimit {
            telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
            throw IOSchedulerError.bufferBudgetExceeded(
                requested: inFlightCostBytes,
                limit: inFlightLimit
            )
        }
        if bufferedBytes > 0 && (currentBufferedBytes + bufferedBytes) > config.maxBufferedBytes {
            telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
            throw IOSchedulerError.bufferBudgetExceeded(
                requested: currentBufferedBytes + bufferedBytes,
                limit: config.maxBufferedBytes
            )
        }
    }

    private func enqueuePrepared(_ entry: WaitQueueEntry, reservedBufferedBytes: Int) {
        if cancelledEntrySequences.remove(entry.entrySequence) != nil {
            retireEntrySequence(entry.entrySequence)
            entry.timeoutTask?.cancel()
            releaseBufferedBytes(reservedBufferedBytes)
            recordAbortedTrace(entry.initialTrace)
            entry.resumeFailure(CancellationError())
            drainQueue()
            return
        }

        if let deadlineNanos = entry.deadlineNanos,
           DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
            retireEntrySequence(entry.entrySequence)
            entry.timeoutTask?.cancel()
            releaseBufferedBytes(reservedBufferedBytes)
            recordAbortedTrace(entry.initialTrace)
            entry.resumeFailure(BlockDeviceError.operationTimedOut(entry.timeoutLabel))
            drainQueue()
            return
        }

        let delta = entry.bufferedBytes - reservedBufferedBytes
        if delta > 0 {
            if (currentBufferedBytes + delta) > config.maxBufferedBytes {
                retireEntrySequence(entry.entrySequence)
                entry.timeoutTask?.cancel()
                releaseBufferedBytes(reservedBufferedBytes)
                telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
                entry.resumeFailure(
                    IOSchedulerError.bufferBudgetExceeded(
                        requested: currentBufferedBytes + delta,
                        limit: config.maxBufferedBytes
                    )
                )
                drainQueue()
                return
            }
            reserveBufferedBytes(delta)
        } else if delta < 0 {
            releaseBufferedBytes(-delta)
        }

        let insertIdx = waitQueue.firstIndex { $0.entrySequence > entry.entrySequence } ?? waitQueue.endIndex
        waitQueue.insert(entry, at: insertIdx)
        drainQueue()
    }

    private func handleCallerCancellation(entrySequence: UInt64) {
        if var prep = preparingSlots.removeValue(forKey: entrySequence) {
            retireEntrySequence(entrySequence)
            prep.payload = nil
            prep.timeoutTask?.cancel()
            prep.prepTask?.cancel()
            releaseBufferedBytes(prep.reservedBufferedBytes)
            recordAbortedTrace(prep.initialTrace)
            prep.resumeFailure(CancellationError())
            drainQueue()
            return
        }

        if let qIdx = waitQueue.firstIndex(where: { $0.entrySequence == entrySequence }) {
            retireEntrySequence(entrySequence)
            let removed = waitQueue.remove(at: qIdx)
            removed.timeoutTask?.cancel()
            releaseBufferedBytes(removed.bufferedBytes)
            recordAbortedTrace(removed.initialTrace)
            removed.resumeFailure(CancellationError())
            drainQueue()
            return
        }

        if var slot = activeSlots[entrySequence] {
            guard !slot.abandonedByCaller else { return }
            slot.abandonedByCaller = true
            slot.timeoutTask?.cancel()
            slot.timeoutTask = nil
            slot.backendTask?.cancel()
            if case .rmw(_, _, let payloadBox, _, _, _) = slot.op {
                _ = payloadBox.take()
            }
            activeSlots[entrySequence] = slot
            invalidateCacheForAbandonedSlot(slot)
            resumeActiveSlotFailure(slot, error: CancellationError())
            return
        }

        if liveEntrySequences.contains(entrySequence) {
            cancelledEntrySequences.insert(entrySequence)
        }
    }

    private func handleOperationTimeout(entrySequence: UInt64, label: String) {
        let timeoutErr = BlockDeviceError.operationTimedOut(label)
        if var prep = preparingSlots.removeValue(forKey: entrySequence) {
            retireEntrySequence(entrySequence)
            prep.payload = nil
            prep.timeoutTask?.cancel()
            prep.prepTask?.cancel()
            releaseBufferedBytes(prep.reservedBufferedBytes)
            recordAbortedTrace(prep.initialTrace)
            prep.resumeFailure(timeoutErr)
            drainQueue()
            return
        }

        if let qIdx = waitQueue.firstIndex(where: { $0.entrySequence == entrySequence }) {
            retireEntrySequence(entrySequence)
            let removed = waitQueue.remove(at: qIdx)
            removed.timeoutTask?.cancel()
            releaseBufferedBytes(removed.bufferedBytes)
            recordAbortedTrace(removed.initialTrace)
            removed.resumeFailure(timeoutErr)
            drainQueue()
            return
        }

        if var slot = activeSlots[entrySequence] {
            guard !slot.abandonedByCaller else { return }
            slot.abandonedByCaller = true
            slot.timeoutTask?.cancel()
            slot.timeoutTask = nil
            slot.backendTask?.cancel()
            if case .rmw(_, _, let payloadBox, _, _, _) = slot.op {
                _ = payloadBox.take()
            }
            activeSlots[entrySequence] = slot
            invalidateCacheForAbandonedSlot(slot)
            resumeActiveSlotFailure(slot, error: timeoutErr)
        }
    }

    private func invalidateCacheForAbandonedSlot(_ slot: ActiveSlot) {
        guard config.enableReadCache, slot.isWriteLike || slot.isFlush else { return }
        if slot.isFlush || cachedBlockSize <= 0 {
            readCache.invalidateAll()
            telemetry.recordCacheInvalidation()
            return
        }
        let bs = cachedBlockSize
        for range in slot.ranges {
            readCache.invalidate(
                offset: range.startLBA * UInt64(bs),
                length: Int(range.blockCount) * bs
            )
        }
        telemetry.recordCacheInvalidation()
    }

    private func resumeActiveSlotFailure(_ slot: ActiveSlot, error: any Error) {
        let now = DispatchTime.now().uptimeNanoseconds
        switch slot.op {
        case .read(_, _, _, _, var trace, let cont):
            trace.backendCompletedNanos = now
            trace.frontendRepliedNanos = now
            telemetry.recordRequestTrace(trace, updateDistributions: true)
            cont.resume(throwing: error)
        case .write(_, _, _, _, var trace, let cont):
            trace.backendCompletedNanos = now
            trace.frontendRepliedNanos = now
            telemetry.recordRequestTrace(trace, updateDistributions: true)
            cont.resume(throwing: error)
        case .rmw(_, _, _, _, var trace, let cont):
            trace.backendCompletedNanos = now
            trace.frontendRepliedNanos = now
            telemetry.recordRequestTrace(trace, updateDistributions: true)
            cont.resume(throwing: error)
        case .flush(_, var trace, let cont):
            trace.backendCompletedNanos = now
            trace.frontendRepliedNanos = now
            telemetry.recordRequestTrace(trace, updateDistributions: true)
            cont.resume(throwing: error)
        case .unmap(_, _, _, var trace, let cont):
            trace.backendCompletedNanos = now
            trace.frontendRepliedNanos = now
            telemetry.recordRequestTrace(trace, updateDistributions: true)
            cont.resume(throwing: error)
        }
    }

    private func hasAdmissionBudget(for candidate: WaitQueueEntry) -> Bool {
        if let rawReadCap = config.maxInFlightReadRequests {
            let writeCap = max(1, config.maxInFlightRequests)
            let readCap = max(1, rawReadCap)
            if currentInFlightRequests >= (writeCap + readCap) {
                return false
            }
            if candidate.isWriteLike {
                if currentInFlightWriteRequests >= writeCap {
                    return false
                }
            } else if !candidate.isFlush {
                if currentInFlightReadRequests >= readCap {
                    return false
                }
            }
        } else if currentInFlightRequests >= config.maxInFlightRequests {
            return false
        }
        if candidate.isWriteLike {
            let writeByteLimit = effectiveMaxWriteBytes
            if candidate.inFlightCostBytes > writeByteLimit {
                return false
            }
            if (currentInFlightWriteBytes + candidate.inFlightCostBytes) > writeByteLimit {
                return false
            }
        }
        if candidate.inFlightCostBytes > config.maxInFlightBytes {
            return false
        }
        if candidate.bufferedBytes > config.maxBufferedBytes {
            return false
        }
        if (currentInFlightBytes + candidate.inFlightCostBytes) > config.maxInFlightBytes {
            return false
        }
        let activeBuffered = activeSlots.values.reduce(0) { $0 + $1.bufferedBytes }
        if (activeBuffered + candidate.bufferedBytes) > config.maxBufferedBytes {
            return false
        }
        return true
    }

    private static func rangesOverlap(_ a: [LBARange], _ b: [LBARange]) -> Bool {
        for ra in a {
            for rb in b where ra.overlaps(rb) {
                return true
            }
        }
        return false
    }

    private func preparingLBARanges(for prep: PreparingSlot) -> [LBARange]? {
        if prep.isFlush {
            return []
        }
        if !prep.descriptors.isEmpty {
            return prep.descriptors.compactMap { desc in
                desc.blockCount > 0 ? LBARange(startLBA: desc.lba, blockCount: desc.blockCount) : nil
            }
        }
        guard geometryLoaded, cachedBlockSize > 0 else {
            return nil
        }
        guard prep.rawLength > 0 else {
            return []
        }
        let bs = UInt64(cachedBlockSize)
        let startLBA = prep.rawOffset / bs
        let (rawLastByte, overflow) = prep.rawOffset.addingReportingOverflow(UInt64(prep.rawLength - 1))
        let lastByte = overflow ? UInt64.max : rawLastByte
        let lastLBA = lastByte / bs
        let span = lastLBA - startLBA
        let blocks = span >= UInt64(UInt32.max) ? UInt32.max : UInt32(span + 1)
        return [LBARange(startLBA: startLBA, blockCount: blocks)]
    }

    private func conflictsWithPreparing(_ candidate: WaitQueueEntry) -> Bool {
        guard !preparingSlots.isEmpty else { return false }
        let cRanges = candidate.lbaRanges
        for prep in preparingSlots.values where prep.entrySequence < candidate.entrySequence {
            if candidate.isFlush && (prep.isWriteLike || prep.isFlush) {
                return true
            }
            if candidate.isWriteLike && prep.isFlush {
                return true
            }
            if candidate.isWriteLike || prep.isWriteLike {
                guard let pRanges = preparingLBARanges(for: prep) else {
                    return true
                }
                if !cRanges.isEmpty && !pRanges.isEmpty && Self.rangesOverlap(cRanges, pRanges) {
                    return true
                }
            }
        }
        return false
    }

    private func conflictsWithActive(_ candidate: WaitQueueEntry) -> Bool {
        if candidate.isFlush {
            return activeSlots.values.contains { $0.isWriteLike || $0.isFlush }
        }
        if candidate.isWriteLike && activeSlots.values.contains(where: \.isFlush) {
            return true
        }
        let cRanges = candidate.lbaRanges
        guard !cRanges.isEmpty else { return false }
        for active in activeSlots.values {
            guard !active.ranges.isEmpty else { continue }
            if Self.rangesOverlap(cRanges, active.ranges) && (candidate.isWriteLike || active.isWriteLike) {
                return true
            }
        }
        return false
    }

    private func conflictsWithEarlierQueued(_ candidate: WaitQueueEntry, beforeIndex index: Int) -> Bool {
        guard index > 0 else { return false }
        let cRanges = candidate.lbaRanges
        for i in 0..<index {
            let earlier = waitQueue[i]
            if candidate.isFlush && (earlier.isWriteLike || earlier.isFlush) {
                return true
            }
            if candidate.isWriteLike && earlier.isFlush {
                return true
            }
            let eRanges = earlier.lbaRanges
            if !cRanges.isEmpty && !eRanges.isEmpty &&
               Self.rangesOverlap(cRanges, eRanges) &&
               (candidate.isWriteLike || earlier.isWriteLike) {
                return true
            }
        }
        return false
    }

    private func drainQueue() {
        var idx = 0
        while idx < waitQueue.count {
            let candidate = waitQueue[idx]
            if let deadlineNanos = candidate.deadlineNanos,
               DispatchTime.now().uptimeNanoseconds >= deadlineNanos {
                let expired = waitQueue.remove(at: idx)
                expired.timeoutTask?.cancel()
                releaseBufferedBytes(expired.bufferedBytes)
                recordAbortedTrace(expired.initialTrace)
                expired.resumeFailure(BlockDeviceError.operationTimedOut(expired.timeoutLabel))
                continue
            }
            if conflictsWithPreparing(candidate) ||
               conflictsWithEarlierQueued(candidate, beforeIndex: idx) ||
               conflictsWithActive(candidate) {
                waitQueue[idx].experiencedRangeConflict = true
                idx += 1
                continue
            }
            if !hasAdmissionBudget(for: candidate) {
                waitQueue[idx].experiencedBackpressure = true
                idx += 1
                continue
            }

            let admitted = waitQueue.remove(at: idx)
            let admittedNanos = DispatchTime.now().uptimeNanoseconds
            let waitNanos = admittedNanos >= admitted.entryWaitStartNanos
                ? admittedNanos &- admitted.entryWaitStartNanos
                : 0
            telemetry.recordSchedulerWait(
                nanoseconds: waitNanos,
                backpressure: admitted.experiencedBackpressure,
                rangeConflict: admitted.experiencedRangeConflict
            )

            var slot = ActiveSlot(
                entrySequence: admitted.entrySequence,
                requestID: admitted.requestID,
                ranges: admitted.lbaRanges,
                isWriteLike: admitted.isWriteLike,
                isFlush: admitted.isFlush,
                inFlightCostBytes: admitted.inFlightCostBytes,
                bufferedBytes: admitted.bufferedBytes,
                op: admitted.op,
                backendTask: nil,
                timeoutTask: admitted.timeoutTask,
                abandonedByCaller: false
            )
            currentInFlightRequests += 1
            if admitted.isWriteLike {
                currentInFlightWriteRequests += 1
                currentInFlightWriteBytes += admitted.inFlightCostBytes
            } else if !admitted.isFlush {
                currentInFlightReadRequests += 1
            }
            currentInFlightBytes += admitted.inFlightCostBytes
            telemetry.enterInFlight(commands: 1, bytes: admitted.inFlightCostBytes)
            slot.backendTask = dispatchAdmitted(admitted, admittedNanos: admittedNanos)
            activeSlots[admitted.entrySequence] = slot
        }
    }

    private func finishActiveSlot(entrySequence: UInt64) {
        retireEntrySequence(entrySequence)
        if let removed = activeSlots.removeValue(forKey: entrySequence) {
            removed.timeoutTask?.cancel()
            switch removed.op {
            case .write(_, _, let box, _, _, _):
                _ = box.take()
            case .rmw(_, _, let box, _, _, _):
                _ = box.take()
            case .read, .flush, .unmap:
                break
            }
            currentInFlightRequests = max(0, currentInFlightRequests - 1)
            if removed.isWriteLike {
                currentInFlightWriteRequests = max(0, currentInFlightWriteRequests - 1)
                currentInFlightWriteBytes = max(0, currentInFlightWriteBytes - removed.inFlightCostBytes)
            } else if !removed.isFlush {
                currentInFlightReadRequests = max(0, currentInFlightReadRequests - 1)
            }
            currentInFlightBytes = max(0, currentInFlightBytes - removed.inFlightCostBytes)
            currentBufferedBytes = max(0, currentBufferedBytes - removed.bufferedBytes)
            telemetry.leaveInFlight(commands: 1, bytes: removed.inFlightCostBytes)
        }
        drainQueue()
    }

    private func dispatchAdmitted(_ entry: WaitQueueEntry, admittedNanos: UInt64) -> Task<Void, Never> {
        let deadlineNanos = entry.deadlineNanos
        let timeoutLabel = entry.timeoutLabel
        switch entry.op {
        case .read(_, let offset, let length, let options, var trace, let continuation):
            trace.schedulerAdmittedNanos = admittedNanos
            return Task {
                await executeAdmittedRead(
                    entrySequence: entry.entrySequence,
                    offset: offset,
                    length: length,
                    options: options,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    trace: trace,
                    continuation: continuation
                )
            }

        case .write(_, let offset, let payloadBox, let options, var trace, let continuation):
            trace.schedulerAdmittedNanos = admittedNanos
            return Task {
                await executeAdmittedWrite(
                    entrySequence: entry.entrySequence,
                    offset: offset,
                    payloadBox: payloadBox,
                    options: options,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    trace: trace,
                    continuation: continuation
                )
            }

        case .rmw(_, let offset, let payloadBox, let options, var trace, let continuation):
            trace.schedulerAdmittedNanos = admittedNanos
            return Task {
                await executeAdmittedRMW(
                    entrySequence: entry.entrySequence,
                    offset: offset,
                    payloadBox: payloadBox,
                    options: options,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    trace: trace,
                    continuation: continuation
                )
            }

        case .flush(let options, var trace, let continuation):
            trace.schedulerAdmittedNanos = admittedNanos
            return Task {
                await executeAdmittedFlush(
                    entrySequence: entry.entrySequence,
                    options: options,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    trace: trace,
                    continuation: continuation
                )
            }

        case .unmap(_, let descriptors, let options, var trace, let continuation):
            trace.schedulerAdmittedNanos = admittedNanos
            return Task {
                await executeAdmittedUnmap(
                    entrySequence: entry.entrySequence,
                    descriptors: descriptors,
                    options: options,
                    deadlineNanos: deadlineNanos,
                    timeoutLabel: timeoutLabel,
                    trace: trace,
                    continuation: continuation
                )
            }
        }
    }

    private func executeAdmittedRead(
        entrySequence: UInt64,
        offset: UInt64,
        length: Int,
        options: IOPersistenceOptions,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        trace: IORequestTrace,
        continuation: OnceContinuation<(Data, IORequestTrace)>
    ) async {
        var trace = trace
        trace.transportDispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let result: Result<(Data, IORequestTrace), any Error>
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            let (currentGenBefore, cacheGenBefore) = await effectiveGenerations()
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            trace.connectionGeneration = currentGenBefore
            let allowCache = config.enableReadCache && !options.bypassReadCache && !options.forceUnitAccess
            if allowCache,
               let cached = readCache.lookup(
                   offset: offset,
                   length: length,
                   generation: cacheGenBefore,
                   deviceIdentity: deviceIdentity
               ) {
                let now = DispatchTime.now().uptimeNanoseconds
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: now)
                try Task.checkCancellation()
                guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                    throw BlockDeviceError.operationTimedOut(timeoutLabel)
                }
                telemetry.recordCacheLookup(hit: true)
                trace.backendCompletedNanos = now
                trace.frontendRepliedNanos = now
                result = .success((cached, trace))
            } else {
                if allowCache {
                    telemetry.recordCacheLookup(hit: false)
                }
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                var readGenBefore = currentGenBefore
                var readCacheGenBefore = cacheGenBefore
                var data = try await backend.read(offset: offset, length: length, options: options)
                var (currentGenAfter, cacheGenAfter) = await effectiveGenerations()
                if currentGenAfter != readGenBefore || cacheGenAfter != readCacheGenBefore {
                    // Explicitly release the stale-generation read buffer before awaiting
                    // the retry read so peak retained read output never exceeds 1x length.
                    data = Data()
                    readCache.invalidateAll(newGeneration: cacheGenAfter)
                    telemetry.recordCacheInvalidation()
                    try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                    try Task.checkCancellation()
                    readGenBefore = currentGenAfter
                    readCacheGenBefore = cacheGenAfter
                    data = try await backend.read(offset: offset, length: length, options: options)
                    (currentGenAfter, cacheGenAfter) = await effectiveGenerations()
                    if currentGenAfter != readGenBefore || cacheGenAfter != readCacheGenBefore {
                        data = Data()
                        readCache.invalidateAll(newGeneration: cacheGenAfter)
                        telemetry.recordCacheInvalidation()
                        try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                        throw IOSchedulerError.staleConnectionGeneration(
                            expected: readGenBefore,
                            actual: currentGenAfter
                        )
                    }
                }
                trace.connectionGeneration = currentGenAfter
                let doneAt = DispatchTime.now().uptimeNanoseconds
                do {
                    try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: doneAt)
                    try Task.checkCancellation()
                    guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                        throw BlockDeviceError.operationTimedOut(timeoutLabel)
                    }
                } catch {
                    data = Data()
                    throw error
                }
                if allowCache {
                    readCache.populate(
                        offset: offset,
                        data: data,
                        generation: cacheGenAfter,
                        deviceIdentity: deviceIdentity
                    )
                }
                trace.backendCompletedNanos = doneAt
                trace.frontendRepliedNanos = doneAt
                telemetry.recordSCSICompletion(
                    kind: .read,
                    nanoseconds: trace.backendExecutionNanos
                )
                result = .success((data, trace))
            }
        } catch {
            let failAt = DispatchTime.now().uptimeNanoseconds
            trace.backendCompletedNanos = failAt
            trace.frontendRepliedNanos = failAt
            result = .failure(error)
        }
        let wasAbandoned = activeSlots[entrySequence]?.abandonedByCaller ?? false
        if !wasAbandoned {
            telemetry.recordRequestTrace(trace, updateDistributions: true)
        }
        finishActiveSlot(entrySequence: entrySequence)
        if !wasAbandoned {
            continuation.resume(with: result)
        }
    }

    private func executeAdmittedWrite(
        entrySequence: UInt64,
        offset: UInt64,
        payloadBox: PayloadBox,
        options: IOPersistenceOptions,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        trace: IORequestTrace,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        var trace = trace
        trace.transportDispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let byteLength = payloadBox.byteCount
        let result: Result<IORequestTrace, any Error>
        do {
            do {
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                try Task.checkCancellation()
            } catch {
                _ = payloadBox.take()
                throw error
            }
            let currentGenBefore = await connectionGeneration
            if currentGenBefore != trace.connectionGeneration {
                _ = payloadBox.take()
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenBefore
                )
            }
            do {
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                try Task.checkCancellation()
            } catch {
                _ = payloadBox.take()
                throw error
            }
            guard let data = payloadBox.take() else {
                throw CancellationError()
            }
            try await backend.write(offset: offset, data: data, options: options)
            let (currentGenAfter, cacheGenAfter) = await effectiveGenerations()
            let doneAt = DispatchTime.now().uptimeNanoseconds
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: doneAt)
            if currentGenAfter != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenAfter
                )
            }
            try Task.checkCancellation()
            guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                throw BlockDeviceError.operationTimedOut(timeoutLabel)
            }
            if config.enableReadCache {
                readCache.populate(
                    offset: offset,
                    data: data,
                    generation: cacheGenAfter,
                    deviceIdentity: deviceIdentity
                )
            }
            trace.backendCompletedNanos = doneAt
            trace.frontendRepliedNanos = doneAt
            telemetry.recordSCSICompletion(
                kind: .write,
                nanoseconds: trace.backendExecutionNanos,
                fua: options.forceUnitAccess
            )
            result = .success(trace)
        } catch {
            _ = payloadBox.take()
            if config.enableReadCache {
                readCache.invalidate(offset: offset, length: byteLength)
                telemetry.recordCacheInvalidation()
            }
            let failAt = DispatchTime.now().uptimeNanoseconds
            trace.backendCompletedNanos = failAt
            trace.frontendRepliedNanos = failAt
            result = .failure(error)
        }
        let wasAbandoned = activeSlots[entrySequence]?.abandonedByCaller ?? false
        if !wasAbandoned {
            telemetry.recordRequestTrace(trace, updateDistributions: true)
        }
        finishActiveSlot(entrySequence: entrySequence)
        if !wasAbandoned {
            continuation.resume(with: result)
        }
    }

    private func executeAdmittedRMW(
        entrySequence: UInt64,
        offset: UInt64,
        payloadBox: PayloadBox,
        options: IOPersistenceOptions,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        trace: IORequestTrace,
        continuation: OnceContinuation<(Int, IORequestTrace)>
    ) async {
        var trace = trace
        trace.transportDispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let bs = cachedBlockSize
        let capacityBytes = UInt64(bs) * cachedBlockCount
        let aligner = BlockAligner(blockSize: UInt64(bs), capacity: capacityBytes)
        guard let plan = aligner.plan(offset: offset, length: payloadBox.byteCount) else {
            _ = payloadBox.take()
            finishActiveSlot(entrySequence: entrySequence)
            continuation.resume(returning: (0, trace))
            return
        }
        let result: Result<(Int, IORequestTrace), any Error>
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            let currentGenBefore = await connectionGeneration
            if currentGenBefore != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenBefore
                )
            }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            var block = try await backend.read(offset: plan.alignedOffset, length: plan.alignedLength)
            let currentGenMid = await connectionGeneration
            do {
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                if currentGenMid != trace.connectionGeneration {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: trace.connectionGeneration,
                        actual: currentGenMid
                    )
                }
                try Task.checkCancellation()
                guard let inputData = payloadBox.take() else {
                    throw CancellationError()
                }
                block.replaceSubrange(plan.skip ..< (plan.skip + plan.count), with: inputData)
                try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
                try Task.checkCancellation()
            } catch {
                block = Data()
                throw error
            }
            try await backend.write(offset: plan.alignedOffset, data: block, options: options)
            let updatedBlock = block
            let (currentGenAfter, cacheGenAfter) = await effectiveGenerations()
            let doneAt = DispatchTime.now().uptimeNanoseconds
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: doneAt)
            if currentGenAfter != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenAfter
                )
            }
            try Task.checkCancellation()
            guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                throw BlockDeviceError.operationTimedOut(timeoutLabel)
            }
            if config.enableReadCache {
                readCache.populate(
                    offset: plan.alignedOffset,
                    data: updatedBlock,
                    generation: cacheGenAfter,
                    deviceIdentity: deviceIdentity
                )
            }
            trace.backendCompletedNanos = doneAt
            trace.frontendRepliedNanos = doneAt
            telemetry.recordSCSICompletion(
                kind: .write,
                nanoseconds: trace.backendExecutionNanos,
                fua: options.forceUnitAccess
            )
            result = .success((plan.count, trace))
        } catch {
            _ = payloadBox.take()
            if config.enableReadCache {
                readCache.invalidate(offset: plan.alignedOffset, length: plan.alignedLength)
                telemetry.recordCacheInvalidation()
            }
            let failAt = DispatchTime.now().uptimeNanoseconds
            trace.backendCompletedNanos = failAt
            trace.frontendRepliedNanos = failAt
            result = .failure(error)
        }
        let wasAbandoned = activeSlots[entrySequence]?.abandonedByCaller ?? false
        if !wasAbandoned {
            telemetry.recordRequestTrace(trace, updateDistributions: true)
        }
        finishActiveSlot(entrySequence: entrySequence)
        if !wasAbandoned {
            continuation.resume(with: result)
        }
    }

    private func executeAdmittedFlush(
        entrySequence: UInt64,
        options: IOPersistenceOptions,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        trace: IORequestTrace,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        var trace = trace
        trace.transportDispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let result: Result<IORequestTrace, any Error>
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            let currentGenBefore = await connectionGeneration
            if currentGenBefore != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenBefore
                )
            }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            try await backend.flush()
            let currentGenAfter = await connectionGeneration
            let doneAt = DispatchTime.now().uptimeNanoseconds
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: doneAt)
            if currentGenAfter != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenAfter
                )
            }
            try Task.checkCancellation()
            guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                throw BlockDeviceError.operationTimedOut(timeoutLabel)
            }
            trace.backendCompletedNanos = doneAt
            trace.frontendRepliedNanos = doneAt
            telemetry.recordSCSICompletion(
                kind: .flush,
                nanoseconds: trace.backendExecutionNanos
            )
            result = .success(trace)
        } catch {
            if config.enableReadCache {
                readCache.invalidateAll()
                telemetry.recordCacheInvalidation()
            }
            let failAt = DispatchTime.now().uptimeNanoseconds
            trace.backendCompletedNanos = failAt
            trace.frontendRepliedNanos = failAt
            result = .failure(error)
        }
        let wasAbandoned = activeSlots[entrySequence]?.abandonedByCaller ?? false
        if !wasAbandoned {
            telemetry.recordRequestTrace(trace, updateDistributions: true)
        }
        finishActiveSlot(entrySequence: entrySequence)
        if !wasAbandoned {
            continuation.resume(with: result)
        }
    }

    private func executeAdmittedUnmap(
        entrySequence: UInt64,
        descriptors: [BlockUnmapDescriptor],
        options: IOPersistenceOptions,
        deadlineNanos: UInt64?,
        timeoutLabel: String,
        trace: IORequestTrace,
        continuation: OnceContinuation<IORequestTrace>
    ) async {
        var trace = trace
        trace.transportDispatchedNanos = DispatchTime.now().uptimeNanoseconds
        let result: Result<IORequestTrace, any Error>
        do {
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            let currentGenBefore = await connectionGeneration
            if currentGenBefore != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenBefore
                )
            }
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel)
            try Task.checkCancellation()
            if config.enableReadCache {
                invalidateCacheForUnmapDescriptors(descriptors, blockSize: cachedBlockSize)
            }
            try await backend.unmap(descriptors)
            if config.enableReadCache {
                invalidateCacheForUnmapDescriptors(descriptors, blockSize: cachedBlockSize)
            }
            let currentGenAfter = await connectionGeneration
            let doneAt = DispatchTime.now().uptimeNanoseconds
            try Self.checkDeadline(deadlineNanos, label: timeoutLabel, now: doneAt)
            if currentGenAfter != trace.connectionGeneration {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: trace.connectionGeneration,
                    actual: currentGenAfter
                )
            }
            try Task.checkCancellation()
            guard !(activeSlots[entrySequence]?.abandonedByCaller ?? false) else {
                throw BlockDeviceError.operationTimedOut(timeoutLabel)
            }
            trace.backendCompletedNanos = doneAt
            trace.frontendRepliedNanos = doneAt
            result = .success(trace)
        } catch {
            if config.enableReadCache {
                readCache.invalidateAll()
                telemetry.recordCacheInvalidation()
            }
            let failAt = DispatchTime.now().uptimeNanoseconds
            trace.backendCompletedNanos = failAt
            trace.frontendRepliedNanos = failAt
            result = .failure(error)
        }
        let wasAbandoned = activeSlots[entrySequence]?.abandonedByCaller ?? false
        if !wasAbandoned {
            telemetry.recordRequestTrace(trace, updateDistributions: true)
        }
        finishActiveSlot(entrySequence: entrySequence)
        if !wasAbandoned {
            continuation.resume(with: result)
        }
    }

    private static func validateAligned(
        offset: UInt64,
        length: Int,
        blockSize: Int,
        capacity: UInt64
    ) throws {
        guard blockSize > 0,
              offset % UInt64(blockSize) == 0,
              length % blockSize == 0,
              length >= 0
        else {
            throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
        }
        let lba = offset / UInt64(blockSize)
        let blocks = UInt32(length / blockSize)
        guard lba &+ UInt64(blocks) <= capacity else {
            throw BlockDeviceError.outOfRange(lba: lba, blocks: blocks, capacity: capacity)
        }
    }
}

/// Deterministic in-memory `BlockDeviceBackend` for unit/integration tests and
/// the standalone DriverKit virtual controller model.
public actor InMemoryBlockDeviceBackend: BlockDeviceBackend {
    private let fixedBlockSize: Int
    private let fixedBlockCount: UInt64
    private var storage: [UInt64: Data] = [:]
    private var currentGeneration: UInt64 = 1
    private var wce: Bool?
    private var unmapCap: BlockUnmapCapability
    private var simulatedReadDelay: Duration?
    private var simulatedWriteDelay: Duration?
    private var nextWriteError: (any Error)?
    private var nextFlushError: (any Error)?

    public private(set) var readCallCount: Int = 0
    public private(set) var writeCallCount: Int = 0
    public private(set) var fuaWriteCallCount: Int = 0
    public private(set) var flushCallCount: Int = 0
    public private(set) var unmapCallCount: Int = 0
    public private(set) var operationLog: [String] = []

    public init(
        blockSize: Int = 4096,
        blockCount: UInt64 = 65536,
        writeCacheEnabled: Bool? = true,
        unmapCapability: BlockUnmapCapability = .unsupported
    ) {
        self.fixedBlockSize = max(512, blockSize)
        self.fixedBlockCount = max(1, blockCount)
        self.wce = writeCacheEnabled
        self.unmapCap = unmapCapability
    }

    public var blockSize: Int { fixedBlockSize }
    public var blockCount: UInt64 { fixedBlockCount }
    public var connectionGeneration: UInt64 { currentGeneration }

    public func bumpConnectionGeneration() -> UInt64 {
        currentGeneration &+= 1
        operationLog.append("gen:\(currentGeneration)")
        return currentGeneration
    }

    public func setSimulatedDelays(read: Duration? = nil, write: Duration? = nil) {
        self.simulatedReadDelay = read
        self.simulatedWriteDelay = write
    }

    public func injectNextWriteError(_ error: (any Error)?) {
        self.nextWriteError = error
    }

    public func injectNextFlushError(_ error: (any Error)?) {
        self.nextFlushError = error
    }

    public func setUnmapCapability(_ capability: BlockUnmapCapability) {
        self.unmapCap = capability
    }

    public func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
        (fixedBlockSize, fixedBlockCount)
    }

    public func writeCacheEnabled() async throws -> Bool? {
        wce
    }

    public func unmapCapability() async throws -> BlockUnmapCapability {
        unmapCap
    }

    public func read(offset: UInt64, length: Int) async throws -> Data {
        guard offset % UInt64(fixedBlockSize) == 0, length % fixedBlockSize == 0 else {
            throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: fixedBlockSize)
        }
        let startLBA = offset / UInt64(fixedBlockSize)
        let blocks = UInt32(length / fixedBlockSize)
        guard startLBA &+ UInt64(blocks) <= fixedBlockCount else {
            throw BlockDeviceError.outOfRange(lba: startLBA, blocks: blocks, capacity: fixedBlockCount)
        }
        if let delay = simulatedReadDelay {
            try await Task.sleep(for: delay)
        }
        readCallCount += 1
        operationLog.append("read:\(startLBA):\(blocks)")
        var out = Data(capacity: length)
        let zeroBlock = Data(count: fixedBlockSize)
        for i in 0..<UInt64(blocks) {
            out.append(storage[startLBA &+ i] ?? zeroBlock)
        }
        return out
    }

    public func write(offset: UInt64, data: Data) async throws {
        try await write(offset: offset, data: data, options: .default)
    }

    public func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        guard offset % UInt64(fixedBlockSize) == 0, data.count % fixedBlockSize == 0 else {
            throw BlockDeviceError.misaligned(offset: offset, length: data.count, blockSize: fixedBlockSize)
        }
        let startLBA = offset / UInt64(fixedBlockSize)
        let blocks = UInt32(data.count / fixedBlockSize)
        guard startLBA &+ UInt64(blocks) <= fixedBlockCount else {
            throw BlockDeviceError.outOfRange(lba: startLBA, blocks: blocks, capacity: fixedBlockCount)
        }
        if let delay = simulatedWriteDelay {
            try await Task.sleep(for: delay)
        }
        if let err = nextWriteError {
            nextWriteError = nil
            operationLog.append("write-error:\(startLBA):\(blocks)")
            throw err
        }
        writeCallCount += 1
        if options.forceUnitAccess {
            fuaWriteCallCount += 1
        }
        operationLog.append("write:\(startLBA):\(blocks):fua=\(options.forceUnitAccess)")
        var cursor = data.startIndex
        for i in 0..<UInt64(blocks) {
            storage[startLBA &+ i] = Data(data[cursor ..< cursor + fixedBlockSize])
            cursor += fixedBlockSize
        }
    }

    public func flush() async throws {
        if let err = nextFlushError {
            nextFlushError = nil
            operationLog.append("flush-error")
            throw err
        }
        flushCallCount += 1
        operationLog.append("flush")
    }

    public func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
        guard unmapCap.isSupported else {
            throw BlockDeviceError.unmapNotSupported
        }
        for desc in descriptors {
            guard desc.lba &+ UInt64(desc.blockCount) <= fixedBlockCount else {
                throw BlockDeviceError.outOfRange(
                    lba: desc.lba,
                    blocks: desc.blockCount,
                    capacity: fixedBlockCount
                )
            }
            for i in 0..<UInt64(desc.blockCount) {
                storage.removeValue(forKey: desc.lba &+ i)
            }
        }
        unmapCallCount += 1
        operationLog.append("unmap:\(descriptors.count)")
    }
}
