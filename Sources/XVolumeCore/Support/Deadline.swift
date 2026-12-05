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
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var buffered: Result<T, any Error>?
    private var settled = false

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        if settled { lock.unlock(); return }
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

/// Run `operation` with an optional deadline. On timeout the operation task is
/// cancelled and `DeadlineError.timedOut` is thrown.
///
/// **The deadline holds even if `operation` ignores cancellation** — that is
/// the point. A task-group race cannot deliver it: the group waits for every
/// child, and a task suspended on a plain continuation never observes
/// `cancelAll()`, so the deadline fires and changes nothing (an FSKit
/// volume once hung for eight hours behind exactly this). So the racers are
/// unstructured tasks and the winner is delivered through a gate. The cost —
/// deliberate — is that a genuinely uncancellable loser leaks a suspended
/// task, which is a few kilobytes, versus a machine that needs a reboot.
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
    let timer = Task {
        do {
            try await Task.sleep(for: duration)
            gate.finish(.failure(DeadlineError.timedOut))
        } catch {
            // Cancelled because the work won. Nothing to report.
        }
    }
    defer { work.cancel(); timer.cancel() }

    // The caller being cancelled has to reach the operation too, or a cancelled
    // read would leave its SCSI task outstanding at the target.
    return try await withTaskCancellationHandler {
        try await gate.value()
    } onCancel: {
        work.cancel()
        timer.cancel()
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
/// Lazily spawns at most one background loop task on first registration,
/// suspends indefinitely when no entries are registered (0% idle CPU), and
/// sleeps until the earliest active deadline (at most one wakeup per timeout
/// interval under sustained load while preserving sub-millisecond accuracy).
///
/// The background loop retains only the internal `Core` storage, so dropping
/// the `SharedDeadlineWatchdog` handle automatically triggers `deinit` ->
/// `shutdown()` with zero retain cycles or leaked tasks.
public final class SharedDeadlineWatchdog: Sendable {
    private final class Core: Sendable {
        struct Entry: Sendable {
            let deadline: ContinuousClock.Instant
            let onExpire: @Sendable () -> Void
        }

        struct State: Sendable {
            var closed: Bool = false
            var nextID: UInt64 = 1
            var entries: [UInt64: Entry] = [:]
            var idleWaiter: CheckedContinuation<Void, Never>? = nil
            var sleepTask: Task<Void, Never>? = nil
            var sleepTarget: ContinuousClock.Instant? = nil
            var loopTask: Task<Void, Never>? = nil
        }

        let state = OSAllocatedUnfairLock<State>(initialState: State())

        func register(
            timeout: Duration,
            onExpire: @escaping @Sendable () -> Void
        ) -> UInt64 {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            let (id, wakeIdle, cancelSleep, shouldStartLoop): (
                UInt64,
                CheckedContinuation<Void, Never>?,
                Task<Void, Never>?,
                Bool
            ) = state.withLock { s in
                guard !s.closed else { return (0, nil, nil, false) }
                let id = s.nextID
                s.nextID &+= 1
                s.entries[id] = Entry(deadline: deadline, onExpire: onExpire)
                let idle = s.idleWaiter
                s.idleWaiter = nil
                var sleeperToCancel: Task<Void, Never>? = nil
                if let target = s.sleepTarget, deadline < target {
                    sleeperToCancel = s.sleepTask
                    s.sleepTask = nil
                    s.sleepTarget = nil
                }
                let needLoop = s.loopTask == nil
                return (id, idle, sleeperToCancel, needLoop)
            }
            if shouldStartLoop {
                let task = Task { [self] in
                    await self.runLoop()
                }
                let cancelNewTask = state.withLock { s -> Bool in
                    if s.closed || s.loopTask != nil {
                        return true
                    }
                    s.loopTask = task
                    return false
                }
                if cancelNewTask {
                    task.cancel()
                }
            }
            wakeIdle?.resume()
            cancelSleep?.cancel()
            return id
        }

        func unregister(_ id: UInt64) {
            guard id != 0 else { return }
            _ = state.withLock { s in
                s.entries.removeValue(forKey: id)
            }
        }

        func shutdown() {
            let (idle, sleepTask, loopTask): (
                CheckedContinuation<Void, Never>?,
                Task<Void, Never>?,
                Task<Void, Never>?
            ) = state.withLock { s in
                s.closed = true
                s.entries.removeAll()
                let idle = s.idleWaiter
                let sleepTask = s.sleepTask
                let loopTask = s.loopTask
                s.idleWaiter = nil
                s.sleepTask = nil
                s.sleepTarget = nil
                s.loopTask = nil
                return (idle, sleepTask, loopTask)
            }
            idle?.resume()
            sleepTask?.cancel()
            loopTask?.cancel()
        }

        func runLoop() async {
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let (shouldExit, expiredCallbacks, earliestDeadline): (
                    Bool,
                    [@Sendable () -> Void],
                    ContinuousClock.Instant?
                ) = state.withLock { s in
                    if s.closed { return (true, [], nil) }
                    var expired: [@Sendable () -> Void] = []
                    var expiredKeys: [UInt64] = []
                    var earliest: ContinuousClock.Instant? = nil
                    for (id, entry) in s.entries {
                        if entry.deadline <= now {
                            expiredKeys.append(id)
                            expired.append(entry.onExpire)
                        } else if let cur = earliest {
                            if entry.deadline < cur { earliest = entry.deadline }
                        } else {
                            earliest = entry.deadline
                        }
                    }
                    for key in expiredKeys {
                        s.entries.removeValue(forKey: key)
                    }
                    return (false, expired, earliest)
                }
                if shouldExit { return }
                for cb in expiredCallbacks { cb() }

                guard let target = earliestDeadline else {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let resumeNow = state.withLock { s -> Bool in
                            if s.closed || Task.isCancelled || !s.entries.isEmpty {
                                return true
                            }
                            s.idleWaiter = cont
                            return false
                        }
                        if resumeNow {
                            cont.resume()
                        }
                    }
                    continue
                }

                let sleeper = Task<Void, Never> {
                    _ = try? await Task.sleep(until: target, clock: .continuous)
                }
                let cancelImmediately = state.withLock { s -> Bool in
                    if s.closed || Task.isCancelled { return true }
                    if let minNow = s.entries.values.map(\.deadline).min(), minNow < target {
                        return true
                    }
                    s.sleepTask = sleeper
                    s.sleepTarget = target
                    return false
                }
                if cancelImmediately {
                    sleeper.cancel()
                }
                await sleeper.value
                state.withLock { s in
                    if s.sleepTask == sleeper {
                        s.sleepTask = nil
                        s.sleepTarget = nil
                    }
                }
            }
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
