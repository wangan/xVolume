//
//  DriverKit virtual SCSI HBA bridge — compiled when XVOLUME_DRIVERKIT is enabled.
//
//  Default builds ship the FSKit + DiskImages backend, for two
//  independent reasons: the APFS wedge documented in
//  docs/feedback-virtual-scsi-wedge.md reproduces with iSCSI removed entirely,
//  and the DriverKit family entitlements are approval-gated by Apple, so their
//  presence makes every Developer ID export fail at profile resolution.
//
//  Enable explicitly when building the DriverKit virtual SCSI HBA stack:
//
//      swift build -Xswiftc -DXVOLUME_DRIVERKIT
//      xcodebuild ... SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) XVOLUME_DRIVERKIT'
//
//  See scripts/vm-deploy-dext.sh for DriverKit deployment details.
//

#if canImport(IOKit)
import Foundation
import IOKit
import XVolumeCore
import os

// MARK: - Wire contract
//
// Everything in this section mirrors apps/Shared/xVolumeUserClientShared.h,
// which is the SOURCE OF TRUTH for the daemon<->dext contract. That header
// lives in the Xcode app project and is not reachable from this SwiftPM
// target (no bridging header here), so the values are restated. If the header
// changes, change these to match.

/// Public ABI constants mirroring `apps/Shared/xVolumeUserClientShared.h` and
/// `apps/xVolumeDext/TaskDataBufferLifetime.h`.
public enum DextWireABI {
    public static let ringSlotCount: Int = 256
    public static let maxAdvertisedTaskCount: Int = 192
    public static let slotPayloadBytes: Int = 65_536
    public static let dataRegionBytes: Int = 256 * 65_536
    public static let softwareIOMaxSegmentCount: Int = 16
    public static let maxSegmentCount: Int = softwareIOMaxSegmentCount
    public static let maxSegmentByteCount: Int = 65_536
    public static let maxTransferByteCount: Int = 65_536
    public static let softwareIODMAAlignmentBytes: Int = 1
    public static let softwareIOMinSegmentAlignmentBytes: Int = 1
    public static let pre27_3SafeMaxSegmentCount: Int = 2
    public static let pre27_3SafeMaxSegmentByteCount: Int = 4096
    public static let pre27_3SafeMaxTransferByteCount: Int = 4096
    public static let pre27_3SafeDMAAlignmentBytes: Int = 1
    public static let pre27_3SafeMinSegmentAlignmentBytes: Int = 4096
    public static let dmaSpecAlignmentPropertyKey: String = "XVolumeDMASpecAlignmentByteCount"
    public static let hbaDataAlignmentMask: UInt64 = 0xFFFF_FFFF_FFFF_F000
    public static let ringHeaderBytes: Int = 64
    public static let requestSlotBytes: Int = 56
    public static let completionSlotBytes: Int = 120
    public static let batchMaxItems: Int = 32
    public static let fetchBatchHeaderBytes: Int = 8
    public static let fetchBatchCountOffset: Int = 0
    public static let fetchBatchReservedOffset: Int = 4
    public static let fetchBatchItemsOffset: Int = 8
    public static let fetchBatchItemBytes: Int = 48
    public static let fetchItemTaskTagOffset: Int = 0
    public static let fetchItemSlotIndexOffset: Int = 8
    public static let fetchItemTargetIDOffset: Int = 12
    public static let fetchItemLUNOffset: Int = 16
    public static let fetchItemDirectionOffset: Int = 20
    public static let fetchItemTransferLengthOffset: Int = 24
    public static let fetchItemCDBLengthOffset: Int = 28
    public static let fetchItemCDBOffset: Int = 32
    public static let fetchItemCDBSize: Int = 16
    public static let fetchBatchOutputBytes: Int = fetchBatchHeaderBytes + batchMaxItems * fetchBatchItemBytes // 1,544 B (< 4 KiB inline)
    public static let completeBatchHeaderBytes: Int = 8
    public static let completeBatchCountOffset: Int = 0
    public static let completeBatchReservedOffset: Int = 4
    public static let completeBatchItemsOffset: Int = 8
    public static let completeBatchItemBytes: Int = 24
    public static let completeItemTaskTagOffset: Int = 0
    public static let completeItemSlotIndexOffset: Int = 8
    public static let completeItemSCSIStatusOffset: Int = 12
    public static let completeItemDataLengthOffset: Int = 16
    public static let completeItemSenseLengthOffset: Int = 20
    public static let completeBatchInputBytes: Int = completeBatchHeaderBytes + batchMaxItems * completeBatchItemBytes // 776 B (< 4 KiB inline)
    public static let defaultMaxCoalesceBytes: Int = 262_144         // 256 KiB
    public static let defaultReadAheadWindowBytes: Int = 262_144     // 256 KiB
    public static let defaultReadAheadMaxWindows: Int = 32           // 8 MiB max cached bytes
    public static let defaultReadAheadPrefetchDepth: Int = 4         // 4 x 256 KiB = 1 MiB pipelined BDP
    public static let dextBundleID: String = "io.wangan.xvolume.dext"
    public static let userClientAccessEntitlementKey: String = "com.apple.developer.driverkit.userclient-access"

    public static func effectiveMaxSegmentCount(softwareIOEnabled: Bool) -> Int {
        softwareIOEnabled ? softwareIOMaxSegmentCount : pre27_3SafeMaxSegmentCount
    }

    public static func effectiveMaxTransferBytes(softwareIOEnabled: Bool) -> Int {
        softwareIOEnabled ? maxTransferByteCount : pre27_3SafeMaxTransferByteCount
    }

    public static func effectiveDMAAlignmentBytes(softwareIOEnabled: Bool) -> Int {
        softwareIOEnabled ? softwareIODMAAlignmentBytes : pre27_3SafeDMAAlignmentBytes
    }

    public static func effectiveMinSegmentAlignmentBytes(softwareIOEnabled: Bool) -> Int {
        softwareIOEnabled ? softwareIOMinSegmentAlignmentBytes : pre27_3SafeMinSegmentAlignmentBytes
    }

    public static func vpdBlockLimitsMaxBlocks(maxTransferBytes: Int, blockSize: Int) -> UInt32 {
        let bs = blockSize > 0 ? blockSize : 4096
        let blocks = maxTransferBytes / bs
        return UInt32(max(1, blocks))
    }
}

/// External method selectors on the dext's IOUserClient.
public enum DextSelector {
    public static let publishLUN: UInt32 = 0     // in: blockSize, blockCount
    public static let unpublishLUN: UInt32 = 1   // no args
    public static let setRingBuffer: UInt32 = 2  // memory type for CopyClientMemoryForType
    public static let fetchTask: UInt32 = 3      // out: 9 scalars, see FetchScalar
    public static let completeTask: UInt32 = 4   // in: 4 scalars, see CompleteScalar
    public static let teardownNub: UInt32 = 5    // reboot-free upgrade: drop the nub
    public static let getStats: UInt32 = 6       // out: 12 scalars, see StatsScalar
    public static let fetchTaskBatch: UInt32 = 7 // out struct: XVolumeFetchBatchOutput (1544 B)
    public static let completeTaskBatch: UInt32 = 8 // in struct: XVolumeCompleteBatchInput (<= 776 B)
    public static let armTaskNotify: UInt32 = 9 // async scalar: one-shot AsyncCompletion task wakeup
}

/// Scalar output order for `kXVolumeUserClientGetStats`.
///
/// Read directly from the dext, deliberately bypassing os_log: when the device
/// wedges, the watchdog's log heartbeat stops, `log show` hangs, and a forced
/// power-off loses the window entirely because logd never flushed it. Bare ssh
/// still works then, so this is the one channel that can answer "did we
/// complete everything we were handed, and is our watchdog thread still alive?"
public enum StatsScalar {
    public static let parked = 0
    public static let parkFull = 1
    public static let fetched = 2
    public static let completed = 3
    public static let watchdogFail = 4
    public static let aborted = 5
    public static let zombieLate = 6
    public static let zombieExpired = 7
    public static let inflight = 8        // slots currently Parked or Fetched
    public static let zombies = 9
    public static let watchdogTick = 10   // bumps every 2s while the watchdog runs
    public static let truncated = 11      // transfers shortened to one physical segment
    public static let count = 12
}

/// One sample of the dext's task counters.
public struct DextStats: Sendable, Equatable {
    public let parked: UInt64
    public let parkFull: UInt64
    public let fetched: UInt64
    public let completed: UInt64
    public let watchdogFail: UInt64
    public let aborted: UInt64
    public let zombieLate: UInt64
    public let zombieExpired: UInt64
    public let inflight: UInt64
    public let zombies: UInt64
    public let watchdogTick: UInt64
    public let truncated: UInt64

    public init(
        parked: UInt64,
        parkFull: UInt64,
        fetched: UInt64,
        completed: UInt64,
        watchdogFail: UInt64,
        aborted: UInt64,
        zombieLate: UInt64,
        zombieExpired: UInt64,
        inflight: UInt64,
        zombies: UInt64,
        watchdogTick: UInt64,
        truncated: UInt64 = 0
    ) {
        self.parked = parked
        self.parkFull = parkFull
        self.fetched = fetched
        self.completed = completed
        self.watchdogFail = watchdogFail
        self.aborted = aborted
        self.zombieLate = zombieLate
        self.zombieExpired = zombieExpired
        self.inflight = inflight
        self.zombies = zombies
        self.watchdogTick = watchdogTick
        self.truncated = truncated
    }
}

/// Scalar output order for `kXVolumeUserClientFetchTask`.
public enum FetchScalar {
    public static let taskTag = 0        // 0 => no task pending
    public static let slotIndex = 1      // payload at slotIndex * slotPayloadBytes
    public static let targetID = 2
    public static let lun = 3
    public static let direction = 4      // 0 none, 1 device->initiator (read), 2 write
    public static let transferLength = 5
    public static let cdbLow = 6         // CDB bytes 0-7, little-endian packed
    public static let cdbHigh = 7        // CDB bytes 8-15
    public static let cdbLength = 8
    public static let count = 9
}

/// Scalar input order for `kXVolumeUserClientCompleteTask`.
public enum CompleteScalar {
    public static let taskTag = 0
    public static let scsiStatus = 1
    public static let dataLength = 2
    public static let senseLength = 3
    public static let count = 4
}

/// Transfer directions used in the fetch scalars.
public enum DextDirection {
    public static let none: UInt64 = 0
    public static let read: UInt64 = 1
    public static let write: UInt64 = 2
}

/// Per-slot data window inside the shared arena (`kXVolumeSlotPayloadBytes`).
private let slotPayloadBytes = DextWireABI.slotPayloadBytes
/// Total payload arena (`kXVolumeDataRegionBytes`), 256 slots of 64 KiB.
private let dataRegionBytes = DextWireABI.dataRegionBytes

/// SAM status bytes we hand back to the dext.
private enum SAMStatus {
    static let good: UInt8 = 0x00
    static let checkCondition: UInt8 = 0x02
}

/// The SCSI opcodes the dext can hand us for a disk LUN.
private enum SCSIOpcode {
    static let testUnitReady: UInt8 = 0x00
    static let read10: UInt8 = 0x28
    static let write10: UInt8 = 0x2A
    static let synchronizeCache10: UInt8 = 0x35
    static let read16: UInt8 = 0x88
    static let write16: UInt8 = 0x8A
    static let synchronizeCache16: UInt8 = 0x91
}

/// Sense keys / ASC-ASCQ pairs used when we have to fail a task.
private enum SenseCode {
    static let mediumError: UInt8 = 0x03           // SPC-4 MEDIUM ERROR (0x04 is HARDWARE ERROR)
    static let illegalRequest: UInt8 = 0x05
    static let ascInvalidOpcode: UInt8 = 0x20      // INVALID COMMAND OPERATION CODE
    static let ascWriteError: UInt8 = 0x0C         // WRITE ERROR (deferred write-cache failure)
    static let ascUnrecoveredRead: UInt8 = 0x11    // UNRECOVERED READ ERROR
    static let ascLBAOutOfRange: UInt8 = 0x21      // LOGICAL BLOCK ADDRESS OUT OF RANGE
    static let ascNotReady: UInt8 = 0x04           // LUN NOT READY
}

// MARK: - Errors

public enum DextBridgeError: Error, Sendable, CustomStringConvertible {
    /// No IOService matched; the dext isn't loaded/activated.
    case serviceNotFound(String)
    case openFailed(kern_return_t)
    case mapFailed(kern_return_t)
    /// `open()` hasn't been called (or `close()` already was).
    case notConnected
    case methodFailed(selector: UInt32, code: kern_return_t)

    public var description: String {
        switch self {
        case .serviceNotFound(let name):
            return "no IOService matching \"\(name)\" (is the dext activated?)"
        case .openFailed(let kr):
            return "IOServiceOpen failed: \(Self.hex(kr))"
        case .mapFailed(let kr):
            return "IOConnectMapMemory64 failed: \(Self.hex(kr))"
        case .notConnected:
            return "dext user client is not open"
        case .methodFailed(let selector, let kr):
            return "IOConnectCallScalarMethod(selector: \(selector)) failed: \(Self.hex(kr))"
        }
    }

    private static func hex(_ kr: kern_return_t) -> String {
        "0x" + String(UInt32(bitPattern: kr), radix: 16)
    }
}

// MARK: - Logging

/// File-scope so the concurrent servicing path (which is deliberately outside
/// the actor) can log without touching `DextBridge` at all.
private func dextLog(_ message: String) {
    DaemonLog.dextMessage(message)
}

/// Set XVOLUME_TRACE_TASKS=1 to log every serviced READ/WRITE with its LBA —
/// forensics for content-level bugs that per-PDU tracing can't see.
private let traceTasks = ProcessInfo.processInfo.environment["XVOLUME_TRACE_TASKS"] != nil

// MARK: - Decoding helpers
//
// Pure functions at file scope: the per-task path must not reach into the
// actor for anything, not even a static member lookup.

/// CDB bytes 0-7 arrive packed little-endian in `low`, 8-15 in `high`.
private func unpackCDB(low: UInt64, high: UInt64, count: Int = 16) -> [UInt8] {
    let n = max(0, min(16, count))
    guard n > 0 else { return [] }
    var cdb = [UInt8](repeating: 0, count: n)
    let lowCount = min(8, n)
    for i in 0 ..< lowCount {
        cdb[i] = UInt8(truncatingIfNeeded: low >> (8 * UInt64(i)))
    }
    if n > 8 {
        for i in 0 ..< (n - 8) {
            cdb[8 + i] = UInt8(truncatingIfNeeded: high >> (8 * UInt64(i)))
        }
    }
    return cdb
}

@inline(__always)
private func packCDB(_ cdb: [UInt8]) -> (low: UInt64, high: UInt64, count: UInt8) {
    let n = min(16, cdb.count)
    var low: UInt64 = 0
    var high: UInt64 = 0
    let lowCount = min(8, n)
    for i in 0 ..< lowCount {
        low |= UInt64(cdb[i]) << (8 * UInt64(i))
    }
    if n > 8 {
        for i in 0 ..< (n - 8) {
            high |= UInt64(cdb[8 + i]) << (8 * UInt64(i))
        }
    }
    return (low, high, UInt8(n))
}

/// 18-byte fixed-format sense (response code 0x70, additional length 10).
private func fixedSense(key: UInt8, asc: UInt8, ascq: UInt8) -> [UInt8] {
    var sense = [UInt8](repeating: 0, count: 18)
    sense[0] = 0x70          // current error, fixed format
    sense[2] = key & 0x0F
    sense[7] = 10            // additional sense length: 18 - 8
    sense[12] = asc
    sense[13] = ascq
    return sense
}

/// Bytes to move for a task: what the CDB asks for, never more than the
/// dext's own transfer length or one slot window.
private func transferBytes(blocks: UInt32, requested: Int, blockSize: Int) -> Int {
    let byCDB = Int(blocks) * blockSize
    let bounded = requested > 0 ? min(byCDB, requested) : byCDB
    return min(bounded, slotPayloadBytes)
}

// MARK: - Connection ownership

/// Transport abstraction over the dext's `IOUserClient` scalar methods and mapped arena,
/// enabling deterministic in-process integration testing of `DextBridge` when Apple's
/// `com.apple.developer.driverkit.family.scsicontroller` entitlement is unavailable on the host.
///
/// All arena reads, writes, and sense staging go through lease-protected methods
/// (`copyFromSlot`, `copyToSlot`, `stageSense`) rather than returning raw pointers,
/// guaranteeing that `close()` / `IOConnectUnmapMemory64` waits for all in-flight
/// arena copies to finish before unmapping.
/// One task completion entry for `DextTaskTransport.completeBatch`.
public struct DextTaskCompletion: Sendable, Equatable {
    public let taskTag: UInt64
    public let slotIndex: UInt64
    public let status: UInt8
    public let dataLength: Int
    public let senseLength: Int

    public init(
        taskTag: UInt64,
        slotIndex: UInt64 = UInt64(UInt32.max),
        status: UInt8,
        dataLength: Int,
        senseLength: Int = 0
    ) {
        self.taskTag = taskTag
        self.slotIndex = slotIndex
        self.status = status
        self.dataLength = dataLength
        self.senseLength = senseLength
    }
}

public protocol DextTaskTransport: Sendable {
    var arenaSize: Int { get }
    var failedTaskCompletions: UInt64 { get }
    /// True when `waitForTasks(maxWait:)` wakes immediately on task arrival via
    /// an event channel (e.g., IOKit `AsyncCompletion`) rather than fixed timer polling.
    var supportsEventWakeup: Bool { get }
    func callScalar(_ selector: UInt32, input: [UInt64]) throws
    func stats() throws -> DextStats
    func fetch() throws -> FetchedTask?
    func fetchBatch(maxCount: Int) throws -> [FetchedTask]
    func complete(taskTag: UInt64, status: UInt8, dataLength: Int, senseLength: Int)
    func completeOne(_ completion: DextTaskCompletion)
    func completeBatch(_ completions: [DextTaskCompletion])
    func isSlotValid(_ slot: UInt64) -> Bool
    /// When non-nil, every slot index `< limit` is valid and `>= limit` is invalid
    /// for the current open connection, avoiding per-task lock checks in batch loops.
    func validSlotLimitIfOpen() -> UInt64?
    func copyFromSlot(_ slot: UInt64, length: Int) -> Data?
    func appendFromSlot(_ slot: UInt64, length: Int, into dst: inout Data) -> Bool
    func gatherFromSlots(_ specs: [(slot: UInt64, length: Int)], into dst: inout Data) -> [Bool]
    func visitSlots(_ count: Int, specAt: (Int) -> (slot: UInt64, length: Int), body: (Int, UnsafeRawBufferPointer?) -> Void)
    func copyToSlot(_ slot: UInt64, data: Data) -> Int?
    func copySliceToSlot(_ slot: UInt64, payload: Data, offsetInPayload: Int, length: Int) -> Bool
    func scatterToSlots(_ specs: [(slot: UInt64, offsetInPayload: Int, length: Int)], payload: Data) -> [Bool]
    func scatterSinglePayloadToSlots(
        _ count: Int,
        payload: Data,
        specAt: (Int) -> (slot: UInt64, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    )
    func copyMultiToSlots(
        _ count: Int,
        specAt: (Int) -> (slot: UInt64, payload: Data, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    )
    func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int
    func waitForTasks(maxWait: Duration?) async -> Bool
    func signalWakeup()
    func close()
}

public extension DextTaskTransport {
    var failedTaskCompletions: UInt64 { 0 }
    var supportsEventWakeup: Bool { false }

    func waitForTasks(maxWait: Duration?) async -> Bool {
        let delay = maxWait ?? .microseconds(500)
        guard delay > .zero else { return false }
        do {
            try await Task.sleep(for: min(delay, .microseconds(500)))
        } catch {
            return false
        }
        return false
    }

    func signalWakeup() {}

    func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
        let limit = max(1, min(maxCount, DextWireABI.batchMaxItems))
        var out: [FetchedTask] = []
        while out.count < limit {
            do {
                guard let next = try fetch() else { break }
                out.append(next)
            } catch {
                // Never discard tasks already popped into kSlotFetched on a
                // mid-loop error; return them first and let the next poll fail.
                if !out.isEmpty { return out }
                throw error
            }
        }
        return out
    }

    func completeOne(_ completion: DextTaskCompletion) {
        completeBatch([completion])
    }

    func completeBatch(_ completions: [DextTaskCompletion]) {
        for c in completions {
            complete(
                taskTag: c.taskTag,
                status: c.status,
                dataLength: c.dataLength,
                senseLength: c.senseLength
            )
        }
    }

    func validSlotLimitIfOpen() -> UInt64? { nil }

    func appendFromSlot(_ slot: UInt64, length: Int, into dst: inout Data) -> Bool {
        guard let bytes = copyFromSlot(slot, length: length), bytes.count == length else {
            return false
        }
        dst.append(bytes)
        return true
    }

    func gatherFromSlots(_ specs: [(slot: UInt64, length: Int)], into dst: inout Data) -> [Bool] {
        var results: [Bool] = []
        results.reserveCapacity(specs.count)
        for spec in specs {
            let before = dst.count
            let ok = appendFromSlot(spec.slot, length: spec.length, into: &dst)
            if ok && (dst.count - before) == spec.length {
                results.append(true)
            } else {
                if dst.count > before {
                    dst.removeSubrange(before ..< dst.count)
                }
                results.append(false)
            }
        }
        return results
    }

    func visitSlots(_ count: Int, specAt: (Int) -> (slot: UInt64, length: Int), body: (Int, UnsafeRawBufferPointer?) -> Void) {
        for idx in 0 ..< count {
            let spec = specAt(idx)
            guard spec.length >= 0, spec.length <= DextWireABI.slotPayloadBytes else {
                body(idx, nil)
                continue
            }
            guard let bytes = copyFromSlot(spec.slot, length: spec.length), bytes.count == spec.length else {
                body(idx, nil)
                continue
            }
            bytes.withUnsafeBytes { raw in
                body(idx, raw)
            }
        }
    }

    func copySliceToSlot(_ slot: UInt64, payload: Data, offsetInPayload: Int, length: Int) -> Bool {
        if length == 0 {
            return isSlotValid(slot)
        }
        guard offsetInPayload >= 0,
              length > 0,
              length <= DextWireABI.slotPayloadBytes,
              offsetInPayload + length <= payload.count else {
            return false
        }
        if offsetInPayload == 0 && length == payload.count {
            return copyToSlot(slot, data: payload) == length
        }
        let base = payload.startIndex
        let slice = payload[(base + offsetInPayload) ..< (base + offsetInPayload + length)]
        return copyToSlot(slot, data: slice) == length
    }

    func scatterToSlots(_ specs: [(slot: UInt64, offsetInPayload: Int, length: Int)], payload: Data) -> [Bool] {
        var results: [Bool] = []
        results.reserveCapacity(specs.count)
        for spec in specs {
            results.append(copySliceToSlot(
                spec.slot,
                payload: payload,
                offsetInPayload: spec.offsetInPayload,
                length: spec.length
            ))
        }
        return results
    }

    func scatterSinglePayloadToSlots(
        _ count: Int,
        payload: Data,
        specAt: (Int) -> (slot: UInt64, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    ) {
        copyMultiToSlots(
            count,
            specAt: { idx in
                let s = specAt(idx)
                return (slot: s.slot, payload: payload, offsetInPayload: s.offsetInPayload, length: s.length)
            },
            onResult: onResult
        )
    }

    func copyMultiToSlots(
        _ count: Int,
        specAt: (Int) -> (slot: UInt64, payload: Data, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    ) {
        for idx in 0 ..< count {
            let spec = specAt(idx)
            let ok = copySliceToSlot(
                spec.slot,
                payload: spec.payload,
                offsetInPayload: spec.offsetInPayload,
                length: spec.length
            )
            onResult(idx, ok)
        }
    }
}

extension DextWireABI {
    /// Decodes raw `XVolumeFetchBatchOutput` bytes returned by `kXVolumeUserClientFetchTaskBatch`.
    static func decodeFetchBatchOutput(
        _ raw: UnsafeRawBufferPointer,
        maxCount: Int,
        slotPayloadBytes: Int = DextWireABI.slotPayloadBytes
    ) -> (kr: kern_return_t, tasks: [FetchedTask]) {
        let clampedMax = max(1, min(maxCount, batchMaxItems))
        guard let base = raw.baseAddress, raw.count >= fetchBatchHeaderBytes else {
            return (kIOReturnUnderrun, [])
        }
        let rawCount = Int(base.loadUnaligned(fromByteOffset: fetchBatchCountOffset, as: UInt32.self))
        let count = min(rawCount, clampedMax)
        guard count > 0 else { return (KERN_SUCCESS, []) }
        guard raw.count >= fetchBatchHeaderBytes + count * fetchBatchItemBytes else {
            return (kIOReturnUnderrun, [])
        }
        var decoded: [FetchedTask] = []
        decoded.reserveCapacity(count)
        for idx in 0 ..< count {
            let itemBase = fetchBatchItemsOffset + idx * fetchBatchItemBytes
            let tag = base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemTaskTagOffset,
                as: UInt64.self
            )
            guard tag != 0 else { continue }
            let slot = UInt64(base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemSlotIndexOffset,
                as: UInt32.self
            ))
            let tgt = UInt64(base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemTargetIDOffset,
                as: UInt32.self
            ))
            let lun = UInt64(base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemLUNOffset,
                as: UInt32.self
            ))
            let dir = UInt64(base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemDirectionOffset,
                as: UInt32.self
            ))
            let xfer = base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemTransferLengthOffset,
                as: UInt32.self
            )
            let cdbLen = base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemCDBLengthOffset,
                as: UInt32.self
            )
            let cdbLow = UInt64(littleEndian: base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemCDBOffset,
                as: UInt64.self
            ))
            let cdbHigh = UInt64(littleEndian: base.loadUnaligned(
                fromByteOffset: itemBase + fetchItemCDBOffset + 8,
                as: UInt64.self
            ))
            decoded.append(FetchedTask(
                taskTag: tag,
                slotIndex: slot,
                targetID: tgt,
                lun: lun,
                direction: dir,
                transferLength: Int(min(UInt64(xfer), UInt64(slotPayloadBytes))),
                cdbLow: cdbLow,
                cdbHigh: cdbHigh,
                cdbLength: Int(min(cdbLen, UInt32(fetchItemCDBSize)))
            ))
        }
        return (KERN_SUCCESS, decoded)
    }

    @inline(__always)
    private static func storeUnaligned<T>(
        _ value: T,
        to base: UnsafeMutableRawPointer,
        byteOffset: Int
    ) {
        var copy = value
        withUnsafeBytes(of: &copy) { src in
            if let srcBase = src.baseAddress {
                base.advanced(by: byteOffset).copyMemory(from: srcBase, byteCount: src.count)
            }
        }
    }

    /// Encodes up to `batchMaxItems` completions into `XVolumeCompleteBatchInput` wire format
    /// and returns the exact serialized byte length (`8 + chunkCount * 24`), or `0` on invalid buffer.
    static func encodeCompleteBatchChunk(
        _ completions: ArraySlice<DextTaskCompletion>,
        into raw: UnsafeMutableRawBufferPointer
    ) -> Int {
        let chunkCount = min(completions.count, batchMaxItems)
        let byteSize = completeBatchHeaderBytes + chunkCount * completeBatchItemBytes
        guard chunkCount > 0,
              let base = raw.baseAddress,
              raw.count >= byteSize else {
            return 0
        }
        if (UInt(bitPattern: base) & 7) == 0 {
            base.storeBytes(of: UInt32(chunkCount), toByteOffset: completeBatchCountOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(0), toByteOffset: completeBatchReservedOffset, as: UInt32.self)
            var idx = 0
            for c in completions.prefix(chunkCount) {
                let itemBase = completeBatchItemsOffset + idx * completeBatchItemBytes
                let slotHint = c.slotIndex <= UInt64(UInt32.max) ? UInt32(c.slotIndex) : UInt32.max
                base.storeBytes(of: c.taskTag, toByteOffset: itemBase + completeItemTaskTagOffset, as: UInt64.self)
                base.storeBytes(of: slotHint, toByteOffset: itemBase + completeItemSlotIndexOffset, as: UInt32.self)
                base.storeBytes(of: UInt32(c.status), toByteOffset: itemBase + completeItemSCSIStatusOffset, as: UInt32.self)
                base.storeBytes(of: UInt32(clamping: max(0, c.dataLength)), toByteOffset: itemBase + completeItemDataLengthOffset, as: UInt32.self)
                base.storeBytes(of: UInt32(clamping: max(0, c.senseLength)), toByteOffset: itemBase + completeItemSenseLengthOffset, as: UInt32.self)
                idx += 1
            }
            return byteSize
        }
        storeUnaligned(UInt32(chunkCount), to: base, byteOffset: completeBatchCountOffset)
        storeUnaligned(UInt32(0), to: base, byteOffset: completeBatchReservedOffset)
        for (idx, c) in completions.prefix(chunkCount).enumerated() {
            let itemBase = completeBatchItemsOffset + idx * completeBatchItemBytes
            let slotHint = c.slotIndex <= UInt64(UInt32.max) ? UInt32(c.slotIndex) : UInt32.max
            storeUnaligned(c.taskTag, to: base, byteOffset: itemBase + completeItemTaskTagOffset)
            storeUnaligned(slotHint, to: base, byteOffset: itemBase + completeItemSlotIndexOffset)
            storeUnaligned(UInt32(c.status), to: base, byteOffset: itemBase + completeItemSCSIStatusOffset)
            storeUnaligned(UInt32(clamping: max(0, c.dataLength)), to: base, byteOffset: itemBase + completeItemDataLengthOffset)
            storeUnaligned(UInt32(clamping: max(0, c.senseLength)), to: base, byteOffset: itemBase + completeItemSenseLengthOffset)
        }
        return byteSize
    }

    /// Encodes a single completion directly into an 8-byte-aligned 32-byte wire buffer
    /// without allocating a 1-element `[DextTaskCompletion]` array.
    @inline(__always)
    static func encodeCompleteOne(
        _ c: DextTaskCompletion,
        into raw: UnsafeMutableRawBufferPointer
    ) -> Int {
        let byteSize = completeBatchHeaderBytes + completeBatchItemBytes
        guard let base = raw.baseAddress, raw.count >= byteSize else { return 0 }
        let slotHint = c.slotIndex <= UInt64(UInt32.max) ? UInt32(c.slotIndex) : UInt32.max
        if (UInt(bitPattern: base) & 7) == 0 {
            base.storeBytes(of: UInt32(1), toByteOffset: completeBatchCountOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(0), toByteOffset: completeBatchReservedOffset, as: UInt32.self)
            base.storeBytes(of: c.taskTag, toByteOffset: completeBatchItemsOffset + completeItemTaskTagOffset, as: UInt64.self)
            base.storeBytes(of: slotHint, toByteOffset: completeBatchItemsOffset + completeItemSlotIndexOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(c.status), toByteOffset: completeBatchItemsOffset + completeItemSCSIStatusOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(clamping: max(0, c.dataLength)), toByteOffset: completeBatchItemsOffset + completeItemDataLengthOffset, as: UInt32.self)
            base.storeBytes(of: UInt32(clamping: max(0, c.senseLength)), toByteOffset: completeBatchItemsOffset + completeItemSenseLengthOffset, as: UInt32.self)
        } else {
            storeUnaligned(UInt32(1), to: base, byteOffset: completeBatchCountOffset)
            storeUnaligned(UInt32(0), to: base, byteOffset: completeBatchReservedOffset)
            storeUnaligned(c.taskTag, to: base, byteOffset: completeBatchItemsOffset + completeItemTaskTagOffset)
            storeUnaligned(slotHint, to: base, byteOffset: completeBatchItemsOffset + completeItemSlotIndexOffset)
            storeUnaligned(UInt32(c.status), to: base, byteOffset: completeBatchItemsOffset + completeItemSCSIStatusOffset)
            storeUnaligned(UInt32(clamping: max(0, c.dataLength)), to: base, byteOffset: completeBatchItemsOffset + completeItemDataLengthOffset)
            storeUnaligned(UInt32(clamping: max(0, c.senseLength)), to: base, byteOffset: completeBatchItemsOffset + completeItemSenseLengthOffset)
        }
        return byteSize
    }
}

private func dispatchTimeInterval(for duration: Duration) -> DispatchTimeInterval {
    let comps = duration.components
    if comps.seconds < 0 { return .nanoseconds(0) }
    if comps.seconds > 3600 { return .seconds(3600) }
    let subNanos = max(Int64(0), comps.attoseconds / 1_000_000_000)
    let totalNanos = comps.seconds * 1_000_000_000 + subNanos
    return .nanoseconds(Int(clamping: max(0, totalNanos)))
}

private let dextWakeAsyncCallback: IOAsyncCallback1 = { refcon, _, _ in
    guard let refcon else { return }
    let coordinator = Unmanaged<DextWakeCoordinator>.fromOpaque(refcon).takeUnretainedValue()
    coordinator.handleNotification()
}

/// Manages one-shot `IOConnectCallAsyncScalarMethod` + `IONotificationPort`
/// event wakeup for `DextLink`. Idle `pump()` suspends here with zero Mach
/// RPCs and ~0% CPU until `xVolumeDext::ParkTaskForDaemon` delivers an
/// `AsyncCompletion` callback on `wakeQueue`.
///
/// Teardown safety: `DextLink.close()` calls `beginShutdown()`, closes the
/// IOKit connection via `IOServiceClose`, then calls `finishShutdown()` which
/// synchronously destroys `IONotificationPort` on `wakeQueue` before `DextLink`
/// can deinit — guaranteeing `dextWakeAsyncCallback` never dereferences a
/// freed `Unmanaged` pointer.
private final class DextWakeCoordinator: @unchecked Sendable {
    private enum WaiterRegistration: Sendable {
        case pending
        case installed(UInt64)
        case cancelled
    }

    private struct Waiter: @unchecked Sendable {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
        let timeoutWork: DispatchWorkItem?
    }

    private struct State: @unchecked Sendable {
        var closed: Bool = false
        var portDestroyed: Bool = false
        var armedInDext: Bool = false
        var pendingWake: Bool = false
        var nextWaiterID: UInt64 = 1
        var waiter: Waiter? = nil
    }

    private let port: IONotificationPortRef
    private let wakePort: mach_port_t
    private let queue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    init(port: IONotificationPortRef, queue: DispatchQueue) {
        self.port = port
        self.wakePort = IONotificationPortGetMachPort(port)
        self.queue = queue
        IONotificationPortSetDispatchQueue(port, queue)
    }

    deinit {
        beginShutdown()
        finishShutdown()
    }

    func handleNotification() {
        let existing: Waiter? = stateLock.withLock { s in
            s.armedInDext = false
            let cur = s.waiter
            if cur != nil {
                s.waiter = nil
            } else if !s.closed {
                s.pendingWake = true
            }
            return cur
        }
        existing?.timeoutWork?.cancel()
        existing?.continuation.resume(returning: true)
    }

    func signalWakeup() {
        let existing: Waiter? = stateLock.withLock { s in
            let cur = s.waiter
            s.waiter = nil
            return cur
        }
        existing?.timeoutWork?.cancel()
        existing?.continuation.resume(returning: false)
    }

    func beginShutdown() {
        let existing: Waiter? = stateLock.withLock { s in
            s.closed = true
            let cur = s.waiter
            s.waiter = nil
            return cur
        }
        existing?.timeoutWork?.cancel()
        existing?.continuation.resume(returning: false)
    }

    func finishShutdown() {
        let shouldDestroy = stateLock.withLock { s -> Bool in
            guard !s.portDestroyed else { return false }
            s.portDestroyed = true
            return true
        }
        guard shouldDestroy else { return }
        queue.sync {
            IONotificationPortDestroy(port)
        }
    }

    /// Arms the dext one-shot notification if not already armed, then suspends
    /// until `handleNotification()`, `maxWait` expiry, `signalWakeup()`, or
    /// task cancellation.
    ///
    /// Returns `true` when woken by a dext task notification, `false` on timeout,
    /// graceful stop signal, cancellation, or error.
    func wait(
        maxWait: Duration?,
        armInDext: (mach_port_t, UnsafeMutablePointer<UInt64>) -> kern_return_t?
    ) async -> (woken: Bool, unsupported: Bool, errorCode: kern_return_t?) {
        enum PreCheck {
            case closed
            case alreadyWoken
            case proceed(needsArm: Bool)
        }
        let pre: PreCheck = stateLock.withLock { s in
            if s.closed { return .closed }
            if s.pendingWake {
                s.pendingWake = false
                return .alreadyWoken
            }
            let needsArm = !s.armedInDext
            if needsArm { s.armedInDext = true }
            return .proceed(needsArm: needsArm)
        }
        switch pre {
        case .closed:
            return (false, false, nil)
        case .alreadyWoken:
            return (true, false, nil)
        case .proceed(let needsArm):
            if needsArm {
                let refCount = Int(kOSAsyncRef64Count)
                let kr: kern_return_t? = withUnsafeTemporaryAllocation(
                    of: UInt64.self,
                    capacity: refCount
                ) { refBuf in
                    refBuf.initialize(repeating: 0)
                    defer { refBuf.deinitialize() }
                    refBuf[Int(kIOAsyncCalloutFuncIndex)] = UInt64(
                        UInt(bitPattern: unsafeBitCast(dextWakeAsyncCallback, to: UnsafeRawPointer.self))
                    )
                    refBuf[Int(kIOAsyncCalloutRefconIndex)] = UInt64(
                        UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
                    )
                    guard let base = refBuf.baseAddress else { return nil }
                    return armInDext(wakePort, base)
                }
                guard let kr else {
                    stateLock.withLock { $0.armedInDext = false }
                    return (false, false, nil)
                }
                if kr == kIOReturnUnsupported {
                    stateLock.withLock { $0.armedInDext = false }
                    return (false, true, kr)
                }
                if kr != KERN_SUCCESS {
                    stateLock.withLock { $0.armedInDext = false }
                    return (false, false, kr)
                }
            }
        }

        // Fast path: if the dext fired an immediate wakeup during `armInDext`
        // (or shutdown/cancel raced in), return without allocating a lock or continuation.
        let postArm: Bool? = stateLock.withLock { s in
            if s.closed || Task.isCancelled { return false }
            if s.pendingWake {
                s.pendingWake = false
                return true
            }
            return nil
        }
        if let postArm {
            return (postArm, false, nil)
        }

        let regState = OSAllocatedUnfairLock<WaiterRegistration>(initialState: .pending)
        let woken: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let result: (immediate: Bool?, displaced: Waiter?) = stateLock.withLock { s in
                    if s.closed || Task.isCancelled {
                        return (false, nil)
                    }
                    if s.pendingWake {
                        s.pendingWake = false
                        return (true, nil)
                    }
                    let wid = s.nextWaiterID
                    let installed = regState.withLock { rs -> Bool in
                        if case .cancelled = rs { return false }
                        rs = .installed(wid)
                        return true
                    }
                    guard installed else {
                        return (false, nil)
                    }
                    s.nextWaiterID &+= 1
                    var timeoutWork: DispatchWorkItem? = nil
                    if let maxWait {
                        let work = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            let expired: Waiter? = self.stateLock.withLock { st in
                                guard st.waiter?.id == wid else { return nil }
                                let cur = st.waiter
                                st.waiter = nil
                                return cur
                            }
                            expired?.continuation.resume(returning: false)
                        }
                        timeoutWork = work
                        queue.asyncAfter(deadline: .now() + dispatchTimeInterval(for: maxWait), execute: work)
                    }
                    let displaced = s.waiter
                    s.waiter = Waiter(id: wid, continuation: cont, timeoutWork: timeoutWork)
                    return (nil, displaced)
                }
                result.displaced?.timeoutWork?.cancel()
                result.displaced?.continuation.resume(returning: false)
                if let immediate = result.immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let widToCancel = regState.withLock { rs -> UInt64? in
                switch rs {
                case .pending:
                    rs = .cancelled
                    return nil
                case .installed(let wid):
                    rs = .cancelled
                    return wid
                case .cancelled:
                    return nil
                }
            }
            guard let wid = widToCancel else { return }
            let cancelled: Waiter? = self.stateLock.withLock { s in
                guard s.waiter?.id == wid else { return nil }
                let cur = s.waiter
                s.waiter = nil
                return cur
            }
            cancelled?.timeoutWork?.cancel()
            cancelled?.continuation.resume(returning: false)
        }
        return (woken, false, nil)
    }
}

/// Owns the IOKit connection and the mapped arena. A reference type so the
/// resources can be released from `deinit` without actor-isolation gymnastics,
/// and `@unchecked Sendable` because it carries a raw pointer: the pointer is
/// immutable after init and IOKit connections are safe to call from any thread.
///
/// All of the dext plumbing (fetch/complete/payload) lives here rather than on
/// the actor so that many tasks can be serviced at once: an actor-isolated
/// `complete()` would funnel every in-flight task back through one executor and
/// re-serialise the pump.
private final class DextLink: DextTaskTransport, @unchecked Sendable {
    private struct GateState: @unchecked Sendable {
        var isOpen: Bool = true
        var activeCalls: Int = 0
        var closeWaiter: DispatchSemaphore? = nil
        var failedCompletions: UInt64 = 0
        var fetchBatchSupported: Bool = true
        var completeBatchSupported: Bool = true
        var asyncNotifySupported: Bool = true
    }

    let connection: io_connect_t
    let arena: UnsafeMutableRawPointer
    let arenaSize: Int
    /// Byte offset of the payload arena inside the mapped region.
    let dataRegionOffset: Int
    private let maxValidSlots: UInt64
    private let arenaAddress: mach_vm_address_t
    private let gateLock = OSAllocatedUnfairLock<GateState>(initialState: GateState())
    private let wakeCoordinator: DextWakeCoordinator?

    var failedTaskCompletions: UInt64 {
        gateLock.withLock { $0.failedCompletions }
    }

    var supportsEventWakeup: Bool {
        wakeCoordinator != nil && gateLock.withLock { $0.asyncNotifySupported }
    }

    init(connection: io_connect_t,
         arena: UnsafeMutableRawPointer,
         arenaAddress: mach_vm_address_t,
         arenaSize: Int,
         dataRegionOffset: Int) {
        self.connection = connection
        self.arena = arena
        self.arenaAddress = arenaAddress
        self.arenaSize = arenaSize
        self.dataRegionOffset = dataRegionOffset
        if dataRegionOffset >= 0 && arenaSize >= dataRegionOffset {
            self.maxValidSlots = UInt64((arenaSize - dataRegionOffset) / slotPayloadBytes)
        } else {
            self.maxValidSlots = 0
        }
        if let port = IONotificationPortCreate(kIOMainPortDefault) {
            let queue = DispatchQueue(label: "io.wangan.xvolume.dext.wake", qos: .userInteractive)
            self.wakeCoordinator = DextWakeCoordinator(port: port, queue: queue)
        } else {
            self.wakeCoordinator = nil
        }
    }

    /// Idempotent: safe to call explicitly and again from `deinit`.
    ///
    /// Waits for in-flight IOKit calls to return first. `close()` and the pump
    /// used to be mutually exclusive because both were actor-isolated; now that
    /// servicing runs off-actor, this is what keeps the mach port from being
    /// torn down underneath a call that is already in the kernel.
    func close() {
        let (shouldClose, waitSem): (Bool, DispatchSemaphore?) = gateLock.withLock { s in
            guard s.isOpen else { return (false, nil) }
            s.isOpen = false
            if s.activeCalls > 0 {
                let sem = DispatchSemaphore(value: 0)
                s.closeWaiter = sem
                return (true, sem)
            }
            return (true, nil)
        }
        guard shouldClose else { return }
        waitSem?.wait()
        wakeCoordinator?.beginShutdown()
        IOConnectUnmapMemory64(connection, DextSelector.setRingBuffer, mach_task_self_, arenaAddress)
        IOServiceClose(connection)
        wakeCoordinator?.finishShutdown()
    }

    func signalWakeup() {
        wakeCoordinator?.signalWakeup()
    }

    func waitForTasks(maxWait: Duration?) async -> Bool {
        guard let wakeCoordinator, gateLock.withLock({ $0.asyncNotifySupported }) else {
            let delay = maxWait ?? .microseconds(500)
            guard delay > .zero else { return false }
            try? await Task.sleep(for: min(delay, .microseconds(500)))
            return false
        }
        let outcome = await wakeCoordinator.wait(maxWait: maxWait) { wakePort, asyncRefPtr in
            withConnection { connection in
                IOConnectCallAsyncScalarMethod(
                    connection,
                    DextSelector.armTaskNotify,
                    wakePort,
                    asyncRefPtr,
                    UInt32(kIOAsyncCalloutCount),
                    nil,
                    0,
                    nil,
                    nil
                )
            }
        }
        if outcome.unsupported {
            gateLock.withLock { $0.asyncNotifySupported = false }
            let delay = maxWait ?? .microseconds(500)
            if delay > .zero {
                try? await Task.sleep(for: min(delay, .microseconds(500)))
            }
            return false
        }
        if outcome.errorCode != nil {
            let delay = maxWait ?? .microseconds(500)
            if delay > .zero {
                try? await Task.sleep(for: min(delay, .microseconds(500)))
            }
            return false
        }
        return outcome.woken
    }

    deinit { close() }

    // MARK: IOKit plumbing

    /// Runs `body` on the connection unless we're closed. Concurrent callers go
    /// through together — the lock is only held to admit and retire them, never
    /// across the mach trap — so this costs nothing in parallelism.
    @inline(__always)
    private func withConnection<T>(_ body: (io_connect_t) -> T) -> T? {
        let entered = gateLock.withLock { s -> Bool in
            guard s.isOpen else { return false }
            s.activeCalls += 1
            return true
        }
        guard entered else { return nil }
        defer {
            let sem: DispatchSemaphore? = gateLock.withLock { s in
                s.activeCalls -= 1
                if !s.isOpen && s.activeCalls == 0 {
                    let w = s.closeWaiter
                    s.closeWaiter = nil
                    return w
                }
                return nil
            }
            sem?.signal()
        }
        return body(connection)
    }

    @inline(__always)
    private func releaseCallLease() {
        let sem: DispatchSemaphore? = gateLock.withLock { s in
            s.activeCalls -= 1
            if !s.isOpen && s.activeCalls == 0 {
                let w = s.closeWaiter
                s.closeWaiter = nil
                return w
            }
            return nil
        }
        sem?.signal()
    }

    func callScalar(_ selector: UInt32, input: [UInt64]) throws {
        let kr = withConnection { connection in
            input.withUnsafeBufferPointer { buffer in
                IOConnectCallScalarMethod(
                    connection,
                    selector,
                    buffer.baseAddress,
                    UInt32(input.count),
                    nil, nil
                )
            }
        }
        guard let kr else { throw DextBridgeError.notConnected }
        guard kr == KERN_SUCCESS else {
            throw DextBridgeError.methodFailed(selector: selector, code: kr)
        }
    }

    /// Read statistics on the existing data connection, without changing ownership.
    func stats() throws -> DextStats {
        guard let result = withConnection({ connection in
            Result { try readDextStatistics(connection) }
        }) else { throw DextBridgeError.notConnected }
        return try result.get()
    }

    /// Pull the next parked task, or nil when the dext has nothing pending.
    func fetch() throws -> FetchedTask? {
        var out = [UInt64](repeating: 0, count: FetchScalar.count)
        var outCount = UInt32(FetchScalar.count)
        let result = withConnection { connection in
            out.withUnsafeMutableBufferPointer { buffer in
                IOConnectCallScalarMethod(
                    connection,
                    DextSelector.fetchTask,
                    nil, 0,
                    buffer.baseAddress,
                    &outCount
                )
            }
        }
        guard let kr = result else { throw DextBridgeError.notConnected }
        guard kr == KERN_SUCCESS else {
            throw DextBridgeError.methodFailed(selector: DextSelector.fetchTask, code: kr)
        }
        guard outCount >= UInt32(FetchScalar.count) else {
            throw DextBridgeError.methodFailed(selector: DextSelector.fetchTask, code: kIOReturnUnderrun)
        }
        let taskTag = out[FetchScalar.taskTag]
        guard taskTag != 0 else { return nil }  // idle

        return FetchedTask(
            taskTag: taskTag,
            slotIndex: out[FetchScalar.slotIndex],
            targetID: out[FetchScalar.targetID],
            lun: out[FetchScalar.lun],
            direction: out[FetchScalar.direction],
            transferLength: Int(min(out[FetchScalar.transferLength], UInt64(slotPayloadBytes))),
            cdbLow: out[FetchScalar.cdbLow],
            cdbHigh: out[FetchScalar.cdbHigh],
            cdbLength: Int(min(out[FetchScalar.cdbLength], 16))
        )
    }

    private func fetchScalarFallback(maxCount: Int) throws -> [FetchedTask] {
        var fallback: [FetchedTask] = []
        while fallback.count < maxCount {
            do {
                guard let next = try fetch() else { break }
                fallback.append(next)
            } catch {
                // Never strand tasks already popped into kSlotFetched when a
                // subsequent scalar fetch fails; return what we have first.
                if !fallback.isEmpty { return fallback }
                throw error
            }
        }
        return fallback
    }

    func fetchBatch(maxCount: Int) throws -> [FetchedTask] {
        let clampedMax = max(1, min(maxCount, DextWireABI.batchMaxItems))
        enum EnterState {
            case closed
            case fallback
            case leased
        }
        let entered: EnterState = gateLock.withLock { s in
            guard s.isOpen else { return .closed }
            guard s.fetchBatchSupported else { return .fallback }
            s.activeCalls += 1
            return .leased
        }
        switch entered {
        case .closed:
            throw DextBridgeError.notConnected
        case .fallback:
            return try fetchScalarFallback(maxCount: clampedMax)
        case .leased:
            break
        }

        let maxOutputBytes = DextWireABI.fetchBatchHeaderBytes + clampedMax * DextWireABI.fetchBatchItemBytes
        let rpcResult: (kr: kern_return_t, tasks: [FetchedTask]) = {
            defer { releaseCallLease() }
            return withUnsafeTemporaryAllocation(
                byteCount: maxOutputBytes,
                alignment: MemoryLayout<UInt64>.alignment
            ) { outBuf in
                guard let mutBase = outBuf.baseAddress else {
                    return (kIOReturnNoMemory, [])
                }
                // Zero only the 8-byte header (count + _reserved) instead of clearing all 1,544 B on every poll.
                mutBase.storeBytes(of: UInt64(0), toByteOffset: 0, as: UInt64.self)
                var reqMax = UInt32(clampedMax)
                var outSize = maxOutputBytes
                let kr = IOConnectCallStructMethod(
                    connection,
                    DextSelector.fetchTaskBatch,
                    &reqMax,
                    MemoryLayout<UInt32>.size,
                    mutBase,
                    &outSize
                )
                guard kr == KERN_SUCCESS else {
                    return (kr, [])
                }
                return DextWireABI.decodeFetchBatchOutput(
                    UnsafeRawBufferPointer(start: UnsafeRawPointer(mutBase), count: outSize),
                    maxCount: clampedMax,
                    slotPayloadBytes: slotPayloadBytes
                )
            }
        }()

        if rpcResult.kr == kIOReturnUnsupported {
            gateLock.withLock { $0.fetchBatchSupported = false }
            return try fetchScalarFallback(maxCount: clampedMax)
        }
        guard rpcResult.kr == KERN_SUCCESS else {
            throw DextBridgeError.methodFailed(selector: DextSelector.fetchTaskBatch, code: rpcResult.kr)
        }
        return rpcResult.tasks
    }

    func complete(taskTag: UInt64,
                  status: UInt8,
                  dataLength: Int,
                  senseLength: Int = 0) {
        if status != SAMStatus.good {
            gateLock.withLock { $0.failedCompletions &+= 1 }
        }
        var input = (
            taskTag,
            UInt64(status),
            UInt64(max(0, dataLength)),
            UInt64(max(0, senseLength))
        )
        let kr = withConnection { connection in
            withUnsafePointer(to: &input) { tuplePtr in
                tuplePtr.withMemoryRebound(to: UInt64.self, capacity: CompleteScalar.count) { ptr in
                    IOConnectCallScalarMethod(
                        connection,
                        DextSelector.completeTask,
                        ptr,
                        UInt32(CompleteScalar.count),
                        nil, nil
                    )
                }
            }
        }
        guard let kr else { return }   // closed; nothing left to answer to
        if kr != KERN_SUCCESS {
            dextLog("CompleteTask(\(taskTag)) failed: 0x\(String(UInt32(bitPattern: kr), radix: 16))")
        }
    }

    func completeOne(_ completion: DextTaskCompletion) {
        enum EnterState {
            case closed
            case fallback
            case leased
        }
        let entered: EnterState = gateLock.withLock { s in
            guard s.isOpen else { return .closed }
            guard s.completeBatchSupported else { return .fallback }
            s.activeCalls += 1
            return .leased
        }
        switch entered {
        case .closed:
            return
        case .fallback:
            complete(
                taskTag: completion.taskTag,
                status: completion.status,
                dataLength: completion.dataLength,
                senseLength: completion.senseLength
            )
            return
        case .leased:
            break
        }

        let byteSize = DextWireABI.completeBatchHeaderBytes + DextWireABI.completeBatchItemBytes
        let kr: kern_return_t = {
            defer { releaseCallLease() }
            return withUnsafeTemporaryAllocation(
                byteCount: byteSize,
                alignment: MemoryLayout<UInt64>.alignment
            ) { rawBuf in
                let encodedBytes = DextWireABI.encodeCompleteOne(completion, into: rawBuf)
                guard encodedBytes == byteSize, let base = rawBuf.baseAddress else {
                    return kIOReturnNoMemory
                }
                return IOConnectCallStructMethod(
                    connection,
                    DextSelector.completeTaskBatch,
                    base,
                    encodedBytes,
                    nil,
                    nil
                )
            }
        }()

        if kr == kIOReturnUnsupported {
            gateLock.withLock { $0.completeBatchSupported = false }
            complete(
                taskTag: completion.taskTag,
                status: completion.status,
                dataLength: completion.dataLength,
                senseLength: completion.senseLength
            )
            return
        }
        if completion.status != SAMStatus.good {
            gateLock.withLock { $0.failedCompletions &+= 1 }
        }
        if kr != KERN_SUCCESS {
            dextLog("CompleteTaskBatch(1) failed: 0x\(String(UInt32(bitPattern: kr), radix: 16))")
        }
    }

    func completeBatch(_ completions: [DextTaskCompletion]) {
        guard !completions.isEmpty else { return }
        if completions.count == 1 {
            completeOne(completions[0])
            return
        }
        enum EnterState {
            case closed
            case fallback
            case leased
        }
        let entered: EnterState = gateLock.withLock { s in
            guard s.isOpen else { return .closed }
            guard s.completeBatchSupported else { return .fallback }
            s.activeCalls += 1
            return .leased
        }
        switch entered {
        case .closed:
            return
        case .fallback:
            for c in completions {
                complete(
                    taskTag: c.taskTag,
                    status: c.status,
                    dataLength: c.dataLength,
                    senseLength: c.senseLength
                )
            }
            return
        case .leased:
            break
        }

        var unsupportedStart: Int? = nil
        var totalNonGood: UInt64 = 0
        do {
            defer { releaseCallLease() }
            var start = 0
            while start < completions.count {
                let end = min(start + DextWireABI.batchMaxItems, completions.count)
                let chunk = completions[start ..< end]
                let chunkCount = chunk.count
                let byteSize = DextWireABI.completeBatchHeaderBytes + chunkCount * DextWireABI.completeBatchItemBytes
                let kr: kern_return_t = withUnsafeTemporaryAllocation(
                    byteCount: byteSize,
                    alignment: MemoryLayout<UInt64>.alignment
                ) { rawBuf in
                    let encodedBytes = DextWireABI.encodeCompleteBatchChunk(chunk, into: rawBuf)
                    guard encodedBytes == byteSize, let base = rawBuf.baseAddress else {
                        return kIOReturnNoMemory
                    }
                    return IOConnectCallStructMethod(
                        connection,
                        DextSelector.completeTaskBatch,
                        base,
                        encodedBytes,
                        nil,
                        nil
                    )
                }
                if kr == kIOReturnUnsupported {
                    unsupportedStart = start
                    break
                }
                for c in chunk where c.status != SAMStatus.good {
                    totalNonGood &+= 1
                }
                if kr != KERN_SUCCESS {
                    dextLog("CompleteTaskBatch(\(chunkCount)) failed: 0x\(String(UInt32(bitPattern: kr), radix: 16))")
                }
                start = end
            }
        }
        if totalNonGood > 0 {
            let failedCount = totalNonGood
            gateLock.withLock { $0.failedCompletions &+= failedCount }
        }
        if let fallbackIdx = unsupportedStart {
            gateLock.withLock { $0.completeBatchSupported = false }
            for idx in fallbackIdx ..< completions.count {
                let c = completions[idx]
                complete(
                    taskTag: c.taskTag,
                    status: c.status,
                    dataLength: c.dataLength,
                    senseLength: c.senseLength
                )
            }
        }
    }

    @inline(__always)
    private func slotOffset(for slot: UInt64) -> Int? {
        DextBridge.validatedSlotOffset(
            for: slot,
            dataRegionOffset: dataRegionOffset,
            arenaSize: arenaSize
        )
    }

    func isSlotValid(_ slot: UInt64) -> Bool {
        guard slot < maxValidSlots else { return false }
        return gateLock.withLock { $0.isOpen }
    }

    func validSlotLimitIfOpen() -> UInt64? {
        gateLock.withLock { $0.isOpen ? maxValidSlots : 0 }
    }

    /// Copy `length` bytes out of a task's slot while holding a `withConnection`
    /// lease so `close()` cannot unmap the arena underneath the `Data` copy.
    func copyFromSlot(_ slot: UInt64, length: Int) -> Data? {
        let count = max(0, min(length, slotPayloadBytes))
        return withConnection { _ -> Data? in
            guard let offset = slotOffset(for: slot) else { return nil }
            guard count > 0 else { return Data() }
            return Data(bytes: arena.advanced(by: offset), count: count)
        } ?? nil
    }

    func appendFromSlot(_ slot: UInt64, length: Int, into dst: inout Data) -> Bool {
        guard length >= 0, length <= slotPayloadBytes else { return false }
        let count = length
        return withConnection { _ -> Bool in
            guard let offset = slotOffset(for: slot) else { return false }
            if count > 0 {
                let raw = UnsafeRawBufferPointer(start: arena.advanced(by: offset), count: count)
                dst.append(contentsOf: raw)
            }
            return true
        } ?? false
    }

    func gatherFromSlots(_ specs: [(slot: UInt64, length: Int)], into dst: inout Data) -> [Bool] {
        guard !specs.isEmpty else { return [] }
        return withConnection { _ -> [Bool] in
            var results: [Bool] = []
            results.reserveCapacity(specs.count)
            for spec in specs {
                guard spec.length >= 0,
                      spec.length <= slotPayloadBytes,
                      let offset = slotOffset(for: spec.slot) else {
                    results.append(false)
                    continue
                }
                if spec.length > 0 {
                    let raw = UnsafeRawBufferPointer(start: arena.advanced(by: offset), count: spec.length)
                    dst.append(contentsOf: raw)
                }
                results.append(true)
            }
            return results
        } ?? Array(repeating: false, count: specs.count)
    }

    func visitSlots(_ count: Int, specAt: (Int) -> (slot: UInt64, length: Int), body: (Int, UnsafeRawBufferPointer?) -> Void) {
        guard count > 0 else { return }
        let visited: Void? = withConnection { _ in
            for idx in 0 ..< count {
                let spec = specAt(idx)
                guard spec.length >= 0,
                      spec.length <= slotPayloadBytes,
                      let offset = slotOffset(for: spec.slot) else {
                    body(idx, nil)
                    continue
                }
                let raw = UnsafeRawBufferPointer(start: arena.advanced(by: offset), count: spec.length)
                body(idx, raw)
            }
        }
        if visited == nil {
            for idx in 0 ..< count {
                body(idx, nil)
            }
        }
    }

    /// Copy up to `slotPayloadBytes` into a task's slot while holding a
    /// `withConnection` lease so `close()` cannot unmap the arena mid-copy.
    func copyToSlot(_ slot: UInt64, data: Data) -> Int? {
        let count = min(data.count, slotPayloadBytes)
        return withConnection { _ -> Int? in
            guard let offset = slotOffset(for: slot) else { return nil }
            let dst = arena.advanced(by: offset)
            if count > 0 {
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        dst.copyMemory(from: src, byteCount: count)
                    }
                }
            }
            return count
        } ?? nil
    }

    func copySliceToSlot(_ slot: UInt64, payload: Data, offsetInPayload: Int, length: Int) -> Bool {
        guard length >= 0,
              length <= slotPayloadBytes,
              offsetInPayload >= 0,
              offsetInPayload + length <= payload.count else {
            return false
        }
        return withConnection { _ -> Bool in
            guard let slotOff = slotOffset(for: slot) else { return false }
            if length > 0 {
                payload.withUnsafeBytes { raw in
                    if let src = raw.baseAddress?.advanced(by: offsetInPayload) {
                        arena.advanced(by: slotOff).copyMemory(from: src, byteCount: length)
                    }
                }
            }
            return true
        } ?? false
    }

    func scatterToSlots(_ specs: [(slot: UInt64, offsetInPayload: Int, length: Int)], payload: Data) -> [Bool] {
        guard !specs.isEmpty else { return [] }
        return withConnection { _ -> [Bool] in
            var results: [Bool] = []
            results.reserveCapacity(specs.count)
            payload.withUnsafeBytes { raw in
                let payloadBase = raw.baseAddress
                for spec in specs {
                    guard spec.length >= 0,
                          spec.length <= slotPayloadBytes,
                          spec.offsetInPayload >= 0,
                          spec.offsetInPayload + spec.length <= payload.count,
                          let slotOff = slotOffset(for: spec.slot) else {
                        results.append(false)
                        continue
                    }
                    if spec.length > 0, let src = payloadBase?.advanced(by: spec.offsetInPayload) {
                        arena.advanced(by: slotOff).copyMemory(from: src, byteCount: spec.length)
                    }
                    results.append(true)
                }
            }
            return results
        } ?? Array(repeating: false, count: specs.count)
    }

    func scatterSinglePayloadToSlots(
        _ count: Int,
        payload: Data,
        specAt: (Int) -> (slot: UInt64, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    ) {
        guard count > 0 else { return }
        let payloadCount = payload.count
        let executed: Void? = withConnection { _ in
            payload.withUnsafeBytes { raw in
                let payloadBase = raw.baseAddress
                for idx in 0 ..< count {
                    let spec = specAt(idx)
                    guard spec.length >= 0,
                          spec.length <= slotPayloadBytes,
                          spec.offsetInPayload >= 0,
                          spec.offsetInPayload + spec.length <= payloadCount,
                          let slotOff = slotOffset(for: spec.slot) else {
                        onResult(idx, false)
                        continue
                    }
                    if spec.length > 0, let src = payloadBase?.advanced(by: spec.offsetInPayload) {
                        arena.advanced(by: slotOff).copyMemory(from: src, byteCount: spec.length)
                    }
                    onResult(idx, true)
                }
            }
        }
        if executed == nil {
            for idx in 0 ..< count {
                onResult(idx, false)
            }
        }
    }

    func copyMultiToSlots(
        _ count: Int,
        specAt: (Int) -> (slot: UInt64, payload: Data, offsetInPayload: Int, length: Int),
        onResult: (Int, Bool) -> Void
    ) {
        guard count > 0 else { return }
        let executed: Void? = withConnection { _ in
            for idx in 0 ..< count {
                let spec = specAt(idx)
                guard spec.length >= 0,
                      spec.length <= slotPayloadBytes,
                      spec.offsetInPayload >= 0,
                      spec.offsetInPayload + spec.length <= spec.payload.count,
                      let slotOff = slotOffset(for: spec.slot) else {
                    onResult(idx, false)
                    continue
                }
                if spec.length > 0 {
                    spec.payload.withUnsafeBytes { raw in
                        if let src = raw.baseAddress?.advanced(by: spec.offsetInPayload) {
                            arena.advanced(by: slotOff).copyMemory(from: src, byteCount: spec.length)
                        }
                    }
                }
                onResult(idx, true)
            }
        }
        if executed == nil {
            for idx in 0 ..< count {
                onResult(idx, false)
            }
        }
    }

    /// Stage fixed-format sense in a task's slot under a `withConnection` lease;
    /// returns the sense length to report (0 when closed or out of bounds).
    func stageSense(slot: UInt64, key: UInt8, asc: UInt8, ascq: UInt8) -> Int {
        withConnection { _ -> Int in
            guard let offset = slotOffset(for: slot) else { return 0 }
            let dst = arena.advanced(by: offset)
            let sense = fixedSense(key: key, asc: asc, ascq: ascq)
            sense.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    dst.copyMemory(from: src, byteCount: sense.count)
                }
            }
            return sense.count
        } ?? 0
    }
}

/// One task fetched from the dext, decoded out of the fetch scalars.
/// Stores the 16-byte CDB inline in two `UInt64` registers to avoid a heap
/// `[UInt8]` allocation on every 4 KiB task while keeping `.cdb` API-compatible.
public struct FetchedTask: Sendable, Equatable {
    public let taskTag: UInt64
    public let slotIndex: UInt64
    public let targetID: UInt64
    public let lun: UInt64
    public let direction: UInt64
    public let transferLength: Int
    private let cdbLow: UInt64
    private let cdbHigh: UInt64
    private let cdbByteCount: UInt8
    public let cdbLength: Int

    public var cdb: [UInt8] {
        unpackCDB(low: cdbLow, high: cdbHigh, count: Int(cdbByteCount))
    }

    public init(
        taskTag: UInt64,
        slotIndex: UInt64,
        targetID: UInt64 = 0,
        lun: UInt64 = 0,
        direction: UInt64,
        transferLength: Int,
        cdb: [UInt8],
        cdbLength: Int
    ) {
        self.taskTag = taskTag
        self.slotIndex = slotIndex
        self.targetID = targetID
        self.lun = lun
        self.direction = direction
        self.transferLength = transferLength
        let packed = packCDB(cdb)
        self.cdbLow = packed.low
        self.cdbHigh = packed.high
        self.cdbByteCount = packed.count
        self.cdbLength = cdbLength
    }

    internal init(
        taskTag: UInt64,
        slotIndex: UInt64,
        targetID: UInt64 = 0,
        lun: UInt64 = 0,
        direction: UInt64,
        transferLength: Int,
        cdbLow: UInt64,
        cdbHigh: UInt64,
        cdbLength: Int,
        cdbByteCount: UInt8 = 16
    ) {
        self.taskTag = taskTag
        self.slotIndex = slotIndex
        self.targetID = targetID
        self.lun = lun
        self.direction = direction
        self.transferLength = transferLength
        self.cdbLow = cdbLow
        self.cdbHigh = cdbHigh
        self.cdbByteCount = cdbByteCount
        self.cdbLength = cdbLength
    }

    @inline(__always)
    public var opcode: UInt8 { UInt8(truncatingIfNeeded: cdbLow) }

    @inline(__always)
    internal var cdbFUA: Bool { (UInt8(truncatingIfNeeded: cdbLow >> 8) & 0x08) != 0 }

    /// Decodes big-endian LBA + block count for READ/WRITE (10) and (16) directly
    /// from the inline `cdbLow`/`cdbHigh` registers with zero heap allocation.
    @inline(__always)
    internal func cdbRange(sixteenByte: Bool) -> (lba: UInt64, blocks: UInt32) {
        if sixteenByte {
            let lba = ((cdbLow >> 16) | (cdbHigh << 48)).byteSwapped
            let blocks = UInt32(truncatingIfNeeded: cdbHigh >> 16).byteSwapped
            return (lba, blocks)
        }
        let lba = UInt64(UInt32(truncatingIfNeeded: cdbLow >> 16).byteSwapped)
        let blocks = (UInt32(cdbLow >> 56) << 8) | UInt32(cdbHigh & 0xFF)
        return (lba, blocks)
    }
}

// MARK: - In-flight bookkeeping

/// Tags handed to a servicer but not yet answered.
///
/// Three jobs, all required now that tasks are serviced concurrently and
/// timeout/cancel may abandon a servicer task without awaiting it:
/// 1. `withActiveSlot` runs a read of outgoing write bytes from `slotIndex`
///    while holding the table lock, preventing timeout `claim` or wind-down
///    `drain` from completing the task (and letting the dext recycle the slot)
///    mid-copy.
/// 2. `claim` makes completion and slot write-back strictly one-shot: the
///    winner of `claim(tag:)` owns both writing into `slotIndex` (read payload
///    or sense bytes) and posting `CompleteTask` to the dext. A loser that
///    resumes late after timeout never touches `slotIndex`.
/// 3. `drain` lets the pump answer everything still parked when it exits, so
///    the kernel never waits on a task nobody is going to finish.
fileprivate final class InFlightTable: Sendable {
    private struct SlotEntry: Sendable {
        var tag: UInt64 = 0
        var epoch: UInt64 = 0
    }

    private struct State: Sendable {
        var fastSlots: [SlotEntry]
        var fastCount: Int = 0
        var overflow: [UInt64: (slot: UInt64, epoch: UInt64)] = [:]

        init() {
            self.fastSlots = [SlotEntry](repeating: SlotEntry(), count: DextWireABI.ringSlotCount)
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    init() {
        self.state = OSAllocatedUnfairLock(initialState: State())
    }

    @inline(__always)
    private static func addLocked(_ s: inout State, tag: UInt64, slot: UInt64, epoch: UInt64) {
        if tag != 0 && slot < UInt64(DextWireABI.ringSlotCount) {
            let idx = Int(slot)
            let curTag = s.fastSlots[idx].tag
            if curTag == 0 {
                if !s.overflow.isEmpty {
                    _ = s.overflow.removeValue(forKey: tag)
                }
                s.fastSlots[idx] = SlotEntry(tag: tag, epoch: epoch)
                s.fastCount += 1
                return
            }
            if curTag == tag {
                s.fastSlots[idx].epoch = epoch
                return
            }
        }
        s.overflow[tag] = (slot: slot, epoch: epoch)
    }

    @inline(__always)
    private static func lookupSlotLocked(_ s: State, tag: UInt64, slotHint: UInt64?) -> UInt64? {
        if tag != 0, let hint = slotHint, hint < UInt64(DextWireABI.ringSlotCount) {
            if s.fastSlots[Int(hint)].tag == tag {
                return hint
            }
        }
        if !s.overflow.isEmpty, let ov = s.overflow[tag] {
            return ov.slot
        }
        if tag != 0 && s.fastCount > 0 {
            for idx in 0 ..< DextWireABI.ringSlotCount {
                if s.fastSlots[idx].tag == tag {
                    return UInt64(idx)
                }
            }
        }
        return nil
    }

    @inline(__always)
    private static func claimLocked(_ s: inout State, tag: UInt64, slotHint: UInt64?) -> Bool {
        if tag != 0, let hint = slotHint, hint < UInt64(DextWireABI.ringSlotCount) {
            let idx = Int(hint)
            if s.fastSlots[idx].tag == tag {
                s.fastSlots[idx].tag = 0
                s.fastCount -= 1
                return true
            }
        }
        if !s.overflow.isEmpty, s.overflow.removeValue(forKey: tag) != nil {
            return true
        }
        if tag != 0 && s.fastCount > 0 {
            for idx in 0 ..< DextWireABI.ringSlotCount {
                if s.fastSlots[idx].tag == tag {
                    s.fastSlots[idx].tag = 0
                    s.fastCount -= 1
                    return true
                }
            }
        }
        return false
    }

    func add(tag: UInt64, slot: UInt64, epoch: UInt64) {
        state.withLock { Self.addLocked(&$0, tag: tag, slot: slot, epoch: epoch) }
    }

    func addBatch(_ items: [FetchedTask], epoch: UInt64) {
        guard !items.isEmpty else { return }
        state.withLock { s in
            for item in items {
                Self.addLocked(&s, tag: item.taskTag, slot: item.slotIndex, epoch: epoch)
            }
        }
    }

    func addUnit(_ unit: DextServicingUnit, epoch: UInt64) {
        state.withLock { s in
            switch unit {
            case .single(let task):
                Self.addLocked(&s, tag: task.taskTag, slot: task.slotIndex, epoch: epoch)
            case .coalescedRead(let members, _, _, _), .coalescedWrite(let members, _, _, _):
                for m in members {
                    Self.addLocked(&s, tag: m.task.taskTag, slot: m.task.slotIndex, epoch: epoch)
                }
            }
        }
    }

    func addMembers(_ members: [DextCoalescedMember], epoch: UInt64) {
        guard !members.isEmpty else { return }
        state.withLock { s in
            for m in members {
                Self.addLocked(&s, tag: m.task.taskTag, slot: m.task.slotIndex, epoch: epoch)
            }
        }
    }

    /// Execute `body(slotIndex)` only if `tag` is still active (un-claimed),
    /// holding the table lock across `body` so timeout/drain cannot claim and
    /// release the slot to the dext while `body` is reading from it.
    func withActiveSlot<R>(tag: UInt64, slotHint: UInt64? = nil, _ body: (UInt64) -> R?) -> R? {
        state.withLockUnchecked { s in
            guard let slot = Self.lookupSlotLocked(s, tag: tag, slotHint: slotHint) else { return nil }
            return body(slot)
        }
    }

    func withActiveSlots<R>(tags: [UInt64], _ body: ([UInt64?]) -> R) -> R {
        state.withLockUnchecked { s in
            var slots: [UInt64?] = []
            slots.reserveCapacity(tags.count)
            for tag in tags {
                slots.append(Self.lookupSlotLocked(s, tag: tag, slotHint: nil))
            }
            return body(slots)
        }
    }

    /// Executes `body` under the table lock, passing an O(1) lookup closure so
    /// callers can inspect active slot indices without allocating temporary tag
    /// or slot arrays.
    func withLockedActiveLookup<R>(_ body: ((UInt64, UInt64?) -> UInt64?) -> R) -> R {
        state.withLockUnchecked { s in
            body { tag, hint in Self.lookupSlotLocked(s, tag: tag, slotHint: hint) }
        }
    }

    /// True exactly once per tag: the winner exclusively owns touching the
    /// slot for completion/failure and posting `CompleteTask` to the dext.
    func claim(tag: UInt64, slotHint: UInt64? = nil) -> Bool {
        state.withLock { Self.claimLocked(&$0, tag: tag, slotHint: slotHint) }
    }

    func claimBatch(tags: [UInt64]) -> [Bool] {
        guard !tags.isEmpty else { return [] }
        return state.withLock { s in
            var claimed: [Bool] = []
            claimed.reserveCapacity(tags.count)
            for tag in tags {
                claimed.append(Self.claimLocked(&s, tag: tag, slotHint: nil))
            }
            return claimed
        }
    }

    /// Claims a sequence of tags under one unfair lock without allocating
    /// intermediate `[UInt64]` or `[Bool]` arrays.
    func claimEach(count: Int, tagAt: (Int) -> UInt64, slotHintAt: ((Int) -> UInt64)? = nil, onClaimed: (Int) -> Void) {
        guard count > 0 else { return }
        state.withLockUnchecked { s in
            for idx in 0 ..< count {
                if Self.claimLocked(&s, tag: tagAt(idx), slotHint: slotHintAt?(idx)) {
                    onClaimed(idx)
                }
            }
        }
    }

    /// Claims arbitrary `(tag, slotHint)` pairs inside a single unfair-lock scope without
    /// allocating intermediate tag or flag arrays.
    func withClaimLock(_ body: ((UInt64, UInt64?) -> Bool) -> Void) {
        state.withLockUnchecked { s in
            body { tag, hint in Self.claimLocked(&s, tag: tag, slotHint: hint) }
        }
    }

    /// Take ownership of everything outstanding, leaving the table empty.
    func drain() -> [(tag: UInt64, slot: UInt64, epoch: UInt64)] {
        state.withLock { s in
            var parked: [(tag: UInt64, slot: UInt64, epoch: UInt64)] = []
            let total = s.fastCount + s.overflow.count
            guard total > 0 else { return [] }
            parked.reserveCapacity(total)
            if s.fastCount > 0 {
                for idx in 0 ..< DextWireABI.ringSlotCount {
                    let entry = s.fastSlots[idx]
                    if entry.tag != 0 {
                        parked.append((tag: entry.tag, slot: UInt64(idx), epoch: entry.epoch))
                        s.fastSlots[idx].tag = 0
                    }
                }
                s.fastCount = 0
            }
            if !s.overflow.isEmpty {
                for (tag, val) in s.overflow {
                    parked.append((tag: tag, slot: val.slot, epoch: val.epoch))
                }
                s.overflow.removeAll(keepingCapacity: true)
            }
            return parked
        }
    }
}

// MARK: - Overlap ordering

/// Admission control that preserves submission order for conflicting overlapping
/// block ranges while letting disjoint I/O and non-conflicting reads run concurrently.
///
/// The kernel rewrites the same LBA back-to-back (superblocks, GPT headers,
/// journal heads) trusting the device to apply them in submission order. With
/// N concurrent servicers and no gate, the second write can reach the target
/// first and the FINAL on-disk content is the older data — nondeterministic
/// corruption that per-op CRC tracing can never see. Tickets are issued in
/// fetch order (the pump loop is serial); a task waits until every in-flight
/// or earlier-queued conflicting task whose range overlaps its own has released.
///
/// Lock-based rather than an actor so `release` is synchronous — it must run
/// in a `defer` inside servicers that the timeout path may abandon, and an
/// abandoned-but-stuck task legitimately HOLDS its range: its write may still
/// be live on the wire, and admitting an overlapper would reorder it.
final class OrderingGate: Sendable {
    private struct Entry: @unchecked Sendable {
        let id: UInt64
        let range: Range<UInt64>
        let isWriteOrBarrier: Bool
        var continuation: CheckedContinuation<Bool, Never>?
        var admitted: Bool
    }

    private struct State: @unchecked Sendable {
        var entries: [Entry] = []   // ticket order; small (≤ maxInFlight)
        var nextID: UInt64 = 0
        var activeWriteOrBarrierCount: Int = 0
        var activeWaiterCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var pendingEntryCount: Int {
        state.withLock { $0.entries.count }
    }

    /// Issue a ticket in submission order. Call from the (serial) pump loop.
    func enqueue(_ range: Range<UInt64>, isWriteOrBarrier: Bool) -> UInt64 {
        state.withLock { s in
            let id = s.nextID
            s.nextID &+= 1
            if isWriteOrBarrier { s.activeWriteOrBarrierCount += 1 }
            s.entries.append(Entry(
                id: id,
                range: range,
                isWriteOrBarrier: isWriteOrBarrier,
                continuation: nil,
                admitted: false
            ))
            return id
        }
    }

    /// Issue a ticket in submission order and immediately mark it admitted when
    /// no earlier conflicting entry exists, letting callers skip `admitted(_:)`
    /// (and its continuation/cancellation handler) on the 99.9% uncontended path.
    func enqueueReturningAdmitted(_ range: Range<UInt64>, isWriteOrBarrier: Bool) -> (id: UInt64, admitted: Bool) {
        state.withLock { s in
            let clear = !Self.hasConflictLocked(for: range, isWriteOrBarrier: isWriteOrBarrier, in: s)
            let id = s.nextID
            s.nextID &+= 1
            if isWriteOrBarrier { s.activeWriteOrBarrierCount += 1 }
            s.entries.append(Entry(
                id: id,
                range: range,
                isWriteOrBarrier: isWriteOrBarrier,
                continuation: nil,
                admitted: clear
            ))
            return (id, clear)
        }
    }

    /// Atomically checks for conflicts and enqueues an already-admitted ticket
    /// when clear (returns `nil` if any earlier conflicting entry exists).
    func enqueueAdmittedIfClear(_ range: Range<UInt64>, isWriteOrBarrier: Bool) -> UInt64? {
        state.withLock { s in
            if Self.hasConflictLocked(for: range, isWriteOrBarrier: isWriteOrBarrier, in: s) {
                return nil
            }
            let id = s.nextID
            s.nextID &+= 1
            if isWriteOrBarrier { s.activeWriteOrBarrierCount += 1 }
            s.entries.append(Entry(
                id: id,
                range: range,
                isWriteOrBarrier: isWriteOrBarrier,
                continuation: nil,
                admitted: true
            ))
            return id
        }
    }

    /// Fast synchronous conflict check from the serial pump loop so non-FUA
    /// cache-hit reads with zero overlapping active/queued writes or barriers
    /// can complete inline without allocating tickets, Tasks, or timers.
    func hasConflict(for range: Range<UInt64>, isWriteOrBarrier: Bool) -> Bool {
        state.withLock { Self.hasConflictLocked(for: range, isWriteOrBarrier: isWriteOrBarrier, in: $0) }
    }

    var hasActiveWriteOrBarrier: Bool {
        state.withLock { $0.activeWriteOrBarrierCount > 0 }
    }

    /// Suspend until every conflicting overlapping predecessor has released.
    /// Returns `true` when admitted to dispatch, or `false` if cancelled/released
    /// before admission (removing the waiting ticket and waking newly-eligible
    /// successors so timed-out or wound-down waiters never leak continuations or
    /// wedge barriers). Already-admitted tasks keep holding their range until
    /// their servicer finishes and calls `release(_:)`.
    func admitted(_ id: UInt64) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let (immediate, resumable): (Bool?, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
                    guard let idx = s.entries.firstIndex(where: { $0.id == id }) else {
                        return (false, [])
                    }
                    if s.entries[idx].admitted {
                        return (true, [])
                    }
                    if Task.isCancelled {
                        let removed = s.entries.remove(at: idx)
                        if removed.isWriteOrBarrier { s.activeWriteOrBarrierCount -= 1 }
                        return (false, Self.collectResumableLocked(&s))
                    }
                    if Self.clearAt(idx, in: s) {
                        s.entries[idx].admitted = true
                        return (true, [])
                    }
                    s.entries[idx].continuation = cont
                    s.activeWaiterCount += 1
                    return (nil, [])
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
                for next in resumable { next.resume(returning: true) }
            }
        } onCancel: {
            cancelPending(id)
        }
    }

    private func cancelPending(_ id: UInt64) {
        let (waiter, resumable): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
            guard let idx = s.entries.firstIndex(where: { $0.id == id }),
                  !s.entries[idx].admitted else {
                return (nil, [])
            }
            let removed = s.entries.remove(at: idx)
            if removed.isWriteOrBarrier { s.activeWriteOrBarrierCount -= 1 }
            if removed.continuation != nil { s.activeWaiterCount -= 1 }
            return (removed.continuation, Self.collectResumableLocked(&s))
        }
        waiter?.resume(returning: false)
        for next in resumable { next.resume(returning: true) }
    }

    /// Drop the ticket and admit any newly-eligible waiters. Synchronous and
    /// idempotent; safe from `defer`.
    func release(_ id: UInt64) {
        let (cancelledWaiter, resumable): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
            var cancelled: CheckedContinuation<Bool, Never>? = nil
            if s.entries.count == 1 && s.entries[0].id == id {
                let removed = s.entries[0]
                s.entries.removeAll(keepingCapacity: true)
                if removed.isWriteOrBarrier { s.activeWriteOrBarrierCount -= 1 }
                if removed.continuation != nil { s.activeWaiterCount -= 1 }
                if !removed.admitted {
                    cancelled = removed.continuation
                }
                return (cancelled, [])
            }
            if let idx = s.entries.firstIndex(where: { $0.id == id }) {
                let removed = s.entries.remove(at: idx)
                if removed.isWriteOrBarrier { s.activeWriteOrBarrierCount -= 1 }
                if removed.continuation != nil { s.activeWaiterCount -= 1 }
                if !removed.admitted {
                    cancelled = removed.continuation
                }
            }
            return (cancelled, Self.collectResumableLocked(&s))
        }
        cancelledWaiter?.resume(returning: false)
        for cont in resumable { cont.resume(returning: true) }
    }

    /// Drops multiple tickets in a single lock acquisition and wakes any
    /// newly-eligible successors once.
    func releaseMapped(count: Int, idAt: (Int) -> UInt64?) {
        guard count > 0 else { return }
        let (cancelledWaiters, resumable): ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Bool, Never>]) = state.withLockUnchecked { s in
            var cancelled: [CheckedContinuation<Bool, Never>] = []
            for i in 0 ..< count {
                guard let id = idAt(i),
                      let idx = s.entries.firstIndex(where: { $0.id == id }) else {
                    continue
                }
                let removed = s.entries.remove(at: idx)
                if removed.isWriteOrBarrier { s.activeWriteOrBarrierCount -= 1 }
                if removed.continuation != nil { s.activeWaiterCount -= 1 }
                if !removed.admitted, let cont = removed.continuation {
                    cancelled.append(cont)
                }
            }
            return (cancelled, Self.collectResumableLocked(&s))
        }
        for c in cancelledWaiters { c.resume(returning: false) }
        for cont in resumable { cont.resume(returning: true) }
    }

    private static func hasConflictLocked(
        for range: Range<UInt64>,
        isWriteOrBarrier: Bool,
        in s: State
    ) -> Bool {
        if !isWriteOrBarrier && s.activeWriteOrBarrierCount == 0 {
            return false
        }
        for earlier in s.entries {
            if (isWriteOrBarrier || earlier.isWriteOrBarrier) && earlier.range.overlaps(range) {
                return true
            }
        }
        return false
    }

    private static func collectResumableLocked(_ s: inout State) -> [CheckedContinuation<Bool, Never>] {
        guard s.activeWaiterCount > 0 else { return [] }
        var resumable: [CheckedContinuation<Bool, Never>] = []
        for idx in s.entries.indices where s.entries[idx].continuation != nil && Self.clearAt(idx, in: s) {
            s.entries[idx].admitted = true
            resumable.append(s.entries[idx].continuation!)
            s.entries[idx].continuation = nil
            s.activeWaiterCount -= 1
            if s.activeWaiterCount == 0 { break }
        }
        return resumable
    }

    /// True when nothing earlier in ticket order conflicts with entries[idx].
    /// Pure reads do not conflict with pure reads; any write or barrier conflicts
    /// with overlapping reads, writes, and barriers. Caller holds the lock.
    private static func clearAt(_ idx: Int, in s: State) -> Bool {
        let entry = s.entries[idx]
        if !entry.isWriteOrBarrier && s.activeWriteOrBarrierCount == 0 {
            return true
        }
        for j in 0 ..< idx {
            let earlier = s.entries[j]
            if (entry.isWriteOrBarrier || earlier.isWriteOrBarrier) && earlier.range.overlaps(entry.range) {
                return false
            }
        }
        return true
    }
}

/// Overflow-safe CDB LBA + byte span validation. Returns `nil` if any LBA or
/// byte offset calculation overflows `Int` or `UInt64`.
private func checkedByteSpan(
    lba: UInt64,
    blocks: UInt32,
    blockSize: Int
) -> (byteOffset: UInt64, byCDB: Int, endLBA: UInt64)? {
    guard blockSize > 0 else { return nil }
    let (byCDB, cdbOverflow) = Int(blocks).multipliedReportingOverflow(by: blockSize)
    guard !cdbOverflow, byCDB >= 0 else { return nil }
    let (endLBA, lbaOverflow) = lba.addingReportingOverflow(UInt64(blocks))
    guard !lbaOverflow else { return nil }
    let (byteOffset, offOverflow) = lba.multipliedReportingOverflow(by: UInt64(blockSize))
    guard !offOverflow else { return nil }
    let (_, endByteOverflow) = byteOffset.addingReportingOverflow(UInt64(byCDB))
    guard !endByteOverflow else { return nil }
    return (byteOffset, byCDB, endLBA)
}

private func saturatingLBARange(lba: UInt64, blocks: UInt32) -> Range<UInt64> {
    let step = UInt64(max(1, blocks))
    let (end, overflow) = lba.addingReportingOverflow(step)
    let safeEnd = overflow ? UInt64.max : end
    let safeStart = min(lba, safeEnd > 0 ? safeEnd - 1 : 0)
    return safeStart ..< max(safeStart &+ 1, safeEnd)
}

// MARK: - Batch Coalescer & Sequential Read-Ahead Cache

/// One validated SCSI READ/WRITE task inside a coalesced servicing unit.
public struct DextCoalescedMember: Sendable, Equatable {
    public let task: FetchedTask
    public let lba: UInt64
    public let blocks: UInt32
    public let byteOffset: UInt64
    public let length: Int
    public let fua: Bool

    public init(
        task: FetchedTask,
        lba: UInt64,
        blocks: UInt32,
        byteOffset: UInt64,
        length: Int,
        fua: Bool
    ) {
        self.task = task
        self.lba = lba
        self.blocks = blocks
        self.byteOffset = byteOffset
        self.length = length
        self.fua = fua
    }
}

/// Unit of work dispatched by `DextBridge` after LBA-adjacent batch coalescing.
public enum DextServicingUnit: Sendable, Equatable {
    case single(FetchedTask)
    case coalescedRead(members: [DextCoalescedMember], startOffset: UInt64, totalBytes: Int, fua: Bool)
    case coalescedWrite(members: [DextCoalescedMember], startOffset: UInt64, totalBytes: Int, fua: Bool)

    var allTasks: [FetchedTask] {
        switch self {
        case .single(let task):
            return [task]
        case .coalescedRead(let members, _, _, _), .coalescedWrite(let members, _, _, _):
            return members.map(\.task)
        }
    }
}

/// Merges contiguous `READ(10/16)` or `WRITE(10/16)` tasks fetched in the same
/// batch into single backend I/O units up to `maxCoalesceBytes` (`256 KiB`),
/// breaking strictly on direction changes, `FUA` mismatches, `SYNCHRONIZE CACHE`
/// barriers, short transfers, invalid slots, 0-length CDBs, LBA overflows, or
/// overlapping byte ranges.
///
/// Within a barrier-free, same-direction, same-FUA, mutually disjoint run,
/// members are sorted by `byteOffset` ascending before merging contiguous spans
/// so out-of-order multi-core kernel submissions (e.g. macOS 27.2 4 KiB cluster
/// fragments) still coalesce into large iSCSI/NVMe PDUs without ever reordering
/// conflicting or overlapping operations.
public enum DextBatchCoalescer {
    fileprivate struct IntervalSet {
        // Maintained sorted and coalesced into non-overlapping `[start, end)` spans.
        private(set) var spans: [(start: UInt64, end: UInt64)] = []
        private(set) var maxSpanBytes: Int = 0

        mutating func removeAll(keepingCapacity: Bool = true) {
            spans.removeAll(keepingCapacity: keepingCapacity)
            maxSpanBytes = 0
        }

        func overlaps(start: UInt64, end: UInt64) -> Bool {
            guard start < end else { return false }
            if let last = spans.last, last.end <= start {
                return false
            }
            for span in spans {
                if span.end <= start { continue }
                if span.start >= end { break }
                return true
            }
            return false
        }

        /// Inserts a disjoint `[start, end)` span and merges immediately adjacent
        /// neighbors. Caller must have verified `!overlaps(start:end:)`.
        mutating func insertDisjoint(start: UInt64, end: UInt64) {
            guard start < end else { return }
            if let last = spans.last, last.end <= start {
                let newStart: UInt64
                if last.end == start {
                    newStart = last.start
                    spans[spans.count - 1] = (newStart, end)
                } else {
                    newStart = start
                    spans.append((start, end))
                }
                let spanLen = Int(min(UInt64(Int.max), end &- newStart))
                if spanLen > maxSpanBytes {
                    maxSpanBytes = spanLen
                }
                return
            }
            var insertIndex = 0
            while insertIndex < spans.count && spans[insertIndex].start < start {
                insertIndex += 1
            }
            var newStart = start
            var newEnd = end
            var mergeLeft = false
            var mergeRight = false

            if insertIndex > 0 && spans[insertIndex - 1].end == newStart {
                newStart = spans[insertIndex - 1].start
                mergeLeft = true
            }
            if insertIndex < spans.count && spans[insertIndex].start == newEnd {
                newEnd = spans[insertIndex].end
                mergeRight = true
            }

            if mergeLeft && mergeRight {
                spans[insertIndex - 1] = (newStart, newEnd)
                spans.remove(at: insertIndex)
            } else if mergeLeft {
                spans[insertIndex - 1] = (newStart, newEnd)
            } else if mergeRight {
                spans[insertIndex] = (newStart, newEnd)
            } else {
                spans.insert((newStart, newEnd), at: insertIndex)
            }

            let spanLen = Int(min(UInt64(Int.max), newEnd &- newStart))
            if spanLen > maxSpanBytes {
                maxSpanBytes = spanLen
            }
        }
    }

    public static func coalesce(
        _ tasks: [FetchedTask],
        blockSize: Int,
        maxCoalesceBytes: Int = DextWireABI.defaultMaxCoalesceBytes,
        isSlotValid: (UInt64) -> Bool = { _ in true }
    ) -> [DextServicingUnit] {
        guard !tasks.isEmpty else { return [] }
        guard blockSize > 0 else { return tasks.map { .single($0) } }
        let limitBytes = max(blockSize, maxCoalesceBytes)

        var units: [DextServicingUnit] = []
        units.reserveCapacity(tasks.count)

        var currentMembers: [DextCoalescedMember] = []
        var currentIntervals = IntervalSet()
        var currentIsWrite = false
        var currentFUA = false
        var currentTargetID: UInt64 = 0
        var currentLUN: UInt64 = 0

        func flushRun() {
            guard !currentMembers.isEmpty else { return }
            Self.emitSortedDisjointRun(
                members: currentMembers,
                isWrite: currentIsWrite,
                fua: currentFUA,
                limitBytes: limitBytes,
                into: &units
            )
            currentMembers.removeAll(keepingCapacity: true)
            currentIntervals.removeAll(keepingCapacity: true)
        }

        for task in tasks {
            let isRead = task.opcode == SCSIOpcode.read10 || task.opcode == SCSIOpcode.read16
            let isWrite = task.opcode == SCSIOpcode.write10 || task.opcode == SCSIOpcode.write16
            guard isRead || isWrite else {
                flushRun()
                units.append(.single(task))
                continue
            }
            guard isSlotValid(task.slotIndex) else {
                flushRun()
                units.append(.single(task))
                continue
            }
            let sixteen = task.opcode == SCSIOpcode.read16 || task.opcode == SCSIOpcode.write16
            let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
            guard let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize) else {
                flushRun()
                units.append(.single(task))
                continue
            }
            let length = transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize)
            if length < span.byCDB || length <= 0 {
                flushRun()
                units.append(.single(task))
                continue
            }

            let fua = task.cdbFUA
            let member = DextCoalescedMember(
                task: task,
                lba: lba,
                blocks: blocks,
                byteOffset: span.byteOffset,
                length: length,
                fua: fua
            )
            let memberEnd = span.byteOffset &+ UInt64(length)

            if !currentMembers.isEmpty,
               currentIsWrite == isWrite,
               currentFUA == fua,
               currentTargetID == task.targetID,
               currentLUN == task.lun,
               !currentIntervals.overlaps(start: span.byteOffset, end: memberEnd) {
                currentMembers.append(member)
                currentIntervals.insertDisjoint(start: span.byteOffset, end: memberEnd)
            } else {
                flushRun()
                currentMembers.append(member)
                currentIntervals.insertDisjoint(start: span.byteOffset, end: memberEnd)
                currentIsWrite = isWrite
                currentFUA = fua
                currentTargetID = task.targetID
                currentLUN = task.lun
            }
        }

        flushRun()
        return units
    }

    /// Sorts mutually disjoint members by `byteOffset` ascending (preserving
    /// O(N) fast path when already sorted) and splits them into contiguous
    /// servicing units capped at `limitBytes`.
    fileprivate static func emitSortedDisjointRun(
        members: [DextCoalescedMember],
        isWrite: Bool,
        fua: Bool,
        limitBytes: Int,
        into units: inout [DextServicingUnit]
    ) {
        guard !members.isEmpty else { return }
        if members.count == 1 {
            let m = members[0]
            units.append(isWrite
                ? .coalescedWrite(members: [m], startOffset: m.byteOffset, totalBytes: m.length, fua: fua)
                : .coalescedRead(members: [m], startOffset: m.byteOffset, totalBytes: m.length, fua: fua))
            return
        }

        var isAlreadySorted = true
        for idx in 1 ..< members.count {
            if members[idx].byteOffset < members[idx - 1].byteOffset {
                isAlreadySorted = false
                break
            }
        }
        let ordered = isAlreadySorted ? members : members.sorted { $0.byteOffset < $1.byteOffset }

        var runStartIdx = 0
        var runStartOffset = ordered[0].byteOffset
        var runTotalBytes = ordered[0].length

        func emitSubRun(endIdx: Int) {
            let count = endIdx - runStartIdx
            guard count > 0 else { return }
            let subMembers: [DextCoalescedMember] = count == 1
                ? [ordered[runStartIdx]]
                : Array(ordered[runStartIdx ..< endIdx])
            if isWrite {
                units.append(.coalescedWrite(
                    members: subMembers,
                    startOffset: runStartOffset,
                    totalBytes: runTotalBytes,
                    fua: fua
                ))
            } else {
                units.append(.coalescedRead(
                    members: subMembers,
                    startOffset: runStartOffset,
                    totalBytes: runTotalBytes,
                    fua: fua
                ))
            }
        }

        for idx in 1 ..< ordered.count {
            let member = ordered[idx]
            if runStartOffset &+ UInt64(runTotalBytes) == member.byteOffset,
               runTotalBytes + member.length <= limitBytes {
                runTotalBytes += member.length
            } else {
                emitSubRun(endIdx: idx)
                runStartIdx = idx
                runStartOffset = member.byteOffset
                runTotalBytes = member.length
            }
        }
        emitSubRun(endIdx: ordered.count)
    }
}

/// One coalesced contiguous backend write unit emitted by `DextWriteBackCoalescer`
/// after its constituent frontend `4 KiB`–`64 KiB` non-FUA SCSI tasks have already
/// been accepted into the barrier-managed volatile write cache (`WCE=1`).
public struct DextWriteBackFlushUnit: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public let taskTag: UInt64
        public let offset: UInt64
        public let length: Int

        public init(taskTag: UInt64, offset: UInt64, length: Int) {
            self.taskTag = taskTag
            self.offset = offset
            self.length = length
        }
    }

    public let startOffset: UInt64
    public let data: Data
    public let lbaRange: Range<UInt64>
    public let items: [Item]
    public let frontendReceivedNanos: UInt64
    public let epoch: UInt64

    public var endOffset: UInt64 { startOffset &+ UInt64(data.count) }
}

/// Latch for deferred write-back backend errors reported on the next
/// `SYNCHRONIZE CACHE` barrier per SBC-4 volatile write-cache semantics.
private final class WriteBackErrorLatch: Sendable {
    private let state = OSAllocatedUnfairLock<String?>(initialState: nil)

    var hasPendingError: Bool {
        state.withLock { $0 != nil }
    }

    func record(_ description: String) {
        state.withLock {
            if $0 == nil {
                $0 = description
            }
        }
    }

    func consume() -> String? {
        state.withLock {
            let existing = $0
            $0 = nil
            return existing
        }
    }
}

/// Bounded, barrier-coherent volatile write-back coalescing cache (`WCE=1`)
/// for DriverKit SCSI targets.
///
/// Why this is required on macOS 27.2 (`IOMaximumByteCountWrite = 4096`):
/// `IOBlockStorageDriver` issues up to ~128 concurrent `16 KiB` page writes, and
/// `IOBreaker` splits each `16 KiB` request **serially** into four `4 KiB` SCSI
/// tasks (`+0K`, wait for completion, `+4K`, wait, `+8K`, wait, `+12K`).
/// Because the kernel will not even submit `+4K` until `+0K` completes, a
/// pre-completion coalescer only ever sees `16 KiB`-strided `+0K` chunks and
/// achieves `0%` coalescing.
///
/// When kernel `WriteCacheState == true` (`WCE=1`) barrier management has been
/// verified AND device-level write-through is off (`allowsWriteBackCoalescing == true`),
/// accepting non-FUA small writes into this strictly bounded cache (`<= 8 MiB`),
/// completing them immediately back to `IOBreaker`, and bridging the resulting
/// `+0K/+4K/+8K/+12K` chunks across adjacent pages into `256 KiB` contiguous
/// iSCSI `WRITE` PDUs cuts backend write PDUs by up to `64x` while maintaining
/// strict SCSI coherence:
/// 1. **Fail-closed activation**: Never buffers a single byte unless
///    `allowsWriteBackCoalescing == true` and no deferred backend error is latched.
/// 2. **Read-After-Write (RAW)**: Any `READ` overlapping a dirty extent flushes
///    that overlapping extent onto `OrderingGate` before the `READ` is admitted,
///    and every staged write invalidates `SequentialReadAheadCache` immediately.
/// 3. **Write-After-Write (WAW)**: Overwrites within the dirty cache apply newer
///    bytes in place; overwrites behind an in-flight flush serialize on `OrderingGate`.
/// 4. **FUA & Barrier Durability**: Any `FUA=1` write flushes overlapping dirty
///    extents first and executes synchronously; any `SYNCHRONIZE CACHE` drains
///    100% of dirty extents onto `OrderingGate` before issuing the target flush,
///    and fails with `CHECK CONDITION (03/0C/00)` if any deferred flush failed.
/// 5. **Strict Memory Bound**: Total staged + in-flight write-back bytes are
///    capped at `hardBudgetBytes` (`8 MiB`), applying smooth backpressure.
public struct DextWriteBackCoalescer: Sendable {
    public struct Config: Sendable, Equatable {
        public let maxCoalesceBytes: Int
        public let flushTargetBytes: Int
        public let maxStageableWriteBytes: Int
        public let softDirtyBytes: Int
        public let hardBudgetBytes: Int
        public let maxInFlightWriteBackBytes: Int
        public let maxStagedExtents: Int
        public let extentIdleFlushAge: Duration
        public let maxExtentAge: Duration

        public init(
            maxCoalesceBytes: Int = DextWireABI.defaultMaxCoalesceBytes,
            flushTargetBytes: Int? = nil,
            maxStageableWriteBytes: Int? = nil,
            softDirtyBytes: Int = 4 * 1024 * 1024,
            hardBudgetBytes: Int = 8 * 1024 * 1024,
            maxInFlightWriteBackBytes: Int = 4 * 1024 * 1024,
            maxStagedExtents: Int = 384,
            extentIdleFlushAge: Duration = .milliseconds(4),
            maxExtentAge: Duration = .milliseconds(15)
        ) {
            let safeMax = max(4096, maxCoalesceBytes)
            let safeTarget = min(safeMax, max(4096, flushTargetBytes ?? safeMax))
            let defaultStageable = min(max(4096, safeMax - 1), 65_536)
            let safeStageable = min(max(0, safeMax - 1), max(0, maxStageableWriteBytes ?? defaultStageable))
            let safeHard = max(safeMax * 2, hardBudgetBytes)
            let safeSoft = min(safeHard, max(safeMax, softDirtyBytes))
            let safeInFlight = min(safeHard, max(safeMax, maxInFlightWriteBackBytes))

            self.maxCoalesceBytes = safeMax
            self.flushTargetBytes = safeTarget
            self.maxStageableWriteBytes = safeStageable
            self.softDirtyBytes = safeSoft
            self.hardBudgetBytes = safeHard
            self.maxInFlightWriteBackBytes = safeInFlight
            self.maxStagedExtents = max(4, maxStagedExtents)
            self.extentIdleFlushAge = extentIdleFlushAge
            self.maxExtentAge = max(extentIdleFlushAge, maxExtentAge)
        }
    }

    private struct Chunk: Sendable {
        var data: Data
        var items: [DextWriteBackFlushUnit.Item]
    }

    /// Disjoint dirty extent partitioned into `<= config.flushTargetBytes`
    /// chunks (`head` + optional `tailChunks`) so bridging a full `256 KiB`
    /// extent with a trailing neighbor page never reallocates `256 KiB -> 512 KiB`
    /// and `takeFullExtents()` peels off `head` with zero byte copies.
    ///
    /// Invariant:
    /// - `head.data.count <= config.flushTargetBytes`
    /// - `!tailChunks.isEmpty` implies `head.data.count == config.flushTargetBytes`
    ///   and every `tailChunks[0 ..< tailChunks.count - 1].data.count == config.flushTargetBytes`
    /// - `totalBytes == head.data.count + tailChunks.reduce(0) { $0 + $1.data.count }`
    private struct Extent: Sendable {
        var startOffset: UInt64
        var totalBytes: Int
        var head: Chunk
        var tailChunks: [Chunk]
        var firstReceivedNanos: UInt64
        var firstTouchedAt: ContinuousClock.Instant
        var lastTouchedAt: ContinuousClock.Instant

        var endOffset: UInt64 { startOffset &+ UInt64(totalBytes) }
    }

    public let config: Config
    private var extents: [Extent] = []
    private var totalDirtyBytes: Int = 0
    private var fullExtentCount: Int = 0
    private var earliestExpiryDeadline: ContinuousClock.Instant? = nil
    private var targetID: UInt64 = 0
    private var lun: UInt64 = 0
    private var epoch: UInt64 = 0
    private var blockSize: Int = 512

    public init(config: Config = Config()) {
        self.config = config
    }

    public var isEmpty: Bool { extents.isEmpty }
    public var bufferedBytes: Int { totalDirtyBytes }
    public var stagedExtentCount: Int { extents.count }
    public var hasFullExtent: Bool { fullExtentCount > 0 }
    public var largestExtentBytes: Int { extents.map(\.totalBytes).max() ?? 0 }

    public func contextMatches(targetID: UInt64, lun: UInt64, epoch: UInt64, blockSize: Int) -> Bool {
        guard !extents.isEmpty else { return true }
        return self.targetID == targetID
            && self.lun == lun
            && self.epoch == epoch
            && self.blockSize == blockSize
    }

    @inline(__always)
    private mutating func noteExpiryLowerBound(
        firstTouchedAt: ContinuousClock.Instant,
        lastTouchedAt: ContinuousClock.Instant
    ) {
        let idleDue = lastTouchedAt.advanced(by: config.extentIdleFlushAge)
        let maxDue = firstTouchedAt.advanced(by: config.maxExtentAge)
        let due = min(idleDue, maxDue)
        if let cur = earliestExpiryDeadline {
            if due < cur { earliestExpiryDeadline = due }
        } else {
            earliestExpiryDeadline = due
        }
    }

    private static func appendRawBytes(
        _ bytes: UnsafeRawBufferPointer,
        item: DextWriteBackFlushUnit.Item?,
        to extent: inout Extent,
        target: Int
    ) {
        let len = bytes.count
        guard len > 0 else { return }
        let basePtr = bytes.baseAddress
        var srcOff = 0

        if extent.tailChunks.isEmpty && extent.head.data.count < target {
            let oldCount = extent.head.data.count
            let take = min(target - oldCount, len)
            if oldCount <= 16_384 && (oldCount + take) > 16_384 {
                extent.head.data.reserveCapacity(target)
                extent.head.items.reserveCapacity(min(64, max(4, target / 4096)))
            }
            if let p = basePtr {
                extent.head.data.append(p.assumingMemoryBound(to: UInt8.self), count: take)
            }
            if let item {
                extent.head.items.append(
                    take == len
                        ? item
                        : DextWriteBackFlushUnit.Item(taskTag: item.taskTag, offset: item.offset, length: take)
                )
            }
            srcOff += take
        }

        while srcOff < len {
            if !extent.tailChunks.isEmpty {
                let lastIdx = extent.tailChunks.count - 1
                let oldCount = extent.tailChunks[lastIdx].data.count
                if oldCount < target {
                    let take = min(target - oldCount, len - srcOff)
                    if oldCount <= 16_384 && (oldCount + take) > 16_384 {
                        extent.tailChunks[lastIdx].data.reserveCapacity(target)
                        extent.tailChunks[lastIdx].items.reserveCapacity(min(64, max(4, target / 4096)))
                    }
                    if let p = basePtr {
                        extent.tailChunks[lastIdx].data.append(
                            p.advanced(by: srcOff).assumingMemoryBound(to: UInt8.self),
                            count: take
                        )
                    }
                    if let item {
                        extent.tailChunks[lastIdx].items.append(
                            srcOff == 0 && take == len
                                ? item
                                : DextWriteBackFlushUnit.Item(
                                    taskTag: item.taskTag,
                                    offset: item.offset &+ UInt64(srcOff),
                                    length: take
                                )
                        )
                    }
                    srcOff += take
                    continue
                }
            }
            let take = min(target, len - srcOff)
            var buf = Data()
            buf.reserveCapacity(max(take, min(16_384, target)))
            if let p = basePtr {
                buf.append(p.advanced(by: srcOff).assumingMemoryBound(to: UInt8.self), count: take)
            }
            var chunkItems: [DextWriteBackFlushUnit.Item] = []
            if let item {
                chunkItems.append(
                    srcOff == 0 && take == len
                        ? item
                        : DextWriteBackFlushUnit.Item(
                            taskTag: item.taskTag,
                            offset: item.offset &+ UInt64(srcOff),
                            length: take
                        )
                )
            }
            extent.tailChunks.append(Chunk(data: buf, items: chunkItems))
            srcOff += take
        }

        extent.totalBytes += len
    }

    private static func appendChunk(
        _ chunk: Chunk,
        chunkStartOffset: UInt64,
        to extent: inout Extent,
        target: Int
    ) {
        let len = chunk.data.count
        guard len > 0 else { return }

        let lastIsFull: Bool = extent.tailChunks.isEmpty
            ? (extent.head.data.count == target)
            : (extent.tailChunks[extent.tailChunks.count - 1].data.count == target)
        if lastIsFull {
            // Zero-copy O(1) chunk move when the previous chunk is already full!
            extent.tailChunks.append(chunk)
            extent.totalBytes += len
            return
        }

        let currentTailLen: Int = extent.tailChunks.isEmpty
            ? extent.head.data.count
            : extent.tailChunks[extent.tailChunks.count - 1].data.count
        let room = target - currentTailLen

        if len <= room {
            // Entire `chunk` fits into the current last chunk without splitting.
            if extent.tailChunks.isEmpty {
                if currentTailLen <= 16_384 && (currentTailLen + len) > 16_384 {
                    extent.head.data.reserveCapacity(target)
                    extent.head.items.reserveCapacity(min(64, max(4, target / 4096)))
                }
                extent.head.data.append(chunk.data)
                extent.head.items.append(contentsOf: chunk.items)
            } else {
                let lastIdx = extent.tailChunks.count - 1
                if currentTailLen <= 16_384 && (currentTailLen + len) > 16_384 {
                    extent.tailChunks[lastIdx].data.reserveCapacity(target)
                    extent.tailChunks[lastIdx].items.reserveCapacity(min(64, max(4, target / 4096)))
                }
                extent.tailChunks[lastIdx].data.append(chunk.data)
                extent.tailChunks[lastIdx].items.append(contentsOf: chunk.items)
            }
            extent.totalBytes += len
            return
        }

        // Split `chunk` at `room` to top up the current chunk to `target` and
        // place the remainder in a new trailing chunk (never exceeding `target`).
        let splitOffset = chunkStartOffset &+ UInt64(room)
        let base = chunk.data.startIndex
        let prefixSlice = chunk.data[base ..< (base + room)]
        let suffixData = Data(chunk.data[(base + room) ..< chunk.data.endIndex])

        var prefixItems: [DextWriteBackFlushUnit.Item] = []
        var suffixItems: [DextWriteBackFlushUnit.Item] = []
        prefixItems.reserveCapacity(chunk.items.count)
        for it in chunk.items {
            if it.offset < splitOffset {
                prefixItems.append(it)
            } else {
                suffixItems.append(it)
            }
        }
        if prefixItems.isEmpty {
            prefixItems = [DextWriteBackFlushUnit.Item(taskTag: 0, offset: chunkStartOffset, length: room)]
        }
        if suffixItems.isEmpty {
            suffixItems = [DextWriteBackFlushUnit.Item(taskTag: 0, offset: splitOffset, length: suffixData.count)]
        }

        if extent.tailChunks.isEmpty {
            if currentTailLen <= 16_384 && target > 16_384 {
                extent.head.data.reserveCapacity(target)
            }
            extent.head.data.append(prefixSlice)
            extent.head.items.append(contentsOf: prefixItems)
        } else {
            let lastIdx = extent.tailChunks.count - 1
            if currentTailLen <= 16_384 && target > 16_384 {
                extent.tailChunks[lastIdx].data.reserveCapacity(target)
            }
            extent.tailChunks[lastIdx].data.append(prefixSlice)
            extent.tailChunks[lastIdx].items.append(contentsOf: prefixItems)
        }
        extent.tailChunks.append(Chunk(data: suffixData, items: suffixItems))
        extent.totalBytes += len
    }

    private static func overwriteRawBytes(
        _ bytes: UnsafeRawBufferPointer,
        atRelativeOffset relStart: Int,
        item: DextWriteBackFlushUnit.Item,
        in extent: inout Extent,
        target: Int
    ) {
        let len = bytes.count
        guard len > 0, let srcBase = bytes.baseAddress else { return }
        var remaining = len
        var srcOff = 0
        var curRel = relStart

        while remaining > 0 {
            let chunkIdx = curRel / target
            let inChunkOff = curRel % target
            let take = min(remaining, target - inChunkOff)
            let pieceItem = (srcOff == 0 && take == len)
                ? item
                : DextWriteBackFlushUnit.Item(
                    taskTag: item.taskTag,
                    offset: item.offset &+ UInt64(srcOff),
                    length: take
                )
            if chunkIdx == 0 {
                extent.head.data.withUnsafeMutableBytes { dstBuf in
                    if let dst = dstBuf.baseAddress {
                        dst.advanced(by: inChunkOff).copyMemory(from: srcBase.advanced(by: srcOff), byteCount: take)
                    }
                }
                extent.head.items.append(pieceItem)
            } else {
                let tIdx = chunkIdx - 1
                extent.tailChunks[tIdx].data.withUnsafeMutableBytes { dstBuf in
                    if let dst = dstBuf.baseAddress {
                        dst.advanced(by: inChunkOff).copyMemory(from: srcBase.advanced(by: srcOff), byteCount: take)
                    }
                }
                extent.tailChunks[tIdx].items.append(pieceItem)
            }
            srcOff += take
            curRel += take
            remaining -= take
        }
    }

    /// Inserts or merges a validated non-FUA write into the sorted, disjoint
    /// dirty extent map. Returns `false` only on invalid/overflowing arguments.
    @discardableResult
    public mutating func stage(
        offset: UInt64,
        payload: Data,
        taskTag: UInt64,
        targetID: UInt64,
        lun: UInt64,
        epoch: UInt64,
        blockSize: Int,
        now: ContinuousClock.Instant,
        frontendReceivedNanos: UInt64
    ) -> Bool {
        stageTrackingFull(
            offset: offset,
            payload: payload,
            taskTag: taskTag,
            targetID: targetID,
            lun: lun,
            epoch: epoch,
            blockSize: blockSize,
            now: now,
            frontendReceivedNanos: frontendReceivedNanos
        ).staged
    }

    /// Stages a write and reports whether the touched extent has reached
    /// `config.flushTargetBytes`, letting the pump skip O(N) `takeFullExtents()`
    /// scans after small appends.
    internal mutating func stageTrackingFull(
        offset: UInt64,
        payload: Data,
        taskTag: UInt64,
        targetID: UInt64,
        lun: UInt64,
        epoch: UInt64,
        blockSize: Int,
        now: ContinuousClock.Instant,
        frontendReceivedNanos: UInt64
    ) -> (staged: Bool, reachedTarget: Bool) {
        payload.withUnsafeBytes { raw in
            stageRawTrackingFull(
                offset: offset,
                bytes: raw,
                taskTag: taskTag,
                targetID: targetID,
                lun: lun,
                epoch: epoch,
                blockSize: blockSize,
                now: now,
                frontendReceivedNanos: frontendReceivedNanos
            )
        }
    }

    /// Zero-intermediate-buffer variant that stages raw bytes directly from the
    /// mapped DriverKit arena into the coalescer's chunked extent storage.
    internal mutating func stageRawTrackingFull(
        offset: UInt64,
        bytes: UnsafeRawBufferPointer,
        taskTag: UInt64,
        targetID: UInt64,
        lun: UInt64,
        epoch: UInt64,
        blockSize: Int,
        now: ContinuousClock.Instant,
        frontendReceivedNanos: UInt64
    ) -> (staged: Bool, reachedTarget: Bool) {
        let byteCount = bytes.count
        guard byteCount > 0, blockSize > 0 else { return (false, false) }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(byteCount))
        guard !overflow else { return (false, false) }

        if extents.isEmpty {
            self.targetID = targetID
            self.lun = lun
            self.epoch = epoch
            self.blockSize = blockSize
        }

        let target = config.flushTargetBytes
        let item = DextWriteBackFlushUnit.Item(
            taskTag: taskTag,
            offset: offset,
            length: byteCount
        )

        // Binary search for first index `lo` with `extents[lo].endOffset >= offset`.
        var lo = 0
        var hi = extents.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if extents[mid].endOffset < offset {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        // Advance `hi` over all extents touching or overlapping `[offset, endOffset)`.
        hi = lo
        while hi < extents.count && extents[hi].startOffset <= endOffset {
            hi += 1
        }

        // Fast path 1: completely disjoint with gaps on both sides.
        if lo == hi {
            var extent = Extent(
                startOffset: offset,
                totalBytes: 0,
                head: Chunk(data: Data(), items: []),
                tailChunks: [],
                firstReceivedNanos: frontendReceivedNanos,
                firstTouchedAt: now,
                lastTouchedAt: now
            )
            let initialCap = min(target, max(byteCount, min(16_384, target)))
            extent.head.data.reserveCapacity(initialCap)
            extent.head.items.reserveCapacity(4)
            Self.appendRawBytes(bytes, item: item, to: &extent, target: target)
            let isFull = extent.totalBytes >= target
            if isFull { fullExtentCount += 1 }
            extents.insert(extent, at: lo)
            totalDirtyBytes += byteCount
            noteExpiryLowerBound(firstTouchedAt: now, lastTouchedAt: now)
            return (true, isFull)
        }

        // Fast path 2: pure right-append to a single existing extent.
        if hi == lo + 1 && extents[lo].endOffset == offset {
            let wasFull = extents[lo].totalBytes >= target
            Self.appendRawBytes(bytes, item: item, to: &extents[lo], target: target)
            let isFull = extents[lo].totalBytes >= target
            if !wasFull && isFull { fullExtentCount += 1 }
            extents[lo].lastTouchedAt = now
            totalDirtyBytes += byteCount
            noteExpiryLowerBound(firstTouchedAt: extents[lo].firstTouchedAt, lastTouchedAt: now)
            return (true, isFull)
        }

        // Fast path 3: pure in-place WAW overwrite completely within one extent.
        if hi == lo + 1 && offset >= extents[lo].startOffset && endOffset <= extents[lo].endOffset {
            let rel = Int(offset - extents[lo].startOffset)
            Self.overwriteRawBytes(bytes, atRelativeOffset: rel, item: item, in: &extents[lo], target: target)
            extents[lo].lastTouchedAt = now
            noteExpiryLowerBound(firstTouchedAt: extents[lo].firstTouchedAt, lastTouchedAt: now)
            return (true, extents[lo].totalBytes >= target)
        }

        // Fast path 4: exact bridge connecting `extents[lo]` on the left and `extents[lo + 1]` on the right.
        if hi == lo + 2 && extents[lo].endOffset == offset && endOffset == extents[lo + 1].startOffset {
            let right = extents[lo + 1]
            let oldFull = (extents[lo].totalBytes >= target ? 1 : 0) + (right.totalBytes >= target ? 1 : 0)
            Self.appendRawBytes(bytes, item: item, to: &extents[lo], target: target)
            var rightCursor = right.startOffset
            Self.appendChunk(right.head, chunkStartOffset: rightCursor, to: &extents[lo], target: target)
            rightCursor &+= UInt64(right.head.data.count)
            for tc in right.tailChunks {
                Self.appendChunk(tc, chunkStartOffset: rightCursor, to: &extents[lo], target: target)
                rightCursor &+= UInt64(tc.data.count)
            }
            extents[lo].firstReceivedNanos = min(extents[lo].firstReceivedNanos, right.firstReceivedNanos)
            extents[lo].firstTouchedAt = min(extents[lo].firstTouchedAt, right.firstTouchedAt)
            extents[lo].lastTouchedAt = now
            extents.remove(at: lo + 1)
            let isFull = extents[lo].totalBytes >= target
            fullExtentCount += (isFull ? 1 : 0) - oldFull
            totalDirtyBytes += byteCount
            noteExpiryLowerBound(firstTouchedAt: extents[lo].firstTouchedAt, lastTouchedAt: now)
            return (true, isFull)
        }

        // Fast path 5: exact left-prepend onto a single single-chunk extent fitting within `target`
        // (avoids zero-filling and double-copying when out-of-order sub-pages arrive descending).
        if hi == lo + 1 &&
           endOffset == extents[lo].startOffset &&
           extents[lo].tailChunks.isEmpty &&
           extents[lo].head.data.count + byteCount <= target {
            let wasFull = extents[lo].totalBytes >= target
            let newLen = byteCount + extents[lo].head.data.count
            var newData = Data()
            newData.reserveCapacity(newLen > 16_384 ? target : min(target, max(newLen, min(16_384, target))))
            if let p = bytes.baseAddress {
                newData.append(p.assumingMemoryBound(to: UInt8.self), count: byteCount)
            }
            newData.append(extents[lo].head.data)
            var newItems: [DextWriteBackFlushUnit.Item] = []
            newItems.reserveCapacity(max(1 + extents[lo].head.items.count, newLen > 16_384 ? min(64, max(4, target / 4096)) : 4))
            newItems.append(item)
            newItems.append(contentsOf: extents[lo].head.items)
            extents[lo].startOffset = offset
            extents[lo].totalBytes = newLen
            extents[lo].head = Chunk(data: newData, items: newItems)
            extents[lo].firstReceivedNanos = min(extents[lo].firstReceivedNanos, frontendReceivedNanos)
            extents[lo].lastTouchedAt = now
            let isFull = newLen >= target
            if !wasFull && isFull { fullExtentCount += 1 }
            totalDirtyBytes += byteCount
            noteExpiryLowerBound(firstTouchedAt: extents[lo].firstTouchedAt, lastTouchedAt: now)
            return (true, isFull)
        }

        // General path: union of `extents[lo..<hi]` and `[offset, endOffset)` with new bytes winning
        // on overlap. Builds final `<= target` chunks directly with zero zero-fill and single copy.
        let unionStart = min(offset, extents[lo].startOffset)
        let unionEnd = max(endOffset, extents[hi - 1].endOffset)
        let unionLen = Int(unionEnd &- unionStart)
        var combinedItems: [DextWriteBackFlushUnit.Item] = []
        var oldBytes = 0
        var oldFull = 0
        var earliestNanos = frontendReceivedNanos
        var earliestTouched = now

        for idx in lo ..< hi {
            let ext = extents[idx]
            oldBytes += ext.totalBytes
            if ext.totalBytes >= target { oldFull += 1 }
            combinedItems.append(contentsOf: ext.head.items)
            for tc in ext.tailChunks {
                combinedItems.append(contentsOf: tc.items)
            }
            earliestNanos = min(earliestNanos, ext.firstReceivedNanos)
            earliestTouched = min(earliestTouched, ext.firstTouchedAt)
        }
        combinedItems.append(item)

        func buildChunkData(chunkStart: UInt64, chunkLen: Int) -> Data {
            let chunkEnd = chunkStart &+ UInt64(chunkLen)
            func fill(into dstBase: UnsafeMutableRawPointer) {
                for idx in lo ..< hi {
                    let ext = extents[idx]
                    if ext.endOffset <= chunkStart { continue }
                    if ext.startOffset >= chunkEnd { break }
                    var pieceStart = ext.startOffset
                    let headLen = ext.head.data.count
                    if headLen > 0 {
                        let pieceEnd = pieceStart &+ UInt64(headLen)
                        if pieceEnd > chunkStart && pieceStart < chunkEnd {
                            let ovStart = max(pieceStart, chunkStart)
                            let ovEnd = min(pieceEnd, chunkEnd)
                            let srcOff = Int(ovStart &- pieceStart)
                            let dstOff = Int(ovStart &- chunkStart)
                            let copyLen = Int(ovEnd &- ovStart)
                            ext.head.data.withUnsafeBytes { srcBuf in
                                if let srcBase = srcBuf.baseAddress {
                                    dstBase.advanced(by: dstOff).copyMemory(
                                        from: srcBase.advanced(by: srcOff),
                                        byteCount: copyLen
                                    )
                                }
                            }
                        }
                        pieceStart = pieceEnd
                    }
                    for tc in ext.tailChunks {
                        if pieceStart >= chunkEnd { break }
                        let tcLen = tc.data.count
                        guard tcLen > 0 else { continue }
                        let pieceEnd = pieceStart &+ UInt64(tcLen)
                        if pieceEnd > chunkStart {
                            let ovStart = max(pieceStart, chunkStart)
                            let ovEnd = min(pieceEnd, chunkEnd)
                            let srcOff = Int(ovStart &- pieceStart)
                            let dstOff = Int(ovStart &- chunkStart)
                            let copyLen = Int(ovEnd &- ovStart)
                            tc.data.withUnsafeBytes { srcBuf in
                                if let srcBase = srcBuf.baseAddress {
                                    dstBase.advanced(by: dstOff).copyMemory(
                                        from: srcBase.advanced(by: srcOff),
                                        byteCount: copyLen
                                    )
                                }
                            }
                        }
                        pieceStart = pieceEnd
                    }
                }
                if endOffset > chunkStart && offset < chunkEnd, let srcBase = bytes.baseAddress {
                    let ovStart = max(offset, chunkStart)
                    let ovEnd = min(endOffset, chunkEnd)
                    let srcOff = Int(ovStart &- offset)
                    let dstOff = Int(ovStart &- chunkStart)
                    let copyLen = Int(ovEnd &- ovStart)
                    if copyLen > 0 {
                        dstBase.advanced(by: dstOff).copyMemory(
                            from: srcBase.advanced(by: srcOff),
                            byteCount: copyLen
                        )
                    }
                }
            }

            if let raw = malloc(chunkLen) {
                fill(into: raw)
                return Data(bytesNoCopy: raw, count: chunkLen, deallocator: .free)
            }
            var fallback = Data(count: chunkLen)
            fallback.withUnsafeMutableBytes { dstBuf in
                if let dstBase = dstBuf.baseAddress {
                    fill(into: dstBase)
                }
            }
            return fallback
        }

        let newExtent: Extent
        if unionLen <= target {
            newExtent = Extent(
                startOffset: unionStart,
                totalBytes: unionLen,
                head: Chunk(data: buildChunkData(chunkStart: unionStart, chunkLen: unionLen), items: combinedItems),
                tailChunks: [],
                firstReceivedNanos: earliestNanos,
                firstTouchedAt: earliestTouched,
                lastTouchedAt: now
            )
        } else {
            var chunks: [Chunk] = []
            chunks.reserveCapacity((unionLen + target - 1) / target)
            var cursor = 0
            var remainingItems = combinedItems
            while cursor < unionLen {
                let chunkLen = min(target, unionLen - cursor)
                let chunkStart = unionStart &+ UInt64(cursor)
                let chunkEnd = chunkStart &+ UInt64(chunkLen)
                let chunkData = buildChunkData(chunkStart: chunkStart, chunkLen: chunkLen)
                var chunkItems: [DextWriteBackFlushUnit.Item] = []
                if cursor + chunkLen >= unionLen {
                    chunkItems = remainingItems
                    remainingItems = []
                } else {
                    var nextRemaining: [DextWriteBackFlushUnit.Item] = []
                    for it in remainingItems {
                        if it.offset < chunkEnd {
                            chunkItems.append(it)
                        } else {
                            nextRemaining.append(it)
                        }
                    }
                    remainingItems = nextRemaining
                }
                if chunkItems.isEmpty {
                    chunkItems = [DextWriteBackFlushUnit.Item(taskTag: 0, offset: chunkStart, length: chunkLen)]
                }
                chunks.append(Chunk(data: chunkData, items: chunkItems))
                cursor += chunkLen
            }
            let headChunk = chunks.removeFirst()
            newExtent = Extent(
                startOffset: unionStart,
                totalBytes: unionLen,
                head: headChunk,
                tailChunks: chunks,
                firstReceivedNanos: earliestNanos,
                firstTouchedAt: earliestTouched,
                lastTouchedAt: now
            )
        }

        extents.replaceSubrange(lo ..< hi, with: [newExtent])
        let isFull = unionLen >= target
        fullExtentCount += (isFull ? 1 : 0) - oldFull
        totalDirtyBytes = totalDirtyBytes - oldBytes + unionLen
        noteExpiryLowerBound(firstTouchedAt: earliestTouched, lastTouchedAt: now)
        return (true, isFull)
    }

    private func makeLBARange(startOffset: UInt64, byteCount: Int) -> Range<UInt64> {
        let bs = UInt64(max(1, blockSize))
        let startLBA = startOffset / bs
        let blocks = (UInt64(max(1, byteCount)) &+ bs &- 1) / bs
        let (endLBA, overflow) = startLBA.addingReportingOverflow(max(1, blocks))
        let safeEnd = overflow ? UInt64.max : max(startLBA &+ 1, endLBA)
        return startLBA ..< safeEnd
    }

    private func makeFlushUnit(
        startOffset: UInt64,
        chunk: Chunk,
        frontendReceivedNanos: UInt64
    ) -> DextWriteBackFlushUnit {
        let items = chunk.items.isEmpty
            ? [DextWriteBackFlushUnit.Item(taskTag: 0, offset: startOffset, length: chunk.data.count)]
            : chunk.items
        return DextWriteBackFlushUnit(
            startOffset: startOffset,
            data: chunk.data,
            lbaRange: makeLBARange(startOffset: startOffset, byteCount: chunk.data.count),
            items: items,
            frontendReceivedNanos: frontendReceivedNanos,
            epoch: epoch
        )
    }

    private func emitUnits(from extent: Extent) -> [DextWriteBackFlushUnit] {
        guard extent.totalBytes > 0 else { return [] }
        if extent.tailChunks.isEmpty {
            return [makeFlushUnit(
                startOffset: extent.startOffset,
                chunk: extent.head,
                frontendReceivedNanos: extent.firstReceivedNanos
            )]
        }

        let cap = config.maxCoalesceBytes
        if extent.totalBytes <= cap {
            // Custom `flushTargetBytes < maxCoalesceBytes` where caller flushed
            // without peeling full extents: emit a single combined unit.
            var combinedData = Data()
            combinedData.reserveCapacity(extent.totalBytes)
            combinedData.append(extent.head.data)
            var combinedItems = extent.head.items
            for tc in extent.tailChunks {
                combinedData.append(tc.data)
                combinedItems.append(contentsOf: tc.items)
            }
            return [makeFlushUnit(
                startOffset: extent.startOffset,
                chunk: Chunk(data: combinedData, items: combinedItems),
                frontendReceivedNanos: extent.firstReceivedNanos
            )]
        }

        var units: [DextWriteBackFlushUnit] = []
        units.reserveCapacity(1 + extent.tailChunks.count)
        var cursor = extent.startOffset
        units.append(makeFlushUnit(
            startOffset: cursor,
            chunk: extent.head,
            frontendReceivedNanos: extent.firstReceivedNanos
        ))
        cursor &+= UInt64(extent.head.data.count)
        for tc in extent.tailChunks where !tc.data.isEmpty {
            units.append(makeFlushUnit(
                startOffset: cursor,
                chunk: tc,
                frontendReceivedNanos: extent.firstReceivedNanos
            ))
            cursor &+= UInt64(tc.data.count)
        }
        return units
    }

    /// Peels off leading `flushTargetBytes` (`256 KiB`) chunks from any extent
    /// that has reached full flush size with zero byte copies, keeping any
    /// partial trailing tail staged so subsequent writes keep coalescing.
    public mutating func takeFullExtents() -> [DextWriteBackFlushUnit] {
        takeFullExtents(maxUnits: Int.max)
    }

    /// Bounded variant peeling at most `maxUnits` full `flushTargetBytes` chunks
    /// so `pump()` can pace backend write-back concurrency within
    /// `maxInFlightWriteBackBytes` while preserving staging headroom.
    internal mutating func takeFullExtents(maxUnits: Int) -> [DextWriteBackFlushUnit] {
        guard fullExtentCount > 0, !extents.isEmpty, maxUnits > 0 else { return [] }
        let target = config.flushTargetBytes
        var out: [DextWriteBackFlushUnit] = []
        out.reserveCapacity(min(fullExtentCount, maxUnits))
        var idx = 0

        while idx < extents.count && fullExtentCount > 0 && out.count < maxUnits {
            if extents[idx].totalBytes < target {
                idx += 1
                continue
            }
            let headChunk = extents[idx].head
            let unitStart = extents[idx].startOffset
            let unitReceivedNanos = extents[idx].firstReceivedNanos
            totalDirtyBytes -= headChunk.data.count
            out.append(makeFlushUnit(
                startOffset: unitStart,
                chunk: headChunk,
                frontendReceivedNanos: unitReceivedNanos
            ))

            if extents[idx].tailChunks.isEmpty {
                extents.remove(at: idx)
                fullExtentCount -= 1
            } else {
                let nextHead = extents[idx].tailChunks.removeFirst()
                extents[idx].head = nextHead
                extents[idx].totalBytes -= headChunk.data.count
                extents[idx].startOffset &+= UInt64(headChunk.data.count)
                extents[idx].firstTouchedAt = extents[idx].lastTouchedAt
                if extents[idx].totalBytes < target {
                    fullExtentCount -= 1
                    idx += 1
                }
                // Otherwise stay on `idx` in case the new `head` is also full (`== target`).
            }
        }
        if extents.isEmpty {
            earliestExpiryDeadline = nil
            fullExtentCount = 0
        }
        return out
    }

    /// Removes and returns only the dirty extents strictly overlapping `[start, end)`.
    /// Disjoint extents remain staged untouched so interleaved metadata READs do not
    /// shatter assembling sequential write extents.
    public mutating func takeOverlapping(start: UInt64, end: UInt64) -> [DextWriteBackFlushUnit] {
        guard start < end, !extents.isEmpty else { return [] }
        // Binary search for first index `lo` with `extents[lo].endOffset > start`.
        var lo = 0
        var hi = extents.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if extents[mid].endOffset <= start {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        hi = lo
        while hi < extents.count && extents[hi].startOffset < end {
            hi += 1
        }
        guard lo < hi else { return [] }

        let target = config.flushTargetBytes
        var out: [DextWriteBackFlushUnit] = []
        for idx in lo ..< hi {
            let ext = extents[idx]
            totalDirtyBytes -= ext.totalBytes
            if ext.totalBytes >= target { fullExtentCount -= 1 }
            out.append(contentsOf: emitUnits(from: ext))
        }
        extents.removeSubrange(lo ..< hi)
        if extents.isEmpty {
            earliestExpiryDeadline = nil
            fullExtentCount = 0
        }
        return out
    }

    /// Flushes extents past `extentIdleFlushAge` / `maxExtentAge`, and when
    /// `allowOverflowEviction` is true and soft dirty or extent-count thresholds
    /// are exceeded, evicts victims in O(N log N) + O(N) compaction (preferring
    /// largest extents under pure byte pressure to avoid shattering assembling
    /// pages, and oldest-touched under extent-count pressure).
    public mutating func takeExpiredOrOverflowExtents(
        now: ContinuousClock.Instant,
        allowOverflowEviction: Bool
    ) -> [DextWriteBackFlushUnit] {
        guard !extents.isEmpty else { return [] }
        let target = config.flushTargetBytes
        var out: [DextWriteBackFlushUnit] = []

        // O(1) fast skip when no extent can possibly have expired yet.
        let needExpiryScan: Bool
        if let earliest = earliestExpiryDeadline {
            needExpiryScan = now >= earliest
        } else {
            needExpiryScan = true
        }

        if needExpiryScan {
            var nextEarliest: ContinuousClock.Instant? = nil
            var keepIdx = 0
            for i in 0 ..< extents.count {
                let ext = extents[i]
                let idleDue = ext.lastTouchedAt.advanced(by: config.extentIdleFlushAge)
                let maxDue = ext.firstTouchedAt.advanced(by: config.maxExtentAge)
                let due = min(idleDue, maxDue)
                if now >= due {
                    totalDirtyBytes -= ext.totalBytes
                    if ext.totalBytes >= target { fullExtentCount -= 1 }
                    out.append(contentsOf: emitUnits(from: ext))
                } else {
                    if let cur = nextEarliest {
                        if due < cur { nextEarliest = due }
                    } else {
                        nextEarliest = due
                    }
                    if keepIdx != i {
                        extents[keepIdx] = ext
                    }
                    keepIdx += 1
                }
            }
            if keepIdx < extents.count {
                extents.removeSubrange(keepIdx ..< extents.count)
            }
            earliestExpiryDeadline = nextEarliest
        }

        if allowOverflowEviction && (totalDirtyBytes > config.softDirtyBytes || extents.count > config.maxStagedExtents) {
            let targetBytes = (config.softDirtyBytes * 3) / 4
            let targetExtents = (config.maxStagedExtents * 3) / 4
            let pureBytePressure = extents.count <= config.maxStagedExtents
            var order = Array(0 ..< extents.count)
            if pureBytePressure {
                // Under pure byte pressure, evict the largest extents first
                // (tie-break oldest) so 1-2 near-full extents relieve memory
                // without shattering small assembling 4-12 KiB pages.
                order.sort { a, b in
                    let ea = extents[a]
                    let eb = extents[b]
                    if ea.totalBytes != eb.totalBytes {
                        return ea.totalBytes > eb.totalBytes
                    }
                    return ea.lastTouchedAt < eb.lastTouchedAt
                }
            } else {
                // Under extent-count pressure, evict oldest-touched first (tie-break largest).
                order.sort { a, b in
                    let ea = extents[a]
                    let eb = extents[b]
                    if ea.lastTouchedAt != eb.lastTouchedAt {
                        return ea.lastTouchedAt < eb.lastTouchedAt
                    }
                    return ea.totalBytes > eb.totalBytes
                }
            }

            var evictedMask = [Bool](repeating: false, count: extents.count)
            var projectedBytes = totalDirtyBytes
            var projectedCount = extents.count
            for idx in order {
                if projectedBytes <= targetBytes && projectedCount <= targetExtents {
                    break
                }
                evictedMask[idx] = true
                projectedBytes -= extents[idx].totalBytes
                projectedCount -= 1
            }

            var keepIdx = 0
            for i in 0 ..< extents.count {
                let ext = extents[i]
                if evictedMask[i] {
                    totalDirtyBytes -= ext.totalBytes
                    if ext.totalBytes >= target { fullExtentCount -= 1 }
                    out.append(contentsOf: emitUnits(from: ext))
                } else {
                    if keepIdx != i {
                        extents[keepIdx] = ext
                    }
                    keepIdx += 1
                }
            }
            if keepIdx < extents.count {
                extents.removeSubrange(keepIdx ..< extents.count)
            }
            if extents.isEmpty {
                earliestExpiryDeadline = nil
                fullExtentCount = 0
            }
        }

        return out
    }

    /// Evicts a single oldest (tie-break largest) extent to relieve hard budget pressure.
    public mutating func takeOneOldestExtent() -> [DextWriteBackFlushUnit] {
        guard !extents.isEmpty else { return [] }
        var victimIdx = 0
        for i in 1 ..< extents.count {
            let cur = extents[i]
            let best = extents[victimIdx]
            if cur.lastTouchedAt < best.lastTouchedAt
                || (cur.lastTouchedAt == best.lastTouchedAt && cur.totalBytes > best.totalBytes) {
                victimIdx = i
            }
        }
        let victim = extents.remove(at: victimIdx)
        totalDirtyBytes -= victim.totalBytes
        if victim.totalBytes >= config.flushTargetBytes { fullExtentCount -= 1 }
        if extents.isEmpty {
            earliestExpiryDeadline = nil
            fullExtentCount = 0
        }
        return emitUnits(from: victim)
    }

    /// Drains all staged dirty extents in ascending byte-offset order (e.g. for
    /// `SYNCHRONIZE CACHE`, error fallback, or context switch).
    public mutating func drainAll() -> [DextWriteBackFlushUnit] {
        guard !extents.isEmpty else { return [] }
        var out: [DextWriteBackFlushUnit] = []
        out.reserveCapacity(extents.count)
        for ext in extents {
            out.append(contentsOf: emitUnits(from: ext))
        }
        extents.removeAll(keepingCapacity: true)
        totalDirtyBytes = 0
        fullExtentCount = 0
        earliestExpiryDeadline = nil
        return out
    }

    /// Earliest remaining duration before at least one staged extent becomes idle-due.
    public func timeUntilNextIdleFlush(now: ContinuousClock.Instant) -> Duration? {
        guard !extents.isEmpty else { return nil }
        if let earliest = earliestExpiryDeadline {
            let rem = now.duration(to: earliest)
            if rem > .zero {
                return rem
            }
        }
        var earliest: Duration?
        for ext in extents {
            let remIdle = now.duration(to: ext.lastTouchedAt.advanced(by: config.extentIdleFlushAge))
            let remMax = now.duration(to: ext.firstTouchedAt.advanced(by: config.maxExtentAge))
            let due = min(remIdle, remMax)
            if due <= .zero { return .zero }
            if let cur = earliest {
                if due < cur { earliest = due }
            } else {
                earliest = due
            }
        }
        return earliest
    }
}

/// Coherence-protected sequential read-ahead cache with pipelined multi-window
/// lookahead and in-flight window deduplication for `DextBridge`.
///
/// Expands confirmed sequential read streams (`>= 2` consecutive reads or a
/// multi-task coalesced read) to `windowBytes` (`256 KiB`, clamped to LUN
/// capacity and target `maxTransferBytes`) and pipelines upcoming lookahead
/// windows asynchronously while keeping random reads at `0%` read amplification.
///
/// Write/barrier race safety:
/// - Every write, barrier, `FUA=1` read, or error registers an active mutation
///   via `beginMutation(...)` at admission time and completes it via
///   `endMutation(...)` before `OrderingGate.release`, recording range-scoped
///   (or global) invalidations in a bounded sequence history.
/// - Disjoint writes on unrelated LBAs preserve non-overlapping cached and
///   in-flight lookahead windows, whereas any overlapping write, barrier,
///   epoch/generation transition, or history overflow rejects stale speculative
///   fills fail-closed and immediately wakes in-flight waiters to re-read fresh.
public final class SequentialReadAheadCache: Sendable {
    public enum MutationKind: Sendable, Equatable {
        case byteRange(Range<UInt64>)
        case all
    }

    public struct ReadPlan: Sendable, Equatable {
        public let fetchOffset: UInt64
        public let fetchLength: Int
        public let shouldCacheWindow: Bool
        public let sequentialConfirmed: Bool
        public let recommendedLookaheadDepth: Int
        public let expectedMutationToken: UInt64
        public let epoch: UInt64
        public let inFlightWindowID: UInt64?
        public let isPageFill: Bool

        public init(
            fetchOffset: UInt64,
            fetchLength: Int,
            shouldCacheWindow: Bool,
            sequentialConfirmed: Bool = false,
            recommendedLookaheadDepth: Int = 0,
            expectedMutationToken: UInt64,
            epoch: UInt64,
            inFlightWindowID: UInt64? = nil,
            isPageFill: Bool = false
        ) {
            self.fetchOffset = fetchOffset
            self.fetchLength = fetchLength
            self.shouldCacheWindow = shouldCacheWindow
            self.sequentialConfirmed = sequentialConfirmed
            self.recommendedLookaheadDepth = recommendedLookaheadDepth
            self.expectedMutationToken = expectedMutationToken
            self.epoch = epoch
            self.inFlightWindowID = inFlightWindowID
            self.isPageFill = isPageFill
        }
    }

    public enum ReadAction: Sendable {
        case cacheHit(LookupHit)
        case inFlightHit(InFlightHit)
        case fetch(ReadPlan)
    }

    public enum PumpReadReservation: Sendable {
        case cacheHit(LookupHit)
        case awaitInFlight
        case prePlanned(ReadPlan)
        case deferToTask
    }

    public struct PageFillStats: Sendable, Equatable {
        public let active: Bool
        public let observedSplits: Int
        public let totalFills: UInt64
        public let cachedPageCount: Int
        public let settledUsedPages: UInt64
        public let settledWastedPages: UInt64
    }

    public struct PrefetchTicket: Sendable, Equatable {
        public let windowID: UInt64
        public let offset: UInt64
        public let length: Int
    }

    public struct LookupHit: Sendable {
        public let baseData: Data
        public let sliceOffset: Int
        public let length: Int
        public let triggerLookaheadAfter: UInt64?
        public let recommendedLookaheadDepth: Int

        public var data: Data {
            if sliceOffset == 0 && length == baseData.count {
                return baseData
            }
            let base = baseData.startIndex
            return Data(baseData[(base + sliceOffset) ..< (base + sliceOffset + length)])
        }

        public init(
            data: Data,
            triggerLookaheadAfter: UInt64?,
            recommendedLookaheadDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth
        ) {
            self.baseData = data
            self.sliceOffset = 0
            self.length = data.count
            self.triggerLookaheadAfter = triggerLookaheadAfter
            self.recommendedLookaheadDepth = recommendedLookaheadDepth
        }

        public init(
            baseData: Data,
            sliceOffset: Int,
            length: Int,
            triggerLookaheadAfter: UInt64?,
            recommendedLookaheadDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth
        ) {
            self.baseData = baseData
            self.sliceOffset = sliceOffset
            self.length = length
            self.triggerLookaheadAfter = triggerLookaheadAfter
            self.recommendedLookaheadDepth = recommendedLookaheadDepth
        }
    }

    public struct InFlightHit: Sendable {
        public let baseData: Data
        public let sliceOffset: Int
        public let length: Int
        public let generation: UInt64
        public let triggerLookaheadAfter: UInt64?
        public let recommendedLookaheadDepth: Int

        public var data: Data {
            if sliceOffset == 0 && length == baseData.count {
                return baseData
            }
            let base = baseData.startIndex
            return Data(baseData[(base + sliceOffset) ..< (base + sliceOffset + length)])
        }

        public init(
            data: Data,
            generation: UInt64,
            triggerLookaheadAfter: UInt64?,
            recommendedLookaheadDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth
        ) {
            self.baseData = data
            self.sliceOffset = 0
            self.length = data.count
            self.generation = generation
            self.triggerLookaheadAfter = triggerLookaheadAfter
            self.recommendedLookaheadDepth = recommendedLookaheadDepth
        }

        public init(
            baseData: Data,
            sliceOffset: Int,
            length: Int,
            generation: UInt64,
            triggerLookaheadAfter: UInt64?,
            recommendedLookaheadDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth
        ) {
            self.baseData = baseData
            self.sliceOffset = sliceOffset
            self.length = length
            self.generation = generation
            self.triggerLookaheadAfter = triggerLookaheadAfter
            self.recommendedLookaheadDepth = recommendedLookaheadDepth
        }
    }

    public struct Stats: Sendable, Equatable {
        public let hits: UInt64
        public let misses: UInt64
        public let speculativeFills: UInt64
        public let rejectedStaleFills: UInt64
        public let invalidations: UInt64
        public let cachedWindowCount: Int
        public let cachedBytes: Int
        public let prefetchesIssued: UInt64
        public let inFlightDeduplications: UInt64
    }

    public struct AdaptiveStats: Sendable, Equatable {
        public let settledUsedWindows: UInt64
        public let settledWastedWindows: UInt64
        public let effectiveDepthCap: Int?
        public let degradedInitialWindow: Bool
    }

    private static let maxRetainedRangeMutations = 256
    private static let maxPageWindows = 64                      // 64 x 16 KiB = 1 MiB dedicated Apple Silicon single-page cache
    private static let pageFillConfirmSplits = 2                // auto-enable 16 KiB page fill after >= 2 observed serial 4x4 KiB IOBreaker splits
    private static let initialNormalWindowBytes = 65_536       // 64 KiB initial expansion (halves short-stream read amp)
    private static let initialDegradedWindowBytes = 32_768     // 32 KiB under high waste feedback
    private static let fullRampBurstBytes = 131_072            // >= 128 KiB coalesced burst ramps immediately to full depth
    private static let minUsedSpeculativeFraction: Double = 0.25 // >= 25% of speculative tail must be read to count as used
    private static let hotStreamThresholdBytes = 3 * 1024 * 1024 // >= 3 MiB sustained sequential stream enables BDP boost
    private static let hotStreamHighRttThresholdBytes = 4 * 1024 * 1024
    private static let hotStreamBaseDepth = 8                   // 8 x 256 KiB = 2 MiB pipelined BDP for proven hot streams
    private static let hotStreamHighRttDepth = 12               // 12 x 256 KiB = 3 MiB pipelined BDP when window RTT >= 4 ms
    private static let highRttThresholdNanos: UInt64 = 4_000_000

    fileprivate struct DirectWindowWaiter: Sendable {
        let members: [DextCoalescedMember]
        let startOffset: UInt64
        let totalBytes: Int
        let expectedEpoch: UInt64
        let frontendReceivedNanos: UInt64
        let deadline: ContinuousClock.Instant
        let orderingTicket: UInt64?
        let sink: DirectWaiterSink
    }

    fileprivate enum PumpAttachAction: Sendable {
        case cacheHit(LookupHit)
        case attachInFlight(windowID: UInt64)
        case prePlanned(ReadPlan)
        case deferToTask
    }

    fileprivate enum DirectAttachResult: Sendable {
        case attached
        case cacheHit(LookupHit)
        case retry
    }

    fileprivate struct DirectWindowCompletion: Sendable {
        let stored: Bool
        let windowOffset: UInt64
        let directWaiters: [DirectWindowWaiter]
        let lookaheadHorizon: UInt64?
        let lookaheadDepth: Int
    }

    private struct AbortedWaiters {
        var continuations: [CheckedContinuation<InFlightHit?, Never>] = []
        var direct: [DirectWindowWaiter] = []
    }

    private struct Window: Sendable {
        let offset: UInt64
        let endOffset: UInt64
        let demandBytes: Int
        let data: Data
        var lastAccessTick: UInt64
        var lookaheadTriggered: Bool
        var wasHit: Bool
        var hitBytes: Int
    }

    private struct PageWindow: Sendable {
        let offset: UInt64
        let endOffset: UInt64
        let data: Data
        var lastAccessTick: UInt64
        var hitBytes: Int
    }

    private struct PageFillAdaptiveState: Sendable {
        var observedSplits: Int = 0
        var active: Bool = false
        var windowUsed: UInt64 = 0
        var windowWasted: UInt64 = 0
        var totalUsed: UInt64 = 0
        var totalWasted: UInt64 = 0
        var totalFills: UInt64 = 0
    }

    private struct StreamCursor: Sendable {
        var startOffset: UInt64
        var endOffset: UInt64
        var contiguousBytes: Int
        var sequentialHits: Int
        var streamMisses: Int
        var lastAccessTick: UInt64
    }

    private struct AdaptiveState: Sendable {
        var windowUsed: UInt64 = 0
        var windowWasted: UInt64 = 0
        var totalUsed: UInt64 = 0
        var totalWasted: UInt64 = 0
        var depthCap: Int? = nil
        var degradedInitialWindow: Bool = false
        var lastEvalNanos: UInt64 = 0
        var ewmaWindowRttNanos: UInt64 = 0
        var windowRttSamples: UInt64 = 0
    }

    private struct ActiveMutation: Sendable {
        let id: UInt64
        let kind: MutationKind
    }

    private struct RangeMutationRecord: Sendable {
        let seq: UInt64
        let range: Range<UInt64>
    }

    /// O(1) fixed-capacity circular buffer for recent range mutations, avoiding
    /// O(256) `Array.removeFirst()` shifts on every 4 KiB write invalidation.
    private struct RangeMutationRing: Sendable {
        private static let capacity = SequentialReadAheadCache.maxRetainedRangeMutations // 256 (power of 2)
        private static let mask = capacity - 1
        private var storage: [RangeMutationRecord] = []
        private var head: Int = 0
        private var count: Int = 0

        mutating func removeAll() {
            head = 0
            count = 0
        }

        mutating func append(_ record: RangeMutationRecord) -> UInt64? {
            if storage.isEmpty {
                storage = [RangeMutationRecord](
                    repeating: RangeMutationRecord(seq: 0, range: 0 ..< 0),
                    count: Self.capacity
                )
            }
            if count < Self.capacity {
                let tail = (head &+ count) & Self.mask
                storage[tail] = record
                count += 1
                return nil
            }
            let evictedSeq = storage[head].seq
            storage[head] = record
            head = (head &+ 1) & Self.mask
            return evictedSeq
        }

        func hasOverlap(since token: UInt64, for range: Range<UInt64>) -> Bool {
            guard count > 0 else { return false }
            var idx = (head &+ count &- 1) & Self.mask
            for _ in 0 ..< count {
                let rec = storage[idx]
                if rec.seq <= token { break }
                if rec.range.overlaps(range) { return true }
                idx = (idx &- 1) & Self.mask
            }
            return false
        }
    }

    private struct WindowWaiter: Sendable {
        let waiterID: UInt64
        let reqOffset: UInt64
        let reqLength: Int
        let continuation: CheckedContinuation<InFlightHit?, Never>
    }

    private struct InFlightWindow: Sendable {
        let id: UInt64
        let offset: UInt64
        let endOffset: UInt64
        let demandBytes: Int
        let expectedMutationToken: UInt64
        let epoch: UInt64
        let isPrefetch: Bool
        let isPageFill: Bool
        let createdNanos: UInt64
        var waiters: [WindowWaiter]
        var directWaiters: [DirectWindowWaiter]
    }

    private enum WaiterRegistrationState: Sendable {
        case pending
        case installed(UInt64)
        case cancelled
    }

    private struct State: Sendable {
        var windows: [Window] = []
        var pageWindows: [PageWindow] = []
        var inFlightWindows: [InFlightWindow] = []
        var streams: [StreamCursor] = []
        var activeMutations: [ActiveMutation] = []
        var recentRangeMutations = RangeMutationRing()
        var adaptive = AdaptiveState()
        var pageFill = PageFillAdaptiveState()
        var lastHitWindowIndex: Int = 0
        var lastStreamIndex: Int = 0
        var nextMutationID: UInt64 = 1
        var nextWindowID: UInt64 = 1
        var nextWaiterID: UInt64 = 1
        var mutationSeq: UInt64 = 1
        var globalInvalidateSeq: UInt64 = 0
        var evictedRangeSeqWatermark: UInt64 = 0
        var accessTick: UInt64 = 0
        var epoch: UInt64 = 0
        var generation: UInt64? = nil
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        var speculativeFills: UInt64 = 0
        var rejectedStaleFills: UInt64 = 0
        var invalidations: UInt64 = 0
        var prefetchesIssued: UInt64 = 0
        var inFlightDeduplications: UInt64 = 0
    }

    /// Apple Silicon VM page / APFS B-tree node ceiling (`16 KiB = 4 x 4 KiB`).
    /// Single-page isolated reads (including macOS 27.2 `IOBreaker` serial
    /// `+0K/+4K/+8K/+12K` splits) stay exact (`0%` speculative amplification),
    /// whereas contiguous runs crossing `16 KiB`, page-strided followups, or
    /// multi-page coalesced batches confirm a sequential stream.
    public static let singlePageMaxBytes: Int = 16 * 1024

    public let windowBytes: Int
    public let maxWindows: Int
    public let maxStreams: Int
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init(
        windowBytes: Int = DextWireABI.defaultReadAheadWindowBytes,
        maxWindows: Int = DextWireABI.defaultReadAheadMaxWindows,
        maxStreams: Int = 32
    ) {
        self.windowBytes = max(4096, windowBytes)
        self.maxWindows = max(1, maxWindows)
        self.maxStreams = max(1, maxStreams)
    }

    internal var ewmaWindowRttNanoseconds: UInt64 {
        state.withLock { $0.adaptive.ewmaWindowRttNanos }
    }

    private static func resumeAborted(_ aborted: AbortedWaiters) {
        for cont in aborted.continuations {
            cont.resume(returning: nil)
        }
        if !aborted.direct.isEmpty {
            aborted.direct[0].sink.fallbackBatch(aborted.direct)
        }
    }

    private static func recordHit(
        on window: inout Window,
        offset: UInt64,
        endOffset: UInt64
    ) {
        window.wasHit = true
        let windowLen = Int(min(UInt64(Int.max), window.endOffset &- window.offset))
        let speculativeBytes = max(0, windowLen - window.demandBytes)
        guard speculativeBytes > 0 else { return }
        let specStart = window.offset &+ UInt64(window.demandBytes)
        if endOffset > specStart {
            let clampedStart = max(offset, specStart)
            let clampedEnd = min(endOffset, window.endOffset)
            if clampedEnd > clampedStart {
                let added = Int(min(UInt64(speculativeBytes), clampedEnd &- clampedStart))
                window.hitBytes = min(speculativeBytes, window.hitBytes + added)
            }
        }
    }

    private static func reachedLookaheadMidpoint(
        windowOffset: UInt64,
        windowEndOffset: UInt64,
        readEndOffset: UInt64
    ) -> Bool {
        let windowLen = windowEndOffset &- windowOffset
        guard windowLen > 0 else { return false }
        let progressed = readEndOffset >= windowOffset ? (readEndOffset &- windowOffset) : 0
        return progressed >= (windowLen / 2)
    }

    private static func recordSettledWindow(_ window: Window, in s: inout State) {
        let windowLen = Int(min(UInt64(Int.max), window.endOffset &- window.offset))
        let speculativeBytes = max(0, windowLen - window.demandBytes)
        let effectivelyUsed: Bool
        if speculativeBytes == 0 {
            effectivelyUsed = window.wasHit
        } else {
            effectivelyUsed = window.wasHit &&
                (Double(window.hitBytes) / Double(speculativeBytes)) >= Self.minUsedSpeculativeFraction
        }
        if effectivelyUsed {
            s.adaptive.windowUsed &+= 1
            s.adaptive.totalUsed &+= 1
        } else {
            s.adaptive.windowWasted &+= 1
            s.adaptive.totalWasted &+= 1
        }
        let sampleCount = s.adaptive.windowUsed &+ s.adaptive.windowWasted
        guard sampleCount >= 8 else { return }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let elapsedNanos = nowNanos >= s.adaptive.lastEvalNanos
            ? (nowNanos - s.adaptive.lastEvalNanos)
            : 0
        guard sampleCount >= 16 || elapsedNanos >= 1_000_000_000 else { return }

        let wasteShare = Double(s.adaptive.windowWasted) / Double(sampleCount)
        if wasteShare > 0.25 {
            let current = s.adaptive.depthCap ?? DextWireABI.defaultReadAheadPrefetchDepth
            s.adaptive.depthCap = current <= 1 ? 0 : (current / 2)
            s.adaptive.degradedInitialWindow = true
        } else if wasteShare < 0.05 {
            if let cap = s.adaptive.depthCap {
                let next = cap == 0 ? 1 : min(DextWireABI.defaultReadAheadPrefetchDepth, cap * 2)
                s.adaptive.depthCap = next >= DextWireABI.defaultReadAheadPrefetchDepth ? nil : next
            }
            if s.adaptive.depthCap == nil || (s.adaptive.depthCap ?? 0) >= 2 {
                s.adaptive.degradedInitialWindow = false
            }
        }
        s.adaptive.windowUsed = 0
        s.adaptive.windowWasted = 0
        s.adaptive.lastEvalNanos = nowNanos
    }

    /// Binary search on strictly disjoint, offset-sorted `windows` for the first
    /// index `i` with `windows[i].endOffset > value` (or `windows.count` if none).
    @inline(__always)
    private static func firstWindowEndingAfter(_ value: UInt64, in windows: [Window]) -> Int {
        var lo = 0
        var hi = windows.count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            if windows[mid].endOffset <= value {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// Binary search on strictly disjoint, offset-sorted `pageWindows` for the
    /// first index `i` with `pageWindows[i].endOffset > value`.
    @inline(__always)
    private static func firstPageWindowEndingAfter(_ value: UInt64, in pageWindows: [PageWindow]) -> Int {
        var lo = 0
        var hi = pageWindows.count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            if pageWindows[mid].endOffset <= value {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// Counts recently active confirmed sequential streams so multi-stream hot
    /// readers share `maxWindows` without cross-stream self-eviction thrashing.
    @inline(__always)
    private static func activeSequentialStreamCount(in s: State) -> Int {
        var count = 0
        for cur in s.streams {
            if cur.contiguousBytes >= Self.initialNormalWindowBytes,
               cur.sequentialHits >= 4,
               (s.accessTick &- cur.lastAccessTick) <= 1024 {
                count += 1
            }
        }
        return max(1, count)
    }

    private static func computeRampedLookaheadDepth(
        sequentialHits: Int,
        contiguousBytes: Int,
        streamMisses: Int,
        adaptive: AdaptiveState,
        maxWindows: Int,
        activeStreams: Int = 1
    ) -> Int {
        guard sequentialHits > 0 else { return 0 }
        var ramped: Int
        if sequentialHits <= 2 {
            ramped = 1
        } else if sequentialHits <= 6 {
            ramped = 2
        } else {
            ramped = DextWireABI.defaultReadAheadPrefetchDepth
            // Dynamic BDP scaling for proven hot sequential streams (>= 3 MiB
            // contiguous progress, >= 64 sequential hits, >= 95% hit rate, and
            // healthy unthrottled waste feedback). Cold/short streams (< 3 MiB)
            // stay strictly at the default 4-window depth.
            let totalStreamOps = sequentialHits &+ streamMisses
            let streamHotHitRate = totalStreamOps > 0 && (sequentialHits &* 20 >= totalStreamOps &* 19)
            let globalHealthy = adaptive.depthCap == nil
                && !adaptive.degradedInitialWindow
                && (adaptive.totalWasted == 0
                    || (adaptive.totalUsed &* 20 >= (adaptive.totalUsed &+ adaptive.totalWasted) &* 19))
            if contiguousBytes >= Self.hotStreamThresholdBytes,
               sequentialHits >= 64,
               streamHotHitRate,
               globalHealthy {
                let targetDepth: Int
                if contiguousBytes >= Self.hotStreamHighRttThresholdBytes
                    && adaptive.windowRttSamples >= 4
                    && adaptive.ewmaWindowRttNanos >= Self.highRttThresholdNanos {
                    targetDepth = Self.hotStreamHighRttDepth
                } else {
                    targetDepth = Self.hotStreamBaseDepth
                }
                let cacheCap: Int
                if activeStreams <= 1 {
                    cacheCap = max(DextWireABI.defaultReadAheadPrefetchDepth, maxWindows / 2)
                } else {
                    // Divide `maxWindows` fairly across concurrent hot streams
                    // reserving 1 active window + 1 headroom slot per stream so
                    // 4-stream hot readers (4 * 7 = 28 <= 32) never self-evict
                    // unused prefetched windows and trigger false waste throttling.
                    let perStreamBudget = (maxWindows - activeStreams) / activeStreams - 1
                    let floor = activeStreams <= 4 ? DextWireABI.defaultReadAheadPrefetchDepth : 2
                    cacheCap = max(floor, perStreamBudget)
                }
                ramped = min(targetDepth, cacheCap)
            }
        }
        if let cap = adaptive.depthCap {
            return min(ramped, cap)
        }
        return ramped
    }

    private static func recordMutationEvent(
        _ kind: MutationKind,
        in s: inout State,
        abortedWaiters: inout AbortedWaiters
    ) {
        s.mutationSeq &+= 1
        let seq = s.mutationSeq
        switch kind {
        case .all:
            s.globalInvalidateSeq = seq
            s.evictedRangeSeqWatermark = seq
            s.recentRangeMutations.removeAll()
            s.windows.removeAll(keepingCapacity: true)
            s.pageWindows.removeAll(keepingCapacity: true)
            s.streams.removeAll(keepingCapacity: true)
            s.lastHitWindowIndex = 0
            s.lastStreamIndex = 0
            for inflight in s.inFlightWindows {
                for w in inflight.waiters {
                    abortedWaiters.continuations.append(w.continuation)
                }
                if !inflight.directWaiters.isEmpty {
                    abortedWaiters.direct.append(contentsOf: inflight.directWaiters)
                }
            }
            s.inFlightWindows.removeAll(keepingCapacity: true)

        case .byteRange(let r):
            if let droppedSeq = s.recentRangeMutations.append(RangeMutationRecord(seq: seq, range: r)),
               droppedSeq > s.evictedRangeSeqWatermark {
                s.evictedRangeSeqWatermark = droppedSeq
            }
            if !s.windows.isEmpty {
                let lo = Self.firstWindowEndingAfter(r.lowerBound, in: s.windows)
                var hi = lo
                while hi < s.windows.count && s.windows[hi].offset < r.upperBound {
                    hi += 1
                }
                if lo < hi {
                    for i in lo ..< hi {
                        recordSettledWindow(s.windows[i], in: &s)
                    }
                    s.windows.removeSubrange(lo ..< hi)
                    let removedCount = hi - lo
                    if s.lastHitWindowIndex >= hi {
                        s.lastHitWindowIndex -= removedCount
                    } else if s.lastHitWindowIndex >= lo {
                        s.lastHitWindowIndex = max(0, min(lo, s.windows.count - 1))
                    }
                }
            }
            if !s.pageWindows.isEmpty {
                let lo = Self.firstPageWindowEndingAfter(r.lowerBound, in: s.pageWindows)
                var hi = lo
                while hi < s.pageWindows.count && s.pageWindows[hi].offset < r.upperBound {
                    hi += 1
                }
                if lo < hi {
                    s.pageWindows.removeSubrange(lo ..< hi)
                }
            }
            if !s.inFlightWindows.isEmpty {
                var idx = 0
                while idx < s.inFlightWindows.count {
                    let wRange = s.inFlightWindows[idx].offset ..< s.inFlightWindows[idx].endOffset
                    if wRange.overlaps(r) {
                        let removed = s.inFlightWindows.remove(at: idx)
                        for w in removed.waiters {
                            abortedWaiters.continuations.append(w.continuation)
                        }
                        if !removed.directWaiters.isEmpty {
                            abortedWaiters.direct.append(contentsOf: removed.directWaiters)
                        }
                    } else {
                        idx += 1
                    }
                }
            }
        }
    }

    private static func syncContext(
        _ s: inout State,
        currentGeneration: UInt64?,
        currentEpoch: UInt64,
        abortedWaiters: inout AbortedWaiters
    ) {
        var reset = false
        if s.epoch != currentEpoch {
            s.epoch = currentEpoch
            reset = true
        }
        if let gen = currentGeneration {
            if let prev = s.generation, prev != gen {
                reset = true
            }
            s.generation = gen
        }
        if reset {
            recordMutationEvent(.all, in: &s, abortedWaiters: &abortedWaiters)
        }
    }

    private static func overlapsActiveMutation(_ range: Range<UInt64>, in s: State) -> Bool {
        for m in s.activeMutations {
            switch m.kind {
            case .all:
                return true
            case .byteRange(let r):
                if r.overlaps(range) { return true }
            }
        }
        return false
    }

    private static func hasOverlappingMutation(
        since token: UInt64,
        for range: Range<UInt64>,
        in s: State
    ) -> Bool {
        if s.mutationSeq == token {
            return false
        }
        if s.mutationSeq < token {
            return true
        }
        if s.globalInvalidateSeq > token || s.evictedRangeSeqWatermark > token {
            return true
        }
        return s.recentRangeMutations.hasOverlap(since: token, for: range)
    }

    private static func isRangeCovered(_ range: Range<UInt64>, in s: State) -> UInt64? {
        if !s.windows.isEmpty {
            let idx = Self.firstWindowEndingAfter(range.lowerBound, in: s.windows)
            if idx < s.windows.count {
                let w = s.windows[idx]
                if w.offset <= range.lowerBound && range.upperBound <= w.endOffset {
                    return w.endOffset
                }
            }
        }
        if let inf = s.inFlightWindows.first(where: { $0.offset <= range.lowerBound && range.upperBound <= $0.endOffset }) {
            return inf.endOffset
        }
        return nil
    }

    private static func insertCachedWindow(
        offset: UInt64,
        endOffset: UInt64,
        demandBytes: Int = 0,
        data: Data,
        lookaheadTriggered: Bool,
        wasHit: Bool = false,
        hitBytes: Int = 0,
        maxWindows: Int,
        in s: inout State
    ) {
        var lo = Self.firstWindowEndingAfter(offset, in: s.windows)
        var hi = lo
        while hi < s.windows.count && s.windows[hi].offset < endOffset {
            hi += 1
        }
        if lo < hi {
            for i in lo ..< hi {
                recordSettledWindow(s.windows[i], in: &s)
            }
            s.windows.removeSubrange(lo ..< hi)
        }
        if s.windows.count >= maxWindows {
            // 3-tier sequential-aware eviction (oldest `lastAccessTick` within each tier):
            //   Tier 0: fully consumed past windows (100% speculative bytes hit) or stale
            //           abandoned prefetches untouched for > maxWindows*256 ticks.
            //   Tier 1: partially hit / already-triggered windows.
            //   Tier 2: fresh unread prefetched future windows (evict last so multi-stream
            //           readers never self-evict another stream's upcoming prefetch window
            //           while dead fully-consumed windows still occupy cache slots).
            let stalePrefetchAge = UInt64(max(1, maxWindows)) &* 256
            let currentTick = s.accessTick
            var victim = 0
            var victimTier = 3
            var victimTick = UInt64.max
            for idx in 0 ..< s.windows.count {
                let w = s.windows[idx]
                let wLen = Int(min(UInt64(Int.max), w.endOffset &- w.offset))
                let specBytes = max(0, wLen - w.demandBytes)
                let tier: Int
                if w.wasHit && w.hitBytes >= specBytes {
                    tier = 0
                } else if !w.wasHit && !w.lookaheadTriggered && (currentTick &- w.lastAccessTick) > stalePrefetchAge {
                    tier = 0
                } else if w.wasHit || w.lookaheadTriggered {
                    tier = 1
                } else {
                    tier = 2
                }
                if tier < victimTier || (tier == victimTier && w.lastAccessTick < victimTick) {
                    victim = idx
                    victimTier = tier
                    victimTick = w.lastAccessTick
                }
            }
            let evicted = s.windows.remove(at: victim)
            recordSettledWindow(evicted, in: &s)
            if victim < lo {
                lo -= 1
            }
        }
        s.accessTick &+= 1
        // Avoid redundant 256 KiB deep copy when Data is already 0-based.
        let storedData = data.startIndex == 0 ? data : Data(data)
        let windowLen = Int(min(UInt64(Int.max), endOffset &- offset))
        let clampedDemand = max(0, min(demandBytes, windowLen))
        s.windows.insert(Window(
            offset: offset,
            endOffset: endOffset,
            demandBytes: clampedDemand,
            data: storedData,
            lastAccessTick: s.accessTick,
            lookaheadTriggered: lookaheadTriggered,
            wasHit: wasHit,
            hitBytes: max(0, min(hitBytes, max(0, windowLen - clampedDemand)))
        ), at: lo)
        s.lastHitWindowIndex = lo
        s.speculativeFills &+= 1
    }

    private static func recordSettledPageWindow(_ pw: PageWindow, in s: inout State) {
        if pw.hitBytes >= 4096 {
            s.pageFill.windowUsed &+= 1
            s.pageFill.totalUsed &+= 1
        } else {
            s.pageFill.windowWasted &+= 1
            s.pageFill.totalWasted &+= 1
        }
        let sampleCount = s.pageFill.windowUsed &+ s.pageFill.windowWasted
        guard sampleCount >= 16 else { return }
        let wasteShare = Double(s.pageFill.windowWasted) / Double(sampleCount)
        if wasteShare > 0.25 {
            s.pageFill.active = false
            s.pageFill.observedSplits = 0
        }
        s.pageFill.windowUsed = 0
        s.pageFill.windowWasted = 0
    }

    private static func insertPageWindow(
        offset: UInt64,
        endOffset: UInt64,
        data: Data,
        hitBytes: Int,
        in s: inout State
    ) {
        var lo = Self.firstPageWindowEndingAfter(offset, in: s.pageWindows)
        var hi = lo
        while hi < s.pageWindows.count && s.pageWindows[hi].offset < endOffset {
            hi += 1
        }
        if lo < hi {
            for i in lo ..< hi {
                recordSettledPageWindow(s.pageWindows[i], in: &s)
            }
            s.pageWindows.removeSubrange(lo ..< hi)
        }
        if s.pageWindows.count >= maxPageWindows,
           let victim = s.pageWindows.indices.min(by: { s.pageWindows[$0].lastAccessTick < s.pageWindows[$1].lastAccessTick }) {
            let evicted = s.pageWindows.remove(at: victim)
            recordSettledPageWindow(evicted, in: &s)
            if victim < lo {
                lo -= 1
            }
        }
        s.accessTick &+= 1
        let storedData = data.startIndex == 0 ? data : Data(data)
        s.pageWindows.insert(PageWindow(
            offset: offset,
            endOffset: endOffset,
            data: storedData,
            lastAccessTick: s.accessTick,
            hitBytes: max(0, hitBytes)
        ), at: lo)
        s.pageFill.totalFills &+= 1
    }

    private static func isIOBreakerPageStrideFollowup(
        cursor: StreamCursor,
        offset: UInt64,
        length: Int
    ) -> Bool {
        // APFS file extents on GPT/APFS are 4 KiB-aligned (not necessarily 16 KiB-aligned
        // on disk), so an Apple Silicon 16 KiB VM page stride (+16 KiB) can start at any
        // 4 KiB-aligned disk offset (mod 16384 in {0, 4096, 8192, 12288}).
        length == 4096
            && (offset & 4095) == 0
            && (cursor.startOffset & 4095) == 0
            && cursor.startOffset &+ 16_384 == offset
    }

    @inline(__always)
    private static func findContiguousStreamIndex(endOffsetEquals target: UInt64, in s: State) -> Int? {
        let count = s.streams.count
        guard count > 0 else { return nil }
        let hint = s.lastStreamIndex
        if hint < count && s.streams[hint].endOffset == target {
            return hint
        }
        for idx in 0 ..< count where idx != hint {
            if s.streams[idx].endOffset == target {
                return idx
            }
        }
        return nil
    }

    @discardableResult
    private func advanceStream(
        from startOffset: UInt64,
        to endOffset: UInt64,
        wasCacheHit: Bool,
        incrementSequentialHits: Bool = true,
        in s: inout State
    ) -> (sequentialHits: Int, contiguousBytes: Int, streamMisses: Int) {
        s.accessTick &+= 1
        let tick = s.accessTick
        let segLen = Int(min(UInt64(Int.max / 2), endOffset &- startOffset))
        if let idx = Self.findContiguousStreamIndex(endOffsetEquals: startOffset, in: s) {
            s.lastStreamIndex = idx
            s.streams[idx].startOffset = startOffset
            s.streams[idx].endOffset = endOffset
            s.streams[idx].contiguousBytes = min(Int.max / 2, s.streams[idx].contiguousBytes + segLen)
            if wasCacheHit && incrementSequentialHits {
                s.streams[idx].sequentialHits = min(Int.max / 2, s.streams[idx].sequentialHits + 1)
            } else if !wasCacheHit {
                s.streams[idx].streamMisses = min(Int.max / 2, s.streams[idx].streamMisses + 1)
            }
            // Observe macOS 27.2 Apple Silicon IOBreaker signature: serial 4x4 KiB
            // sub-reads finishing a 16 KiB VM page (+0K -> +4K -> +8K -> +12K) at
            // any 4 KiB-aligned APFS extent offset.
            if !wasCacheHit,
               segLen == 4096,
               s.streams[idx].contiguousBytes == Self.singlePageMaxBytes,
               (endOffset & 4095) == 0,
               !s.pageFill.active {
                s.pageFill.observedSplits += 1
                if s.pageFill.observedSplits >= Self.pageFillConfirmSplits {
                    s.pageFill.active = true
                }
            }
            s.streams[idx].lastAccessTick = tick
            let cur = s.streams[idx]
            return (cur.sequentialHits, cur.contiguousBytes, cur.streamMisses)
        }
        if let idx = s.streams.firstIndex(where: { Self.isIOBreakerPageStrideFollowup(cursor: $0, offset: startOffset, length: segLen) }) {
            s.lastStreamIndex = idx
            s.streams[idx].startOffset = startOffset
            s.streams[idx].endOffset = endOffset
            s.streams[idx].contiguousBytes = min(
                Int.max / 2,
                max(Self.singlePageMaxBytes + segLen, s.streams[idx].contiguousBytes + 16_384)
            )
            if wasCacheHit && incrementSequentialHits {
                s.streams[idx].sequentialHits = min(Int.max / 2, s.streams[idx].sequentialHits + 1)
            } else if !wasCacheHit {
                s.streams[idx].streamMisses = min(Int.max / 2, s.streams[idx].streamMisses + 1)
            }
            s.streams[idx].lastAccessTick = tick
            let cur = s.streams[idx]
            return (cur.sequentialHits, cur.contiguousBytes, cur.streamMisses)
        }
        // For confirmed sequential RAM cache hits (never cold misses or 16 KiB page-fills),
        // fold out-of-order multi-core IOBreaker sub-pages (+4K/+8K/+12K waves or +32K
        // reordered pages within one window span) into their owning stream cursor so
        // lookahead depth never collapses back to 1 across window boundaries.
        if wasCacheHit && incrementSequentialHits {
            let span = UInt64(windowBytes)
            let matchIdx: Int?
            let hint = s.lastStreamIndex
            if hint < s.streams.count {
                let cur = s.streams[hint]
                if cur.contiguousBytes >= Self.singlePageMaxBytes {
                    let lo = cur.endOffset > span ? (cur.endOffset &- span) : 0
                    let (hiSum, hiOvf) = cur.endOffset.addingReportingOverflow(span)
                    let hi = hiOvf ? UInt64.max : hiSum
                    if startOffset >= lo && startOffset <= hi {
                        matchIdx = hint
                    } else {
                        matchIdx = s.streams.firstIndex(where: { c in
                            guard c.contiguousBytes >= Self.singlePageMaxBytes else { return false }
                            let cLo = c.endOffset > span ? (c.endOffset &- span) : 0
                            let (cHiSum, cHiOvf) = c.endOffset.addingReportingOverflow(span)
                            let cHi = cHiOvf ? UInt64.max : cHiSum
                            return startOffset >= cLo && startOffset <= cHi
                        })
                    }
                } else {
                    matchIdx = s.streams.firstIndex(where: { c in
                        guard c.contiguousBytes >= Self.singlePageMaxBytes else { return false }
                        let cLo = c.endOffset > span ? (c.endOffset &- span) : 0
                        let (cHiSum, cHiOvf) = c.endOffset.addingReportingOverflow(span)
                        let cHi = cHiOvf ? UInt64.max : cHiSum
                        return startOffset >= cLo && startOffset <= cHi
                    })
                }
            } else {
                matchIdx = nil
            }
            if let idx = matchIdx {
                s.lastStreamIndex = idx
                if startOffset > s.streams[idx].startOffset {
                    s.streams[idx].startOffset = startOffset
                }
                if endOffset > s.streams[idx].endOffset {
                    s.streams[idx].endOffset = endOffset
                }
                s.streams[idx].contiguousBytes = min(Int.max / 2, s.streams[idx].contiguousBytes + segLen)
                s.streams[idx].sequentialHits = min(Int.max / 2, s.streams[idx].sequentialHits + 1)
                s.streams[idx].lastAccessTick = tick
                let cur = s.streams[idx]
                return (cur.sequentialHits, cur.contiguousBytes, cur.streamMisses)
            }
        }
        let cursor = StreamCursor(
            startOffset: startOffset,
            endOffset: endOffset,
            contiguousBytes: segLen,
            sequentialHits: (wasCacheHit && incrementSequentialHits) ? 1 : 0,
            streamMisses: wasCacheHit ? 0 : 1,
            lastAccessTick: tick
        )
        if s.streams.count >= maxStreams,
           let victim = s.streams.indices.min(by: { s.streams[$0].lastAccessTick < s.streams[$1].lastAccessTick }) {
            s.streams[victim] = cursor
            s.lastStreamIndex = victim
        } else {
            s.streams.append(cursor)
            s.lastStreamIndex = s.streams.count - 1
        }
        return (cursor.sequentialHits, cursor.contiguousBytes, cursor.streamMisses)
    }

    private func lookupLocked(
        offset: UInt64,
        length: Int,
        endOffset: UInt64,
        in s: inout State
    ) -> LookupHit? {
        let winCount = s.windows.count
        if winCount > 0 {
            // Fast path: O(1) MRU window check, then O(log N) binary search on offset-sorted windows.
            let candidateIdx: Int
            let hint = s.lastHitWindowIndex
            if hint < winCount, s.windows[hint].offset <= offset && offset < s.windows[hint].endOffset {
                candidateIdx = hint
            } else {
                candidateIdx = Self.firstWindowEndingAfter(offset, in: s.windows)
            }

            if candidateIdx < winCount && s.windows[candidateIdx].offset <= offset {
                if endOffset <= s.windows[candidateIdx].endOffset {
                    s.lastHitWindowIndex = candidateIdx
                    s.accessTick &+= 1
                    s.windows[candidateIdx].lastAccessTick = s.accessTick
                    Self.recordHit(on: &s.windows[candidateIdx], offset: offset, endOffset: endOffset)
                    s.hits &+= 1
                    let stream = advanceStream(from: offset, to: endOffset, wasCacheHit: true, in: &s)
                    var horizon: UInt64? = nil
                    var recDepth = 0
                    if !s.windows[candidateIdx].lookaheadTriggered &&
                       (s.windows[candidateIdx].demandBytes == 0 ||
                        Self.reachedLookaheadMidpoint(
                            windowOffset: s.windows[candidateIdx].offset,
                            windowEndOffset: s.windows[candidateIdx].endOffset,
                            readEndOffset: endOffset
                        )) {
                        s.windows[candidateIdx].lookaheadTriggered = true
                        horizon = s.windows[candidateIdx].endOffset
                        recDepth = Self.computeRampedLookaheadDepth(
                            sequentialHits: max(1, stream.sequentialHits),
                            contiguousBytes: stream.contiguousBytes,
                            streamMisses: stream.streamMisses,
                            adaptive: s.adaptive,
                            maxWindows: maxWindows,
                            activeStreams: Self.activeSequentialStreamCount(in: s)
                        )
                    }
                    let w = s.windows[candidateIdx]
                    let relStart = Int(offset - w.offset)
                    return LookupHit(
                        baseData: w.data,
                        sliceOffset: relStart,
                        length: length,
                        triggerLookaheadAfter: horizon,
                        recommendedLookaheadDepth: recDepth
                    )
                }

                // Boundary path: O(1) check of strictly adjacent sorted window `candidateIdx + 1`.
                let secondIdx = candidateIdx + 1
                let split = s.windows[candidateIdx].endOffset
                if secondIdx < winCount && s.windows[secondIdx].offset == split && s.windows[secondIdx].endOffset >= endOffset {
                    s.lastHitWindowIndex = secondIdx
                    s.accessTick &+= 1
                    s.windows[candidateIdx].lastAccessTick = s.accessTick
                    s.windows[secondIdx].lastAccessTick = s.accessTick
                    Self.recordHit(on: &s.windows[candidateIdx], offset: offset, endOffset: split)
                    Self.recordHit(on: &s.windows[secondIdx], offset: split, endOffset: endOffset)
                    s.windows[candidateIdx].lookaheadTriggered = true
                    s.hits &+= 1
                    let stream = advanceStream(from: offset, to: endOffset, wasCacheHit: true, in: &s)
                    var horizon: UInt64? = nil
                    var recDepth = 0
                    if !s.windows[secondIdx].lookaheadTriggered &&
                       (s.windows[secondIdx].demandBytes == 0 ||
                        Self.reachedLookaheadMidpoint(
                            windowOffset: s.windows[secondIdx].offset,
                            windowEndOffset: s.windows[secondIdx].endOffset,
                            readEndOffset: endOffset
                        )) {
                        s.windows[secondIdx].lookaheadTriggered = true
                        horizon = s.windows[secondIdx].endOffset
                        recDepth = Self.computeRampedLookaheadDepth(
                            sequentialHits: max(1, stream.sequentialHits),
                            contiguousBytes: stream.contiguousBytes,
                            streamMisses: stream.streamMisses,
                            adaptive: s.adaptive,
                            maxWindows: maxWindows,
                            activeStreams: Self.activeSequentialStreamCount(in: s)
                        )
                    }
                    let w1 = s.windows[candidateIdx]
                    let w2 = s.windows[secondIdx]
                    var combined = Data(capacity: length)
                    let s1 = w1.data.startIndex + Int(offset - w1.offset)
                    combined.append(w1.data[s1 ..< w1.data.endIndex])
                    let rem = Int(endOffset - split)
                    let s2 = w2.data.startIndex
                    combined.append(w2.data[s2 ..< (s2 + rem)])
                    return LookupHit(
                        data: combined,
                        triggerLookaheadAfter: horizon,
                        recommendedLookaheadDepth: recDepth
                    )
                }
            }
        }

        // Single-page IOBreaker cache path (<= 16 KiB, zero lookahead, O(log N) binary search).
        if length <= Self.singlePageMaxBytes && !s.pageWindows.isEmpty {
            let pIdx = Self.firstPageWindowEndingAfter(offset, in: s.pageWindows)
            if pIdx < s.pageWindows.count {
                let pw = s.pageWindows[pIdx]
                if pw.offset <= offset && endOffset <= pw.endOffset {
                    s.accessTick &+= 1
                    s.pageWindows[pIdx].lastAccessTick = s.accessTick
                    s.pageWindows[pIdx].hitBytes += length
                    s.hits &+= 1
                    _ = advanceStream(
                        from: offset,
                        to: endOffset,
                        wasCacheHit: true,
                        incrementSequentialHits: false,
                        in: &s
                    )
                    let relStart = Int(offset - pw.offset)
                    return LookupHit(
                        baseData: pw.data,
                        sliceOffset: relStart,
                        length: length,
                        triggerLookaheadAfter: nil,
                        recommendedLookaheadDepth: 0
                    )
                }
            }
        }

        return nil
    }

    public func lookup(
        offset: UInt64,
        length: Int,
        currentGeneration: UInt64?,
        currentEpoch: UInt64
    ) -> Data? {
        lookupWithHorizon(
            offset: offset,
            length: length,
            currentGeneration: currentGeneration,
            currentEpoch: currentEpoch
        )?.data
    }

    public func lookupWithHorizon(
        offset: UInt64,
        length: Int,
        currentGeneration: UInt64?,
        currentEpoch: UInt64
    ) -> LookupHit? {
        guard length > 0 else { return LookupHit(data: Data(), triggerLookaheadAfter: nil, recommendedLookaheadDepth: 0) }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow else { return nil }
        let reqRange = offset ..< endOffset

        let (hit, aborted): (LookupHit?, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            guard !Self.overlapsActiveMutation(reqRange, in: s) else { return (nil, aborted) }
            return (lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s), aborted)
        }
        Self.resumeAborted(aborted)
        return hit
    }

    /// Resolves a whole batch of read-only non-FUA candidates under ONE unfair
    /// lock acquisition for `pump()`'s zero-allocation inline read-hit pre-pass.
    /// Callers MUST NOT acquire any other locks inside `onHit`/`onMiss`.
    fileprivate func lookupDirectBatchInPump(
        count: Int,
        specAt: (Int) -> (offset: UInt64, length: Int),
        currentGeneration: UInt64,
        currentEpoch: UInt64,
        onHit: (Int, LookupHit) -> Void,
        onMiss: (Int) -> Void
    ) {
        guard count > 0 else { return }
        let aborted: AbortedWaiters = state.withLockUnchecked { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            let hasActiveMutations = !s.activeMutations.isEmpty
            for i in 0 ..< count {
                let spec = specAt(i)
                if spec.length == 0 {
                    onHit(i, LookupHit(data: Data(), triggerLookaheadAfter: nil, recommendedLookaheadDepth: 0))
                    continue
                }
                let (endOffset, overflow) = spec.offset.addingReportingOverflow(UInt64(spec.length))
                if overflow {
                    onMiss(i)
                    continue
                }
                if hasActiveMutations && Self.overlapsActiveMutation(spec.offset ..< endOffset, in: s) {
                    onMiss(i)
                    continue
                }
                if let hit = lookupLocked(offset: spec.offset, length: spec.length, endOffset: endOffset, in: &s) {
                    onHit(i, hit)
                } else {
                    onMiss(i)
                }
            }
            return aborted
        }
        Self.resumeAborted(aborted)
    }

    /// Re-enables lookahead triggering on a cached window ending at `endOffset`
    /// if a previous trigger attempt was skipped purely due to zero temporary
    /// backend prefetch permit headroom.
    internal func clearLookaheadTriggered(endingAt endOffset: UInt64) {
        guard endOffset > 0 else { return }
        state.withLock { s in
            let idx = Self.firstWindowEndingAfter(endOffset &- 1, in: s.windows)
            if idx < s.windows.count && s.windows[idx].endOffset == endOffset {
                s.windows[idx].lookaheadTriggered = false
            }
        }
    }

    public func awaitInFlightSlice(
        offset: UInt64,
        length: Int,
        currentGeneration: UInt64?,
        currentEpoch: UInt64
    ) async -> InFlightHit? {
        guard length > 0 else {
            return InFlightHit(data: Data(), generation: currentGeneration ?? 0, triggerLookaheadAfter: nil, recommendedLookaheadDepth: 0)
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow else { return nil }
        let reqRange = offset ..< endOffset

        let regState = OSAllocatedUnfairLock<WaiterRegistrationState>(initialState: .pending)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<InFlightHit?, Never>) in
                let (immediate, aborted): (InFlightHit??, AbortedWaiters) = state.withLock { s in
                    var aborted = AbortedWaiters()
                    Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
                    guard !Self.overlapsActiveMutation(reqRange, in: s) else {
                        return (.some(nil), aborted)
                    }

                    // 1. Check if the window completed right before we acquired the lock.
                    if let hit = lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s) {
                        return (
                            .some(InFlightHit(
                                baseData: hit.baseData,
                                sliceOffset: hit.sliceOffset,
                                length: hit.length,
                                generation: s.generation ?? currentGeneration ?? 0,
                                triggerLookaheadAfter: hit.triggerLookaheadAfter,
                                recommendedLookaheadDepth: hit.recommendedLookaheadDepth
                            )),
                            aborted
                        )
                    }

                    // 2. Check if an active, coherent in-flight window covers the full requested slice.
                    guard let inflightIdx = s.inFlightWindows.firstIndex(where: {
                        $0.offset <= offset && endOffset <= $0.endOffset
                    }) else {
                        return (.some(nil), aborted)
                    }
                    let inflight = s.inFlightWindows[inflightIdx]
                    let inflightRange = inflight.offset ..< inflight.endOffset
                    if inflight.epoch != s.epoch ||
                       Self.hasOverlappingMutation(since: inflight.expectedMutationToken, for: inflightRange, in: s) ||
                       Self.overlapsActiveMutation(inflightRange, in: s) {
                        return (.some(nil), aborted)
                    }

                    let wid = s.nextWaiterID
                    let installed = regState.withLock { rs -> Bool in
                        if case .cancelled = rs { return false }
                        rs = .installed(wid)
                        return true
                    }
                    guard installed else {
                        return (.some(nil), aborted)
                    }

                    s.nextWaiterID &+= 1
                    s.inFlightDeduplications &+= 1
                    _ = advanceStream(
                        from: offset,
                        to: endOffset,
                        wasCacheHit: true,
                        incrementSequentialHits: !inflight.isPageFill,
                        in: &s
                    )
                    s.inFlightWindows[inflightIdx].waiters.append(WindowWaiter(
                        waiterID: wid,
                        reqOffset: offset,
                        reqLength: length,
                        continuation: cont
                    ))
                    return (nil, aborted)
                }

                Self.resumeAborted(aborted)
                if let resolved = immediate {
                    cont.resume(returning: resolved)
                }
            }
        } onCancel: {
            let widToCancel = regState.withLock { rs -> UInt64? in
                switch rs {
                case .pending:
                    rs = .cancelled
                    return nil
                case .installed(let wid):
                    rs = .cancelled
                    return wid
                case .cancelled:
                    return nil
                }
            }
            guard let wid = widToCancel else { return }
            let removedCont: CheckedContinuation<InFlightHit?, Never>? = self.state.withLock { s in
                for i in s.inFlightWindows.indices {
                    if let wIdx = s.inFlightWindows[i].waiters.firstIndex(where: { $0.waiterID == wid }) {
                        return s.inFlightWindows[i].waiters.remove(at: wIdx).continuation
                    }
                }
                return nil
            }
            removedCont?.resume(returning: nil)
        }
    }

    private func planReadLocked(
        offset: UInt64,
        length: Int,
        endOffset: UInt64,
        overflow: Bool,
        membersCount: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        maxTransferBytes: Int,
        registerInFlight: Bool,
        batchStridePages: Int = 0,
        in s: inout State
    ) -> ReadPlan {
        s.misses &+= 1
        let token = s.mutationSeq

        guard !overflow, length > 0, blockSize > 0 else {
            return ReadPlan(
                fetchOffset: offset,
                fetchLength: length,
                shouldCacheWindow: false,
                sequentialConfirmed: false,
                recommendedLookaheadDepth: 0,
                expectedMutationToken: token,
                epoch: s.epoch
            )
        }

        let contiguousFollowup = Self.findContiguousStreamIndex(endOffsetEquals: offset, in: s).map { s.streams[$0] }
        let crossedSinglePage = contiguousFollowup.map {
            ($0.contiguousBytes &+ length) > Self.singlePageMaxBytes
        } ?? false
        let pageStrideFollowup = s.streams.contains(where: {
            Self.isIOBreakerPageStrideFollowup(cursor: $0, offset: offset, length: length)
        })
        // Confirm sequential stream ONLY after crossing Apple Silicon's 16 KiB
        // single-page ceiling (preventing macOS 27.2 IOBreaker's serial 4 KiB
        // splits of isolated <= 16 KiB files/APFS nodes from triggering read
        // amplification), advancing by the 16 KiB page stride (+0K -> +16K),
        // seeing >= 2 strided/adjacent pages in the same pump batch, or
        // coalescing a multi-page batch (> 16 KiB with >= 2 tasks).
        let sequentialConfirmed = crossedSinglePage
            || pageStrideFollowup
            || batchStridePages >= 2
            || (membersCount >= 2 && length > Self.singlePageMaxBytes)
        let priorHits = contiguousFollowup?.sequentialHits ?? 0
        let streamAfter = advanceStream(from: offset, to: endOffset, wasCacheHit: false, in: &s)

        let cappedWindow = min(windowBytes, max(blockSize, maxTransferBytes))

        // Adaptive 16 KiB Apple Silicon IOBreaker single-page fill: when not a
        // sequential stream, if we have observed >= 2 serial 4x4 KiB page splits
        // on this volume, fetch the exact 16 KiB VM page in one backend iSCSI
        // command so the guaranteed +4K/+8K/+12K follow-ups hit inline RAM cache
        // (0 extra lookahead, 0 speculative bytes beyond the single 16 KiB page).
        if !sequentialConfirmed,
           contiguousFollowup == nil,
           s.pageFill.active,
           length == 4096,
           membersCount == 1,
           (offset & 4095) == 0,
           blockSize <= 4096,
           maxTransferBytes >= Self.singlePageMaxBytes {
            let (pageEnd, pageOverflow) = offset.addingReportingOverflow(UInt64(Self.singlePageMaxBytes))
            if !pageOverflow && pageEnd <= lunByteCapacity {
                let pageRange = offset ..< pageEnd
                let wIdx = Self.firstWindowEndingAfter(offset, in: s.windows)
                let overlapsWindow = wIdx < s.windows.count && s.windows[wIdx].offset < pageEnd
                let pIdx = Self.firstPageWindowEndingAfter(offset, in: s.pageWindows)
                let overlapsPage = pIdx < s.pageWindows.count && s.pageWindows[pIdx].offset < pageEnd
                let blocked = Self.overlapsActiveMutation(pageRange, in: s)
                    || overlapsWindow
                    || overlapsPage
                    || s.inFlightWindows.contains(where: { ($0.offset ..< $0.endOffset).overlaps(pageRange) })
                if !blocked {
                    var registeredID: UInt64? = nil
                    if registerInFlight {
                        let wid = s.nextWindowID
                        s.nextWindowID &+= 1
                        s.inFlightWindows.append(InFlightWindow(
                            id: wid,
                            offset: offset,
                            endOffset: pageEnd,
                            demandBytes: length,
                            expectedMutationToken: token,
                            epoch: s.epoch,
                            isPrefetch: false,
                            isPageFill: true,
                            createdNanos: 0,
                            waiters: [],
                            directWaiters: []
                        ))
                        registeredID = wid
                    }
                    return ReadPlan(
                        fetchOffset: offset,
                        fetchLength: Self.singlePageMaxBytes,
                        shouldCacheWindow: true,
                        sequentialConfirmed: false,
                        recommendedLookaheadDepth: 0,
                        expectedMutationToken: token,
                        epoch: s.epoch,
                        inFlightWindowID: registeredID,
                        isPageFill: true
                    )
                }
            }
        }

        guard sequentialConfirmed,
              length < cappedWindow,
              lunByteCapacity > offset
        else {
            let unexpandedLookaheadDepth: Int
            if sequentialConfirmed && lunByteCapacity > offset && length >= cappedWindow {
                let effectiveHits = max(streamAfter.sequentialHits, 8)
                unexpandedLookaheadDepth = Self.computeRampedLookaheadDepth(
                    sequentialHits: effectiveHits,
                    contiguousBytes: streamAfter.contiguousBytes,
                    streamMisses: streamAfter.streamMisses,
                    adaptive: s.adaptive,
                    maxWindows: maxWindows,
                    activeStreams: Self.activeSequentialStreamCount(in: s)
                )
            } else {
                unexpandedLookaheadDepth = 0
            }
            return ReadPlan(
                fetchOffset: offset,
                fetchLength: length,
                shouldCacheWindow: false,
                sequentialConfirmed: sequentialConfirmed,
                recommendedLookaheadDepth: unexpandedLookaheadDepth,
                expectedMutationToken: token,
                epoch: s.epoch
            )
        }

        // Gradual ramp-up: on initial confirmation (no proven cache hits yet
        // and not an already-large coalesced/strided burst), expand conservatively
        // to 64 KiB (or 32 KiB under high waste feedback) with 0 immediate
        // lookahead prefetches; once the reader crosses the window midpoint,
        // lookahead depth smoothly ramps 1 -> 2 -> 4 (and 8..12 for proven hot streams).
        let isLargeBurst = membersCount >= 8 || length > (Self.singlePageMaxBytes * 2) || batchStridePages >= 8
        let targetWindowBytes: Int
        let recommendedDepth: Int
        if priorHits == 0 && !isLargeBurst {
            let initialCap = s.adaptive.degradedInitialWindow
                ? Self.initialDegradedWindowBytes
                : Self.initialNormalWindowBytes
            targetWindowBytes = min(cappedWindow, max(length, initialCap))
            recommendedDepth = 0
        } else {
            targetWindowBytes = cappedWindow
            let effectiveHits = max(priorHits, (length >= Self.fullRampBurstBytes || batchStridePages >= 8) ? 8 : 1)
            recommendedDepth = Self.computeRampedLookaheadDepth(
                sequentialHits: effectiveHits,
                contiguousBytes: streamAfter.contiguousBytes,
                streamMisses: streamAfter.streamMisses,
                adaptive: s.adaptive,
                maxWindows: maxWindows,
                activeStreams: Self.activeSequentialStreamCount(in: s)
            )
        }

        let maxAvail = lunByteCapacity - offset
        var expanded = Int(min(UInt64(targetWindowBytes), maxAvail))
        // Clamp speculative expansion before any already-cached or in-flight
        // window so concurrent demand reads never fetch overlapping 256 KiB
        // duplicates or evict an existing neighbor window.
        let rawExpEnd = offset &+ UInt64(expanded)
        var earliestOverlapStart: UInt64 = rawExpEnd
        if !s.windows.isEmpty {
            let wIdx = Self.firstWindowEndingAfter(offset, in: s.windows)
            if wIdx < s.windows.count && s.windows[wIdx].offset < rawExpEnd {
                let wOff = s.windows[wIdx].offset
                earliestOverlapStart = wOff <= offset ? offset : wOff
            }
        }
        if earliestOverlapStart > offset {
            for inf in s.inFlightWindows where inf.endOffset > offset && inf.offset < earliestOverlapStart {
                if inf.offset <= offset {
                    earliestOverlapStart = offset
                    break
                }
                if inf.offset < earliestOverlapStart {
                    earliestOverlapStart = inf.offset
                }
            }
        }
        if earliestOverlapStart < rawExpEnd {
            expanded = Int(earliestOverlapStart &- offset)
        }
        expanded = (expanded / blockSize) * blockSize
        guard expanded > length else {
            return ReadPlan(
                fetchOffset: offset,
                fetchLength: length,
                shouldCacheWindow: false,
                sequentialConfirmed: sequentialConfirmed,
                recommendedLookaheadDepth: recommendedDepth,
                expectedMutationToken: token,
                epoch: s.epoch
            )
        }

        let (expEnd, expOverflow) = offset.addingReportingOverflow(UInt64(expanded))
        let expRange = offset ..< expEnd
        guard !expOverflow, !Self.overlapsActiveMutation(expRange, in: s) else {
            return ReadPlan(
                fetchOffset: offset,
                fetchLength: length,
                shouldCacheWindow: false,
                sequentialConfirmed: false,
                recommendedLookaheadDepth: 0,
                expectedMutationToken: token,
                epoch: s.epoch
            )
        }

        var registeredID: UInt64? = nil
        if registerInFlight && !s.inFlightWindows.contains(where: { ($0.offset ..< $0.endOffset).overlaps(expRange) }) {
            let wid = s.nextWindowID
            s.nextWindowID &+= 1
            s.inFlightWindows.append(InFlightWindow(
                id: wid,
                offset: offset,
                endOffset: expEnd,
                demandBytes: length,
                expectedMutationToken: token,
                epoch: s.epoch,
                isPrefetch: false,
                isPageFill: false,
                createdNanos: DispatchTime.now().uptimeNanoseconds,
                waiters: [],
                directWaiters: []
            ))
            registeredID = wid
        }

        return ReadPlan(
            fetchOffset: offset,
            fetchLength: expanded,
            shouldCacheWindow: true,
            sequentialConfirmed: true,
            recommendedLookaheadDepth: recommendedDepth,
            expectedMutationToken: token,
            epoch: s.epoch,
            inFlightWindowID: registeredID
        )
    }

    public func planRead(
        offset: UInt64,
        length: Int,
        membersCount: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        currentGeneration: UInt64?,
        currentEpoch: UInt64,
        maxTransferBytes: Int = Int.max,
        registerInFlight: Bool = false
    ) -> ReadPlan {
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(max(0, length)))
        let (plan, aborted): (ReadPlan, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            let p = planReadLocked(
                offset: offset,
                length: length,
                endOffset: endOffset,
                overflow: overflow,
                membersCount: membersCount,
                blockSize: blockSize,
                lunByteCapacity: lunByteCapacity,
                maxTransferBytes: maxTransferBytes,
                registerInFlight: registerInFlight,
                in: &s
            )
            return (p, aborted)
        }
        Self.resumeAborted(aborted)
        return plan
    }

    /// Synchronous single-lock lookup / in-flight check / window reservation used
    /// inside `DextBridge.pump()` in ascending offset order so sibling strided
    /// 4 KiB IOBreaker tasks within the same batch deduplicate onto the first
    /// task's registered window before any TaskGroup workers are spawned.
    public func tryReserveReadInPump(
        offset: UInt64,
        length: Int,
        membersCount: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        currentGeneration: UInt64?,
        currentEpoch: UInt64,
        maxTransferBytes: Int,
        batchStridePages: Int
    ) -> PumpReadReservation {
        switch tryAttachOrReserveInPump(
            offset: offset,
            length: length,
            membersCount: membersCount,
            blockSize: blockSize,
            lunByteCapacity: lunByteCapacity,
            currentGeneration: currentGeneration,
            currentEpoch: currentEpoch,
            maxTransferBytes: maxTransferBytes,
            batchStridePages: batchStridePages
        ) {
        case .cacheHit(let hit):
            return .cacheHit(hit)
        case .attachInFlight:
            return .awaitInFlight
        case .prePlanned(let plan):
            return .prePlanned(plan)
        case .deferToTask:
            return .deferToTask
        }
    }

    fileprivate func tryAttachOrReserveInPump(
        offset: UInt64,
        length: Int,
        membersCount: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        currentGeneration: UInt64?,
        currentEpoch: UInt64,
        maxTransferBytes: Int,
        batchStridePages: Int
    ) -> PumpAttachAction {
        guard length > 0 else {
            return .cacheHit(LookupHit(data: Data(), triggerLookaheadAfter: nil, recommendedLookaheadDepth: 0))
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow else { return .deferToTask }
        let reqRange = offset ..< endOffset

        let (res, aborted): (PumpAttachAction, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            guard !Self.overlapsActiveMutation(reqRange, in: s) else {
                return (.deferToTask, aborted)
            }
            if let hit = lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s) {
                return (.cacheHit(hit), aborted)
            }
            if let inf = s.inFlightWindows.first(where: { $0.offset <= offset && endOffset <= $0.endOffset }) {
                let infRange = inf.offset ..< inf.endOffset
                if inf.epoch == s.epoch,
                   !Self.hasOverlappingMutation(since: inf.expectedMutationToken, for: infRange, in: s),
                   !Self.overlapsActiveMutation(infRange, in: s) {
                    return (.attachInFlight(windowID: inf.id), aborted)
                }
            }
            let plan = planReadLocked(
                offset: offset,
                length: length,
                endOffset: endOffset,
                overflow: false,
                membersCount: membersCount,
                blockSize: blockSize,
                lunByteCapacity: lunByteCapacity,
                maxTransferBytes: maxTransferBytes,
                registerInFlight: true,
                batchStridePages: batchStridePages,
                in: &s
            )
            return (.prePlanned(plan), aborted)
        }
        Self.resumeAborted(aborted)
        return res
    }

    /// Attaches a zero-Task direct waiter onto an active in-flight window after
    /// `pump()` has already reserved its non-conflicting `OrderingGate` ticket.
    /// Never nests `OrderingGate` inside `SequentialReadAheadCache.state`.
    fileprivate func attachDirectWaiter(
        windowID: UInt64,
        waiter: DirectWindowWaiter,
        currentGeneration: UInt64?,
        currentEpoch: UInt64
    ) -> DirectAttachResult {
        let offset = waiter.startOffset
        let length = waiter.totalBytes
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow, length > 0 else { return .retry }
        let reqRange = offset ..< endOffset

        let (result, aborted): (DirectAttachResult, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            guard !Self.overlapsActiveMutation(reqRange, in: s) else {
                return (.retry, aborted)
            }
            if let hit = lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s) {
                return (.cacheHit(hit), aborted)
            }
            guard let infIdx = s.inFlightWindows.firstIndex(where: {
                $0.id == windowID && $0.offset <= offset && endOffset <= $0.endOffset
            }) else {
                return (.retry, aborted)
            }
            let inf = s.inFlightWindows[infIdx]
            let infRange = inf.offset ..< inf.endOffset
            guard inf.epoch == s.epoch,
                  !Self.hasOverlappingMutation(since: inf.expectedMutationToken, for: infRange, in: s),
                  !Self.overlapsActiveMutation(infRange, in: s) else {
                return (.retry, aborted)
            }
            s.inFlightDeduplications &+= 1
            _ = advanceStream(
                from: offset,
                to: endOffset,
                wasCacheHit: true,
                incrementSequentialHits: !inf.isPageFill,
                in: &s
            )
            s.inFlightWindows[infIdx].directWaiters.append(waiter)
            return (.attached, aborted)
        }
        Self.resumeAborted(aborted)
        return result
    }

    /// Atomic lookup -> awaitInFlight -> planRead under a single lock acquisition,
    /// eliminating the TOCTOU window where concurrent sibling tasks could slip
    /// between `awaitInFlightSlice` and `planRead` and issue duplicate 4 KiB
    /// backend reads for an already in-flight window.
    public func acquireReadAction(
        offset: UInt64,
        length: Int,
        membersCount: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        currentGeneration: UInt64?,
        currentEpoch: UInt64,
        maxTransferBytes: Int = Int.max
    ) async -> ReadAction {
        guard length > 0 else {
            return .cacheHit(LookupHit(data: Data(), triggerLookaheadAfter: nil, recommendedLookaheadDepth: 0))
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow else {
            return .fetch(ReadPlan(
                fetchOffset: offset,
                fetchLength: length,
                shouldCacheWindow: false,
                expectedMutationToken: 0,
                epoch: currentEpoch
            ))
        }
        let reqRange = offset ..< endOffset

        for attempt in 0..<2 {
            // Zero-allocation synchronous fast path for hits, active-mutation
            // bypasses, and misses with no covering in-flight window.
            let (fastAction, fastAborted): (ReadAction?, AbortedWaiters) = state.withLock { s in
                var aborted = AbortedWaiters()
                Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)

                if Self.overlapsActiveMutation(reqRange, in: s) {
                    let exact = ReadPlan(
                        fetchOffset: offset,
                        fetchLength: length,
                        shouldCacheWindow: false,
                        sequentialConfirmed: false,
                        recommendedLookaheadDepth: 0,
                        expectedMutationToken: s.mutationSeq,
                        epoch: s.epoch
                    )
                    return (.fetch(exact), aborted)
                }

                if let hit = lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s) {
                    return (.cacheHit(hit), aborted)
                }

                if attempt == 0,
                   let inflight = s.inFlightWindows.first(where: { $0.offset <= offset && endOffset <= $0.endOffset }) {
                    let inflightRange = inflight.offset ..< inflight.endOffset
                    if inflight.epoch == s.epoch,
                       !Self.hasOverlappingMutation(since: inflight.expectedMutationToken, for: inflightRange, in: s),
                       !Self.overlapsActiveMutation(inflightRange, in: s) {
                        return (nil, aborted)
                    }
                }

                let plan = planReadLocked(
                    offset: offset,
                    length: length,
                    endOffset: endOffset,
                    overflow: false,
                    membersCount: membersCount,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity,
                    maxTransferBytes: maxTransferBytes,
                    registerInFlight: true,
                    in: &s
                )
                return (.fetch(plan), aborted)
            }
            Self.resumeAborted(fastAborted)
            if let fastAction {
                return fastAction
            }

            let regState = OSAllocatedUnfairLock<WaiterRegistrationState>(initialState: .pending)
            let immediateOutcome = OSAllocatedUnfairLock<ReadAction?>(initialState: nil)

            let waitedHit: InFlightHit? = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<InFlightHit?, Never>) in
                    let (shouldResumeImmediately, aborted): (Bool, AbortedWaiters) = state.withLock { s in
                        var aborted = AbortedWaiters()
                        Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)

                        if Self.overlapsActiveMutation(reqRange, in: s) {
                            let exact = ReadPlan(
                                fetchOffset: offset,
                                fetchLength: length,
                                shouldCacheWindow: false,
                                sequentialConfirmed: false,
                                recommendedLookaheadDepth: 0,
                                expectedMutationToken: s.mutationSeq,
                                epoch: s.epoch
                            )
                            immediateOutcome.withLock { $0 = .fetch(exact) }
                            return (true, aborted)
                        }

                        if let hit = lookupLocked(offset: offset, length: length, endOffset: endOffset, in: &s) {
                            immediateOutcome.withLock { $0 = .cacheHit(hit) }
                            return (true, aborted)
                        }

                        if attempt == 0,
                           let inflightIdx = s.inFlightWindows.firstIndex(where: {
                               $0.offset <= offset && endOffset <= $0.endOffset
                           }) {
                            let inflight = s.inFlightWindows[inflightIdx]
                            let inflightRange = inflight.offset ..< inflight.endOffset
                            if inflight.epoch == s.epoch,
                               !Self.hasOverlappingMutation(since: inflight.expectedMutationToken, for: inflightRange, in: s),
                               !Self.overlapsActiveMutation(inflightRange, in: s) {
                                let wid = s.nextWaiterID
                                let installed = regState.withLock { rs -> Bool in
                                    if case .cancelled = rs { return false }
                                    rs = .installed(wid)
                                    return true
                                }
                                if installed {
                                    s.nextWaiterID &+= 1
                                    s.inFlightDeduplications &+= 1
                                    _ = advanceStream(
                                        from: offset,
                                        to: endOffset,
                                        wasCacheHit: true,
                                        incrementSequentialHits: !inflight.isPageFill,
                                        in: &s
                                    )
                                    s.inFlightWindows[inflightIdx].waiters.append(WindowWaiter(
                                        waiterID: wid,
                                        reqOffset: offset,
                                        reqLength: length,
                                        continuation: cont
                                    ))
                                    return (false, aborted)
                                }
                                let exact = ReadPlan(
                                    fetchOffset: offset,
                                    fetchLength: length,
                                    shouldCacheWindow: false,
                                    expectedMutationToken: s.mutationSeq,
                                    epoch: s.epoch
                                )
                                immediateOutcome.withLock { $0 = .fetch(exact) }
                                return (true, aborted)
                            }
                        }

                        let plan = planReadLocked(
                            offset: offset,
                            length: length,
                            endOffset: endOffset,
                            overflow: false,
                            membersCount: membersCount,
                            blockSize: blockSize,
                            lunByteCapacity: lunByteCapacity,
                            maxTransferBytes: maxTransferBytes,
                            registerInFlight: true,
                            in: &s
                        )
                        immediateOutcome.withLock { $0 = .fetch(plan) }
                        return (true, aborted)
                    }

                    Self.resumeAborted(aborted)
                    if shouldResumeImmediately {
                        cont.resume(returning: nil)
                    }
                }
            } onCancel: {
                let widToCancel = regState.withLock { rs -> UInt64? in
                    switch rs {
                    case .pending:
                        rs = .cancelled
                        return nil
                    case .installed(let wid):
                        rs = .cancelled
                        return wid
                    case .cancelled:
                        return nil
                    }
                }
                guard let wid = widToCancel else { return }
                let removedCont: CheckedContinuation<InFlightHit?, Never>? = self.state.withLock { s in
                    for i in s.inFlightWindows.indices {
                        if let wIdx = s.inFlightWindows[i].waiters.firstIndex(where: { $0.waiterID == wid }) {
                            return s.inFlightWindows[i].waiters.remove(at: wIdx).continuation
                        }
                    }
                    return nil
                }
                removedCont?.resume(returning: nil)
            }

            if let immediate = immediateOutcome.withLock({ $0 }) {
                return immediate
            }
            if let hit = waitedHit {
                return .inFlightHit(hit)
            }
            if Task.isCancelled {
                break
            }
        }

        return .fetch(ReadPlan(
            fetchOffset: offset,
            fetchLength: length,
            shouldCacheWindow: false,
            expectedMutationToken: 0,
            epoch: currentEpoch
        ))
    }

    public func planLookaheadPrefetches(
        afterOffset: UInt64,
        depth: Int,
        blockSize: Int,
        lunByteCapacity: UInt64,
        maxTransferBytes: Int,
        currentGeneration: UInt64?,
        currentEpoch: UInt64
    ) -> [PrefetchTicket] {
        let baseDepth = min(depth, max(0, maxWindows - 1))
        guard baseDepth > 0, blockSize > 0, lunByteCapacity > afterOffset else {
            return []
        }
        let stepWindow = (min(windowBytes, max(blockSize, maxTransferBytes)) / blockSize) * blockSize
        guard stepWindow >= blockSize else { return [] }

        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let (tickets, aborted): ([PrefetchTicket], AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            Self.syncContext(&s, currentGeneration: currentGeneration, currentEpoch: currentEpoch, abortedWaiters: &aborted)
            let effectiveDepth: Int
            if let cap = s.adaptive.depthCap {
                effectiveDepth = min(baseDepth, cap)
            } else {
                effectiveDepth = baseDepth
            }
            guard effectiveDepth > 0 else { return ([], aborted) }
            let globalMaxPrefetches = max(effectiveDepth, min(16, max(1, maxWindows / 2)))
            var globalActivePrefetches = s.inFlightWindows.reduce(0) { $0 + ($1.isPrefetch ? 1 : 0) }
            guard globalActivePrefetches < globalMaxPrefetches else { return ([], aborted) }

            var planned: [PrefetchTicket] = []
            var cursor = afterOffset
            let (horizonCap, horizonOvf) = afterOffset.addingReportingOverflow(
                UInt64(effectiveDepth) &* UInt64(stepWindow)
            )
            let maxCursor = horizonOvf ? lunByteCapacity : min(lunByteCapacity, horizonCap)
            var streamActivePrefetches = s.inFlightWindows.reduce(0) { count, w in
                guard w.isPrefetch else { return count }
                return (w.endOffset > afterOffset && w.offset < maxCursor) ? (count + 1) : count
            }
            guard streamActivePrefetches < effectiveDepth else { return ([], aborted) }
            var scanSteps = 0
            while cursor < maxCursor && streamActivePrefetches < effectiveDepth && globalActivePrefetches < globalMaxPrefetches && scanSteps < effectiveDepth * 3 {
                scanSteps += 1
                let maxAvail = lunByteCapacity - cursor
                var winLen = Int(min(UInt64(stepWindow), maxAvail))
                winLen = (winLen / blockSize) * blockSize
                guard winLen > 0 else { break }
                let (winEnd, overflow) = cursor.addingReportingOverflow(UInt64(winLen))
                guard !overflow else { break }
                let winRange = cursor ..< winEnd
                guard !Self.overlapsActiveMutation(winRange, in: s) else { break }

                if !s.windows.isEmpty {
                    let wIdx = Self.firstWindowEndingAfter(cursor, in: s.windows)
                    if wIdx < s.windows.count && s.windows[wIdx].offset < winEnd {
                        cursor = max(winEnd, s.windows[wIdx].endOffset)
                        continue
                    }
                }
                if let overlapping = s.inFlightWindows.first(where: { ($0.offset ..< $0.endOffset).overlaps(winRange) }) {
                    cursor = max(winEnd, overlapping.endOffset)
                    continue
                }

                let wid = s.nextWindowID
                s.nextWindowID &+= 1
                s.prefetchesIssued &+= 1
                streamActivePrefetches += 1
                globalActivePrefetches += 1
                s.inFlightWindows.append(InFlightWindow(
                    id: wid,
                    offset: cursor,
                    endOffset: winEnd,
                    demandBytes: 0,
                    expectedMutationToken: s.mutationSeq,
                    epoch: s.epoch,
                    isPrefetch: true,
                    isPageFill: false,
                    createdNanos: nowNanos,
                    waiters: [],
                    directWaiters: []
                ))
                planned.append(PrefetchTicket(windowID: wid, offset: cursor, length: winLen))
                cursor = winEnd
            }
            return (planned, aborted)
        }
        Self.resumeAborted(aborted)
        return tickets
    }

    @discardableResult
    public func completeInFlightWindow(
        id: UInt64,
        data: Data,
        generation: UInt64,
        markLookaheadTriggered: Bool = false
    ) -> Bool {
        let storedData = data.startIndex == 0 ? data : Data(data)
        let completion = completeInFlightWindowReturningDirect(
            id: id,
            storedData: storedData,
            generation: generation,
            markLookaheadTriggered: markLookaheadTriggered
        )
        if !completion.directWaiters.isEmpty {
            completion.directWaiters[0].sink.completeBatch(
                completion.directWaiters,
                windowOffset: completion.windowOffset,
                payload: storedData,
                generation: generation,
                lookaheadHorizon: completion.lookaheadHorizon,
                lookaheadDepth: completion.lookaheadDepth
            )
        }
        return completion.stored
    }

    fileprivate func completeInFlightWindowReturningDirect(
        id: UInt64,
        storedData: Data,
        generation: UInt64,
        markLookaheadTriggered: Bool = false
    ) -> DirectWindowCompletion {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let (completion, aborted, resolvedWaiters): (
            DirectWindowCompletion,
            AbortedWaiters,
            [(CheckedContinuation<InFlightHit?, Never>, InFlightHit?)]
        ) = state.withLock { s in
            var aborted = AbortedWaiters()
            var resolvedWaiters: [(CheckedContinuation<InFlightHit?, Never>, InFlightHit?)] = []

            guard let idx = s.inFlightWindows.firstIndex(where: { $0.id == id }) else {
                s.rejectedStaleFills &+= 1
                return (
                    DirectWindowCompletion(stored: false, windowOffset: 0, directWaiters: [], lookaheadHorizon: nil, lookaheadDepth: 0),
                    aborted,
                    resolvedWaiters
                )
            }
            let inflight = s.inFlightWindows.remove(at: idx)
            let expectedBytes = Int(inflight.endOffset - inflight.offset)
            let range = inflight.offset ..< inflight.endOffset

            func rejectInFlight() -> (DirectWindowCompletion, AbortedWaiters, [(CheckedContinuation<InFlightHit?, Never>, InFlightHit?)]) {
                s.rejectedStaleFills &+= 1
                for w in inflight.waiters { resolvedWaiters.append((w.continuation, nil)) }
                if !inflight.directWaiters.isEmpty {
                    aborted.direct.append(contentsOf: inflight.directWaiters)
                }
                return (
                    DirectWindowCompletion(stored: false, windowOffset: inflight.offset, directWaiters: [], lookaheadHorizon: nil, lookaheadDepth: 0),
                    aborted,
                    resolvedWaiters
                )
            }

            if storedData.count != expectedBytes || s.epoch != inflight.epoch {
                return rejectInFlight()
            }
            if let existingGen = s.generation, existingGen != generation {
                s.generation = generation
                Self.recordMutationEvent(.all, in: &s, abortedWaiters: &aborted)
                return rejectInFlight()
            }
            if Self.hasOverlappingMutation(since: inflight.expectedMutationToken, for: range, in: s) ||
               Self.overlapsActiveMutation(range, in: s) {
                return rejectInFlight()
            }

            s.generation = generation
            if !inflight.isPageFill && inflight.createdNanos > 0 && expectedBytes >= Self.initialNormalWindowBytes {
                let sampleRtt = nowNanos >= inflight.createdNanos ? (nowNanos &- inflight.createdNanos) : 0
                if s.adaptive.windowRttSamples == 0 {
                    s.adaptive.ewmaWindowRttNanos = sampleRtt
                } else {
                    s.adaptive.ewmaWindowRttNanos = (s.adaptive.ewmaWindowRttNanos &* 7 &+ sampleRtt) / 8
                }
                s.adaptive.windowRttSamples &+= 1
            }

            if inflight.isPageFill {
                var waiterHitBytes = 0
                for waiter in inflight.waiters {
                    s.hits &+= 1
                    waiterHitBytes += waiter.reqLength
                    let relStart = Int(waiter.reqOffset - inflight.offset)
                    resolvedWaiters.append((
                        waiter.continuation,
                        InFlightHit(
                            baseData: storedData,
                            sliceOffset: relStart,
                            length: waiter.reqLength,
                            generation: generation,
                            triggerLookaheadAfter: nil,
                            recommendedLookaheadDepth: 0
                        )
                    ))
                }
                for dw in inflight.directWaiters {
                    s.hits &+= 1
                    waiterHitBytes += dw.totalBytes
                }
                Self.insertPageWindow(
                    offset: inflight.offset,
                    endOffset: inflight.endOffset,
                    data: storedData,
                    hitBytes: waiterHitBytes,
                    in: &s
                )
                return (
                    DirectWindowCompletion(
                        stored: true,
                        windowOffset: inflight.offset,
                        directWaiters: inflight.directWaiters,
                        lookaheadHorizon: nil,
                        lookaheadDepth: 0
                    ),
                    aborted,
                    resolvedWaiters
                )
            }

            var lookaheadTriggered = markLookaheadTriggered
            let hadWaiters = !inflight.waiters.isEmpty || !inflight.directWaiters.isEmpty
            let speculativeBytes = max(0, expectedBytes - inflight.demandBytes)
            let specStart = inflight.offset &+ UInt64(inflight.demandBytes)
            var waiterHitBytes = 0
            let matchedStream = s.streams.first(where: {
                $0.endOffset >= inflight.offset && $0.endOffset <= inflight.endOffset
            })
            let streamHits = matchedStream?.sequentialHits ?? (inflight.waiters.count + inflight.directWaiters.count)
            let streamContiguous = matchedStream?.contiguousBytes ?? 0
            let streamMisses = matchedStream?.streamMisses ?? 0

            let triggerWaiterIdx: Int? = lookaheadTriggered ? nil : inflight.waiters.firstIndex { w in
                if inflight.demandBytes == 0 {
                    return true
                }
                let wEnd = w.reqOffset &+ UInt64(w.reqLength)
                return Self.reachedLookaheadMidpoint(
                    windowOffset: inflight.offset,
                    windowEndOffset: inflight.endOffset,
                    readEndOffset: wEnd
                )
            }
            for (wIdx, waiter) in inflight.waiters.enumerated() {
                s.hits &+= 1
                let wEnd = waiter.reqOffset &+ UInt64(waiter.reqLength)
                if speculativeBytes > 0 && wEnd > specStart {
                    let clampedStart = max(waiter.reqOffset, specStart)
                    let clampedEnd = min(wEnd, inflight.endOffset)
                    if clampedEnd > clampedStart {
                        let added = Int(min(UInt64(speculativeBytes), clampedEnd &- clampedStart))
                        waiterHitBytes = min(speculativeBytes, waiterHitBytes + added)
                    }
                }
                let relStart = Int(waiter.reqOffset - inflight.offset)
                var horizon: UInt64? = nil
                var recDepth = 0
                if triggerWaiterIdx == wIdx && !lookaheadTriggered {
                    lookaheadTriggered = true
                    horizon = inflight.endOffset
                    recDepth = Self.computeRampedLookaheadDepth(
                        sequentialHits: max(1, streamHits),
                        contiguousBytes: streamContiguous,
                        streamMisses: streamMisses,
                        adaptive: s.adaptive,
                        maxWindows: maxWindows,
                        activeStreams: Self.activeSequentialStreamCount(in: s)
                    )
                }
                resolvedWaiters.append((
                    waiter.continuation,
                    InFlightHit(
                        baseData: storedData,
                        sliceOffset: relStart,
                        length: waiter.reqLength,
                        generation: generation,
                        triggerLookaheadAfter: horizon,
                        recommendedLookaheadDepth: recDepth
                    )
                ))
            }

            var directHorizon: UInt64? = nil
            var directRecDepth = 0
            for dw in inflight.directWaiters {
                s.hits &+= 1
                let wEnd = dw.startOffset &+ UInt64(dw.totalBytes)
                if speculativeBytes > 0 && wEnd > specStart {
                    let clampedStart = max(dw.startOffset, specStart)
                    let clampedEnd = min(wEnd, inflight.endOffset)
                    if clampedEnd > clampedStart {
                        let added = Int(min(UInt64(speculativeBytes), clampedEnd &- clampedStart))
                        waiterHitBytes = min(speculativeBytes, waiterHitBytes + added)
                    }
                }
                if !lookaheadTriggered &&
                   (inflight.demandBytes == 0 ||
                    Self.reachedLookaheadMidpoint(
                        windowOffset: inflight.offset,
                        windowEndOffset: inflight.endOffset,
                        readEndOffset: wEnd
                    )) {
                    lookaheadTriggered = true
                    directHorizon = inflight.endOffset
                    directRecDepth = Self.computeRampedLookaheadDepth(
                        sequentialHits: max(1, streamHits),
                        contiguousBytes: streamContiguous,
                        streamMisses: streamMisses,
                        adaptive: s.adaptive,
                        maxWindows: maxWindows,
                        activeStreams: Self.activeSequentialStreamCount(in: s)
                    )
                }
            }

            Self.insertCachedWindow(
                offset: inflight.offset,
                endOffset: inflight.endOffset,
                demandBytes: inflight.demandBytes,
                data: storedData,
                lookaheadTriggered: lookaheadTriggered,
                wasHit: hadWaiters,
                hitBytes: waiterHitBytes,
                maxWindows: maxWindows,
                in: &s
            )
            return (
                DirectWindowCompletion(
                    stored: true,
                    windowOffset: inflight.offset,
                    directWaiters: inflight.directWaiters,
                    lookaheadHorizon: directHorizon,
                    lookaheadDepth: directRecDepth
                ),
                aborted,
                resolvedWaiters
            )
        }

        Self.resumeAborted(aborted)
        for (cont, val) in resolvedWaiters { cont.resume(returning: val) }
        return completion
    }

    public func abortInFlightWindow(id: UInt64) {
        let aborted: AbortedWaiters = state.withLock { s in
            guard let idx = s.inFlightWindows.firstIndex(where: { $0.id == id }) else {
                return AbortedWaiters()
            }
            let removed = s.inFlightWindows.remove(at: idx)
            return AbortedWaiters(
                continuations: removed.waiters.map(\.continuation),
                direct: removed.directWaiters
            )
        }
        Self.resumeAborted(aborted)
    }

    @discardableResult
    public func store(
        offset: UInt64,
        data: Data,
        expectedMutationToken: UInt64,
        generation: UInt64,
        epoch: UInt64,
        markLookaheadTriggered: Bool = false,
        demandBytes: Int = 0,
        isPageFill: Bool = false
    ) -> Bool {
        guard !data.isEmpty else { return false }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(data.count))
        guard !overflow else { return false }
        let range = offset ..< endOffset

        let (stored, aborted): (Bool, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            if s.epoch != epoch || Self.hasOverlappingMutation(since: expectedMutationToken, for: range, in: s) {
                s.rejectedStaleFills &+= 1
                return (false, aborted)
            }
            if let existingGen = s.generation, existingGen != generation {
                s.generation = generation
                Self.recordMutationEvent(.all, in: &s, abortedWaiters: &aborted)
                s.rejectedStaleFills &+= 1
                return (false, aborted)
            }
            if Self.overlapsActiveMutation(range, in: s) {
                s.rejectedStaleFills &+= 1
                return (false, aborted)
            }

            s.generation = generation
            if isPageFill {
                Self.insertPageWindow(
                    offset: offset,
                    endOffset: endOffset,
                    data: data,
                    hitBytes: 0,
                    in: &s
                )
            } else {
                Self.insertCachedWindow(
                    offset: offset,
                    endOffset: endOffset,
                    demandBytes: demandBytes,
                    data: data,
                    lookaheadTriggered: markLookaheadTriggered,
                    wasHit: false,
                    hitBytes: 0,
                    maxWindows: maxWindows,
                    in: &s
                )
            }
            return (true, aborted)
        }
        Self.resumeAborted(aborted)
        return stored
    }

    public func beginMutation(_ kind: MutationKind) -> UInt64 {
        let (id, aborted): (UInt64, AbortedWaiters) = state.withLock { s in
            var aborted = AbortedWaiters()
            s.invalidations &+= 1
            Self.recordMutationEvent(kind, in: &s, abortedWaiters: &aborted)
            let id = s.nextMutationID
            s.nextMutationID &+= 1
            s.activeMutations.append(ActiveMutation(id: id, kind: kind))
            return (id, aborted)
        }
        Self.resumeAborted(aborted)
        return id
    }

    public func endMutation(_ id: UInt64) {
        let aborted: AbortedWaiters = state.withLock { s in
            var aborted = AbortedWaiters()
            guard let idx = s.activeMutations.firstIndex(where: { $0.id == id }) else { return aborted }
            let kind = s.activeMutations.remove(at: idx).kind
            Self.recordMutationEvent(kind, in: &s, abortedWaiters: &aborted)
            return aborted
        }
        Self.resumeAborted(aborted)
    }

    public func invalidateByteRange(offset: UInt64, length: Int) {
        guard length > 0 else { return }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(length))
        let safeEnd = overflow ? UInt64.max : endOffset
        let aborted: AbortedWaiters = state.withLock { s in
            var aborted = AbortedWaiters()
            s.invalidations &+= 1
            Self.recordMutationEvent(.byteRange(offset ..< max(offset &+ 1, safeEnd)), in: &s, abortedWaiters: &aborted)
            return aborted
        }
        Self.resumeAborted(aborted)
    }

    /// Coalesces adjacent byte ranges and invalidates an entire staged write run
    /// under a single unfair-lock acquisition (up to 64x fewer lock ops per batch).
    internal func invalidateByteRanges(_ ranges: [Range<UInt64>]) {
        guard !ranges.isEmpty else { return }
        let aborted: AbortedWaiters = state.withLock { s in
            var aborted = AbortedWaiters()
            var i = 0
            while i < ranges.count {
                var curStart = ranges[i].lowerBound
                var curEnd = ranges[i].upperBound
                i += 1
                while i < ranges.count && ranges[i].lowerBound <= curEnd && ranges[i].upperBound >= curStart {
                    if ranges[i].lowerBound < curStart { curStart = ranges[i].lowerBound }
                    if ranges[i].upperBound > curEnd { curEnd = ranges[i].upperBound }
                    i += 1
                }
                s.invalidations &+= 1
                Self.recordMutationEvent(.byteRange(curStart ..< max(curStart &+ 1, curEnd)), in: &s, abortedWaiters: &aborted)
            }
            return aborted
        }
        Self.resumeAborted(aborted)
    }

    public func invalidateAll() {
        let aborted: AbortedWaiters = state.withLock { s in
            var aborted = AbortedWaiters()
            s.invalidations &+= 1
            Self.recordMutationEvent(.all, in: &s, abortedWaiters: &aborted)
            return aborted
        }
        Self.resumeAborted(aborted)
    }

    public func stats() -> Stats {
        state.withLock { s in
            let bytes = s.windows.reduce(0) { $0 + $1.data.count }
            return Stats(
                hits: s.hits,
                misses: s.misses,
                speculativeFills: s.speculativeFills,
                rejectedStaleFills: s.rejectedStaleFills,
                invalidations: s.invalidations,
                cachedWindowCount: s.windows.count,
                cachedBytes: bytes,
                prefetchesIssued: s.prefetchesIssued,
                inFlightDeduplications: s.inFlightDeduplications
            )
        }
    }

    public func adaptiveStats() -> AdaptiveStats {
        state.withLock { s in
            AdaptiveStats(
                settledUsedWindows: s.adaptive.totalUsed,
                settledWastedWindows: s.adaptive.totalWasted,
                effectiveDepthCap: s.adaptive.depthCap,
                degradedInitialWindow: s.adaptive.degradedInitialWindow
            )
        }
    }

    public func pageFillStats() -> PageFillStats {
        state.withLock { s in
            PageFillStats(
                active: s.pageFill.active,
                observedSplits: s.pageFill.observedSplits,
                totalFills: s.pageFill.totalFills,
                cachedPageCount: s.pageWindows.count,
                settledUsedPages: s.pageFill.totalUsed,
                settledWastedPages: s.pageFill.totalWasted
            )
        }
    }
}

/// Limits actual concurrent backend iSCSI operations (`maxInFlight`) independently
/// of the frontend `DextBridge.pump()` TaskGroup (`256`), so RAM cache hits,
/// write-back staging, and `awaitInFlightSlice` deduplication waiters never stall
/// frontend slot draining or trigger `TASK_SET_FULL` storms under NAS congestion.
fileprivate final class BackendIOPermitPool: Sendable {
    private enum WaiterRegistration: Sendable {
        case pending
        case installed(UInt64)
        case cancelled
    }

    private struct Waiter: Sendable {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State: Sendable {
        var active: Int = 0
        var nextWaiterID: UInt64 = 1
        var waiters: [Waiter] = []
        var waiterHead: Int = 0

        @inline(__always)
        var hasWaiters: Bool { waiterHead < waiters.count }
    }

    let limit: Int
    private let prefetchCeiling: Int
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(limit: Int) {
        let safeLimit = max(1, limit)
        self.limit = safeLimit
        self.prefetchCeiling = safeLimit <= 2 ? safeLimit : max(1, safeLimit / 2)
    }

    /// Number of speculative prefetch permits currently available without
    /// starving queued demand I/O or exceeding `prefetchCeiling`.
    var availablePrefetchSlots: Int {
        state.withLock { s in
            guard !s.hasWaiters, s.active < prefetchCeiling else { return 0 }
            return prefetchCeiling - s.active
        }
    }

    /// True only when no demand I/O is queued for a permit and backend
    /// utilization is below half capacity, preventing speculative prefetches
    /// from starving demand reads during NAS congestion.
    var hasHeadroomForPrefetch: Bool {
        availablePrefetchSlots > 0
    }

    /// Atomically acquires a backend permit for speculative lookahead only if
    /// no demand I/O is queued and `active < prefetchCeiling`. Caller MUST call
    /// `release()` whenever this returns `true`.
    func tryAcquireForPrefetch() -> Bool {
        state.withLock { s in
            guard !s.hasWaiters && s.active < prefetchCeiling else { return false }
            s.active += 1
            return true
        }
    }

    func acquire() async -> Bool {
        // Zero-allocation fast path when a permit is immediately available.
        let fast: Bool? = state.withLock { s in
            if Task.isCancelled { return false }
            if s.active < limit && !s.hasWaiters {
                s.active += 1
                return true
            }
            return nil
        }
        if let fast { return fast }

        let regState = OSAllocatedUnfairLock<WaiterRegistration>(initialState: .pending)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = state.withLock { s in
                    if Task.isCancelled { return false }
                    if s.active < limit && !s.hasWaiters {
                        s.active += 1
                        return true
                    }
                    let wid = s.nextWaiterID
                    let installed = regState.withLock { rs -> Bool in
                        if case .cancelled = rs { return false }
                        rs = .installed(wid)
                        return true
                    }
                    guard installed else { return false }
                    s.nextWaiterID &+= 1
                    s.waiters.append(Waiter(id: wid, continuation: cont))
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let widToCancel = regState.withLock { rs -> UInt64? in
                switch rs {
                case .pending:
                    rs = .cancelled
                    return nil
                case .installed(let wid):
                    rs = .cancelled
                    return wid
                case .cancelled:
                    return nil
                }
            }
            guard let wid = widToCancel else { return }
            let cancelled: CheckedContinuation<Bool, Never>? = self.state.withLock { s in
                var idx = s.waiterHead
                while idx < s.waiters.count {
                    if s.waiters[idx].id == wid {
                        let cont = s.waiters.remove(at: idx).continuation
                        if s.waiterHead >= s.waiters.count {
                            s.waiters.removeAll(keepingCapacity: true)
                            s.waiterHead = 0
                        }
                        return cont
                    }
                    idx += 1
                }
                return nil
            }
            cancelled?.resume(returning: false)
        }
    }

    func release() {
        let nextWaiter: CheckedContinuation<Bool, Never>? = state.withLock { s in
            if s.hasWaiters {
                // Hand the permit directly to the oldest queued demand waiter in O(1) amortized.
                let cont = s.waiters[s.waiterHead].continuation
                s.waiterHead += 1
                if s.waiterHead == s.waiters.count {
                    s.waiters.removeAll(keepingCapacity: true)
                    s.waiterHead = 0
                } else if s.waiterHead >= 64 {
                    s.waiters.removeFirst(s.waiterHead)
                    s.waiterHead = 0
                }
                return cont
            }
            s.active = max(0, s.active - 1)
            return nil
        }
        nextWaiter?.resume(returning: true)
    }
}

/// Signals `pump()` to stop accepting new Dext batches and gracefully drain all
/// staged `DextWriteBackCoalescer` extents and in-flight backend tasks before exit.
private final class GracefulStopSignal: Sendable {
    private struct State: Sendable {
        var requested: Bool = false
        var onRequest: (@Sendable () -> Void)? = nil
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var isRequested: Bool {
        state.withLock { $0.requested }
    }

    func setHandler(_ handler: (@Sendable () -> Void)?) {
        let fireNow: (@Sendable () -> Void)? = state.withLock { s in
            s.onRequest = handler
            return s.requested ? handler : nil
        }
        fireNow?()
    }

    func request() {
        let handler: (@Sendable () -> Void)? = state.withLock { s in
            guard !s.requested else { return nil }
            s.requested = true
            return s.onRequest
        }
        handler?()
    }
}

/// Bounded background lookahead dispatcher for `SequentialReadAheadCache`.
fileprivate final class PrefetchCoordinator: Sendable {
    private enum TaskEntry: Sendable {
        case pending
        case running(Task<Void, Never>)
        case timedOut
    }

    private struct State: Sendable {
        var activeTasks: [UInt64: TaskEntry] = [:]
        var isClosed: Bool = false
    }

    let depth: Int
    let maxDynamicDepth: Int
    private let watchdog: SharedDeadlineWatchdog
    private let taskTimeout: Duration
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(depth: Int, watchdog: SharedDeadlineWatchdog, taskTimeout: Duration) {
        let clamped = max(0, depth)
        self.depth = clamped
        self.maxDynamicDepth = clamped == 0 ? 0 : max(clamped, min(12, clamped * 3))
        self.watchdog = watchdog
        self.taskTimeout = taskTimeout
    }

    func triggerLookahead(
        afterOffset: UInt64,
        requestedDepth: Int? = nil,
        backendPermits: BackendIOPermitPool,
        readAheadCache: SequentialReadAheadCache,
        sessionContext: DirectSessionContext,
        cacheEpoch: @Sendable () -> UInt64,
        blockSize: Int,
        lunByteCapacity: UInt64
    ) {
        let effectiveDepth = requestedDepth.map { min(maxDynamicDepth, max(0, $0)) } ?? depth
        guard effectiveDepth > 0 else { return }
        guard !state.withLock({ $0.isClosed }) else { return }
        let headroom = backendPermits.availablePrefetchSlots
        guard headroom > 0 else {
            // Permit headroom was temporarily zero; clear the one-shot midpoint
            // latch so a subsequent hit in this window retries lookahead once
            // backend slots free up instead of letting the pipeline run dry.
            readAheadCache.clearLookaheadTriggered(endingAt: afterOffset)
            return
        }
        let tickets = readAheadCache.planLookaheadPrefetches(
            afterOffset: afterOffset,
            depth: min(effectiveDepth, headroom),
            blockSize: blockSize,
            lunByteCapacity: lunByteCapacity,
            maxTransferBytes: sessionContext.maxCoalesceBytes,
            currentGeneration: sessionContext.currentGenerationSnapshot(),
            currentEpoch: cacheEpoch()
        )
        guard !tickets.isEmpty else { return }

        let wd = self.watchdog
        let timeout = self.taskTimeout

        for ticket in tickets {
            let wid = ticket.windowID
            guard backendPermits.tryAcquireForPrefetch() else {
                readAheadCache.abortInFlightWindow(id: wid)
                continue
            }
            let reserved = state.withLock { s -> Bool in
                guard !s.isClosed else { return false }
                s.activeTasks[wid] = .pending
                return true
            }
            guard reserved else {
                backendPermits.release()
                readAheadCache.abortInFlightWindow(id: wid)
                continue
            }

            let wdID = wd.register(timeout: timeout) { [weak self] in
                self?.markTimedOutAndCancel(windowID: wid)
                readAheadCache.abortInFlightWindow(id: wid)
            }

            let task = Task { [weak self] in
                var completed = false
                defer {
                    wd.unregister(wdID)
                    backendPermits.release()
                    if !completed {
                        readAheadCache.abortInFlightWindow(id: wid)
                    }
                    self?.removeTask(windowID: wid)
                }
                guard !Task.isCancelled else { return }
                do {
                    let res = try await sessionContext.prefetchDirect(
                        offset: ticket.offset,
                        length: ticket.length
                    )
                    guard res.data.count == ticket.length else { return }
                    completed = true
                    readAheadCache.completeInFlightWindow(
                        id: wid,
                        data: res.data,
                        generation: res.generation,
                        markLookaheadTriggered: false
                    )
                } catch {
                    // Speculative lookahead errors are silently dropped; any caller
                    // waiting on this window wakes via `defer` and falls back cleanly.
                }
            }

            let cancelNow = state.withLock { s -> Bool in
                if s.isClosed {
                    s.activeTasks.removeValue(forKey: wid)
                    return true
                }
                guard let existing = s.activeTasks[wid] else {
                    // Task already finished and cleaned up its entry.
                    return false
                }
                switch existing {
                case .pending:
                    s.activeTasks[wid] = .running(task)
                    return false
                case .timedOut:
                    s.activeTasks.removeValue(forKey: wid)
                    return true
                case .running:
                    s.activeTasks[wid] = .running(task)
                    return false
                }
            }
            if cancelNow {
                task.cancel()
            }
        }
    }

    private func markTimedOutAndCancel(windowID: UInt64) {
        let taskToCancel: Task<Void, Never>? = state.withLock { s in
            guard let entry = s.activeTasks[windowID] else { return nil }
            switch entry {
            case .pending:
                s.activeTasks[windowID] = .timedOut
                return nil
            case .running(let task):
                s.activeTasks.removeValue(forKey: windowID)
                return task
            case .timedOut:
                return nil
            }
        }
        taskToCancel?.cancel()
    }

    private func removeTask(windowID: UInt64) {
        _ = state.withLock { s in
            s.activeTasks.removeValue(forKey: windowID)
        }
    }

    func cancelAll() {
        let tasks: [Task<Void, Never>] = state.withLock { s in
            s.isClosed = true
            var all: [Task<Void, Never>] = []
            all.reserveCapacity(s.activeTasks.count)
            for entry in s.activeTasks.values {
                if case .running(let task) = entry {
                    all.append(task)
                }
            }
            s.activeTasks.removeAll()
            return all
        }
        for t in tasks {
            t.cancel()
        }
    }
}

/// Zero-Task batched completion and safe fallback sink for read units attached
/// directly onto an in-flight `SequentialReadAheadCache` window from `pump()`.
///
/// When an in-flight 256 KiB window finishes, every attached waiter (plus the
/// leader unit itself when completing from `serviceCoalescedRead`) is claimed in
/// ONE `InFlightTable` lock, scattered into the shared DriverKit arena under ONE
/// `DextLink` lease, and completed in ONE `CompleteTaskBatch` Mach IPC trap —
/// eliminating 15-31 `Task`s, timers, continuations, and Mach IPC traps per burst.
///
/// If an overlapping write/barrier, epoch bump, short read, or timeout aborts
/// the in-flight window before completion, `fallbackBatch` preserves each
/// waiter's `OrderingGate` ticket and services it through `serviceCoalescedRead`
/// under its remaining deadline so strict RAW/WAR ordering is never violated.
fileprivate final class DirectWaiterSink: @unchecked Sendable {
    private enum FallbackEntry: Sendable {
        case pending
        case running(Task<Void, Never>)
    }

    private struct State: Sendable {
        var windingDown: Bool = false
        var activeBatches: Int = 0
        var attachedWaiters: Int = 0
        var nextFallbackID: UInt64 = 1
        var fallbackTasks: [UInt64: FallbackEntry] = [:]
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private static func takeIdleWaitersIfIdleLocked(_ s: inout State) -> [CheckedContinuation<Void, Never>] {
        guard s.activeBatches == 0 && s.attachedWaiters == 0 && s.fallbackTasks.isEmpty && !s.idleWaiters.isEmpty else {
            return []
        }
        let all = s.idleWaiters
        s.idleWaiters.removeAll()
        return all
    }

    private let link: any DextTaskTransport
    private let table: InFlightTable
    private let gate: OrderingGate
    private let sessionContext: DirectSessionContext
    private let readAheadCache: SequentialReadAheadCache
    private let prefetchCoordinator: PrefetchCoordinator
    private let backendPermits: BackendIOPermitPool
    private let watchdog: SharedDeadlineWatchdog
    private let cacheEpoch: @Sendable () -> UInt64
    private let blockSize: Int
    private let lunByteCapacity: UInt64
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(
        link: any DextTaskTransport,
        table: InFlightTable,
        gate: OrderingGate,
        sessionContext: DirectSessionContext,
        readAheadCache: SequentialReadAheadCache,
        prefetchCoordinator: PrefetchCoordinator,
        backendPermits: BackendIOPermitPool,
        watchdog: SharedDeadlineWatchdog,
        cacheEpoch: @escaping @Sendable () -> UInt64,
        blockSize: Int,
        lunByteCapacity: UInt64
    ) {
        self.link = link
        self.table = table
        self.gate = gate
        self.sessionContext = sessionContext
        self.readAheadCache = readAheadCache
        self.prefetchCoordinator = prefetchCoordinator
        self.backendPermits = backendPermits
        self.watchdog = watchdog
        self.cacheEpoch = cacheEpoch
        self.blockSize = blockSize
        self.lunByteCapacity = lunByteCapacity
    }

    func reserveAttached() {
        state.withLock { $0.attachedWaiters += 1 }
    }

    func releaseUnattached() {
        releaseAttached(count: 1)
    }

    private func releaseAttached(count: Int) {
        guard count > 0 else { return }
        let wake: [CheckedContinuation<Void, Never>] = state.withLock { s in
            s.attachedWaiters = max(0, s.attachedWaiters - count)
            return Self.takeIdleWaitersIfIdleLocked(&s)
        }
        for cont in wake { cont.resume() }
    }

    func completeBatch(
        _ waiters: [SequentialReadAheadCache.DirectWindowWaiter],
        windowOffset: UInt64,
        payload: Data,
        generation: UInt64,
        lookaheadHorizon: UInt64?,
        lookaheadDepth: Int,
        extraLeaderMembers: [DextCoalescedMember] = [],
        extraLeaderStartOffset: UInt64 = 0,
        extraLeaderEpoch: UInt64 = 0
    ) {
        guard !waiters.isEmpty || !extraLeaderMembers.isEmpty else { return }
        let waiterCount = waiters.count
        state.withLock { $0.activeBatches += 1 }
        defer {
            let wake: [CheckedContinuation<Void, Never>] = state.withLock { s in
                s.activeBatches = max(0, s.activeBatches - 1)
                if waiterCount > 0 {
                    s.attachedWaiters = max(0, s.attachedWaiters - waiterCount)
                }
                return Self.takeIdleWaitersIfIdleLocked(&s)
            }
            for cont in wake { cont.resume() }
        }

        struct ClaimedItem {
            let member: DextCoalescedMember
            let offsetInPayload: Int
            let expectedEpoch: UInt64
            let isWaiter: Bool
            let frontendReceivedNanos: UInt64
        }

        var totalWaiterMembers = 0
        for w in waiters { totalWaiterMembers += w.members.count }
        let totalMembers = extraLeaderMembers.count + totalWaiterMembers

        var claimed: [ClaimedItem] = []
        claimed.reserveCapacity(totalMembers)
        var claimedWaiterMembers = 0
        table.withClaimLock { claimTag in
            for m in extraLeaderMembers {
                if claimTag(m.task.taskTag, m.task.slotIndex) {
                    claimed.append(ClaimedItem(
                        member: m,
                        offsetInPayload: Int(m.byteOffset - extraLeaderStartOffset),
                        expectedEpoch: extraLeaderEpoch,
                        isWaiter: false,
                        frontendReceivedNanos: 0
                    ))
                }
            }
            for w in waiters {
                for m in w.members {
                    if claimTag(m.task.taskTag, m.task.slotIndex) {
                        claimedWaiterMembers += 1
                        claimed.append(ClaimedItem(
                            member: m,
                            offsetInPayload: Int(m.byteOffset - windowOffset),
                            expectedEpoch: w.expectedEpoch,
                            isWaiter: true,
                            frontendReceivedNanos: w.frontendReceivedNanos
                        ))
                    }
                }
            }
        }

        if !claimed.isEmpty {
            let currentEpoch = cacheEpoch()
            var allEpochValid = true
            for item in claimed {
                if item.expectedEpoch != currentEpoch {
                    allEpochValid = false
                    break
                }
            }

            var completions: [DextTaskCompletion] = []
            completions.reserveCapacity(claimed.count)
            var failedCompletionIndices: [(compIdx: Int, slot: UInt64, expectedEpoch: UInt64)] = []

            if allEpochValid {
                let baseIdx = payload.startIndex
                link.scatterSinglePayloadToSlots(
                    claimed.count,
                    payload: payload,
                    specAt: { i in
                        let item = claimed[i]
                        let m = item.member
                        if traceTasks {
                            let relStart = item.offsetInPayload
                            let slice = payload[(baseIdx + relStart) ..< (baseIdx + relStart + m.length)]
                            dextLog("R lba=\(m.lba) len=\(m.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(m.task.taskTag)")
                        }
                        return (
                            slot: m.task.slotIndex,
                            offsetInPayload: item.offsetInPayload,
                            length: m.length
                        )
                    },
                    onResult: { i, ok in
                        let item = claimed[i]
                        let m = item.member
                        if m.length > 0 && !ok {
                            failedCompletionIndices.append((completions.count, m.task.slotIndex, item.expectedEpoch))
                            completions.append(DextTaskCompletion(
                                taskTag: m.task.taskTag,
                                slotIndex: m.task.slotIndex,
                                status: SAMStatus.checkCondition,
                                dataLength: 0,
                                senseLength: 0
                            ))
                        } else {
                            completions.append(DextTaskCompletion(
                                taskTag: m.task.taskTag,
                                slotIndex: m.task.slotIndex,
                                status: SAMStatus.good,
                                dataLength: m.length,
                                senseLength: 0
                            ))
                        }
                    }
                )
            } else {
                var validIndices: [Int] = []
                validIndices.reserveCapacity(claimed.count)
                for (i, item) in claimed.enumerated() {
                    if item.expectedEpoch == currentEpoch {
                        validIndices.append(i)
                    } else {
                        let m = item.member
                        completions.append(DextTaskCompletion(
                            taskTag: m.task.taskTag,
                            slotIndex: m.task.slotIndex,
                            status: SAMStatus.checkCondition,
                            dataLength: 0,
                            senseLength: 0
                        ))
                    }
                }
                if !validIndices.isEmpty {
                    let baseIdx = payload.startIndex
                    link.scatterSinglePayloadToSlots(
                        validIndices.count,
                        payload: payload,
                        specAt: { vi in
                            let item = claimed[validIndices[vi]]
                            let m = item.member
                            if traceTasks {
                                let relStart = item.offsetInPayload
                                let slice = payload[(baseIdx + relStart) ..< (baseIdx + relStart + m.length)]
                                dextLog("R lba=\(m.lba) len=\(m.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(m.task.taskTag)")
                            }
                            return (
                                slot: m.task.slotIndex,
                                offsetInPayload: item.offsetInPayload,
                                length: m.length
                            )
                        },
                        onResult: { vi, ok in
                            let item = claimed[validIndices[vi]]
                            let m = item.member
                            if m.length > 0 && !ok {
                                failedCompletionIndices.append((completions.count, m.task.slotIndex, item.expectedEpoch))
                                completions.append(DextTaskCompletion(
                                    taskTag: m.task.taskTag,
                                    slotIndex: m.task.slotIndex,
                                    status: SAMStatus.checkCondition,
                                    dataLength: 0,
                                    senseLength: 0
                                ))
                            } else {
                                completions.append(DextTaskCompletion(
                                    taskTag: m.task.taskTag,
                                    slotIndex: m.task.slotIndex,
                                    status: SAMStatus.good,
                                    dataLength: m.length,
                                    senseLength: 0
                                ))
                            }
                        }
                    )
                }
            }

            if !failedCompletionIndices.isEmpty {
                let postEpoch = cacheEpoch()
                for f in failedCompletionIndices where postEpoch == f.expectedEpoch {
                    let senseLength = link.stageSense(
                        slot: f.slot,
                        key: SenseCode.mediumError,
                        asc: SenseCode.ascUnrecoveredRead,
                        ascq: 0
                    )
                    let old = completions[f.compIdx]
                    completions[f.compIdx] = DextTaskCompletion(
                        taskTag: old.taskTag,
                        slotIndex: old.slotIndex,
                        status: old.status,
                        dataLength: old.dataLength,
                        senseLength: senseLength
                    )
                }
            }

            if !completions.isEmpty {
                link.completeBatch(completions)
            }
        }

        // Release all direct waiters' OrderingGate read tickets in one lock.
        if !waiters.isEmpty {
            gate.releaseMapped(count: waiters.count) { waiters[$0].orderingTicket }

            // Record cache-hit telemetry ONLY for claimed direct waiters (leader
            // members were already recorded by `readDirectMapped`, and unclaimed
            // tasks already failed by `table.drain()` must not count as cache hits).
            if claimedWaiterMembers == totalWaiterMembers && totalWaiterMembers > 0 {
                var groupStart = 0
                while groupStart < waiters.count {
                    let ts = waiters[groupStart].frontendReceivedNanos
                    var groupEnd = groupStart + 1
                    var allSingle = waiters[groupStart].members.count == 1
                    while groupEnd < waiters.count && waiters[groupEnd].frontendReceivedNanos == ts {
                        if waiters[groupEnd].members.count != 1 { allSingle = false }
                        groupEnd += 1
                    }
                    if allSingle {
                        if groupEnd - groupStart == 1 {
                            let m = waiters[groupStart].members[0]
                            sessionContext.recordServedFromReadAheadCacheSingle(
                                taskTag: m.task.taskTag,
                                offset: m.byteOffset,
                                length: m.length,
                                connectionGeneration: generation,
                                frontendReceivedNanos: ts
                            )
                        } else {
                            sessionContext.recordServedFromReadAheadCacheMapped(
                                waiters[groupStart ..< groupEnd],
                                connectionGeneration: generation,
                                frontendReceivedNanos: ts
                            ) { w in
                                let m = w.members[0]
                                return (taskTag: m.task.taskTag, offset: m.byteOffset, length: m.length)
                            }
                        }
                    } else {
                        for idx in groupStart ..< groupEnd {
                            sessionContext.recordServedFromReadAheadCacheMapped(
                                waiters[idx].members,
                                connectionGeneration: generation,
                                frontendReceivedNanos: ts
                            ) { m in
                                (taskTag: m.task.taskTag, offset: m.byteOffset, length: m.length)
                            }
                        }
                    }
                    groupStart = groupEnd
                }
            } else if claimedWaiterMembers > 0 {
                for item in claimed where item.isWaiter {
                    sessionContext.recordServedFromReadAheadCacheSingle(
                        taskTag: item.member.task.taskTag,
                        offset: item.member.byteOffset,
                        length: item.member.length,
                        connectionGeneration: generation,
                        frontendReceivedNanos: item.frontendReceivedNanos
                    )
                }
            }
        }

        if !claimed.isEmpty, let horizon = lookaheadHorizon, lookaheadDepth > 0 {
            prefetchCoordinator.triggerLookahead(
                afterOffset: horizon,
                requestedDepth: lookaheadDepth,
                backendPermits: backendPermits,
                readAheadCache: readAheadCache,
                sessionContext: sessionContext,
                cacheEpoch: cacheEpoch,
                blockSize: blockSize,
                lunByteCapacity: lunByteCapacity
            )
        }
    }

    func fallbackBatch(_ waiters: [SequentialReadAheadCache.DirectWindowWaiter]) {
        guard !waiters.isEmpty else { return }
        let (isWindingDown, windDownWake): (Bool, [CheckedContinuation<Void, Never>]) = state.withLock { s in
            guard s.windingDown else { return (false, []) }
            s.attachedWaiters = max(0, s.attachedWaiters - waiters.count)
            return (true, Self.takeIdleWaitersIfIdleLocked(&s))
        }
        if isWindingDown {
            gate.releaseMapped(count: waiters.count) { waiters[$0].orderingTicket }
            for cont in windDownWake { cont.resume() }
            return
        }

        let now = ContinuousClock.now
        for w in waiters {
            let remaining = now.duration(to: w.deadline)
            if remaining <= .zero {
                if let ticket = w.orderingTicket {
                    gate.release(ticket)
                }
                postFailures(
                    link,
                    table,
                    tasks: w.members.map(\.task),
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead,
                    ascq: 0x00,
                    expectedEpoch: w.expectedEpoch,
                    cacheEpoch: cacheEpoch
                )
                releaseAttached(count: 1)
                continue
            }

            let (fid, dropWake): (UInt64?, [CheckedContinuation<Void, Never>]) = state.withLock { s in
                guard !s.windingDown else {
                    s.attachedWaiters = max(0, s.attachedWaiters - 1)
                    return (nil, Self.takeIdleWaitersIfIdleLocked(&s))
                }
                let id = s.nextFallbackID
                s.nextFallbackID &+= 1
                s.fallbackTasks[id] = .pending
                return (id, [])
            }
            for cont in dropWake { cont.resume() }
            guard let fid else {
                if let ticket = w.orderingTicket {
                    gate.release(ticket)
                }
                continue
            }

            let link = self.link
            let table = self.table
            let gate = self.gate
            let sessionContext = self.sessionContext
            let readAheadCache = self.readAheadCache
            let prefetchCoordinator = self.prefetchCoordinator
            let backendPermits = self.backendPermits
            let watchdog = self.watchdog
            let cacheEpoch = self.cacheEpoch
            let blockSize = self.blockSize
            let lunByteCapacity = self.lunByteCapacity

            let task = Task { [weak self] in
                defer { self?.finishFallback(id: fid) }
                let releaseTicket: @Sendable () -> Void = {
                    if let ticket = w.orderingTicket {
                        gate.release(ticket)
                    }
                }
                let outcome = await withTimeout(
                    remaining,
                    watchdog: watchdog,
                    onAbortedBeforeStart: releaseTicket
                ) {
                    defer { releaseTicket() }
                    await serviceCoalescedRead(
                        members: w.members,
                        startOffset: w.startOffset,
                        totalBytes: w.totalBytes,
                        fua: false,
                        link: link,
                        table: table,
                        sessionContext: sessionContext,
                        readAheadCache: readAheadCache,
                        prefetchCoordinator: prefetchCoordinator,
                        backendPermits: backendPermits,
                        expectedEpoch: w.expectedEpoch,
                        cacheEpoch: cacheEpoch,
                        blockSize: blockSize,
                        lunByteCapacity: lunByteCapacity,
                        frontendReceivedNanos: w.frontendReceivedNanos,
                        prePlannedRead: nil,
                        preTriggeredLookahead: false
                    )
                }
                switch outcome {
                case .completed:
                    break
                case .timedOut:
                    dextLog("direct-waiter fallback timeout for tags=\(w.members.map(\.task.taskTag))")
                    readAheadCache.invalidateAll()
                    postFailures(
                        link,
                        table,
                        tasks: w.members.map(\.task),
                        key: SenseCode.mediumError,
                        asc: SenseCode.ascUnrecoveredRead,
                        ascq: 0x00,
                        expectedEpoch: w.expectedEpoch,
                        cacheEpoch: cacheEpoch
                    )
                case .cancelled:
                    readAheadCache.invalidateAll()
                    postFailures(
                        link,
                        table,
                        tasks: w.members.map(\.task),
                        key: SenseCode.mediumError,
                        asc: SenseCode.ascUnrecoveredRead,
                        ascq: 0x00,
                        expectedEpoch: w.expectedEpoch,
                        cacheEpoch: cacheEpoch
                    )
                }
            }

            let (cancelNow, cancelWake): (Bool, [CheckedContinuation<Void, Never>]) = state.withLock { s in
                if s.windingDown {
                    if s.fallbackTasks.removeValue(forKey: fid) != nil {
                        s.attachedWaiters = max(0, s.attachedWaiters - 1)
                    }
                    return (true, Self.takeIdleWaitersIfIdleLocked(&s))
                }
                if s.fallbackTasks[fid] != nil {
                    s.fallbackTasks[fid] = .running(task)
                }
                return (false, [])
            }
            for cont in cancelWake { cont.resume() }
            if cancelNow {
                task.cancel()
            }
        }
    }

    private func finishFallback(id: UInt64) {
        let wake: [CheckedContinuation<Void, Never>] = state.withLock { s in
            if s.fallbackTasks.removeValue(forKey: id) != nil {
                s.attachedWaiters = max(0, s.attachedWaiters - 1)
            }
            return Self.takeIdleWaitersIfIdleLocked(&s)
        }
        for cont in wake { cont.resume() }
    }

    func beginImmediateCancel() {
        let (tasks, wake): ([Task<Void, Never>], [CheckedContinuation<Void, Never>]) = state.withLock { s in
            s.windingDown = true
            var running: [Task<Void, Never>] = []
            running.reserveCapacity(s.fallbackTasks.count)
            for entry in s.fallbackTasks.values {
                if case .running(let t) = entry {
                    running.append(t)
                }
            }
            let waiters = s.idleWaiters
            s.idleWaiters.removeAll()
            return (running, waiters)
        }
        for t in tasks { t.cancel() }
        for cont in wake { cont.resume() }
    }

    func waitForIdle() async {
        let alreadyIdle = state.withLock { s in
            s.activeBatches == 0 && s.attachedWaiters == 0 && s.fallbackTasks.isEmpty
        }
        if alreadyIdle || Task.isCancelled { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if Task.isCancelled || (s.activeBatches == 0 && s.attachedWaiters == 0 && s.fallbackTasks.isEmpty) {
                        return true
                    }
                    s.idleWaiters.append(cont)
                    return false
                }
                if resumeNow {
                    cont.resume()
                }
            }
        } onCancel: {
            let wake: [CheckedContinuation<Void, Never>] = self.state.withLock { s in
                let all = s.idleWaiters
                s.idleWaiters.removeAll()
                return all
            }
            for cont in wake { cont.resume() }
        }
    }
}

private func unitOrdering(
    for unit: DextServicingUnit,
    blockSize: Int
) -> (range: Range<UInt64>?, isWriteOrBarrier: Bool, mutation: SequentialReadAheadCache.MutationKind?) {
    switch unit {
    case .coalescedRead(let members, let startOffset, let totalBytes, let fua):
        guard let first = members.first, let last = members.last else {
            return (nil, false, nil)
        }
        let endLBA = last.lba + UInt64(max(1, last.blocks))
        let lbaRange = first.lba ..< max(first.lba &+ 1, endLBA)
        let mut: SequentialReadAheadCache.MutationKind? = fua
            ? .byteRange(startOffset ..< (startOffset + UInt64(max(1, totalBytes))))
            : nil
        return (lbaRange, fua, mut)

    case .coalescedWrite(let members, let startOffset, let totalBytes, _):
        guard let first = members.first, let last = members.last else {
            return (nil, true, .all)
        }
        let endLBA = last.lba + UInt64(max(1, last.blocks))
        let lbaRange = first.lba ..< max(first.lba &+ 1, endLBA)
        let mut: SequentialReadAheadCache.MutationKind = .byteRange(
            startOffset ..< (startOffset + UInt64(max(1, totalBytes)))
        )
        return (lbaRange, true, mut)

    case .single(let task):
        switch task.opcode {
        case SCSIOpcode.testUnitReady:
            return (nil, false, nil)
        case SCSIOpcode.synchronizeCache10, SCSIOpcode.synchronizeCache16:
            return (0 ..< UInt64.max, true, .all)
        case SCSIOpcode.write10, SCSIOpcode.write16:
            guard blockSize > 0 else { return (0 ..< UInt64.max, true, .all) }
            let sixteen = task.opcode == SCSIOpcode.write16
            let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
            let mut: SequentialReadAheadCache.MutationKind
            if let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize), span.byCDB > 0 {
                mut = .byteRange(span.byteOffset ..< (span.byteOffset + UInt64(span.byCDB)))
            } else {
                mut = .all
            }
            return (saturatingLBARange(lba: lba, blocks: blocks), true, mut)
        case SCSIOpcode.read10, SCSIOpcode.read16:
            guard blockSize > 0 else { return (nil, false, nil) }
            let sixteen = task.opcode == SCSIOpcode.read16
            let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
            let fua = task.cdbFUA
            let mut: SequentialReadAheadCache.MutationKind?
            if !fua {
                mut = nil
            } else if let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize), span.byCDB > 0 {
                mut = .byteRange(span.byteOffset ..< (span.byteOffset + UInt64(span.byCDB)))
            } else {
                mut = .all
            }
            return (saturatingLBARange(lba: lba, blocks: blocks), fua, mut)
        default:
            return (0 ..< UInt64.max, true, .all)
        }
    }
}

// MARK: - Bounded-time execution

/// One-shot resolver shared by a unit of work and `SharedDeadlineWatchdog` (from `XVolumeCore`).
///
/// The work runs in an unstructured `Task` so the loser can simply be abandoned:
/// a structured child would have to be awaited, which is exactly what we must
/// avoid when an iSCSI round trip wedges and ignores cancellation.
private enum TimedExecutionOutcome: Sendable, Equatable {
    case completed
    case timedOut
    case cancelled
}

private final class TimeoutRace: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var continuation: CheckedContinuation<TimedExecutionOutcome, Never>?
        var work: Task<Void, Never>?
        var watchdog: SharedDeadlineWatchdog?
        var watchdogID: UInt64 = 0
        var resolvedOutcome: TimedExecutionOutcome?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    /// Kick off the work and register a deadline on `watchdog`. If the race was
    /// already lost (the surrounding task was cancelled before we got here)
    /// neither is started, and `onAbortedBeforeStart` runs immediately so
    /// admission tokens never leak.
    func begin(_ continuation: CheckedContinuation<TimedExecutionOutcome, Never>,
               timeout: Duration,
               watchdog: SharedDeadlineWatchdog,
               onAbortedBeforeStart: @escaping @Sendable () -> Void,
               operation: @escaping @Sendable () async -> Void) {
        let alreadyResolved: TimedExecutionOutcome? = state.withLock { s in
            if let resolved = s.resolvedOutcome {
                return resolved
            }
            s.continuation = continuation
            s.watchdog = watchdog
            return nil
        }
        if let alreadyResolved {
            onAbortedBeforeStart()
            continuation.resume(returning: alreadyResolved)
            return
        }

        let wdID = watchdog.register(timeout: timeout) { [weak self] in
            self?.finish(.timedOut)
        }
        let work = Task {
            await operation()
            self.finish(.completed)
        }

        let raced = state.withLock { s -> Bool in
            if s.resolvedOutcome != nil {
                return true
            }
            s.work = work
            s.watchdogID = wdID
            return false
        }
        if raced {
            work.cancel()
            watchdog.unregister(wdID)
        }
    }

    /// Resolves the race once with `.completed`, `.timedOut`, or `.cancelled`.
    func finish(_ outcome: TimedExecutionOutcome) {
        let cleanup: (CheckedContinuation<TimedExecutionOutcome, Never>?, Task<Void, Never>?, SharedDeadlineWatchdog?, UInt64)? = state.withLock { s in
            guard s.resolvedOutcome == nil else { return nil }
            s.resolvedOutcome = outcome
            let res = (s.continuation, s.work, s.watchdog, s.watchdogID)
            s.continuation = nil
            s.work = nil
            s.watchdog = nil
            s.watchdogID = 0
            return res
        }
        guard let (continuation, work, wd, wdID) = cleanup else { return }
        if outcome != .completed { work?.cancel() }   // ask nicely; we do not wait for it
        if wdID != 0 { wd?.unregister(wdID) }
        continuation?.resume(returning: outcome)
    }
}

/// Single-Task abandon-on-timeout coordinator for `pump()`, eliminating the
/// double-Task (`TaskGroup` child + inner `TimeoutRace` `Task`), `NSLock`, and
/// continuation hop per backend I/O while preserving identical timeout-abandon,
/// graceful-drain, and immediate-cancel guarantees.
private final class PumpTaskTracker: Sendable {
    private struct Entry: Sendable {
        var task: Task<Void, Never>?
        var watchdogID: UInt64
        let onTimeout: (@Sendable () -> Void)?
        let onCancel: (@Sendable () -> Void)?
        let onFinish: (@Sendable () -> Void)?
    }

    private struct State: Sendable {
        var closed: Bool = false
        var nextID: UInt64 = 1
        var active: [UInt64: Entry] = [:]
        var capacityWaiter: CheckedContinuation<Bool, Never>? = nil
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    let frontendLimit: Int
    private let watchdog: SharedDeadlineWatchdog
    private let state: OSAllocatedUnfairLock<State>

    init(frontendLimit: Int, watchdog: SharedDeadlineWatchdog) {
        self.frontendLimit = max(1, frontendLimit)
        self.watchdog = watchdog
        var initial = State()
        initial.active.reserveCapacity(min(256, max(16, frontendLimit)))
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    var activeCount: Int {
        state.withLock { $0.active.count }
    }

    var isAtCapacity: Bool {
        state.withLock { $0.active.count >= frontendLimit }
    }

    func waitForCapacity() async -> Bool {
        let fast: Bool? = state.withLock { s in
            if s.closed || Task.isCancelled { return false }
            if s.active.count < frontendLimit { return true }
            return nil
        }
        if let fast { return fast }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = state.withLock { s in
                    if s.closed || Task.isCancelled { return false }
                    if s.active.count < frontendLimit { return true }
                    s.capacityWaiter = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let w: CheckedContinuation<Bool, Never>? = self.state.withLock { s in
                let cur = s.capacityWaiter
                s.capacityWaiter = nil
                return cur
            }
            w?.resume(returning: false)
        }
    }

    @discardableResult
    func spawn(
        timeout: Duration,
        onAbortedBeforeStart: () -> Void,
        onTimeout: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void,
        onFinish: (@Sendable () -> Void)? = nil,
        operation: @escaping @Sendable () async -> Void
    ) -> Bool {
        let reservedID: UInt64? = state.withLock { s in
            guard !s.closed, !Task.isCancelled else { return nil }
            let id = s.nextID
            s.nextID &+= 1
            s.active[id] = Entry(
                task: nil,
                watchdogID: 0,
                onTimeout: onTimeout,
                onCancel: onCancel,
                onFinish: onFinish
            )
            return id
        }
        guard let id = reservedID else {
            onAbortedBeforeStart()
            onFinish?()
            return false
        }

        let wdID = watchdog.register(timeout: timeout) { [weak self] in
            self?.settle(id: id, outcome: .timedOut)
        }
        let task = Task { [weak self] in
            await operation()
            self?.settle(id: id, outcome: .completed)
        }

        let alreadySettled = state.withLock { s -> Bool in
            guard s.active[id] != nil else { return true }
            s.active[id]?.task = task
            s.active[id]?.watchdogID = wdID
            return false
        }
        if alreadySettled {
            watchdog.unregister(wdID)
            task.cancel()
        }
        return true
    }

    private func settle(id: UInt64, outcome: TimedExecutionOutcome) {
        let result: (
            entry: Entry,
            capWaiter: CheckedContinuation<Bool, Never>?,
            idleWaiters: [CheckedContinuation<Void, Never>]
        )? = state.withLock { s in
            guard let entry = s.active.removeValue(forKey: id) else { return nil }
            var cap: CheckedContinuation<Bool, Never>? = nil
            if s.active.count < frontendLimit, let w = s.capacityWaiter {
                s.capacityWaiter = nil
                cap = w
            }
            var idle: [CheckedContinuation<Void, Never>] = []
            if s.active.isEmpty && !s.idleWaiters.isEmpty {
                idle = s.idleWaiters
                s.idleWaiters.removeAll(keepingCapacity: true)
            }
            return (entry, cap, idle)
        }
        guard let (entry, capWaiter, idleWaiters) = result else { return }
        if entry.watchdogID != 0 {
            watchdog.unregister(entry.watchdogID)
        }
        if outcome != .completed {
            entry.task?.cancel()
        }
        switch outcome {
        case .completed:
            break
        case .timedOut:
            entry.onTimeout?()
        case .cancelled:
            entry.onCancel?()
        }
        entry.onFinish?()
        capWaiter?.resume(returning: true)
        for cont in idleWaiters { cont.resume() }
    }

    func waitForIdle() async {
        let alreadyIdle = state.withLock { $0.active.isEmpty }
        if alreadyIdle || Task.isCancelled { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if Task.isCancelled || s.active.isEmpty { return true }
                    s.idleWaiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        } onCancel: {
            let wake: [CheckedContinuation<Void, Never>] = self.state.withLock { s in
                let all = s.idleWaiters
                s.idleWaiters.removeAll()
                return all
            }
            for cont in wake { cont.resume() }
        }
    }

    func cancelAll() {
        let (entries, capWaiter, idleWaiters): (
            [Entry],
            CheckedContinuation<Bool, Never>?,
            [CheckedContinuation<Void, Never>]
        ) = state.withLock { s in
            s.closed = true
            let allEntries = Array(s.active.values)
            s.active.removeAll()
            let cap = s.capacityWaiter
            s.capacityWaiter = nil
            let idle = s.idleWaiters
            s.idleWaiters.removeAll()
            return (allEntries, cap, idle)
        }
        for entry in entries {
            if entry.watchdogID != 0 {
                watchdog.unregister(entry.watchdogID)
            }
            entry.task?.cancel()
            entry.onCancel?()
            entry.onFinish?()
        }
        capWaiter?.resume(returning: false)
        for cont in idleWaiters { cont.resume() }
    }
}

/// Event-driven active write-back byte budget tracker so `hardBudgetBytes`
/// backpressure wakes immediately when any write-back flush finishes.
private final class WriteBackBudgetTracker: Sendable {
    private struct State: Sendable {
        var activeBytes: Int = 0
        var waiter: CheckedContinuation<Void, Never>? = nil
        var wakeThresholdBytes: Int = Int.max
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var activeBytes: Int {
        state.withLock { $0.activeBytes }
    }

    func add(_ bytes: Int) {
        state.withLock { $0.activeBytes += bytes }
    }

    func release(_ bytes: Int) {
        let waiter: CheckedContinuation<Void, Never>? = state.withLock { s in
            s.activeBytes = max(0, s.activeBytes - bytes)
            if let w = s.waiter, (s.activeBytes < s.wakeThresholdBytes || s.activeBytes == 0) {
                s.waiter = nil
                s.wakeThresholdBytes = Int.max
                return w
            }
            return nil
        }
        waiter?.resume()
    }

    func waitUntilBelow(_ thresholdBytes: Int) async {
        let fast = state.withLock { s in
            Task.isCancelled || s.activeBytes == 0 || s.activeBytes < thresholdBytes
        }
        if fast { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let immediate = state.withLock { s -> Bool in
                    if Task.isCancelled || s.activeBytes == 0 || s.activeBytes < thresholdBytes {
                        return true
                    }
                    s.waiter = cont
                    s.wakeThresholdBytes = thresholdBytes
                    return false
                }
                if immediate { cont.resume() }
            }
        } onCancel: {
            let w: CheckedContinuation<Void, Never>? = self.state.withLock { s in
                let cur = s.waiter
                s.waiter = nil
                s.wakeThresholdBytes = Int.max
                return cur
            }
            w?.resume()
        }
    }
}

/// Run `operation`, giving up after `timeout` or as soon as the surrounding
/// task is cancelled.
///
/// The abandoned operation is cancelled but never awaited, so a hung iSCSI
/// call can delay nothing: the caller's in-flight slot is released immediately
/// and the task is failed back to the kernel.
private func withTimeout(_ timeout: Duration,
                         watchdog: SharedDeadlineWatchdog,
                         onAbortedBeforeStart: @escaping @Sendable () -> Void = {},
                         operation: @escaping @Sendable () async -> Void) async -> TimedExecutionOutcome {
    let race = TimeoutRace()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            race.begin(
                continuation,
                timeout: timeout,
                watchdog: watchdog,
                onAbortedBeforeStart: onAbortedBeforeStart,
                operation: operation
            )
        }
    } onCancel: {
        race.finish(.cancelled)
    }
}

// MARK: - Task servicing (deliberately outside the actor)
//
// Nothing below this line touches `DextBridge`. Everything the hot path needs
// — the link, the servicing unit, the block size, the direct session context,
// and the read-ahead cache — arrives by value, so N units really do run at once
// instead of queueing on the bridge's executor.

/// Post a completion, but only if nobody else already has.
private func postCompletion(_ link: any DextTaskTransport,
                            _ table: InFlightTable,
                            tag: UInt64,
                            slotIndex: UInt64,
                            status: UInt8,
                            dataLength: Int,
                            senseLength: Int = 0) {
    guard table.claim(tag: tag, slotHint: slotIndex) else { return }
    link.completeOne(DextTaskCompletion(
        taskTag: tag,
        slotIndex: slotIndex,
        status: status,
        dataLength: dataLength,
        senseLength: senseLength
    ))
}

/// Answer one or more tasks with CHECK CONDITION plus fixed-format sense
/// written into each claimed task's slot.
private func postFailures(_ link: any DextTaskTransport,
                          _ table: InFlightTable,
                          tasks: [FetchedTask],
                          key: UInt8,
                          asc: UInt8,
                          ascq: UInt8,
                          expectedEpoch: UInt64? = nil,
                          cacheEpoch: (() -> UInt64)? = nil) {
    var completions: [DextTaskCompletion] = []
    completions.reserveCapacity(tasks.count)
    for task in tasks {
        guard table.claim(tag: task.taskTag, slotHint: task.slotIndex) else { continue }
        // Never write sense bytes into the shared arena after an unpublish/
        // republish epoch change; posting senseLength=0 still lets the dext
        // lift any zombie quarantine cleanly without risking slot overwrite.
        let epochStale = expectedEpoch.flatMap { exp in cacheEpoch.map { $0() != exp } } ?? false
        let senseLength = epochStale
            ? 0
            : link.stageSense(slot: task.slotIndex, key: key, asc: asc, ascq: ascq)
        completions.append(DextTaskCompletion(
            taskTag: task.taskTag,
            slotIndex: task.slotIndex,
            status: SAMStatus.checkCondition,
            dataLength: 0,
            senseLength: senseLength
        ))
    }
    if !completions.isEmpty {
        link.completeBatch(completions)
    }
}

private func postFailure(_ link: any DextTaskTransport,
                         _ table: InFlightTable,
                         task: FetchedTask,
                         key: UInt8,
                         asc: UInt8,
                         ascq: UInt8,
                         expectedEpoch: UInt64? = nil,
                         cacheEpoch: (() -> UInt64)? = nil) {
    postFailures(
        link,
        table,
        tasks: [task],
        key: key,
        asc: asc,
        ascq: ascq,
        expectedEpoch: expectedEpoch,
        cacheEpoch: cacheEpoch
    )
}

private func serviceUnit(
    _ unit: DextServicingUnit,
    link: any DextTaskTransport,
    table: InFlightTable,
    sessionContext: DirectSessionContext,
    readAheadCache: SequentialReadAheadCache,
    prefetchCoordinator: PrefetchCoordinator,
    backendPermits: BackendIOPermitPool,
    writeBackErrorLatch: WriteBackErrorLatch,
    expectedEpoch: UInt64,
    cacheEpoch: @escaping @Sendable () -> UInt64,
    blockSize: Int,
    lunByteCapacity: UInt64,
    frontendReceivedNanos: UInt64,
    prePlannedRead: SequentialReadAheadCache.ReadPlan? = nil,
    preTriggeredLookahead: Bool = false
) async {
    switch unit {
    case .single(let task):
        await serviceSingle(
            task,
            link: link,
            table: table,
            sessionContext: sessionContext,
            readAheadCache: readAheadCache,
            prefetchCoordinator: prefetchCoordinator,
            backendPermits: backendPermits,
            writeBackErrorLatch: writeBackErrorLatch,
            expectedEpoch: expectedEpoch,
            cacheEpoch: cacheEpoch,
            blockSize: blockSize,
            lunByteCapacity: lunByteCapacity,
            frontendReceivedNanos: frontendReceivedNanos
        )

    case .coalescedRead(let members, let startOffset, let totalBytes, let fua):
        await serviceCoalescedRead(
            members: members,
            startOffset: startOffset,
            totalBytes: totalBytes,
            fua: fua,
            link: link,
            table: table,
            sessionContext: sessionContext,
            readAheadCache: readAheadCache,
            prefetchCoordinator: prefetchCoordinator,
            backendPermits: backendPermits,
            expectedEpoch: expectedEpoch,
            cacheEpoch: cacheEpoch,
            blockSize: blockSize,
            lunByteCapacity: lunByteCapacity,
            frontendReceivedNanos: frontendReceivedNanos,
            prePlannedRead: prePlannedRead,
            preTriggeredLookahead: preTriggeredLookahead
        )

    case .coalescedWrite(let members, _, _, let fua):
        await serviceCoalescedWrite(
            members: members,
            fua: fua,
            link: link,
            table: table,
            sessionContext: sessionContext,
            readAheadCache: readAheadCache,
            backendPermits: backendPermits,
            expectedEpoch: expectedEpoch,
            cacheEpoch: cacheEpoch,
            frontendReceivedNanos: frontendReceivedNanos
        )
    }
}

private func serviceSingle(
    _ task: FetchedTask,
    link: any DextTaskTransport,
    table: InFlightTable,
    sessionContext: DirectSessionContext,
    readAheadCache: SequentialReadAheadCache,
    prefetchCoordinator: PrefetchCoordinator,
    backendPermits: BackendIOPermitPool,
    writeBackErrorLatch: WriteBackErrorLatch,
    expectedEpoch: UInt64,
    cacheEpoch: @escaping @Sendable () -> UInt64,
    blockSize: Int,
    lunByteCapacity: UInt64,
    frontendReceivedNanos: UInt64
) async {
    do {
        switch task.opcode {
        case SCSIOpcode.testUnitReady:
            postCompletion(
                link,
                table,
                tag: task.taskTag,
                slotIndex: task.slotIndex,
                status: SAMStatus.good,
                dataLength: 0
            )

        case SCSIOpcode.synchronizeCache10, SCSIOpcode.synchronizeCache16:
            if traceTasks {
                dextLog("FLUSH tag=\(task.taskTag)")
            } else {
                DaemonLog.dextDebug("FLUSH tag=\(task.taskTag)")
            }
            if let deferredErr = writeBackErrorLatch.consume() {
                readAheadCache.invalidateAll()
                dextLog("FLUSH tag=\(task.taskTag) failing with CHECK CONDITION due to deferred write-back error: \(deferredErr)")
                postFailure(
                    link,
                    table,
                    task: task,
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascWriteError,
                    ascq: 0x00,
                    expectedEpoch: expectedEpoch,
                    cacheEpoch: cacheEpoch
                )
                return
            }
            guard await backendPermits.acquire() else { return }
            defer { backendPermits.release() }
            try await sessionContext.flushDirect(
                taskTag: task.taskTag,
                frontendReceivedNanos: frontendReceivedNanos
            )
            postCompletion(
                link,
                table,
                tag: task.taskTag,
                slotIndex: task.slotIndex,
                status: SAMStatus.good,
                dataLength: 0
            )

        case SCSIOpcode.read10, SCSIOpcode.read16:
            guard blockSize > 0 else {
                postFailure(link, table, task: task, key: SenseCode.mediumError,
                            asc: SenseCode.ascNotReady, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            guard link.isSlotValid(task.slotIndex) else {
                postFailure(link, table, task: task, key: SenseCode.mediumError,
                            asc: SenseCode.ascLBAOutOfRange, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            let (lba, blocks) = task.cdbRange(sixteenByte: task.opcode == SCSIOpcode.read16)
            guard let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize) else {
                postFailure(link, table, task: task, key: SenseCode.illegalRequest,
                            asc: SenseCode.ascLBAOutOfRange, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            let length = transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize)
            if length < span.byCDB {
                dextLog("SHORT READ lba=\(lba) cdb=\(span.byCDB)B mapped=\(task.transferLength)B — failing task \(task.taskTag)")
                postFailure(link, table, task: task, key: SenseCode.illegalRequest,
                            asc: SenseCode.ascInvalidOpcode, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            if length > 0 {
                let fua = task.cdbFUA
                let member = DextCoalescedMember(
                    task: task,
                    lba: lba,
                    blocks: blocks,
                    byteOffset: span.byteOffset,
                    length: length,
                    fua: fua
                )
                await serviceCoalescedRead(
                    members: [member],
                    startOffset: span.byteOffset,
                    totalBytes: length,
                    fua: fua,
                    link: link,
                    table: table,
                    sessionContext: sessionContext,
                    readAheadCache: readAheadCache,
                    prefetchCoordinator: prefetchCoordinator,
                    backendPermits: backendPermits,
                    expectedEpoch: expectedEpoch,
                    cacheEpoch: cacheEpoch,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity,
                    frontendReceivedNanos: frontendReceivedNanos
                )
                return
            }
            postCompletion(
                link,
                table,
                tag: task.taskTag,
                slotIndex: task.slotIndex,
                status: SAMStatus.good,
                dataLength: 0
            )

        case SCSIOpcode.write10, SCSIOpcode.write16:
            guard blockSize > 0 else {
                postFailure(link, table, task: task, key: SenseCode.mediumError,
                            asc: SenseCode.ascNotReady, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            guard link.isSlotValid(task.slotIndex) else {
                postFailure(link, table, task: task, key: SenseCode.mediumError,
                            asc: SenseCode.ascLBAOutOfRange, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            let (lba, blocks) = task.cdbRange(sixteenByte: task.opcode == SCSIOpcode.write16)
            guard let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize) else {
                postFailure(link, table, task: task, key: SenseCode.illegalRequest,
                            asc: SenseCode.ascLBAOutOfRange, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            let length = transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize)
            if length < span.byCDB {
                dextLog("SHORT WRITE lba=\(lba) cdb=\(span.byCDB)B mapped=\(task.transferLength)B — failing task \(task.taskTag)")
                postFailure(link, table, task: task, key: SenseCode.illegalRequest,
                            asc: SenseCode.ascInvalidOpcode, ascq: 0x00,
                            expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
                return
            }
            if length > 0 {
                let fua = task.cdbFUA
                let member = DextCoalescedMember(
                    task: task,
                    lba: lba,
                    blocks: blocks,
                    byteOffset: span.byteOffset,
                    length: length,
                    fua: fua
                )
                await serviceCoalescedWrite(
                    members: [member],
                    fua: fua,
                    link: link,
                    table: table,
                    sessionContext: sessionContext,
                    readAheadCache: readAheadCache,
                    backendPermits: backendPermits,
                    expectedEpoch: expectedEpoch,
                    cacheEpoch: cacheEpoch,
                    frontendReceivedNanos: frontendReceivedNanos
                )
                return
            }
            postCompletion(
                link,
                table,
                tag: task.taskTag,
                slotIndex: task.slotIndex,
                status: SAMStatus.good,
                dataLength: 0
            )

        default:
            dextLog("unsupported opcode 0x\(String(task.opcode, radix: 16)) (cdbLength \(task.cdbLength), direction \(task.direction))")
            postFailure(link, table, task: task, key: SenseCode.illegalRequest,
                        asc: SenseCode.ascInvalidOpcode, ascq: 0x00,
                        expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
        }
    } catch {
        readAheadCache.invalidateAll()
        dextLog("task \(task.taskTag) (opcode 0x\(String(task.opcode, radix: 16))) failed: \(error)")
        postFailure(link, table, task: task, key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead, ascq: 0x00,
                    expectedEpoch: expectedEpoch, cacheEpoch: cacheEpoch)
    }
}

private func completeReadMembers(
    _ members: [DextCoalescedMember],
    startOffset: UInt64,
    payload: Data,
    payloadBaseOffset: Int = 0,
    link: any DextTaskTransport,
    table: InFlightTable,
    expectedEpoch: UInt64,
    cacheEpoch: () -> UInt64
) {
    guard !members.isEmpty else { return }

    // Zero-allocation fast path for single-member reads (99% of QD=1 and 4 KiB
    // IOBreaker tasks): avoids `[UInt64]`, `[Bool]`, `[DextCoalescedMember]`,
    // and scatter-spec array allocations while still using `completeBatch`.
    if members.count == 1 {
        let member = members[0]
        let relStart = payloadBaseOffset + Int(member.byteOffset - startOffset)
        if traceTasks {
            let baseIdx = payload.startIndex
            let slice = payload[(baseIdx + relStart) ..< (baseIdx + relStart + member.length)]
            dextLog("R lba=\(member.lba) len=\(member.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(member.task.taskTag)")
        }
        guard table.claim(tag: member.task.taskTag, slotHint: member.task.slotIndex) else { return }
        if cacheEpoch() != expectedEpoch {
            link.completeOne(DextTaskCompletion(
                taskTag: member.task.taskTag,
                slotIndex: member.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: 0
            ))
            return
        }
        let copied = member.length == 0
            ? true
            : link.copySliceToSlot(
                member.task.slotIndex,
                payload: payload,
                offsetInPayload: relStart,
                length: member.length
            )
        if member.length > 0 && !copied {
            let senseLength = cacheEpoch() == expectedEpoch
                ? link.stageSense(
                    slot: member.task.slotIndex,
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead,
                    ascq: 0
                )
                : 0
            link.completeOne(DextTaskCompletion(
                taskTag: member.task.taskTag,
                slotIndex: member.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: senseLength
            ))
        } else {
            link.completeOne(DextTaskCompletion(
                taskTag: member.task.taskTag,
                slotIndex: member.task.slotIndex,
                status: SAMStatus.good,
                dataLength: member.length,
                senseLength: 0
            ))
        }
        return
    }

    let baseIdx = payload.startIndex
    if traceTasks {
        for member in members {
            let relStart = payloadBaseOffset + Int(member.byteOffset - startOffset)
            let relEnd = relStart + member.length
            let slice = payload[(baseIdx + relStart) ..< (baseIdx + relEnd)]
            dextLog("R lba=\(member.lba) len=\(member.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(member.task.taskTag)")
        }
    }

    // Claim ownership of all members in one lock acquisition BEFORE writing into
    // shared arena slots: if timeout or wind-down already claimed a `taskTag`,
    // the dext may have recycled its `slotIndex` for a newer task.
    var claimedIndices: [Int] = []
    claimedIndices.reserveCapacity(members.count)
    table.claimEach(
        count: members.count,
        tagAt: { members[$0].task.taskTag },
        slotHintAt: { members[$0].task.slotIndex }
    ) { idx in
        claimedIndices.append(idx)
    }
    guard !claimedIndices.isEmpty else { return }

    // Epoch isolation (H-DK-1): if `unpublish()` / `publish()` / `close()` ran
    // while this task was in flight (e.g. an escaped TimeoutRace task), NEVER
    // scatter stale data into the shared arena; post CHECK CONDITION (senseLen=0)
    // so the dext can safely lift any zombie quarantine without data corruption.
    if cacheEpoch() != expectedEpoch {
        var staleCompletions: [DextTaskCompletion] = []
        staleCompletions.reserveCapacity(claimedIndices.count)
        for idx in claimedIndices {
            let m = members[idx]
            staleCompletions.append(DextTaskCompletion(
                taskTag: m.task.taskTag,
                slotIndex: m.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: 0
            ))
        }
        link.completeBatch(staleCompletions)
        return
    }

    var completions: [DextTaskCompletion] = []
    completions.reserveCapacity(claimedIndices.count)
    var failedCompletionIndices: [(compIdx: Int, slot: UInt64)] = []

    link.scatterSinglePayloadToSlots(
        claimedIndices.count,
        payload: payload,
        specAt: { i in
            let m = members[claimedIndices[i]]
            return (
                slot: m.task.slotIndex,
                offsetInPayload: payloadBaseOffset + Int(m.byteOffset - startOffset),
                length: m.length
            )
        },
        onResult: { i, ok in
            let m = members[claimedIndices[i]]
            if m.length > 0 && !ok {
                failedCompletionIndices.append((completions.count, m.task.slotIndex))
                completions.append(DextTaskCompletion(
                    taskTag: m.task.taskTag,
                    slotIndex: m.task.slotIndex,
                    status: SAMStatus.checkCondition,
                    dataLength: 0,
                    senseLength: 0
                ))
            } else {
                completions.append(DextTaskCompletion(
                    taskTag: m.task.taskTag,
                    slotIndex: m.task.slotIndex,
                    status: SAMStatus.good,
                    dataLength: m.length,
                    senseLength: 0
                ))
            }
        }
    )

    if !failedCompletionIndices.isEmpty && cacheEpoch() == expectedEpoch {
        for f in failedCompletionIndices {
            let senseLength = link.stageSense(
                slot: f.slot,
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0
            )
            let old = completions[f.compIdx]
            completions[f.compIdx] = DextTaskCompletion(
                taskTag: old.taskTag,
                slotIndex: old.slotIndex,
                status: old.status,
                dataLength: old.dataLength,
                senseLength: senseLength
            )
        }
    }

    link.completeBatch(completions)
}

private struct PendingInlineReadHit {
    let members: [DextCoalescedMember]
    let startOffset: UInt64
    let payload: Data
    let payloadBaseOffset: Int
}

private struct DirectInlineReadHit {
    let task: FetchedTask
    let lba: UInt64
    let byteOffset: UInt64
    let length: Int
    let payload: Data
    let payloadOffset: Int
}

/// Zero-allocation completion path for `pump()`'s leading inline RAM read-hit
/// pre-pass where tasks never entered `InFlightTable` or `DextBatchCoalescer`.
private func completeDirectInlineReadHits(
    _ hits: [DirectInlineReadHit],
    completions: inout [DextTaskCompletion],
    link: any DextTaskTransport,
    expectedEpoch: UInt64,
    cacheEpoch: () -> UInt64
) {
    guard !hits.isEmpty else { return }
    if hits.count == 1 {
        let h = hits[0]
        if traceTasks {
            let baseIdx = h.payload.startIndex
            let slice = h.payload[(baseIdx + h.payloadOffset) ..< (baseIdx + h.payloadOffset + h.length)]
            dextLog("R lba=\(h.lba) len=\(h.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(h.task.taskTag)")
        }
        if cacheEpoch() != expectedEpoch {
            link.completeOne(DextTaskCompletion(
                taskTag: h.task.taskTag,
                slotIndex: h.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: 0
            ))
            return
        }
        let copied = h.length == 0
            ? true
            : link.copySliceToSlot(
                h.task.slotIndex,
                payload: h.payload,
                offsetInPayload: h.payloadOffset,
                length: h.length
            )
        if h.length > 0 && !copied {
            let senseLength = cacheEpoch() == expectedEpoch
                ? link.stageSense(
                    slot: h.task.slotIndex,
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead,
                    ascq: 0
                )
                : 0
            link.completeOne(DextTaskCompletion(
                taskTag: h.task.taskTag,
                slotIndex: h.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: senseLength
            ))
        } else {
            link.completeOne(DextTaskCompletion(
                taskTag: h.task.taskTag,
                slotIndex: h.task.slotIndex,
                status: SAMStatus.good,
                dataLength: h.length,
                senseLength: 0
            ))
        }
        return
    }

    completions.removeAll(keepingCapacity: true)
    if cacheEpoch() != expectedEpoch {
        for h in hits {
            completions.append(DextTaskCompletion(
                taskTag: h.task.taskTag,
                slotIndex: h.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: 0
            ))
        }
        link.completeBatch(completions)
        return
    }

    var failedCompletionIndices: [(compIdx: Int, slot: UInt64)] = []
    link.copyMultiToSlots(
        hits.count,
        specAt: { i in
            let h = hits[i]
            if traceTasks {
                let baseIdx = h.payload.startIndex
                let slice = h.payload[(baseIdx + h.payloadOffset) ..< (baseIdx + h.payloadOffset + h.length)]
                dextLog("R lba=\(h.lba) len=\(h.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(h.task.taskTag)")
            }
            return (
                slot: h.task.slotIndex,
                payload: h.payload,
                offsetInPayload: h.payloadOffset,
                length: h.length
            )
        },
        onResult: { i, ok in
            let h = hits[i]
            if h.length > 0 && !ok {
                failedCompletionIndices.append((completions.count, h.task.slotIndex))
                completions.append(DextTaskCompletion(
                    taskTag: h.task.taskTag,
                    slotIndex: h.task.slotIndex,
                    status: SAMStatus.checkCondition,
                    dataLength: 0,
                    senseLength: 0
                ))
            } else {
                completions.append(DextTaskCompletion(
                    taskTag: h.task.taskTag,
                    slotIndex: h.task.slotIndex,
                    status: SAMStatus.good,
                    dataLength: h.length,
                    senseLength: 0
                ))
            }
        }
    )

    if !failedCompletionIndices.isEmpty && cacheEpoch() == expectedEpoch {
        for f in failedCompletionIndices {
            let senseLength = link.stageSense(
                slot: f.slot,
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0
            )
            let old = completions[f.compIdx]
            completions[f.compIdx] = DextTaskCompletion(
                taskTag: old.taskTag,
                slotIndex: old.slotIndex,
                status: old.status,
                dataLength: old.dataLength,
                senseLength: senseLength
            )
        }
    }

    link.completeBatch(completions)
}

/// Completes a whole batch of inline read-ahead / page-fill cache hits owned
/// exclusively by `pump()` (when `table == nil`) or tracked in `InFlightTable`,
/// using one `DextLink` arena lease, one epoch check, and one `link.completeBatch`.
private func completeInlineReadHitsBatch(
    _ hits: [PendingInlineReadHit],
    link: any DextTaskTransport,
    table: InFlightTable?,
    expectedEpoch: UInt64,
    cacheEpoch: () -> UInt64
) {
    guard !hits.isEmpty else { return }
    if hits.count == 1 && hits[0].members.count == 1 {
        let h = hits[0]
        if let table {
            completeReadMembers(
                h.members,
                startOffset: h.startOffset,
                payload: h.payload,
                payloadBaseOffset: h.payloadBaseOffset,
                link: link,
                table: table,
                expectedEpoch: expectedEpoch,
                cacheEpoch: cacheEpoch
            )
            return
        }
        let m = h.members[0]
        var scratch: [DextTaskCompletion] = []
        completeDirectInlineReadHits(
            [DirectInlineReadHit(
                task: m.task,
                lba: m.lba,
                byteOffset: m.byteOffset,
                length: m.length,
                payload: h.payload,
                payloadOffset: h.payloadBaseOffset + Int(m.byteOffset - h.startOffset)
            )],
            completions: &scratch,
            link: link,
            expectedEpoch: expectedEpoch,
            cacheEpoch: cacheEpoch
        )
        return
    }

    var totalMembers = 0
    for h in hits { totalMembers += h.members.count }
    guard totalMembers > 0 else { return }

    var claimedRefs: [(hitIdx: Int, memberIdx: Int)] = []
    claimedRefs.reserveCapacity(totalMembers)
    if let table {
        table.withClaimLock { claimTag in
            for hitIdx in 0 ..< hits.count {
                let members = hits[hitIdx].members
                for memberIdx in 0 ..< members.count {
                    let m = members[memberIdx]
                    if claimTag(m.task.taskTag, m.task.slotIndex) {
                        claimedRefs.append((hitIdx, memberIdx))
                    }
                }
            }
        }
    } else {
        for hitIdx in 0 ..< hits.count {
            let members = hits[hitIdx].members
            for memberIdx in 0 ..< members.count {
                claimedRefs.append((hitIdx, memberIdx))
            }
        }
    }
    guard !claimedRefs.isEmpty else { return }

    var completions: [DextTaskCompletion] = []
    completions.reserveCapacity(claimedRefs.count)

    if cacheEpoch() != expectedEpoch {
        for ref in claimedRefs {
            let m = hits[ref.hitIdx].members[ref.memberIdx]
            completions.append(DextTaskCompletion(
                taskTag: m.task.taskTag,
                slotIndex: m.task.slotIndex,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: 0
            ))
        }
        link.completeBatch(completions)
        return
    }

    var failedCompletionIndices: [(compIdx: Int, slot: UInt64)] = []
    link.copyMultiToSlots(
        claimedRefs.count,
        specAt: { i in
            let ref = claimedRefs[i]
            let h = hits[ref.hitIdx]
            let m = h.members[ref.memberIdx]
            let relStart = h.payloadBaseOffset + Int(m.byteOffset - h.startOffset)
            if traceTasks {
                let baseIdx = h.payload.startIndex
                let slice = h.payload[(baseIdx + relStart) ..< (baseIdx + relStart + m.length)]
                dextLog("R lba=\(m.lba) len=\(m.length) got=\(slice.count) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(m.task.taskTag)")
            }
            return (
                slot: m.task.slotIndex,
                payload: h.payload,
                offsetInPayload: relStart,
                length: m.length
            )
        },
        onResult: { i, ok in
            let ref = claimedRefs[i]
            let m = hits[ref.hitIdx].members[ref.memberIdx]
            if m.length > 0 && !ok {
                failedCompletionIndices.append((completions.count, m.task.slotIndex))
                completions.append(DextTaskCompletion(
                    taskTag: m.task.taskTag,
                    slotIndex: m.task.slotIndex,
                    status: SAMStatus.checkCondition,
                    dataLength: 0,
                    senseLength: 0
                ))
            } else {
                completions.append(DextTaskCompletion(
                    taskTag: m.task.taskTag,
                    slotIndex: m.task.slotIndex,
                    status: SAMStatus.good,
                    dataLength: m.length,
                    senseLength: 0
                ))
            }
        }
    )

    if !failedCompletionIndices.isEmpty && cacheEpoch() == expectedEpoch {
        for f in failedCompletionIndices {
            let senseLength = link.stageSense(
                slot: f.slot,
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0
            )
            let old = completions[f.compIdx]
            completions[f.compIdx] = DextTaskCompletion(
                taskTag: old.taskTag,
                slotIndex: old.slotIndex,
                status: old.status,
                dataLength: old.dataLength,
                senseLength: senseLength
            )
        }
    }

    if !completions.isEmpty {
        link.completeBatch(completions)
    }
}

private func serviceCoalescedRead(
    members: [DextCoalescedMember],
    startOffset: UInt64,
    totalBytes: Int,
    fua: Bool,
    link: any DextTaskTransport,
    table: InFlightTable,
    sessionContext: DirectSessionContext,
    readAheadCache: SequentialReadAheadCache,
    prefetchCoordinator: PrefetchCoordinator,
    backendPermits: BackendIOPermitPool,
    expectedEpoch: UInt64,
    cacheEpoch: @escaping @Sendable () -> UInt64,
    blockSize: Int,
    lunByteCapacity: UInt64,
    frontendReceivedNanos: UInt64,
    prePlannedRead: SequentialReadAheadCache.ReadPlan? = nil,
    preTriggeredLookahead: Bool = false
) async {
    let epochSnap = expectedEpoch
    let genSnap = sessionContext.currentGenerationSnapshot()

    let plan: SequentialReadAheadCache.ReadPlan
    var didTriggerLookahead = preTriggeredLookahead

    if let prePlannedRead {
        plan = prePlannedRead
    } else if fua {
        readAheadCache.invalidateByteRange(offset: startOffset, length: totalBytes)
        plan = SequentialReadAheadCache.ReadPlan(
            fetchOffset: startOffset,
            fetchLength: totalBytes,
            shouldCacheWindow: false,
            sequentialConfirmed: false,
            recommendedLookaheadDepth: 0,
            expectedMutationToken: 0,
            epoch: epochSnap
        )
    } else {
        // Atomic lookup -> in-flight deduplication -> planRead under one lock so
        // concurrent sibling tasks never slip through a TOCTOU gap and issue
        // duplicate 4 KiB backend reads for an already in-flight window.
        let action = await readAheadCache.acquireReadAction(
            offset: startOffset,
            length: totalBytes,
            membersCount: members.count,
            blockSize: blockSize,
            lunByteCapacity: lunByteCapacity,
            currentGeneration: genSnap,
            currentEpoch: epochSnap,
            maxTransferBytes: sessionContext.maxCoalesceBytes
        )
        switch action {
        case .cacheHit(let hit):
            let gen: UInt64
            if let genSnap {
                gen = genSnap
            } else {
                gen = await sessionContext.resolveConnectionGeneration()
            }
            sessionContext.recordServedFromReadAheadCacheMapped(
                members,
                connectionGeneration: gen,
                frontendReceivedNanos: frontendReceivedNanos
            ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
            completeReadMembers(
                members,
                startOffset: startOffset,
                payload: hit.baseData,
                payloadBaseOffset: hit.sliceOffset,
                link: link,
                table: table,
                expectedEpoch: epochSnap,
                cacheEpoch: cacheEpoch
            )
            if let horizon = hit.triggerLookaheadAfter, hit.recommendedLookaheadDepth > 0 {
                prefetchCoordinator.triggerLookahead(
                    afterOffset: horizon,
                    requestedDepth: hit.recommendedLookaheadDepth,
                    backendPermits: backendPermits,
                    readAheadCache: readAheadCache,
                    sessionContext: sessionContext,
                    cacheEpoch: cacheEpoch,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity
                )
            }
            return

        case .inFlightHit(let infHit):
            sessionContext.recordServedFromReadAheadCacheMapped(
                members,
                connectionGeneration: infHit.generation,
                frontendReceivedNanos: frontendReceivedNanos
            ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
            completeReadMembers(
                members,
                startOffset: startOffset,
                payload: infHit.baseData,
                payloadBaseOffset: infHit.sliceOffset,
                link: link,
                table: table,
                expectedEpoch: epochSnap,
                cacheEpoch: cacheEpoch
            )
            if let horizon = infHit.triggerLookaheadAfter, infHit.recommendedLookaheadDepth > 0 {
                prefetchCoordinator.triggerLookahead(
                    afterOffset: horizon,
                    requestedDepth: infHit.recommendedLookaheadDepth,
                    backendPermits: backendPermits,
                    readAheadCache: readAheadCache,
                    sessionContext: sessionContext,
                    cacheEpoch: cacheEpoch,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity
                )
            }
            return

        case .fetch(let fetchedPlan):
            plan = fetchedPlan
        }
    }

    var inFlightWindowResolved = false
    defer {
        if !inFlightWindowResolved, let wid = plan.inFlightWindowID {
            readAheadCache.abortInFlightWindow(id: wid)
        }
    }

    guard await backendPermits.acquire() else { return }

    // Pipeline upcoming lookahead windows only when gradual ramp-up recommends
    // lookahead depth > 0 and backend permits still have headroom.
    if !didTriggerLookahead && !fua && plan.sequentialConfirmed && plan.recommendedLookaheadDepth > 0 {
        let (afterOff, overflow) = startOffset.addingReportingOverflow(UInt64(plan.fetchLength))
        if !overflow {
            didTriggerLookahead = true
            prefetchCoordinator.triggerLookahead(
                afterOffset: afterOff,
                requestedDepth: plan.recommendedLookaheadDepth,
                backendPermits: backendPermits,
                readAheadCache: readAheadCache,
                sessionContext: sessionContext,
                cacheEpoch: cacheEpoch,
                blockSize: blockSize,
                lunByteCapacity: lunByteCapacity
            )
        }
    }

    do {
        var fetchedData: Data
        var generation: UInt64
        var directCompletion: SequentialReadAheadCache.DirectWindowCompletion? = nil
        do {
            defer { backendPermits.release() }
            if plan.fetchLength > totalBytes {
                do {
                    let res = try await sessionContext.readDirectMapped(
                        offset: startOffset,
                        length: plan.fetchLength,
                        fua: fua,
                        items: members,
                        recordCacheMiss: !fua,
                        frontendReceivedNanos: frontendReceivedNanos
                    ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                    if res.data.count == plan.fetchLength {
                        fetchedData = res.data.startIndex == 0 ? res.data : Data(res.data)
                        generation = res.generation
                        if plan.shouldCacheWindow {
                            if let wid = plan.inFlightWindowID {
                                inFlightWindowResolved = true
                                directCompletion = readAheadCache.completeInFlightWindowReturningDirect(
                                    id: wid,
                                    storedData: fetchedData,
                                    generation: generation,
                                    markLookaheadTriggered: didTriggerLookahead
                                )
                            } else {
                                readAheadCache.store(
                                    offset: startOffset,
                                    data: fetchedData,
                                    expectedMutationToken: plan.expectedMutationToken,
                                    generation: generation,
                                    epoch: plan.epoch,
                                    markLookaheadTriggered: didTriggerLookahead,
                                    demandBytes: totalBytes,
                                    isPageFill: plan.isPageFill
                                )
                            }
                        }
                    } else {
                        // Short speculative read: abort in-flight registration and fall back to exact range.
                        if let wid = plan.inFlightWindowID {
                            inFlightWindowResolved = true
                            readAheadCache.abortInFlightWindow(id: wid)
                        }
                        readAheadCache.invalidateAll()
                        let exact = try await sessionContext.readDirectMapped(
                            offset: startOffset,
                            length: totalBytes,
                            fua: fua,
                            items: members,
                            recordCacheMiss: false,
                            recordRequestCounters: false,
                            frontendReceivedNanos: frontendReceivedNanos
                        ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                        fetchedData = exact.data
                        generation = exact.generation
                    }
                } catch {
                    // Never fail a valid caller read due to a fault in speculative LBA lookahead.
                    if let wid = plan.inFlightWindowID {
                        inFlightWindowResolved = true
                        readAheadCache.abortInFlightWindow(id: wid)
                    }
                    readAheadCache.invalidateAll()
                    let exact = try await sessionContext.readDirectMapped(
                        offset: startOffset,
                        length: totalBytes,
                        fua: fua,
                        items: members,
                        recordCacheMiss: false,
                        recordRequestCounters: false,
                        frontendReceivedNanos: frontendReceivedNanos
                    ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                    fetchedData = exact.data
                    generation = exact.generation
                }
            } else {
                let exact = try await sessionContext.readDirectMapped(
                    offset: startOffset,
                    length: totalBytes,
                    fua: fua,
                    items: members,
                    recordCacheMiss: !fua,
                    frontendReceivedNanos: frontendReceivedNanos
                ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                fetchedData = exact.data
                generation = exact.generation
            }
        }

        // Fuse leader completion + all direct in-flight waiters into ONE
        // `InFlightTable` claim, ONE `DextLink` arena lease, and ONE `completeBatch`.
        if let directComp = directCompletion, !directComp.directWaiters.isEmpty {
            directComp.directWaiters[0].sink.completeBatch(
                directComp.directWaiters,
                windowOffset: directComp.windowOffset,
                payload: fetchedData,
                generation: generation,
                lookaheadHorizon: directComp.lookaheadHorizon,
                lookaheadDepth: directComp.lookaheadDepth,
                extraLeaderMembers: members,
                extraLeaderStartOffset: startOffset,
                extraLeaderEpoch: epochSnap
            )
            return
        }

        guard fetchedData.count >= totalBytes else {
            readAheadCache.invalidateAll()
            dextLog("short backend READ: expected \(totalBytes), received \(fetchedData.count)")
            postFailures(
                link,
                table,
                tasks: members.map(\.task),
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0x00,
                expectedEpoch: epochSnap,
                cacheEpoch: cacheEpoch
            )
            return
        }

        completeReadMembers(
            members,
            startOffset: startOffset,
            payload: fetchedData,
            link: link,
            table: table,
            expectedEpoch: epochSnap,
            cacheEpoch: cacheEpoch
        )
    } catch {
        readAheadCache.invalidateAll()
        dextLog("coalesced READ at offset \(startOffset) (\(totalBytes)B, \(members.count) task(s)) failed: \(error)")
        postFailures(
            link,
            table,
            tasks: members.map(\.task),
            key: SenseCode.mediumError,
            asc: SenseCode.ascUnrecoveredRead,
            ascq: 0x00,
            expectedEpoch: epochSnap,
            cacheEpoch: cacheEpoch
        )
    }
}

private func serviceCoalescedWrite(
    members: [DextCoalescedMember],
    fua: Bool,
    link: any DextTaskTransport,
    table: InFlightTable,
    sessionContext: DirectSessionContext,
    readAheadCache: SequentialReadAheadCache,
    backendPermits: BackendIOPermitPool,
    expectedEpoch: UInt64,
    cacheEpoch: @escaping @Sendable () -> UInt64,
    frontendReceivedNanos: UInt64
) async {
    guard !members.isEmpty else { return }

    // Fast path for single-member writes (100% of random 4 KiB and FUA writes):
    // skips multi-member outcome arrays, duplicate table lookups, and 1-item array boxing.
    if members.count == 1 {
        let m = members[0]
        enum SingleCopyResult {
            case copied(Data)
            case faulted
            case alreadyClaimed
        }
        let copyResult: SingleCopyResult = table.withActiveSlot(tag: m.task.taskTag, slotHint: m.task.slotIndex) { slot in
            guard let buf = link.copyFromSlot(slot, length: m.length), buf.count == m.length else {
                return .faulted
            }
            return .copied(buf)
        } ?? .alreadyClaimed

        switch copyResult {
        case .alreadyClaimed:
            return
        case .faulted:
            readAheadCache.invalidateAll()
            postFailure(
                link,
                table,
                task: m.task,
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0x00,
                expectedEpoch: expectedEpoch,
                cacheEpoch: cacheEpoch
            )
            return
        case .copied(let payload):
            guard await backendPermits.acquire() else { return }
            do {
                do {
                    defer { backendPermits.release() }
                    try await sessionContext.writeDirectSingle(
                        offset: m.byteOffset,
                        data: payload,
                        cdbFUA: fua,
                        taskTag: m.task.taskTag,
                        itemOffset: m.byteOffset,
                        itemLength: m.length,
                        frontendReceivedNanos: frontendReceivedNanos
                    )
                }
                if traceTasks {
                    let fuaTag = fua ? " FUA" : ""
                    dextLog("W lba=\(m.lba) len=\(m.length) crc=\(String(format: "%08x", CRC32C.checksum(payload))) tag=\(m.task.taskTag)\(fuaTag)")
                }
                if table.claim(tag: m.task.taskTag, slotHint: m.task.slotIndex) {
                    link.completeOne(DextTaskCompletion(
                        taskTag: m.task.taskTag,
                        slotIndex: m.task.slotIndex,
                        status: SAMStatus.good,
                        dataLength: m.length,
                        senseLength: 0
                    ))
                }
            } catch {
                readAheadCache.invalidateAll()
                dextLog("coalesced WRITE at offset \(m.byteOffset) (\(payload.count)B, 1 task(s)) failed: \(error)")
                postFailure(
                    link,
                    table,
                    task: m.task,
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead,
                    ascq: 0x00,
                    expectedEpoch: expectedEpoch,
                    cacheEpoch: cacheEpoch
                )
            }
            return
        }
    }

    let expectedTotal = members.reduce(0) { $0 + $1.length }

    // Gather all active member payloads under ONE `InFlightTable` lock and ONE
    // `DextLink` connection lease without allocating intermediate tag/slot/spec arrays.
    enum MemberCopyOutcome {
        case copied
        case faulted
        case alreadyClaimed
    }

    var gatheredBuffer = Data()
    gatheredBuffer.reserveCapacity(expectedTotal)
    var allCopied = true
    var outcomes: [MemberCopyOutcome] = Array(repeating: .alreadyClaimed, count: members.count)

    table.withLockedActiveLookup { lookupSlot in
        link.visitSlots(
            members.count,
            specAt: { idx in
                let m = members[idx]
                guard let slot = lookupSlot(m.task.taskTag, m.task.slotIndex) else {
                    return (slot: UInt64.max, length: -1)
                }
                return (slot: slot, length: m.length)
            },
            body: { idx, rawBuf in
                let m = members[idx]
                guard lookupSlot(m.task.taskTag, m.task.slotIndex) != nil else {
                    allCopied = false
                    outcomes[idx] = .alreadyClaimed
                    return
                }
                guard let rawBuf, rawBuf.count == m.length else {
                    allCopied = false
                    outcomes[idx] = .faulted
                    return
                }
                if m.length > 0, let base = rawBuf.baseAddress {
                    gatheredBuffer.append(base.assumingMemoryBound(to: UInt8.self), count: m.length)
                }
                outcomes[idx] = .copied
            }
        )
    }

    func dispatchWriteSubRun(_ stagedMembers: [DextCoalescedMember], _ stagedData: Data) async {
        guard !stagedMembers.isEmpty else { return }
        let subOffset = stagedMembers[0].byteOffset
        guard await backendPermits.acquire() else { return }
        do {
            do {
                defer { backendPermits.release() }
                try await sessionContext.writeDirectMapped(
                    offset: subOffset,
                    data: stagedData,
                    cdbFUA: fua,
                    items: stagedMembers,
                    frontendReceivedNanos: frontendReceivedNanos
                ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
            }
            if traceTasks {
                let fuaTag = fua ? " FUA" : ""
                let base = stagedData.startIndex
                var rel = 0
                for m in stagedMembers {
                    let slice = stagedData[(base + rel) ..< (base + rel + m.length)]
                    dextLog("W lba=\(m.lba) len=\(m.length) crc=\(String(format: "%08x", CRC32C.checksum(slice))) tag=\(m.task.taskTag)\(fuaTag)")
                    rel += m.length
                }
            }
            if stagedMembers.count == 1 {
                let m = stagedMembers[0]
                if table.claim(tag: m.task.taskTag, slotHint: m.task.slotIndex) {
                    link.completeOne(DextTaskCompletion(
                        taskTag: m.task.taskTag,
                        slotIndex: m.task.slotIndex,
                        status: SAMStatus.good,
                        dataLength: m.length,
                        senseLength: 0
                    ))
                }
            } else {
                var completions: [DextTaskCompletion] = []
                completions.reserveCapacity(stagedMembers.count)
                table.claimEach(
                    count: stagedMembers.count,
                    tagAt: { stagedMembers[$0].task.taskTag },
                    slotHintAt: { stagedMembers[$0].task.slotIndex }
                ) { idx in
                    let m = stagedMembers[idx]
                    completions.append(DextTaskCompletion(
                        taskTag: m.task.taskTag,
                        slotIndex: m.task.slotIndex,
                        status: SAMStatus.good,
                        dataLength: m.length,
                        senseLength: 0
                    ))
                }
                if !completions.isEmpty {
                    link.completeBatch(completions)
                }
            }
        } catch {
            readAheadCache.invalidateAll()
            dextLog("coalesced WRITE at offset \(subOffset) (\(stagedData.count)B, \(stagedMembers.count) task(s)) failed: \(error)")
            postFailures(
                link,
                table,
                tasks: stagedMembers.map(\.task),
                key: SenseCode.mediumError,
                asc: SenseCode.ascUnrecoveredRead,
                ascq: 0x00,
                expectedEpoch: expectedEpoch,
                cacheEpoch: cacheEpoch
            )
        }
    }

    // Normal zero-copy fast path: every member slot succeeded in one contiguous buffer.
    if allCopied && gatheredBuffer.count == expectedTotal {
        await dispatchWriteSubRun(members, gatheredBuffer)
        return
    }

    // Fault-isolation path: flush contiguous `.copied` sub-runs and fail `.faulted` slots.
    let bufBase = gatheredBuffer.startIndex
    var bufCursor = 0
    var runStartInBuf = 0
    var runByteLen = 0
    var runMembers: [DextCoalescedMember] = []
    var copyFaultTasks: [FetchedTask] = []

    for (idx, member) in members.enumerated() {
        switch outcomes[idx] {
        case .copied:
            if runMembers.isEmpty {
                runStartInBuf = bufCursor
                runByteLen = 0
            }
            runMembers.append(member)
            runByteLen += member.length
            bufCursor += member.length

        case .faulted:
            copyFaultTasks.append(member.task)
            if !runMembers.isEmpty {
                let subData = Data(gatheredBuffer[(bufBase + runStartInBuf) ..< (bufBase + runStartInBuf + runByteLen)])
                let subMembers = runMembers
                runMembers.removeAll(keepingCapacity: true)
                runByteLen = 0
                await dispatchWriteSubRun(subMembers, subData)
            }

        case .alreadyClaimed:
            if !runMembers.isEmpty {
                let subData = Data(gatheredBuffer[(bufBase + runStartInBuf) ..< (bufBase + runStartInBuf + runByteLen)])
                let subMembers = runMembers
                runMembers.removeAll(keepingCapacity: true)
                runByteLen = 0
                await dispatchWriteSubRun(subMembers, subData)
            }
        }
    }

    if !runMembers.isEmpty {
        let subData = Data(gatheredBuffer[(bufBase + runStartInBuf) ..< (bufBase + runStartInBuf + runByteLen)])
        await dispatchWriteSubRun(runMembers, subData)
    }

    if !copyFaultTasks.isEmpty {
        readAheadCache.invalidateAll()
        postFailures(
            link,
            table,
            tasks: copyFaultTasks,
            key: SenseCode.mediumError,
            asc: SenseCode.ascUnrecoveredRead,
            ascq: 0x00,
            expectedEpoch: expectedEpoch,
            cacheEpoch: cacheEpoch
        )
    }
}

// MARK: - The pump

/// Fetch tasks in batches from the dext, coalesce contiguous block runs up to
/// `maxCoalesceBytes` (`256 KiB`), and service up to `maxInFlight` units at once.
///
/// A free function, not an actor method, on purpose: `withTaskGroup` and every
/// child it spawns start with no actor context at all, and `DirectSessionContext`
/// dispatches directly to `BlockDeviceBackend` without hopping through `DaemonCore`
/// or `BlockStorageEngine`.
private func pump(link: any DextTaskTransport,
                  sessionContext: DirectSessionContext,
                  readAheadCache: SequentialReadAheadCache,
                  stopSignal: GracefulStopSignal,
                  cacheEpoch: @escaping @Sendable () -> UInt64,
                  blockSize: Int,
                  lunByteCapacity: UInt64,
                  maxInFlight: Int,
                  prefetchWindowDepth: Int,
                  taskTimeout: Duration) async {
    let table = InFlightTable()
    let gate = OrderingGate()
    let frontendLimit = max(maxInFlight, DextWireABI.ringSlotCount)
    let backendPermits = BackendIOPermitPool(limit: maxInFlight)
    let watchdog = SharedDeadlineWatchdog()
    defer { watchdog.shutdown() }
    let taskTracker = PumpTaskTracker(frontendLimit: frontendLimit, watchdog: watchdog)
    let wbBudget = WriteBackBudgetTracker()
    let prefetchCoordinator = PrefetchCoordinator(
        depth: prefetchWindowDepth,
        watchdog: watchdog,
        taskTimeout: taskTimeout
    )
    let directWaiterSink = DirectWaiterSink(
        link: link,
        table: table,
        gate: gate,
        sessionContext: sessionContext,
        readAheadCache: readAheadCache,
        prefetchCoordinator: prefetchCoordinator,
        backendPermits: backendPermits,
        watchdog: watchdog,
        cacheEpoch: cacheEpoch,
        blockSize: blockSize,
        lunByteCapacity: lunByteCapacity
    )
    stopSignal.setHandler { link.signalWakeup() }
    defer { stopSignal.setHandler(nil) }

    let maxCoalesceBytes = sessionContext.maxCoalesceBytes
    let writeBackErrorLatch = WriteBackErrorLatch()
    var writeBackCoalescer = DextWriteBackCoalescer(
        config: DextWriteBackCoalescer.Config(maxCoalesceBytes: maxCoalesceBytes)
    )
    var consecutiveFetchFailures = 0
    var emptyPolls = 0
    var emptySpinStartNanos: UInt64 = 0
    var lastBatchCount = 0
    var activeStreak = 0

    // Reusable per-pump scratch buffers (eliminates per-batch heap allocations).
    struct StageCandidate {
        let task: FetchedTask
        let byteOffset: UInt64
        let length: Int
    }
    struct InlineReadCandidate {
        let task: FetchedTask
        let lba: UInt64
        let byteOffset: UInt64
        let length: Int
    }
    var passthroughBatch: [FetchedTask] = []
    passthroughBatch.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var earlyCompletions: [DextTaskCompletion] = []
    earlyCompletions.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var inlineCompletions: [DextTaskCompletion] = []
    inlineCompletions.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var stageRun: [StageCandidate] = []
    stageRun.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var stagedCandidates: [StageCandidate] = []
    stagedCandidates.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var stagedRanges: [Range<UInt64>] = []
    stagedRanges.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var inlineReadCands: [InlineReadCandidate] = []
    inlineReadCands.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var inlineDirectHits: [DirectInlineReadHit] = []
    inlineDirectHits.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var inlineLookaheads: [(horizon: UInt64, depth: Int)] = []
    inlineLookaheads.reserveCapacity(8)
    var pendingInlineHits: [PendingInlineReadHit] = []
    pendingInlineHits.reserveCapacity(DextWireABI.batchMaxItems * 2)
    var strideRunPages: [Int] = []
    strideRunPages.reserveCapacity(DextWireABI.batchMaxItems * 2)

    // Unowned tail of the current fetched batch so abnormal cancel/exit parks
    // every fetched task into `InFlightTable` before `table.drain()`.
    var unownedBatch: [FetchedTask] = []
    var unownedBatchStart = 0
    var unownedBatchEpoch: UInt64 = 0

    func dispatchWriteBackUnits(_ units: [DextWriteBackFlushUnit]) async -> Bool {
        for unit in units {
            if Task.isCancelled { return false }
            if taskTracker.isAtCapacity {
                guard await taskTracker.waitForCapacity() else { return false }
            }
            if Task.isCancelled { return false }

            let unitBytes = unit.data.count
            let mutationID = readAheadCache.beginMutation(.byteRange(unit.startOffset ..< unit.endOffset))
            let (ticket, preAdmitted) = gate.enqueueReturningAdmitted(unit.lbaRange, isWriteOrBarrier: true)
            wbBudget.add(unitBytes)

            let releaseAdmission: @Sendable () -> Void = {
                readAheadCache.endMutation(mutationID)
                gate.release(ticket)
            }
            let spawned = taskTracker.spawn(
                timeout: taskTimeout,
                onAbortedBeforeStart: releaseAdmission,
                onTimeout: {
                    readAheadCache.invalidateAll()
                    writeBackErrorLatch.record("write-back timeout (\(taskTimeout)) at offset=\(unit.startOffset) len=\(unitBytes)")
                    dextLog("write-back flush timeout (\(taskTimeout)) at offset \(unit.startOffset) (\(unitBytes)B)")
                },
                onCancel: {
                    readAheadCache.invalidateAll()
                    writeBackErrorLatch.record("write-back cancelled at offset=\(unit.startOffset) len=\(unitBytes)")
                },
                onFinish: {
                    wbBudget.release(unitBytes)
                }
            ) {
                defer { releaseAdmission() }
                if !preAdmitted {
                    guard await gate.admitted(ticket) else { return }
                }
                guard await backendPermits.acquire() else { return }
                defer { backendPermits.release() }
                do {
                    try await sessionContext.writeDirectMapped(
                        offset: unit.startOffset,
                        data: unit.data,
                        cdbFUA: false,
                        items: unit.items,
                        frontendReceivedNanos: unit.frontendReceivedNanos
                    ) { (taskTag: $0.taskTag, offset: $0.offset, length: $0.length) }
                } catch {
                    readAheadCache.invalidateAll()
                    writeBackErrorLatch.record("write-back offset=\(unit.startOffset) len=\(unitBytes): \(error)")
                    dextLog("write-back flush at offset \(unit.startOffset) (\(unitBytes)B, \(unit.items.count) write(s)) failed: \(error)")
                }
            }
            if !spawned { return false }
        }
        return true
    }

    func dispatchUnits(
        _ units: [DextServicingUnit],
        unitEpoch: UInt64,
        frontendReceivedNanos: UInt64,
        batchFetchedAt: ContinuousClock.Instant
    ) async -> Bool {
        // Backward pass to detect macOS 27.2 IOBreaker 16 KiB page-strided
        // (or contiguous) sequential read bursts already present in this batch.
        strideRunPages.removeAll(keepingCapacity: true)
        if units.count >= 2 {
            strideRunPages.append(contentsOf: repeatElement(0, count: units.count))
            for idx in stride(from: units.count - 1, through: 0, by: -1) {
                guard case .coalescedRead(_, let off, let len, let fua) = units[idx], !fua else {
                    continue
                }
                var count = 1
                if idx + 1 < units.count,
                   case .coalescedRead(_, let nextOff, _, let nextFua) = units[idx + 1],
                   !nextFua,
                   (nextOff == off &+ 16_384 || nextOff == off &+ UInt64(len)) {
                    count = 1 + strideRunPages[idx + 1]
                }
                strideRunPages[idx] = count
            }
        }

        pendingInlineHits.removeAll(keepingCapacity: true)
        var pendingInlineGen: UInt64 = 0
        var pendingInlineAllSingleMember = true

        func flushInlineReadHits() {
            guard !pendingInlineHits.isEmpty else { return }
            completeInlineReadHitsBatch(
                pendingInlineHits,
                link: link,
                table: nil,
                expectedEpoch: unitEpoch,
                cacheEpoch: cacheEpoch
            )
            if pendingInlineAllSingleMember {
                if pendingInlineHits.count == 1 {
                    let m = pendingInlineHits[0].members[0]
                    sessionContext.recordServedFromReadAheadCacheSingle(
                        taskTag: m.task.taskTag,
                        offset: m.byteOffset,
                        length: m.length,
                        connectionGeneration: pendingInlineGen,
                        frontendReceivedNanos: frontendReceivedNanos
                    )
                } else {
                    sessionContext.recordServedFromReadAheadCacheMapped(
                        pendingInlineHits,
                        connectionGeneration: pendingInlineGen,
                        frontendReceivedNanos: frontendReceivedNanos
                    ) { h in
                        let m = h.members[0]
                        return (taskTag: m.task.taskTag, offset: m.byteOffset, length: m.length)
                    }
                }
            } else {
                for h in pendingInlineHits {
                    sessionContext.recordServedFromReadAheadCacheMapped(
                        h.members,
                        connectionGeneration: pendingInlineGen,
                        frontendReceivedNanos: frontendReceivedNanos
                    ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                }
            }
            pendingInlineHits.removeAll(keepingCapacity: true)
            pendingInlineAllSingleMember = true
        }

        func appendInlineHit(
            members: [DextCoalescedMember],
            startOffset: UInt64,
            hit: SequentialReadAheadCache.LookupHit,
            generation: UInt64
        ) {
            if !pendingInlineHits.isEmpty && pendingInlineGen != generation {
                flushInlineReadHits()
            }
            pendingInlineGen = generation
            if members.count != 1 {
                pendingInlineAllSingleMember = false
            }
            pendingInlineHits.append(PendingInlineReadHit(
                members: members,
                startOffset: startOffset,
                payload: hit.baseData,
                payloadBaseOffset: hit.sliceOffset
            ))
            if let horizon = hit.triggerLookaheadAfter, hit.recommendedLookaheadDepth > 0 {
                prefetchCoordinator.triggerLookahead(
                    afterOffset: horizon,
                    requestedDepth: hit.recommendedLookaheadDepth,
                    backendPermits: backendPermits,
                    readAheadCache: readAheadCache,
                    sessionContext: sessionContext,
                    cacheEpoch: cacheEpoch,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity
                )
            }
        }

        func parkRemainingUnits(from startIdx: Int) {
            for remIdx in startIdx ..< units.count {
                table.addUnit(units[remIdx], epoch: unitEpoch)
            }
        }

        for (unitIdx, unit) in units.enumerated() {
            if Task.isCancelled {
                flushInlineReadHits()
                parkRemainingUnits(from: unitIdx)
                return false
            }

            // Zero-Task / zero-Timer / zero-InFlightTable synchronous inline fast path: TEST UNIT READY.
            if case .single(let task) = unit, task.opcode == SCSIOpcode.testUnitReady {
                flushInlineReadHits()
                link.completeOne(DextTaskCompletion(
                    taskTag: task.taskTag,
                    slotIndex: task.slotIndex,
                    status: SAMStatus.good,
                    dataLength: 0,
                    senseLength: 0
                ))
                continue
            }

            let ordering = unitOrdering(for: unit, blockSize: blockSize)
            let isNonFUARead: Bool
            let readEligibleForInline: Bool
            if case .coalescedRead(_, _, _, let fua) = unit, !fua {
                isNonFUARead = true
                readEligibleForInline = ordering.range == nil
                    || !gate.hasConflict(for: ordering.range!, isWriteOrBarrier: false)
            } else {
                isNonFUARead = false
                readEligibleForInline = false
            }

            let atCapacity = taskTracker.isAtCapacity

            // When at frontend capacity, still serve pure RAM cache hits inline
            // without blocking on `waitForCapacity()`.
            if readEligibleForInline && atCapacity,
               case .coalescedRead(let members, let startOffset, let totalBytes, _) = unit,
               let genSnap = sessionContext.currentGenerationSnapshot(),
               let hit = readAheadCache.lookupWithHorizon(
                   offset: startOffset,
                   length: totalBytes,
                   currentGeneration: genSnap,
                   currentEpoch: unitEpoch
               ) {
                appendInlineHit(members: members, startOffset: startOffset, hit: hit, generation: genSnap)
                continue
            }

            if !isNonFUARead || atCapacity {
                flushInlineReadHits()
            }

            if atCapacity {
                guard await taskTracker.waitForCapacity() else {
                    flushInlineReadHits()
                    parkRemainingUnits(from: unitIdx)
                    return false
                }
            }
            if Task.isCancelled {
                flushInlineReadHits()
                parkRemainingUnits(from: unitIdx)
                return false
            }

            // Single-lock lookup / direct zero-Task in-flight attach / window
            // pre-plan in ascending offset order:
            // 1. RAM cache hits batch into `pendingInlineHits` (0 Tasks, 0 InFlightTable locks).
            // 2. Sibling strided tasks hitting an active in-flight window attach
            //    directly via `DirectWaiterSink` (0 Tasks, 0 timers, 1 batched IPC).
            // 3. Misses pre-register their window before spawning a single leader Task.
            var prePlannedRead: SequentialReadAheadCache.ReadPlan? = nil
            var preTriggeredLookahead = false
            var unitAddedToTable = false
            if readEligibleForInline,
               case .coalescedRead(let members, let startOffset, let totalBytes, _) = unit {
                let genSnap = sessionContext.currentGenerationSnapshot()
                let stridePages = unitIdx < strideRunPages.count ? strideRunPages[unitIdx] : 1
                let action = readAheadCache.tryAttachOrReserveInPump(
                    offset: startOffset,
                    length: totalBytes,
                    membersCount: members.count,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity,
                    currentGeneration: genSnap,
                    currentEpoch: unitEpoch,
                    maxTransferBytes: sessionContext.maxCoalesceBytes,
                    batchStridePages: stridePages
                )
                switch action {
                case .cacheHit(let hit):
                    if let genSnap {
                        appendInlineHit(members: members, startOffset: startOffset, hit: hit, generation: genSnap)
                        continue
                    }
                case .attachInFlight(let wid):
                    let directTicket: UInt64?
                    let ticketOK: Bool
                    if let range = ordering.range {
                        let reserved = gate.enqueueAdmittedIfClear(range, isWriteOrBarrier: false)
                        directTicket = reserved
                        ticketOK = reserved != nil
                    } else {
                        directTicket = nil
                        ticketOK = true
                    }
                    if ticketOK {
                        table.addMembers(members, epoch: unitEpoch)
                        unitAddedToTable = true
                        directWaiterSink.reserveAttached()
                        let attachResult = readAheadCache.attachDirectWaiter(
                            windowID: wid,
                            waiter: SequentialReadAheadCache.DirectWindowWaiter(
                                members: members,
                                startOffset: startOffset,
                                totalBytes: totalBytes,
                                expectedEpoch: unitEpoch,
                                frontendReceivedNanos: frontendReceivedNanos,
                                deadline: batchFetchedAt.advanced(by: taskTimeout),
                                orderingTicket: directTicket,
                                sink: directWaiterSink
                            ),
                            currentGeneration: genSnap,
                            currentEpoch: unitEpoch
                        )
                        switch attachResult {
                        case .attached:
                            continue
                        case .cacheHit(let hit):
                            directWaiterSink.releaseUnattached()
                            if let directTicket { gate.release(directTicket) }
                            if let genSnap {
                                flushInlineReadHits()
                                completeReadMembers(
                                    members,
                                    startOffset: startOffset,
                                    payload: hit.baseData,
                                    payloadBaseOffset: hit.sliceOffset,
                                    link: link,
                                    table: table,
                                    expectedEpoch: unitEpoch,
                                    cacheEpoch: cacheEpoch
                                )
                                if members.count == 1 {
                                    let m = members[0]
                                    sessionContext.recordServedFromReadAheadCacheSingle(
                                        taskTag: m.task.taskTag,
                                        offset: m.byteOffset,
                                        length: m.length,
                                        connectionGeneration: genSnap,
                                        frontendReceivedNanos: frontendReceivedNanos
                                    )
                                } else {
                                    sessionContext.recordServedFromReadAheadCacheMapped(
                                        members,
                                        connectionGeneration: genSnap,
                                        frontendReceivedNanos: frontendReceivedNanos
                                    ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                                }
                                if let horizon = hit.triggerLookaheadAfter, hit.recommendedLookaheadDepth > 0 {
                                    prefetchCoordinator.triggerLookahead(
                                        afterOffset: horizon,
                                        requestedDepth: hit.recommendedLookaheadDepth,
                                        backendPermits: backendPermits,
                                        readAheadCache: readAheadCache,
                                        sessionContext: sessionContext,
                                        cacheEpoch: cacheEpoch,
                                        blockSize: blockSize,
                                        lunByteCapacity: lunByteCapacity
                                    )
                                }
                                continue
                            }
                        case .retry:
                            directWaiterSink.releaseUnattached()
                            if let directTicket { gate.release(directTicket) }
                        }
                    }
                case .deferToTask:
                    break
                case .prePlanned(let plan):
                    prePlannedRead = plan
                    if plan.sequentialConfirmed && plan.recommendedLookaheadDepth > 0 {
                        let (afterOff, overflow) = startOffset.addingReportingOverflow(UInt64(plan.fetchLength))
                        if !overflow {
                            preTriggeredLookahead = true
                            prefetchCoordinator.triggerLookahead(
                                afterOffset: afterOff,
                                requestedDepth: plan.recommendedLookaheadDepth,
                                backendPermits: backendPermits,
                                readAheadCache: readAheadCache,
                                sessionContext: sessionContext,
                                cacheEpoch: cacheEpoch,
                                blockSize: blockSize,
                                lunByteCapacity: lunByteCapacity
                            )
                        }
                    }
                }
            }

            if !unitAddedToTable {
                table.addUnit(unit, epoch: unitEpoch)
            }
            let mutationID = ordering.mutation.map { readAheadCache.beginMutation($0) }
            let ticketInfo = ordering.range.map {
                gate.enqueueReturningAdmitted($0, isWriteOrBarrier: ordering.isWriteOrBarrier)
            }
            let ticket = ticketInfo?.id
            let needsGateWait = ticketInfo.map { !$0.admitted } ?? false
            let capturedPrePlanned = prePlannedRead
            let capturedPreTriggered = preTriggeredLookahead

            let releaseWithAbort: @Sendable () -> Void = {
                if let wid = capturedPrePlanned?.inFlightWindowID {
                    readAheadCache.abortInFlightWindow(id: wid)
                }
                if let mutationID { readAheadCache.endMutation(mutationID) }
                if let ticket { gate.release(ticket) }
            }

            let spawned = taskTracker.spawn(
                timeout: taskTimeout,
                onAbortedBeforeStart: releaseWithAbort,
                onTimeout: {
                    dextLog("task timeout (\(taskTimeout)) for tags=\(unit.allTasks.map(\.taskTag))")
                    readAheadCache.invalidateAll()
                    postFailures(
                        link,
                        table,
                        tasks: unit.allTasks,
                        key: SenseCode.mediumError,
                        asc: SenseCode.ascUnrecoveredRead,
                        ascq: 0x00,
                        expectedEpoch: unitEpoch,
                        cacheEpoch: cacheEpoch
                    )
                },
                onCancel: {
                    dextLog("task cancelled during pump wind-down for tags=\(unit.allTasks.map(\.taskTag))")
                    readAheadCache.invalidateAll()
                    postFailures(
                        link,
                        table,
                        tasks: unit.allTasks,
                        key: SenseCode.mediumError,
                        asc: SenseCode.ascUnrecoveredRead,
                        ascq: 0x00,
                        expectedEpoch: unitEpoch,
                        cacheEpoch: cacheEpoch
                    )
                }
            ) {
                defer { releaseWithAbort() }
                if needsGateWait, let ticket {
                    guard await gate.admitted(ticket) else { return }
                }
                await serviceUnit(
                    unit,
                    link: link,
                    table: table,
                    sessionContext: sessionContext,
                    readAheadCache: readAheadCache,
                    prefetchCoordinator: prefetchCoordinator,
                    backendPermits: backendPermits,
                    writeBackErrorLatch: writeBackErrorLatch,
                    expectedEpoch: unitEpoch,
                    cacheEpoch: cacheEpoch,
                    blockSize: blockSize,
                    lunByteCapacity: lunByteCapacity,
                    frontendReceivedNanos: frontendReceivedNanos,
                    prePlannedRead: capturedPrePlanned,
                    preTriggeredLookahead: capturedPreTriggered
                )
            }
            if !spawned {
                flushInlineReadHits()
                parkRemainingUnits(from: unitIdx + 1)
                return false
            }
        }
        flushInlineReadHits()
        return true
    }

    loop: while !Task.isCancelled && !stopSignal.isRequested {
        if taskTracker.isAtCapacity {
            guard await taskTracker.waitForCapacity() else { break loop }
            continue
        }

        // Proactively pace ready full 256 KiB write-back extents into the backend
        // pipeline as soon as in-flight write-back bytes drop below the pacing cap.
        if writeBackCoalescer.hasFullExtent {
            let activeNow = wbBudget.activeBytes
            let maxWB = writeBackCoalescer.config.maxInFlightWriteBackBytes
            if activeNow < maxWB {
                let roomUnits = max(1, (maxWB - activeNow) / writeBackCoalescer.config.flushTargetBytes)
                let ready = writeBackCoalescer.takeFullExtents(maxUnits: roomUnits)
                if !ready.isEmpty {
                    guard await dispatchWriteBackUnits(ready) else { break loop }
                }
            }
        }

        // Enforce strict memory ceiling on staged + in-flight write-back bytes.
        let activeWBBytes = wbBudget.activeBytes
        if writeBackCoalescer.bufferedBytes + activeWBBytes >= writeBackCoalescer.config.hardBudgetBytes {
            if !writeBackCoalescer.isEmpty && activeWBBytes < writeBackCoalescer.config.maxInFlightWriteBackBytes {
                let maxWB = writeBackCoalescer.config.maxInFlightWriteBackBytes
                let roomUnits = max(1, (maxWB - activeWBBytes) / writeBackCoalescer.config.flushTargetBytes)
                let ready = writeBackCoalescer.takeFullExtents(maxUnits: roomUnits)
                if !ready.isEmpty {
                    guard await dispatchWriteBackUnits(ready) else { break loop }
                } else {
                    let evicted = writeBackCoalescer.takeOneOldestExtent()
                    if !evicted.isEmpty {
                        guard await dispatchWriteBackUnits(evicted) else { break loop }
                    }
                }
            }
            let currentActive = wbBudget.activeBytes
            if (writeBackCoalescer.bufferedBytes + currentActive) >= writeBackCoalescer.config.hardBudgetBytes,
               currentActive > 0 {
                let desiredMaxActive = max(0, writeBackCoalescer.config.hardBudgetBytes - writeBackCoalescer.bufferedBytes)
                await wbBudget.waitUntilBelow(desiredMaxActive)
            }
            continue
        }

        // Capture transport epoch BEFORE fetching so an unpublish/republish
        // racing `fetchBatch` conservatively marks the fetched batch stale
        // rather than tagging old-epoch tasks with the newer epoch.
        let fetchEpoch = cacheEpoch()
        var batch: [FetchedTask]
        do {
            batch = try link.fetchBatch(maxCount: DextWireABI.batchMaxItems)
            // If the first inline batch was completely full (32 items) and its
            // actual transfer bytes have not yet reached `maxCoalesceBytes`
            // (e.g. 32 x 4 KiB = 128 KiB < 256 KiB), pull one more non-blocking
            // batch immediately so 64 x 4 KiB sequential I/Os coalesce into a
            // single 256 KiB PDU without issuing a redundant trap when 32 tasks
            // already cover `maxCoalesceBytes` (e.g. 64 KiB Software I/O).
            let batchBytes = batch.reduce(0) { $0 + max(0, $1.transferLength) }
            if batch.count == DextWireABI.batchMaxItems,
               batchBytes > 0,
               batchBytes < maxCoalesceBytes,
               let extra = try? link.fetchBatch(maxCount: DextWireABI.batchMaxItems),
               !extra.isEmpty {
                batch.append(contentsOf: extra)
            }
            consecutiveFetchFailures = 0
        } catch {
            if !writeBackCoalescer.isEmpty {
                guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
            }
            consecutiveFetchFailures += 1
            dextLog("FetchTaskBatch failed (\(consecutiveFetchFailures)): \(error)")
            if consecutiveFetchFailures >= 50 {
                dextLog("giving up on the dext connection")
                break loop
            }
            if (try? await Task.sleep(for: .milliseconds(10))) == nil { break loop }
            continue
        }

        if batch.isEmpty {
            emptyPolls &+= 1
            let eventDriven = link.supportsEventWakeup
            if emptyPolls == 1 && (eventDriven ? (lastBatchCount >= 2 || activeStreak >= 2) : (lastBatchCount > 0)) {
                emptySpinStartNanos = DispatchTime.now().uptimeNanoseconds
            }
            if !writeBackCoalescer.isEmpty {
                if !sessionContext.allowsWriteBackCoalescing || writeBackErrorLatch.hasPendingError {
                    guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
                    emptyPolls = 0
                    continue
                }
                let now = ContinuousClock.now
                let activeNow = wbBudget.activeBytes
                if writeBackCoalescer.hasFullExtent && activeNow < writeBackCoalescer.config.maxInFlightWriteBackBytes {
                    let roomUnits = max(1, (writeBackCoalescer.config.maxInFlightWriteBackBytes - activeNow) / writeBackCoalescer.config.flushTargetBytes)
                    let ready = writeBackCoalescer.takeFullExtents(maxUnits: roomUnits)
                    if !ready.isEmpty {
                        guard await dispatchWriteBackUnits(ready) else { break loop }
                        emptyPolls = 0
                        continue
                    }
                }
                let due = writeBackCoalescer.takeExpiredOrOverflowExtents(
                    now: now,
                    allowOverflowEviction: activeNow < writeBackCoalescer.config.maxInFlightWriteBackBytes
                )
                if !due.isEmpty {
                    guard await dispatchWriteBackUnits(due) else { break loop }
                    emptyPolls = 0
                    continue
                }
                let shouldYield: Bool
                if eventDriven {
                    if lastBatchCount < 2 && activeStreak < 2 {
                        shouldYield = false
                    } else {
                        let maxYields = (lastBatchCount >= 4 || activeStreak >= 2) ? 20 : 2
                        let elapsed = DispatchTime.now().uptimeNanoseconds &- emptySpinStartNanos
                        shouldYield = emptyPolls <= maxYields && elapsed < 50_000
                    }
                } else {
                    shouldYield = emptyPolls <= 8
                }
                if shouldYield {
                    await Task.yield()
                } else if let remaining = writeBackCoalescer.timeUntilNextIdleFlush(now: now), remaining > .zero {
                    lastBatchCount = 0
                    activeStreak = 0
                    _ = await link.waitForTasks(maxWait: remaining)
                }
                continue
            }
            let shouldYield: Bool
            if eventDriven {
                if lastBatchCount < 2 && activeStreak < 2 {
                    shouldYield = false
                } else {
                    let maxYields = (lastBatchCount >= 8 || activeStreak >= 2) ? 24 : 4
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- emptySpinStartNanos
                    shouldYield = emptyPolls <= maxYields && elapsed < 60_000
                }
            } else if lastBatchCount > 0 {
                // Polling fallback transport: keep yielding across up to 500 us
                // (at least 256 yields, capped at 2048) before falling into
                // 500 us Task.sleep (which macOS timer coalescing can stretch
                // to 2-4 ms mid-stream under concurrent CPU load).
                if emptyPolls <= 256 {
                    shouldYield = true
                } else if emptyPolls <= 2048 {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- emptySpinStartNanos
                    shouldYield = elapsed < 500_000
                } else {
                    shouldYield = false
                }
            } else {
                shouldYield = false
            }
            if shouldYield {
                await Task.yield()
            } else {
                lastBatchCount = 0
                activeStreak = 0
                _ = await link.waitForTasks(maxWait: nil)
            }
            continue
        }
        emptyPolls = 0
        lastBatchCount = batch.count
        activeStreak = min(64, activeStreak &+ 1)

        let now = ContinuousClock.now
        let frontendReceivedNanos = DispatchTime.now().uptimeNanoseconds
        unownedBatch = batch
        unownedBatchStart = 0
        unownedBatchEpoch = fetchEpoch

        passthroughBatch.removeAll(keepingCapacity: true)
        earlyCompletions.removeAll(keepingCapacity: true)
        let slotLimit = link.validSlotLimitIfOpen()
        let slotValidator: (UInt64) -> Bool = slotLimit.map { lim in { $0 < lim } } ?? { link.isSlotValid($0) }

        func flushEarlyCompletions() {
            guard !earlyCompletions.isEmpty else { return }
            link.completeBatch(earlyCompletions)
            earlyCompletions.removeAll(keepingCapacity: true)
        }

        func flushPassthrough() async -> Bool {
            guard !passthroughBatch.isEmpty else { return true }
            let units = DextBatchCoalescer.coalesce(
                passthroughBatch,
                blockSize: blockSize,
                maxCoalesceBytes: maxCoalesceBytes,
                isSlotValid: slotValidator
            )
            passthroughBatch.removeAll(keepingCapacity: true)
            return await dispatchUnits(
                units,
                unitEpoch: fetchEpoch,
                frontendReceivedNanos: frontendReceivedNanos,
                batchFetchedAt: now
            )
        }

        var batchIndex = 0

        // Zero-allocation leading inline RAM read-hit pre-pass:
        // When no dirty write-back data or active write/barrier exists, resolve
        // the leading non-FUA READ prefix under ONE `SequentialReadAheadCache`
        // lock, scatter hits in ONE `copyMultiToSlots` lease, complete in ONE
        // `completeBatch` IPC, and record telemetry in ONE lock — bypassing
        // `InFlightTable`, `DextBatchCoalescer`, `OrderingGate`, and Swift Tasks.
        if writeBackCoalescer.isEmpty,
           blockSize > 0,
           !gate.hasActiveWriteOrBarrier,
           let genSnap = sessionContext.currentGenerationSnapshot() {
            inlineReadCands.removeAll(keepingCapacity: true)
            while batchIndex < batch.count {
                let task = batch[batchIndex]
                guard (task.opcode == SCSIOpcode.read10 || task.opcode == SCSIOpcode.read16),
                      !task.cdbFUA,
                      slotValidator(task.slotIndex) else {
                    break
                }
                let sixteen = task.opcode == SCSIOpcode.read16
                let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
                guard let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize) else {
                    break
                }
                let length = transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize)
                guard length >= span.byCDB, length > 0 else {
                    break
                }
                inlineReadCands.append(InlineReadCandidate(
                    task: task,
                    lba: lba,
                    byteOffset: span.byteOffset,
                    length: length
                ))
                batchIndex += 1
            }

            if !inlineReadCands.isEmpty {
                inlineDirectHits.removeAll(keepingCapacity: true)
                inlineLookaheads.removeAll(keepingCapacity: true)

                readAheadCache.lookupDirectBatchInPump(
                    count: inlineReadCands.count,
                    specAt: { idx in
                        let c = inlineReadCands[idx]
                        return (offset: c.byteOffset, length: c.length)
                    },
                    currentGeneration: genSnap,
                    currentEpoch: fetchEpoch,
                    onHit: { idx, hit in
                        let c = inlineReadCands[idx]
                        inlineDirectHits.append(DirectInlineReadHit(
                            task: c.task,
                            lba: c.lba,
                            byteOffset: c.byteOffset,
                            length: c.length,
                            payload: hit.baseData,
                            payloadOffset: hit.sliceOffset
                        ))
                        if let horizon = hit.triggerLookaheadAfter, hit.recommendedLookaheadDepth > 0 {
                            inlineLookaheads.append((horizon: horizon, depth: hit.recommendedLookaheadDepth))
                        }
                    },
                    onMiss: { idx in
                        passthroughBatch.append(inlineReadCands[idx].task)
                    }
                )

                if !inlineDirectHits.isEmpty {
                    completeDirectInlineReadHits(
                        inlineDirectHits,
                        completions: &inlineCompletions,
                        link: link,
                        expectedEpoch: fetchEpoch,
                        cacheEpoch: cacheEpoch
                    )
                    if inlineDirectHits.count == 1 {
                        let h = inlineDirectHits[0]
                        sessionContext.recordServedFromReadAheadCacheSingle(
                            taskTag: h.task.taskTag,
                            offset: h.byteOffset,
                            length: h.length,
                            connectionGeneration: genSnap,
                            frontendReceivedNanos: frontendReceivedNanos
                        )
                    } else {
                        sessionContext.recordServedFromReadAheadCacheMapped(
                            inlineDirectHits,
                            connectionGeneration: genSnap,
                            frontendReceivedNanos: frontendReceivedNanos
                        ) { (taskTag: $0.task.taskTag, offset: $0.byteOffset, length: $0.length) }
                    }
                    for trig in inlineLookaheads {
                        prefetchCoordinator.triggerLookahead(
                            afterOffset: trig.horizon,
                            requestedDepth: trig.depth,
                            backendPermits: backendPermits,
                            readAheadCache: readAheadCache,
                            sessionContext: sessionContext,
                            cacheEpoch: cacheEpoch,
                            blockSize: blockSize,
                            lunByteCapacity: lunByteCapacity
                        )
                    }
                }
                unownedBatchStart = batchIndex
            }
        }

        let wbAllowed = sessionContext.allowsWriteBackCoalescing && !writeBackErrorLatch.hasPendingError
        if !wbAllowed && !writeBackCoalescer.isEmpty {
            guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
        }

        func makeStageCandidate(_ task: FetchedTask) -> StageCandidate? {
            guard wbAllowed,
                  (task.opcode == SCSIOpcode.write10 || task.opcode == SCSIOpcode.write16),
                  !task.cdbFUA,
                  blockSize > 0,
                  slotValidator(task.slotIndex) else {
                return nil
            }
            let sixteen = task.opcode == SCSIOpcode.write16
            let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
            guard let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize) else {
                return nil
            }
            let length = transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize)
            guard length >= span.byCDB,
                  length > 0,
                  length <= writeBackCoalescer.config.maxStageableWriteBytes else {
                return nil
            }
            return StageCandidate(task: task, byteOffset: span.byteOffset, length: length)
        }

        while batchIndex < batch.count {
            if Task.isCancelled { break loop }
            let task = batch[batchIndex]

            // Direct zero-copy, lock-free write-back staging: because `stageRun`
            // tasks belong exclusively to `pump()` and never entered `InFlightTable`,
            // `link.visitSlots` runs without holding `InFlightTable` lock (unblocking
            // concurrent backend completions), then invalidates `readAheadCache` in 1 lock.
            if let firstCand = makeStageCandidate(task) {
                if !passthroughBatch.isEmpty {
                    flushEarlyCompletions()
                    guard await flushPassthrough() else { break loop }
                }
                stageRun.removeAll(keepingCapacity: true)
                stageRun.append(firstCand)
                var nextIdx = batchIndex + 1
                while nextIdx < batch.count {
                    let nextTask = batch[nextIdx]
                    guard nextTask.targetID == firstCand.task.targetID,
                          nextTask.lun == firstCand.task.lun,
                          let cand = makeStageCandidate(nextTask) else {
                        break
                    }
                    stageRun.append(cand)
                    nextIdx += 1
                }

                // Keep `unownedBatchStart` at the start of `stageRun` across the
                // context-switch drain `await` so cancellation parks all `stageRun`
                // tasks cleanly into `table.drain()`.
                if !writeBackCoalescer.contextMatches(
                    targetID: firstCand.task.targetID,
                    lun: firstCand.task.lun,
                    epoch: fetchEpoch,
                    blockSize: blockSize
                ) {
                    flushEarlyCompletions()
                    guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
                }

                stagedCandidates.removeAll(keepingCapacity: true)
                stagedRanges.removeAll(keepingCapacity: true)
                var anyReachedTarget = false

                link.visitSlots(
                    stageRun.count,
                    specAt: { i in
                        let cand = stageRun[i]
                        return (slot: cand.task.slotIndex, length: cand.length)
                    },
                    body: { i, rawBuf in
                        let cand = stageRun[i]
                        guard let rawBuf, rawBuf.count == cand.length else {
                            // Failed/faulted slot falls through to passthrough fault handler.
                            passthroughBatch.append(cand.task)
                            return
                        }
                        let stagedResult = writeBackCoalescer.stageRawTrackingFull(
                            offset: cand.byteOffset,
                            bytes: rawBuf,
                            taskTag: cand.task.taskTag,
                            targetID: cand.task.targetID,
                            lun: cand.task.lun,
                            epoch: fetchEpoch,
                            blockSize: blockSize,
                            now: now,
                            frontendReceivedNanos: frontendReceivedNanos
                        )
                        if stagedResult.staged {
                            stagedCandidates.append(cand)
                            let (endOff, ovf) = cand.byteOffset.addingReportingOverflow(UInt64(cand.length))
                            stagedRanges.append(cand.byteOffset ..< (ovf ? UInt64.max : max(cand.byteOffset &+ 1, endOff)))
                            if stagedResult.reachedTarget {
                                anyReachedTarget = true
                            }
                        } else {
                            passthroughBatch.append(cand.task)
                        }
                    }
                )

                if !stagedRanges.isEmpty {
                    readAheadCache.invalidateByteRanges(stagedRanges)
                }

                if !stagedCandidates.isEmpty {
                    for cand in stagedCandidates {
                        earlyCompletions.append(DextTaskCompletion(
                            taskTag: cand.task.taskTag,
                            slotIndex: cand.task.slotIndex,
                            status: SAMStatus.good,
                            dataLength: cand.length,
                            senseLength: 0
                        ))
                    }
                }
                // Every task in `stageRun` is now accounted for in `earlyCompletions`
                // or `passthroughBatch`; safe to advance `batchIndex` / `unownedBatchStart`.
                batchIndex = nextIdx
                unownedBatchStart = batchIndex

                if earlyCompletions.count >= DextWireABI.batchMaxItems {
                    flushEarlyCompletions()
                }
                if anyReachedTarget {
                    let activeNow = wbBudget.activeBytes
                    let maxWB = writeBackCoalescer.config.maxInFlightWriteBackBytes
                    if activeNow < maxWB {
                        let roomUnits = max(1, (maxWB - activeNow) / writeBackCoalescer.config.flushTargetBytes)
                        let ready = writeBackCoalescer.takeFullExtents(maxUnits: roomUnits)
                        if !ready.isEmpty {
                            flushEarlyCompletions()
                            guard await dispatchWriteBackUnits(ready) else { break loop }
                        }
                    }
                }
                continue
            }

            let isWrite = task.opcode == SCSIOpcode.write10 || task.opcode == SCSIOpcode.write16
            let isRead = task.opcode == SCSIOpcode.read10 || task.opcode == SCSIOpcode.read16

            // Non-write-back task (READ, FUA=1 WRITE, SYNCHRONIZE CACHE, large WRITE, TUR, or faulted slot).
            // Keep `unownedBatchStart` at `batchIndex` across every drain `await`
            // so cancelling mid-drain still parks `task` into `table.drain()`.
            flushEarlyCompletions()
            if !writeBackCoalescer.isEmpty {
                if task.opcode == SCSIOpcode.testUnitReady {
                    // TEST UNIT READY does not access block data or act as a barrier.
                } else if (isRead || isWrite), blockSize > 0 {
                    let sixteen = task.opcode == SCSIOpcode.read16 || task.opcode == SCSIOpcode.write16
                    let (lba, blocks) = task.cdbRange(sixteenByte: sixteen)
                    if let span = checkedByteSpan(lba: lba, blocks: blocks, blockSize: blockSize),
                       span.byCDB > 0 {
                        let length = max(span.byCDB, transferBytes(blocks: blocks, requested: task.transferLength, blockSize: blockSize))
                        let (endByte, ovf) = span.byteOffset.addingReportingOverflow(UInt64(length))
                        let overlapping = writeBackCoalescer.takeOverlapping(
                            start: span.byteOffset,
                            end: ovf ? UInt64.max : endByte
                        )
                        if !overlapping.isEmpty {
                            guard await flushPassthrough() else { break loop }
                            guard await dispatchWriteBackUnits(overlapping) else { break loop }
                        }
                    } else {
                        guard await flushPassthrough() else { break loop }
                        guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
                    }
                } else {
                    // SYNCHRONIZE CACHE or any other command: drain 100% of dirty extents
                    // onto OrderingGate strictly BEFORE admitting this barrier.
                    guard await flushPassthrough() else { break loop }
                    guard await dispatchWriteBackUnits(writeBackCoalescer.drainAll()) else { break loop }
                }
            }

            passthroughBatch.append(task)
            batchIndex += 1
            unownedBatchStart = batchIndex
        }

        flushEarlyCompletions()
        unownedBatch.removeAll(keepingCapacity: true)
        unownedBatchStart = 0
        if !passthroughBatch.isEmpty {
            guard await flushPassthrough() else { break loop }
        }

        if !writeBackCoalescer.isEmpty {
            let activeNow = wbBudget.activeBytes
            if writeBackCoalescer.hasFullExtent && activeNow < writeBackCoalescer.config.maxInFlightWriteBackBytes {
                let roomUnits = max(1, (writeBackCoalescer.config.maxInFlightWriteBackBytes - activeNow) / writeBackCoalescer.config.flushTargetBytes)
                let ready = writeBackCoalescer.takeFullExtents(maxUnits: roomUnits)
                if !ready.isEmpty {
                    guard await dispatchWriteBackUnits(ready) else { break loop }
                }
            }
            let activeAfterFull = wbBudget.activeBytes
            let due = writeBackCoalescer.takeExpiredOrOverflowExtents(
                now: ContinuousClock.now,
                allowOverflowEviction: activeAfterFull < writeBackCoalescer.config.maxInFlightWriteBackBytes
            )
            if !due.isEmpty {
                guard await dispatchWriteBackUnits(due) else { break loop }
            }
        }
    }

    // Park any uncompleted tasks from an interrupted batch into `InFlightTable`
    // so wind-down `table.drain()` answers 100% of fetched tasks cleanly.
    if !earlyCompletions.isEmpty {
        link.completeBatch(earlyCompletions)
        earlyCompletions.removeAll(keepingCapacity: true)
    }
    if !passthroughBatch.isEmpty {
        table.addBatch(passthroughBatch, epoch: unownedBatchEpoch)
        passthroughBatch.removeAll(keepingCapacity: true)
    }
    if unownedBatchStart < unownedBatch.count {
        table.addBatch(Array(unownedBatch[unownedBatchStart ..< unownedBatch.count]), epoch: unownedBatchEpoch)
        unownedBatch.removeAll(keepingCapacity: true)
        unownedBatchStart = 0
    }

    // Leaving the pump. Stop speculative prefetchers immediately.
    let gracefulDrain = !Task.isCancelled && stopSignal.isRequested
    if !gracefulDrain {
        // Immediate cancel / abnormal exit: prevent aborted direct waiters
        // from spawning new fallback tasks before invalidating in-flight windows.
        directWaiterSink.beginImmediateCancel()
    }
    prefetchCoordinator.cancelAll()
    readAheadCache.invalidateAll()

    if gracefulDrain {
        // Graceful stop (P0-3): flush 100% of dirty write-back coalescer extents
        // and await every in-flight task (including direct-waiter completions
        // and fallbacks) before exiting, guaranteeing zero silent data loss
        // on detach or Target 0 republish even without SYNCHRONIZE CACHE.
        if !writeBackCoalescer.isEmpty {
            let remaining = writeBackCoalescer.drainAll()
            _ = await dispatchWriteBackUnits(remaining)
        }
        await taskTracker.waitForIdle()
        if !Task.isCancelled {
            await directWaiterSink.waitForIdle()
        }
    } else if !writeBackCoalescer.isEmpty {
        dextLog("WARNING: pump stopped abnormally with \(writeBackCoalescer.bufferedBytes)B dirty write-back data undrained")
    }

    // Unconditionally seal `directWaiterSink` BEFORE `table.drain()` and
    // `defer { watchdog.shutdown() }` so no preempted thread can spawn new
    // fallback tasks after pump exit.
    directWaiterSink.beginImmediateCancel()
    if Task.isCancelled || taskTracker.activeCount > 0 {
        taskTracker.cancelAll()
    }
    let parked = table.drain()
    if !parked.isEmpty {
        dextLog("winding down: failing \(parked.count) task(s) still in flight")
        let currentEpoch = cacheEpoch()
        var completions: [DextTaskCompletion] = []
        completions.reserveCapacity(parked.count)
        for entry in parked {
            // H-DK-1: Never write sense bytes into the shared arena during
            // wind-down if an unpublish/republish/close bumped `cacheEpoch`
            // since this task was fetched.
            let senseLength = entry.epoch == currentEpoch
                ? link.stageSense(
                    slot: entry.slot,
                    key: SenseCode.mediumError,
                    asc: SenseCode.ascUnrecoveredRead,
                    ascq: 0x00
                )
                : 0
            completions.append(DextTaskCompletion(
                taskTag: entry.tag,
                slotIndex: entry.slot,
                status: SAMStatus.checkCondition,
                dataLength: 0,
                senseLength: senseLength
            ))
        }
        link.completeBatch(completions)
    }
}

// MARK: - DextBridge

/// Match the exact server bundle, not merely a SCSI proxy class. An idle
/// embedded app driver and a standalone DriverKit activator can coexist.
private func findDextService(named name: String) -> io_service_t? {
    let matching = ["IOPropertyMatch": [
        "IOUserClass": name,
        "IOUserServerName": DextWireABI.dextBundleID,
    ]] as CFDictionary
    let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    return service == 0 ? nil : service
}

private func readDextStatistics(_ connection: io_connect_t) throws -> DextStats {
    var out = [UInt64](repeating: 0, count: StatsScalar.count)
    var outCount = UInt32(StatsScalar.count)
    let kr = out.withUnsafeMutableBufferPointer { buffer in
        IOConnectCallScalarMethod(
            connection,
            DextSelector.getStats,
            nil, 0,
            buffer.baseAddress,
            &outCount
        )
    }
    guard kr == KERN_SUCCESS else {
        throw DextBridgeError.methodFailed(selector: DextSelector.getStats, code: kr)
    }
    guard outCount >= UInt32(StatsScalar.count) else {
        throw DextBridgeError.methodFailed(selector: DextSelector.getStats, code: kIOReturnUnderrun)
    }
    return DextStats(
        parked: out[StatsScalar.parked],
        parkFull: out[StatsScalar.parkFull],
        fetched: out[StatsScalar.fetched],
        completed: out[StatsScalar.completed],
        watchdogFail: out[StatsScalar.watchdogFail],
        aborted: out[StatsScalar.aborted],
        zombieLate: out[StatsScalar.zombieLate],
        zombieExpired: out[StatsScalar.zombieExpired],
        inflight: out[StatsScalar.inflight],
        zombies: out[StatsScalar.zombies],
        watchdogTick: out[StatsScalar.watchdogTick],
        truncated: out[StatsScalar.truncated]
    )
}

/// A statistics-only user client. It never maps the payload arena, fetches
/// tasks, or publishes a LUN, so closing it cannot abort a live daemon session.
public final class DextStatisticsReader: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: io_connect_t = 0

    public init(serviceName: String = "xVolumeDext") throws {
        guard let service = findDextService(named: serviceName) else {
            throw DextBridgeError.serviceNotFound(serviceName)
        }
        defer { IOObjectRelease(service) }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == KERN_SUCCESS, connection != 0 else {
            throw DextBridgeError.openFailed(kr)
        }
    }
    public func stats() throws -> DextStats {
        lock.lock()
        defer { lock.unlock() }
        guard connection != 0 else { throw DextBridgeError.notConnected }
        return try readDextStatistics(connection)
    }
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
    }
    deinit { close() }
}

/// User-space half of the DriverKit bridge: opens the dext's IOUserClient,
/// maps the shared payload arena, publishes LUN geometry, then pumps SCSI
/// tasks from the dext into `DaemonCore` and posts the results back.
///
/// Typical use:
/// ```swift
/// let bridge = DextBridge()
/// try await bridge.open()
/// await bridge.run(handle: handle, core: core)   // long-running; cancel to stop
/// ```
/// `run` publishes the LUN itself (from `core.capacity`) unless told not to.
///
/// The actor owns setup and teardown only. Task servicing runs outside it (see
/// `pump`), because macOS keeps many small SCSI tasks outstanding at once and
/// funnelling them through the actor's executor would serialise the whole
/// storage stack behind one iSCSI round trip.
public actor DextBridge {
    /// Name used to find the dext in the IORegistry (its `IOUserClass`).
    private let serviceName: String
    /// Byte offset of the payload arena inside the mapped region.
    ///
    /// The contract as specified addresses payloads at
    /// `slotIndex * slotPayloadBytes` from the mapping base, which is the
    /// default (0). Note that the dext currently maps header + request ring +
    /// completion ring + arena as ONE descriptor (see xVolumeUserClient.cpp), so
    /// if the dext keeps that layout this must become
    /// `sizeof(XVolumeRingHeader) + 256 * sizeof(XVolumeRequestSlot) + 256 * sizeof(XVolumeCompletionSlot)`
    /// (64 + 14336 + 30720 = 45120). One knob, one place to change.
    private let dataRegionOffset: Int
    /// How many SCSI tasks may be in flight at once. The dext parks 256 tasks;
    /// keeping a slice of that busy is what stops the queue from wedging under
    /// sustained load, while the bound keeps the CmdSN window sane.
    private let maxInFlight: Int
    /// Number of upcoming sequential 256 KiB windows to pipeline asynchronously
    /// ahead of a confirmed sequential read stream (`0` disables background lookahead).
    private let prefetchWindowDepth: Int
    /// How long a single task may take before we fail it back to the kernel.
    ///
    /// MUST stay strictly inside the 4-layer monotonic timeout hierarchy
    /// (`ISCSISession` < `DextBridge` < XNU `IOSCSIBlockCommandsDevice` 30s <
    /// `xVolumeDext` watchdog ~34s, `kWatchdogTimeoutTicks × kWatchdogIntervalMs`):
    /// the daemon failing first produces a clean CHECK CONDITION through the
    /// normal completion path, while the watchdog firing first zombie-quarantines
    /// the slot and can only answer with a delivery failure. The watchdog is the
    /// backstop for a wedged/dead daemon, not the routine timeout.
    private let taskTimeout: Duration

    private var link: (any DextTaskTransport)?
    private var blockSize: Int = 0
    private var blockCount: UInt64 = 0
    private var activeStopSignal: GracefulStopSignal?
    private nonisolated let cacheEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 1)
    private nonisolated let readAheadCache = SequentialReadAheadCache()

    public init(serviceName: String = "xVolumeDext",
                dataRegionOffset: Int = 0,
                maxInFlight: Int = 16,
                prefetchWindowDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth,
                taskTimeout: Duration = .seconds(28)) {
        self.serviceName = serviceName
        self.dataRegionOffset = dataRegionOffset
        self.maxInFlight = max(1, maxInFlight)
        self.prefetchWindowDepth = max(0, prefetchWindowDepth)
        self.taskTimeout = taskTimeout
    }

    /// Creates a `DextBridge` bound to an injected `DextTaskTransport` for
    /// deterministic integration testing without requiring a loaded kernel/dext service.
    public init(transport: any DextTaskTransport,
                maxInFlight: Int = 16,
                prefetchWindowDepth: Int = DextWireABI.defaultReadAheadPrefetchDepth,
                taskTimeout: Duration = .seconds(28)) {
        self.serviceName = "xVolumeDext"
        self.dataRegionOffset = 0
        self.maxInFlight = max(1, maxInFlight)
        self.prefetchWindowDepth = max(0, prefetchWindowDepth)
        self.taskTimeout = taskTimeout
        self.link = transport
    }

    public var isOpen: Bool { link != nil }
    /// Block size learned from `core.capacity`; 0 until `run`/`publish` sets it.
    public var lunBlockSize: Int { blockSize }
    /// Size of the mapped shared region, 0 when closed.
    public var arenaSize: Int { link?.arenaSize ?? 0 }
    /// Ceiling on concurrently serviced SCSI tasks.
    public var concurrencyLimit: Int { maxInFlight }
    /// Non-GOOD task completions sent over this transport since `open()`.
    public var failedTaskCount: UInt64 { link?.failedTaskCompletions ?? 0 }
    /// Current sequential read-ahead cache statistics.
    public nonisolated var readAheadStats: SequentialReadAheadCache.Stats {
        readAheadCache.stats()
    }
    /// Current adaptive read-ahead waste-feedback statistics.
    public nonisolated var adaptiveReadAheadStats: SequentialReadAheadCache.AdaptiveStats {
        readAheadCache.adaptiveStats()
    }

    /// Requests the active `run(...)` pump to stop accepting new Dext tasks,
    /// flush 100% of dirty `DextWriteBackCoalescer` extents, and await all
    /// in-flight units before returning.
    public func requestGracefulDrain() {
        activeStopSignal?.request()
    }

    // MARK: Lifecycle

    internal struct OpenMemoryHooks: Sendable {
        var findService: @Sendable (String) -> io_service_t?
        var releaseService: @Sendable (io_service_t) -> Void
        var openConnection: @Sendable (io_service_t, inout io_connect_t) -> kern_return_t
        var mapMemory: @Sendable (io_connect_t, inout mach_vm_address_t, inout mach_vm_size_t) -> kern_return_t
        var unmapMemory: @Sendable (io_connect_t, mach_vm_address_t) -> kern_return_t
        var closeConnection: @Sendable (io_connect_t) -> Void
        var makeTransport: @Sendable (io_connect_t, UnsafeMutableRawPointer, mach_vm_address_t, Int, Int) -> any DextTaskTransport

        static let live = OpenMemoryHooks(
            findService: { findDextService(named: $0) },
            releaseService: { _ = IOObjectRelease($0) },
            openConnection: { service, connection in
                IOServiceOpen(service, mach_task_self_, 0, &connection)
            },
            mapMemory: { connection, address, size in
                IOConnectMapMemory64(
                    connection,
                    DextSelector.setRingBuffer,
                    mach_task_self_,
                    &address,
                    &size,
                    IOOptionBits(kIOMapAnywhere)
                )
            },
            unmapMemory: { connection, address in
                IOConnectUnmapMemory64(connection, DextSelector.setRingBuffer, mach_task_self_, address)
            },
            closeConnection: { _ = IOServiceClose($0) },
            makeTransport: { connection, arena, address, size, offset in
                DextLink(
                    connection: connection,
                    arena: arena,
                    arenaAddress: address,
                    arenaSize: size,
                    dataRegionOffset: offset
                )
            }
        )
    }

    /// Overflow-safe arena slot offset calculation used by `DextLink`.
    internal nonisolated static func validatedSlotOffset(
        for slot: UInt64,
        dataRegionOffset: Int,
        arenaSize: Int
    ) -> Int? {
        guard dataRegionOffset >= 0, arenaSize >= 0 else { return nil }
        let (slotBytes, mulOverflow) = slot.multipliedReportingOverflow(by: UInt64(slotPayloadBytes))
        guard !mulOverflow else { return nil }
        let (offset64, offOverflow) = UInt64(dataRegionOffset).addingReportingOverflow(slotBytes)
        guard !offOverflow, offset64 <= UInt64(Int.max) else { return nil }
        let (end64, endOverflow) = offset64.addingReportingOverflow(UInt64(slotPayloadBytes))
        guard !endOverflow, end64 <= UInt64(arenaSize) else { return nil }
        return Int(offset64)
    }

    /// Find the dext, open its user client and map the shared arena.
    public func open() throws {
        try open(hooks: .live)
    }

    internal func open(hooks: OpenMemoryHooks) throws {
        guard link == nil else { return }
        let (requiredBytes, sizeOverflow) = UInt64(max(0, dataRegionOffset))
            .addingReportingOverflow(UInt64(dataRegionBytes))
        guard dataRegionOffset >= 0, !sizeOverflow, requiredBytes <= UInt64(Int.max) else {
            throw DextBridgeError.mapFailed(kIOReturnBadArgument)
        }
        guard let service = hooks.findService(serviceName) else {
            throw DextBridgeError.serviceNotFound(serviceName)
        }
        defer { hooks.releaseService(service) }

        var connection: io_connect_t = 0
        let openKR = hooks.openConnection(service, &connection)
        guard openKR == KERN_SUCCESS, connection != 0 else {
            throw DextBridgeError.openFailed(openKR != KERN_SUCCESS ? openKR : kIOReturnNoDevice)
        }

        var address: mach_vm_address_t = 0
        var size: mach_vm_size_t = 0
        let mapKR = hooks.mapMemory(connection, &address, &size)
        guard mapKR == KERN_SUCCESS else {
            hooks.closeConnection(connection)
            throw DextBridgeError.mapFailed(mapKR)
        }
        guard size >= requiredBytes,
              size <= UInt64(Int.max),
              let base = UnsafeMutableRawPointer(bitPattern: UInt(address))
        else {
            if address != 0 {
                _ = hooks.unmapMemory(connection, address)
            }
            hooks.closeConnection(connection)
            let code: kern_return_t = (address == 0 || size > UInt64(Int.max))
                ? kIOReturnNoMemory
                : kIOReturnUnderrun
            throw DextBridgeError.mapFailed(code)
        }

        link = hooks.makeTransport(connection, base, address, Int(size), dataRegionOffset)
        log("opened user client, arena \(size) bytes (expected >= \(requiredBytes))")
    }

    /// Unmap the arena and close the connection. Idempotent.
    public func close() {
        cacheEpoch.withLock { $0 &+= 1 }
        readAheadCache.invalidateAll()
        link?.close()
        link = nil
    }

    // MARK: Control

    /// Publish LUN geometry so the dext can answer TEST UNIT READY / READ CAPACITY.
    public func publish(blockSize: Int, blockCount: UInt64) throws {
        guard blockSize > 0, blockCount > 0 else {
            throw DextBridgeError.methodFailed(selector: DextSelector.publishLUN, code: kIOReturnBadArgument)
        }
        cacheEpoch.withLock { $0 &+= 1 }
        readAheadCache.invalidateAll()
        try callScalar(DextSelector.publishLUN, input: [UInt64(blockSize), blockCount])
        self.blockSize = blockSize
        self.blockCount = blockCount
    }

    /// Withdraw the LUN (the disk disappears from the system).
    public func unpublish() throws {
        cacheEpoch.withLock { $0 &+= 1 }
        readAheadCache.invalidateAll()
        try callScalar(DextSelector.unpublishLUN, input: [])
    }

    /// Drop the dext's IOUserResources nub so a replacement can match without a reboot.
    public func teardownNub() throws {
        cacheEpoch.withLock { $0 &+= 1 }
        readAheadCache.invalidateAll()
        try callScalar(DextSelector.teardownNub, input: [])
    }

    /// Sample the dext's task counters. Safe to call while the device is wedged.
    public func stats() throws -> DextStats {
        guard let link else { throw DextBridgeError.notConnected }
        return try link.stats()
    }

    private func callScalar(_ selector: UInt32, input: [UInt64]) throws {
        guard let link else { throw DextBridgeError.notConnected }
        try link.callScalar(selector, input: input)
    }

    // MARK: Run loop

    /// Pump SCSI tasks from the dext into `core` until the task is cancelled or
    /// the connection dies. Never throws: a failed task is answered with CHECK
    /// CONDITION, never allowed to break the loop.
    ///
    /// - Parameters:
    ///   - publishLUN: when true (default) the LUN geometry is read from
    ///     `core.capacity(handle)` and published before pumping starts.
    ///   - unpublishOnExit: when true and `run` itself published the LUN, withdraw
    ///     the LUN before releasing `core.claimRegistry` on exit. Defaults to
    ///     `false` so coordinated callers (`DextPreDetachUnmountCoordinator`) can
    ///     flush and verify zero mounted volumes before calling `unpublish()`
    ///     (avoiding kernel `diskarbitrationd` wedges if the pump exits unexpectedly
    ///     while a filesystem is still mounted).
    public func run(
        handle: String,
        core: DaemonCore,
        publishLUN: Bool = true,
        unpublishOnExit: Bool = false
    ) async {
        guard link != nil else {
            log("run: not connected")
            return
        }

        let stopSignal = GracefulStopSignal()
        activeStopSignal = stopSignal

        let unitInfo: (targetIQN: String, lun: UInt64, engine: BlockStorageEngine)
        let sessionContext: DirectSessionContext
        let ownerID = "dext-bridge:\(handle)"
        do {
            unitInfo = try await core.sessionUnitInfo(handle)
            sessionContext = try await core.directSessionContext(handle)
            guard link != nil, !stopSignal.isRequested else {
                if activeStopSignal === stopSignal { activeStopSignal = nil }
                log("run: closed or drained before acquiring exclusive claim")
                return
            }
            _ = try core.claimRegistry.acquire(
                targetIQN: unitInfo.targetIQN,
                lun: unitInfo.lun,
                frontend: .driverKit,
                ownerID: ownerID
            )
        } catch {
            if activeStopSignal === stopSignal { activeStopSignal = nil }
            log("exclusive DriverKit frontend claim failed: \(error)")
            return
        }
        var didPublishHere = false
        defer {
            if activeStopSignal === stopSignal {
                activeStopSignal = nil
            }
            readAheadCache.invalidateAll()
            if unpublishOnExit && didPublishHere {
                try? unpublish()
            }
            core.claimRegistry.release(
                targetIQN: unitInfo.targetIQN,
                lun: unitInfo.lun,
                ownerID: ownerID
            )
        }

        // Block size and capacity drive all LBA math and read-ahead clamping.
        if publishLUN || blockSize <= 0 || blockCount == 0 {
            do {
                let (bs, count) = try await unitInfo.engine.readCapacity()
                guard bs > 0, count > 0 else {
                    log("invalid LUN geometry: blockSize=\(bs) blockCount=\(count)")
                    return
                }
                guard link != nil else {
                    log("run: closed while reading capacity")
                    return
                }
                if publishLUN {
                    try publish(blockSize: bs, blockCount: count)
                    didPublishHere = true
                    log("published LUN: \(bs)-byte blocks x \(count)")
                } else {
                    blockSize = bs
                    blockCount = count
                }
            } catch {
                log("capacity/publish failed: \(error)")
                return
            }
        }

        // Re-read `self.link` AFTER all startup `await`s so a concurrent `close()`
        // cannot hand a closed/stale transport to `pump`.
        guard let activeLink = link, !stopSignal.isRequested else {
            log("run: not connected or stopped before pump start")
            return
        }
        guard blockSize > 0, blockCount > 0 else {
            log("run: invalid LUN geometry (blockSize=\(blockSize) blockCount=\(blockCount))")
            return
        }

        let (prod, overflow) = blockCount.multipliedReportingOverflow(by: UInt64(blockSize))
        let lunByteCapacity: UInt64 = overflow ? UInt64.max : prod
        let epochReader: @Sendable () -> UInt64 = { [cacheEpoch] in
            cacheEpoch.withLock { $0 }
        }

        // Hand off to the non-isolated pump: from here on nothing the hot path
        // does touches this actor, so tasks are serviced genuinely in parallel.
        await pump(link: activeLink,
                   sessionContext: sessionContext,
                   readAheadCache: readAheadCache,
                   stopSignal: stopSignal,
                   cacheEpoch: epochReader,
                   blockSize: blockSize,
                   lunByteCapacity: lunByteCapacity,
                   maxInFlight: maxInFlight,
                   prefetchWindowDepth: prefetchWindowDepth,
                   taskTimeout: taskTimeout)
    }

    // MARK: Service lookup

    private nonisolated func log(_ message: String) {
        dextLog(message)
    }
}
#endif
