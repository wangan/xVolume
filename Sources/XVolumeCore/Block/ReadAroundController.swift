import Foundation

/// Chooses how much a cache miss fetches around the bytes it was asked for
/// (the read-around unit), from what every candidate unit would have cost on
/// the reads actually seen.
///
/// Why it exists: a fixed 256 KiB read-around is what got a VM guest to its
/// desktop (docs/queue-depth.md), and it is also 64x the traffic of a 4 KiB
/// random read that has no neighbours worth fetching (issue #4: 62x on the
/// wire, ~350 IOPS at any queue depth, because each 4 KiB answer waited for
/// 256 KiB). Neither workload is wrong; the unit has to follow the workload.
///
/// How it decides without trying each unit: a *ghost* of the cache keeps,
/// for the chunks a whole-chunk cache of this size would still hold, which
/// parts each candidate unit would have fetched by now. Every read is played
/// against every unit at once — a simulated miss is one round trip plus the
/// bytes of its window — so the estimate for a unit does not depend on which
/// unit is live. That is what keeps this from hunting: a loop that judged
/// the live unit by its own hit rate would see long residencies at small
/// units (many small entries fit) and short ones at large units, and swing.
///
/// Cost is round trips plus bytes priced at `roundTripBytes` each per round
/// trip. Once a second of activity, the cheapest unit over the last three
/// seconds is adopted if it beats the current one by `hysteresis`.
///
/// One bias, on purpose: the ghost holds as many chunks as the real cache
/// holds whole chunks, so it is exact for the largest unit and pessimistic
/// for smaller ones (their entries are smaller, more fit, and in reality
/// some of their simulated misses would have been hits). It leans towards
/// the read-around the cache already had.
///
/// Pure state, no clock and no locking — the caller serialises access and
/// feeds elapsed time, as with `ReadaheadDepthController`.
public struct ReadAroundController: Sendable {

    /// What one round trip is worth in bytes of transfer, which is the
    /// exchange rate between "fetch more now" and "come back later". Chosen,
    /// not measured per link: issue #4's 2.5 GbE path moved ~265 MB/s
    /// sequentially, where 128 KiB takes about half a millisecond — the order
    /// of one round trip there. On 10 GbE a round trip is worth more like
    /// 1 MiB, so this errs towards less traffic, which is the direction a
    /// shared NAS link wants. At this rate, whole-chunk read-around pays once
    /// a chunk sees about three scattered reads while it would be resident.
    public static let roundTripBytes = 128 << 10

    /// Adopt a different unit only if its cost is below this fraction of the
    /// current unit's — so near-ties do not flip the unit back and forth.
    public static let hysteresis = 0.9

    /// Reads the window must hold before any decision.
    public static let minSamples = 20

    private static let bucketNanos: UInt64 = 1_000_000_000
    /// Longest read gap that still counts as activity — the same rule as
    /// `ReadaheadDepthController`: an idle volume is steered by nothing.
    private static let idleCapNanos: UInt64 = 100_000_000
    /// Most recent second first.
    private static let weights = (0.6, 0.3, 0.1)

    /// Inline 7-word bitmask array (`sectors <= 64` guarantees `levels <= 7`).
    /// Eliminates per-chunk heap `[UInt64]` allocations.
    private struct LevelMasks: Sendable {
        var m0: UInt64 = 0
        var m1: UInt64 = 0
        var m2: UInt64 = 0
        var m3: UInt64 = 0
        var m4: UInt64 = 0
        var m5: UInt64 = 0
        var m6: UInt64 = 0

        @inline(__always)
        subscript(level: Int) -> UInt64 {
            get {
                switch level {
                case 0: return m0
                case 1: return m1
                case 2: return m2
                case 3: return m3
                case 4: return m4
                case 5: return m5
                default: return m6
                }
            }
            set {
                switch level {
                case 0: m0 = newValue
                case 1: m1 = newValue
                case 2: m2 = newValue
                case 3: m3 = newValue
                case 4: m4 = newValue
                case 5: m5 = newValue
                default: m6 = newValue
                }
            }
        }
    }

    /// Inline 7-element integer counters (`levels <= 7`), avoiding heap arrays per bucket.
    private struct LevelCounts: Sendable {
        var c0: Int = 0
        var c1: Int = 0
        var c2: Int = 0
        var c3: Int = 0
        var c4: Int = 0
        var c5: Int = 0
        var c6: Int = 0

        @inline(__always)
        subscript(level: Int) -> Int {
            get {
                switch level {
                case 0: return c0
                case 1: return c1
                case 2: return c2
                case 3: return c3
                case 4: return c4
                case 5: return c5
                default: return c6
                }
            }
            set {
                switch level {
                case 0: c0 = newValue
                case 1: c1 = newValue
                case 2: c2 = newValue
                case 3: c3 = newValue
                case 4: c4 = newValue
                case 5: c5 = newValue
                default: c6 = newValue
                }
            }
        }
    }

    private struct GhostNode: Sendable {
        var key: UInt64
        var newer: Int
        var older: Int
        var masks: LevelMasks
    }

    private struct Bucket: Sendable {
        var reads = 0
        var trips = LevelCounts()
        var sectors = LevelCounts()
    }

    /// The finest unit: the resolution of a chunk's bitmaps.
    public let sectorBytes: Int
    public let chunkBytes: Int
    /// Candidate units are `sectorBytes << level` for `level` in
    /// `0 ..< levels`; the last is the whole chunk.
    public let levels: Int

    /// What a miss fetches around its request right now. Starts at the whole
    /// chunk: that is the behaviour the VM measurements were taken with, and
    /// a scattered workload leaves it within seconds.
    public private(set) var unitBytes: Int

    /// The per-level costs the last evaluation compared (nil: declined).
    /// Exposed so tests can see the decision, which `unitBytes` alone hides.
    public private(set) var lastCosts: [Double]?

    private let chunkU64: UInt64
    private let sectorU64: UInt64
    private let pow2Geometry: Bool
    private let chunkMask: UInt64
    private let sectorShift: Int

    private let ghostCapacity: Int
    /// Combined ghost LRU + per-level fetched bitmasks in one slab:
    /// 0 hash lookups on MRU repeat, 1 lookup on other resident chunks.
    private var ghostIndex: [UInt64: Int] = [:]
    private var ghostNodes: [GhostNode] = []
    private var ghostFree: [Int] = []
    private var ghostNewest: Int = -1
    private var ghostOldest: Int = -1

    private var b0 = Bucket()
    private var b1 = Bucket()
    private var b2 = Bucket()
    private var activeNanos: UInt64 = 0

    /// nil when there is nothing to choose between: the chunk is one sector,
    /// or the geometry cannot be expressed as a power-of-two count of at most
    /// 64 sectors (one bitmap word).
    /// - Parameter ghostChunks: how many whole chunks the real cache holds.
    public init?(sectorBytes: Int, chunkBytes: Int, ghostChunks: Int) {
        guard sectorBytes > 0, chunkBytes > sectorBytes, chunkBytes % sectorBytes == 0 else { return nil }
        let sectors = chunkBytes / sectorBytes
        guard sectors.nonzeroBitCount == 1, sectors <= 64 else { return nil }
        self.sectorBytes = sectorBytes
        self.chunkBytes = chunkBytes
        self.levels = sectors.trailingZeroBitCount + 1
        self.unitBytes = chunkBytes
        self.chunkU64 = UInt64(chunkBytes)
        self.sectorU64 = UInt64(sectorBytes)
        let isPow2 = sectorBytes.nonzeroBitCount == 1
        self.pow2Geometry = isPow2
        self.chunkMask = isPow2 ? (UInt64(chunkBytes) &- 1) : 0
        self.sectorShift = isPow2 ? sectorBytes.trailingZeroBitCount : 0
        self.ghostCapacity = max(1, ghostChunks)
    }

    /// Start somewhere other than the whole chunk. A power-of-two multiple of
    /// the sector, at most the chunk; anything else is ignored.
    public mutating func start(atUnitBytes bytes: Int) {
        guard bytes >= sectorBytes, bytes <= chunkBytes, bytes % sectorBytes == 0,
              (bytes / sectorBytes).nonzeroBitCount == 1 else { return }
        unitBytes = bytes
    }

    @inline(__always)
    private mutating func touchOrInsertGhost(_ key: UInt64) -> Int {
        if ghostNewest >= 0, ghostNodes[ghostNewest].key == key {
            return ghostNewest
        }
        if let idx = ghostIndex[key] {
            let n = ghostNodes[idx].newer
            let o = ghostNodes[idx].older
            ghostNodes[n].older = o
            if o >= 0 {
                ghostNodes[o].newer = n
            } else {
                ghostOldest = n
            }
            ghostNodes[idx].newer = -1
            ghostNodes[idx].older = ghostNewest
            ghostNodes[ghostNewest].newer = idx
            ghostNewest = idx
            return idx
        }
        let idx: Int
        if let recycled = ghostFree.popLast() {
            idx = recycled
            ghostNodes[idx] = GhostNode(key: key, newer: -1, older: ghostNewest, masks: LevelMasks())
        } else {
            idx = ghostNodes.count
            ghostNodes.append(GhostNode(key: key, newer: -1, older: ghostNewest, masks: LevelMasks()))
        }
        ghostIndex[key] = idx
        if ghostNewest >= 0 {
            ghostNodes[ghostNewest].newer = idx
        } else {
            ghostOldest = idx
        }
        ghostNewest = idx
        return idx
    }

    @inline(__always)
    private mutating func evictExcessGhost() {
        while ghostIndex.count > ghostCapacity, ghostOldest >= 0 {
            let idx = ghostOldest
            let key = ghostNodes[idx].key
            ghostIndex.removeValue(forKey: key)
            let n = ghostNodes[idx].newer
            if n >= 0 {
                ghostNodes[n].older = -1
                ghostOldest = n
            } else {
                ghostNewest = -1
                ghostOldest = -1
            }
            ghostNodes[idx].newer = -1
            ghostNodes[idx].older = -1
            ghostFree.append(idx)
        }
    }

    /// Play one read against every candidate unit. Call for reads the miss
    /// path could have had to serve — not for reads speculation answered,
    /// whose cost no read-around unit changes.
    public mutating func observe(offset: UInt64, length: Int) {
        guard length > 0 else { return }
        let chunk = chunkU64
        let end = offset &+ UInt64(length)
        let firstChunk = pow2Geometry ? (offset & ~chunkMask) : ((offset / chunk) * chunk)
        let chunkEnd = firstChunk &+ chunk

        // Fast path (~99% of reads): read stays inside a single chunk.
        // Zero heap allocations and 0–1 dictionary lookup total.
        if end <= chunkEnd {
            let firstSector: Int
            let lastSector: Int
            if pow2Geometry {
                firstSector = Int((offset &- firstChunk) >> sectorShift)
                lastSector = Int((end &- 1 &- firstChunk) >> sectorShift)
            } else {
                firstSector = Int((offset &- firstChunk) / sectorU64)
                lastSector = Int((end &- 1 &- firstChunk) / sectorU64)
            }
            let idx = touchOrInsertGhost(firstChunk)
            var masks = ghostNodes[idx].masks
            b0.reads += 1
            for level in 0 ..< levels {
                let g = Self.groups(first: firstSector >> level, last: lastSector >> level)
                let cur = masks[level]
                if (cur & g) != g {
                    b0.trips[level] += 1
                    b0.sectors[level] += g.nonzeroBitCount << level
                    masks[level] = cur | g
                }
            }
            ghostNodes[idx].masks = masks
            evictExcessGhost()
            return
        }

        // Multi-chunk read path: resolve chunk slab indices once, then score all levels
        // using direct array indexing (zero dictionary lookups in the level loop).
        var touched: [(idx: Int, first: Int, last: Int)] = []
        var co = firstChunk
        while co < end {
            let s = max(offset, co)
            let e = min(end, co &+ chunk)
            let firstSec: Int
            let lastSec: Int
            if pow2Geometry {
                firstSec = Int((s &- co) >> sectorShift)
                lastSec = Int((e &- 1 &- co) >> sectorShift)
            } else {
                firstSec = Int((s &- co) / sectorU64)
                lastSec = Int((e &- 1 &- co) / sectorU64)
            }
            let idx = touchOrInsertGhost(co)
            touched.append((idx, firstSec, lastSec))
            co &+= chunk
        }

        b0.reads += 1
        for level in 0 ..< levels {
            // A miss at this unit fetches the whole window — every group the
            // read touches, in every chunk — in one round trip, as the real
            // miss path does.
            var missed = false
            var groups = 0
            for t in touched {
                let g = Self.groups(first: t.first >> level, last: t.last >> level)
                if (ghostNodes[t.idx].masks[level] & g) != g { missed = true }
                groups += g.nonzeroBitCount
            }
            guard missed else { continue }
            b0.trips[level] += 1
            b0.sectors[level] += groups << level
            for t in touched {
                ghostNodes[t.idx].masks[level] |= Self.groups(first: t.first >> level, last: t.last >> level)
            }
        }

        // Only now, so a read wider than the ghost cannot evict its own chunks
        // before they are scored.
        evictExcessGhost()
    }

    /// Feed the gap since the previous read. Rolls the window and re-decides
    /// each time a second of activity has accumulated; true if the unit
    /// changed.
    @discardableResult
    public mutating func advance(sinceLastReadNanos gap: UInt64) -> Bool {
        activeNanos &+= min(gap, Self.idleCapNanos)
        guard activeNanos >= Self.bucketNanos else { return false }
        activeNanos -= Self.bucketNanos
        // Decide before rolling, while the second just finished is b0
        // and carries the heaviest weight.
        let changed = adjust()
        b2 = b1
        b1 = b0
        b0 = Bucket()
        return changed
    }

    /// Weighted cost of each candidate unit over the window, in round trips;
    /// nil when the window holds too few reads to act on.
    public var costs: [Double]? {
        let reads = b0.reads + b1.reads + b2.reads
        guard reads >= Self.minSamples else { return nil }
        let rate = Double(sectorBytes) / Double(Self.roundTripBytes)
        var out: [Double] = []
        out.reserveCapacity(levels)
        for level in 0 ..< levels {
            let c0 = Self.weights.0 * (Double(b0.trips[level]) + Double(b0.sectors[level]) * rate)
            let c1 = Self.weights.1 * (Double(b1.trips[level]) + Double(b1.sectors[level]) * rate)
            let c2 = Self.weights.2 * (Double(b2.trips[level]) + Double(b2.sectors[level]) * rate)
            out.append(c0 + c1 + c2)
        }
        return out
    }

    private mutating func adjust() -> Bool {
        lastCosts = costs
        guard let costs else { return false }
        let current = (unitBytes / sectorBytes).trailingZeroBitCount
        // `min(by:)` keeps the first minimum: on an exact tie, the smaller unit.
        guard let best = costs.indices.min(by: { costs[$0] < costs[$1] }),
              best != current, costs[best] < costs[current] * Self.hysteresis else { return false }
        unitBytes = sectorBytes << best
        return true
    }

    /// Bits `first ... last` of a word, inclusive.
    @inline(__always)
    private static func groups(first: Int, last: Int) -> UInt64 {
        let upper: UInt64 = last >= 63 ? .max : (UInt64(1) << UInt64(last + 1)) &- 1
        let lower: UInt64 = (UInt64(1) << UInt64(first)) &- 1
        return upper & ~lower
    }
}
