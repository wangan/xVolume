import Foundation

/// Chooses the speculation depth cap from what speculation is actually
/// costing: measured, depth changed only wasted bandwidth (hit rate stayed
/// flat), so raise it while speculation pays off and cut it when it doesn't
/// (docs/soak-results-0.4.0.md). Multiplicative decrease; additive increase
/// for a mixed workload, so the loop converges instead of hunting across the
/// deadband; a doubling only for a clean stream, which reaches the ceiling in
/// seconds instead of the ~24 it took at +1 per second.
///
/// Pure state and no clock of its own — the caller feeds it elapsed time,
/// which is what makes every rule testable without a mounted volume.
public struct ReadaheadDepthController: Sendable {

    /// Above this share of settled speculation being wasted, depth is costing
    /// more than it returns.
    public static let highWaterMark = 0.15
    /// Below this, speculation is nearly all being used and there is room to
    /// reach further.
    public static let lowWaterMark = 0.06
    /// Below this, the reads are a clean stream and depth doubles. It sits
    /// between two measured populations: a pure sequential pass settled
    /// 0.0023% waste, the write-and-seek soak 5.9–8.7% at its best depth. On
    /// settled waste a doubling cannot overshoot into a cut — even waste
    /// proportional to depth lands under 4%. Waste settles at eviction,
    /// though, so a stream that turns to scatter can be doubled once or twice
    /// on stale clean evidence before the halving arrives.
    public static let streamMark = 0.02
    /// Settled chunks the window must hold before any adjustment. A VM guest
    /// resolves only a handful per second; 80% waste on five chunks is noise.
    public static let minSamples = 20
    /// Never speculate less than this; at depth 1 the mechanism is off, which
    /// measured ~5x slower.
    public static let floor = 2

    private static let bucketNanos: UInt64 = 1_000_000_000
    /// Longest read gap that still counts as activity: an idle volume must
    /// neither advance the window nor be steered by counts from before it
    /// went quiet.
    private static let idleCapNanos: UInt64 = 100_000_000

    /// Most recent second first.
    private static let weights = (0.6, 0.3, 0.1)

    private struct Bucket: Sendable {
        var used: Int = 0
        var wasted: Int = 0
    }

    private var b0 = Bucket()
    private var b1 = Bucket()
    private var b2 = Bucket()
    private var activeNanos: UInt64 = 0

    public private(set) var cap: Int
    /// The weighted waste share the last evaluation acted on (nil: declined).
    /// Exposed so tests can see the window weighting, which `cap` alone hides.
    public private(set) var lastEvaluatedShare: Double?
    private let ceiling: Int

    public init(initialCap: Int, ceiling: Int) {
        self.ceiling = max(Self.floor, ceiling)
        self.cap = min(max(initialCap, Self.floor), self.ceiling)
    }

    /// A speculative chunk reached a terminal state: read at least once before
    /// it left the cache, or evicted having never been wanted. Chunks still
    /// resident are deliberately not counted — see `Stats.resolvedUsed`.
    @inline(__always)
    public mutating func recordResolved(used: Int, wasted: Int) {
        b0.used += used
        b0.wasted += wasted
    }

    /// Feed the gap since the previous read. Rolls the window and re-evaluates
    /// each time a second of *activity* has accumulated.
    @discardableResult
    @inline(__always)
    public mutating func advance(sinceLastReadNanos: UInt64) -> Bool {
        activeNanos &+= min(sinceLastReadNanos, Self.idleCapNanos)
        guard activeNanos >= Self.bucketNanos else { return false }
        activeNanos -= Self.bucketNanos
        // Evaluate *before* rolling, while the just-completed second is still
        // b0 and carries the 0.6 weight.
        adjust()
        b2 = b1
        b1 = b0
        b0 = Bucket()
        return true
    }

    /// The weighted waste share over the window, or nil when the window holds
    /// too little to act on.
    public var wasteShare: Double? {
        let s0 = b0.used + b0.wasted
        let s1 = b1.used + b1.wasted
        let s2 = b2.used + b2.wasted
        guard s0 + s1 + s2 >= Self.minSamples else { return nil }
        // Weighted over *counts*, not over per-bucket ratios: a second holding
        // three chunks must not outvote one holding three hundred.
        let wasted = Self.weights.0 * Double(b0.wasted)
            + Self.weights.1 * Double(b1.wasted)
            + Self.weights.2 * Double(b2.wasted)
        let total = Self.weights.0 * Double(s0)
            + Self.weights.1 * Double(s1)
            + Self.weights.2 * Double(s2)
        guard total > 0 else { return nil }
        return wasted / total
    }

    private mutating func adjust() {
        lastEvaluatedShare = wasteShare
        guard let share = wasteShare else { return }
        if share > Self.highWaterMark {
            cap = max(Self.floor, cap / 2)
        } else if share < Self.streamMark {
            cap = min(ceiling, cap * 2)
        } else if share < Self.lowWaterMark {
            cap = min(ceiling, cap + 1)
        }
    }
}
