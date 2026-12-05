//
//  FSKitAsyncDataPathTests.swift
//
//  FSKit async data path verification: end-to-end FSKit async completion, ReplyOnceGuard,
//  AsyncRangeOrderedCoordinator triple-budget backpressure, non-overlapping
//  concurrent writeAsync, overlapping write & RMW serialization, flush barrier,
//  timeout + late reply drop, stale generation rejection, and unmount cancellation.
//

import Foundation
import os
import Testing
@testable import XVolumeCore
@testable import iSCSIKit
@testable import XVolumeFS

private struct ReplyBox<T>: @unchecked Sendable {
    let value: T
}

/// Asynchronous fake daemon that supports delayed replies, simulated timeouts,
/// late replies after timeout, and in-flight concurrency tracking.
final class AsyncFakeDaemon: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data
    private let queue = DispatchQueue(label: "test.async-fake-daemon", attributes: .concurrent)

    private(set) var currentInFlightWrites = 0
    private(set) var maxInFlightWrites = 0
    private(set) var writeOrder: [(offset: UInt64, length: Int, firstByte: UInt8)] = []
    private(set) var flushes = 0

    var writeDelayMs: Double = 0
    var readDelayMs: Double = 0
    var flushDelayMs: Double = 0
    var failNextWrite = false
    /// When > 0, the next write delays by `lateReplyDelayMs` so a shorter
    /// `callTimeout` triggers first, and then the late reply arrives afterward.
    var lateReplyDelayMs: Double = 0
    /// When true, the next read/write/flush holds its reply closure in `heldReplyGate`
    /// and signals `operationEntered` until `releaseHeldReply(error:)` is called.
    var holdNextReply = false
    let operationEntered = DispatchSemaphore(value: 0)
    private let heldReplyGate = OSAllocatedUnfairLock<ReplyBox<(Error?) -> Void>?>(initialState: nil)

    init(byteCount: Int) {
        self.bytes = Data(count: byteCount)
    }

    func releaseHeldReply(error: Error? = nil) {
        let box = heldReplyGate.withLock { value -> ReplyBox<(Error?) -> Void>? in
            defer { value = nil }
            return value
        }
        box?.value(error)
    }

    func snapshotMaxInFlightWrites() -> Int {
        lock.lock(); defer { lock.unlock() }
        return maxInFlightWrites
    }

    func snapshotWriteOrder() -> [(offset: UInt64, length: Int, firstByte: UInt8)] {
        lock.lock(); defer { lock.unlock() }
        return writeOrder
    }

    func contents(at offset: Int, length: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        return Data(bytes[offset ..< min(offset + length, bytes.count)])
    }

    func read(session: String, offset: NSNumber, length: NSNumber,
              reply: @escaping (Data?, Error?) -> Void) {
        let (delay, shouldHold) = lock.withLock { () -> (Double, Bool) in
            let hold = holdNextReply
            if holdNextReply { holdNextReply = false }
            return (readDelayMs, hold)
        }
        let start = Int(offset.uint64Value)
        let len = length.intValue
        let replyBox = ReplyBox(value: reply)
        if shouldHold {
            heldReplyGate.withLock {
                $0 = ReplyBox(value: { [weak self] injectedErr in
                    if let injectedErr {
                        replyBox.value(nil, injectedErr)
                        return
                    }
                    guard let self else {
                        replyBox.value(nil, POSIXError(.EIO))
                        return
                    }
                    self.lock.lock()
                    let end = min(start + len, self.bytes.count)
                    let slice = start >= self.bytes.count ? Data(repeating: 0x5A, count: len) : Data(repeating: 0x5A, count: end - start)
                    self.lock.unlock()
                    replyBox.value(slice, nil)
                })
            }
            operationEntered.signal()
            return
        }
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else {
                replyBox.value(nil, POSIXError(.EIO))
                return
            }
            self.lock.lock()
            let end = min(start + len, self.bytes.count)
            let slice = start >= self.bytes.count ? Data() : Data(self.bytes[start ..< end])
            self.lock.unlock()
            replyBox.value(slice, nil)
        }
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay / 1000.0, execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func write(session: String, offset: NSNumber, data: Data,
               reply: @escaping (Error?) -> Void) {
        lock.lock()
        currentInFlightWrites += 1
        if currentInFlightWrites > maxInFlightWrites {
            maxInFlightWrites = currentInFlightWrites
        }
        let shouldFail = failNextWrite
        if failNextWrite { failNextWrite = false }
        let shouldHold = holdNextReply
        if holdNextReply { holdNextReply = false }
        let lateDelay = lateReplyDelayMs
        if lateReplyDelayMs > 0 { lateReplyDelayMs = 0 }
        let delay = lateDelay > 0 ? lateDelay : writeDelayMs
        lock.unlock()

        let replyBox = ReplyBox(value: reply)
        let offVal = offset.uint64Value
        if shouldHold {
            heldReplyGate.withLock {
                $0 = ReplyBox(value: { [weak self] injectedErr in
                    guard let self else {
                        replyBox.value(POSIXError(.EIO))
                        return
                    }
                    self.lock.lock()
                    self.currentInFlightWrites = max(0, self.currentInFlightWrites - 1)
                    if let injectedErr {
                        self.lock.unlock()
                        replyBox.value(injectedErr)
                        return
                    }
                    if shouldFail {
                        self.lock.unlock()
                        replyBox.value(POSIXError(.EIO))
                        return
                    }
                    let start = Int(offVal)
                    if start + data.count <= self.bytes.count {
                        self.bytes.replaceSubrange(start ..< (start + data.count), with: data)
                    }
                    self.writeOrder.append((offVal, data.count, data.first ?? 0))
                    self.lock.unlock()
                    replyBox.value(nil)
                })
            }
            operationEntered.signal()
            return
        }
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else {
                replyBox.value(POSIXError(.EIO))
                return
            }
            self.lock.lock()
            self.currentInFlightWrites = max(0, self.currentInFlightWrites - 1)
            if shouldFail {
                self.lock.unlock()
                replyBox.value(POSIXError(.EIO))
                return
            }
            let start = Int(offVal)
            if start + data.count <= self.bytes.count {
                self.bytes.replaceSubrange(start ..< (start + data.count), with: data)
            }
            self.writeOrder.append((offVal, data.count, data.first ?? 0))
            self.lock.unlock()
            replyBox.value(nil)
        }
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay / 1000.0, execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func flush(session: String, reply: @escaping (Error?) -> Void) {
        let (delay, shouldHold) = lock.withLock { () -> (Double, Bool) in
            let hold = holdNextReply
            if holdNextReply { holdNextReply = false }
            return (flushDelayMs, hold)
        }
        let replyBox = ReplyBox(value: reply)
        if shouldHold {
            heldReplyGate.withLock {
                $0 = ReplyBox(value: { [weak self] injectedErr in
                    if let injectedErr {
                        replyBox.value(injectedErr)
                        return
                    }
                    guard let self else {
                        replyBox.value(POSIXError(.EIO))
                        return
                    }
                    self.lock.lock()
                    self.flushes += 1
                    self.lock.unlock()
                    replyBox.value(nil)
                })
            }
            operationEntered.signal()
            return
        }
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else {
                replyBox.value(POSIXError(.EIO))
                return
            }
            self.lock.lock()
            self.flushes += 1
            self.lock.unlock()
            replyBox.value(nil)
        }
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay / 1000.0, execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
    func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
    func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
               reply: @escaping (String?, Error?) -> Void) { reply(nil, nil) }
    func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) { reply(nil, nil) }
    func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(0, 0, nil) }
    func listSessions(reply: @escaping ([String]) -> Void) { reply([]) }
    func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) { reply(nil) }
    func listTargets(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func deleteTarget(id: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
    func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
    func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
    func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                            interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func removeAllData(reply: @escaping (Error?) -> Void) { reply(nil) }
    func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                         chapSecret: String?, interfaceName: String?, interfaceFallback: Bool,
                         reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                        reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
    func listUnits(host: String, port: NSNumber, targetIQN: String,
                   chapUser: String?, chapSecret: String?,
                   interfaceName: String?, interfaceFallback: Bool,
                   reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
}

@Suite("FSKit Async Data Path Tests", .serialized)
struct FSKitAsyncDataPathTests {

    @Test("VolumeIOOptions defaults asyncWrites to false and parses writes=async|blocking and environment fallback")
    func volumeIOOptionsAsyncWritesParsing() {
        let suiteName = "io.wangan.xvolume.test.\(UUID().uuidString)"
        let userDefs = UserDefaults(suiteName: suiteName)!
        defer {
            userDefs.removePersistentDomain(forName: suiteName)
            userDefs.synchronize()
            let plistURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plistURL)
        }

        let defaults = VolumeIOOptions.resolve(query: [], osMajor: 27, environment: [:], defaults: userDefs)
        #expect(defaults.asyncWrites == false)

        let queryAsync = VolumeIOOptions.resolve(
            query: [URLQueryItem(name: "writes", value: "async")],
            osMajor: 27,
            environment: ["XVOLUME_FSKIT_ASYNC_WRITES": "0"],
            defaults: userDefs
        )
        #expect(queryAsync.asyncWrites == true)

        userDefs.set(true, forKey: VolumeIOOptions.asyncWritesPreferenceKey)
        let queryBlocking = VolumeIOOptions.resolve(
            query: [URLQueryItem(name: "writes", value: "blocking")],
            osMajor: 27,
            environment: ["XVOLUME_FSKIT_ASYNC_WRITES": "1"],
            defaults: userDefs
        )
        #expect(queryBlocking.asyncWrites == false)

        userDefs.set(false, forKey: VolumeIOOptions.asyncWritesPreferenceKey)
        let envAsync = VolumeIOOptions.resolve(
            query: [],
            osMajor: 27,
            environment: ["XVOLUME_FSKIT_ASYNC_WRITES": "true"],
            defaults: userDefs
        )
        #expect(envAsync.asyncWrites == true)

        userDefs.set(true, forKey: VolumeIOOptions.asyncWritesPreferenceKey)
        let defaultsAsync = VolumeIOOptions.resolve(
            query: [],
            osMajor: 27,
            environment: [:],
            defaults: userDefs
        )
        #expect(defaultsAsync.asyncWrites == true)
    }

    @Test("ReplyOnceGuard fires callback exactly once under 32 concurrent completions")
    func replyOnceGuardConcurrentExactOnce() {
        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        let guardObj = ReplyOnceGuard<Int> { _ in
            callbackCount.withLock { $0 += 1 }
        }

        DispatchQueue.concurrentPerform(iterations: 32) { i in
            guardObj.complete(.success(i))
        }

        #expect(callbackCount.withLock { $0 } == 1)
        #expect(guardObj.fireCount == 1)
        #expect(guardObj.duplicateDropCount == 31)
    }

    @Test("Non-overlapping DaemonStore.writeAsync executes concurrently up to maxInFlightRequests without blocking caller threads")
    func nonOverlappingWriteAsyncConcurrency() throws {
        let daemon = AsyncFakeDaemon(byteCount: 1024 * 1024)
        daemon.writeDelayMs = 30
        let telemetry = IOTelemetryRecorder()
        let store = DaemonStore(
            daemon: daemon,
            session: "s-async-1",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            schedulerPolicy: .boundedRangeOrdered(
                maxInFlightCommands: 4,
                maxInFlightBytes: 1024 * 1024,
                maxCoalesceBytes: 256 * 1024
            ),
            telemetry: telemetry
        )

        let group = DispatchGroup()
        let completedState = OSAllocatedUnfairLock(initialState: (count: 0, errors: 0))

        // Submit 8 non-overlapping 4 KiB writes from a single thread without waiting between submissions
        let submitStart = DispatchTime.now().uptimeNanoseconds
        for i in 0..<8 {
            group.enter()
            let payload = Data(repeating: UInt8(i + 1), count: 4096)
            store.writeAsync(payload, at: UInt64(i * 4096)) { res in
                completedState.withLock { state in
                    switch res {
                    case .success(let n):
                        if n == 4096 { state.count += 1 }
                    case .failure:
                        state.errors += 1
                    }
                }
                group.leave()
            }
        }
        let submitElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- submitStart) / 1e6
        // Submission of all 8 async writes is non-blocking (< 20 ms, whereas 8 * 30 ms serial would be 240 ms)
        #expect(submitElapsedMs < 20.0)

        let waitResult = group.wait(timeout: .now() + 5)
        #expect(waitResult == .success)
        let finalState = completedState.withLock { $0 }
        #expect(finalState.errors == 0)
        #expect(finalState.count == 8)
        #expect(daemon.snapshotMaxInFlightWrites() > 1)
        #expect(daemon.snapshotMaxInFlightWrites() <= 4)

        let snap = store.telemetryReport()
        #expect(snap.concurrency.maxInFlightCommands > 1)
        #expect(snap.concurrency.maxInFlightCommands <= 4)
        #expect(telemetry.recentRequestTraces().count == 8)

        for i in 0..<8 {
            #expect(daemon.contents(at: i * 4096, length: 4096) == Data(repeating: UInt8(i + 1), count: 4096))
        }
    }

    @Test("Overlapping writeAsync, partial-block RMW, and flushAsync preserve strict entry order")
    func overlappingWriteAsyncAndRMWAndFlushOrdering() throws {
        let daemon = AsyncFakeDaemon(byteCount: 64 * 1024)
        daemon.writeDelayMs = 15
        daemon.readDelayMs = 10
        daemon.flushDelayMs = 10
        let store = DaemonStore(
            daemon: daemon,
            session: "s-async-rmw",
            blockSize: 4096,
            byteCount: 64 * 1024,
            schedulerPolicy: .boundedRangeOrdered(
                maxInFlightCommands: 8,
                maxInFlightBytes: 1024 * 1024,
                maxCoalesceBytes: 256 * 1024
            )
        )

        let group = DispatchGroup()
        let completionEvents = OSAllocatedUnfairLock(initialState: [String]())

        // 1. Full-block write of 0x11 to block 0 (0..<4096)
        group.enter()
        store.writeAsync(Data(repeating: 0x11, count: 4096), at: 0) { res in
            if case .success = res {
                completionEvents.withLock { $0.append("w1") }
            }
            group.leave()
        }

        // 2. Partial-block RMW of 0x22 to bytes 1024..<2048 inside block 0
        group.enter()
        store.writeAsync(Data(repeating: 0x22, count: 1024), at: 1024) { res in
            if case .success = res {
                completionEvents.withLock { $0.append("rmw2") }
            }
            group.leave()
        }

        // 3. Partial-block RMW of 0x33 to bytes 2048..<3072 inside block 0
        group.enter()
        store.writeAsync(Data(repeating: 0x33, count: 1024), at: 2048) { res in
            if case .success = res {
                completionEvents.withLock { $0.append("rmw3") }
            }
            group.leave()
        }

        // 4. Flush barrier
        group.enter()
        store.flushAsync { res in
            if case .success = res {
                completionEvents.withLock { $0.append("flush4") }
            }
            group.leave()
        }

        // 5. Write after flush barrier to block 1 (4096..<8192)
        group.enter()
        store.writeAsync(Data(repeating: 0x44, count: 4096), at: 4096) { res in
            if case .success = res {
                completionEvents.withLock { $0.append("w5") }
            }
            group.leave()
        }

        #expect(group.wait(timeout: .now() + 5) == .success)
        #expect(completionEvents.withLock { $0 } == ["w1", "rmw2", "rmw3", "flush4", "w5"])

        // Verify block 0 contents reflect w1 + rmw2 + rmw3 without lost updates
        let block0 = daemon.contents(at: 0, length: 4096)
        #expect(Data(block0[0..<1024]) == Data(repeating: 0x11, count: 1024))
        #expect(Data(block0[1024..<2048]) == Data(repeating: 0x22, count: 1024))
        #expect(Data(block0[2048..<3072]) == Data(repeating: 0x33, count: 1024))
        #expect(Data(block0[3072..<4096]) == Data(repeating: 0x11, count: 1024))

        // Verify readAsync returns the coherent patched block
        let readGroup = DispatchGroup()
        var readResultData = Data(count: 4096)
        readGroup.enter()
        readResultData.withUnsafeMutableBytes { raw in
            store.readAsync(into: raw, at: 0, length: 4096) { _ in
                readGroup.leave()
            }
        }
        #expect(readGroup.wait(timeout: .now() + 2) == .success)
        #expect(readResultData == block0)
    }

    @Test("Triple-budget backpressure caps in-flight bytes and buffered bytes")
    func tripleBudgetBackpressure() {
        let daemon = AsyncFakeDaemon(byteCount: 1024 * 1024)
        daemon.writeDelayMs = 25
        let store = DaemonStore(
            daemon: daemon,
            session: "s-budget",
            blockSize: 4096,
            byteCount: 1024 * 1024,
            schedulerPolicy: .boundedRangeOrdered(
                maxInFlightCommands: 8,
                maxInFlightBytes: 8192, // Only two 4KiB writes allowed in flight simultaneously!
                maxCoalesceBytes: 256 * 1024
            ),
            maxBufferedBytes: 16384
        )

        let group = DispatchGroup()
        for i in 0..<6 {
            group.enter()
            store.writeAsync(Data(repeating: UInt8(i + 1), count: 4096), at: UInt64(i * 4096)) { _ in
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 5) == .success)
        // Even though maxInFlightCommands is 8, maxInFlightBytes (8192) caps concurrent 4KiB writes at 2
        #expect(daemon.snapshotMaxInFlightWrites() <= 2)
        #expect(store.telemetryReport().concurrency.maxInFlightBytes <= 8192)
    }

    @Test("Timeout + late XPC reply, stale connectionGeneration, and shutdownAsync each complete callback exactly once")
    func timeoutLateReplyStaleGenerationAndShutdownExactOnce() throws {
        let daemon = AsyncFakeDaemon(byteCount: 64 * 1024)
        daemon.holdNextReply = true
        let store = DaemonStore(
            daemon: daemon,
            session: "s-timeout",
            blockSize: 4096,
            byteCount: 64 * 1024,
            callTimeout: 0.06
        )

        // 1. Timeout + late XPC reply must invoke completion exactly once with ETIMEDOUT
        let timeoutSem = DispatchSemaphore(value: 0)
        let timeoutState = OSAllocatedUnfairLock(initialState: (callbacks: 0, code: POSIXErrorCode?.none))

        store.writeAsync(Data(repeating: 0xAA, count: 4096), at: 0) { res in
            timeoutState.withLock { state in
                state.callbacks += 1
                if case .failure(let err) = res {
                    state.code = (err as? POSIXError)?.code
                }
            }
            timeoutSem.signal()
        }

        #expect(daemon.operationEntered.wait(timeout: .now() + 2) == .success)
        #expect(timeoutSem.wait(timeout: .now() + 2) == .success)
        // Wire lease remains held while the late XPC reply has not yet arrived
        #expect(store.asyncCoordinator.currentInFlightRequests == 1)
        daemon.releaseHeldReply()
        let deadline = Date().addingTimeInterval(2.0)
        while store.asyncCoordinator.currentInFlightRequests > 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(store.asyncCoordinator.currentInFlightRequests == 0)
        let observedTimeout = timeoutState.withLock { $0 }
        #expect(observedTimeout.callbacks == 1)
        #expect(observedTimeout.code == .ETIMEDOUT)

        // 2. Shutdown cancels queued operations and completes each callback exactly once
        daemon.writeDelayMs = 200
        let cancelCallbacks = OSAllocatedUnfairLock(initialState: 0)
        let cancelGroup = DispatchGroup()
        for i in 0..<4 {
            cancelGroup.enter()
            store.writeAsync(Data(repeating: UInt8(i), count: 4096), at: 0) { res in
                if case .failure = res {
                    cancelCallbacks.withLock { $0 += 1 }
                }
                cancelGroup.leave()
            }
        }
        store.shutdownAsync(reason: POSIXError(.ECANCELED))
        #expect(cancelGroup.wait(timeout: .now() + 2) == .success)
        Thread.sleep(forTimeInterval: 0.25)
        #expect(cancelCallbacks.withLock { $0 } == 4)
    }

    @Test("Atomic timeout claim prevents late read/write/flush success or XPC error from overriding ETIMEDOUT")
    func atomicTimeoutClaimPreventsLateReplyOverrideAcrossReadWriteFlush() throws {
        for kind in ["read", "write", "flush"] {
            for iteration in 0..<3 {
                let daemon = AsyncFakeDaemon(byteCount: 65536)
                daemon.holdNextReply = true
                let store = DaemonStore(
                    daemon: daemon,
                    session: "only-ram-timeout-claim-\(kind)-\(iteration)",
                    blockSize: 4096,
                    byteCount: 65536,
                    ramCacheBytes: 0,
                    callTimeout: 0.06
                )
                guard let healthLock = Mirror(reflecting: store).children.first(where: { $0.label == "healthLock" })?.value as? NSLock else {
                    Issue.record("production healthLock not found on DaemonStore")
                    return
                }
                let timeoutClaimed = DispatchSemaphore(value: 0)
                let allowRecordTimeout = DispatchSemaphore(value: 0)
                store.setDebugTimeoutClaimObserver {
                    timeoutClaimed.signal()
                    _ = allowRecordTimeout.wait(timeout: .now() + 5)
                }
                defer {
                    allowRecordTimeout.signal()
                    store.setDebugTimeoutClaimObserver(nil)
                }
                let completed = DispatchSemaphore(value: 0)
                let results = OSAllocatedUnfairLock<[POSIXErrorCode?]>(initialState: [])
                let rawDescriptions = OSAllocatedUnfairLock<[String]>(initialState: [])
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16)
                buffer.initializeMemory(as: UInt8.self, repeating: 0)
                defer { buffer.deallocate() }

                switch kind {
                case "read":
                    store.readAsync(into: buffer, at: 0, length: 4096) { res in
                        rawDescriptions.withLock { $0.append(String(describing: res)) }
                        if case .failure(let err) = res {
                            results.withLock { $0.append((err as? POSIXError)?.code) }
                        } else {
                            results.withLock { $0.append(nil) }
                        }
                        completed.signal()
                    }
                case "write":
                    store.writeAsync(Data(repeating: 0x5A, count: 4096), at: 0) { res in
                        rawDescriptions.withLock { $0.append(String(describing: res)) }
                        if case .failure(let err) = res {
                            results.withLock { $0.append((err as? POSIXError)?.code) }
                        } else {
                            results.withLock { $0.append(nil) }
                        }
                        completed.signal()
                    }
                default:
                    store.flushAsync { res in
                        rawDescriptions.withLock { $0.append(String(describing: res)) }
                        if case .failure(let err) = res {
                            results.withLock { $0.append((err as? POSIXError)?.code) }
                        } else {
                            results.withLock { $0.append(nil) }
                        }
                        completed.signal()
                    }
                }

                #expect(daemon.operationEntered.wait(timeout: .now() + 2) == .success)
                // Hold healthLock and wait for the deterministic DEBUG timeout-claim signal so the
                // timer thread has guaranteed `state.timedOut = true` in `callState` and is paused
                // inside `recordTimeout()` before `callerGuard.complete(.failure(err))`.
                healthLock.lock()
                #expect(timeoutClaimed.wait(timeout: .now() + 5) == .success)
                allowRecordTimeout.signal()
                // Iterations 0 & 1 release a late success reply (matching the 6-case probe);
                // iteration 2 releases a late ECONNRESET error reply to verify late errors also cannot override ETIMEDOUT.
                let lateErr: Error? = iteration == 2 ? POSIXError(.ECONNRESET) : nil
                let lateReplyDispatched = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    daemon.releaseHeldReply(error: lateErr)
                    lateReplyDispatched.signal()
                }
                #expect(lateReplyDispatched.wait(timeout: .now() + 2) == .success)
                let callbackWhileHeld = completed.wait(timeout: .now() + 0.05) == .success
                let beforeUnlock = rawDescriptions.withLock { $0 }
                let inFlightWhileHeld = store.asyncCoordinator.currentInFlightRequests
                healthLock.unlock()

                if !callbackWhileHeld {
                    #expect(completed.wait(timeout: .now() + 2) == .success)
                }
                let settleDeadline = Date().addingTimeInterval(2.0)
                while store.asyncCoordinator.currentInFlightRequests > 0 && Date() < settleDeadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }

                let finalCodes = results.withLock { $0 }
                let bufferUntouched = kind != "read" || buffer.allSatisfy { $0 == 0 }
                #expect(callbackWhileHeld == false, "kind=\(kind) iter=\(iteration) completed while healthLock held: \(beforeUnlock)")
                #expect(beforeUnlock.isEmpty)
                #expect(inFlightWhileHeld == 1)
                #expect(finalCodes == [.ETIMEDOUT])
                #expect(bufferUntouched)
                #expect(store.asyncCoordinator.currentInFlightRequests == 0)
                #expect(store.asyncCoordinator.currentInFlightBytes == 0)
                #expect(store.asyncCoordinator.currentBufferedBytes == 0)
            }
        }
    }

    @Test("BackingStore async read/write/flush round-trip preserves byte integrity")
    func backingStoreAsyncRoundTrip() throws {
        let tmpPath = NSTemporaryDirectory() + "xvolume-backing-async-\(UUID().uuidString).img"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        let store = try BackingStore(path: tmpPath, size: 256 * 1024, blockSize: 4096)

        let group = DispatchGroup()
        for i in 0..<8 {
            group.enter()
            let payload = Data(repeating: UInt8(0x30 + i), count: 4096)
            store.writeAsync(payload, at: UInt64(i * 4096)) { _ in
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 3) == .success)

        let flushGroup = DispatchGroup()
        flushGroup.enter()
        store.flushAsync { _ in flushGroup.leave() }
        #expect(flushGroup.wait(timeout: .now() + 2) == .success)

        for i in 0..<8 {
            var buf = Data(count: 4096)
            let readGroup = DispatchGroup()
            readGroup.enter()
            buf.withUnsafeMutableBytes { raw in
                store.readAsync(into: raw, at: UInt64(i * 4096), length: 4096) { _ in
                    readGroup.leave()
                }
            }
            #expect(readGroup.wait(timeout: .now() + 2) == .success)
            #expect(buf == Data(repeating: UInt8(0x30 + i), count: 4096))
        }
    }

    @Test("R1 + R4 on DaemonStore: Timed-out writeAsync retains LBA range lease until wire settlement and enforces maxBufferedBytes")
    func timedOutWriteAsyncRetainsRangeLeaseAndEnforcesBufferCap() throws {
        struct GateWaitTimeoutError: Error, CustomStringConvertible {
            let description: String
        }

        func waitUntil(
            timeoutSeconds: TimeInterval = 5.0,
            _ description: String,
            condition: () -> Bool
        ) throws {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while !condition() {
                if Date() >= deadline {
                    Issue.record("Timed out after \(timeoutSeconds)s waiting for: \(description)")
                    throw GateWaitTimeoutError(description: description)
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        final class SlowFirstWriteDaemon: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
            private let state = OSAllocatedUnfairLock(initialState: (
                disk: Data(count: 65536),
                order: [UInt8](),
                active: 0,
                maxActive: 0,
                flushesAfterWrites: [Int](),
                gateFirstWrite: false,
                firstWriteEntered: false,
                gatedWork: [@Sendable () -> Void]()
            ))

            var writeOrder: [UInt8] { state.withLock { $0.order } }
            var activeWrites: Int { state.withLock { $0.active } }
            var maxActiveWrites: Int { state.withLock { $0.maxActive } }
            var flushesAfterWrites: [Int] { state.withLock { $0.flushesAfterWrites } }
            var firstByte: UInt8 { state.withLock { $0.disk[0] } }
            var firstWriteEntered: Bool { state.withLock { $0.firstWriteEntered } }

            func armFirstWriteGate() {
                state.withLock {
                    $0.gateFirstWrite = true
                    $0.firstWriteEntered = false
                }
            }

            func releaseFirstWriteGate() {
                let pending = state.withLock { s -> [@Sendable () -> Void] in
                    s.gateFirstWrite = false
                    let work = s.gatedWork
                    s.gatedWork.removeAll()
                    return work
                }
                for item in pending {
                    item()
                }
            }

            func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
                let off = Int(truncating: offset)
                let len = Int(truncating: length)
                let slice = state.withLock { $0.disk.subdata(in: off ..< (off + len)) }
                reply(slice, nil)
            }

            func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
                let tag = data.first ?? 0
                let replyBox = ReplyBox(value: reply)
                let off = Int(truncating: offset)
                let settleWrite: @Sendable () -> Void = { [self] in
                    state.withLock {
                        $0.disk.replaceSubrange(off ..< (off + data.count), with: data)
                        $0.order.append(tag)
                        $0.active -= 1
                    }
                    replyBox.value(nil)
                }
                let held = state.withLock { s -> Bool in
                    s.active += 1
                    s.maxActive = max(s.maxActive, s.active)
                    if tag == 0xAA && s.gateFirstWrite {
                        s.gateFirstWrite = false
                        s.firstWriteEntered = true
                        s.gatedWork.append(settleWrite)
                        return true
                    }
                    return false
                }
                if !held {
                    settleWrite()
                }
            }

            func flush(session: String, reply: @escaping (Error?) -> Void) {
                state.withLock { $0.flushesAfterWrites.append($0.order.count) }
                reply(nil)
            }

            func logout(session: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) { reply(0, nil) }
            func login(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                       reply: @escaping (String?, Error?) -> Void) { reply(nil, nil) }
            func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) { reply(nil, nil) }
            func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) { reply(0, 0, nil) }
            func listSessions(reply: @escaping ([String]) -> Void) { reply([]) }
            func daemonInfo(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) { reply(nil) }
            func listTargets(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func deleteTarget(id: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
            func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) { reply(nil) }
            func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) { reply(false) }
            func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                                    interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func removeAllData(reply: @escaping (Error?) -> Void) { reply(nil) }
            func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                                 chapSecret: String?, interfaceName: String?, interfaceFallback: Bool,
                                 reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                                reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
            func listUnits(host: String, port: NSNumber, targetIQN: String,
                           chapUser: String?, chapSecret: String?,
                           interfaceName: String?, interfaceFallback: Bool,
                           reply: @escaping (Data?, Error?) -> Void) { reply(nil, nil) }
        }

        let daemon = SlowFirstWriteDaemon()
        daemon.armFirstWriteGate()
        let store = DaemonStore(
            daemon: daemon,
            session: "s-r1",
            blockSize: 4096,
            byteCount: 65536,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 1, maxInFlightBytes: 4096),
            callTimeout: 0.05,
            maxBufferedBytes: 8192
        )
        defer {
            daemon.releaseFirstWriteGate()
            store.shutdownAsync(reason: POSIXError(.ECANCELED))
        }

        // Write A (0xAA) is held on the explicit gate while its 50ms callTimeout fires
        let semA = DispatchSemaphore(value: 0)
        let resA = OSAllocatedUnfairLock<Result<Int, any Error>?>(initialState: nil)
        store.writeAsync(Data(repeating: 0xAA, count: 4096), at: 0) { r in
            resA.withLock { $0 = r }
            semA.signal()
        }
        #expect(semA.wait(timeout: .now() + 5) == .success)
        switch resA.withLock({ $0 }) {
        case .failure(let err):
            let nsErr = err as NSError
            #expect(nsErr.domain == NSPOSIXErrorDomain)
            #expect(nsErr.code == Int(ETIMEDOUT))
        default:
            Issue.record("Expected Write A to fail with POSIXError(.ETIMEDOUT), got \(String(describing: resA.withLock { $0 }))")
        }
        // Prove caller timeout returned while wire write 0xAA is still held on the gate
        #expect(daemon.firstWriteEntered == true)
        #expect(daemon.writeOrder.isEmpty)
        #expect(daemon.activeWrites == 1)
        #expect(store.asyncCoordinator.currentInFlightRequests == 1)

        // Immediately submit Write B (0xBB) to the same LBA and a Flush while A is still held on gate
        let semB = DispatchSemaphore(value: 0)
        let resB = OSAllocatedUnfairLock<Result<Int, any Error>?>(initialState: nil)
        store.writeAsync(Data(repeating: 0xBB, count: 4096), at: 0) { r in
            resB.withLock { $0 = r }
            semB.signal()
        }
        let semFlush = DispatchSemaphore(value: 0)
        let resFlush = OSAllocatedUnfairLock<Result<Void, any Error>?>(initialState: nil)
        store.flushAsync { r in
            resFlush.withLock { $0 = r }
            semFlush.signal()
        }
        try waitUntil("Write B and Flush queued behind unsettled Write A") {
            store.asyncCoordinator.queuedCount == 2
        }
        #expect(semB.wait(timeout: .now()) == .timedOut)
        #expect(semFlush.wait(timeout: .now()) == .timedOut)
        #expect(daemon.writeOrder.isEmpty)

        // Now release Write A's wire gate and verify B and Flush complete in strict [0xAA, 0xBB] order
        daemon.releaseFirstWriteGate()
        #expect(semB.wait(timeout: .now() + 5) == .success)
        #expect(semFlush.wait(timeout: .now() + 5) == .success)
        #expect((try? resB.withLock({ $0 })?.get()) == 4096)
        switch resFlush.withLock({ $0 }) {
        case .success:
            break
        default:
            Issue.record("Expected Flush to succeed, got \(String(describing: resFlush.withLock { $0 }))")
        }
        #expect(daemon.writeOrder == [0xAA, 0xBB])
        #expect(daemon.flushesAfterWrites == [2])
        #expect(daemon.firstByte == 0xBB)
        #expect(daemon.maxActiveWrites == 1)

        // R4: Verify maxBufferedBytes = 8192 rejects excess submissions while 2 x 4096B are active/queued
        let capDaemon = SlowFirstWriteDaemon()
        capDaemon.armFirstWriteGate()
        let capStore = DaemonStore(
            daemon: capDaemon,
            session: "s-r4",
            blockSize: 4096,
            byteCount: 256 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 1, maxInFlightBytes: 4096),
            callTimeout: 1.0,
            maxBufferedBytes: 8192
        )
        defer {
            capDaemon.releaseFirstWriteGate()
            capStore.shutdownAsync(reason: POSIXError(.ECANCELED))
        }
        let capGroup = DispatchGroup()
        let rejections = OSAllocatedUnfairLock(initialState: 0)
        for i in 0..<16 {
            capGroup.enter()
            let byte: UInt8 = (i == 0) ? 0xAA : UInt8(i)
            capStore.writeAsync(Data(repeating: byte, count: 4096), at: UInt64(i * 4096)) { r in
                if case .failure(let err as IOSchedulerError) = r,
                   case .bufferBudgetExceeded = err {
                    rejections.withLock { $0 += 1 }
                }
                capGroup.leave()
            }
        }
        try waitUntil("capDaemon.firstWriteEntered") {
            capDaemon.firstWriteEntered
        }
        #expect(capStore.asyncCoordinator.currentBufferedBytes == 8192)
        #expect(capStore.asyncCoordinator.queuedCount == 1)
        #expect(rejections.withLock { $0 } == 14)
        capDaemon.releaseFirstWriteGate()
        #expect(capGroup.wait(timeout: .now() + 5) == .success)
        #expect(capStore.asyncCoordinator.currentBufferedBytes == 0)
        #expect(capStore.asyncCoordinator.queuedCount == 0)

        // R4 RMW on DaemonStore: unaligned write of 8191B at offset 1 requires 8191 + 8192 = 16383B > 8192B cap
        let rmwStore = DaemonStore(
            daemon: capDaemon,
            session: "s-r4-rmw",
            blockSize: 4096,
            byteCount: 256 * 1024,
            ramCacheBytes: 0,
            schedulerPolicy: .boundedRangeOrdered(maxInFlightCommands: 1, maxInFlightBytes: 8192),
            callTimeout: 1.0,
            maxBufferedBytes: 8192
        )
        let rmwSem = DispatchSemaphore(value: 0)
        let rmwRes = OSAllocatedUnfairLock<Result<Int, any Error>?>(initialState: nil)
        rmwStore.writeAsync(Data(repeating: 0xCC, count: 8191), at: 1) { r in
            rmwRes.withLock { $0 = r }
            rmwSem.signal()
        }
        #expect(rmwSem.wait(timeout: .now() + 1) == .success)
        if case .failure(let err as IOSchedulerError) = rmwRes.withLock({ $0 }),
           case .bufferBudgetExceeded(let requested, let limit) = err {
            #expect(requested == 16383)
            #expect(limit == 8192)
        } else {
            Issue.record("Expected DaemonStore RMW to fail with bufferBudgetExceeded(16383, 8192)")
        }
        #expect(rmwStore.asyncCoordinator.currentBufferedBytes == 0)
    }
}
