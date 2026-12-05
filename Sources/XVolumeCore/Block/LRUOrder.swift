import Foundation

/// Recency order over keys, most recent first, O(1) per operation. Pure
/// bookkeeping: the owner keeps the values and decides what to evict.
///
/// `PrefetchChunkCache` used to find its coldest chunk by scanning every
/// entry, which was cheap at 128 whole chunks and is not once a miss can
/// keep a single 4 KiB sector: the same 32 MiB then holds thousands.
///
/// Backed by an index-based doubly-linked slab (`nodes` + `freeList`) so
/// `touch(_:)` performs at most 1 dictionary lookup (0 when already MRU)
/// with zero removals/re-insertions, and cursor walks (`oldestCursor` /
/// `newerCursor(than:)`) iterate in O(1) per step without hashing.
struct LRUOrder<Key: Hashable & Sendable>: Sendable {
    private struct Node: Sendable {
        var key: Key
        var newer: Int // -1 = none (this node is newest)
        var older: Int // -1 = none (this node is oldest)
    }

    private var indexByKey: [Key: Int] = [:]
    private var nodes: [Node] = []
    private var freeList: [Int] = []
    private var newestIdx: Int = -1
    private var oldestIdx: Int = -1

    var count: Int { indexByKey.count }

    var newest: Key? {
        newestIdx >= 0 ? nodes[newestIdx].key : nil
    }

    var oldest: Key? {
        oldestIdx >= 0 ? nodes[oldestIdx].key : nil
    }

    func contains(_ key: Key) -> Bool {
        indexByKey[key] != nil
    }

    mutating func reserveCapacity(_ minimumCapacity: Int) {
        indexByKey.reserveCapacity(minimumCapacity)
        nodes.reserveCapacity(minimumCapacity)
    }

    /// Make `key` the most recent, inserting it if it is new.
    mutating func touch(_ key: Key) {
        if newestIdx >= 0, nodes[newestIdx].key == key { return }
        if let idx = indexByKey[key] {
            // Existing entry that is not newest (`newer >= 0` is guaranteed).
            let n = nodes[idx].newer
            let o = nodes[idx].older
            nodes[n].older = o
            if o >= 0 {
                nodes[o].newer = n
            } else {
                oldestIdx = n
            }
            nodes[idx].newer = -1
            nodes[idx].older = newestIdx
            nodes[newestIdx].newer = idx
            newestIdx = idx
            return
        }

        let idx: Int
        if let recycled = freeList.popLast() {
            idx = recycled
            nodes[idx] = Node(key: key, newer: -1, older: newestIdx)
        } else {
            idx = nodes.count
            nodes.append(Node(key: key, newer: -1, older: newestIdx))
        }
        indexByKey[key] = idx
        if newestIdx >= 0 {
            nodes[newestIdx].newer = idx
        } else {
            oldestIdx = idx
        }
        newestIdx = idx
    }

    mutating func remove(_ key: Key) {
        guard let idx = indexByKey.removeValue(forKey: key) else { return }
        unlinkAndFree(idx)
    }

    /// Remove and return the least-recently-used key in O(1) without a second lookup.
    @discardableResult
    mutating func popOldest() -> Key? {
        guard oldestIdx >= 0 else { return nil }
        let idx = oldestIdx
        let key = nodes[idx].key
        indexByKey.removeValue(forKey: key)
        unlinkAndFree(idx)
        return key
    }

    /// The key one step more recent than `key`, for walking up from `oldest`.
    func newer(than key: Key) -> Key? {
        guard let idx = indexByKey[key] else { return nil }
        let n = nodes[idx].newer
        return n >= 0 ? nodes[n].key : nil
    }

    /// Cursor-based walk from oldest to newest without per-step dictionary hashing.
    /// Safe while removing visited nodes (never touching/inserting during the walk).
    var oldestCursor: Int { oldestIdx }

    @inline(__always)
    func key(at cursor: Int) -> Key {
        nodes[cursor].key
    }

    @inline(__always)
    func newerCursor(than cursor: Int) -> Int {
        nodes[cursor].newer
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        indexByKey.removeAll(keepingCapacity: keepingCapacity)
        nodes.removeAll(keepingCapacity: keepingCapacity)
        freeList.removeAll(keepingCapacity: keepingCapacity)
        newestIdx = -1
        oldestIdx = -1
    }

    @inline(__always)
    private mutating func unlinkAndFree(_ idx: Int) {
        let n = nodes[idx].newer
        let o = nodes[idx].older
        if n >= 0 { nodes[n].older = o } else { newestIdx = o }
        if o >= 0 { nodes[o].newer = n } else { oldestIdx = n }
        nodes[idx].newer = -1
        nodes[idx].older = -1
        if indexByKey.isEmpty {
            nodes.removeAll(keepingCapacity: true)
            freeList.removeAll(keepingCapacity: true)
        } else {
            freeList.append(idx)
        }
    }
}
