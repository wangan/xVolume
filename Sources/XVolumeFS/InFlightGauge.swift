import Synchronization

/// How many calls are inside a section right now, and the most there have
/// ever been at once.
///
/// Why it exists: issue #4 measured QD16 no faster than QD1, with latency
/// growing in step with depth — reads served strictly one at a time somewhere
/// between APFS and the daemon. A peak of 1 at a layer, under a load that
/// issues many reads at once, says that layer was never handed two; a peak
/// above 1 says whatever serialises is below it. The summary line carries the
/// peaks so a mount answers that by itself (docs/open-questions.md item 17).
public final class InFlightGauge: Sendable {
    private let _now = Atomic<Int>(0)
    private let _peak = Atomic<Int>(0)

    public init() {}

    @inline(__always)
    public func enter() {
        _ = enterReturningPrevious()
    }

    /// Atomically increments the in-flight gauge and returns the previous count
    /// (number of operations already in flight when this one entered) without
    /// acquiring any lock.
    @inline(__always)
    func enterReturningPrevious() -> Int {
        let (prev, next) = _now.wrappingAdd(1, ordering: .relaxed)
        var observed = _peak.load(ordering: .relaxed)
        while next > observed {
            let (exchanged, current) = _peak.weakCompareExchange(
                expected: observed,
                desired: next,
                ordering: .relaxed
            )
            if exchanged { break }
            observed = current
        }
        return prev
    }

    @inline(__always)
    public func leave() {
        _ = _now.wrappingSubtract(1, ordering: .relaxed)
    }

    /// The most calls ever inside at once.
    public var peak: Int { _peak.load(ordering: .relaxed) }

    /// Calls inside right now.
    public var current: Int { _now.load(ordering: .relaxed) }
}
