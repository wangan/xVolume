import Dispatch
import Foundation
import os

public enum DeadlineError: Error, Equatable, Sendable {
    case timedOut
}

/// Delivers whichever of the racers finishes first, exactly once.
///
/// The loser calls `finish` too, and is ignored. Results that arrive before
/// anyone is waiting are buffered, so the race cannot be lost to scheduling.
private final class DeadlineGate<T: Sendable>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var buffered: Result<T, any Error>?
    private var settled = false

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        if settled {
            lock.unlock()
            return
        }
        settled = true
        let waiting = continuation
        continuation = nil
        if waiting == nil { buffered = result }
        lock.unlock()
        waiting?.resume(with: result)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            if let ready = buffered {
                buffered = nil
                lock.unlock()
                c.resume(with: ready)
            } else {
                continuation = c
                lock.unlock()
            }
        }
    }
}

/// Process-wide zero-Task deadline watchdog shared by `withDeadline`.
private let sharedWithDeadlineWatchdog = SharedDeadlineWatchdog()

/// Run `operation` with an optional deadline. On timeout the operation task is
/// cancelled and `DeadlineError.timedOut` is thrown.
///
/// **The deadline holds even if `operation` ignores cancellation** — that is
/// the point. A task-group race cannot deliver it: the group waits for every
/// child, and a task suspended on a plain continuation never observes
/// `cancelAll()`, so the deadline fires and changes nothing (an FSKit
/// volume once hung for eight hours behind exactly this). So the operation runs
/// in an unstructured task while the timeout is driven by the shared
/// `DispatchSourceTimer`-backed watchdog (eliminating the second `Task.sleep`
/// task per call), and the winner is delivered through a gate.
public func withDeadline<T: Sendable>(
    _ duration: Duration?,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    guard let duration else { return try await operation() }

    let gate = DeadlineGate<T>()

    let work = Task {
        do { gate.finish(.success(try await operation())) }
        catch { gate.finish(.failure(error)) }
    }
    let wdID = sharedWithDeadlineWatchdog.register(timeout: duration) {
        work.cancel()
        gate.finish(.failure(DeadlineError.timedOut))
    }
    defer {
        sharedWithDeadlineWatchdog.unregister(wdID)
        work.cancel()
    }

    // The caller being cancelled has to reach the operation too, or a cancelled
    // read would leave its SCSI task outstanding at the target.
    return try await withTaskCancellationHandler {
        try await gate.value()
    } onCancel: {
        sharedWithDeadlineWatchdog.unregister(wdID)
        work.cancel()
        gate.finish(.failure(CancellationError()))
    }
}

/// `withDeadline` for a step that only a closed connection can stop: a login,
/// or an NVMe/TCP queue's bring-up, parked on a socket read. Cancellation does
/// not reach that read, so on timeout `abandon` runs — it closes the
/// connection, which is what ends the read and lets the abandoned operation
/// unwind instead of holding a socket open for as long as the peer likes.
/// Throws `DeadlineError.timedOut` once `abandon` has finished.
public func withDeadline<T: Sendable>(
    _ duration: Duration?,
    onTimeout abandon: @Sendable () async -> Void,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    do {
        return try await withDeadline(duration, operation: operation)
    } catch let error as DeadlineError {
        await abandon()
        throw error
    }
}

/// Single shared deadline watchdog replacing per-command `Task.sleep` timers.
///
/// Backed by an O(1) generation-tagged slot slab, an intrusive binary min-heap,
/// and a single lazily-created `DispatchSourceTimer` on a shared GCD timer queue:
/// - **Zero Swift `Task` allocations** and zero cooperative thread-pool usage.
/// - **Zero `Dictionary` hashing** on `register` / `unregister` (pure O(1) array indexing).
/// - **Zero kernel timer syscalls** in steady state when newly registered deadlines
///   are not earlier than the currently armed timer target.
/// - **0% idle CPU** (disarms timer to `.distantFuture` when drained).
/// - Dropping the `SharedDeadlineWatchdog` handle immediately triggers `deinit` ->
///   `shutdown()`, cancelling the timer with zero retain cycles.
public final class SharedDeadlineWatchdog: Sendable {
    private static let timerQueue = DispatchQueue(
        label: "io.wangan.xvolume.shared-deadline-watchdog",
        qos: .userInitiated
    )

    private static let slotMask: UInt64 = 0x00FF_FFFF // 16M concurrent slots
    private static let slotBits: UInt64 = 24
    private static let maxGeneration: UInt64 = UInt64.max >> 24
    private static let maxDeadlineNanos: UInt64 = UInt64.max - 1

    @inline(__always)
    private static func durationToNanos(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        if seconds >= 0 && seconds <= 1_000_000_000 {
            if seconds == 0 && attoseconds <= 0 { return 0 }
            let attoNanos: UInt64 = attoseconds > 0 ? UInt64(attoseconds / 1_000_000_000) : 0
            return UInt64(seconds) &* 1_000_000_000 &+ attoNanos
        }
        if seconds < 0 { return 0 }
        let (secNanos, mulOverflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if mulOverflow { return maxDeadlineNanos }
        let attoNanos: UInt64 = attoseconds > 0 ? UInt64(attoseconds / 1_000_000_000) : 0
        let (total, addOverflow) = secNanos.addingReportingOverflow(attoNanos)
        return addOverflow ? maxDeadlineNanos : min(total, maxDeadlineNanos)
    }

    private final class Core: @unchecked Sendable {
        struct HeapNode {
            var deadlineNanos: UInt64
            var slotIndex: Int
        }

        struct Slot {
            var generation: UInt64
            var heapIndex: Int // -1 when free
            var onExpire: (@Sendable () -> Void)?
        }

        private let lock = OSAllocatedUnfairLock()
        private var closed: Bool = false
        private var slots: ContiguousArray<Slot> = []
        private var freeSlots: ContiguousArray<Int> = []
        private var heap: ContiguousArray<HeapNode> = []
        private var timer: DispatchSourceTimer? = nil
        private var armedTargetNanos: UInt64 = UInt64.max

        @inline(__always)
        private func siftUpLocked(_ startPos: Int) {
            var pos = startPos
            let item = heap[pos]
            while pos > 0 {
                let parent = (pos &- 1) >> 1
                let parentNode = heap[parent]
                if item.deadlineNanos >= parentNode.deadlineNanos {
                    break
                }
                heap[pos] = parentNode
                slots[parentNode.slotIndex].heapIndex = pos
                pos = parent
            }
            heap[pos] = item
            slots[item.slotIndex].heapIndex = pos
        }

        @inline(__always)
        private func siftDownLocked(_ startPos: Int) {
            let count = heap.count
            var pos = startPos
            let item = heap[pos]
            while true {
                let left = (pos << 1) &+ 1
                if left >= count { break }
                let right = left &+ 1
                let smallest = (right < count && heap[right].deadlineNanos < heap[left].deadlineNanos)
                    ? right
                    : left
                let childNode = heap[smallest]
                if item.deadlineNanos <= childNode.deadlineNanos {
                    break
                }
                heap[pos] = childNode
                slots[childNode.slotIndex].heapIndex = pos
                pos = smallest
            }
            heap[pos] = item
            slots[item.slotIndex].heapIndex = pos
        }

        @inline(__always)
        private func removeAtHeapIndexLocked(_ pos: Int) {
            let lastIdx = heap.count &- 1
            let last = heap.removeLast()
            if pos < lastIdx {
                heap[pos] = last
                slots[last.slotIndex].heapIndex = pos
                if pos > 0 && last.deadlineNanos < heap[(pos &- 1) >> 1].deadlineNanos {
                    siftUpLocked(pos)
                } else {
                    siftDownLocked(pos)
                }
            }
        }

        @inline(__always)
        private func releaseSlotLocked(_ slotIdx: Int) {
            slots[slotIdx].heapIndex = -1
            slots[slotIdx].onExpire = nil
            var nextGen = slots[slotIdx].generation &+ 1
            if nextGen > SharedDeadlineWatchdog.maxGeneration {
                nextGen = 1
            }
            slots[slotIdx].generation = nextGen
            freeSlots.append(slotIdx)
        }

        func register(
            timeout: Duration,
            onExpire: @escaping @Sendable () -> Void
        ) -> UInt64 {
            let now = DispatchTime.now().uptimeNanoseconds
            let delta = SharedDeadlineWatchdog.durationToNanos(timeout)
            let rawDeadline = now &+ delta
            let deadlineNanos = (rawDeadline < now || rawDeadline >= SharedDeadlineWatchdog.maxDeadlineNanos)
                ? SharedDeadlineWatchdog.maxDeadlineNanos
                : rawDeadline

            lock.lock()
            if closed {
                lock.unlock()
                return 0
            }
            let slotIdx: Int
            let gen: UInt64
            if let recycled = freeSlots.popLast() {
                slotIdx = recycled
                gen = slots[slotIdx].generation
                slots[slotIdx].onExpire = onExpire
            } else {
                guard slots.count < Int(SharedDeadlineWatchdog.slotMask) else {
                    lock.unlock()
                    return 0
                }
                slotIdx = slots.count
                gen = 1
                slots.append(Slot(generation: gen, heapIndex: -1, onExpire: onExpire))
            }

            let heapPos = heap.count
            heap.append(HeapNode(deadlineNanos: deadlineNanos, slotIndex: slotIdx))
            if heapPos == 0 {
                slots[slotIdx].heapIndex = 0
            } else if deadlineNanos >= heap[(heapPos &- 1) >> 1].deadlineNanos {
                // Monotonic common case: zero swaps.
                slots[slotIdx].heapIndex = heapPos
            } else {
                siftUpLocked(heapPos)
            }

            if let timer {
                if deadlineNanos < armedTargetNanos {
                    armedTargetNanos = deadlineNanos
                    timer.schedule(
                        deadline: DispatchTime(uptimeNanoseconds: deadlineNanos),
                        leeway: .nanoseconds(0)
                    )
                }
            } else {
                let timer = DispatchSource.makeTimerSource(
                    flags: .strict,
                    queue: SharedDeadlineWatchdog.timerQueue
                )
                timer.setEventHandler { [weak self] in
                    self?.handleTimerFired()
                }
                self.timer = timer
                armedTargetNanos = deadlineNanos
                timer.schedule(
                    deadline: DispatchTime(uptimeNanoseconds: deadlineNanos),
                    leeway: .nanoseconds(0)
                )
                timer.resume()
            }

            let handle = (gen << SharedDeadlineWatchdog.slotBits) | UInt64(slotIdx)
            lock.unlock()
            return handle
        }

        func unregister(_ id: UInt64) {
            guard id != 0 else { return }
            let slotIdx = Int(id & SharedDeadlineWatchdog.slotMask)
            let gen = id >> SharedDeadlineWatchdog.slotBits
            lock.lock()
            if slotIdx < slots.count {
                let heapIdx = slots[slotIdx].heapIndex
                if heapIdx >= 0 && slots[slotIdx].generation == gen {
                    if heapIdx == heap.count &- 1 {
                        heap.removeLast()
                    } else {
                        removeAtHeapIndexLocked(heapIdx)
                    }
                    releaseSlotLocked(slotIdx)
                }
            }
            lock.unlock()
        }

        private func handleTimerFired() {
            let now = DispatchTime.now().uptimeNanoseconds
            var expired: [@Sendable () -> Void] = []
            lock.lock()
            if !closed {
                while !heap.isEmpty && heap[0].deadlineNanos <= now {
                    let slotIdx = heap[0].slotIndex
                    if let cb = slots[slotIdx].onExpire {
                        expired.append(cb)
                    }
                    removeAtHeapIndexLocked(0)
                    releaseSlotLocked(slotIdx)
                }
                if let timer {
                    if let next = heap.first?.deadlineNanos {
                        armedTargetNanos = next
                        timer.schedule(
                            deadline: DispatchTime(uptimeNanoseconds: next),
                            leeway: .nanoseconds(0)
                        )
                    } else {
                        armedTargetNanos = UInt64.max
                        timer.schedule(deadline: .distantFuture)
                    }
                }
            }
            lock.unlock()
            for cb in expired {
                cb()
            }
        }

        func shutdown() {
            lock.lock()
            closed = true
            slots.removeAll()
            freeSlots.removeAll()
            heap.removeAll()
            let timerToCancel = timer
            timer = nil
            armedTargetNanos = UInt64.max
            lock.unlock()
            timerToCancel?.cancel()
        }
    }

    private let core = Core()

    public init() {}

    deinit {
        core.shutdown()
    }

    public func register(
        timeout: Duration,
        onExpire: @escaping @Sendable () -> Void
    ) -> UInt64 {
        core.register(timeout: timeout, onExpire: onExpire)
    }

    public func unregister(_ id: UInt64) {
        core.unregister(id)
    }

    public func shutdown() {
        core.shutdown()
    }
}
