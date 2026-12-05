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

    public var endLBA: UInt64 {
        startLBA &+ UInt64(blockCount)
    }

    public init(startLBA: UInt64, blockCount: UInt32) {
        self.startLBA = startLBA
        self.blockCount = blockCount
    }

    public func overlaps(_ other: LBARange) -> Bool {
        guard blockCount > 0 && other.blockCount > 0 else { return false }
        return startLBA < other.endLBA && other.startLBA < endLBA
    }

    public func isImmediatelyContiguous(before next: LBARange) -> Bool {
        blockCount > 0 && next.blockCount > 0 && endLBA == next.startLBA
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

        var isWriteLike: Bool {
            switch kind {
            case .write, .rmw, .unmap: return true
            case .read, .flush: return false
            }
        }

        var isFlush: Bool {
            if case .flush = kind { return true }
            return false
        }

        var lbaRanges: [LBARange] {
            switch kind {
            case .read(let r, _, _, _): return [r]
            case .write(let r, _, _, _, _): return [r]
            case .rmw(let r, _, _, _, _, _): return [r]
            case .unmap(let ranges, _, _): return ranges
            case .flush: return []
            }
        }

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
        let ranges: [LBARange]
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
    public nonisolated let telemetry: IOTelemetryRecorder?
    private let generationProvider: GenerationProvider
    private let invalidateCache: CacheInvalidator?
    private let updateCache: CacheUpdater?

    private var nextID: UInt64 = 1
    private var queue: [QueuedEntry] = []
    private var active: [UInt64: ActiveEntry] = [:]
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
        active.count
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
        self.maxInFlightCommands = writeCap
        self.maxInFlightReadCommands = readCap
        self.maxInFlightWriteCommands = writeCap
        self.maxTotalInFlightCommands = isDecoupled ? (readCap + writeCap) : max(readCap, writeCap)
        self.maxInFlightBytes = max(4096, maxInFlightBytes)
        self.maxCoalesceBytes = max(Int(blockSize), maxCoalesceBytes)
        self.blockSize = max(1, blockSize)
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

    private func cancelQueuedEntry(id: UInt64) {
        if let idx = queue.firstIndex(where: { $0.id == id }) {
            let removed = queue.remove(at: idx)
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
        let bytes = Int(blocks) * Int(blockSize)
        if recordRequestSize {
            telemetry?.recordReadRequest(bytes: bytes)
        }
        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: DispatchTime.now().uptimeNanoseconds,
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
        let blocks = UInt32((data.count + Int(blockSize) - 1) / Int(blockSize))
        let range = LBARange(startLBA: lba, blockCount: blocks)
        if recordRequestSize {
            telemetry?.recordWriteRequest(bytes: data.count, isRMW: false)
        }
        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: DispatchTime.now().uptimeNanoseconds,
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
        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: DispatchTime.now().uptimeNanoseconds,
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
        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: DispatchTime.now().uptimeNanoseconds,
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
        let id = allocateID()
        pendingEnqueueIDs.insert(id)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = QueuedEntry(
                    id: id,
                    enqueuedAtNanos: DispatchTime.now().uptimeNanoseconds,
                    generation: gen,
                    kind: .unmap(ranges: ranges, execute: execute, continuation: continuation)
                )
                enqueueEntry(entry)
            }
        } onCancel: {
            Task { await self.cancelQueuedEntry(id: id) }
        }
    }

    private func allocateID() -> UInt64 {
        defer { nextID &+= 1 }
        return nextID
    }

    private func hasBudget(for candidate: QueuedEntry) -> Bool {
        if inFlightCommands >= maxTotalInFlightCommands { return false }
        if candidate.isWriteLike {
            if inFlightWriteCommands >= maxInFlightWriteCommands { return false }
        } else if !candidate.isFlush {
            if inFlightReadCommands >= maxInFlightReadCommands { return false }
        }
        if inFlightCommands == 0 { return true }
        return (inFlightBytes + candidate.byteCost) <= maxInFlightBytes
    }

    private static func rangesOverlap(_ lhs: [LBARange], _ rhs: [LBARange]) -> Bool {
        for a in lhs {
            for b in rhs {
                if a.overlaps(b) { return true }
            }
        }
        return false
    }

    private func conflictsWithActive(_ candidate: QueuedEntry) -> Bool {
        if candidate.isFlush {
            return active.values.contains { $0.isWriteLike || $0.isFlush }
        }
        if candidate.isWriteLike && active.values.contains(where: \.isFlush) {
            return true
        }
        let candidateRanges = candidate.lbaRanges
        guard !candidateRanges.isEmpty else { return false }
        for act in active.values {
            guard !act.ranges.isEmpty else { continue }
            guard Self.rangesOverlap(candidateRanges, act.ranges) else { continue }
            if candidate.isWriteLike || act.isWriteLike {
                return true
            }
        }
        return false
    }

    private func conflictsWithEarlierQueued(_ candidate: QueuedEntry, beforeIndex index: Int) -> Bool {
        guard index > 0 else { return false }
        let cRanges = candidate.lbaRanges
        for i in 0..<index {
            let earlier = queue[i]
            if candidate.isFlush {
                if earlier.isWriteLike || earlier.isFlush { return true }
            }
            if candidate.isWriteLike && earlier.isFlush {
                return true
            }
            if !cRanges.isEmpty && !earlier.lbaRanges.isEmpty && Self.rangesOverlap(cRanges, earlier.lbaRanges) {
                if candidate.isWriteLike || earlier.isWriteLike {
                    return true
                }
            }
        }
        return false
    }

    private func drain() {
        var idx = 0
        while idx < queue.count {
            let candidate = queue[idx]

            if conflictsWithEarlierQueued(candidate, beforeIndex: idx) || conflictsWithActive(candidate) {
                queue[idx].experiencedRangeConflict = true
                idx += 1
                continue
            }

            if !hasBudget(for: candidate) {
                queue[idx].experiencedBackpressure = true
                idx += 1
                continue
            }

            let removed = queue.remove(at: idx)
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

                struct ChainItem {
                    let queueIndex: Int?   // nil for `removed`
                    let range: LBARange
                    let data: Data
                    let continuation: CheckedContinuation<Void, any Error>
                }

                var chain: [ChainItem] = [
                    ChainItem(queueIndex: nil, range: baseRange, data: baseData, continuation: baseCont)
                ]
                var usedQueueIndices = Set<Int>()
                var extended = true
                while extended {
                    extended = false
                    let headRange = chain[0].range
                    let tailRange = chain[chain.count - 1].range
                    for scanIdx in idx..<queue.count {
                        if usedQueueIndices.contains(scanIdx) { continue }
                        let nextCandidate = queue[scanIdx]
                        guard nextCandidate.generation == removed.generation,
                              case .write(let nextRange, let nextData, let nextFUA, _, let nextCont) = nextCandidate.kind,
                              nextFUA == baseFUA
                        else { continue }
                        let appendAfter = tailRange.isImmediatelyContiguous(before: nextRange)
                        let prependBefore = !appendAfter && nextRange.isImmediatelyContiguous(before: headRange)
                        guard appendAfter || prependBefore,
                              !conflictsWithEarlierQueued(nextCandidate, beforeIndex: scanIdx),
                              !conflictsWithActive(nextCandidate)
                        else { continue }
                        let item = ChainItem(
                            queueIndex: scanIdx,
                            range: nextRange,
                            data: nextData,
                            continuation: nextCont
                        )
                        if appendAfter {
                            chain.append(item)
                        } else {
                            chain.insert(item, at: 0)
                        }
                        usedQueueIndices.insert(scanIdx)
                        extended = true
                        break
                    }
                }

                let basePos = chain.firstIndex(where: { $0.queueIndex == nil }) ?? 0
                let prefixBytesToBase = chain[0...basePos].reduce(0) { $0 + $1.data.count }
                let suffixBytesFromBase = chain[basePos...].reduce(0) { $0 + $1.data.count }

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

                // Remove selected queued entries in descending index order so indices remain valid.
                let indicesToPop = selectedSlice.compactMap(\.queueIndex).sorted(by: >)
                let nowNanos = DispatchTime.now().uptimeNanoseconds
                for qIdx in indicesToPop {
                    let popped = queue.remove(at: qIdx)
                    let waitNanos = nowNanos &- popped.enqueuedAtNanos
                    telemetry?.recordSchedulerWait(
                        nanoseconds: waitNanos,
                        backpressure: popped.experiencedBackpressure,
                        rangeConflict: popped.experiencedRangeConflict
                    )
                }

                let mergedRange = LBARange(
                    startLBA: selectedSlice.first!.range.startLBA,
                    blockCount: selectedSlice.reduce(UInt32(0)) { $0 &+ $1.range.blockCount }
                )
                let mergedData: Data
                if selectedSlice.count == 1 {
                    mergedData = baseData
                } else {
                    var combined = Data(capacity: selectedSlice.reduce(0) { $0 + $1.data.count })
                    for item in selectedSlice {
                        combined.append(item.data)
                    }
                    mergedData = combined
                }
                let continuations = selectedSlice.map(\.continuation)

                if continuations.count > 1 {
                    telemetry?.recordCoalescedWrite(mergedCount: continuations.count)
                }

                let waitNanos = nowNanos &- removed.enqueuedAtNanos
                telemetry?.recordSchedulerWait(
                    nanoseconds: waitNanos,
                    backpressure: removed.experiencedBackpressure,
                    rangeConflict: removed.experiencedRangeConflict
                )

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
                let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                telemetry?.recordSchedulerWait(
                    nanoseconds: waitNanos,
                    backpressure: removed.experiencedBackpressure,
                    rangeConflict: removed.experiencedRangeConflict
                )
                dispatchRead(
                    id: removed.id,
                    generation: removed.generation,
                    range: range,
                    byteCount: byteCount,
                    execute: execute,
                    continuation: continuation
                )

            case .rmw(let range, let byteOffset, let data, let fua, let execute, let continuation):
                let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                telemetry?.recordSchedulerWait(
                    nanoseconds: waitNanos,
                    backpressure: removed.experiencedBackpressure,
                    rangeConflict: removed.experiencedRangeConflict
                )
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
                let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                telemetry?.recordSchedulerWait(
                    nanoseconds: waitNanos,
                    backpressure: removed.experiencedBackpressure,
                    rangeConflict: removed.experiencedRangeConflict
                )
                dispatchFlush(
                    id: removed.id,
                    generation: removed.generation,
                    execute: execute,
                    continuation: continuation
                )

            case .unmap(let ranges, let execute, let continuation):
                let waitNanos = DispatchTime.now().uptimeNanoseconds &- removed.enqueuedAtNanos
                telemetry?.recordSchedulerWait(
                    nanoseconds: waitNanos,
                    backpressure: removed.experiencedBackpressure,
                    rangeConflict: removed.experiencedRangeConflict
                )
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

    private func markActive(_ entry: ActiveEntry) {
        active[entry.id] = entry
        inFlightCommands += 1
        if entry.isWriteLike {
            inFlightWriteCommands += 1
        } else if !entry.isFlush {
            inFlightReadCommands += 1
        }
        inFlightBytes += entry.byteCost
        telemetry?.enterInFlight(commands: 1, bytes: entry.byteCost)
    }

    private func finishActive(id: UInt64) {
        if let old = active.removeValue(forKey: id) {
            inFlightCommands = max(0, inFlightCommands - 1)
            if old.isWriteLike {
                inFlightWriteCommands = max(0, inFlightWriteCommands - 1)
            } else if !old.isFlush {
                inFlightReadCommands = max(0, inFlightReadCommands - 1)
            }
            inFlightBytes = max(0, inFlightBytes - old.byteCost)
            telemetry?.leaveInFlight(commands: 1, bytes: old.byteCost)
        }
        drain()
    }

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
            ranges: [range],
            isWriteLike: false,
            isFlush: false,
            byteCost: byteCount
        ))
        Task {
            let startNanos = DispatchTime.now().uptimeNanoseconds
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
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry?.recordSCSICompletion(kind: .read, nanoseconds: elapsed)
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
        let byteOffset = range.startLBA * UInt64(blockSize)
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: [range],
            isWriteLike: true,
            isFlush: false,
            byteCost: byteCount
        ))
        Task {
            let startNanos = DispatchTime.now().uptimeNanoseconds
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
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry?.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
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
        let alignedByteOffset = range.startLBA * UInt64(blockSize)
        let alignedByteLength = Int(range.blockCount) * Int(blockSize)
        markActive(ActiveEntry(
            id: id,
            generation: generation,
            ranges: [range],
            isWriteLike: true,
            isFlush: false,
            byteCost: byteCost
        ))
        Task {
            let startNanos = DispatchTime.now().uptimeNanoseconds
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
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry?.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: fua)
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
            ranges: [],
            isWriteLike: false,
            isFlush: true,
            byteCost: 0
        ))
        Task {
            let startNanos = DispatchTime.now().uptimeNanoseconds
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
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry?.recordSCSICompletion(kind: .flush, nanoseconds: elapsed)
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
            ranges: ranges,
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
            let bs64 = UInt64(blockSize)
            let (byteLen, lenOverflow) = UInt64(range.blockCount).multipliedReportingOverflow(by: bs64)
            let (byteOffset, offOverflow) = range.startLBA.multipliedReportingOverflow(by: bs64)
            if !lenOverflow, !offOverflow, byteLen <= UInt64(Int.max) {
                invalidateCache?(byteOffset, Int(byteLen))
                telemetry?.recordCacheInvalidation()
            }
        }
        finishActive(id: id)
        continuation.resume(with: result)
    }
}
