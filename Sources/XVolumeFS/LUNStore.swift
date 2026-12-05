//
//  LUNStore.swift
//
//  The bytes behind the volume: read-modify-write, the chunk cache wiring,
//  the ioLock that pins cache-patch order to device order, and every XPC call
//  the volume makes. Lives in the package, not the FSKit extension, so
//  `swift test` can reach the shipping data path; the extension keeps only
//  what conforms to FSKit and imports this.
//

import Foundation
import Synchronization
import XVolumeCore
import os

public let fsLog = Logger(subsystem: "io.wangan.xvolume.fsext", category: "fs")

/// Default local backing image size (512 MiB).
private let kDefaultImageBytes: UInt64 = 512 * 1024 * 1024

/// Block size for the local file store only; see `BackingStore.blockSize`.
private let kLocalStoreBlockSize: UInt64 = 4096

/// Per-operation tracing. Gated on a marker file — FSKit launches the
/// extension, so its environment is not ours to set, and a rebuild costs a
/// re-register cycle. Touch
/// ~/Library/Containers/io.wangan.xvolume.fsext/Data/Documents/trace
/// to enable for the next mount.
public let traceEnabled: Bool = FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Documents/trace")

@inline(__always)
public func trace(_ message: @autoclosure () -> String) {
    guard traceEnabled else { return }
    // Evaluate before interpolating: os_log's interpolation would make the
    // autoclosure escaping, which it is not.
    let rendered = message()
    fsLog.log("TRACE \(rendered, privacy: .public)")
}

// MARK: - Exact-Once Reply Guard

/// Thread-safe one-shot reply guard ensuring an FSKit or XPC completion
/// callback is invoked at most once across normal completion, timeout,
/// cancellation, disconnect, late replies, and volume teardown.
public final class ReplyOnceGuard<Value>: @unchecked Sendable {
    private let _fired = Atomic<Bool>(false)
    private let _fireCount = Atomic<Int>(0)
    private let _duplicateDropCount = Atomic<Int>(0)
    private var handler: ((Result<Value, any Error>) -> Void)?

    public init(_ handler: @escaping (Result<Value, any Error>) -> Void) {
        self.handler = handler
    }

    @discardableResult
    public func complete(_ result: Result<Value, any Error>) -> Bool {
        guard !_fired.exchange(true, ordering: .acquiringAndReleasing) else {
            _ = _duplicateDropCount.wrappingAdd(1, ordering: .relaxed)
            return false
        }
        let cb = handler
        handler = nil
        _fireCount.store(1, ordering: .releasing)
        cb?(result)
        return true
    }

    public var fireCount: Int {
        _fireCount.load(ordering: .acquiring)
    }

    public var duplicateDropCount: Int {
        _duplicateDropCount.load(ordering: .relaxed)
    }

    public var hasFired: Bool {
        _fired.load(ordering: .acquiring)
    }
}

/// Coordinates copying owned read bytes into a caller-supplied raw buffer with
/// exact-once callback delivery. The copy executes under the same lock that
/// latches completion so a concurrent cancellation/timeout (`shutdownAsync`,
/// `ETIMEDOUT`) can never invoke the caller's callback before an in-progress
/// copy finishes, nor can a late read ever touch the raw buffer after the
/// callback has been invoked.
private final class LockedBufferReadReplyGuard: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let buffer: UnsafeMutableRawBufferPointer
    private var handler: ((Result<Int, any Error>) -> Void)?

    init(buffer: UnsafeMutableRawBufferPointer,
         completion: @escaping @Sendable (Result<Int, any Error>) -> Void) {
        self.buffer = buffer
        self.handler = completion
    }

    @discardableResult
    func complete(_ result: Result<Data, any Error>) -> Bool {
        lock.lock()
        guard let cb = handler else {
            lock.unlock()
            return false
        }
        handler = nil
        let outcome: Result<Int, any Error>
        switch result {
        case .success(let data):
            let n = min(data.count, buffer.count)
            if n > 0, let dst = buffer.baseAddress {
                data.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        dst.copyMemory(from: srcBase, byteCount: n)
                    }
                }
            }
            outcome = .success(n)
        case .failure(let error):
            outcome = .failure(error)
        }
        lock.unlock()
        cb(outcome)
        return true
    }

    var hasFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return handler == nil
    }
}

// MARK: - Backing store

/// The bytes behind `lun0.img`: `BackingStore` (local file, no target needed)
/// or `DaemonStore` (forwards to xvold over XPC). The volume only sees this
/// protocol.
public protocol LUNStore: AnyObject {
    var byteCount: UInt64 { get }
    /// Device block size, reported through statfs so the layers above align
    /// to it — advertising 512 against a 4Kn LUN makes DiskImages issue
    /// 512-granularity I/O and turns every partial write into an RMW round trip.
    var blockSize: UInt64 { get }
    var summary: String { get }
    /// Whether this store has latched a fatal/dead state and further I/O will
    /// fail immediately (used by unmount to avoid blocking on a dead daemon).
    var hasFailed: Bool { get }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64, length: Int) throws -> Int
    func write(_ data: Data, at offset: UInt64) throws -> Int
    func flush() throws
    func readAsync(
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    )
    /// Safe owned-buffer async read variant: avoids escaping caller raw pointers
    /// (such as `FSMutableFileDataBuffer`) across async/cancellation boundaries.
    func readAsyncData(
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    )
    func writeAsync(
        _ data: Data,
        at offset: UInt64,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    )
    func flushAsync(
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void
    )
    /// Cancels/fails any pending async requests during volume unmount/teardown
    /// so every FSKit callback is guaranteed to receive its reply exactly once.
    func shutdownAsync(reason: any Error)
    /// The volume is going away: return any local cache space now.
    func releaseLocalCache()
    /// The FSKit handler's view of one read: from FSKit handing it over to the
    /// reply, and how much of that it waited for a thread on the read queue.
    /// The store's own timing starts later, so a read held up before it gets
    /// here is visible only through this.
    func noteServedRead(offset: UInt64, length: Int, queuedNanos: UInt64, totalNanos: UInt64)
}

extension LUNStore {
    public var hasFailed: Bool { false }
    public func releaseLocalCache() {}
    public func shutdownAsync(reason: any Error) {}
    public func noteServedRead(offset: UInt64, length: Int, queuedNanos: UInt64, totalNanos: UInt64) {}

    public func readAsync(
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let guardBox = LockedBufferReadReplyGuard(buffer: buffer, completion: completion)
        readAsyncData(at: offset, length: min(length, buffer.count)) { result in
            guardBox.complete(result)
        }
    }

    public func readAsyncData(
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        guard length > 0 else {
            once.complete(.success(Data()))
            return
        }
        var data = Data(count: length)
        do {
            let n = try data.withUnsafeMutableBytes { raw in
                try read(into: raw, at: offset, length: length)
            }
            if n < data.count {
                data.removeSubrange(n..<data.count)
            }
            once.complete(.success(data))
        } catch {
            once.complete(.failure(error))
        }
    }

    public func writeAsync(
        _ data: Data,
        at offset: UInt64,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        do {
            let n = try write(data, at: offset)
            once.complete(.success(n))
        } catch {
            once.complete(.failure(error))
        }
    }

    public func flushAsync(
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        do {
            try flush()
            once.complete(.success(()))
        } catch {
            once.complete(.failure(error))
        }
    }
}

/// A local sparse file (resource URL host `local`); isolates FSKit behavior
/// from network sessions.
public final class BackingStore: LUNStore, @unchecked Sendable {
    /// Local-store default: 4096 exercises the same alignment as a 4Kn LUN.
    /// DaemonStore measures the real block size at login.
    public let blockSize: UInt64
    private let fd: Int32
    private let statsLock = OSAllocatedUnfairLock()
    private let syncWriteLock = OSAllocatedUnfairLock()
    public let byteCount: UInt64

    /// Call accounting: proves whether I/O reaches this extension at all.
    /// Logged in bulk (`summary`), not per call.
    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var readBytes: UInt64 = 0
    private(set) var writeBytes: UInt64 = 0
    private(set) var flushCount = 0
    private(set) var maxIOSize = 0

    public var summary: String {
        statsLock.lock(); defer { statsLock.unlock() }
        return snapshotLocked()
    }

    /// Must be called with `lock` held; `summary` would deadlock here.
    private func snapshotLocked() -> String {
        "reads=\(readCount)/\(readBytes)B writes=\(writeCount)/\(writeBytes)B "
        + "flushes=\(flushCount) maxIO=\(maxIOSize)"
    }

    /// Snapshot every 2048 operations, so counters survive an unclean unmount.
    private func periodicLogLocked() -> String? {
        let total = readCount + writeCount
        return total % 2048 == 0 ? snapshotLocked() : nil
    }

    /// Opens (creating if needed) a sparse file of `size` bytes.
    /// `O_NOFOLLOW`: the path lives in a world-writable directory, so a
    /// planted symlink could otherwise redirect this extension's writes.
    public init(path: String, size: UInt64 = 512 * 1024 * 1024, blockSize: UInt64 = 4096) throws {
        self.blockSize = max(512, blockSize)
        // The container's Documents directory may not exist on first use.
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let opened = open(path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw POSIXError.Code(rawValue: errno).map { POSIXError($0) } ?? POSIXError(.EIO) }
        fd = opened

        var st = stat()
        if fstat(fd, &st) == 0, st.st_size > 0 {
            byteCount = UInt64(st.st_size)
        } else {
            // Sparse: ftruncate does not allocate blocks until written.
            guard ftruncate(fd, off_t(size)) == 0 else {
                close(opened)
                throw POSIXError(.EIO)
            }
            byteCount = size
        }
        fsLog.log("BackingStore opened \(path, privacy: .public) size=\(self.byteCount)")
    }

    deinit { close(fd) }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64, length: Int) throws -> Int {
        guard offset < byteCount else { return 0 }
        let clamped = min(Int(byteCount - offset), length)
        // `pread` is positional and thread-safe; execute outside statsLock so
        // concurrent reads run in parallel without serializing on counters.
        let n = pread(fd, buffer.baseAddress, clamped, off_t(offset))
        guard n >= 0 else { throw POSIXError(.EIO) }
        statsLock.lock()
        let firstRead = (readCount == 0)
        readCount += 1
        readBytes += UInt64(n)
        maxIOSize = max(maxIOSize, clamped)
        let snap = periodicLogLocked()
        statsLock.unlock()
        if firstRead { fsLog.log("FIRST READ off=\(offset) len=\(clamped)") }
        if let snap { fsLog.log("io: \(snap, privacy: .public)") }
        return n
    }

    private func writeRaw(_ data: Data, at offset: UInt64) throws -> Int {
        guard offset < byteCount else { throw POSIXError(.ENOSPC) }
        let clamped = min(Int(byteCount - offset), data.count)
        let n = data.withUnsafeBytes { raw in
            pwrite(fd, raw.baseAddress, clamped, off_t(offset))
        }
        guard n >= 0 else { throw POSIXError(.EIO) }
        statsLock.lock()
        let firstWrite = (writeCount == 0)
        writeCount += 1
        writeBytes += UInt64(n)
        maxIOSize = max(maxIOSize, clamped)
        let snap = periodicLogLocked()
        statsLock.unlock()
        if firstWrite { fsLog.log("FIRST WRITE off=\(offset) len=\(clamped)") }
        if let snap { fsLog.log("io: \(snap, privacy: .public)") }
        return n
    }

    public func write(_ data: Data, at offset: UInt64) throws -> Int {
        syncWriteLock.lock(); defer { syncWriteLock.unlock() }
        return try writeRaw(data, at: offset)
    }

    public func flush() throws {
        statsLock.lock()
        flushCount += 1
        statsLock.unlock()
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw POSIXError(.EIO) }
    }

    private static let asyncQueue = DispatchQueue(
        label: "io.wangan.xvolume.fsext.backingstore-async",
        qos: .userInitiated,
        attributes: .concurrent
    )
    public let asyncCoordinator = AsyncRangeOrderedCoordinator(
        maxInFlightRequests: 8,
        maxInFlightBytes: 16 * 1024 * 1024,
        maxBufferedBytes: 32 * 1024 * 1024,
        telemetry: IOTelemetryRecorder()
    )

    public func readAsync(
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let guardBox = LockedBufferReadReplyGuard(buffer: buffer, completion: completion)
        readAsyncData(at: offset, length: min(length, buffer.count)) { result in
            guardBox.complete(result)
        }
    }

    public func readAsyncData(
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        guard offset < byteCount, length > 0 else {
            once.complete(.success(Data()))
            return
        }
        let clamped = min(Int(byteCount - offset), length)
        let frontendReceivedNanos = DispatchTime.now().uptimeNanoseconds
        let bs = blockSize
        let startLBA = offset / bs
        let endByte = offset &+ UInt64(clamped)
        let endLBA = (endByte &+ bs &- 1) / bs
        let range = LBARange(startLBA: startLBA, blockCount: UInt32(max(1, endLBA &- startLBA)))
        asyncCoordinator.submit(
            range: range,
            isWriteLike: false,
            isFlush: false,
            inFlightBytes: clamped,
            bufferedBytes: 0,
            frontendReceivedNanos: frontendReceivedNanos,
            onCancel: { err in once.complete(.failure(err)) }
        ) { [weak self] _, _, _, finishSlot in
            guard !once.hasFired else {
                finishSlot()
                return
            }
            Self.asyncQueue.async { [weak self] in
                guard !once.hasFired else {
                    finishSlot()
                    return
                }
                guard let self else {
                    finishSlot()
                    once.complete(.failure(POSIXError(.EIO)))
                    return
                }
                do {
                    let ptr = UnsafeMutableRawPointer.allocate(byteCount: clamped, alignment: 16)
                    let raw = UnsafeMutableRawBufferPointer(start: ptr, count: clamped)
                    let n: Int
                    do {
                        n = try self.read(into: raw, at: offset, length: clamped)
                    } catch {
                        ptr.deallocate()
                        throw error
                    }
                    let data: Data
                    if n > 0 {
                        data = Data(bytesNoCopy: ptr, count: n, deallocator: .custom { p, _ in
                            p.deallocate()
                        })
                    } else {
                        ptr.deallocate()
                        data = Data()
                    }
                    finishSlot()
                    once.complete(.success(data))
                } catch {
                    finishSlot()
                    once.complete(.failure(error))
                }
            }
        }
    }

    public func writeAsync(
        _ data: Data,
        at offset: UInt64,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        let frontendReceivedNanos = DispatchTime.now().uptimeNanoseconds
        let bs = blockSize
        let startLBA = offset / bs
        let endByte = offset &+ UInt64(data.count)
        let endLBA = (endByte &+ bs &- 1) / bs
        let range = LBARange(startLBA: startLBA, blockCount: UInt32(max(1, endLBA &- startLBA)))
        asyncCoordinator.submit(
            range: range,
            isWriteLike: true,
            isFlush: false,
            inFlightBytes: data.count,
            bufferedBytes: data.count,
            frontendReceivedNanos: frontendReceivedNanos,
            onCancel: { err in once.complete(.failure(err)) }
        ) { [weak self] _, _, _, finishSlot in
            Self.asyncQueue.async { [weak self] in
                guard let self else {
                    finishSlot()
                    once.complete(.failure(POSIXError(.EIO)))
                    return
                }
                do {
                    // Range ordering for overlapping writes is enforced by asyncCoordinator;
                    // non-overlapping writes issue `pwrite` concurrently without serializing.
                    let n = try self.writeRaw(data, at: offset)
                    finishSlot()
                    once.complete(.success(n))
                } catch {
                    finishSlot()
                    once.complete(.failure(error))
                }
            }
        }
    }

    public func flushAsync(
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void
    ) {
        let once = ReplyOnceGuard(completion)
        let frontendReceivedNanos = DispatchTime.now().uptimeNanoseconds
        asyncCoordinator.submit(
            range: nil,
            isWriteLike: false,
            isFlush: true,
            inFlightBytes: 0,
            bufferedBytes: 0,
            frontendReceivedNanos: frontendReceivedNanos,
            onCancel: { err in once.complete(.failure(err)) }
        ) { [weak self] _, _, _, finishSlot in
            Self.asyncQueue.async { [weak self] in
                guard let self else {
                    finishSlot()
                    once.complete(.failure(POSIXError(.EIO)))
                    return
                }
                do {
                    try self.flush()
                    finishSlot()
                    once.complete(.success(()))
                } catch {
                    finishSlot()
                    once.complete(.failure(error))
                }
            }
        }
    }

    public func shutdownAsync(reason: any Error) {
        asyncCoordinator.shutdown(reason: reason)
    }
}

// MARK: - Daemon-backed store (FSKit XPC path)

/// Per-thread daemon round-trip duration and synchronous cache-miss flag packed
/// into a single POSIX `pthread_key_t` word (bit 63 = `didFetchSync`, bits 0..62
/// = `nanos`). On cache hits the slot stays `nil`, so `reset()` skips writing
/// completely and reads cost a single `pthread_getspecific` with zero Obj-C
/// `threadDictionary` / `NSNumber` boxing or heap allocation.
private enum DaemonTimeOnThisThread {
    private static let didFetchBit: UInt64 = 1 << 63
    private static let nanosMask: UInt64 = ~didFetchBit
    private static let stateKey: pthread_key_t = {
        var k: pthread_key_t = 0
        let rc = pthread_key_create(&k, nil)
        precondition(rc == 0, "pthread_key_create(stateKey) failed: \(rc)")
        return k
    }()

    @inline(__always)
    static func reset() {
        if pthread_getspecific(stateKey) != nil {
            pthread_setspecific(stateKey, nil)
        }
    }

    @inline(__always)
    static func add(_ nanos: UInt64) {
        guard nanos != 0 else { return }
        let raw = UInt64(UInt(bitPattern: pthread_getspecific(stateKey)))
        let flag = raw & didFetchBit
        let cur = raw & nanosMask
        let next = min(nanosMask, cur &+ nanos)
        let packed = flag | next
        pthread_setspecific(stateKey, UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: packed)))
    }

    @inline(__always)
    static func markFetchSync() {
        let raw = UInt64(UInt(bitPattern: pthread_getspecific(stateKey)))
        let packed = raw | didFetchBit
        pthread_setspecific(stateKey, UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: packed)))
    }

    @inline(__always)
    static var didFetchSync: Bool {
        (UInt64(UInt(bitPattern: pthread_getspecific(stateKey))) & didFetchBit) != 0
    }

    @inline(__always)
    static var value: UInt64 {
        UInt64(UInt(bitPattern: pthread_getspecific(stateKey))) & nanosMask
    }

    @inline(__always)
    static func snapshot() -> (nanos: UInt64, didFetchSync: Bool) {
        let raw = UInt64(UInt(bitPattern: pthread_getspecific(stateKey)))
        return (raw & nanosMask, (raw & didFetchBit) != 0)
    }
}

/// Carries a value across a queue hop the surrounding code already makes
/// safe but the compiler cannot prove — the same idiom as XPCService's.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
}

/// Synchronous bounded, LBA-range-ordered gate for `DaemonStore` when running
/// under `.boundedRangeOrdered` scheduler policy. Allows non-overlapping aligned
/// writes to execute concurrently up to `maxInFlightCommands` and `maxInFlightBytes`
/// while serializing overlapping writes/RMWs and enforcing strict Flush barriers.
final class RangeOrderedSyncGate: @unchecked Sendable {
    struct Entry {
        let id: UInt64
        let range: LBARange?
        let isWriteLike: Bool
        let isFlush: Bool
        let byteCost: Int
        var experiencedBackpressure: Bool = false
        var experiencedRangeConflict: Bool = false
    }

    private let cond = NSCondition()
    private let maxInFlightWriteCommands: Int
    private let maxInFlightReadCommands: Int
    private let maxTotalInFlightCommands: Int
    private let maxInFlightBytes: Int
    private let telemetry: IOTelemetryRecorder
    private var nextID: UInt64 = 1
    private var queue: [Entry] = []
    private var active: [UInt64: Entry] = [:]
    private var inFlightCommands: Int = 0
    private var inFlightWriteCommands: Int = 0
    private var inFlightReadCommands: Int = 0
    private var inFlightBytes: Int = 0

    init(
        maxInFlightCommands: Int,
        maxInFlightReadCommands: Int? = nil,
        maxInFlightBytes: Int,
        telemetry: IOTelemetryRecorder
    ) {
        let writeCap = max(1, maxInFlightCommands)
        let readCap = max(1, maxInFlightReadCommands ?? max(8, writeCap))
        let isDecoupled = (maxInFlightReadCommands != nil) || (readCap != writeCap)
        self.maxInFlightWriteCommands = writeCap
        self.maxInFlightReadCommands = readCap
        self.maxTotalInFlightCommands = isDecoupled ? (readCap + writeCap) : max(readCap, writeCap)
        self.maxInFlightBytes = max(4096, maxInFlightBytes)
        self.telemetry = telemetry
    }

    private func conflicts(_ a: Entry, with b: Entry) -> Bool {
        if a.isFlush { return b.isWriteLike || b.isFlush }
        if b.isFlush { return a.isWriteLike || a.isFlush }
        guard let ra = a.range, let rb = b.range, ra.overlaps(rb) else { return false }
        return a.isWriteLike || b.isWriteLike
    }

    private func canAdmitLocked(index: Int) -> (admit: Bool, conflict: Bool, backpressure: Bool) {
        let candidate = queue[index]
        for i in 0..<index {
            if conflicts(candidate, with: queue[i]) {
                return (false, true, false)
            }
        }
        for act in active.values {
            if conflicts(candidate, with: act) {
                return (false, true, false)
            }
        }
        if inFlightCommands >= maxTotalInFlightCommands {
            return (false, false, true)
        }
        if candidate.isWriteLike {
            if inFlightWriteCommands >= maxInFlightWriteCommands {
                return (false, false, true)
            }
        } else if !candidate.isFlush {
            if inFlightReadCommands >= maxInFlightReadCommands {
                return (false, false, true)
            }
        }
        let hasByteBudget = (inFlightCommands == 0 || (inFlightBytes + candidate.byteCost) <= maxInFlightBytes)
        if !hasByteBudget {
            return (false, false, true)
        }
        return (true, false, false)
    }

    func enter(range: LBARange?, isWriteLike: Bool, isFlush: Bool, byteCost: Int) -> UInt64 {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        cond.lock()
        defer { cond.unlock() }
        let id = nextID
        nextID &+= 1
        queue.append(Entry(id: id, range: range, isWriteLike: isWriteLike, isFlush: isFlush, byteCost: byteCost))
        while true {
            guard let idx = queue.firstIndex(where: { $0.id == id }) else { break }
            let check = canAdmitLocked(index: idx)
            if check.admit {
                let admitted = queue.remove(at: idx)
                active[id] = admitted
                inFlightCommands += 1
                if admitted.isWriteLike {
                    inFlightWriteCommands += 1
                } else if !admitted.isFlush {
                    inFlightReadCommands += 1
                }
                inFlightBytes += admitted.byteCost
                let waited = DispatchTime.now().uptimeNanoseconds &- startNanos
                telemetry.recordSchedulerWait(
                    nanoseconds: waited,
                    backpressure: admitted.experiencedBackpressure,
                    rangeConflict: admitted.experiencedRangeConflict
                )
                telemetry.enterInFlight(commands: 1, bytes: admitted.byteCost)
                return id
            }
            if check.conflict { queue[idx].experiencedRangeConflict = true }
            if check.backpressure { queue[idx].experiencedBackpressure = true }
            cond.wait()
        }
        return id
    }

    func leave(id: UInt64) {
        cond.lock()
        if let removed = active.removeValue(forKey: id) {
            inFlightCommands = max(0, inFlightCommands - 1)
            if removed.isWriteLike {
                inFlightWriteCommands = max(0, inFlightWriteCommands - 1)
            } else if !removed.isFlush {
                inFlightReadCommands = max(0, inFlightReadCommands - 1)
            }
            inFlightBytes = max(0, inFlightBytes - removed.byteCost)
            telemetry.leaveInFlight(commands: 1, bytes: removed.byteCost)
        }
        cond.broadcast()
        cond.unlock()
    }
}

/// Non-blocking, callback-driven range-ordered admission coordinator for
/// asynchronous FSKit / `LUNStore` operations.
///
/// Simultaneously bounds:
/// 1. `maxInFlightRequests` (concurrent active requests)
/// 2. `maxInFlightBytes` (concurrent active transfer bytes)
/// 3. `maxBufferedBytes` (total active + queued buffer memory)
///
/// Preserves entry-order (`entrySequence`) serialization for overlapping writes,
/// partial-block RMWs, and conflicting reads/writes, and enforces strict Flush
/// barriers without blocking calling threads on a semaphore or condition variable.
public final class AsyncRangeOrderedCoordinator: @unchecked Sendable {
    public typealias StartCallback = @Sendable (
        _ requestID: UInt64,
        _ entrySequence: UInt64,
        _ admittedAtNanos: UInt64,
        _ finishSlot: @escaping @Sendable () -> Void
    ) -> Void

    struct QueuedEntry {
        let requestID: UInt64
        let entrySequence: UInt64
        let range: LBARange?
        let isWriteLike: Bool
        let isFlush: Bool
        let inFlightBytes: Int
        let bufferedBytes: Int
        let frontendReceivedNanos: UInt64
        var experiencedBackpressure: Bool = false
        var experiencedRangeConflict: Bool = false
        let onCancel: @Sendable (any Error) -> Void
        let start: StartCallback
    }

    struct ActiveEntry {
        let requestID: UInt64
        let entrySequence: UInt64
        let range: LBARange?
        let isWriteLike: Bool
        let isFlush: Bool
        let inFlightBytes: Int
        var bufferedBytes: Int
        let onCancel: (@Sendable (any Error) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock()
    public let maxInFlightRequests: Int
    public let maxInFlightWriteRequests: Int
    public let maxInFlightReadRequests: Int
    public let maxTotalInFlightRequests: Int
    public let maxInFlightBytes: Int
    public let maxInFlightWriteBytes: Int
    public let maxBufferedBytes: Int
    private let telemetry: IOTelemetryRecorder

    private var nextRequestID: UInt64 = 1
    private var nextEntrySequence: UInt64 = 1
    private var queue: [QueuedEntry] = []
    private var queueHead: Int = 0
    /// Packed active entries for zero-hash O(1) QD=1..16 admission/completion
    /// and cache-dense conflict scans; `activeIndexBySeq` activates lazily only
    /// when concurrency exceeds 16.
    private var activeEntries: ContiguousArray<ActiveEntry> = []
    private var activeIndexBySeq: [UInt64: Int] = [:]
    private var inFlightRequests: Int = 0
    private var inFlightWriteRequests: Int = 0
    private var inFlightReadRequests: Int = 0
    private var inFlightFlushRequests: Int = 0
    private var inFlightBytesCount: Int = 0
    private var inFlightWriteBytesCount: Int = 0
    private var activeBufferedBytesCount: Int = 0
    private var bufferedBytesCount: Int = 0
    private var peakBufferedBytesCount: Int = 0
    private var writeDrainWaiters: [DispatchSemaphore] = []
    private var isShutDown: Bool = false
    private let shutDownFlag = Atomic<Bool>(false)

    public init(
        maxInFlightRequests: Int = 8,
        maxInFlightReadRequests: Int? = nil,
        maxInFlightBytes: Int = 16 * 1024 * 1024,
        maxInFlightWriteBytes: Int? = nil,
        maxBufferedBytes: Int = 32 * 1024 * 1024,
        telemetry: IOTelemetryRecorder
    ) {
        let writeCap = max(1, maxInFlightRequests)
        let readCap = max(1, maxInFlightReadRequests ?? max(8, writeCap))
        let isDecoupled = (maxInFlightReadRequests != nil) || (readCap != writeCap)
        self.maxInFlightRequests = writeCap
        self.maxInFlightWriteRequests = writeCap
        self.maxInFlightReadRequests = readCap
        self.maxTotalInFlightRequests = isDecoupled ? (readCap + writeCap) : max(readCap, writeCap)
        let clampedInFlightBytes = max(4096, maxInFlightBytes)
        self.maxInFlightBytes = clampedInFlightBytes
        if let maxInFlightWriteBytes {
            self.maxInFlightWriteBytes = max(4096, min(clampedInFlightBytes, maxInFlightWriteBytes))
        } else {
            self.maxInFlightWriteBytes = clampedInFlightBytes
        }
        self.maxBufferedBytes = max(clampedInFlightBytes, maxBufferedBytes)
        self.telemetry = telemetry
        self.activeEntries.reserveCapacity(min(64, maxTotalInFlightRequests))
    }

    public var currentInFlightRequests: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlightRequests
    }

    public var currentInFlightBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlightBytesCount
    }

    public var currentInFlightWriteBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlightWriteBytesCount
    }

    public var currentBufferedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return bufferedBytesCount
    }

    public var peakBufferedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return peakBufferedBytesCount
    }

    public var queuedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return queue.count - queueHead
    }

    @inline(__always)
    private func insertActiveLocked(_ entry: ActiveEntry) {
        let idx = activeEntries.count
        activeEntries.append(entry)
        if !activeIndexBySeq.isEmpty {
            activeIndexBySeq[entry.entrySequence] = idx
        } else if activeEntries.count > 16 {
            activeIndexBySeq.reserveCapacity(activeEntries.count * 2)
            for i in 0 ..< activeEntries.count {
                activeIndexBySeq[activeEntries[i].entrySequence] = i
            }
        }
    }

    @inline(__always)
    private func findActiveIndexLocked(_ seq: UInt64) -> Int? {
        let n = activeEntries.count
        guard n > 0 else { return nil }
        if activeEntries[n - 1].entrySequence == seq { return n - 1 }
        if activeEntries[0].entrySequence == seq { return 0 }
        if !activeIndexBySeq.isEmpty {
            return activeIndexBySeq[seq]
        }
        if n > 2 {
            for i in 1 ..< (n - 1) where activeEntries[i].entrySequence == seq {
                return i
            }
        }
        return nil
    }

    @inline(__always)
    private func removeActiveLocked(_ seq: UInt64) -> ActiveEntry? {
        guard let idx = findActiveIndexLocked(seq) else { return nil }
        let lastIdx = activeEntries.count - 1
        let removed = activeEntries[idx]
        if idx == lastIdx {
            activeEntries.removeLast()
            if !activeIndexBySeq.isEmpty {
                activeIndexBySeq.removeValue(forKey: seq)
            }
        } else {
            let moved = activeEntries.removeLast()
            activeEntries[idx] = moved
            if !activeIndexBySeq.isEmpty {
                activeIndexBySeq.removeValue(forKey: seq)
                activeIndexBySeq[moved.entrySequence] = idx
            }
        }
        if activeEntries.isEmpty && !activeIndexBySeq.isEmpty {
            activeIndexBySeq.removeAll(keepingCapacity: true)
        }
        return removed
    }

    @inline(__always)
    private func compactQueueIfNeededLocked() {
        if queueHead >= queue.count {
            queue.removeAll(keepingCapacity: true)
            queueHead = 0
        } else if queueHead >= 32 && queueHead * 2 >= queue.count {
            queue.removeFirst(queueHead)
            queueHead = 0
        }
    }

    @inline(__always)
    private func hasQueuedWritesLocked() -> Bool {
        guard queueHead < queue.count else { return false }
        for i in queueHead ..< queue.count where queue[i].isWriteLike {
            return true
        }
        return false
    }

    @inline(__always)
    private func takeSignallableWriteWaitersLocked() -> [DispatchSemaphore]? {
        guard !writeDrainWaiters.isEmpty else { return nil }
        guard isShutDown || (inFlightWriteRequests == 0 && !hasQueuedWritesLocked()) else { return nil }
        let waiters = writeDrainWaiters
        writeDrainWaiters.removeAll(keepingCapacity: true)
        return waiters
    }

    private func conflicts(_ aRange: LBARange?, _ aWrite: Bool, _ aFlush: Bool,
                           with bRange: LBARange?, _ bWrite: Bool, _ bFlush: Bool) -> Bool {
        if aFlush { return bWrite || bFlush }
        if bFlush { return aWrite || aFlush }
        guard let ra = aRange, let rb = bRange, ra.overlaps(rb) else { return false }
        return aWrite || bWrite
    }

    private func conflictsWithActiveLocked(range: LBARange?, isWriteLike: Bool, isFlush: Bool) -> Bool {
        if activeEntries.isEmpty { return false }
        if !isWriteLike && !isFlush {
            // Reads never conflict with other reads or flushes — O(1) bypass when no writes active.
            guard inFlightWriteRequests > 0, let ra = range else { return false }
            for act in activeEntries where act.isWriteLike {
                if let rb = act.range, ra.overlaps(rb) { return true }
            }
            return false
        }
        if isFlush {
            return inFlightWriteRequests > 0 || inFlightFlushRequests > 0
        }
        if inFlightFlushRequests > 0 { return true }
        guard let ra = range else { return false }
        for act in activeEntries {
            if let rb = act.range, ra.overlaps(rb) { return true }
        }
        return false
    }

    private func canAdmitCandidateLocked(
        range: LBARange?,
        isWriteLike: Bool,
        isFlush: Bool,
        inFlightBytes: Int,
        bufferedBytes: Int,
        priorQueueRange: Range<Int>
    ) -> (admit: Bool, conflict: Bool, backpressure: Bool) {
        if !priorQueueRange.isEmpty {
            for i in priorQueueRange {
                let earlier = queue[i]
                if conflicts(range, isWriteLike, isFlush,
                             with: earlier.range, earlier.isWriteLike, earlier.isFlush) {
                    return (false, true, false)
                }
            }
        }
        if conflictsWithActiveLocked(range: range, isWriteLike: isWriteLike, isFlush: isFlush) {
            return (false, true, false)
        }
        if inFlightRequests >= maxTotalInFlightRequests {
            return (false, false, true)
        }
        if isWriteLike {
            if inFlightWriteRequests >= maxInFlightWriteRequests {
                return (false, false, true)
            }
            if inFlightBytes > maxInFlightWriteBytes || (inFlightWriteBytesCount + inFlightBytes) > maxInFlightWriteBytes {
                return (false, false, true)
            }
        } else if !isFlush {
            if inFlightReadRequests >= maxInFlightReadRequests {
                return (false, false, true)
            }
        }
        if inFlightBytes > maxInFlightBytes || (inFlightBytesCount + inFlightBytes) > maxInFlightBytes {
            return (false, false, true)
        }
        if bufferedBytes > maxBufferedBytes || (activeBufferedBytesCount + bufferedBytes) > maxBufferedBytes {
            return (false, false, true)
        }
        return (true, false, false)
    }

    private func recordAdmittedLocked(
        requestID: UInt64,
        entrySequence: UInt64,
        range: LBARange?,
        isWriteLike: Bool,
        isFlush: Bool,
        inFlightBytes: Int,
        bufferedBytes: Int,
        frontendReceivedNanos: UInt64,
        experiencedBackpressure: Bool,
        experiencedRangeConflict: Bool,
        onCancel: (@Sendable (any Error) -> Void)?,
        recordWaitInsideLock: Bool = true
    ) -> (admittedNanos: UInt64, waitedNanos: UInt64) {
        let admittedNanos = DispatchTime.now().uptimeNanoseconds
        let waited = admittedNanos >= frontendReceivedNanos
            ? admittedNanos &- frontendReceivedNanos
            : 0
        if recordWaitInsideLock {
            telemetry.recordSchedulerWait(
                nanoseconds: waited,
                backpressure: experiencedBackpressure,
                rangeConflict: experiencedRangeConflict
            )
        }
        telemetry.enterInFlight(commands: 1, bytes: inFlightBytes)
        insertActiveLocked(ActiveEntry(
            requestID: requestID,
            entrySequence: entrySequence,
            range: range,
            isWriteLike: isWriteLike,
            isFlush: isFlush,
            inFlightBytes: inFlightBytes,
            bufferedBytes: bufferedBytes,
            onCancel: onCancel
        ))
        inFlightRequests += 1
        if isWriteLike {
            inFlightWriteRequests += 1
            inFlightWriteBytesCount += inFlightBytes
        } else if isFlush {
            inFlightFlushRequests += 1
        } else {
            inFlightReadRequests += 1
        }
        inFlightBytesCount += inFlightBytes
        activeBufferedBytesCount += bufferedBytes
        return (admittedNanos, waited)
    }

    @discardableResult
    public func submit(
        range: LBARange?,
        isWriteLike: Bool,
        isFlush: Bool,
        inFlightBytes: Int,
        bufferedBytes: Int,
        frontendReceivedNanos: UInt64,
        onCancel: @escaping @Sendable (any Error) -> Void,
        start: @escaping StartCallback
    ) -> UInt64? {
        lock.lock()
        if isShutDown {
            lock.unlock()
            onCancel(POSIXError(.ECANCELED))
            return nil
        }
        if bufferedBytes > maxBufferedBytes || (bufferedBytes > 0 && (bufferedBytesCount + bufferedBytes) > maxBufferedBytes) {
            let requested = max(bufferedBytes, bufferedBytesCount + bufferedBytes)
            let limit = maxBufferedBytes
            lock.unlock()
            telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
            onCancel(IOSchedulerError.bufferBudgetExceeded(requested: requested, limit: limit))
            return nil
        }
        let effectiveInFlightLimit = isWriteLike ? maxInFlightWriteBytes : maxInFlightBytes
        if inFlightBytes > effectiveInFlightLimit {
            lock.unlock()
            telemetry.recordSchedulerWait(nanoseconds: 0, backpressure: true, rangeConflict: false)
            onCancel(IOSchedulerError.bufferBudgetExceeded(requested: inFlightBytes, limit: effectiveInFlightLimit))
            return nil
        }
        let reqID = nextRequestID
        nextRequestID &+= 1
        let entrySeq = nextEntrySequence
        nextEntrySequence &+= 1
        bufferedBytesCount += bufferedBytes
        if bufferedBytesCount > peakBufferedBytesCount {
            peakBufferedBytesCount = bufferedBytesCount
        }
        // Uncontended fast path: when queue is empty and the candidate can be
        // admitted immediately, bypass queueing and `ready` array allocation.
        if queueHead >= queue.count {
            let check = canAdmitCandidateLocked(
                range: range,
                isWriteLike: isWriteLike,
                isFlush: isFlush,
                inFlightBytes: inFlightBytes,
                bufferedBytes: bufferedBytes,
                priorQueueRange: 0..<0
            )
            if check.admit {
                let (admittedNanos, waitedNanos) = recordAdmittedLocked(
                    requestID: reqID,
                    entrySequence: entrySeq,
                    range: range,
                    isWriteLike: isWriteLike,
                    isFlush: isFlush,
                    inFlightBytes: inFlightBytes,
                    bufferedBytes: bufferedBytes,
                    frontendReceivedNanos: frontendReceivedNanos,
                    experiencedBackpressure: false,
                    experiencedRangeConflict: false,
                    onCancel: onCancel,
                    recordWaitInsideLock: false
                )
                lock.unlock()
                telemetry.recordSchedulerWait(
                    nanoseconds: waitedNanos,
                    backpressure: false,
                    rangeConflict: false
                )
                guard !shutDownFlag.load(ordering: .acquiring) else { return entrySeq }
                // `completeSlot` removes by unique monotonic `entrySeq` under lock,
                // guaranteeing exact-once idempotence without allocating a per-op lock box.
                start(reqID, entrySeq, admittedNanos) { [weak self] in
                    self?.completeSlot(entrySequence: entrySeq)
                }
                return entrySeq
            }
            var queuedEntry = QueuedEntry(
                requestID: reqID,
                entrySequence: entrySeq,
                range: range,
                isWriteLike: isWriteLike,
                isFlush: isFlush,
                inFlightBytes: inFlightBytes,
                bufferedBytes: bufferedBytes,
                frontendReceivedNanos: frontendReceivedNanos,
                onCancel: onCancel,
                start: start
            )
            queuedEntry.experiencedRangeConflict = check.conflict
            queuedEntry.experiencedBackpressure = check.backpressure
            queue.append(queuedEntry)
            lock.unlock()
            return entrySeq
        }

        queue.append(QueuedEntry(
            requestID: reqID,
            entrySequence: entrySeq,
            range: range,
            isWriteLike: isWriteLike,
            isFlush: isFlush,
            inFlightBytes: inFlightBytes,
            bufferedBytes: bufferedBytes,
            frontendReceivedNanos: frontendReceivedNanos,
            onCancel: onCancel,
            start: start
        ))
        let toStart = drainLocked()
        lock.unlock()

        startAdmittedEntries(toStart)
        return entrySeq
    }

    private func startAdmittedEntries(_ toStart: [(QueuedEntry, UInt64)]) {
        for (entry, admittedNanos) in toStart {
            guard !shutDownFlag.load(ordering: .acquiring) else { return }
            let entrySeq = entry.entrySequence
            entry.start(entry.requestID, entrySeq, admittedNanos) { [weak self] in
                self?.completeSlot(entrySequence: entrySeq)
            }
        }
    }

    /// Cancels a specific still-queued entry by sequence number (e.g., when a
    /// flush queue-wait timeout expires behind a wedged in-flight write).
    /// `makeReason` is invoked ONLY if the entry was actually still queued and
    /// removed (never if already admitted or cancelled).
    @discardableResult
    public func cancelQueued(entrySequence: UInt64, makeReason: () -> any Error) -> Bool {
        lock.lock()
        var foundIdx: Int? = nil
        if queueHead < queue.count {
            for i in queueHead ..< queue.count where queue[i].entrySequence == entrySequence {
                foundIdx = i
                break
            }
        }
        guard let idx = foundIdx else {
            lock.unlock()
            return false
        }
        let removed: QueuedEntry
        if idx == queueHead {
            removed = queue[queueHead]
            queueHead += 1
            compactQueueIfNeededLocked()
        } else {
            removed = queue.remove(at: idx)
        }
        bufferedBytesCount = max(0, bufferedBytesCount - removed.bufferedBytes)
        let toStart = drainLocked()
        let waiters = takeSignallableWriteWaitersLocked()
        lock.unlock()

        if let waiters {
            for sem in waiters { sem.signal() }
        }
        removed.onCancel(makeReason())
        startAdmittedEntries(toStart)
        return true
    }

    @discardableResult
    public func cancelQueued(entrySequence: UInt64, reason: any Error) -> Bool {
        cancelQueued(entrySequence: entrySequence, makeReason: { reason })
    }

    /// Zero-allocation scoped synchronous admission for `DaemonStore.read`, `write`,
    /// and `flush`: admits on the uncontended fast path without allocating a
    /// completion closure, `OSAllocatedUnfairLock<Bool>` box, or `DispatchSemaphore`,
    /// falling back to `enterSync` only when queued behind conflicting/saturated work.
    func withSyncSlot<R>(
        range: LBARange?,
        isWriteLike: Bool,
        isFlush: Bool,
        inFlightBytes: Int,
        timeout: TimeInterval? = nil,
        _ body: () throws -> R
    ) throws -> R {
        let effectiveLimit = isWriteLike ? maxInFlightWriteBytes : maxInFlightBytes
        let clampedBytes = min(max(0, inFlightBytes), effectiveLimit)
        let frontendReceived = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        if isShutDown {
            lock.unlock()
            throw POSIXError(.ECANCELED)
        }
        if queueHead >= queue.count {
            let check = canAdmitCandidateLocked(
                range: range,
                isWriteLike: isWriteLike,
                isFlush: isFlush,
                inFlightBytes: clampedBytes,
                bufferedBytes: 0,
                priorQueueRange: 0..<0
            )
            if check.admit {
                let reqID = nextRequestID
                nextRequestID &+= 1
                let entrySeq = nextEntrySequence
                nextEntrySequence &+= 1
                let (_, waitedNanos) = recordAdmittedLocked(
                    requestID: reqID,
                    entrySequence: entrySeq,
                    range: range,
                    isWriteLike: isWriteLike,
                    isFlush: isFlush,
                    inFlightBytes: clampedBytes,
                    bufferedBytes: 0,
                    frontendReceivedNanos: frontendReceived,
                    experiencedBackpressure: false,
                    experiencedRangeConflict: false,
                    onCancel: nil,
                    recordWaitInsideLock: false
                )
                lock.unlock()
                telemetry.recordSchedulerWait(
                    nanoseconds: waitedNanos,
                    backpressure: false,
                    rangeConflict: false
                )
                defer { completeSlot(entrySequence: entrySeq) }
                return try body()
            }
        }
        lock.unlock()

        let finishSlot = try enterSync(
            range: range,
            isWriteLike: isWriteLike,
            isFlush: isFlush,
            inFlightBytes: inFlightBytes,
            timeout: timeout
        )
        defer { finishSlot() }
        return try body()
    }

    /// Blocking admission on this same coordinator so synchronous `read`,
    /// `write`, and `flush` participate in the exact same FIFO range-ordering
    /// and flush-barrier queue as `readAsync`, `writeAsync`, and `flushAsync`.
    public func enterSync(
        range: LBARange?,
        isWriteLike: Bool,
        isFlush: Bool,
        inFlightBytes: Int,
        timeout: TimeInterval? = nil
    ) throws -> (@Sendable () -> Void) {
        let effectiveLimit = isWriteLike ? maxInFlightWriteBytes : maxInFlightBytes
        let clampedBytes = min(max(0, inFlightBytes), effectiveLimit)
        let frontendReceived = DispatchTime.now().uptimeNanoseconds

        // Fast path: uncontended immediate admission without allocating a
        // DispatchSemaphore, SyncAdmitState lock, or QueuedEntry.
        lock.lock()
        if isShutDown {
            lock.unlock()
            throw POSIXError(.ECANCELED)
        }
        if queueHead >= queue.count {
            let check = canAdmitCandidateLocked(
                range: range,
                isWriteLike: isWriteLike,
                isFlush: isFlush,
                inFlightBytes: clampedBytes,
                bufferedBytes: 0,
                priorQueueRange: 0..<0
            )
            if check.admit {
                let reqID = nextRequestID
                nextRequestID &+= 1
                let entrySeq = nextEntrySequence
                nextEntrySequence &+= 1
                let (_, waitedNanos) = recordAdmittedLocked(
                    requestID: reqID,
                    entrySequence: entrySeq,
                    range: range,
                    isWriteLike: isWriteLike,
                    isFlush: isFlush,
                    inFlightBytes: clampedBytes,
                    bufferedBytes: 0,
                    frontendReceivedNanos: frontendReceived,
                    experiencedBackpressure: false,
                    experiencedRangeConflict: false,
                    onCancel: nil,
                    recordWaitInsideLock: false
                )
                lock.unlock()
                telemetry.recordSchedulerWait(
                    nanoseconds: waitedNanos,
                    backpressure: false,
                    rangeConflict: false
                )
                return { [weak self] in
                    self?.completeSlot(entrySequence: entrySeq)
                }
            }
        }
        lock.unlock()

        let sem = DispatchSemaphore(value: 0)
        struct SyncAdmitState {
            var finish: (@Sendable () -> Void)?
            var error: (any Error)?
            var settled = false
        }
        let state = OSAllocatedUnfairLock(initialState: SyncAdmitState())
        let seq = submit(
            range: range,
            isWriteLike: isWriteLike,
            isFlush: isFlush,
            inFlightBytes: clampedBytes,
            bufferedBytes: 0,
            frontendReceivedNanos: frontendReceived,
            onCancel: { err in
                let shouldSignal = state.withLock { s -> Bool in
                    guard !s.settled else { return false }
                    s.settled = true
                    s.error = err
                    return true
                }
                if shouldSignal { sem.signal() }
            }
        ) { _, _, _, finishSlot in
            let shouldSignal = state.withLock { s -> Bool in
                guard !s.settled else { return false }
                s.settled = true
                s.finish = finishSlot
                return true
            }
            if shouldSignal {
                sem.signal()
            } else {
                finishSlot()
            }
        }
        if let timeout {
            if sem.wait(timeout: .now() + timeout) == .timedOut {
                if let seq, cancelQueued(entrySequence: seq, reason: POSIXError(.ETIMEDOUT)) {
                    throw POSIXError(.ETIMEDOUT)
                }
                // Entry was admitted or cancelled concurrently just as the timer elapsed.
                sem.wait()
            }
        } else {
            sem.wait()
        }
        let outcome = state.withLock { $0 }
        if let finish = outcome.finish {
            return finish
        }
        throw outcome.error ?? POSIXError(.ECANCELED)
    }

    private func drainLocked() -> [(QueuedEntry, UInt64)] {
        guard queueHead < queue.count else { return [] }
        var ready: [(QueuedEntry, UInt64)] = []
        var idx = queueHead
        while idx < queue.count {
            let candidate = queue[idx]
            let check = canAdmitCandidateLocked(
                range: candidate.range,
                isWriteLike: candidate.isWriteLike,
                isFlush: candidate.isFlush,
                inFlightBytes: candidate.inFlightBytes,
                bufferedBytes: candidate.bufferedBytes,
                priorQueueRange: queueHead ..< idx
            )
            if !check.admit {
                if check.conflict { queue[idx].experiencedRangeConflict = true }
                if check.backpressure { queue[idx].experiencedBackpressure = true }
                idx += 1
                continue
            }
            let admitted: QueuedEntry
            if idx == queueHead {
                admitted = queue[queueHead]
                queueHead += 1
                idx = queueHead
            } else {
                admitted = queue.remove(at: idx)
            }
            let (admittedNanos, _) = recordAdmittedLocked(
                requestID: admitted.requestID,
                entrySequence: admitted.entrySequence,
                range: admitted.range,
                isWriteLike: admitted.isWriteLike,
                isFlush: admitted.isFlush,
                inFlightBytes: admitted.inFlightBytes,
                bufferedBytes: admitted.bufferedBytes,
                frontendReceivedNanos: admitted.frontendReceivedNanos,
                experiencedBackpressure: admitted.experiencedBackpressure,
                experiencedRangeConflict: admitted.experiencedRangeConflict,
                onCancel: admitted.onCancel
            )
            ready.append((admitted, admittedNanos))
        }
        compactQueueIfNeededLocked()
        return ready
    }

    private func completeSlot(entrySequence: UInt64) {
        lock.lock()
        guard let removed = removeActiveLocked(entrySequence) else {
            lock.unlock()
            return
        }
        inFlightRequests = max(0, inFlightRequests - 1)
        if removed.isWriteLike {
            inFlightWriteRequests = max(0, inFlightWriteRequests - 1)
            inFlightWriteBytesCount = max(0, inFlightWriteBytesCount - removed.inFlightBytes)
        } else if removed.isFlush {
            inFlightFlushRequests = max(0, inFlightFlushRequests - 1)
        } else {
            inFlightReadRequests = max(0, inFlightReadRequests - 1)
        }
        inFlightBytesCount = max(0, inFlightBytesCount - removed.inFlightBytes)
        activeBufferedBytesCount = max(0, activeBufferedBytesCount - removed.bufferedBytes)
        bufferedBytesCount = max(0, bufferedBytesCount - removed.bufferedBytes)
        // Must leave telemetry in-flight accounting BEFORE admitting the next
        // queued entry (or releasing `lock` to another submitting thread) so
        // peak in-flight telemetry never transiently exceeds the configured cap.
        telemetry.leaveInFlight(commands: 1, bytes: removed.inFlightBytes)
        let toStart = drainLocked()
        let waiters = takeSignallableWriteWaitersLocked()
        lock.unlock()

        if let waiters {
            for sem in waiters { sem.signal() }
        }
        if !toStart.isEmpty {
            startAdmittedEntries(toStart)
        }
    }

    public func releaseActiveBufferedBytes(entrySequence: UInt64, bytes: Int) {
        guard bytes > 0 else { return }
        lock.lock()
        if let idx = findActiveIndexLocked(entrySequence) {
            let reduction = min(bytes, activeEntries[idx].bufferedBytes)
            activeEntries[idx].bufferedBytes -= reduction
            activeBufferedBytesCount = max(0, activeBufferedBytesCount - reduction)
            bufferedBytesCount = max(0, bufferedBytesCount - reduction)
        }
        let toStart = drainLocked()
        let waiters = takeSignallableWriteWaitersLocked()
        lock.unlock()

        if let waiters {
            for sem in waiters { sem.signal() }
        }
        if !toStart.isEmpty {
            startAdmittedEntries(toStart)
        }
    }

    /// Waits until all currently queued or active write-like operations in this
    /// coordinator have completed (used when a synchronous `flush()` is called).
    public func waitForAllWrites(timeout: TimeInterval) {
        let deadline = DispatchTime.now() + timeout
        while true {
            lock.lock()
            if isShutDown || (inFlightWriteRequests == 0 && !hasQueuedWritesLocked()) {
                lock.unlock()
                return
            }
            let sem = DispatchSemaphore(value: 0)
            writeDrainWaiters.append(sem)
            lock.unlock()
            if sem.wait(timeout: deadline) == .timedOut {
                lock.lock()
                if let idx = writeDrainWaiters.firstIndex(where: { $0 === sem }) {
                    writeDrainWaiters.remove(at: idx)
                }
                lock.unlock()
                return
            }
        }
    }

    /// Cancels all queued and active operations with `reason` so every caller
    /// receives its completion callback exactly once on teardown/unmount.
    public func shutdown(reason: any Error) {
        lock.lock()
        isShutDown = true
        shutDownFlag.store(true, ordering: .releasing)
        let cancelledQueued: [QueuedEntry] = queueHead < queue.count ? Array(queue[queueHead...]) : []
        queue.removeAll()
        queueHead = 0
        let cancelledActive = Array(activeEntries)
        activeEntries.removeAll(keepingCapacity: true)
        activeIndexBySeq.removeAll(keepingCapacity: true)
        inFlightRequests = 0
        inFlightWriteRequests = 0
        inFlightReadRequests = 0
        inFlightFlushRequests = 0
        inFlightBytesCount = 0
        inFlightWriteBytesCount = 0
        activeBufferedBytesCount = 0
        bufferedBytesCount = 0
        let waiters = writeDrainWaiters
        writeDrainWaiters.removeAll(keepingCapacity: true)
        lock.unlock()

        for act in cancelledActive {
            telemetry.leaveInFlight(commands: 1, bytes: act.inFlightBytes)
        }
        for sem in waiters {
            sem.signal()
        }
        for q in cancelledQueued {
            q.onCancel(reason)
        }
        for a in cancelledActive {
            a.onCancel?(reason)
        }
    }
}

/// Single GCD-backed deadline watchdog per `DaemonStore`.
///
/// Replaces per-call `DispatchWorkItem` + `DispatchQueue.asyncAfter` timers
/// with one shared `DispatchSourceTimer` on a dedicated libdispatch queue and
/// an O(1) generation-stamped slot slab (zero Dictionary hashing per call),
/// 0% idle CPU when empty, and completely independent of Swift Concurrency's
/// cooperative thread pool (safe under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`).
private final class DispatchDeadlineWatchdog: Sendable {
    private final class Core: @unchecked Sendable {
        struct Slot {
            var generation: UInt32
            var deadlineNanos: UInt64
            var onExpire: (@Sendable () -> Void)?
        }

        struct State {
            var closed = false
            var nextGeneration: UInt32 = 1
            var slots: ContiguousArray<Slot> = []
            var freeIndices: ContiguousArray<Int> = []
            var armedDeadlineNanos: UInt64? = nil
        }

        private let state: OSAllocatedUnfairLock<State>
        private let timerQueue: DispatchQueue
        private let callbackQueue: DispatchQueue
        private let timer: DispatchSourceTimer

        init(callbackQueue: DispatchQueue) {
            var initial = State()
            initial.slots.reserveCapacity(64)
            initial.freeIndices.reserveCapacity(64)
            self.state = OSAllocatedUnfairLock(initialState: initial)
            self.callbackQueue = callbackQueue
            self.timerQueue = DispatchQueue(
                label: "io.wangan.xvolume.fsext.deadline-watchdog",
                qos: .userInitiated
            )
            self.timer = DispatchSource.makeTimerSource(flags: [], queue: self.timerQueue)
            self.timer.schedule(deadline: .distantFuture)
            self.timer.setEventHandler { [weak self] in
                self?.handleTick()
            }
            self.timer.activate()
        }

        func register(timeoutNanos: UInt64, onExpire: @escaping @Sendable () -> Void) -> UInt64 {
            let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanos
            return state.withLock { s in
                guard !s.closed else { return 0 }
                let gen = s.nextGeneration
                s.nextGeneration &+= 1
                if s.nextGeneration == 0 { s.nextGeneration = 1 }
                let idx: Int
                if let reused = s.freeIndices.popLast() {
                    idx = reused
                    s.slots[idx] = Slot(generation: gen, deadlineNanos: deadline, onExpire: onExpire)
                } else {
                    idx = s.slots.count
                    s.slots.append(Slot(generation: gen, deadlineNanos: deadline, onExpire: onExpire))
                }
                if s.armedDeadlineNanos == nil || deadline < s.armedDeadlineNanos! {
                    s.armedDeadlineNanos = deadline
                    timer.schedule(
                        deadline: DispatchTime(uptimeNanoseconds: deadline),
                        repeating: .never,
                        leeway: .milliseconds(1)
                    )
                }
                return (UInt64(gen) << 32) | UInt64(UInt32(idx))
            }
        }

        func unregister(_ id: UInt64) {
            guard id != 0 else { return }
            let gen = UInt32(truncatingIfNeeded: id >> 32)
            let idx = Int(id & 0xFFFF_FFFF)
            state.withLock { s in
                guard idx < s.slots.count, s.slots[idx].generation == gen else { return }
                s.slots[idx].generation = 0
                s.slots[idx].onExpire = nil
                s.freeIndices.append(idx)
            }
        }

        func shutdown() {
            state.withLock { s in
                guard !s.closed else { return }
                s.closed = true
                s.slots.removeAll()
                s.freeIndices.removeAll()
                s.armedDeadlineNanos = nil
                timer.cancel()
            }
        }

        private func handleTick() {
            let now = DispatchTime.now().uptimeNanoseconds
            let expired: [@Sendable () -> Void] = state.withLock { s in
                guard !s.closed else { return [] }
                var callbacks: [@Sendable () -> Void] = []
                var earliest: UInt64? = nil
                for idx in 0 ..< s.slots.count {
                    guard s.slots[idx].generation != 0 else { continue }
                    let dl = s.slots[idx].deadlineNanos
                    if dl <= now {
                        if let cb = s.slots[idx].onExpire {
                            callbacks.append(cb)
                        }
                        s.slots[idx].generation = 0
                        s.slots[idx].onExpire = nil
                        s.freeIndices.append(idx)
                    } else if let cur = earliest {
                        if dl < cur { earliest = dl }
                    } else {
                        earliest = dl
                    }
                }
                if let next = earliest {
                    s.armedDeadlineNanos = next
                    timer.schedule(
                        deadline: DispatchTime(uptimeNanoseconds: next),
                        repeating: .never,
                        leeway: .milliseconds(1)
                    )
                } else {
                    s.armedDeadlineNanos = nil
                    timer.schedule(deadline: .distantFuture)
                }
                return callbacks
            }
            for cb in expired {
                callbackQueue.async(execute: cb)
            }
        }
    }

    private let core: Core

    init(callbackQueue: DispatchQueue) {
        self.core = Core(callbackQueue: callbackQueue)
    }

    deinit {
        core.shutdown()
    }

    func register(timeoutNanos: UInt64, onExpire: @escaping @Sendable () -> Void) -> UInt64 {
        core.register(timeoutNanos: timeoutNanos, onExpire: onExpire)
    }

    func unregister(_ id: UInt64) {
        core.unregister(id)
    }

    func shutdown() {
        core.shutdown()
    }
}

/// Forwards block I/O to `xvold` over XPC, which owns the live storage session.
/// Each call blocks on a semaphore with a timeout: a hung daemon must surface
/// as an I/O error, not an unkillable filesystem.
public final class DaemonStore: LUNStore, @unchecked Sendable {
    /// nil when a proxy was injected — see `init(daemon:session:blockSize:byteCount:)`.
    private let connection: NSXPCConnection?
    /// Set only by the testing initialiser; call sites go through `blockingValue` /
    /// `daemonForAsyncCall` using the least-privilege `XVolumeBackendIOProtocol`.
    private let injectedDaemon: XVolumeBackendIOProtocol?
    private let session: String
    private let lock = OSAllocatedUnfairLock()
    /// Serialises read-modify-write so two partial writes to the same block
    /// cannot interleave and lose one of the updates.
    private let ioLock = NSLock()
    public let byteCount: UInt64

    /// `BlockDeviceBackend` rejects unaligned requests, and FSKit hands us
    /// arbitrary byte ranges (DiskImages reads at 512-byte granularity against
    /// a 4Kn LUN), so every request is realigned here. The arithmetic lives in
    /// `BlockAligner` (XVolumeCore) so it is unit-testable without a live target.
    private let aligner: BlockAligner
    public let blockSize: UInt64
    private let blockShift: Int?

    /// Bottleneck telemetry recorder and active scheduler policy.
    public let telemetry: IOTelemetryRecorder
    public let schedulerPolicy: IOSchedulerPolicy
    private let isBoundedRangeOrdered: Bool
    /// Non-blocking range-ordered coordinator shared by BOTH synchronous and
    /// asynchronous FSKit / `LUNStore` operations so sync writes/flushes and
    /// `readAsync`/`writeAsync`/`flushAsync` always observe a single FIFO
    /// LBA-range and flush-barrier ordering.
    public let asyncCoordinator: AsyncRangeOrderedCoordinator
    private let callTimeout: TimeInterval
    private let callTimeoutNanos: UInt64
    private let flushQueueTimeout: TimeInterval
    private let flushQueueTimeoutNanos: UInt64
    /// Shared GCD-backed deadline watchdog replacing per-call `DispatchWorkItem` +
    /// `asyncAfter` timers on `rawReadAsync`, `rawWriteAsync`, `rawFlushAsync`,
    /// and `flushAsync` queue waits without touching Swift's cooperative pool.
    private let deadlineWatchdog = DispatchDeadlineWatchdog(callbackQueue: DaemonStore.asyncTimeoutQueue)
    private let currentConnectionGeneration = Atomic<UInt64>(1)
    private let injectedSupportsTracedRead: Bool
    private let injectedSupportsTracedWrite: Bool
    private let injectedSupportsTracedFlush: Bool

    private static let asyncTimeoutQueue = DispatchQueue(
        label: "io.wangan.xvolume.fsext.async-timeout",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let asyncReadQueue = DispatchQueue(
        label: "io.wangan.xvolume.fsext.async-reads",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public var connectionGeneration: UInt64 {
        currentConnectionGeneration.load(ordering: .acquiring)
    }

    @discardableResult
    public func advanceConnectionGeneration() -> UInt64 {
        let gen = currentConnectionGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        cache.invalidatePendingForNewGeneration()
        return gen
    }

    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var readBytes: UInt64 = 0
    private(set) var writeBytes: UInt64 = 0
    private(set) var flushCount = 0

    /// Most recent request size, for the summary line; cache and speculation
    /// accounting lives in `PrefetchChunkCache.Stats`.
    private(set) var lastRequestBytes = 0

    /// Reads inside `read(into:at:length:)` at once — what the volume above
    /// handed this store concurrently.
    let readsInFlight = InFlightGauge()
    /// Blocking daemon reads (misses and RMW edges) at once — what this store
    /// put on the XPC connection concurrently. Speculation is not counted: it
    /// is asynchronous and has its own depth controller.
    let fetchesInFlight = InFlightGauge()
    /// Writes inside `write(_:at:)` or `writeAsync(_:at:completion:)` at once.
    let writesInFlight = InFlightGauge()
    /// Daemon writes (`rawWrite` / `rawWriteAsync`) in flight on XPC at once.
    let daemonWritesInFlight = InFlightGauge()

    /// A write or flush at least this slow is logged with where its time went
    /// (waiting for `ioLock`, or in the daemon). A FreeBSD guest panicked when
    /// one of its disk commands took over 10 s on a DiskImages2 volume whose
    /// writes averaged 120-140 ms (docs/open-questions.md item 17); this is how
    /// the next one says where the time went.
    private let slowIONanos: UInt64
    private(set) var slowWrites = 0
    private(set) var longestWriteNanos: UInt64 = 0
    /// Reads at least `slowIONanos` long, timed in the store (chunk-cache wait
    /// plus daemon round trips) and at the FSKit handler (which adds any wait
    /// for a thread before the store sees the read).
    private(set) var slowReads = 0
    private(set) var slowServedReads = 0
    private(set) var longestReadNanos: UInt64 = 0
    private(set) var longestServedReadNanos: UInt64 = 0
    /// The longest single daemon read round trip, demand or speculative.
    private(set) var longestFetchNanos: UInt64 = 0

    /// Default seconds to wait for any single daemon call.
    ///
    /// Strictly greater than `SessionPolicy.taskTimeout` (30s) so backend task
    /// timeouts or clean recovery surface structured errors before the frontend
    /// XPC layer declares an unstructured timeout (`T_frontend > T_backend`).
    public static let defaultCallTimeout: TimeInterval = 40
    private static let timeout: TimeInterval = DaemonStore.defaultCallTimeout

    /// Default frontend write buffer ceiling (`64 MiB`), aligned with `DaemonCore`'s
    /// sequential-write `BlockStorageEngine` buffer envelope so `DiskImages2` / APFS
    /// `writes=async` bursts exceeding `32 MiB` queue cleanly in `asyncCoordinator`
    /// instead of returning `IOSchedulerError.bufferBudgetExceeded` (`EIO`).
    public static let defaultMaxBufferedBytes: Int = 64 * 1024 * 1024

    /// Default frontend async coordinator envelope when `schedulerPolicy == .standard`
    /// (always true in the sandboxed FSKit extension where `IOSchedulerPolicy.resolve()`
    /// sees neither host env vars nor global preferences):
    /// - `512` write slots (`512 x 64 KiB = 32 MiB`) + `32 MiB` active XPC write byte cap
    ///   lets constituent `64 KiB..1 MiB` writes cross XPC into `DaemonCore` / `IOScheduler`
    ///   without hitting a premature request-count ceiling, keeping `2 x 8 MiB` (`2,048` blocks)
    ///   FUA batches active on the wire plus `8 MiB` queued next-batch coalescing and `8 MiB`
    ///   XPC/actor transit headroom so steady-state `8 MiB` coalescing never under-fills.
    /// - `8` decoupled read slots + `8 MiB` dedicated read byte headroom (`40 MiB`
    ///   total active bytes minus `32 MiB` active write cap) prevents active write
    ///   bursts from starving concurrent `readAsync` calls on either request slots
    ///   or byte backpressure.
    public static let defaultStandardMaxInFlightWriteRequests: Int = 512
    public static let defaultStandardMaxInFlightReadRequests: Int = SequentialWriteProfile.defaultMaxInFlightReadCommands
    public static let defaultStandardMaxInFlightBytes: Int = 40 * 1024 * 1024
    public static let defaultStandardMaxInFlightWriteBytes: Int = 32 * 1024 * 1024

    /// Configured per-call XPC timeout on this store instance.
    public var configuredCallTimeout: TimeInterval { callTimeout }

    /// Consecutive unanswered daemon calls before the volume is declared dead.
    /// Three, not one: a single timeout can be a target pausing under load;
    /// three in a row with nothing between is a session not coming back.
    private static let timeoutsBeforeDead = 3

    /// Guards the two fields below across FSKit's arbitrary calling threads.
    /// Kept as an `NSLock` named `healthLock` for deterministic timeout-claim tests.
    private let healthLock = NSLock()
    private var consecutiveTimeouts = 0
    private var isDead = false
    /// Lock-free mirrors for zero-NSLock fast checks on `checkAlive()`, `hasFailed`,
    /// and steady-state `recordSuccess()`.
    private let isDeadAtomic = Atomic<Bool>(false)
    private let hasConsecutiveTimeouts = Atomic<Bool>(false)

    #if DEBUG
    private let debugTimeoutClaimObserver = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func setDebugTimeoutClaimObserver(_ observer: (@Sendable () -> Void)?) {
        debugTimeoutClaimObserver.withLock { $0 = observer }
    }

    private func notifyDebugTimeoutClaimed() {
        let observer = debugTimeoutClaimObserver.withLock { $0 }
        observer?()
    }
    #endif

    /// Whether this volume has given up. Latched: it never goes back.
    public var hasFailed: Bool {
        isDeadAtomic.load(ordering: .acquiring)
    }

    /// Speculative bytes allowed in flight once a stream earns that depth
    /// (`ReadaheadPolicy`). Through `hdiutil`, DiskImages reads `lun0.img` one
    /// request at a time (measured 2026-10-31, open-questions item 17), so
    /// readahead is the only source of link depth. This only seeds the first
    /// second of a mount; `ReadaheadDepthController` steers it afterwards on
    /// measured waste. See docs/queue-depth.md.
    private static let readaheadBytes = WorkloadProfile.mixed.readaheadBudgetBytes

    /// Ceiling on in-flight chunks (each an outstanding XPC call and a
    /// buffer). A resource rail, not a throughput tuning — it exists so a
    /// deeper `WorkloadProfile` rung cannot silently uncap depth.
    private static let readaheadMaxSlots = 32

    /// Consecutive bytes a run must cover before anything is speculated:
    /// a 256 KiB stream opens its window on the second read, while a guest's
    /// 16 KiB reads need sixteen in a row — a two-request trigger speculated
    /// between every pair of writes and wasted all of it.
    private static let readaheadMinStream = 256 * 1024

    /// The cache's unit of residence, and of fetch until the read-around
    /// controller measures that less would do: the single-command throughput
    /// sweet spot, and never smaller than a block (geometry allows up to 1 MiB).
    private static func chunkBytes(forBlockSize bs: Int) -> Int { max(256 << 10, bs) }

    /// The finest read-around unit: 4 KiB, or the block when that is larger
    /// — the least a miss can usefully fetch, and at most 64 to a chunk, so a
    /// chunk's bitmaps are one word. A 4 KiB random read used to fetch the
    /// whole 256 KiB chunk: 64x the traffic (issue #4).
    private static func sectorBytes(forBlockSize bs: Int) -> Int { max(4096, bs) }

    /// Resident cache ceiling. 16 MiB churned — chunks evicted before their
    /// neighbours were read back; 32 MiB is the next measured step.
    private static let maxCachedBytes = 32 << 20

    /// The whole read path: reads are served from aligned chunks, a miss
    /// fetches the covering span in one round trip and keeps it, so small
    /// neighbouring reads become memory copies. Set once in `init`; IUO only
    /// because the fetch closures need `self`.
    private var cache: PrefetchChunkCache!

    /// The local disk cache under `cache`, when this target has one and the
    /// disk had room for it at attach. Set once in `init`.
    private let diskTier: DiskChunkTier?
    private let ramCacheBytes: Int
    /// Why a configured tier could not be made at attach, for the summary.
    private let diskTierOff: String?

    /// Speculative fetches the disk tier can answer are read here, never on
    /// the caller's thread: speculation is issued from inside a read, and
    /// decrypting up to 32 chunks there would delay it.
    private static let diskReads = DispatchQueue(label: "io.wangan.xvolume.fsext.disk-reads",
                                                 qos: .userInitiated, attributes: .concurrent)

    /// The sandbox container's Caches. The tier's file is unlinked the moment
    /// it is opened, so nothing accumulates here.
    private static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("chunks", isDirectory: true)
    }

    /// A block-aligned read, served from the chunk cache.
    private func readAligned(offset: UInt64, length: Int, alreadyCheckedAlive: Bool = false) throws -> Data {
        if !alreadyCheckedAlive {
            try checkAlive()
        }
        do {
            let data = try cache.read(offset: offset, length: length)
            guard data.count == length else { throw POSIXError(.EIO) }
            return data
        } catch let error as PrefetchChunkCache.CacheError {
            switch error {
            case .unanswered:
                // A speculative read the daemon never answered. Not retried —
                // that would spend a second timeout on a session that just
                // failed one. Count it; the death latch does the rest.
                throw recordTimeout()
            case .shortRead:
                throw POSIXError(.EIO)
            }
        }
    }

    /// The death latch: without it, every I/O to a dead session costs a full
    /// 30 s timeout, reads as retryable, and is retried forever — an
    /// unkillable mount dragging down everything that touches the mount
    /// table. Timeouts are counted (success clears the count); at the limit
    /// the volume is dead and every later call fails *immediately*, which is
    /// what lets DiskImages/APFS reach a conclusion in seconds. Only
    /// unanswered calls count — a SCSI error is an answer, and a bad block
    /// must not condemn a healthy volume.
    @inline(__always)
    private func checkAlive() throws {
        if isDeadAtomic.load(ordering: .acquiring) {
            throw POSIXError(.EIO)
        }
    }

    /// An answer arrived, so whatever came before was not a pattern.
    @inline(__always)
    private func recordSuccess() {
        guard hasConsecutiveTimeouts.load(ordering: .acquiring) else { return }
        healthLock.lock()
        consecutiveTimeouts = 0
        hasConsecutiveTimeouts.store(false, ordering: .releasing)
        healthLock.unlock()
    }

    /// Count one unanswered call and return the error to throw: ETIMEDOUT
    /// while there is still hope, EIO once there is not. Returns rather than
    /// throws so the direct and readahead paths account identically.
    private func recordTimeout() -> any Error {
        healthLock.lock()
        consecutiveTimeouts += 1
        let count = consecutiveTimeouts
        hasConsecutiveTimeouts.store(true, ordering: .releasing)
        if count >= Self.timeoutsBeforeDead {
            isDead = true
            isDeadAtomic.store(true, ordering: .releasing)
        }
        let nowDead = isDead
        healthLock.unlock()
        if nowDead {
            fsLog.error("""
                volume declared dead after \(count, privacy: .public) unanswered \
                daemon calls; all further I/O fails immediately
                """)
            return POSIXError(.EIO)
        }
        return POSIXError(.ETIMEDOUT)
    }

    public var summary: String {
        // Cache stats first: `cache.stats` takes the cache's lock, so it must
        // not be fetched while holding `lock`.
        let s = cache.stats
        let d = diskTier?.stats
        lock.lock(); defer { lock.unlock() }
        let served = s.hits + s.misses
        let rate = served > 0 ? (s.hits * 100 / served) : 0
        // Averaged: the last request alone misrepresents the run.
        let avgRequest = readCount > 0 ? Int(readBytes / UInt64(readCount)) : 0
        // `unused` = speculative chunks never touched; `readAround` = bytes
        // fetched beyond what callers asked; `unit` = what a miss fetches
        // around its request now. hit% alone cannot indict the cache; these
        // can. `inflight` = most reads ever inside this store at once / most
        // blocking daemon reads at once (`InFlightGauge`).
        // Built in statements: one long `+` chain is past what the type
        // checker will solve in reasonable time.
        var line = "reads=\(readCount)/\(readBytes)B writes=\(writeCount)/\(writeBytes)B "
        line += "flushes=\(flushCount) avgReq=\(avgRequest)B lastReq=\(lastRequestBytes)B "
        line += "cache=\(rate)% (\(s.hits) hit, \(s.misses) miss, \(s.unanswered) unanswered) "
        line += "maxDepth=\(s.maxDepth) cap=\(s.currentCap) unit=\(s.readAroundUnit)B "
        line += "inflight=\(readsInFlight.peak)/\(fetchesInFlight.peak) "
        line += "writeInflight=\(writesInFlight.peak)/\(daemonWritesInFlight.peak) "
        line += "slowWrites=\(slowWrites) longestWrite=\(Self.ms(longestWriteNanos))ms "
        line += "slowReads=\(slowReads)/\(slowServedReads) "
        line += "longestRead=\(Self.ms(longestReadNanos))/\(Self.ms(longestServedReadNanos))ms "
        line += "longestFetch=\(Self.ms(longestFetchNanos))ms "
        line += "speculated=\(s.chunksSpeculated)/\(s.speculatedBytes)B "
        line += "unused=\(s.chunksSpeculated - s.speculatedUsed) "
        line += "settled=\(s.resolvedUsed)used/\(s.resolvedWasted)wasted "
        line += "readAround=\(s.readAroundBytes)B"
        if let d {
            line += " disk=\(d.hits)/\(d.lookups) diskSaved=\(d.savedBytes)B"
                  + " spilled=\(d.spilled) diskCorrupt=\(d.corrupt)"
            if let why = d.disabledReason { line += " diskOff=\(why)" }
        } else if let why = diskTierOff {
            line += " diskOff=\(why)"
        }
        return line
    }

    /// Connects to xvold, logs in, and learns the LUN geometry; throws so
    /// `loadResource` reports a real error instead of an empty volume.
    /// No `chapUser`: `mount(8)` needs no root, so anything this extension
    /// forwards is attacker-chosen — credentials stay the daemon's business.
    public convenience init(host: String, port: Int, target: String, lun: UInt64) throws {
        let xpc = NSXPCConnection(machServiceName: xVolumeDaemonServiceName, options: .privileged)
        try self.init(connection: xpc, host: host, port: port, target: target, lun: lun)
    }

    package convenience init(endpoint: NSXPCListenerEndpoint, host: String, port: Int, target: String, lun: UInt64) throws {
        let xpc = NSXPCConnection(listenerEndpoint: endpoint)
        try self.init(connection: xpc, host: host, port: port, target: target, lun: lun)
    }

    private convenience init(connection xpc: NSXPCConnection, host: String, port: Int, target: String, lun: UInt64) throws {
        xpc.remoteObjectInterface = NSXPCInterface(with: XVolumeBackendIOProtocol.self)
        xpc.resume()

        var initSucceeded = false
        var handle: String?
        defer {
            if !initSucceeded {
                if let handle {
                    _ = try? Self.blockingValue(connection: xpc, injectedDaemon: nil, timeout: 2) { proxy, done in
                        proxy.logout(session: handle) { _ in done(.success(())) }
                    }
                }
                xpc.invalidate()
            }
        }

        let loggedInHandle: String = try Self.blockingValue(connection: xpc, injectedDaemon: nil, timeout: DaemonStore.timeout) { proxy, done in
            proxy.login(host: host, port: NSNumber(value: port), targetIQN: target,
                        lun: NSNumber(value: lun)) { h, e in
                if let e {
                    done(.failure(e))
                } else if let h {
                    done(.success(h))
                } else {
                    done(.failure(POSIXError(.EIO)))
                }
            }
        }
        handle = loggedInHandle

        let (bs, count): (UInt64, UInt64) = try Self.blockingValue(connection: xpc, injectedDaemon: nil, timeout: DaemonStore.timeout) { proxy, done in
            proxy.capacity(session: loggedInHandle) { bs, bc, e in
                if let e {
                    done(.failure(e))
                } else {
                    done(.success((bs.uint64Value, bc.uint64Value)))
                }
            }
        }
        // Check before multiplying: `*` traps on overflow, and a trap
        // mid-`mount` wedges the mount rather than failing it. The daemon
        // validates geometry at the parse site; this stays because the trap
        // is one line from values arriving over XPC.
        guard bs > 0, count > 0 else { throw POSIXError(.EIO) }
        let (product, overflowed) = bs.multipliedReportingOverflow(by: count)
        guard !overflowed, product > 0 else { throw POSIXError(.EIO) }

        // Readahead budget: 0 unless the target record pins an explicit
        // `workloadProfile` override; otherwise depth is adaptive. Failure is
        // deliberately not fatal — a mount must not die for a tuning
        // parameter.
        let budgetReply: Int = (try? Self.blockingValue(connection: xpc, injectedDaemon: nil, timeout: 5) { proxy, done in
            proxy.readaheadBudget(session: loggedInHandle) { bytes, error in
                if error == nil {
                    done(.success(bytes.intValue))
                } else {
                    done(.success(0))
                }
            }
        }) ?? 0
        let pinned = budgetReply > 0
        let budgetBytes = pinned ? budgetReply : Self.readaheadBytes
        // Local disk cache: best effort. Anything short of a usable tier
        // mounts without one and says why. Asked only of a daemon that has the
        // method: one that lacks it drops this connection, and with it the
        // session just logged in (DaemonCapabilities).
        var tier: DiskChunkTier?
        var tierOff: String?
        let info = Self.daemonInfo(connection: xpc)
        var cacheBytes = 0
        if DaemonCapabilities.answersLocalCache(info) {
            cacheBytes = Self.localCacheSetting(connection: xpc, session: loggedInHandle)
        } else {
            let who = info.map { "\($0.version) (\($0.build))" } ?? "unknown"
            fsLog.log("local cache not asked: the background service \(who, privacy: .public) predates it")
        }
        if cacheBytes > 0 {
            switch DiskChunkTier.make(directory: Self.cacheDirectory, budgetBytes: cacheBytes,
                                      chunkBytes: Self.chunkBytes(forBlockSize: Int(bs))) {
            case .success(let made):
                tier = made
                fsLog.log("local cache \(made.capacityBytes >> 20) MiB of \(cacheBytes >> 20) MiB configured")
            case .failure(let why):
                tierOff = why.description
                fsLog.log("local cache off: \(why.description, privacy: .public)")
            }
        }
        initSucceeded = true
        self.init(connection: xpc, injectedDaemon: nil, session: loggedInHandle,
                  blockSize: bs, byteCount: product,
                  budgetBytes: budgetBytes, pinned: pinned,
                  ramCacheBytes: Self.maxCachedBytes, diskTier: tier, diskTierOff: tierOff)
    }

    /// Shared by both initialisers; the split lets tests inject a daemon and
    /// reach the RMW/cache/ioLock path without a privileged XPC connection.
    private init(connection: NSXPCConnection?, injectedDaemon: XVolumeBackendIOProtocol?,
                 session: String, blockSize bs: UInt64, byteCount: UInt64,
                 budgetBytes: Int, pinned: Bool,
                 ramCacheBytes: Int, diskTier: DiskChunkTier?, diskTierOff: String?,
                 slowIOThreshold: TimeInterval = 1,
                 schedulerPolicy: IOSchedulerPolicy? = nil,
                 telemetry: IOTelemetryRecorder = IOTelemetryRecorder(),
                 callTimeout: TimeInterval = DaemonStore.timeout,
                 flushQueueTimeout: TimeInterval? = nil,
                 maxBufferedBytes: Int = DaemonStore.defaultMaxBufferedBytes) {
        self.slowIONanos = UInt64(max(0, slowIOThreshold) * 1e9)
        let resolvedCallTimeout = max(0.05, callTimeout)
        let resolvedFlushQueueTimeout = max(0.05, flushQueueTimeout ?? max(resolvedCallTimeout, 5.0))
        self.callTimeout = resolvedCallTimeout
        self.callTimeoutNanos = UInt64(resolvedCallTimeout * 1_000_000_000)
        self.flushQueueTimeout = resolvedFlushQueueTimeout
        self.flushQueueTimeoutNanos = UInt64(resolvedFlushQueueTimeout * 1_000_000_000)
        self.connection = connection
        self.injectedDaemon = injectedDaemon
        self.injectedSupportsTracedRead = injectedDaemon?.readTraced != nil
        self.injectedSupportsTracedWrite = injectedDaemon?.writeTraced != nil
        self.injectedSupportsTracedFlush = injectedDaemon?.flushTraced != nil
        self.session = session
        self.byteCount = byteCount
        self.blockSize = bs
        self.blockShift = bs.nonzeroBitCount == 1 ? bs.trailingZeroBitCount : nil
        self.aligner = BlockAligner(blockSize: bs, capacity: byteCount)
        let resolvedPolicy = schedulerPolicy ?? IOSchedulerPolicy.resolve()
        self.schedulerPolicy = resolvedPolicy
        self.telemetry = telemetry
        if case .boundedRangeOrdered(let maxCmds, let maxReadCmds, let maxBytes, _) = resolvedPolicy {
            self.isBoundedRangeOrdered = true
            self.asyncCoordinator = AsyncRangeOrderedCoordinator(
                maxInFlightRequests: maxCmds,
                maxInFlightReadRequests: maxReadCmds,
                maxInFlightBytes: maxBytes,
                maxBufferedBytes: max(maxBytes, maxBufferedBytes),
                telemetry: telemetry
            )
        } else {
            self.isBoundedRangeOrdered = false
            let effectiveBufferedBytes = max(4096, maxBufferedBytes)
            let standardInFlightBytes = min(Self.defaultStandardMaxInFlightBytes, effectiveBufferedBytes)
            let standardWriteBytes = min(Self.defaultStandardMaxInFlightWriteBytes, standardInFlightBytes)
            self.asyncCoordinator = AsyncRangeOrderedCoordinator(
                maxInFlightRequests: Self.defaultStandardMaxInFlightWriteRequests,
                maxInFlightReadRequests: Self.defaultStandardMaxInFlightReadRequests,
                maxInFlightBytes: standardInFlightBytes,
                maxInFlightWriteBytes: standardWriteBytes,
                maxBufferedBytes: effectiveBufferedBytes,
                telemetry: telemetry
            )
        }

        self.diskTier = diskTier
        self.ramCacheBytes = ramCacheBytes
        self.diskTierOff = diskTierOff

        let chunk = Self.chunkBytes(forBlockSize: Int(bs))
        cache = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: byteCount,
            maxCachedBytes: ramCacheBytes,
            policy: ReadaheadPolicy(budgetBytes: budgetBytes,
                                    maxSlots: Self.readaheadMaxSlots,
                                    minStreamBytes: Self.readaheadMinStream,
                                    chunkBytes: chunk),
            timeout: self.callTimeout,
            adaptiveDepth: !pinned,
            sectorBytes: Self.sectorBytes(forBlockSize: Int(bs)),
            fetchSync: { [weak self] offset, length in
                DaemonTimeOnThisThread.markFetchSync()
                guard let self else { throw POSIXError(.EIO) }
                if let data = self.diskTier?.lookup(offset: offset, length: length) { return data }
                return try self.rawRead(offset: offset, length: length)
            },
            fetchAsync: { [weak self] offset, length, done in
                guard let self else { done(nil); return }
                guard let tier = self.diskTier else {
                    self.fetchFromDaemon(offset: offset, length: length, done)
                    return
                }
                // Held strongly for one disk read only, so no lasting cycle.
                let hop = SendableBox(value: (done: done, store: self))
                Self.diskReads.async {
                    let (done, store) = hop.value
                    if let data = tier.lookup(offset: offset, length: length) { done(data); return }
                    store.fetchFromDaemon(offset: offset, length: length, done)
                }
            },
            onEvict: diskTier.map { tier -> (UInt64, Data) -> Void in
                { offset, data in tier.spill(offset: offset, data: data) }
            })

        fsLog.log("DaemonStore session=\(session, privacy: .public) size=\(self.byteCount) blockSize=\(bs) chunk=\(chunk)")
    }

    /// Build a store around an injected daemon, for tests. Takes the geometry
    /// so a fake daemon only answers `read`, `write` and `flush`; a smaller
    /// RAM tier and an injected disk tier let tests force evictions.
    public convenience init(daemon: XVolumeBackendIOProtocol, session: String,
                            blockSize: UInt64, byteCount: UInt64,
                            readaheadBudgetBytes: Int? = nil,
                            ramCacheBytes: Int? = nil,
                            diskTier: DiskChunkTier? = nil,
                            slowIOThreshold: TimeInterval = 1,
                            schedulerPolicy: IOSchedulerPolicy? = nil,
                            telemetry: IOTelemetryRecorder = IOTelemetryRecorder(),
                            callTimeout: TimeInterval = DaemonStore.defaultCallTimeout,
                            flushQueueTimeout: TimeInterval? = nil,
                            maxBufferedBytes: Int = DaemonStore.defaultMaxBufferedBytes) {
        self.init(connection: nil, injectedDaemon: daemon, session: session,
                  blockSize: blockSize, byteCount: byteCount,
                  budgetBytes: readaheadBudgetBytes ?? Self.readaheadBytes,
                  pinned: readaheadBudgetBytes != nil,
                  ramCacheBytes: ramCacheBytes ?? Self.maxCachedBytes,
                  diskTier: diskTier, diskTierOff: nil,
                  slowIOThreshold: slowIOThreshold,
                  schedulerPolicy: schedulerPolicy,
                  telemetry: telemetry,
                  callTimeout: callTimeout,
                  flushQueueTimeout: flushQueueTimeout,
                  maxBufferedBytes: maxBufferedBytes)
    }


    /// One speculative chunk from the daemon; nil on any failure or XPC drop.
    private func fetchFromDaemon(offset: UInt64, length: Int, _ done: @escaping (Data?) -> Void) {
        let doneBox = SendableBox(value: done)
        let once = ReplyOnceGuard<Data?> { result in
            switch result {
            case .success(let data): doneBox.value(data)
            case .failure: doneBox.value(nil)
            }
        }
        guard let proxy = try? daemonForAsyncCall(onXPCError: { _ in
            once.complete(.success(nil))
        }) else {
            once.complete(.success(nil))
            return
        }
        let started = Self.now()
        let ahead = fetchesInFlight.current
        proxy.read(session: session, offset: NSNumber(value: offset),
                   length: NSNumber(value: length)) { [weak self] data, error in
            self?.recordFetch(offset: offset, length: length, took: Self.now() &- started,
                              ahead: ahead, speculative: true)
            once.complete(.success(error == nil ? data : nil))
        }
    }

    deinit {
        deadlineWatchdog.shutdown()
        if !hasFailed {
            _ = try? Self.blockingValue(
                connection: connection,
                injectedDaemon: injectedDaemon,
                timeout: 2.0
            ) { proxy, done in
                proxy.logout(session: self.session) { _ in done(.success(())) }
            }
        }
        connection?.invalidate()
    }

    /// Runs an async XPC call synchronously using heap-allocated locked storage
    /// and a per-call XPC error handler so:
    /// 1. A dropped/crashed `xvold` wakes the caller immediately instead of
    ///    hanging for the full 40 s timeout.
    /// 2. A late reply arriving after a timeout never touches freed stack vars.
    private static func blockingValue<T: Sendable>(
        connection: NSXPCConnection?,
        injectedDaemon: XVolumeBackendIOProtocol?,
        timeout: TimeInterval = DaemonStore.timeout,
        _ body: (XVolumeBackendIOProtocol, @escaping @Sendable (Result<T, any Error>) -> Void) -> Void
    ) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
        let complete: @Sendable (Result<T, any Error>) -> Void = { result in
            let first = box.withLock { current -> Bool in
                guard current == nil else { return false }
                current = result
                return true
            }
            if first { sem.signal() }
        }
        let proxy: XVolumeBackendIOProtocol
        if let injectedDaemon {
            proxy = injectedDaemon
        } else if let connection {
            guard let p = connection.remoteObjectProxyWithErrorHandler({ error in
                fsLog.error("daemon XPC error: \(error.localizedDescription, privacy: .public)")
                complete(.failure(error))
            }) as? XVolumeBackendIOProtocol else {
                throw POSIXError(.ENOTCONN)
            }
            proxy = p
        } else {
            throw POSIXError(.EIO)
        }
        body(proxy, complete)
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            fsLog.error("daemon call timed out after \(Int(timeout))s")
            throw POSIXError(.ETIMEDOUT)
        }
        guard let result = box.withLock({ $0 }) else {
            throw POSIXError(.EIO)
        }
        return try result.get()
    }

    /// Runs a synchronous daemon call against this store's connection/injected
    /// proxy with death-latch accounting.
    private func daemonCallValue<T: Sendable>(
        _ body: (XVolumeBackendIOProtocol, @escaping @Sendable (Result<T, any Error>) -> Void) -> Void
    ) throws -> T {
        try checkAlive()
        do {
            let value = try Self.blockingValue(
                connection: connection,
                injectedDaemon: injectedDaemon,
                timeout: callTimeout,
                body
            )
            recordSuccess()
            return value
        } catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw recordTimeout()
        }
    }

    /// The daemon's account of itself, or nil. Every daemon since 0.4 answers;
    /// a short timeout so a wedged one costs a mount seconds.
    static func daemonInfo(from proxy: XVolumeBackendIOProtocol, timeout: TimeInterval = 5) -> DaemonInfo? {
        return try? Self.blockingValue(connection: nil, injectedDaemon: proxy, timeout: timeout) { p, done in
            p.daemonInfo { data, error in
                if error == nil, let data, let info = try? JSONDecoder().decode(DaemonInfo.self, from: data) {
                    done(.success(info))
                } else {
                    done(.success(nil))
                }
            }
        }
    }

    private static func daemonInfo(connection: NSXPCConnection, timeout: TimeInterval = 5) -> DaemonInfo? {
        return try? Self.blockingValue(connection: connection, injectedDaemon: nil, timeout: timeout) { p, done in
            p.daemonInfo { data, error in
                if error == nil, let data, let info = try? JSONDecoder().decode(DaemonInfo.self, from: data) {
                    done(.success(info))
                } else {
                    done(.success(nil))
                }
            }
        }
    }

    /// The target's local cache size, or 0. Its own short timeout, so a slow
    /// answer costs a mount seconds, not the 30 s a data call is allowed.
    /// Only for a daemon that has the method — see `DaemonCapabilities`: one
    /// that lacks it does not stay silent, it drops the connection.
    static func localCacheSetting(from proxy: XVolumeBackendIOProtocol, session: String,
                                  timeout: TimeInterval = 5) -> Int {
        return (try? Self.blockingValue(connection: nil, injectedDaemon: proxy, timeout: timeout) { p, done in
            p.localCacheBytes(session: session) { bytes, error in
                done(.success(error == nil ? bytes.intValue : 0))
            }
        }) ?? 0
    }

    private static func localCacheSetting(connection: NSXPCConnection, session: String,
                                          timeout: TimeInterval = 5) -> Int {
        return (try? Self.blockingValue(connection: connection, injectedDaemon: nil, timeout: timeout) { p, done in
            p.localCacheBytes(session: session) { bytes, error in
                done(.success(error == nil ? bytes.intValue : 0))
            }
        }) ?? 0
    }

    /// Reads exactly `[offset, offset+length)` where both are already
    /// block-aligned. Every aligned access funnels through here.
    private func rawRead(offset: UInt64, length: Int) throws -> Data {
        let ahead = fetchesInFlight.enterReturningPrevious()
        let started = Self.now()
        defer {
            fetchesInFlight.leave()
            let took = Self.now() &- started
            DaemonTimeOnThisThread.add(took)
            telemetry.recordXPCDuration(nanoseconds: took)
            telemetry.recordSCSICompletion(kind: .read, nanoseconds: took)
            recordFetch(offset: offset, length: length, took: took, ahead: ahead, speculative: false)
        }
        let data: Data = try daemonCallValue { proxy, done in
            proxy.read(session: self.session, offset: NSNumber(value: offset),
                       length: NSNumber(value: length)) { d, e in
                if let e {
                    done(.failure(e))
                } else if let d, d.count == length {
                    done(.success(d))
                } else {
                    done(.failure(POSIXError(.EIO)))
                }
            }
        }
        return data
    }

    private func rawWrite(offset: UInt64, data: Data) throws {
        daemonWritesInFlight.enter()
        let started = Self.now()
        defer {
            daemonWritesInFlight.leave()
            let took = Self.now() &- started
            telemetry.recordXPCDuration(nanoseconds: took)
            telemetry.recordSCSICompletion(kind: .write, nanoseconds: took, fua: true)
        }
        let _: Void = try daemonCallValue { proxy, done in
            proxy.write(session: self.session, offset: NSNumber(value: offset), data: data) { e in
                if let e {
                    done(.failure(e))
                } else {
                    done(.success(()))
                }
            }
        }
    }

    private func daemonForAsyncCall(onXPCError: @escaping @Sendable (any Error) -> Void) throws -> XVolumeBackendIOProtocol {
        if let injectedDaemon { return injectedDaemon }
        guard let connection else { throw POSIXError(.EIO) }
        guard let p = connection.remoteObjectProxyWithErrorHandler({ error in
            fsLog.error("daemon XPC error: \(error.localizedDescription, privacy: .public)")
            onXPCError(error)
        }) as? XVolumeBackendIOProtocol else {
            throw POSIXError(.ENOTCONN)
        }
        return p
    }

    @inline(__always)
    private func lbaRange(alignedOffset: UInt64, alignedLength: Int) -> LBARange {
        if let shift = blockShift {
            return LBARange(
                startLBA: alignedOffset &>> shift,
                blockCount: UInt32(UInt64(alignedLength) &>> shift)
            )
        }
        return LBARange(
            startLBA: alignedOffset / blockSize,
            blockCount: UInt32(UInt64(alignedLength) / blockSize)
        )
    }

    private enum RawCallKind: Sendable {
        case read(offset: UInt64, length: Int, ahead: Int)
        case write
        case flush
    }

    private struct RawAsyncCallState<Value: Sendable>: Sendable {
        var settled = false
        var timedOut = false
        var callerCompleted = false
        var wireCompleted = false
        var pendingLateWireResult: Result<Value, any Error>?
        var watchdogID: UInt64 = 0
    }

    /// Single-allocation call controller replacing per-call `OSAllocatedUnfairLock`
    /// + 6 escaping closures (`onCallerMetric`, `onWireLeave`, `finishCaller`,
    /// `finishWire`, `settleWire`, `onExpire`).
    private final class RawAsyncCall<Value: Sendable>: @unchecked Sendable {
        private let callState = OSAllocatedUnfairLock(initialState: RawAsyncCallState<Value>())
        private let started: UInt64
        private let kind: RawCallKind
        private let watchdog: DispatchDeadlineWatchdog
        private weak var store: DaemonStore?
        private let completion: @Sendable (_ result: Result<Value, any Error>, _ didTimeOut: Bool) -> Void
        private let onWireSettled: (@Sendable (_ wireResult: Result<Value, any Error>, _ didTimeOut: Bool) -> Void)?

        init(
            store: DaemonStore,
            kind: RawCallKind,
            watchdog: DispatchDeadlineWatchdog,
            started: UInt64,
            completion: @escaping @Sendable (_ result: Result<Value, any Error>, _ didTimeOut: Bool) -> Void,
            onWireSettled: (@Sendable (_ wireResult: Result<Value, any Error>, _ didTimeOut: Bool) -> Void)?
        ) {
            self.store = store
            self.kind = kind
            self.watchdog = watchdog
            self.started = started
            self.completion = completion
            self.onWireSettled = onWireSettled
        }

        @inline(__always)
        private func recordCallerMetric(store: DaemonStore, took: UInt64) {
            store.telemetry.recordXPCDuration(nanoseconds: took)
            switch kind {
            case .read(let offset, let length, let ahead):
                store.telemetry.recordSCSICompletion(kind: .read, nanoseconds: took)
                store.recordFetch(offset: offset, length: length, took: took, ahead: ahead, speculative: false)
            case .write:
                store.telemetry.recordSCSICompletion(kind: .write, nanoseconds: took, fua: true)
            case .flush:
                store.telemetry.recordSCSICompletion(kind: .flush, nanoseconds: took)
                if took >= store.slowIONanos {
                    fsLog.error("slow flush: \(DaemonStore.ms(took), privacy: .public) ms in the daemon")
                }
            }
        }

        @inline(__always)
        private func recordWireLeave(store: DaemonStore, took: UInt64, didTimeOut: Bool) {
            switch kind {
            case .read(let offset, let length, let ahead):
                store.fetchesInFlight.leave()
                if didTimeOut {
                    store.telemetry.recordXPCDuration(nanoseconds: took)
                    store.telemetry.recordSCSICompletion(kind: .read, nanoseconds: took)
                    store.recordFetch(offset: offset, length: length, took: took, ahead: ahead, speculative: false)
                }
            case .write:
                store.daemonWritesInFlight.leave()
                if didTimeOut {
                    store.telemetry.recordXPCDuration(nanoseconds: took)
                    store.telemetry.recordSCSICompletion(kind: .write, nanoseconds: took, fua: true)
                }
            case .flush:
                if didTimeOut {
                    store.telemetry.recordXPCDuration(nanoseconds: took)
                    store.telemetry.recordSCSICompletion(kind: .flush, nanoseconds: took)
                }
            }
        }

        func installWatchdogID(_ wdID: UInt64) {
            let unregisterNow = callState.withLock { state -> Bool in
                if state.settled || state.timedOut {
                    return true
                }
                state.watchdogID = wdID
                return false
            }
            if unregisterNow {
                watchdog.unregister(wdID)
            }
        }

        func settleWire(_ wireResult: Result<Value, any Error>) {
            let decision = callState.withLock { state -> (alreadySettled: Bool, didTimeOut: Bool, completeCallerNow: Bool, completeWireNow: Bool, wdID: UInt64) in
                if state.settled {
                    return (true, state.timedOut, false, false, 0)
                }
                state.settled = true
                let wdID = state.watchdogID
                state.watchdogID = 0
                if state.timedOut {
                    if state.callerCompleted {
                        if state.wireCompleted {
                            return (false, true, false, false, wdID)
                        }
                        state.wireCompleted = true
                        return (false, true, false, true, wdID)
                    } else {
                        state.pendingLateWireResult = wireResult
                        return (false, true, false, false, wdID)
                    }
                } else {
                    let runCaller = !state.callerCompleted
                    state.callerCompleted = true
                    let runWire = !state.wireCompleted
                    state.wireCompleted = true
                    return (false, false, runCaller, runWire, wdID)
                }
            }
            if decision.wdID != 0 {
                watchdog.unregister(decision.wdID)
            }
            guard !decision.alreadySettled else { return }
            let took = DaemonStore.now() &- started
            let storeRef = store
            if decision.completeCallerNow {
                if let storeRef {
                    if case .success = wireResult {
                        storeRef.recordSuccess()
                    }
                    recordCallerMetric(store: storeRef, took: took)
                }
                completion(wireResult, false)
            }
            if decision.completeWireNow {
                if let storeRef {
                    recordWireLeave(store: storeRef, took: took, didTimeOut: decision.didTimeOut)
                }
                onWireSettled?(wireResult, decision.didTimeOut)
            }
        }

        func handleTimeout() {
            let shouldFire = callState.withLock { state -> Bool in
                state.watchdogID = 0
                guard !state.settled && !state.timedOut else { return false }
                state.timedOut = true
                return true
            }
            guard shouldFire else { return }
            #if DEBUG
            store?.notifyDebugTimeoutClaimed()
            #endif
            let err: any Error = store?.recordTimeout() ?? POSIXError(.ETIMEDOUT)
            completion(.failure(err), true)
            let deferredWire = callState.withLock { state -> Result<Value, any Error>? in
                state.callerCompleted = true
                guard !state.wireCompleted, let pending = state.pendingLateWireResult else {
                    return nil
                }
                state.pendingLateWireResult = nil
                state.wireCompleted = true
                return pending
            }
            if let deferredWire {
                let took = DaemonStore.now() &- started
                if let storeRef = store {
                    recordWireLeave(store: storeRef, took: took, didTimeOut: true)
                }
                onWireSettled?(deferredWire, true)
            }
        }
    }

    /// Unified non-blocking XPC call runner backed by the store's shared
    /// `DispatchDeadlineWatchdog` and single-allocation `RawAsyncCall`.
    private func runRawAsyncCall<Value: Sendable>(
        kind: RawCallKind,
        started: UInt64? = nil,
        completion: @escaping @Sendable (_ result: Result<Value, any Error>, _ didTimeOut: Bool) -> Void,
        onWireSettled: (@Sendable (_ wireResult: Result<Value, any Error>, _ didTimeOut: Bool) -> Void)?,
        dispatch: (_ proxy: XVolumeBackendIOProtocol, _ call: RawAsyncCall<Value>) -> Void
    ) {
        do {
            try checkAlive()
            let call = RawAsyncCall<Value>(
                store: self,
                kind: kind,
                watchdog: deadlineWatchdog,
                started: started ?? Self.now(),
                completion: completion,
                onWireSettled: onWireSettled
            )
            let proxy: XVolumeBackendIOProtocol
            if let injectedDaemon {
                proxy = injectedDaemon
            } else {
                proxy = try daemonForAsyncCall { xpcErr in
                    call.settleWire(.failure(xpcErr))
                }
            }
            switch kind {
            case .read:
                fetchesInFlight.enter()
            case .write:
                daemonWritesInFlight.enter()
            case .flush:
                break
            }
            let wdID = deadlineWatchdog.register(timeoutNanos: callTimeoutNanos) {
                call.handleTimeout()
            }
            call.installWatchdogID(wdID)
            dispatch(proxy, call)
        } catch {
            completion(.failure(error), false)
            onWireSettled?(.failure(error), false)
        }
    }

    /// Non-blocking XPC read with exact-once completion, timeout tracking, and wire-settlement callback.
    private func rawReadAsync(
        offset: UInt64,
        length: Int,
        requestID: UInt64 = 0,
        frontendReceivedNanos: UInt64 = 0,
        dispatchedNanos: UInt64? = nil,
        completion: @escaping @Sendable (_ result: Result<(Data, IORequestTrace?), any Error>, _ didTimeOut: Bool) -> Void,
        onWireSettled: (@Sendable (_ wireResult: Result<(Data, IORequestTrace?), any Error>, _ didTimeOut: Bool) -> Void)? = nil
    ) {
        let ahead = fetchesInFlight.current
        runRawAsyncCall(
            kind: .read(offset: offset, length: length, ahead: ahead),
            started: dispatchedNanos,
            completion: completion,
            onWireSettled: onWireSettled
        ) { proxy, call in
            if (injectedDaemon == nil || injectedSupportsTracedRead), let tracedRead = proxy.readTraced {
                tracedRead(
                    session,
                    NSNumber(value: offset),
                    NSNumber(value: length),
                    NSNumber(value: requestID),
                    NSNumber(value: frontendReceivedNanos)
                ) { data, traceData, err in
                    if let err {
                        call.settleWire(.failure(err))
                        return
                    }
                    guard let data, data.count == length else {
                        call.settleWire(.failure(POSIXError(.EIO)))
                        return
                    }
                    let backendTrace = traceData.flatMap { try? JSONDecoder().decode(IORequestTrace.self, from: $0) }
                    call.settleWire(.success((data, backendTrace)))
                }
            } else {
                proxy.read(
                    session: session,
                    offset: NSNumber(value: offset),
                    length: NSNumber(value: length)
                ) { data, err in
                    if let err {
                        call.settleWire(.failure(err))
                        return
                    }
                    guard let data, data.count == length else {
                        call.settleWire(.failure(POSIXError(.EIO)))
                        return
                    }
                    call.settleWire(.success((data, nil)))
                }
            }
        }
    }

    /// Non-blocking XPC write with exact-once completion, timeout tracking, and wire-settlement callback.
    private func rawWriteAsync(
        offset: UInt64,
        data: Data,
        requestID: UInt64 = 0,
        frontendReceivedNanos: UInt64 = 0,
        dispatchedNanos: UInt64? = nil,
        completion: @escaping @Sendable (_ result: Result<IORequestTrace?, any Error>, _ didTimeOut: Bool) -> Void,
        onWireSettled: (@Sendable (_ wireResult: Result<IORequestTrace?, any Error>, _ didTimeOut: Bool) -> Void)? = nil
    ) {
        runRawAsyncCall(
            kind: .write,
            started: dispatchedNanos,
            completion: completion,
            onWireSettled: onWireSettled
        ) { proxy, call in
            if (injectedDaemon == nil || injectedSupportsTracedWrite), let tracedWrite = proxy.writeTraced {
                tracedWrite(
                    session,
                    NSNumber(value: offset),
                    data,
                    NSNumber(value: requestID),
                    NSNumber(value: frontendReceivedNanos)
                ) { traceData, err in
                    if let err {
                        call.settleWire(.failure(err))
                        return
                    }
                    let backendTrace = traceData.flatMap { try? JSONDecoder().decode(IORequestTrace.self, from: $0) }
                    call.settleWire(.success(backendTrace))
                }
            } else {
                proxy.write(
                    session: session,
                    offset: NSNumber(value: offset),
                    data: data
                ) { err in
                    if let err {
                        call.settleWire(.failure(err))
                    } else {
                        call.settleWire(.success(nil))
                    }
                }
            }
        }
    }

    /// Non-blocking XPC flush with exact-once completion, timeout tracking, and wire-settlement callback.
    private func rawFlushAsync(
        requestID: UInt64 = 0,
        frontendReceivedNanos: UInt64 = 0,
        dispatchedNanos: UInt64? = nil,
        completion: @escaping @Sendable (_ result: Result<IORequestTrace?, any Error>, _ didTimeOut: Bool) -> Void,
        onWireSettled: (@Sendable (_ wireResult: Result<IORequestTrace?, any Error>, _ didTimeOut: Bool) -> Void)? = nil
    ) {
        runRawAsyncCall(
            kind: .flush,
            started: dispatchedNanos,
            completion: completion,
            onWireSettled: onWireSettled
        ) { proxy, call in
            if (injectedDaemon == nil || injectedSupportsTracedFlush), let tracedFlush = proxy.flushTraced {
                tracedFlush(
                    session,
                    NSNumber(value: requestID),
                    NSNumber(value: frontendReceivedNanos)
                ) { traceData, err in
                    if let err {
                        call.settleWire(.failure(err))
                        return
                    }
                    let backendTrace = traceData.flatMap { try? JSONDecoder().decode(IORequestTrace.self, from: $0) }
                    call.settleWire(.success(backendTrace))
                }
            } else {
                proxy.flush(session: session) { err in
                    if let err {
                        call.settleWire(.failure(err))
                    } else {
                        call.settleWire(.success(nil))
                    }
                }
            }
        }
    }

    /// Core read executed after the caller has already been admitted by `asyncCoordinator`.
    /// Returns an owned `Data` slice so callers never risk writing into a freed buffer.
    private func readCoreData(plan: BlockAligner.Plan, offset: UInt64, length: Int) throws -> Data {
        let readsAhead = readsInFlight.enterReturningPrevious()
        let fetchesAhead = fetchesInFlight.current
        DaemonTimeOnThisThread.reset()
        let started = Self.now()
        var succeededBytes: Int? = nil
        defer {
            readsInFlight.leave()
            let totalReadNanos = Self.now() &- started
            telemetry.recordRequestCompletion(kind: .read, nanoseconds: totalReadNanos)
            recordReadCompleted(
                offset: offset,
                length: length,
                alignedLength: plan.alignedLength,
                servedBytes: succeededBytes,
                took: totalReadNanos,
                daemonNanos: DaemonTimeOnThisThread.value,
                readsAhead: readsAhead,
                fetchesAhead: fetchesAhead
            )
        }
        telemetry.recordReadRequest(bytes: plan.count)

        let data = try readAligned(offset: plan.alignedOffset, length: plan.alignedLength)
        telemetry.recordCacheLookup(hit: !DaemonTimeOnThisThread.didFetchSync)
        let n = min(plan.count, max(0, data.count - plan.skip))
        let result: Data
        if plan.skip == 0 && n == data.count {
            result = data
        } else {
            let startIdx = data.startIndex + plan.skip
            result = Data(data[startIdx ..< (startIdx + n)])
        }
        succeededBytes = n
        return result
    }

    /// Synchronous read directly into caller's raw buffer without allocating an
    /// intermediate `Data` slice when `plan.skip != 0` or `plan.count < alignedLength`.
    private func readCoreInto(
        buffer: UnsafeMutableRawBufferPointer,
        plan: BlockAligner.Plan,
        offset: UInt64,
        length: Int
    ) throws -> Int {
        let readsAhead = readsInFlight.enterReturningPrevious()
        let fetchesAhead = fetchesInFlight.current
        DaemonTimeOnThisThread.reset()
        let started = Self.now()
        telemetry.recordReadRequest(bytes: plan.count)

        let data: Data
        do {
            data = try readAligned(
                offset: plan.alignedOffset,
                length: plan.alignedLength,
                alreadyCheckedAlive: true
            )
        } catch {
            readsInFlight.leave()
            let totalReadNanos = Self.now() &- started
            telemetry.recordRequestCompletion(kind: .read, nanoseconds: totalReadNanos)
            recordReadCompleted(
                offset: offset,
                length: length,
                alignedLength: plan.alignedLength,
                servedBytes: nil,
                took: totalReadNanos,
                daemonNanos: DaemonTimeOnThisThread.value,
                readsAhead: readsAhead,
                fetchesAhead: fetchesAhead
            )
            throw error
        }
        let tsd = DaemonTimeOnThisThread.snapshot()
        telemetry.recordCacheLookup(hit: !tsd.didFetchSync)
        let available = min(plan.count, max(0, data.count - plan.skip))
        let n = min(available, buffer.count)
        if n > 0, let dst = buffer.baseAddress {
            data.withUnsafeBytes { src in
                if let srcBase = src.baseAddress {
                    dst.copyMemory(from: srcBase.advanced(by: plan.skip), byteCount: n)
                }
            }
        }
        readsInFlight.leave()
        let totalReadNanos = Self.now() &- started
        telemetry.recordRequestCompletion(kind: .read, nanoseconds: totalReadNanos)
        recordReadCompleted(
            offset: offset,
            length: length,
            alignedLength: plan.alignedLength,
            servedBytes: n,
            took: totalReadNanos,
            daemonNanos: tsd.nanos,
            readsAhead: readsAhead,
            fetchesAhead: fetchesAhead
        )
        return n
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64, length: Int) throws -> Int {
        try checkAlive()
        guard let plan = aligner.plan(offset: offset, length: min(length, buffer.count)) else { return 0 }
        let lbaRange = lbaRange(alignedOffset: plan.alignedOffset, alignedLength: plan.alignedLength)
        do {
            return try asyncCoordinator.withSyncSlot(
                range: lbaRange,
                isWriteLike: false,
                isFlush: false,
                inFlightBytes: plan.alignedLength,
                timeout: flushQueueTimeout
            ) {
                try readCoreInto(buffer: buffer, plan: plan, offset: offset, length: length)
            }
        } catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw recordTimeout()
        }
    }

    public func readAsync(
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let guardBox = LockedBufferReadReplyGuard(buffer: buffer, completion: completion)
        readAsyncData(at: offset, length: min(length, buffer.count)) { result in
            guardBox.complete(result)
        }
    }

    public func readAsyncData(
        at offset: UInt64,
        length: Int,
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    ) {
        let outerGuard = ReplyOnceGuard<Data>(completion)
        let frontendReceived = Self.now()
        guard let plan = aligner.plan(offset: offset, length: length) else {
            outerGuard.complete(.success(Data()))
            return
        }
        let lbaRange = LBARange(
            startLBA: plan.alignedOffset / blockSize,
            blockCount: UInt32(UInt64(plan.alignedLength) / blockSize)
        )
        let entryGen = connectionGeneration

        asyncCoordinator.submit(
            range: lbaRange,
            isWriteLike: false,
            isFlush: false,
            inFlightBytes: plan.alignedLength,
            bufferedBytes: 0,
            frontendReceivedNanos: frontendReceived,
            onCancel: { cancelErr in
                outerGuard.complete(.failure(cancelErr))
            }
        ) { [weak self] opID, seq, admittedNanos, finishSlot in
            guard !outerGuard.hasFired else {
                finishSlot()
                return
            }
            guard let self else {
                finishSlot()
                outerGuard.complete(.failure(POSIXError(.EIO)))
                return
            }
            guard self.connectionGeneration == entryGen else {
                let err = IOSchedulerError.staleConnectionGeneration(
                    expected: entryGen,
                    actual: self.connectionGeneration
                )
                finishSlot()
                outerGuard.complete(.failure(err))
                return
            }
            if self.ramCacheBytes <= 0 && self.diskTier == nil {
                let readsAhead = self.readsInFlight.current
                let fetchesAhead = self.fetchesInFlight.current
                self.readsInFlight.enter()
                self.telemetry.recordReadRequest(bytes: plan.count)
                let dispatchedNanos = Self.now()
                self.rawReadAsync(
                    offset: plan.alignedOffset,
                    length: plan.alignedLength,
                    requestID: opID,
                    frontendReceivedNanos: frontendReceived,
                    completion: { [weak self] readResult, didTimeOut in
                        guard let self else {
                            if !didTimeOut { finishSlot() }
                            outerGuard.complete(.failure(POSIXError(.EIO)))
                            return
                        }
                        self.readsInFlight.leave()
                        let completedNanos = Self.now()
                        let daemonNanos = completedNanos &- dispatchedNanos
                        switch readResult {
                        case .failure(let err):
                            if !didTimeOut { finishSlot() }
                            outerGuard.complete(.failure(err))
                        case .success(let (data, backendTrace)):
                            guard self.connectionGeneration == entryGen else {
                                let err = IOSchedulerError.staleConnectionGeneration(
                                    expected: entryGen,
                                    actual: self.connectionGeneration
                                )
                                if !didTimeOut { finishSlot() }
                                outerGuard.complete(.failure(err))
                                return
                            }
                            let n = min(plan.count, max(0, data.count - plan.skip))
                            let slice: Data
                            if plan.skip == 0 && n == data.count {
                                slice = data
                            } else {
                                let startIdx = data.startIndex + plan.skip
                                slice = Data(data[startIdx ..< (startIdx + n)])
                            }
                            finishSlot()
                            let repliedNanos = Self.now()
                            let totalReadNanos = repliedNanos &- frontendReceived
                            self.telemetry.recordRequestCompletion(kind: .read, nanoseconds: totalReadNanos)
                            self.recordReadCompleted(
                                offset: offset,
                                length: length,
                                alignedLength: plan.alignedLength,
                                servedBytes: n,
                                took: totalReadNanos,
                                daemonNanos: daemonNanos,
                                readsAhead: readsAhead,
                                fetchesAhead: fetchesAhead
                            )
                            let traceTransportDispatched = backendTrace.map {
                                max(admittedNanos, min($0.transportDispatchedNanos, completedNanos))
                            } ?? dispatchedNanos
                            let traceBackendCompleted = backendTrace.map {
                                max(traceTransportDispatched, min($0.backendCompletedNanos, repliedNanos))
                            } ?? completedNanos
                            self.telemetry.recordRequestTrace(
                                IORequestTrace(
                                    requestID: opID,
                                    entrySequence: seq,
                                    connectionGeneration: backendTrace?.connectionGeneration ?? entryGen,
                                    kind: .read,
                                    byteOffset: offset,
                                    byteLength: plan.count,
                                    fua: false,
                                    frontendReceivedNanos: frontendReceived,
                                    schedulerAdmittedNanos: admittedNanos,
                                    transportDispatchedNanos: traceTransportDispatched,
                                    backendCompletedNanos: traceBackendCompleted,
                                    frontendRepliedNanos: repliedNanos
                                ),
                                updateDistributions: false
                            )
                            outerGuard.complete(.success(slice))
                        }
                    },
                    onWireSettled: { _, didTimeOut in
                        if didTimeOut {
                            finishSlot()
                        }
                    }
                )
                return
            }
            Self.asyncReadQueue.async { [weak self] in
                guard !outerGuard.hasFired else {
                    finishSlot()
                    return
                }
                guard let self else {
                    finishSlot()
                    outerGuard.complete(.failure(POSIXError(.EIO)))
                    return
                }
                let dispatchedNanos = Self.now()
                do {
                    let data = try self.readCoreData(plan: plan, offset: offset, length: length)
                    let completedNanos = Self.now()
                    finishSlot()
                    let repliedNanos = Self.now()
                    self.telemetry.recordRequestTrace(
                        IORequestTrace(
                            requestID: opID,
                            entrySequence: seq,
                            connectionGeneration: entryGen,
                            kind: .read,
                            byteOffset: offset,
                            byteLength: plan.count,
                            fua: false,
                            frontendReceivedNanos: frontendReceived,
                            schedulerAdmittedNanos: admittedNanos,
                            transportDispatchedNanos: dispatchedNanos,
                            backendCompletedNanos: completedNanos,
                            frontendRepliedNanos: repliedNanos
                        ),
                        updateDistributions: false
                    )
                    outerGuard.complete(.success(data))
                } catch {
                    finishSlot()
                    outerGuard.complete(.failure(error))
                }
            }
        }
    }

    /// Fused exact-once completion guard + cancellable write payload container
    /// for `writeAsync`: replaces separate `ReplyOnceGuard<Int>`, wrapper closure,
    /// and `OSAllocatedUnfairLock<Data?>` allocations with a single heap object.
    private final class WriteAsyncContext: @unchecked Sendable {
        private struct State {
            var payload: Data?
            var fired = false
            var completion: (@Sendable (Result<Int, any Error>) -> Void)?
        }
        private let state: OSAllocatedUnfairLock<State>
        private weak var store: DaemonStore?

        init(store: DaemonStore, payload: Data, completion: @escaping @Sendable (Result<Int, any Error>) -> Void) {
            self.store = store
            self.state = OSAllocatedUnfairLock(initialState: State(payload: payload, fired: false, completion: completion))
        }

        /// Atomically claims the payload if not yet cancelled/completed.
        func takePayloadIfActive() -> Data? {
            state.withLock { s in
                guard !s.fired, let p = s.payload else { return nil }
                s.payload = nil
                return p
            }
        }

        /// Drops any retained payload and fires the caller completion at most once.
        @discardableResult
        func complete(_ result: Result<Int, any Error>) -> Bool {
            let cb = state.withLock { s -> (@Sendable (Result<Int, any Error>) -> Void)? in
                s.payload = nil
                guard !s.fired, let handler = s.completion else { return nil }
                s.fired = true
                s.completion = nil
                return handler
            }
            guard let cb else { return false }
            store?.writesInFlight.leave()
            cb(result)
            return true
        }
    }

    @inline(__always)
    private static func copySubrangeInPlace(_ payload: Data, into block: inout Data, at skip: Int, count: Int) {
        guard count > 0 else { return }
        block.withUnsafeMutableBytes { dst in
            payload.withUnsafeBytes { src in
                if let dstBase = dst.baseAddress, let srcBase = src.baseAddress {
                    dstBase.advanced(by: skip).copyMemory(from: srcBase, byteCount: count)
                }
            }
        }
    }

    public func write(_ data: Data, at offset: UInt64) throws -> Int {
        try checkAlive()
        guard offset < byteCount else { throw POSIXError(.ENOSPC) }
        guard let plan = aligner.plan(offset: offset, length: data.count) else { return 0 }
        writesInFlight.enter()
        defer { writesInFlight.leave() }
        let payload = plan.count == data.count ? data : Data(data.prefix(plan.count))
        telemetry.recordWriteRequest(bytes: plan.count, isRMW: !plan.isExact)
        let entryGen = connectionGeneration

        // Acquire the unified range-ordered coordinator slot FIRST so sync writes,
        // overlapping `readAsync`/`read`, `writeAsync`, and `flush`/`flushAsync`
        // strictly share a single FIFO ordering and flush barrier.
        let lbaRange = LBARange(
            startLBA: plan.alignedOffset / blockSize,
            blockCount: UInt32(UInt64(plan.alignedLength) / blockSize)
        )
        let started = Self.now()
        do {
            return try asyncCoordinator.withSyncSlot(
                range: lbaRange,
                isWriteLike: true,
                isFlush: false,
                inFlightBytes: plan.alignedLength,
                timeout: flushQueueTimeout
            ) {
                var lockedAt = Self.now()
                if !isBoundedRangeOrdered {
                    // In `.standard` mode, keep sync writes serialized under `ioLock`
                    // after coordinator admission.
                    ioLock.lock()
                    lockedAt = Self.now()
                }
                defer {
                    if !isBoundedRangeOrdered { ioLock.unlock() }
                }
                telemetry.recordLockWait(nanoseconds: lockedAt &- started)

                // Writes go through the cache in three acts. `willWrite` (before the
                // device write): arms the write generation against a racing miss
                // fetch and drops overlapping in-flight speculation. `didWrite`
                // (after the acknowledgement): patches acknowledged bytes into cached
                // chunks so write-then-read-back stays a hit. `writeFailed`: what
                // reached the media is unknowable, so the overlap is dropped. The
                // range is the RMW-widened one throughout. The RMW branch reads via
                // `rawRead`, never the cache, so it cannot pick up a stale edge block.
                cache.willWrite(offset: plan.alignedOffset, length: plan.alignedLength)
                diskTier?.beginWrite(offset: plan.alignedOffset, length: plan.alignedLength)
                var daemonNanos: UInt64 = 0
                do {
                    guard connectionGeneration == entryGen else {
                        throw IOSchedulerError.staleConnectionGeneration(
                            expected: entryGen,
                            actual: connectionGeneration
                        )
                    }
                    if plan.isExact {
                        let t = Self.now()
                        defer { daemonNanos &+= Self.now() &- t }
                        try rawWrite(offset: plan.alignedOffset, data: payload)
                        guard connectionGeneration == entryGen else {
                            throw IOSchedulerError.staleConnectionGeneration(
                                expected: entryGen,
                                actual: connectionGeneration
                            )
                        }
                        cache.didWrite(payload, at: plan.alignedOffset)
                    } else {
                        // Read-modify-write the partial edge blocks.
                        let t = Self.now()
                        defer { daemonNanos &+= Self.now() &- t }
                        var block = try rawRead(offset: plan.alignedOffset, length: plan.alignedLength)
                        Self.copySubrangeInPlace(payload, into: &block, at: plan.skip, count: plan.count)
                        try rawWrite(offset: plan.alignedOffset, data: block)
                        guard connectionGeneration == entryGen else {
                            throw IOSchedulerError.staleConnectionGeneration(
                                expected: entryGen,
                                actual: connectionGeneration
                            )
                        }
                        cache.didWrite(block, at: plan.alignedOffset)
                    }
                    diskTier?.endWrite(offset: plan.alignedOffset, length: plan.alignedLength)
                } catch {
                    cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                    telemetry.recordCacheInvalidation()
                    diskTier?.endWrite(offset: plan.alignedOffset, length: plan.alignedLength)
                    recordWrite(offset: offset, length: plan.count, started: started, lockedAt: lockedAt,
                                daemonNanos: daemonNanos, rmw: !plan.isExact, failed: true)
                    throw error
                }
                telemetry.recordRequestCompletion(kind: .write, nanoseconds: Self.now() &- started)
                recordWrite(offset: offset, length: plan.count, started: started, lockedAt: lockedAt,
                            daemonNanos: daemonNanos, rmw: !plan.isExact, failed: false, countWrite: true)

                // rmw=true: this write cost an extra round trip for the edge blocks.
                trace("write off=\(offset) len=\(plan.count) rmw=\(!plan.isExact)")
                return plan.count
            }
        } catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw recordTimeout()
        }
    }

    /// True non-blocking write path for FSKit: admits non-overlapping LBA writes
    /// concurrently up to the triple budget (`maxInFlightRequests`, `maxInFlightBytes`,
    /// `maxBufferedBytes`), serializes overlapping writes and partial-block RMW in
    /// strict entry order, and guarantees exact-once callback completion.
    public func writeAsync(
        _ data: Data,
        at offset: UInt64,
        completion: @escaping @Sendable (Result<Int, any Error>) -> Void
    ) {
        let frontendReceived = Self.now()
        guard offset < byteCount else {
            completion(.failure(POSIXError(.ENOSPC)))
            return
        }
        guard let plan = aligner.plan(offset: offset, length: data.count) else {
            completion(.success(0))
            return
        }
        writesInFlight.enter()
        let payload = plan.count == data.count ? data : Data(data.prefix(plan.count))
        let payloadByteCount = payload.count
        let ctx = WriteAsyncContext(store: self, payload: payload, completion: completion)
        telemetry.recordWriteRequest(bytes: plan.count, isRMW: !plan.isExact)
        let entryGen = connectionGeneration

        cache.willWrite(offset: plan.alignedOffset, length: plan.alignedLength)
        let endDiskWriteOnce: ReplyOnceGuard<Void>?
        if let tier = diskTier {
            tier.beginWrite(offset: plan.alignedOffset, length: plan.alignedLength)
            endDiskWriteOnce = ReplyOnceGuard<Void> { _ in
                tier.endWrite(offset: plan.alignedOffset, length: plan.alignedLength)
            }
        } else {
            endDiskWriteOnce = nil
        }

        let lbaRange = lbaRange(alignedOffset: plan.alignedOffset, alignedLength: plan.alignedLength)

        asyncCoordinator.submit(
            range: lbaRange,
            isWriteLike: true,
            isFlush: false,
            inFlightBytes: plan.alignedLength,
            bufferedBytes: plan.isExact ? payloadByteCount : (payloadByteCount + plan.alignedLength),
            frontendReceivedNanos: frontendReceived,
            onCancel: { [weak self] cancelErr in
                self?.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                self?.telemetry.recordCacheInvalidation()
                endDiskWriteOnce?.complete(.success(()))
                ctx.complete(.failure(cancelErr))
            }
        ) { [weak self] opID, seq, admittedNanos, finishSlot in
            guard let self else {
                endDiskWriteOnce?.complete(.success(()))
                finishSlot()
                ctx.complete(.failure(POSIXError(.EIO)))
                return
            }
            guard self.connectionGeneration == entryGen else {
                let err = IOSchedulerError.staleConnectionGeneration(
                    expected: entryGen,
                    actual: self.connectionGeneration
                )
                self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                self.telemetry.recordCacheInvalidation()
                endDiskWriteOnce?.complete(.success(()))
                self.recordWrite(
                    offset: offset,
                    length: plan.count,
                    started: frontendReceived,
                    lockedAt: admittedNanos,
                    daemonNanos: 0,
                    rmw: !plan.isExact,
                    failed: true
                )
                finishSlot()
                ctx.complete(.failure(err))
                return
            }

            let dispatchedNanos = Self.now()
            if plan.isExact {
                guard let writeData = ctx.takePayloadIfActive() else {
                    endDiskWriteOnce?.complete(.success(()))
                    finishSlot()
                    ctx.complete(.failure(POSIXError(.ECANCELED)))
                    return
                }
                let cachedCopy: Data? = self.ramCacheBytes > 0 ? writeData : nil
                self.rawWriteAsync(
                    offset: plan.alignedOffset,
                    data: writeData,
                    requestID: opID,
                    frontendReceivedNanos: frontendReceived,
                    dispatchedNanos: dispatchedNanos,
                    completion: { [weak self] writeResult, didTimeOut in
                        guard let self else {
                            if !didTimeOut {
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                            }
                            ctx.complete(.failure(POSIXError(.EIO)))
                            return
                        }
                        let completedNanos = Self.now()
                        let daemonNanos = completedNanos &- dispatchedNanos
                        switch writeResult {
                        case .failure(let err):
                            self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                            self.telemetry.recordCacheInvalidation()
                            self.recordWrite(
                                offset: offset,
                                length: plan.count,
                                started: frontendReceived,
                                lockedAt: admittedNanos,
                                daemonNanos: daemonNanos,
                                rmw: false,
                                failed: true
                            )
                            if !didTimeOut {
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                            }
                            ctx.complete(.failure(err))
                        case .success(let backendTrace):
                            guard self.connectionGeneration == entryGen else {
                                let err = IOSchedulerError.staleConnectionGeneration(
                                    expected: entryGen,
                                    actual: self.connectionGeneration
                                )
                                self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                self.telemetry.recordCacheInvalidation()
                                endDiskWriteOnce?.complete(.success(()))
                                self.recordWrite(
                                    offset: offset,
                                    length: plan.count,
                                    started: frontendReceived,
                                    lockedAt: admittedNanos,
                                    daemonNanos: daemonNanos,
                                    rmw: false,
                                    failed: true
                                )
                                finishSlot()
                                ctx.complete(.failure(err))
                                return
                            }
                            if let cachedCopy {
                                self.cache.didWrite(cachedCopy, at: plan.alignedOffset)
                            }
                            endDiskWriteOnce?.complete(.success(()))
                            finishSlot()
                            let repliedNanos = Self.now()
                            let traceTransportDispatched = backendTrace.map {
                                max(admittedNanos, min($0.transportDispatchedNanos, completedNanos))
                            } ?? dispatchedNanos
                            let traceBackendCompleted = backendTrace.map {
                                max(traceTransportDispatched, min($0.backendCompletedNanos, repliedNanos))
                            } ?? completedNanos
                            self.telemetry.recordRequestCompletion(
                                kind: .write,
                                nanoseconds: repliedNanos &- frontendReceived
                            )
                            self.telemetry.recordRequestTrace(
                                IORequestTrace(
                                    requestID: opID,
                                    entrySequence: seq,
                                    connectionGeneration: backendTrace?.connectionGeneration ?? entryGen,
                                    kind: .write,
                                    byteOffset: offset,
                                    byteLength: plan.count,
                                    fua: true,
                                    frontendReceivedNanos: frontendReceived,
                                    schedulerAdmittedNanos: admittedNanos,
                                    transportDispatchedNanos: traceTransportDispatched,
                                    backendCompletedNanos: traceBackendCompleted,
                                    frontendRepliedNanos: repliedNanos
                                ),
                                updateDistributions: false
                            )
                            self.recordWrite(
                                offset: offset,
                                length: plan.count,
                                started: frontendReceived,
                                lockedAt: admittedNanos,
                                daemonNanos: daemonNanos,
                                rmw: false,
                                failed: false,
                                countWrite: true,
                                totalNanos: repliedNanos &- frontendReceived
                            )
                            ctx.complete(.success(plan.count))
                        }
                    },
                    onWireSettled: { [weak self] _, didTimeOut in
                        guard didTimeOut else { return }
                        self?.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                        self?.diskTier?.invalidate(offset: plan.alignedOffset, length: plan.alignedLength)
                        self?.telemetry.recordCacheInvalidation()
                        endDiskWriteOnce?.complete(.success(()))
                        finishSlot()
                    }
                )
            } else {
                let writeDispatched = Atomic<Bool>(false)
                self.rawReadAsync(
                    offset: plan.alignedOffset,
                    length: plan.alignedLength,
                    requestID: opID,
                    frontendReceivedNanos: frontendReceived,
                    completion: { [weak self] readResult, readDidTimeOut in
                        guard let self else {
                            if !readDidTimeOut {
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                            }
                            ctx.complete(.failure(POSIXError(.EIO)))
                            return
                        }
                        switch readResult {
                        case .failure(let err):
                            let completedNanos = Self.now()
                            self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                            self.telemetry.recordCacheInvalidation()
                            self.recordWrite(
                                offset: offset,
                                length: plan.count,
                                started: frontendReceived,
                                lockedAt: admittedNanos,
                                daemonNanos: completedNanos &- dispatchedNanos,
                                rmw: true,
                                failed: true
                            )
                            if !readDidTimeOut {
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                            }
                            ctx.complete(.failure(err))
                        case .success(let (readBlock, readBackendTrace)):
                            var block = readBlock
                            guard self.connectionGeneration == entryGen else {
                                let err = IOSchedulerError.staleConnectionGeneration(
                                    expected: entryGen,
                                    actual: self.connectionGeneration
                                )
                                self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                self.telemetry.recordCacheInvalidation()
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                                ctx.complete(.failure(err))
                                return
                            }
                            guard let inputData = ctx.takePayloadIfActive() else {
                                self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                self.telemetry.recordCacheInvalidation()
                                endDiskWriteOnce?.complete(.success(()))
                                finishSlot()
                                ctx.complete(.failure(POSIXError(.ECANCELED)))
                                return
                            }
                            Self.copySubrangeInPlace(inputData, into: &block, at: plan.skip, count: plan.count)
                            let immutableBlock = block
                            let cachedBlock: Data? = self.ramCacheBytes > 0 ? immutableBlock : nil
                            writeDispatched.store(true, ordering: .releasing)
                            self.rawWriteAsync(
                                offset: plan.alignedOffset,
                                data: immutableBlock,
                                requestID: opID,
                                frontendReceivedNanos: frontendReceived,
                                completion: { [weak self] writeResult, writeDidTimeOut in
                                    guard let self else {
                                        if !writeDidTimeOut {
                                            endDiskWriteOnce?.complete(.success(()))
                                            finishSlot()
                                        }
                                        ctx.complete(.failure(POSIXError(.EIO)))
                                        return
                                    }
                                    let completedNanos = Self.now()
                                    let daemonNanos = completedNanos &- dispatchedNanos
                                    switch writeResult {
                                    case .failure(let err):
                                        self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                        self.telemetry.recordCacheInvalidation()
                                        self.recordWrite(
                                            offset: offset,
                                            length: plan.count,
                                            started: frontendReceived,
                                            lockedAt: admittedNanos,
                                            daemonNanos: daemonNanos,
                                            rmw: true,
                                            failed: true
                                        )
                                        if !writeDidTimeOut {
                                            endDiskWriteOnce?.complete(.success(()))
                                            finishSlot()
                                        }
                                        ctx.complete(.failure(err))
                                    case .success(let writeBackendTrace):
                                        guard self.connectionGeneration == entryGen else {
                                            let err = IOSchedulerError.staleConnectionGeneration(
                                                expected: entryGen,
                                                actual: self.connectionGeneration
                                            )
                                            self.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                            self.telemetry.recordCacheInvalidation()
                                            endDiskWriteOnce?.complete(.success(()))
                                            finishSlot()
                                            ctx.complete(.failure(err))
                                            return
                                        }
                                        if let cachedBlock {
                                            self.cache.didWrite(cachedBlock, at: plan.alignedOffset)
                                        }
                                        endDiskWriteOnce?.complete(.success(()))
                                        finishSlot()
                                        let repliedNanos = Self.now()
                                        let traceTransportDispatched = (readBackendTrace ?? writeBackendTrace).map {
                                            max(admittedNanos, min($0.transportDispatchedNanos, completedNanos))
                                        } ?? dispatchedNanos
                                        let traceBackendCompleted = (writeBackendTrace ?? readBackendTrace).map {
                                            max(traceTransportDispatched, min($0.backendCompletedNanos, repliedNanos))
                                        } ?? completedNanos
                                        self.telemetry.recordRequestCompletion(
                                            kind: .write,
                                            nanoseconds: repliedNanos &- frontendReceived
                                        )
                                        self.telemetry.recordRequestTrace(
                                            IORequestTrace(
                                                requestID: opID,
                                                entrySequence: seq,
                                                connectionGeneration: writeBackendTrace?.connectionGeneration ?? readBackendTrace?.connectionGeneration ?? entryGen,
                                                kind: .rmw,
                                                byteOffset: offset,
                                                byteLength: plan.count,
                                                fua: true,
                                                frontendReceivedNanos: frontendReceived,
                                                schedulerAdmittedNanos: admittedNanos,
                                                transportDispatchedNanos: traceTransportDispatched,
                                                backendCompletedNanos: traceBackendCompleted,
                                                frontendRepliedNanos: repliedNanos
                                            ),
                                            updateDistributions: false
                                        )
                                        self.recordWrite(
                                            offset: offset,
                                            length: plan.count,
                                            started: frontendReceived,
                                            lockedAt: admittedNanos,
                                            daemonNanos: daemonNanos,
                                            rmw: true,
                                            failed: false,
                                            countWrite: true
                                        )
                                        ctx.complete(.success(plan.count))
                                    }
                                },
                                onWireSettled: { [weak self] _, writeDidTimeOut in
                                    guard writeDidTimeOut else { return }
                                    self?.cache.writeFailed(offset: plan.alignedOffset, length: plan.alignedLength)
                                    self?.diskTier?.invalidate(offset: plan.alignedOffset, length: plan.alignedLength)
                                    self?.telemetry.recordCacheInvalidation()
                                    endDiskWriteOnce?.complete(.success(()))
                                    finishSlot()
                                }
                            )
                        }
                    },
                    onWireSettled: { [weak self] _, readDidTimeOut in
                        guard readDidTimeOut, !writeDispatched.load(ordering: .acquiring) else { return }
                        self?.diskTier?.invalidate(offset: plan.alignedOffset, length: plan.alignedLength)
                        endDiskWriteOnce?.complete(.success(()))
                        finishSlot()
                    }
                )
            }
        }
    }

    public func releaseLocalCache() { diskTier?.release() }

    /// SYNCHRONIZE CACHE. FSKit never signals barriers (see
    /// docs/fskit-notes.md), so this only runs on final close — which
    /// is why the target should also be configured write-through.
    public func flush() throws {
        try checkAlive()
        do {
            try asyncCoordinator.withSyncSlot(
                range: nil,
                isWriteLike: false,
                isFlush: true,
                inFlightBytes: 0,
                timeout: flushQueueTimeout
            ) {
                if !isBoundedRangeOrdered {
                    ioLock.lock()
                }
                defer {
                    if !isBoundedRangeOrdered { ioLock.unlock() }
                }
                let started = Self.now()
                defer {
                    let took = Self.now() &- started
                    telemetry.recordXPCDuration(nanoseconds: took)
                    telemetry.recordSCSICompletion(kind: .flush, nanoseconds: took)
                    if took >= slowIONanos {
                        fsLog.error("slow flush: \(Self.ms(took), privacy: .public) ms in the daemon")
                    }
                }
                let _: Void = try daemonCallValue { proxy, done in
                    proxy.flush(session: self.session) { e in
                        if let e {
                            done(.failure(e))
                        } else {
                            done(.success(()))
                        }
                    }
                }
                lock.lock(); flushCount += 1; lock.unlock()
            }
        } catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw recordTimeout()
        }
    }

    public func flushAsync(completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        let outerGuard = ReplyOnceGuard<Void>(completion)
        if hasFailed {
            outerGuard.complete(.failure(POSIXError(.EIO)))
            return
        }
        let frontendReceived = Self.now()
        let entryGen = connectionGeneration
        let watchdog = self.deadlineWatchdog
        let queueTimerState = OSAllocatedUnfairLock<(admittedOrCancelled: Bool, watchdogID: UInt64)>(
            initialState: (false, 0)
        )
        let cancelQueueTimer: @Sendable () -> Void = {
            let wdID = queueTimerState.withLock { s -> UInt64 in
                s.admittedOrCancelled = true
                let id = s.watchdogID
                s.watchdogID = 0
                return id
            }
            if wdID != 0 {
                watchdog.unregister(wdID)
            }
        }

        let submittedSeq = asyncCoordinator.submit(
            range: nil,
            isWriteLike: false,
            isFlush: true,
            inFlightBytes: 0,
            bufferedBytes: 0,
            frontendReceivedNanos: frontendReceived,
            onCancel: { cancelErr in
                cancelQueueTimer()
                outerGuard.complete(.failure(cancelErr))
            }
        ) { [weak self] opID, seq, admittedNanos, finishSlot in
            cancelQueueTimer()
            guard !outerGuard.hasFired else {
                finishSlot()
                return
            }
            guard let self else {
                finishSlot()
                outerGuard.complete(.failure(POSIXError(.EIO)))
                return
            }
            guard self.connectionGeneration == entryGen else {
                let err = IOSchedulerError.staleConnectionGeneration(
                    expected: entryGen,
                    actual: self.connectionGeneration
                )
                finishSlot()
                outerGuard.complete(.failure(err))
                return
            }
            let dispatchedNanos = Self.now()
            self.rawFlushAsync(
                requestID: opID,
                frontendReceivedNanos: frontendReceived,
                completion: { [weak self] flushResult, didTimeOut in
                    guard let self else {
                        if !didTimeOut { finishSlot() }
                        outerGuard.complete(.failure(POSIXError(.EIO)))
                        return
                    }
                    let completedNanos = Self.now()
                    switch flushResult {
                    case .failure(let err):
                        if !didTimeOut {
                            finishSlot()
                        }
                        outerGuard.complete(.failure(err))
                    case .success(let backendTrace):
                        guard self.connectionGeneration == entryGen else {
                            let err = IOSchedulerError.staleConnectionGeneration(
                                expected: entryGen,
                                actual: self.connectionGeneration
                            )
                            if !didTimeOut {
                                finishSlot()
                            }
                            outerGuard.complete(.failure(err))
                            return
                        }
                        self.lock.lock()
                        self.flushCount += 1
                        self.lock.unlock()
                        finishSlot()
                        let repliedNanos = Self.now()
                        let traceTransportDispatched = backendTrace.map {
                            max(admittedNanos, min($0.transportDispatchedNanos, completedNanos))
                        } ?? dispatchedNanos
                        let traceBackendCompleted = backendTrace.map {
                            max(traceTransportDispatched, min($0.backendCompletedNanos, repliedNanos))
                        } ?? completedNanos
                        self.telemetry.recordRequestCompletion(
                            kind: .flush,
                            nanoseconds: repliedNanos &- frontendReceived
                        )
                        self.telemetry.recordRequestTrace(
                            IORequestTrace(
                                requestID: opID,
                                entrySequence: seq,
                                connectionGeneration: backendTrace?.connectionGeneration ?? entryGen,
                                kind: .flush,
                                byteOffset: 0,
                                byteLength: 0,
                                fua: true,
                                frontendReceivedNanos: frontendReceived,
                                schedulerAdmittedNanos: admittedNanos,
                                transportDispatchedNanos: traceTransportDispatched,
                                backendCompletedNanos: traceBackendCompleted,
                                frontendRepliedNanos: repliedNanos
                            ),
                            updateDistributions: false
                        )
                        outerGuard.complete(.success(()))
                    }
                },
                onWireSettled: { _, didTimeOut in
                    if didTimeOut {
                        finishSlot()
                    }
                }
            )
        }
        // Bound queue wait time behind any wedged/timed-out write so `flushAsync`
        // (and unmount/close/synchronize) can never deadlock indefinitely.
        if let seq = submittedSeq, !queueTimerState.withLock({ $0.admittedOrCancelled }) {
            let wdID = watchdog.register(timeoutNanos: flushQueueTimeoutNanos) { [weak self] in
                guard let self else { return }
                _ = self.asyncCoordinator.cancelQueued(entrySequence: seq, makeReason: {
                    self.recordTimeout()
                })
            }
            let unregisterNow = queueTimerState.withLock { s -> Bool in
                if s.admittedOrCancelled { return true }
                s.watchdogID = wdID
                return false
            }
            if unregisterNow {
                watchdog.unregister(wdID)
            }
        }
    }

    public func shutdownAsync(reason: any Error) {
        asyncCoordinator.shutdown(reason: reason)
    }

    /// Snapshot versioned JSON telemetry for this `DaemonStore` session.
    public func telemetryReport(
        targetIQN: String = "",
        lun: UInt64 = 0,
        writeThroughEnabled: Bool = true
    ) -> IOTelemetryReport {
        return telemetry.snapshot(
            sessionID: session,
            targetIQN: targetIQN,
            lun: lun,
            schedulerPolicy: schedulerPolicy.description,
            connectionGeneration: connectionGeneration,
            writeThroughEnabled: writeThroughEnabled
        )
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private static func ms(_ nanos: UInt64) -> String { String(format: "%.1f", Double(nanos) / 1e6) }

    /// One read through the store. What is not daemon round trips is waiting
    /// in the chunk cache, for another read's fetch of the same chunk.
    private func recordRead(offset: UInt64, length: Int, took: UInt64, daemonNanos: UInt64,
                            readsAhead: Int, fetchesAhead: Int) {
        recordReadCompleted(
            offset: offset,
            length: length,
            alignedLength: nil,
            servedBytes: nil,
            took: took,
            daemonNanos: daemonNanos,
            readsAhead: readsAhead,
            fetchesAhead: fetchesAhead
        )
    }

    /// Consolidated single-lock accounting for a completed read (counters +
    /// lastRequestBytes + slow-read tracking).
    private func recordReadCompleted(
        offset: UInt64,
        length: Int,
        alignedLength: Int?,
        servedBytes: Int?,
        took: UInt64,
        daemonNanos: UInt64,
        readsAhead: Int,
        fetchesAhead: Int
    ) {
        lock.lock()
        if let alignedLength {
            lastRequestBytes = alignedLength
        }
        if let servedBytes {
            readCount += 1
            readBytes += UInt64(servedBytes)
        }
        longestReadNanos = max(longestReadNanos, took)
        let slow = took >= slowIONanos
        if slow { slowReads += 1 }
        lock.unlock()
        guard slow else { return }
        let waited = took &- min(took, daemonNanos)
        fsLog.error("""
            slow read: \(length) B at \(offset) took \(Self.ms(took), privacy: .public) ms in the store — \
            \(Self.ms(daemonNanos), privacy: .public) ms in daemon round trips, \
            \(Self.ms(waited), privacy: .public) ms waiting in the chunk cache; \
            \(readsAhead) read(s) and \(fetchesAhead) daemon read(s) in flight when it arrived
            """)
    }

    /// One daemon read round trip, demand or speculative, as this side saw it:
    /// it includes XPC and the daemon's wait to start, which the daemon's own
    /// timing does not.
    private func recordFetch(offset: UInt64, length: Int, took: UInt64, ahead: Int, speculative: Bool) {
        lock.lock()
        longestFetchNanos = max(longestFetchNanos, took)
        lock.unlock()
        guard took >= slowIONanos else { return }
        fsLog.error("""
            slow daemon read (\(speculative ? "speculative" : "demand", privacy: .public)): \
            \(length) B at \(offset): \(Self.ms(took), privacy: .public) ms round trip, \
            \(ahead) other daemon read(s) in flight when it started
            """)
    }

    public func noteServedRead(offset: UInt64, length: Int, queuedNanos: UInt64, totalNanos: UInt64) {
        lock.lock()
        longestServedReadNanos = max(longestServedReadNanos, totalNanos)
        let slow = totalNanos >= slowIONanos
        if slow { slowServedReads += 1 }
        lock.unlock()
        guard slow else { return }
        fsLog.error("""
            slow read at the FSKit handler: \(length) B at \(offset): \
            \(Self.ms(totalNanos), privacy: .public) ms from FSKit handing it over to the reply, \
            \(Self.ms(queuedNanos), privacy: .public) ms of it waiting for a thread
            """)
    }

    /// Count the write, keep the longest, and log it with its breakdown when it
    /// took at least `slowIONanos`.
    private func recordWrite(offset: UInt64, length: Int, started: UInt64, lockedAt: UInt64,
                             daemonNanos: UInt64, rmw: Bool, failed: Bool, countWrite: Bool = false,
                             totalNanos: UInt64? = nil) {
        let total = totalNanos ?? (Self.now() &- started)
        lock.lock()
        if countWrite {
            writeCount += 1
            writeBytes += UInt64(length)
        }
        longestWriteNanos = max(longestWriteNanos, total)
        let slow = total >= slowIONanos
        if slow { slowWrites += 1 }
        lock.unlock()
        guard slow else { return }
        let waited = lockedAt &- started
        fsLog.error("""
            slow write: \(length) B at \(offset) took \(Self.ms(total), privacy: .public) ms — \
            \(Self.ms(waited), privacy: .public) ms waiting for ioLock, \
            \(Self.ms(daemonNanos), privacy: .public) ms in the daemon\
            \(rmw ? " (read-modify-write)" : "", privacy: .public)\(failed ? ", failed" : "", privacy: .public)
            """)
    }
}

// MARK: - Items

/// A file or directory in the FSKit LUN volume. The volume is flat: a root
/// directory containing exactly one file.
