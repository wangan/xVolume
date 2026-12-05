import Foundation
import os

/// A read cache of fixed-size, offset-aligned chunks over a block device,
/// with gated speculation — what stands between a VM guest and a round trip
/// per read. A miss fetches the requested range widened to the current
/// read-around unit in one round trip; requests match by range, not size, so
/// a variable-size sequential stream still hits. Speculation is gated by
/// `ReadaheadPolicy` and issues whole chunks.
///
/// Read-around: the unit is the whole chunk until `ReadAroundController`
/// (given a `sectorBytes` finer than the chunk) measures that the workload
/// does not use it, and then as little as one sector. A chunk's entry may
/// therefore hold only a contiguous part of it; a read is a hit only where
/// its entry covers it.
///
/// Coherence: write-through. `willWrite` runs before the device write (ramp
/// reset, generation bump, overlapping pending fetches dropped); `didWrite`
/// patches acknowledged bytes into overlapping ready chunks so
/// write-then-read-back hits; `writeFailed` drops the overlap (outcome
/// unknown). All of it assumes this initiator is the LUN's only writer.
///
/// Transport-agnostic so everything above is unit-tested against an
/// in-memory LUN: the owner supplies the synchronous (miss) and async
/// (speculation) fetches.
public final class PrefetchChunkCache: @unchecked Sendable {
    public enum CacheError: Error, Equatable {
        /// A previously issued speculative read never answered within the
        /// timeout. The session is in trouble; re-asking would spend a second
        /// timeout learning the same thing, so the caller should account it
        /// like any unanswered daemon call.
        case unanswered
        /// The synchronous fetch returned the wrong number of bytes.
        case shortRead
    }

    public struct Stats: Sendable {
        /// Reads served entirely from cached or in-flight chunks.
        public var hits = 0
        /// Reads that needed a synchronous fetch.
        public var misses = 0
        /// Pending-chunk waits that timed out.
        public var unanswered = 0
        /// Speculative chunk fetches issued.
        public var chunksSpeculated = 0
        public var speculatedBytes: UInt64 = 0
        /// Speculative chunks some read actually touched. `chunksSpeculated`
        /// minus this is the waste — traffic paid for and never used.
        public var speculatedUsed = 0
        /// Bytes fetched beyond what callers asked for (the read-around bet).
        /// Compare against hit traffic to see whether the bet pays.
        public var readAroundBytes: UInt64 = 0
        /// Deepest speculation window actually opened.
        public var maxDepth = 0

        /// Speculative chunks that left the cache read at least once / never
        /// read — the only *settled* verdict on speculation, and what steers
        /// depth. (`chunksSpeculated - speculatedUsed` cannot: it counts
        /// everything in flight as waste, so it rises exactly when depth does.)
        public var resolvedUsed = 0
        public var resolvedWasted = 0
        /// Depth cap currently in force. Constant when a `workloadProfile`
        /// override pins it; otherwise the controller's live figure, which is
        /// the only way to see what the loop is doing from a soak.
        public var currentCap = 0
        /// What a miss fetches around its request right now. The whole chunk
        /// unless `ReadAroundController` has chosen less.
        public var readAroundUnit = 0
    }

    /// Waitable state allocated ONLY for pending speculative fetches.
    /// Ready miss entries and promoted speculative entries never allocate or
    /// lock an `NSCondition`.
    private final class PendingState: @unchecked Sendable {
        enum Outcome { case pending, ready(Data), failed }
        private let cond = NSCondition()
        private var outcome: Outcome = .pending

        /// Called by the async completion — possibly long after this entry
        /// was replaced in the map, in which case it fills an orphan nobody
        /// will ever consult.
        func fill(_ data: Data?) {
            cond.lock()
            outcome = data.map { .ready($0) } ?? .failed
            cond.broadcast()
            cond.unlock()
        }

        func snapshot() -> Outcome {
            cond.lock()
            let s = outcome
            cond.unlock()
            return s
        }

        func wait(timeout: TimeInterval) -> Outcome {
            cond.lock()
            if case .pending = outcome {
                let deadline = Date(timeIntervalSinceNow: timeout)
                while case .pending = outcome {
                    if !cond.wait(until: deadline) { break }
                }
            }
            let s = outcome
            cond.unlock()
            return s
        }
    }

    private final class Entry {
        /// Where this entry's bytes begin, counted from its chunk's start.
        /// Speculation always covers a whole chunk (0); a miss fetched at a
        /// unit smaller than the chunk holds only part of one. Fixed for the
        /// entry's life — growing the range means a new entry — so coverage
        /// can be checked under the cache's lock without `cond`.
        let lo: Int
        let length: Int
        let speculative: Bool
        /// First-use flag, guarded by the cache's lock.
        var used = false
        /// Ready bytes, guarded exclusively by the cache's lock. Mutated
        /// in-place by `didWrite` via Swift Data CoW when uniquely referenced.
        var readyData: Data?
        /// Non-nil only while a speculative fetch is pending (until promoted
        /// to `readyData` or `.failed` under the cache's lock).
        var pending: PendingState?

        init(ready data: Data, lo: Int = 0) {
            self.lo = lo
            self.length = data.count
            self.speculative = false
            self.readyData = data
            self.pending = nil
        }

        init(pendingSpeculativeOf length: Int) {
            self.lo = 0
            self.length = length
            self.speculative = true
            self.readyData = nil
            self.pending = PendingState()
        }

        /// Whether `[from, to)`, counted from the chunk's start, lies within
        /// this entry's bytes.
        @inline(__always)
        func covers(_ from: Int, _ to: Int) -> Bool {
            from >= lo && to <= lo + length
        }
    }

    private enum ResolvedState {
        case ready(Data)
        case pending(PendingState)
        case failed
    }

    private let chunkBytes: Int
    private let chunkU64: UInt64
    private let chunkIsPow2: Bool
    private let chunkMask: UInt64
    private let capacity: UInt64
    private let maxCachedBytes: Int
    private let timeout: TimeInterval
    private let fetchSync: (UInt64, Int) throws -> Data
    private let fetchAsync: (UInt64, Int, @escaping (Data?) -> Void) -> Void
    /// Receives each chunk evicted for capacity that a caller actually read —
    /// the disk tier's only source. Called under the cache's lock: it must be
    /// quick and must never call back into the cache.
    private let onEvict: ((UInt64, Data) -> Void)?

    private let lock = OSAllocatedUnfairLock()
    private var map: [UInt64: Entry] = [:]
    /// Recency over `map`'s keys, for eviction. Every key in `map` is in it.
    private var order = LRUOrder<UInt64>()
    /// Sum of every entry's `length`, pending ones included — kept rather
    /// than summed, because a cache of sector-sized entries holds thousands.
    private var residentBytes = 0
    private var policy: ReadaheadPolicy
    private var statsStore = Stats()
    /// Bumped by every `willWrite`/`didWrite`/`writeFailed`. A miss snapshots it
    /// before its fetch and declines to cache the result if it changed — bytes
    /// fetched while a write was landing may predate that write. The read still
    /// returns them; nothing stale persists. Deliberately coarse (any write
    /// anywhere): a fine-grained range check is how stale blocks get served.
    private var writeGeneration: UInt64 = 0

    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return statsStore
    }

    /// Steers `policy.adaptiveCap` from settled speculation outcomes. nil when
    /// the target pinned its depth with a `workloadProfile` override.
    private var depthController: ReadaheadDepthController?
    /// Chooses the miss path's fetch unit. nil when the chunk is the only
    /// unit there is (no `sectorBytes` finer than it).
    private var readAround: ReadAroundController?
    /// Uptime in nanoseconds. `DispatchTime` rather than `Date` by default:
    /// monotonic, so a clock adjustment cannot make a gap negative or
    /// enormous. It also does not advance while the machine is asleep, which
    /// suits a window that is supposed to measure activity — a sleeping
    /// volume is the idlest kind there is. Injectable so tests can run a
    /// second of activity without waiting one.
    private let clock: @Sendable () -> UInt64
    private var lastReadNanos: UInt64?

    /// - Parameters:
    ///   - sectorBytes: the finest read-around unit. A power-of-two fraction
    ///     of the chunk, at most 64 to a chunk and a multiple of the device
    ///     block; anything else, or nil, keeps whole-chunk read-around.
    ///   - readAroundStartBytes: the unit to start at; nil is the whole chunk.
    ///   - onEvict: receives only whole chunks, never a partial entry.
    public init(chunkBytes: Int, capacity: UInt64, maxCachedBytes: Int,
                policy: ReadaheadPolicy, timeout: TimeInterval,
                adaptiveDepth: Bool = false,
                sectorBytes: Int? = nil,
                readAroundStartBytes: Int? = nil,
                clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                fetchSync: @escaping (UInt64, Int) throws -> Data,
                fetchAsync: @escaping (UInt64, Int, @escaping (Data?) -> Void) -> Void,
                onEvict: ((UInt64, Data) -> Void)? = nil) {
        precondition(chunkBytes > 0)
        self.chunkBytes = chunkBytes
        self.chunkU64 = UInt64(chunkBytes)
        let pow2 = chunkBytes.nonzeroBitCount == 1
        self.chunkIsPow2 = pow2
        self.chunkMask = pow2 ? (UInt64(chunkBytes) &- 1) : 0
        self.capacity = capacity
        self.maxCachedBytes = maxCachedBytes
        self.policy = policy
        self.timeout = timeout
        self.clock = clock
        self.fetchSync = fetchSync
        self.fetchAsync = fetchAsync
        self.onEvict = onEvict
        if adaptiveDepth {
            let c = ReadaheadDepthController(initialCap: policy.chunkCap,
                                             ceiling: policy.maxSlots)
            self.policy.adaptiveCap = c.cap
            self.depthController = c
        }
        if let sectorBytes,
           var c = ReadAroundController(sectorBytes: sectorBytes, chunkBytes: chunkBytes,
                                        ghostChunks: max(1, maxCachedBytes / chunkBytes)) {
            if let readAroundStartBytes { c.start(atUnitBytes: readAroundStartBytes) }
            self.readAround = c
        }
        statsStore.currentCap = self.policy.chunkCap
        statsStore.readAroundUnit = readAround?.unitBytes ?? chunkBytes
    }

    @inline(__always)
    private func alignDownChunk(_ v: UInt64) -> UInt64 {
        chunkIsPow2 ? (v & ~chunkMask) : ((v / chunkU64) * chunkU64)
    }

    @inline(__always)
    private func alignUpChunk(_ v: UInt64) -> UInt64 {
        chunkIsPow2 ? ((v &+ chunkMask) & ~chunkMask) : (((v &+ chunkU64 &- 1) / chunkU64) * chunkU64)
    }

    /// Resolve `e`'s state under `lock`, promoting completed speculative
    /// entries to `readyData` so all subsequent lookups/evictions/patches
    /// bypass `PendingState`'s `NSCondition` completely.
    @inline(__always)
    private func resolveLocked(_ e: Entry) -> ResolvedState {
        if let data = e.readyData {
            return .ready(data)
        }
        guard let p = e.pending else {
            return .failed
        }
        switch p.snapshot() {
        case .ready(let data):
            e.readyData = data
            e.pending = nil
            return .ready(data)
        case .failed:
            e.pending = nil
            return .failed
        case .pending:
            return .pending(p)
        }
    }

    /// Called under `lock` at the top of every read: the controllers' clock is
    /// the read stream itself, so an idle volume schedules nothing and is
    /// steered by nothing. This is why there is no timer anywhere here.
    @inline(__always)
    private func noteReadLocked() {
        guard depthController != nil || readAround != nil else { return }
        let now = clock()
        let gap = lastReadNanos.map { now &- $0 } ?? 0
        lastReadNanos = now
        if depthController != nil, depthController!.advance(sinceLastReadNanos: gap) {
            policy.adaptiveCap = depthController!.cap
            statsStore.currentCap = policy.chunkCap
        }
        if readAround != nil, readAround!.advance(sinceLastReadNanos: gap) {
            statsStore.readAroundUnit = readAround!.unitBytes
        }
    }

    /// The length of the chunk at `key`: the chunk size, or less for the last.
    @inline(__always)
    private func fullLength(_ key: UInt64) -> Int {
        Int(min(chunkU64, capacity &- key))
    }

    /// Serve `[offset, offset+length)`, from cache when the covering chunks
    /// hold those bytes or are already on their way, and by one fetch of the
    /// request widened to the read-around unit when they do not.
    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < capacity else { return Data() }
        let chunk = chunkU64
        let end = min(offset &+ UInt64(length), capacity)
        let count = Int(end &- offset)
        let spanStart = alignDownChunk(offset)
        let spanEnd = min(alignUpChunk(end), capacity)

        // Fast path (~99% of reads): request lies within a single chunk.
        // On a ready hit this takes ONE unfair lock, ZERO NSCondition locks,
        // ZERO heap Arrays, ZERO Date() syscalls, and ZERO copies for full chunks.
        if spanStart &+ chunk >= spanEnd {
            let reqLo = Int(offset &- spanStart)
            let reqHi = reqLo + count

            lock.lock()
            noteReadLocked()
            if let e = map[spanStart], e.covers(reqLo, reqHi) {
                switch resolveLocked(e) {
                case .ready(let chunkData):
                    order.touch(spanStart)
                    if e.speculative {
                        if !e.used {
                            e.used = true
                            statsStore.speculatedUsed += 1
                        }
                    } else {
                        readAround?.observe(offset: offset, length: count)
                    }
                    statsStore.hits += 1
                    let toIssue = speculateAfterLocked(offset: offset, length: count)
                    let entryLo = e.lo
                    lock.unlock()
                    if !toIssue.isEmpty {
                        issueSpeculative(toIssue)
                    }
                    return Self.copySlice(from: chunkData, offset: reqLo - entryLo, count: count)

                case .pending(let pendingState):
                    order.touch(spanStart)
                    if e.speculative {
                        if !e.used {
                            e.used = true
                            statsStore.speculatedUsed += 1
                        }
                    } else {
                        readAround?.observe(offset: offset, length: count)
                    }
                    let entryLo = e.lo
                    let observed = !e.speculative
                    lock.unlock()

                    switch pendingState.wait(timeout: timeout) {
                    case .ready(let chunkData):
                        lock.lock()
                        if map[spanStart] === e, e.readyData == nil {
                            e.readyData = chunkData
                            e.pending = nil
                        }
                        statsStore.hits += 1
                        let toIssue = speculateAfterLocked(offset: offset, length: count)
                        lock.unlock()
                        if !toIssue.isEmpty {
                            issueSpeculative(toIssue)
                        }
                        return Self.copySlice(from: chunkData, offset: reqLo - entryLo, count: count)

                    case .failed:
                        lock.lock()
                        if map[spanStart] === e {
                            removeLocked(spanStart)
                        }
                        let missPlan = beginMissLocked(offset: offset, end: end, count: count, observed: observed)
                        lock.unlock()
                        return try finishMiss(
                            offset: offset, count: count, spanStart: spanStart, spanEnd: spanEnd, plan: missPlan
                        )

                    case .pending:
                        lock.lock()
                        statsStore.unanswered += 1
                        dropPendingLocked()
                        lock.unlock()
                        throw CacheError.unanswered
                    }

                case .failed:
                    removeLocked(spanStart)
                    let missPlan = beginMissLocked(offset: offset, end: end, count: count, observed: false)
                    lock.unlock()
                    return try finishMiss(
                        offset: offset, count: count, spanStart: spanStart, spanEnd: spanEnd, plan: missPlan
                    )
                }
            }

            // Single-chunk miss: plan immediately under the same lock acquisition.
            let missPlan = beginMissLocked(offset: offset, end: end, count: count, observed: false)
            lock.unlock()
            return try finishMiss(
                offset: offset, count: count, spanStart: spanStart, spanEnd: spanEnd, plan: missPlan
            )
        }

        // Multi-chunk span path: collect all covering entries under one lock.
        lock.lock()
        noteReadLocked()
        var readyParts: [(start: UInt64, data: Data)] = []
        var pendingEntries: [(key: UInt64, entry: Entry, pending: PendingState?, ready: Data?)] = []
        var allPresent = true
        var anyPending = false
        var anyFailed = false
        var speculated = false
        var co = spanStart
        while co < spanEnd {
            guard let e = map[co],
                  e.covers(Int(max(offset, co) &- co), Int(min(end, co &+ chunk) &- co)) else {
                allPresent = false
                break
            }
            switch resolveLocked(e) {
            case .ready(let data):
                if !anyPending {
                    readyParts.append((co &+ UInt64(e.lo), data))
                }
                pendingEntries.append((co, e, nil, data))
            case .pending(let p):
                anyPending = true
                pendingEntries.append((co, e, p, nil))
            case .failed:
                anyFailed = true
                pendingEntries.append((co, e, nil, nil))
            }
            co &+= chunk
        }

        if allPresent && !anyFailed && !anyPending {
            for item in pendingEntries {
                order.touch(item.key)
                if item.entry.speculative {
                    speculated = true
                    if !item.entry.used {
                        item.entry.used = true
                        statsStore.speculatedUsed += 1
                    }
                }
            }
            if !speculated {
                readAround?.observe(offset: offset, length: count)
            }
            statsStore.hits += 1
            let toIssue = speculateAfterLocked(offset: offset, length: count)
            lock.unlock()
            if !toIssue.isEmpty {
                issueSpeculative(toIssue)
            }
            return Self.assemble(readyParts, offset: offset, count: count)
        }

        if allPresent && !anyFailed && anyPending {
            for item in pendingEntries {
                order.touch(item.key)
                if item.entry.speculative {
                    speculated = true
                    if !item.entry.used {
                        item.entry.used = true
                        statsStore.speculatedUsed += 1
                    }
                }
            }
            var observed = false
            if !speculated {
                readAround?.observe(offset: offset, length: count)
                observed = true
            }
            lock.unlock()

            var collected: [(start: UInt64, data: Data)] = []
            collected.reserveCapacity(pendingEntries.count)
            var waitFailed = false
            for item in pendingEntries {
                if let ready = item.ready {
                    collected.append((item.key &+ UInt64(item.entry.lo), ready))
                } else if let p = item.pending {
                    switch p.wait(timeout: timeout) {
                    case .ready(let data):
                        collected.append((item.key &+ UInt64(item.entry.lo), data))
                    case .failed:
                        waitFailed = true
                    case .pending:
                        lock.lock()
                        statsStore.unanswered += 1
                        dropPendingLocked()
                        lock.unlock()
                        throw CacheError.unanswered
                    }
                } else {
                    waitFailed = true
                }
                if waitFailed { break }
            }
            if !waitFailed {
                lock.lock()
                for (idx, item) in pendingEntries.enumerated() where item.pending != nil {
                    if map[item.key] === item.entry, item.entry.readyData == nil {
                        item.entry.readyData = collected[idx].data
                        item.entry.pending = nil
                    }
                }
                statsStore.hits += 1
                let toIssue = speculateAfterLocked(offset: offset, length: count)
                lock.unlock()
                if !toIssue.isEmpty {
                    issueSpeculative(toIssue)
                }
                return Self.assemble(collected, offset: offset, count: count)
            }

            lock.lock()
            var purge = spanStart
            while purge < spanEnd {
                if let e = map[purge], case .failed = resolveLocked(e) {
                    removeLocked(purge)
                }
                purge &+= chunk
            }
            let missPlan = beginMissLocked(offset: offset, end: end, count: count, observed: observed)
            lock.unlock()
            return try finishMiss(
                offset: offset, count: count, spanStart: spanStart, spanEnd: spanEnd, plan: missPlan
            )
        }

        if allPresent && anyFailed {
            var purge = spanStart
            while purge < spanEnd {
                if let e = map[purge], case .failed = resolveLocked(e) {
                    removeLocked(purge)
                }
                purge &+= chunk
            }
        }
        let missPlan = beginMissLocked(offset: offset, end: end, count: count, observed: false)
        lock.unlock()
        return try finishMiss(
            offset: offset, count: count, spanStart: spanStart, spanEnd: spanEnd, plan: missPlan
        )
    }

    private struct MissPlan {
        let fetchStart: UInt64
        let fetchEnd: UInt64
        let fetchLen: Int
        let generation: UInt64
    }

    @inline(__always)
    private func beginMissLocked(offset: UInt64, end: UInt64, count: Int, observed: Bool) -> MissPlan {
        if !observed { readAround?.observe(offset: offset, length: count) }
        let unit = UInt64(readAround?.unitBytes ?? chunkBytes)
        let fetchStart: UInt64
        let fetchEnd: UInt64
        if unit.nonzeroBitCount == 1 {
            let mask = unit &- 1
            fetchStart = offset & ~mask
            fetchEnd = min((end &+ mask) & ~mask, capacity)
        } else {
            fetchStart = (offset / unit) * unit
            fetchEnd = min(((end &+ unit &- 1) / unit) * unit, capacity)
        }
        let fetchLen = Int(fetchEnd &- fetchStart)
        statsStore.misses += 1
        statsStore.readAroundBytes &+= UInt64(fetchLen - count)
        return MissPlan(
            fetchStart: fetchStart,
            fetchEnd: fetchEnd,
            fetchLen: fetchLen,
            generation: writeGeneration
        )
    }

    private func finishMiss(
        offset: UInt64,
        count: Int,
        spanStart: UInt64,
        spanEnd: UInt64,
        plan: MissPlan
    ) throws -> Data {
        let data = try fetchSync(plan.fetchStart, plan.fetchLen)
        guard data.count == plan.fetchLen else { throw CacheError.shortRead }

        let chunk = chunkU64
        lock.lock()
        if writeGeneration == plan.generation {
            if spanStart &+ chunk >= spanEnd {
                // Single-chunk miss: zero-copy store of fetched Data directly.
                keepFetchedLocked(data, chunk: spanStart, at: Int(plan.fetchStart &- spanStart))
            } else {
                var co = spanStart
                while co < spanEnd {
                    let pieceStart = max(plan.fetchStart, co)
                    let pieceEnd = min(plan.fetchEnd, co &+ chunk)
                    let piece = Self.copySlice(
                        from: data,
                        offset: Int(pieceStart &- plan.fetchStart),
                        count: Int(pieceEnd &- pieceStart)
                    )
                    keepFetchedLocked(piece, chunk: co, at: Int(pieceStart &- co))
                    co &+= chunk
                }
            }
            evictLocked()
        }
        let toIssue = speculateAfterLocked(offset: offset, length: count)
        lock.unlock()

        if !toIssue.isEmpty {
            issueSpeculative(toIssue)
        }
        return Self.copySlice(from: data, offset: Int(offset &- plan.fetchStart), count: count)
    }

    /// Keep freshly fetched bytes `piece`, which start `lo` bytes into the
    /// chunk at `key`. A ready entry they overlap or touch is merged with
    /// them into one, so read-around that grows a run keeps all of it. A
    /// ready entry they are disjoint from is replaced: one contiguous range
    /// per chunk is what keeps coverage a comparison, and the bytes just asked
    /// for are the likelier to be asked for again. Disjoint pieces arise only
    /// below the whole chunk, which the controller chooses only once it has
    /// measured that a chunk's other bytes mostly go unread.
    ///
    /// A pending speculation is kept unless the piece is the whole chunk:
    /// it will hold all of it, and it is already paid for.
    ///
    /// Both sides are current: `didWrite` patches ready entries, and the
    /// caller keeps `piece` only if no write overlapped its fetch.
    private func keepFetchedLocked(_ piece: Data, chunk key: UInt64, at lo: Int) {
        var bytes = piece
        var start = lo
        if let old = map[key] {
            switch resolveLocked(old) {
            case .pending:
                // Replaced outright by a whole chunk, as always: its late
                // reply fills an orphan, never resurrected into the map.
                guard lo == 0, piece.count == fullLength(key) else { return }
            case .ready(let oldBytes):
                if old.lo <= lo + piece.count, lo <= old.lo + oldBytes.count {
                    start = min(lo, old.lo)
                    let end = max(lo + piece.count, old.lo + oldBytes.count)
                    let mergedLen = end - start
                    if let ptr = malloc(mergedLen) {
                        oldBytes.withUnsafeBytes { src in
                            if let base = src.baseAddress {
                                memcpy(ptr.advanced(by: old.lo - start), base, oldBytes.count)
                            }
                        }
                        piece.withUnsafeBytes { src in
                            if let base = src.baseAddress {
                                memcpy(ptr.advanced(by: lo - start), base, piece.count)
                            }
                        }
                        bytes = Data(bytesNoCopy: ptr, count: mergedLen, deallocator: .free)
                    } else {
                        var merged = Data(count: mergedLen)
                        merged.replaceSubrange((old.lo - start) ..< (old.lo - start + oldBytes.count), with: oldBytes)
                        merged.replaceSubrange((lo - start) ..< (lo - start + piece.count), with: piece)
                        bytes = merged
                    }
                }
            case .failed:
                break
            }
        }
        replaceLocked(key, with: Entry(ready: bytes, lo: start))
    }

    /// A write is about to be issued. Resets the speculation ramp (the
    /// sequential pattern ended with the write), bumps the write generation
    /// (so a miss fetch racing this write cannot cache era-ambiguous bytes),
    /// and drops overlapping *pending* fetches, whose replies will be of
    /// unknowable era. Ready chunks stay: their bytes are correct until the
    /// device acknowledges the write, and `didWrite` patches them then.
    public func willWrite(offset: UInt64, length: Int) {
        lock.lock()
        policy.reset()
        writeGeneration &+= 1
        if length > 0 && !map.isEmpty {
            forEachOverlappingChunkLocked(offset: offset, length: length) { co, e in
                if e.readyData == nil {
                    if case .pending = resolveLocked(e) { removeLocked(co) }
                }
            }
        }
        lock.unlock()
    }

    /// The device acknowledged a write of exactly `data` at `offset`: patch
    /// it into overlapping cached chunks (write-then-read-back stays a hit).
    /// The bytes are authoritative under the single-writer assumption.
    public func didWrite(_ data: Data, at offset: UInt64) {
        lock.lock()
        writeGeneration &+= 1
        if !data.isEmpty && !map.isEmpty {
            let end = offset &+ UInt64(data.count)
            forEachOverlappingChunkLocked(offset: offset, length: data.count) { co, e in
                if e.readyData == nil {
                    switch resolveLocked(e) {
                    case .ready:
                        break
                    case .pending, .failed:
                        // Speculation issued between willWrite and now raced the
                        // write on the wire; if it has not resolved to usable
                        // bytes yet, its era is unknowable. Drop it.
                        removeLocked(co)
                        return
                    }
                }
                let entryStart = co &+ UInt64(e.lo)
                let entryEnd = entryStart &+ UInt64(e.length)
                let isectStart = max(offset, entryStart)
                let isectEnd = min(end, entryEnd)
                guard isectStart < isectEnd else { return }
                let dstOff = Int(isectStart &- entryStart)
                let srcOff = Int(isectStart &- offset)
                let copyLen = Int(isectEnd &- isectStart)
                // Mutates `e.readyData` in place when uniquely referenced
                // (O(copyLen) instead of copying the entire 256 KiB chunk),
                // while Swift Data CoW automatically clones if a concurrent
                // reader still holds a snapshot.
                e.readyData!.withUnsafeMutableBytes { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    data.withUnsafeBytes { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        memcpy(dstBase.advanced(by: dstOff), srcBase.advanced(by: srcOff), copyLen)
                    }
                }
            }
        }
        lock.unlock()
    }

    /// The write failed, or its outcome is unknown — which blocks of the
    /// range reached the media is unknowable, so every overlapping chunk is
    /// dropped rather than patched.
    public func writeFailed(offset: UInt64, length: Int) {
        lock.lock()
        writeGeneration &+= 1
        if length > 0 && !map.isEmpty {
            forEachOverlappingChunkLocked(offset: offset, length: length) { co, _ in
                removeLocked(co)
            }
        }
        lock.unlock()
    }

    /// Bumps the write generation and drops any pending speculative fetches
    /// when a connection reconnects under a new generation, ensuring late
    /// completions from the old connection cannot populate the cache.
    public func invalidatePendingForNewGeneration() {
        lock.lock()
        policy.reset()
        writeGeneration &+= 1
        dropPendingLocked()
        lock.unlock()
    }

    /// Walk the chunk-aligned keys covering `[offset, offset+length)` that
    /// are present in the map. Must be called with `lock` held.
    @inline(__always)
    private func forEachOverlappingChunkLocked(
        offset: UInt64, length: Int, _ body: (UInt64, Entry) -> Void
    ) {
        let chunk = chunkU64
        var co = alignDownChunk(offset)
        let end = offset &+ UInt64(length)
        while co < end, co < capacity {
            if let e = map[co] { body(co, e) }
            co &+= chunk
        }
    }

    /// Ask the policy whether this read has earned speculation, and collect
    /// any chunks to issue beyond it. Must be called with `lock` held.
    private func speculateAfterLocked(offset: UInt64, length: Int) -> [(UInt64, Int, PendingState)] {
        let depth = policy.noteServed(offset: offset, length: length)
        guard depth > 0 else { return [] }
        statsStore.maxDepth = max(statsStore.maxDepth, depth)
        var toIssue: [(UInt64, Int, PendingState)] = []
        let chunk = chunkU64
        var co = alignUpChunk(offset &+ UInt64(length))
        var considered = 0
        while considered < depth, co < capacity {
            let clen = fullLength(co)
            // Absent, or left partly cached by a miss: either way a
            // stream about to cross the chunk needs all of it.
            let wanted: Bool
            if let existing = map[co] {
                if case .ready = resolveLocked(existing) {
                    wanted = !existing.covers(0, clen)
                } else {
                    wanted = false
                }
            } else {
                wanted = true
            }
            if wanted {
                let e = Entry(pendingSpeculativeOf: clen)
                let pending = e.pending!
                replaceLocked(co, with: e)
                toIssue.append((co, clen, pending))
                statsStore.chunksSpeculated += 1
                statsStore.speculatedBytes &+= UInt64(clen)
            }
            considered += 1
            co &+= chunk
        }
        evictLocked()
        return toIssue
    }

    private func issueSpeculative(_ toIssue: [(UInt64, Int, PendingState)]) {
        for (co, clen, pending) in toIssue {
            fetchAsync(co, clen) { data in
                pending.fill(data?.count == clen ? data : nil)
            }
        }
    }

    /// Remove `key`, settling the verdict on it if it was speculative. Every
    /// removal goes through here: a chunk leaving the map is the only moment
    /// its speculation is decided, and a site that removed entries directly
    /// would silently drop that verdict.
    @discardableResult
    private func removeLocked(_ key: UInt64) -> Entry? {
        guard let e = map.removeValue(forKey: key) else { return nil }
        residentBytes -= e.length
        order.remove(key)
        if e.speculative {
            if e.used {
                statsStore.resolvedUsed += 1
                depthController?.recordResolved(used: 1, wasted: 0)
            } else {
                statsStore.resolvedWasted += 1
                depthController?.recordResolved(used: 0, wasted: 1)
            }
        }
        return e
    }

    /// Put `entry` at `key`, displacing whatever was there without a verdict:
    /// a miss's fetch or a new speculation supersedes it, and a late reply to
    /// a displaced pending fetch fills an orphan nobody consults. The one
    /// path into `map` besides `removeLocked`, so `order` and `residentBytes`
    /// cannot drift from it.
    private func replaceLocked(_ key: UInt64, with entry: Entry) {
        if let old = map[key] { residentBytes -= old.length }
        map[key] = entry
        residentBytes += entry.length
        order.touch(key)
    }

    /// Forget everything still pending — for the unanswered path, where the
    /// session is presumed in trouble and nobody should wait on those again.
    private func dropPendingLocked() {
        var toRemove: [UInt64] = []
        for (key, e) in map where e.readyData == nil {
            if case .pending = resolveLocked(e) {
                toRemove.append(key)
            }
        }
        for key in toRemove {
            removeLocked(key)
        }
    }

    /// Keep the resident set at `maxCachedBytes`, evicting the coldest ready
    /// chunk first. Pending chunks are never evicted: they represent traffic
    /// already bought, and a waiter may hold a reference.
    private func evictLocked() {
        var cursor = order.oldestCursor
        while residentBytes > maxCachedBytes, cursor >= 0 {
            let key = order.key(at: cursor)
            cursor = order.newerCursor(than: cursor)
            guard let e = map[key], case .ready(let data) = resolveLocked(e) else { continue }
            removeLocked(key)
            // Only what a caller read moves down a tier: unread speculation
            // was never wanted the first time. And only whole chunks: the
            // tier keys a slot by its chunk and serves it from the chunk's
            // first byte, so part of one would be served as the wrong bytes.
            if let onEvict, !e.speculative || e.used, e.lo == 0, data.count == fullLength(key) {
                onEvict(key, data)
            }
        }
    }

    @inline(__always)
    private static func copySlice(from source: Data, offset: Int, count: Int) -> Data {
        if count == 0 { return Data() }
        if offset == 0 && count == source.count { return source }
        if count <= 14 {
            let lo = source.startIndex + offset
            return Data(source[lo ..< lo + count])
        }
        guard let ptr = malloc(count) else {
            let lo = source.startIndex + offset
            return Data(source[lo ..< lo + count])
        }
        source.withUnsafeBytes { src in
            if let base = src.baseAddress {
                memcpy(ptr, base.advanced(by: offset), count)
            }
        }
        return Data(bytesNoCopy: ptr, count: count, deallocator: .free)
    }

    /// Splice `[offset, offset+count)` out of entry buffers in ascending
    /// order, each starting at absolute offset `start`. The caller checked
    /// that together they cover the range.
    private static func assemble(_ parts: [(start: UInt64, data: Data)],
                                 offset: UInt64, count: Int) -> Data {
        if count == 0 { return Data() }
        if parts.count == 1 {
            let (start, data) = parts[0]
            return copySlice(from: data, offset: Int(offset &- start), count: count)
        }
        guard let ptr = malloc(count) else {
            var out = Data(capacity: count)
            let end = offset &+ UInt64(count)
            for (start, data) in parts {
                let s = max(offset, start)
                let e = min(end, start &+ UInt64(data.count))
                guard s < e else { continue }
                let lo = data.startIndex + Int(s &- start)
                let hi = data.startIndex + Int(e &- start)
                out.append(data[lo ..< hi])
            }
            return out
        }
        var written = 0
        let end = offset &+ UInt64(count)
        for (start, data) in parts {
            let s = max(offset, start)
            let e = min(end, start &+ UInt64(data.count))
            guard s < e else { continue }
            let srcOff = Int(s &- start)
            let len = Int(e &- s)
            data.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    memcpy(ptr.advanced(by: written), base.advanced(by: srcOff), len)
                }
            }
            written += len
        }
        return Data(bytesNoCopy: ptr, count: written, deallocator: .free)
    }
}
