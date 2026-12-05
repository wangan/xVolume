//
//  IOScheduler.swift
//  Bounded, LBA-range-ordered I/O scheduler with flush barriers, non-waiting
//  contiguous write coalescing, error-triggered cache invalidation, and
//  connection-generation isolation.
//

import Foundation

public enum IOSchedulerPolicy: Sendable, Equatable, CustomStringConvertible {
    /// Standard direct chunked scheduling behavior.
    case standard
    /// Bounded, LBA-range-ordered scheduler with contiguous write coalescing.
    /// Defaults to at most 8 in-flight commands and 16 MiB in-flight bytes.
    case boundedRangeOrdered(
        maxInFlightCommands: Int = 8,
        maxInFlightReadCommands: Int? = nil,
        maxInFlightBytes: Int = 16 * 1024 * 1024,
        maxCoalesceBytes: Int = 256 * 1024
    )

    public static let defaultRangeOrdered = IOSchedulerPolicy.boundedRangeOrdered(
        maxInFlightCommands: 8,
        maxInFlightBytes: 16 * 1024 * 1024,
        maxCoalesceBytes: 256 * 1024
    )

    public static let preferenceKey = "XVolumeSchedulerPolicy"
    public static let envKey = "XVOLUME_SCHEDULER_POLICY"

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> IOSchedulerPolicy {
        let raw = environment[envKey] ?? defaults.string(forKey: preferenceKey)
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return .standard
        }
        switch raw {
        case "range-ordered", "bounded-range-ordered", "bounded", "experimental":
            return .defaultRangeOrdered
        default:
            return .standard
        }
    }

    public var description: String {
        switch self {
        case .standard:
            return "standard"
        case .boundedRangeOrdered(let maxCmds, let maxReadCmds, let maxBytes, let maxCoalesce):
            if let maxReadCmds, maxReadCmds != maxCmds {
                return "boundedRangeOrdered(maxCmds:\(maxCmds),maxReadCmds:\(maxReadCmds),maxBytes:\(maxBytes),maxCoalesce:\(maxCoalesce))"
            }
            return "boundedRangeOrdered(maxCmds:\(maxCmds),maxBytes:\(maxBytes),maxCoalesce:\(maxCoalesce))"
        }
    }
}

public struct LBARange: Sendable, Equatable, Hashable {
    public let startLBA: UInt64
    public let blockCount: UInt32

    @inlinable
    public var endLBA: UInt64 {
        startLBA &+ UInt64(blockCount)
    }

    @inlinable
    public init(startLBA: UInt64, blockCount: UInt32) {
        self.startLBA = startLBA
        self.blockCount = blockCount
    }

    @inlinable
    public func overlaps(_ other: LBARange) -> Bool {
        guard blockCount > 0 && other.blockCount > 0 else { return false }
        return startLBA < other.endLBA && other.startLBA < endLBA
    }

    @inlinable
    public func isImmediatelyContiguous(before next: LBARange) -> Bool {
        blockCount > 0 && next.blockCount > 0 && endLBA == next.startLBA
    }
}

/// Zero-allocation representation of zero, one, or many `LBARange`s.
/// Eliminates per-check `[LBARange]` heap allocations across `IOScheduler` and
/// `BlockStorageEngine` conflict detection loops.
internal enum InlineLBARanges: Sendable {
    case empty
    case single(LBARange)
    case multiple([LBARange])

    @inline(__always)
    var isEmpty: Bool {
        switch self {
        case .empty: return true
        case .single(let r): return r.blockCount == 0
        case .multiple(let arr): return arr.isEmpty
        }
    }

    @inline(__always)
    func overlaps(_ other: InlineLBARanges) -> Bool {
        switch (self, other) {
        case (.single(let a), .single(let b)):
            return a.overlaps(b)
        case (.empty, _), (_, .empty):
            return false
        case (.single(let a), .multiple(let bs)):
            for b in bs where a.overlaps(b) { return true }
            return false
        case (.multiple(let as_), .single(let b)):
            for a in as_ where a.overlaps(b) { return true }
            return false
        case (.multiple(let as_), .multiple(let bs)):
            for a in as_ {
                for b in bs where a.overlaps(b) { return true }
            }
            return false
        }
    }

    @inline(__always)
    func overlaps(_ range: LBARange) -> Bool {
        switch self {
        case .empty:
            return false
        case .single(let a):
            return a.overlaps(range)
        case .multiple(let as_):
            for a in as_ where a.overlaps(range) { return true }
            return false
        }
    }
}

public enum IOSchedulerError: Error, LocalizedError, Sendable, Equatable {
    case staleConnectionGeneration(expected: UInt64, actual: UInt64)
    case bufferBudgetExceeded(requested: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .staleConnectionGeneration(let expected, let actual):
            return "Rejected completion from stale connection generation \(expected) (active generation is \(actual))."
        case .bufferBudgetExceeded(let requested, let limit):
            return "I/O buffer budget exceeded: requested \(requested) bytes against limit of \(limit) bytes."
        }
    }
}

/// Actor implementing the bounded, LBA-range-ordered scheduler.
///
/// Key invariants:
/// 1. At most `maxInFlightCommands` (default 8) and `maxInFlightBytes` (default 16 MiB)
///    are active concurrently; excess requests wait in FIFO order with backpressure.
/// 2. Non-overlapping LBA ranges run concurrently; overlapping writes, partial-block
///    RMWs, and conflicting reads/writes are serialized in arrival order.
/// 3. `Flush` waits for all prior writes/RMWs to finish before issuing `SYNCHRONIZE CACHE`,
///    and prevents subsequent writes/RMWs from crossing the barrier until completion.
/// 4. Already-queued, LBA-contiguous aligned writes with matching persistence policy (`fua`)
///    and no intervening range conflicts are coalesced immediately at dispatch time without
///    waiting for future requests. Coalesced writes preserve FUA and complete constituent
///    callers only after the combined write succeeds.
/// 5. Write/RMW/Flush errors invalidate the affected byte range in cache; completions from
///    an older `connectionGeneration` are isolated and rejected.
public actor IOScheduler {
    public typealias ReadExecutor = @Sendable (_ lba: UInt64, _ blocks: UInt32) async throws -> Data
    public typealias WriteExecutor = @Sendable (_ lba: UInt64, _ data: Data, _ fua: Bool) async throws -> Void
    public typealias RMWExecutor = @Sendable (_ range: LBARange, _ byteOffset: UInt64, _ data: Data, _ fua: Bool) async throws -> Void
    public typealias FlushExecutor = @Sendable () async throws -> Void
    public typealias UnmapExecutor = @Sendable () async throws -> Void
    public typealias CacheInvalidator = @Sendable (_ byteOffset: UInt64, _ byteLength: Int) -> Void
    public typealias CacheUpdater = @Sendable (_ byteOffset: UInt64, _ data: Data, _ generation: UInt64) -> Void
    public typealias GenerationProvider = @Sendable () async -> UInt64

    private enum OperationKind: Sendable {
        case read(
            range: LBARange,
            byteCount: Int,
            execute: ReadExecutor,
            continuation: CheckedContinuation<Data, any Error>
        )
        case write(
            range: LBARange,
            data: Data,
            fua: Bool,
            execute: WriteExecutor,
            continuation: CheckedContinuation<Void, any Error>
        )
        case rmw(
            range: LBARange,
            byteOffset: UInt64,
            data: Data,
            fua: Bool,
            execute: RMWExecutor,
            continuation: CheckedContinuation<Void, any Error>
        )
        case flush(
            execute: FlushExecutor,
            continuation: CheckedContinuation<Void, any Error>
        )
        case unmap(
            ranges: [LBARange],
            execute: UnmapExecutor,
            continuation: CheckedContinuation<Void, any Error>
        )
    }

    private struct QueuedEntry {
        let id: UInt64
        let enqueuedAtNanos: UInt64
        let generation: UInt64
        let kind: OperationKind
        var experiencedBackpressure: Bool = false
        var experiencedRangeConflict: Bool = false

        @inline(__always)
        var isWriteLike: Bool {
            switch kind {
            case .write, .rmw, .unmap: return true
            case .read, .flush: return false
            }
        }

        @inline(__always)
        var isFlush: Bool {
            if case .flush = kind { return true }
            return false
        }

        @inline(__always)
        var isRead: Bool {
            if case .read = kind { return true }
            return false
        }

        @inline(__always)
        var inlineRanges: InlineLBARanges {
            switch kind {
            case .read(let r, _, _, _): return .single(r)
            case .write(let r, _, _, _, _): return .single(r)
            case .rmw(let r, _, _, _, _, _): return .single(r)
            case .unmap(let ranges, _, _): return ranges.isEmpty ? .empty : .multiple(ranges)
            case .flush: return .empty
            }
        }

        @inline(__always)
        var byteCost: Int {
            switch kind {
            case .read(_, let bytes, _, _): return bytes
            case .write(_, let data, _, _, _): return data.count
            case .rmw(let range, _, let data, _, _, _): return max(data.count, Int(range.blockCount) * 4096)
            case .flush, .unmap: return 0
            }
        }

        func fail(_ error: any Error) {
            switch kind {
            case .read(_, _, _, let c): c.resume(throwing: error)
            case .write(_, _, _, _, let c): c.resume(throwing: error)
            case .rmw(_, _, _, _, _, let c): c.resume(throwing: error)
            case .flush(_, let c): c.resume(throwing: error)
            case .unmap(_, _, let c): c.resume(throwing: error)
            }
        }
    }

    private struct ActiveEntry {
        let id: UInt64
        let generation: UInt64
        let ranges: InlineLBARanges
        let isWriteLike: Bool
        let isFlush: Bool
        let byteCost: Int
    }

    public nonisolated let maxInFlightCommands: Int
    public nonisolated let maxInFlightReadCommands: Int
    public nonisolated let maxInFlightWriteCommands: Int
    private let maxTotalInFlightCommands: Int
    public nonisolated let maxInFlightBytes: Int
    public nonisolated let maxCoalesceBytes: Int
    public nonisolated let blockSize: UInt32
    private nonisolated let blockSizeU64: UInt64
    private nonisolated let blockSizeInt: Int
    public nonisolated let telemetry: IOTelemetryRecorder?
    private let generationProvider: GenerationProvider
    private let invalidateCache: CacheInvalidator?
    private let updateCache: CacheUpdater?

    private var nextID: UInt64 = 1
    private var queue: [QueuedEntry] = []
    private var queuedReadCount: Int = 0
    private var queuedFlushCount: Int = 0
    private var activeList: [ActiveEntry] = []
    private var activeFlushCount: Int = 0
    private var activeWriteLikeCount: Int = 0
    private var pendingEnqueueIDs: Set<UInt64> = []
    private var cancelledBeforeEnqueueIDs: Set<UInt64> = []
    private var inFlightCommands: Int = 0
    private var inFlightReadCommands: Int = 0
    private var inFlightWriteCommands: Int = 0
    private var inFlightBytes: Int = 0

    package var queuedEntryCount: Int {
        queue.count
    }

    package var activeEntryCount: Int {
        activeList.count
    }

    public init(
        maxInFlightCommands: Int = 8,
        maxInFlightReadCommands: Int? = nil,
        maxInFlightBytes: Int = 16 * 1024 * 1024,
        maxCoalesceBytes: Int = 256 * 1024,
        blockSize: UInt32 = 512,
        telemetry: IOTelemetryRecorder? = nil,
        generationProvider: @escaping GenerationProvider = { 1 },
        invalidateCache: CacheInvalidator? = nil,
        updateCache: CacheUpdater? = nil
    ) {
        let writeCap = max(1, maxInFlightCommands)
        let readCap = max(1, maxInFlightReadCommands ?? max(8, writeCap))
        let isDecoupled = (maxInFlightReadCommands != nil) || (readCap != writeCap)
        let clampedBlock = max(1, blockSize)
        self.maxInFlightCommands = writeCap
        self.maxInFlightReadCommands = readCap
        self.maxInFlightWriteCommands = writeCap
        self.maxTotalInFlightCommands = isDecoupled ? (readCap + writeCap) : max(readCap, writeCap)
        self.maxInFlightBytes = max(4096, maxInFlightBytes)
        self.maxCoalesceBytes = max(Int(clampedBlock), maxCoalesceBytes)
        self.blockSize = clampedBlock
        self.blockSizeU64 = UInt64(clampedBlock)
        self.blockSizeInt = Int(clampedBlock)
        self.telemetry = telemetry
        self.generationProvider = generationProvider
        self.invalidateCache = invalidateCache
        self.updateCache = updateCache
    }

    public var currentInFlightCommands: Int { inFlightCommands }
    public var currentInFlightReadCommands: Int { inFlightReadCommands }
    public var currentInFlightWriteCommands: Int { inFlightWriteCommands }
    public var currentInFlightBytes: Int { inFlightBytes }
    public var queuedCount: Int { queue.count }

    @inline(__always)
    private func decrementQueuedKindCount(_ entry: QueuedEntry) {
        if entry.isRead {
            queuedReadCount -= 1
        } else if entry.isFlush {
            queuedFlushCount -= 1
        }
    }

    private func cancelQueuedEntry(id: UInt64) {
        if let idx = queue.firstIndex(where: { $0.id == id }) {
            let removed = queue.remove(at: idx)
            decrementQueuedKindCount(removed)
            removed.fail(CancellationError())
            drain()
            return
        }
        if pendingEnqueueIDs.contains(id) {
            cancelledBeforeEnqueueIDs.insert(id)
        }
    }

    private func enqueueEntry(_ entry: QueuedEntry) {
        pendingEnqueueIDs.remove(entry.id)
        if cancelledBeforeEnqueueIDs.remove(entry.id) != nil || Task.isCancelled {
            entry.fail(CancellationError())
            return
        }
        var entry = entry
        if entry.isRead {
            queuedReadCount += 1
        } else if entry.isFlush {
            queuedFlushCount += 1
        }
        // O(1) saturation short-circuit: when no queued entry can possibly be admitted,
        // avoid an O(Q^2) conflict scan across the entire waiting queue on every enqueue.
        if inFlightCommands >= maxTotalInFlightCommands {
            entry.experiencedBackpressure = true
            queue.append(entry)
            return
        }
        if entry.isWriteLike && inFlightWriteCommands >= maxInFlightWriteCommands && queuedReadCount == 0 && queuedFlushCount == 0 {
            entry.experiencedBackpressure = true
            queue.append(entry)
            return
        }
        queue.append(entry)
        drain()
    }

    public func scheduleRead(
        lba: UInt64,
        blocks: UInt32,
        recordRequestSize: Bool = true,
        execute: @escaping ReadExecutor
    ) async throws -> Data {
        try Task.checkCancellation()
        let gen = await generationProvider()
        try Task.checkCancellation()
        let range = LBARange(startLBA: lba, blockCount: blocks)
        let bytes = Int(blocks) * blockSizeInt
        if recordRequestSize {
            telemetry?.recordReadRequest(bytes: bytes)
        }
        let ranges = InlineLBARanges.single(range)
        if queue.isEmpty,
           hasFastBudget(isWriteLike: false, isFlush: false, byteCost: bytes),
           !conflictsWithActive(ranges: ranges, isWriteLike: false, isFlush: false) {
            let id = allocateID()
            telemetry?.recordSchedulerWait(nanoseconds: 0, backpressure: false, rangeConflict: false)
            markActive(ActiveEntry(
                id: id,
                generation: gen,
                ranges: ranges,
                isWriteLike: false,
                isFlush: false,
                byteCost: bytes
            ))
            return try await runDirectRead(
                id: id,
                generation: gen,
                range: range,
                execute: execute
            )
        }

        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        let enqueuedAt = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: enqueuedAt,
                    generation: gen,
                    kind: .read(range: range, byteCount: bytes, execute: execute, continuation: continuation)
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    public func scheduleWrite(
        lba: UInt64,
        data: Data,
        fua: Bool = true,
        recordRequestSize: Bool = true,
        execute: @escaping WriteExecutor
    ) async throws {
        try Task.checkCancellation()
        let gen = await generationProvider()
        try Task.checkCancellation()
        let blocks = UInt32((data.count + blockSizeInt - 1) / blockSizeInt)
        let range = LBARange(startLBA: lba, blockCount: blocks)
        if recordRequestSize {
            telemetry?.recordWriteRequest(bytes: data.count, isRMW: false)
        }
        let ranges = InlineLBARanges.single(range)
        if queue.isEmpty,
           hasFastBudget(isWriteLike: true, isFlush: false, byteCost: data.count),
           !conflictsWithActive(ranges: ranges, isWriteLike: true, isFlush: false) {
            let id = allocateID()
            telemetry?.recordSchedulerWait(nanoseconds: 0, backpressure: false, rangeConflict: false)
            markActive(ActiveEntry(
                id: id,
                generation: gen,
                ranges: ranges,
                isWriteLike: true,
                isFlush: false,
                byteCost: data.count
            ))
            try await runDirectWrite(
                id: id,
                generation: gen,
                range: range,
                data: data,
                fua: fua,
                execute: execute
            )
            return
        }

        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        let enqueuedAt = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: enqueuedAt,
                    generation: gen,
                    kind: .write(range: range, data: data, fua: fua, execute: execute, continuation: continuation)
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    public func scheduleRMW(
        lbaRange: LBARange,
        byteOffset: UInt64,
        data: Data,
        fua: Bool = true,
        recordRequestSize: Bool = true,
        execute: @escaping RMWExecutor
    ) async throws {
        try Task.checkCancellation()
        let gen = await generationProvider()
        try Task.checkCancellation()
        if recordRequestSize {
            telemetry?.recordWriteRequest(bytes: data.count, isRMW: true)
        }
        let byteCost = max(data.count, Int(lbaRange.blockCount) * 4096)
        let ranges = InlineLBARanges.single(lbaRange)
        if queue.isEmpty,
           hasFastBudget(isWriteLike: true, isFlush: false, byteCost: byteCost),
           !conflictsWithActive(ranges: ranges, isWriteLike: true, isFlush: false) {
            let id = allocateID()
            telemetry?.recordSchedulerWait(nanoseconds: 0, backpressure: false, rangeConflict: false)
            markActive(ActiveEntry(
                id: id,
                generation: gen,
                ranges: ranges,
                isWriteLike: true,
                isFlush: false,
                byteCost: byteCost
            ))
            try await runDirectRMW(
                id: id,
                generation: gen,
                range: lbaRange,
                byteOffset: byteOffset,
                data: data,
                fua: fua,
                execute: execute
            )
            return
        }

        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        let enqueuedAt = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: enqueuedAt,
                    generation: gen,
                    kind: .rmw(
                        range: lbaRange,
                        byteOffset: byteOffset,
                        data: data,
                        fua: fua,
                        execute: execute,
                        continuation: continuation
                    )
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    public func scheduleFlush(
        execute: @escaping FlushExecutor
    ) async throws {
        try Task.checkCancellation()
        let gen = await generationProvider()
        try Task.checkCancellation()
        if queue.isEmpty,
           hasFastBudget(isWriteLike: false, isFlush: true, byteCost: 0),
           !conflictsWithActive(ranges: .empty, isWriteLike: false, isFlush: true) {
            let id = allocateID()
            telemetry?.recordSchedulerWait(nanoseconds: 0, backpressure: false, rangeConflict: false)
            markActive(ActiveEntry(
                id: id,
                generation: gen,
                ranges: .empty,
                isWriteLike: false,
                isFlush: true,
                byteCost: 0
            ))
            try await runDirectFlush(id: id, generation: gen, execute: execute)
            return
        }

        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        let enqueuedAt = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: enqueuedAt,
                    generation: gen,
                    kind: .flush(execute: execute, continuation: continuation)
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    public func scheduleUnmap(
        ranges: [LBARange],
        execute: @escaping UnmapExecutor
    ) async throws {
        try Task.checkCancellation()
        let gen = await generationProvider()
        try Task.checkCancellation()
        let inlineRanges: InlineLBARanges = ranges.isEmpty ? .empty : .multiple(ranges)
        if queue.isEmpty,
           hasFastBudget(isWriteLike: true, isFlush: false, byteCost: 0),
           !conflictsWithActive(ranges: inlineRanges, isWriteLike: true, isFlush: false) {
            let id = allocateID()
            telemetry?.recordSchedulerWait(nanoseconds: 0, backpressure: false, rangeConflict: false)
            markActive(ActiveEntry(
                id: id,
                generation: gen,
                ranges: inlineRanges,
                isWriteLike: true,
                isFlush: false,
                byteCost: 0
            ))
            try await runDirectUnmap(id: id, generation: gen, ranges: ranges, execute: execute)
            return
        }

        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        let enqueuedAt = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: enqueuedAt,
                    generation: gen,
                    kind: .unmap(ranges: ranges, execute: execute, continuation: continuation)
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    @inline(__always)
    private func allocateID() -> UInt64 {
        let id = nextID
        nextID &+= 1
        return id
    }

    @inline(__always)
    private func hasFastBudget(isWriteLike: Bool, isFlush: Bool, byteCost: Int) -> Bool {
        if inFlightCommands >= maxTotalInFlightCommands { return false }
        if isWriteLike {
            if inFlightWriteCommands >= maxInFlightWriteCommands { return false }
        } else if !isFlush {
            if inFlightReadCommands >= maxInFlightReadCommands { return false }
        }
        if inFlightCommands == 0 { return true }
        return (inFlightBytes + byteCost) <= maxInFlightBytes
    }

    @inline(__always)
    private func hasBudget(for candidate: QueuedEntry) -> Bool {
        hasFastBudget(isWriteLike: candidate.isWriteLike, isFlush: candidate.isFlush, byteCost: candidate.byteCost)
    }

    @inline(__always)
    private func conflictsWithActive(ranges: InlineLBARanges, isWriteLike: Bool, isFlush: Bool) -> Bool {
        if activeList.isEmpty { return false }
        if isFlush {
            return activeWriteLikeCount > 0 || activeFlushCount > 0
        }
        if isWriteLike && activeFlushCount > 0 {
            return true
        }
        if !isWriteLike && activeWriteLikeCount == 0 {
            return false
        }
        guard !ranges.isEmpty else { return false }
        for act in activeList {
            if !isWriteLike && !act.isWriteLike { continue }
            if ranges.overlaps(act.ranges) {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private func conflictsWithActive(_ candidate: QueuedEntry) -> Bool {
        conflictsWithActive(ranges: candidate.inlineRanges, isWriteLike: candidate.isWriteLike, isFlush: candidate.isFlush)
    }

    private func conflictsWithEarlierQueued(_ candidate: QueuedEntry, beforeIndex index: Int) -> Bool {
        guard index > 0 else { return false }
        let cWrite = candidate.isWriteLike
        let cFlush = candidate.isFlush
        let cRanges = candidate.inlineRanges
        for i in 0..<index {
            let earlier = queue[i]
            let eWrite = earlier.isWriteLike
            let eFlush = earlier.isFlush
            if cFlush && (eWrite || eFlush) {
                return true
            }
            if cWrite && eFlush {
                return true
            }
            if (cWrite || eWrite) && !cRanges.isEmpty && cRanges.overlaps(earlier.inlineRanges) {
                return true
            }
        }
        return false
    }

    private func drain() {
        if queue.isEmpty || inFlightCommands >= maxTotalInFlightCommands {
            return
        }
        var idx = 0
        var earlierWriteLike = 0
        var earlierFlush = 0
        while idx < queue.count {
            if inFlightCommands >= maxTotalInFlightCommands {
                break
            }
            let candidate = queue[idx]
            let cWrite = candidate.isWriteLike
            let cFlush = candidate.isFlush

            // Check O(1) admission budget before O(Q) range-conflict scans so
            // saturated write/read queues never trigger O(Q^2) scans.
            if !hasBudget(for: candidate) {
                queue[idx].experiencedBackpressure = true
                if cWrite { earlierWriteLike += 1 }
                if cFlush { earlierFlush += 1 }
                idx += 1
                continue
            }

            let earlierConflict: Bool
            if idx == 0 {
                earlierConflict = false
            } else if cFlush {
                earlierConflict = (earlierWriteLike > 0 || earlierFlush > 0)
            } else if cWrite && earlierFlush > 0 {
                earlierConflict = true
            } else if !cWrite && earlierWriteLike == 0 {
                earlierConflict = false
            } else {
                earlierConflict = conflictsWithEarlierQueued(candidate, beforeIndex: idx)
            }

            if earlierConflict || conflictsWithActive(candidate) {
                queue[idx].experiencedRangeConflict = true
                if cWrite { earlierWriteLike += 1 }
                if cFlush { earlierFlush += 1 }
                idx += 1
                continue
            }

            let removed = queue.remove(at: idx)
            decrementQueuedKindCount(removed)

            switch removed.kind {
            case .write(let baseRange, let baseData, let baseFUA, let baseExec, let baseCont):
                // Coalesce already-queued, LBA-contiguous aligned writes with identical
                // FUA policy and generation, without waiting for future requests.
                // Multi-hop concurrent dispatch (e.g. DriverKit 4 KiB bursts or
                // concurrent Swift task groups) can permute arrival order among
                // disjoint blocks. Build the maximal eligible contiguous chain
                // around `removed`, then anchor the coalesced window at the chain's
                // left (or right) edge whenever `removed` fits within `effectiveCap`
                // of an edge — guaranteeing minimum chunk fragmentation (never
                // punching a middle hole out of a contiguous run) while always
                // including `removed` so no write can be starved.
                let effectiveCap = (inFlightCommands == 0)
                    ? maxCoalesceBytes
                    : min(maxCoalesceBytes, max(baseData.count, maxInFlightBytes - inFlightBytes))

                if idx >= queue.count || baseData.count >= effectiveCap {
                    if let telemetry {
                        let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                        telemetry.recordSchedulerWait(
                            nanoseconds: waitNanos,
                            backpressure: removed.experiencedBackpressure,
                            rangeConflict: removed.experiencedRangeConflict
                        )
                    }
                    dispatchCoalescedWrite(
                        id: removed.id,
                        generation: removed.generation,
                        range: baseRange,
                        data: baseData,
                        fua: baseFUA,
                        execute: baseExec,
                        continuations: [baseCont]
                    )
                    continue
                }

                struct ChainItem {
                    let queueIndex: Int?   // nil for `removed`
                    let range: LBARange
                    let data: Data
                    let continuation: CheckedContinuation<Void, any Error>
                }

                var suffixChain: [ChainItem] = [
                    ChainItem(queueIndex: nil, range: baseRange, data: baseData, continuation: baseCont)
                ]
                var prefixReversed: [ChainItem] = []

                // Fast Pass 1: find first flush barrier (no write after a flush may cross it),
                // extend `suffixChain` inline for ascending runs, and detect out-of-order writes.
                var tailRange = baseRange
                let headRangeInit = baseRange
                var limitIdx = queue.count
                var usedInline = [Bool](repeating: false, count: queue.count - idx)
                var sawOutOfOrderWrite = false
                var sawNonWriteBeforeTail = (idx > 0)
                var minScannedStart = baseRange.startLBA
                var maxScannedEnd = baseRange.endLBA

                for scanIdx in idx..<queue.count {
                    let cand = queue[scanIdx]
                    if cand.isFlush {
                        limitIdx = scanIdx
                        break
                    }
                    guard cand.generation == removed.generation,
                          case .write(let nextRange, let nextData, let nextFUA, _, let nextCont) = cand.kind,
                          nextFUA == baseFUA
                    else {
                        sawNonWriteBeforeTail = true
                        continue
                    }
                    if tailRange.isImmediatelyContiguous(before: nextRange) {
                        let conflictFree: Bool
                        if !sawNonWriteBeforeTail && !sawOutOfOrderWrite && nextRange.startLBA >= maxScannedEnd {
                            // Strictly ascending disjoint write run with zero intervening non-writes:
                            // guaranteed conflict-free against 0..<scanIdx in O(1).
                            conflictFree = !conflictsWithActive(ranges: .single(nextRange), isWriteLike: true, isFlush: false)
                        } else {
                            conflictFree = !conflictsWithEarlierQueued(cand, beforeIndex: scanIdx)
                                && !conflictsWithActive(ranges: .single(nextRange), isWriteLike: true, isFlush: false)
                        }
                        if conflictFree {
                            suffixChain.append(ChainItem(
                                queueIndex: scanIdx,
                                range: nextRange,
                                data: nextData,
                                continuation: nextCont
                            ))
                            usedInline[scanIdx - idx] = true
                            tailRange = nextRange
                            if nextRange.endLBA > maxScannedEnd { maxScannedEnd = nextRange.endLBA }
                            continue
                        }
                    }
                    sawOutOfOrderWrite = true
                    if nextRange.startLBA < minScannedStart { minScannedStart = nextRange.startLBA }
                    if nextRange.endLBA > maxScannedEnd { maxScannedEnd = nextRange.endLBA }
                }

                // Pass 2 (only when out-of-order / prepending writes exist):
                // O(Q) hash index by startLBA / endLBA — only the first occurrence per
                // startLBA or endLBA can ever be conflict-free (any later write sharing
                // startLBA or endLBA overlaps the earlier one).
                if sawOutOfOrderWrite && limitIdx > idx {
                    var byStart: [UInt64: Int] = [:]
                    var byEnd: [UInt64: Int] = [:]
                    byStart.reserveCapacity(limitIdx - idx)
                    byEnd.reserveCapacity(limitIdx - idx)
                    for scanIdx in idx..<limitIdx {
                        if usedInline[scanIdx - idx] { continue }
                        let cand = queue[scanIdx]
                        guard cand.generation == removed.generation,
                              case .write(let r, _, let fua, _, _) = cand.kind,
                              fua == baseFUA,
                              r.blockCount > 0
                        else { continue }
                        if byStart[r.startLBA] == nil { byStart[r.startLBA] = scanIdx }
                        if byEnd[r.endLBA] == nil { byEnd[r.endLBA] = scanIdx }
                    }

                    // Extend right from tailRange.endLBA in O(1) lookup per link.
                    while let scanIdx = byStart[tailRange.endLBA] {
                        if usedInline[scanIdx - idx] { break }
                        let cand = queue[scanIdx]
                        guard case .write(let r, let d, _, _, let c) = cand.kind,
                              tailRange.isImmediatelyContiguous(before: r),
                              !conflictsWithEarlierQueued(cand, beforeIndex: scanIdx),
                              !conflictsWithActive(ranges: .single(r), isWriteLike: true, isFlush: false)
                        else { break }
                        usedInline[scanIdx - idx] = true
                        suffixChain.append(ChainItem(queueIndex: scanIdx, range: r, data: d, continuation: c))
                        tailRange = r
                    }

                    // Extend left from headRange.startLBA in O(1) lookup per link.
                    var headRange = headRangeInit
                    while let scanIdx = byEnd[headRange.startLBA] {
                        if usedInline[scanIdx - idx] { break }
                        let cand = queue[scanIdx]
                        guard case .write(let r, let d, _, _, let c) = cand.kind,
                              r.isImmediatelyContiguous(before: headRange),
                              !conflictsWithEarlierQueued(cand, beforeIndex: scanIdx),
                              !conflictsWithActive(ranges: .single(r), isWriteLike: true, isFlush: false)
                        else { break }
                        usedInline[scanIdx - idx] = true
                        prefixReversed.append(ChainItem(queueIndex: scanIdx, range: r, data: d, continuation: c))
                        headRange = r
                    }
                }

                let chain: [ChainItem]
                let basePos: Int
                if prefixReversed.isEmpty {
                    chain = suffixChain
                    basePos = 0
                } else {
                    var combinedChain: [ChainItem] = []
                    combinedChain.reserveCapacity(prefixReversed.count + suffixChain.count)
                    for item in prefixReversed.reversed() {
                        combinedChain.append(item)
                    }
                    basePos = prefixReversed.count
                    combinedChain.append(contentsOf: suffixChain)
                    chain = combinedChain
                }

                var prefixBytesToBase = 0
                for i in 0...basePos { prefixBytesToBase += chain[i].data.count }
                var suffixBytesFromBase = 0
                for i in basePos..<chain.count { suffixBytesFromBase += chain[i].data.count }

                let selectedSlice: ArraySlice<ChainItem>
                if prefixBytesToBase <= effectiveCap {
                    var total = prefixBytesToBase
                    var end = basePos + 1
                    while end < chain.count && (total + chain[end].data.count) <= effectiveCap {
                        total += chain[end].data.count
                        end += 1
                    }
                    selectedSlice = chain[0..<end]
                } else if suffixBytesFromBase <= effectiveCap {
                    var total = suffixBytesFromBase
                    var start = basePos
                    while start > 0 && (total + chain[start - 1].data.count) <= effectiveCap {
                        start -= 1
                        total += chain[start].data.count
                    }
                    selectedSlice = chain[start..<chain.count]
                } else {
                    var total = chain[basePos].data.count
                    var end = basePos + 1
                    while end < chain.count && (total + chain[end].data.count) <= effectiveCap {
                        total += chain[end].data.count
                        end += 1
                    }
                    var start = basePos
                    while start > 0 && (total + chain[start - 1].data.count) <= effectiveCap {
                        start -= 1
                        total += chain[start].data.count
                    }
                    selectedSlice = chain[start..<end]
                }

                // Single O(Q) in-place compaction pass removing all selected queued entries.
                let nowNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
                if selectedSlice.count > 1 {
                    var removeMask = [Bool](repeating: false, count: queue.count - idx)
                    for item in selectedSlice {
                        if let qIdx = item.queueIndex {
                            removeMask[qIdx - idx] = true
                        }
                    }
                    var writeCursor = idx
                    for readCursor in idx..<queue.count {
                        if removeMask[readCursor - idx] {
                            if let telemetry {
                                let popped = queue[readCursor]
                                telemetry.recordSchedulerWait(
                                    nanoseconds: nowNanos &- popped.enqueuedAtNanos,
                                    backpressure: popped.experiencedBackpressure,
                                    rangeConflict: popped.experiencedRangeConflict
                                )
                            }
                        } else {
                            if writeCursor != readCursor {
                                queue[writeCursor] = queue[readCursor]
                            }
                            writeCursor += 1
                        }
                    }
                    if writeCursor < queue.count {
                        queue.removeSubrange(writeCursor..<queue.count)
                    }
                }

                var totalBlocks: UInt32 = 0
                var totalBytes = 0
                for item in selectedSlice {
                    totalBlocks &+= item.range.blockCount
                    totalBytes += item.data.count
                }
                let mergedRange = LBARange(
                    startLBA: selectedSlice.first!.range.startLBA,
                    blockCount: totalBlocks
                )
                let mergedData: Data
                if selectedSlice.count == 1 {
                    mergedData = baseData
                } else if let ptr = malloc(totalBytes) {
                    var offset = 0
                    for item in selectedSlice {
                        let count = item.data.count
                        item.data.withUnsafeBytes { src in
                            if let srcBase = src.baseAddress {
                                memcpy(ptr.advanced(by: offset), srcBase, count)
                            }
                        }
                        offset += count
                    }
                    mergedData = Data(bytesNoCopy: ptr, count: totalBytes, deallocator: .free)
                } else {
                    var combined = Data(capacity: totalBytes)
                    for item in selectedSlice {
                        combined.append(item.data)
                    }
                    mergedData = combined
                }
                var continuations: [CheckedContinuation<Void, any Error>] = []
                continuations.reserveCapacity(selectedSlice.count)
                for item in selectedSlice {
                    continuations.append(item.continuation)
                }

                if continuations.count > 1 {
                    telemetry?.recordCoalescedWrite(mergedCount: continuations.count)
                }

                if let telemetry {
                    telemetry.recordSchedulerWait(
                        nanoseconds: nowNanos &- removed.enqueuedAtNanos,
                        backpressure: removed.experiencedBackpressure,
                        rangeConflict: removed.experiencedRangeConflict
                    )
                }

                dispatchCoalescedWrite(
                    id: removed.id,
                    generation: removed.generation,
                    range: mergedRange,
                    data: mergedData,
                    fua: baseFUA,
                    execute: baseExec,
                    continuations: continuations
                )

            case .read(let range, let byteCount, let execute, let continuation):
                if let telemetry {
                    let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                    telemetry.recordSchedulerWait(
                        nanoseconds: waitNanos,
                        backpressure: removed.experiencedBackpressure,
                        rangeConflict: removed.experiencedRangeConflict
                    )
                }
                dispatchRead(
                    id: removed.id,
                    generation: removed.generation,
                    range: range,
                    byteCount: byteCount,
                    execute: execute,
                    continuation: continuation
                )

            case .rmw(let range, let byteOffset, let data, let fua, let execute, let continuation):
                if let telemetry {
                    let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                    telemetry.recordSchedulerWait(
                        nanoseconds: waitNanos,
                        backpressure: removed.experiencedBackpressure,
                        rangeConflict: removed.experiencedRangeConflict
                    )
                }
                dispatchRMW(
                    id: removed.id,
                    generation: removed.generation,
                    range: range,
                    byteOffset: byteOffset,
                    data: data,
                    fua: fua,
                    byteCost: removed.byteCost,
                    execute: execute,
                    continuation: continuation
                )

            case .flush(let execute, let continuation):
                if let telemetry {
                    let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                    telemetry.recordSchedulerWait(
                        nanoseconds: waitNanos,
                        backpressure: removed.experiencedBackpressure,
                        rangeConflict: removed.experiencedRangeConflict
                    )
                }
                dispatchFlush(
                    id: removed.id,
                    generation: removed.generation,
                    execute: execute,
                    continuation: continuation
                )

            case .unmap(let ranges, let execute, let continuation):
                if let telemetry {
                    let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                    telemetry.recordSchedulerWait(
                        nanoseconds: waitNanos,
                        backpressure: removed.experiencedBackpressure,
                        rangeConflict: removed.experiencedRangeConflict
                    )
                }
                dispatchUnmap(
                    id: removed.id,
                    generation: removed.generation,
                    ranges: ranges,
                    execute: execute,
                    continuation: continuation
                )
            }
        }
    }

    @inline(__always)
    private func markActive(_ entry: ActiveEntry) {
        activeList.append(entry)
        inFlightCommands += 1
        if entry.isWriteLike {
            inFlightWriteCommands += 1
            activeWriteLikeCount += 1
        } else if entry.isFlush {
            activeFlushCount += 1
        } else {
            inFlightReadCommands += 1
        }
        inFlightBytes += entry.byteCost
        telemetry?.enterInFlight(commands: 1, bytes: entry.byteCost)
    }

    private func finishActive(id: UInt64) {
        if let idx = activeList.firstIndex(where: { $0.id == id }) {
            let old = activeList[idx]
            let lastIdx = activeList.count - 1
            if idx != lastIdx {
                activeList[idx] = activeList[lastIdx]
            }
            activeList.removeLast()

            inFlightCommands = max(0, inFlightCommands - 1)
            if old.isWriteLike {
                inFlightWriteCommands = max(0, inFlightWriteCommands - 1)
                activeWriteLikeCount = max(0, activeWriteLikeCount - 1)
            } else if old.isFlush {
                activeFlushCount = max(0, activeFlushCount - 1)
            } else {
                inFlightReadCommands = max(0, inFlightReadCommands - 1)
            }
            inFlightBytes = max(0, inFlightBytes - old.byteCost)
            telemetry?.leaveInFlight(commands: 1, bytes: old.byteCost)
        }
        if !queue.isEmpty {
            drain()
        }
    }

    // MARK: - Direct Caller-Executed Fast Paths (Zero Extra Task / Continuation)

    private nonisolated func runDirectRead(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        execute: @escaping ReadExecutor
    ) async throws -> Data {
        let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        do {
            let data = try await execute(range.startLBA, range.blockCount)
            let currentGenAfter = await generationProvider()
            if currentGenAfter != generation {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: generation,
                    actual: currentGenAfter
                )
            }
            if let telemetry {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry.recordSCSICompletion(kind: .read, nanoseconds: elapsed)
            }
            await finishActive(id: id)
            return data
        } catch {
            await finishActive(id: id)
            throw error
        }
    }

    private nonisolated func runDirectWrite(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        data: Data,
        fua: Bool,
        execute: @escaping WriteExecutor
    ) async throws {
        let byteOffset = range.startLBA &* blockSizeU64
        let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        do {
            try await execute(range.startLBA, data, fua)
            let currentGenAfter = await generationProvider()
            if currentGenAfter != generation {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: generation,
                    actual: currentGenAfter
                )
            }
            if let telemetry {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
            }
            await completeDirectWriteSuccess(id: id, generation: generation, byteOffset: byteOffset, data: data)
        } catch {
            await completeDirectWriteFailure(id: id, byteOffset: byteOffset, byteLength: data.count)
            throw error
        }
    }

    private func completeDirectWriteSuccess(id: UInt64, generation: UInt64, byteOffset: UInt64, data: Data) {
        updateCache?(byteOffset, data, generation)
        finishActive(id: id)
    }

    private func completeDirectWriteFailure(id: UInt64, byteOffset: UInt64, byteLength: Int) {
        invalidateCache?(byteOffset, byteLength)
        telemetry?.recordCacheInvalidation()
        finishActive(id: id)
    }

    private nonisolated func runDirectRMW(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        byteOffset: UInt64,
        data: Data,
        fua: Bool,
        execute: @escaping RMWExecutor
    ) async throws {
        let alignedByteOffset = range.startLBA &* blockSizeU64
        let alignedByteLength = Int(range.blockCount) * blockSizeInt
        let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        do {
            try await execute(range, byteOffset, data, fua)
            let currentGenAfter = await generationProvider()
            if currentGenAfter != generation {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: generation,
                    actual: currentGenAfter
                )
            }
            if let telemetry {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
            }
            await completeDirectWriteSuccess(id: id, generation: generation, byteOffset: byteOffset, data: data)
        } catch {
            await completeDirectWriteFailure(id: id, byteOffset: alignedByteOffset, byteLength: alignedByteLength)
            throw error
        }
    }

    private nonisolated func runDirectFlush(
        id: UInt64,
        generation: UInt64,
        execute: @escaping FlushExecutor
    ) async throws {
        let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
        do {
            try await execute()
            let currentGenAfter = await generationProvider()
            if currentGenAfter != generation {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: generation,
                    actual: currentGenAfter
                )
            }
            if let telemetry {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry.recordSCSICompletion(kind: .flush, nanoseconds: elapsed)
            }
            await finishActive(id: id)
        } catch {
            await finishActive(id: id)
            throw error
        }
    }

    private nonisolated func runDirectUnmap(
        id: UInt64,
        generation: UInt64,
        ranges: [LBARange],
        execute: @escaping UnmapExecutor
    ) async throws {
        do {
            try await execute()
            let currentGenAfter = await generationProvider()
            if currentGenAfter != generation {
                throw IOSchedulerError.staleConnectionGeneration(
                    expected: generation,
                    actual: currentGenAfter
                )
            }
            await completeDirectUnmap(id: id, ranges: ranges)
        } catch {
            await completeDirectUnmap(id: id, ranges: ranges)
            throw error
        }
    }

    private func completeDirectUnmap(id: UInt64, ranges: [LBARange]) {
        for range in ranges where range.blockCount > 0 {
            let (byteLen, lenOverflow) = UInt64(range.blockCount).multipliedReportingOverflow(by: blockSizeU64)
            let (byteOffset, offOverflow) = range.startLBA.multipliedReportingOverflow(by: blockSizeU64)
            if !lenOverflow, !offOverflow, byteLen <= UInt64(Int.max) {
                invalidateCache?(byteOffset, Int(byteLen))
                telemetry?.recordCacheInvalidation()
            }
        }
        finishActive(id: id)
    }

    // MARK: - Queued Dispatch Paths

    private func dispatchRead(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        byteCount: Int,
        execute: @escaping ReadExecutor,
        continuation: CheckedContinuation<Data, any Error>
    ) {
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: .single(range),
            isWriteLike: false,
            isFlush: false,
            byteCost: byteCount
        ))
        Task {
            let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
            let result: Result<Data, any Error>
            do {
                let currentGenBefore = await generationProvider()
                if currentGenBefore != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenBefore
                    )
                }
                let data = try await execute(range.startLBA, range.blockCount)
                let currentGenAfter = await generationProvider()
                if currentGenAfter != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenAfter
                    )
                }
                if let telemetry {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                    telemetry.recordSCSICompletion(kind: .read, nanoseconds: elapsed)
                }
                result = .success(data)
            } catch {
                result = .failure(error)
            }
            self.completeRead(id: id, result: result, continuation: continuation)
        }
    }

    private func completeRead(
        id: UInt64,
        result: Result<Data, any Error>,
        continuation: CheckedContinuation<Data, any Error>
    ) {
        finishActive(id: id)
        continuation.resume(with: result)
    }

    private func dispatchCoalescedWrite(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        data: Data,
        fua: Bool,
        execute: @escaping WriteExecutor,
        continuations: [CheckedContinuation<Void, any Error>]
    ) {
        let byteCount = data.count
        let byteOffset = range.startLBA &* blockSizeU64
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: .single(range),
            isWriteLike: true,
            isFlush: false,
            byteCost: byteCount
        ))
        Task {
            let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
            let result: Result<Void, any Error>
            do {
                let currentGenBefore = await generationProvider()
                if currentGenBefore != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenBefore
                    )
                }
                try await execute(range.startLBA, data, fua)
                let currentGenAfter = await generationProvider()
                if currentGenAfter != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenAfter
                    )
                }
                if let telemetry {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                    telemetry.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self.completeCoalescedWrite(
                id: id,
                generation: generation,
                byteOffset: byteOffset,
                data: data,
                result: result,
                continuations: continuations
            )
        }
    }

    private func completeCoalescedWrite(
        id: UInt64,
        generation: UInt64,
        byteOffset: UInt64,
        data: Data,
        result: Result<Void, any Error>,
        continuations: [CheckedContinuation<Void, any Error>]
    ) {
        switch result {
        case .success:
            updateCache?(byteOffset, data, generation)
        case .failure:
            invalidateCache?(byteOffset, data.count)
            telemetry?.recordCacheInvalidation()
        }
        finishActive(id: id)
        for cont in continuations {
            cont.resume(with: result)
        }
    }

    private func dispatchRMW(
        id: UInt64,
        generation: UInt64,
        range: LBARange,
        byteOffset: UInt64,
        data: Data,
        fua: Bool,
        byteCost: Int,
        execute: @escaping RMWExecutor,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        let alignedByteOffset = range.startLBA &* blockSizeU64
        let alignedByteLength = Int(range.blockCount) * blockSizeInt
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: .single(range),
            isWriteLike: true,
            isFlush: false,
            byteCost: byteCost
        ))
        Task {
            let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
            let result: Result<Void, any Error>
            do {
                let currentGenBefore = await generationProvider()
                if currentGenBefore != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenBefore
                    )
                }
                try await execute(range, byteOffset, data, fua)
                let currentGenAfter = await generationProvider()
                if currentGenAfter != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenAfter
                    )
                }
                if let telemetry {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                    telemetry.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self.completeRMW(
                id: id,
                generation: generation,
                byteOffset: byteOffset,
                data: data,
                alignedByteOffset: alignedByteOffset,
                alignedByteLength: alignedByteLength,
                result: result,
                continuation: continuation
            )
        }
    }

    private func completeRMW(
        id: UInt64,
        generation: UInt64,
        byteOffset: UInt64,
        data: Data,
        alignedByteOffset: UInt64,
        alignedByteLength: Int,
        result: Result<Void, any Error>,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch result {
        case .success:
            updateCache?(byteOffset, data, generation)
        case .failure:
            invalidateCache?(alignedByteOffset, alignedByteLength)
            telemetry?.recordCacheInvalidation()
        }
        finishActive(id: id)
        continuation.resume(with: result)
    }

    private func dispatchFlush(
        id: UInt64,
        generation: UInt64,
        execute: @escaping FlushExecutor,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: .empty,
            isWriteLike: false,
            isFlush: true,
            byteCost: 0
        ))
        Task {
            let startNanos = telemetry != nil ? DispatchTime.now().uptimeNanoseconds : 0
            let result: Result<Void, any Error>
            do {
                let currentGenBefore = await generationProvider()
                if currentGenBefore != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenBefore
                    )
                }
                try await execute()
                let currentGenAfter = await generationProvider()
                if currentGenAfter != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenAfter
                    )
                }
                if let telemetry {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                    telemetry.recordSCSICompletion(kind: .flush, nanoseconds: elapsed)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self.completeFlush(id: id, result: result, continuation: continuation)
        }
    }

    private func completeFlush(
        id: UInt64,
        result: Result<Void, any Error>,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        finishActive(id: id)
        continuation.resume(with: result)
    }

    private func dispatchUnmap(
        id: UInt64,
        generation: UInt64,
        ranges: [LBARange],
        execute: @escaping UnmapExecutor,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: ranges.isEmpty ? .empty : .multiple(ranges),
            isWriteLike: true,
            isFlush: false,
            byteCost: 0
        ))
        Task {
            let result: Result<Void, any Error>
            do {
                let currentGenBefore = await generationProvider()
                if currentGenBefore != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenBefore
                    )
                }
                try await execute()
                let currentGenAfter = await generationProvider()
                if currentGenAfter != generation {
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: generation,
                        actual: currentGenAfter
                    )
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self.completeUnmap(id: id, ranges: ranges, result: result, continuation: continuation)
        }
    }

    private func completeUnmap(
        id: UInt64,
        ranges: [LBARange],
        result: Result<Void, any Error>,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        for range in ranges where range.blockCount > 0 {
            let (byteLen, lenOverflow) = UInt64(range.blockCount).multipliedReportingOverflow(by: blockSizeU64)
            let (byteOffset, offOverflow) = range.startLBA.multipliedReportingOverflow(by: blockSizeU64)
            if !lenOverflow, !offOverflow, byteLen <= UInt64(Int.max) {
                invalidateCache?(byteOffset, Int(byteLen))
                telemetry?.recordCacheInvalidation()
            }
        }
        finishActive(id: id)
        continuation.resume(with: result)
    }
}
