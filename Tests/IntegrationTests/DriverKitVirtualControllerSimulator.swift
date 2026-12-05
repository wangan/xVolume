// Test-only user-space virtual SCSIControllerDriverKit HBA simulator.
// Kept out of the production XVolumeDaemon library so production binaries
// only link LUNExclusiveClaimRegistry.
import Darwin
import Foundation
@testable import XVolumeCore
import iSCSIKit
@testable import XVolumeDaemon

/// Slot lifecycle states mirroring `apps/xVolumeDext/xVolumeDext.cpp`:
/// `Free (0) -> Parking (1) -> Parked (2) -> Fetched (3) -> Completing (4) / Zombie (5)`.
public enum DriverKitSlotState: UInt32, Sendable, Codable, Equatable {
    case free = 0
    case parking = 1
    case parked = 2
    case fetched = 3
    case completing = 4
    case zombie = 5
}

/// Mirrors `XVolumeStatsScalar` in `apps/Shared/xVolumeUserClientShared.h` (all 12 counters).
public struct DriverKitTaskCounters: Sendable, Codable, Equatable {
    public var parked: UInt64
    public var parkFull: UInt64
    public var fetched: UInt64
    public var completed: UInt64
    public var watchdogFail: UInt64
    public var aborted: UInt64
    public var zombieLate: UInt64
    public var zombieExpired: UInt64
    public var inflight: UInt64
    public var zombies: UInt64
    public var watchdogTick: UInt64
    public var truncated: UInt64

    public init(
        parked: UInt64 = 0,
        parkFull: UInt64 = 0,
        fetched: UInt64 = 0,
        completed: UInt64 = 0,
        watchdogFail: UInt64 = 0,
        aborted: UInt64 = 0,
        zombieLate: UInt64 = 0,
        zombieExpired: UInt64 = 0,
        inflight: UInt64 = 0,
        zombies: UInt64 = 0,
        watchdogTick: UInt64 = 0,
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

/// Configuration for the user-space `SCSIControllerDriverKit` virtual controller model.
///
/// Note on C++ DEXT ABI vs. user-space multi-slot model:
/// - In `apps/Shared/xVolumeUserClientShared.h`, `kXVolumeMaxSegmentByteCount = 65536` (`64 KiB`)
///   caps a single-slot transfer in `apps/xVolumeDext/` due to the `IOUserSCSIParallelInterfaceController`
///   single-segment framework limitation (`FB23814092`).
/// - This user-space virtual controller exposes `singleSlotMaxSegmentBytes = 65_536` for strict
///   C++ DEXT wire-contract parity and also supports contiguous multi-slot simulation up to
///   `1 MiB` (`maxTransferBytes`) to model multi-slot ring extensions.
public struct DriverKitControllerConfig: Sendable, Codable, Equatable {
    /// Strict C++ DEXT single-slot segment limit (`kXVolumeMaxSegmentByteCount` in `xVolumeUserClientShared.h`).
    public static let singleSlotMaxSegmentBytes: Int = 65_536
    /// `false` = fixed disk (`RMB=0`), `true` = removable medium (`RMB=1`).
    public var removableMedia: Bool
    /// Whether `MODE SENSE` page `0x08` sets `WCE=1` (Write Cache Enabled).
    public var writeCacheEnabled: Bool
    /// Whether `MODE SENSE` header sets `DPOFUA=1` (`0x10`).
    public var supportFUA: Bool
    /// Whether `UNMAP (0x42)`, `READ CAPACITY(16) LBPME`, and VPD `0xB2` are advertised.
    public var supportUnmap: Bool
    /// Maximum transfer size in bytes advertised in HBA constraints and VPD `0xB0` (up to `1 MiB`).
    public var maxTransferBytes: Int
    /// Watchdog timeout in ticks (`parkTick` age >= `watchdogTimeoutTicks` triggers failure).
    public var watchdogTimeoutTicks: UInt64
    /// Serial number reported in VPD `0x80` and `0x83`.
    public var unitSerialNumber: String

    public init(
        removableMedia: Bool = false,
        writeCacheEnabled: Bool = true,
        supportFUA: Bool = true,
        supportUnmap: Bool = false,
        maxTransferBytes: Int = 1_048_576,
        watchdogTimeoutTicks: UInt64 = 8,
        unitSerialNumber: String = "XVOLUME-DEXT-LUN0"
    ) {
        self.removableMedia = removableMedia
        self.writeCacheEnabled = writeCacheEnabled
        self.supportFUA = supportFUA
        self.supportUnmap = supportUnmap
        self.maxTransferBytes = max(65_536, min(maxTransferBytes, 16 * 1024 * 1024))
        self.watchdogTimeoutTicks = max(1, watchdogTimeoutTicks)
        self.unitSerialNumber = unitSerialNumber
    }
}

/// Represents a parallel SCSI task submitted to `UserProcessParallelTask`.
public struct DriverKitParallelTaskRequest: Sendable, Equatable {
    public let targetID: UInt64
    public let lun: UInt64
    public let controllerTaskID: UInt64
    public let cdb: [UInt8]
    public let requestedTransferCount: Int
    /// Optional simulated single-segment physical length (`< requestedTransferCount` simulates `FB23814092` truncation).
    public let mappedSegmentLength: Int?
    public let writePayload: Data?

    public init(
        targetID: UInt64 = 0,
        lun: UInt64 = 0,
        controllerTaskID: UInt64 = 1,
        cdb: [UInt8],
        requestedTransferCount: Int = 0,
        mappedSegmentLength: Int? = nil,
        writePayload: Data? = nil
    ) {
        self.targetID = targetID
        self.lun = lun
        self.controllerTaskID = controllerTaskID
        var padded = cdb
        if padded.count < 16 {
            padded.append(contentsOf: repeatElement(0, count: 16 - padded.count))
        }
        self.cdb = Array(padded.prefix(16))
        self.requestedTransferCount = requestedTransferCount
        self.mappedSegmentLength = mappedSegmentLength
        self.writePayload = writePayload
    }
}

/// Represents the response delivered via `ParallelTaskCompletion`.
public struct DriverKitParallelTaskResponse: Sendable, Equatable {
    public static let serviceResponseTaskComplete: UInt8 = 0x00
    public static let serviceResponseDeliveryFailure: UInt8 = 0x01
    public static let statusGood: UInt8 = 0x00
    public static let statusCheckCondition: UInt8 = 0x02
    public static let statusTaskSetFull: UInt8 = 0x28
    public static let statusDeliveryFailure: UInt8 = 0xFF
    public static let statusDeviceNotPresent: UInt8 = 0xFE

    public let targetID: UInt64
    public let controllerTaskID: UInt64
    public let serviceResponse: UInt8
    public let completionStatus: UInt8
    public let bytesTransferred: Int
    public let readData: Data
    public let senseData: Data
    /// Number of runtime virtual memory pages spanned by the data buffer.
    public let spannedPageCount: Int

    public init(
        targetID: UInt64,
        controllerTaskID: UInt64,
        serviceResponse: UInt8,
        completionStatus: UInt8,
        bytesTransferred: Int,
        readData: Data = Data(),
        senseData: Data = Data(),
        spannedPageCount: Int = 0
    ) {
        self.targetID = targetID
        self.controllerTaskID = controllerTaskID
        self.serviceResponse = serviceResponse
        self.completionStatus = completionStatus
        self.bytesTransferred = bytesTransferred
        self.readData = readData
        self.senseData = senseData
        self.spannedPageCount = spannedPageCount
    }
}

/// Fetched task descriptor returned by `fetchPendingTask()` (matching `XVolumeFetchScalar` + multi-slot span).
public struct DriverKitFetchedTask: Sendable, Equatable {
    public let taskTag: UInt64
    public let slotIndex: Int
    public let slotSpan: Int
    public let targetID: UInt64
    public let lun: UInt64
    public let direction: UInt32
    public let transferLength: Int
    public let cdb: [UInt8]
    public let cdbLength: Int

    public var opcode: UInt8 { cdb.first ?? 0 }
}

// MARK: - User-Space SCSIControllerDriverKit Shared-Memory Virtual Controller

/// User-space shared-memory virtual controller mirroring `xVolumeDext`
/// (`IOUserSCSIParallelInterfaceController`) and its shared-memory ring/arena (`xVolumeUserClientShared.h`).
///
/// Supports:
/// - Runtime `vm_page_size` alignment verification and cross-page transfers (`64 KiB`, `256 KiB`, `1 MiB`)
/// - Contiguous multi-slot arena allocation (256 slots x 64 KiB = 16 MiB page-aligned arena)
/// - Exact CAS state transitions: `Free -> Parking -> Parked -> Fetched -> Completing / Zombie`
/// - Watchdog timeout -> `Zombie` quarantine -> late daemon completion (`cZombieLate`) or expiry (`cZombieExpired`)
/// - `ABORT TASK`, `LUN RESET`, `TARGET RESET`, and daemon disconnect cleanup
public final class DriverKitVirtualController: @unchecked Sendable {
    public static let slotCount = 256
    public static let slotPayloadBytes = 65_536
    public static let dataRegionBytes = slotCount * slotPayloadBytes // 16 MiB

    private struct SlotRecord {
        var state: DriverKitSlotState = .free
        var isContinuationSlot: Bool = false
        var headSlotIndex: Int = 0
        var slotSpan: Int = 1
        var taskTag: UInt64 = 0
        var direction: UInt32 = 0
        var targetID: UInt64 = 0
        var lun: UInt64 = 0
        var controllerTaskID: UInt64 = 0
        var transferLength: Int = 0
        var cdbLength: Int = 16
        var cdb: [UInt8] = [UInt8](repeating: 0, count: 16)
        var parkTick: UInt64 = 0
        var zombieTick: UInt64 = 0
        var spannedPages: Int = 0
        var completion: (@Sendable (DriverKitParallelTaskResponse) -> Void)?
    }

    private let lock = NSLock()
    private var config: DriverKitControllerConfig
    private let arenaPointer: UnsafeMutableRawPointer
    public let runtimePageSize: Int

    private var lunPublished: Bool = false
    private var lunBlockSize: UInt32 = 0
    private var lunBlockCount: UInt64 = 0
    private var nextTaskTag: UInt64 = 0
    private var slots: [SlotRecord]
    private var counters = DriverKitTaskCounters()

    public init(config: DriverKitControllerConfig = DriverKitControllerConfig()) {
        self.config = config
        let pageSize = Int(sysconf(_SC_PAGESIZE))
        self.runtimePageSize = max(4096, pageSize)

        var rawPtr: UnsafeMutableRawPointer?
        let rc = posix_memalign(&rawPtr, self.runtimePageSize, Self.dataRegionBytes)
        precondition(rc == 0 && rawPtr != nil, "Failed to allocate page-aligned 16 MiB DriverKit arena")
        memset(rawPtr!, 0, Self.dataRegionBytes)
        self.arenaPointer = rawPtr!
        self.slots = Array(repeating: SlotRecord(), count: Self.slotCount)
    }

    deinit {
        free(arenaPointer)
    }

    /// Verify that the shared payload arena is aligned to the host runtime page size.
    public var isArenaPageAligned: Bool {
        let addr = UInt(bitPattern: arenaPointer)
        return addr % UInt(runtimePageSize) == 0
    }

    /// Number of runtime VM pages spanned by a transfer of `byteCount` starting at `slotIndex`.
    public func spannedPages(slotIndex: Int, byteCount: Int) -> Int {
        guard byteCount > 0 else { return 0 }
        let startOffset = slotIndex * Self.slotPayloadBytes
        let endOffset = startOffset + byteCount - 1
        let firstPage = startOffset / runtimePageSize
        let lastPage = endOffset / runtimePageSize
        return (lastPage - firstPage) + 1
    }

    public func updateConfig(_ newConfig: DriverKitControllerConfig) {
        lock.lock()
        self.config = newConfig
        lock.unlock()
    }

    public func publishLUN(blockSize: UInt32, blockCount: UInt64) {
        lock.lock()
        self.lunBlockSize = blockSize
        self.lunBlockCount = blockCount
        self.lunPublished = (blockSize > 0 && blockCount > 0)
        lock.unlock()
    }

    public func unpublishLUN() {
        lock.lock()
        self.lunBlockSize = 0
        self.lunBlockCount = 0
        self.lunPublished = false
        lock.unlock()
    }

    /// Inspect a slot's current state (for deterministic state-machine verification).
    public func slotState(at index: Int) -> DriverKitSlotState {
        lock.lock()
        defer { lock.unlock() }
        guard index >= 0 && index < Self.slotCount else { return .free }
        return slots[index].state
    }

    /// Snapshot all 12 dext task counters (`XVolumeStatsScalar`).
    public func getStats() -> DriverKitTaskCounters {
        lock.lock()
        defer { lock.unlock() }
        var live: UInt64 = 0
        var zombies: UInt64 = 0
        for slot in slots where !slot.isContinuationSlot {
            switch slot.state {
            case .parked, .fetched:
                live += 1
            case .zombie:
                zombies += 1
            default:
                break
            }
        }
        var snap = counters
        snap.inflight = live
        snap.zombies = zombies
        return snap
    }

    // MARK: - Parallel Task Entry (`UserProcessParallelTask`)

    /// Submit a SCSI command and wait asynchronously for `ParallelTaskCompletion`.
    public func executeParallelTask(_ request: DriverKitParallelTaskRequest) async -> DriverKitParallelTaskResponse {
        await withCheckedContinuation { continuation in
            let onceLock = NSLock()
            nonisolated(unsafe) var resumed = false
            submitParallelTask(request) { response in
                onceLock.lock()
                let shouldResume = !resumed
                resumed = true
                onceLock.unlock()
                if shouldResume {
                    continuation.resume(returning: response)
                }
            }
        }
    }

    /// Mirrors `IMPL(xVolumeDext, UserProcessParallelTask)`.
    public func submitParallelTask(
        _ request: DriverKitParallelTaskRequest,
        completion: @escaping @Sendable (DriverKitParallelTaskResponse) -> Void
    ) {
        let cdb = request.cdb
        let op = cdb[0]

        // Only Target 0 LUN 0 exists on the virtual bus.
        if request.targetID != 0 {
            completion(DriverKitParallelTaskResponse(
                targetID: request.targetID,
                controllerTaskID: request.controllerTaskID,
                serviceResponse: DriverKitParallelTaskResponse.serviceResponseDeliveryFailure,
                completionStatus: DriverKitParallelTaskResponse.statusDeviceNotPresent,
                bytesTransferred: 0
            ))
            return
        }
        if request.lun != 0 {
            completion(checkCondition(request: request, key: 0x05, asc: 0x25, ascq: 0x00))
            return
        }

        lock.lock()
        let cfg = self.config
        let published = self.lunPublished
        let blockSize = self.lunBlockSize
        let blockCount = self.lunBlockCount
        let avail = request.mappedSegmentLength ?? request.requestedTransferCount
        if avail < request.requestedTransferCount {
            counters.truncated += 1
        }
        lock.unlock()

        switch op {
        case 0x1B, 0x1E: // START STOP UNIT / PREVENT ALLOW MEDIUM REMOVAL
            completion(goodInline(request: request))

        case 0xA0: // REPORT LUNS (single LUN 0)
            var rl = [UInt8](repeating: 0, count: 16)
            rl[3] = 8
            let n = min(avail, rl.count)
            completion(goodInline(request: request, data: Data(rl.prefix(n))))

        case 0x00: // TEST UNIT READY
            if !published {
                // Sense 02/3A/00: MEDIUM NOT PRESENT
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
            } else {
                completion(goodInline(request: request))
            }

        case 0x03: // REQUEST SENSE
            let sense = Self.makeFixedSense(key: 0x00, asc: 0x00, ascq: 0x00)
            let n = min(avail, sense.count)
            completion(goodInline(request: request, data: sense.prefix(n)))

        case 0x12: // INQUIRY (standard + EVPD 0x00, 0x80, 0x83, 0xB0, and optional 0xB2)
            handleInquiry(request: request, avail: avail, cfg: cfg, blockSize: blockSize, completion: completion)

        case 0x25: // READ CAPACITY (10)
            guard published else {
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
                return
            }
            var cap = [UInt8](repeating: 0, count: 8)
            let lastLBA = blockCount > 0 ? blockCount - 1 : 0
            let clamped = lastLBA > 0xFFFF_FFFF ? UInt32.max : UInt32(lastLBA)
            Self.putBE32(&cap, offset: 0, value: clamped)
            Self.putBE32(&cap, offset: 4, value: blockSize)
            let n = min(avail, cap.count)
            completion(goodInline(request: request, data: Data(cap.prefix(n))))

        case 0x9E: // SERVICE ACTION IN (16) -> READ CAPACITY (16) (0x10)
            guard (cdb[1] & 0x1F) == 0x10 else {
                completion(checkCondition(request: request, key: 0x05, asc: 0x20, ascq: 0x00))
                return
            }
            guard published else {
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
                return
            }
            var cap = [UInt8](repeating: 0, count: 32)
            let lastLBA = blockCount > 0 ? blockCount - 1 : 0
            Self.putBE64(&cap, offset: 0, value: lastLBA)
            Self.putBE32(&cap, offset: 8, value: blockSize)
            if cfg.supportUnmap {
                cap[14] = 0x80 // LBPME = 1 (Logical Block Provisioning Management Enabled)
            }
            let n = min(avail, cap.count)
            completion(goodInline(request: request, data: Data(cap.prefix(n))))

        case 0x1A, 0x5A: // MODE SENSE (6) / MODE SENSE (10)
            handleModeSense(
                request: request,
                avail: avail,
                cfg: cfg,
                blockSize: blockSize > 0 ? blockSize : 4096,
                blockCount: blockCount > 0 ? blockCount : 1_048_576,
                completion: completion
            )

        case 0x35, 0x91: // SYNCHRONIZE CACHE (10) / (16)
            guard published else {
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
                return
            }
            if !parkTaskForDaemon(
                request: request,
                direction: 0,
                transferLength: 0,
                writePayload: nil,
                completion: completion
            ) {
                completion(taskSetFull(request: request))
            }

        case 0x42: // UNMAP
            guard cfg.supportUnmap else {
                completion(checkCondition(request: request, key: 0x05, asc: 0x20, ascq: 0x00))
                return
            }
            guard published else {
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
                return
            }
            let paramLen = Int((UInt16(cdb[7]) << 8) | UInt16(cdb[8]))
            if paramLen > avail {
                completion(checkCondition(request: request, key: 0x05, asc: 0x24, ascq: 0x00))
                return
            }
            if !parkTaskForDaemon(
                request: request,
                direction: 2,
                transferLength: paramLen,
                writePayload: request.writePayload,
                completion: completion
            ) {
                completion(taskSetFull(request: request))
            }

        case 0x28, 0x88, 0x2A, 0x8A: // READ(10/16), WRITE(10/16)
            guard published, blockSize > 0 else {
                completion(checkCondition(request: request, key: 0x02, asc: 0x3A, ascq: 0x00))
                return
            }
            let isWrite = (op == 0x2A || op == 0x8A)
            let is16 = (op == 0x88 || op == 0x8A)
            let (lba, blocks) = Self.decodeLBAAndBlocks(cdb: cdb, sixteenByte: is16)
            if lba >= blockCount || (UInt64(blocks) > blockCount - lba) {
                completion(checkCondition(request: request, key: 0x05, asc: 0x21, ascq: 0x00))
                return
            }
            let byteLength = Int(blocks) * Int(blockSize)
            if byteLength > cfg.maxTransferBytes || byteLength > Self.dataRegionBytes {
                completion(checkCondition(request: request, key: 0x05, asc: 0x24, ascq: 0x00))
                return
            }
            // Reject truncated single-segment mappings immediately rather than corrupting data.
            if avail < byteLength {
                completion(checkCondition(request: request, key: 0x05, asc: 0x24, ascq: 0x00))
                return
            }
            if isWrite && byteLength > 0 {
                guard let payload = request.writePayload, payload.count >= byteLength else {
                    completion(checkCondition(request: request, key: 0x05, asc: 0x24, ascq: 0x00))
                    return
                }
            }
            if !parkTaskForDaemon(
                request: request,
                direction: isWrite ? 2 : 1,
                transferLength: byteLength,
                writePayload: request.writePayload,
                completion: completion
            ) {
                completion(taskSetFull(request: request))
            }

        default:
            completion(checkCondition(request: request, key: 0x05, asc: 0x20, ascq: 0x00))
        }
    }

    // MARK: - Slot State Machine (`ParkTaskForDaemon` / `FetchPendingTask` / `CompleteTaskFromDaemonEx`)

    private func parkTaskForDaemon(
        request: DriverKitParallelTaskRequest,
        direction: UInt32,
        transferLength: Int,
        writePayload: Data?,
        completion: @escaping @Sendable (DriverKitParallelTaskResponse) -> Void
    ) -> Bool {
        let span = max(1, (transferLength + Self.slotPayloadBytes - 1) / Self.slotPayloadBytes)
        guard span <= Self.slotCount else { return false }

        lock.lock()
        // Find `span` contiguous `.free` slots (Free -> Parking transition).
        var startSlot: Int?
        var idx = 0
        while idx <= Self.slotCount - span {
            var allFree = true
            for offset in 0 ..< span {
                if slots[idx + offset].state != .free {
                    allFree = false
                    idx = idx + offset + 1
                    break
                }
            }
            if allFree {
                startSlot = idx
                break
            }
        }

        guard let slotIndex = startSlot else {
            counters.parkFull += 1
            lock.unlock()
            return false
        }

        // Transition Free -> Parking while copying payload and initializing fields.
        nextTaskTag += 1
        let tag = nextTaskTag
        let tick = counters.watchdogTick
        for offset in 0 ..< span {
            slots[slotIndex + offset].state = .parking
            slots[slotIndex + offset].isContinuationSlot = (offset > 0)
            slots[slotIndex + offset].headSlotIndex = slotIndex
            slots[slotIndex + offset].slotSpan = span
            slots[slotIndex + offset].taskTag = tag
        }
        lock.unlock()

        let pages = spannedPages(slotIndex: slotIndex, byteCount: max(1, transferLength))
        if direction == 2, transferLength > 0, let writePayload {
            let dest = arenaPointer.advanced(by: slotIndex * Self.slotPayloadBytes)
            writePayload.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    dest.copyMemory(from: base, byteCount: min(transferLength, writePayload.count))
                }
            }
        }

        lock.lock()
        slots[slotIndex].direction = direction
        slots[slotIndex].targetID = request.targetID
        slots[slotIndex].lun = request.lun
        slots[slotIndex].controllerTaskID = request.controllerTaskID
        slots[slotIndex].transferLength = transferLength
        slots[slotIndex].cdbLength = request.cdb.count
        slots[slotIndex].cdb = request.cdb
        slots[slotIndex].parkTick = tick
        slots[slotIndex].zombieTick = 0
        slots[slotIndex].spannedPages = pages
        slots[slotIndex].completion = completion
        for offset in 0 ..< span {
            slots[slotIndex + offset].state = .parked
        }
        counters.parked += 1
        lock.unlock()
        return true
    }

    /// FIFO fetch in submission (`taskTag`) order, transitioning `Parked -> Fetched`.
    public func fetchPendingTask() -> DriverKitFetchedTask? {
        lock.lock()
        defer { lock.unlock() }

        var bestIndex: Int?
        var bestTag = UInt64.max
        for i in 0 ..< Self.slotCount {
            let s = slots[i]
            guard !s.isContinuationSlot, s.state == .parked else { continue }
            if s.taskTag < bestTag {
                bestTag = s.taskTag
                bestIndex = i
            }
        }
        guard let i = bestIndex else { return nil }
        let span = slots[i].slotSpan
        for offset in 0 ..< span {
            slots[i + offset].state = .fetched
        }
        counters.fetched += 1
        let s = slots[i]
        return DriverKitFetchedTask(
            taskTag: s.taskTag,
            slotIndex: i,
            slotSpan: span,
            targetID: s.targetID,
            lun: s.lun,
            direction: s.direction,
            transferLength: s.transferLength,
            cdb: s.cdb,
            cdbLength: s.cdbLength
        )
    }

    /// Read outgoing write bytes from the shared arena for a fetched task.
    public func readArenaSlice(slotIndex: Int, length: Int) -> Data {
        guard length > 0 else { return Data() }
        let offset = slotIndex * Self.slotPayloadBytes
        precondition(offset >= 0 && offset + length <= Self.dataRegionBytes, "Arena slice out of bounds")
        return Data(bytes: arenaPointer.advanced(by: offset), count: length)
    }

    /// Stage read payload or sense bytes into the shared arena before calling `completeTask`.
    public func writeArenaSlice(slotIndex: Int, data: Data) {
        guard !data.isEmpty else { return }
        let offset = slotIndex * Self.slotPayloadBytes
        precondition(offset >= 0 && offset + data.count <= Self.dataRegionBytes, "Arena slice out of bounds")
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                arenaPointer.advanced(by: offset).copyMemory(from: base, byteCount: data.count)
            }
        }
    }

    /// Mirrors `xVolumeDext::CompleteTaskFromDaemonEx`.
    /// Handles both normal `Fetched -> Completing -> Free` and late completion on `Zombie -> Free`.
    public func completeTask(
        taskTag: UInt64,
        scsiStatus: UInt8,
        dataLength: Int,
        senseLength: Int = 0
    ) {
        var callback: (@Sendable (DriverKitParallelTaskResponse) -> Void)?
        var response: DriverKitParallelTaskResponse?

        lock.lock()
        guard let i = slots.firstIndex(where: { !$0.isContinuationSlot && $0.state != .free && $0.state != .parking && $0.taskTag == taskTag }) else {
            lock.unlock()
            return
        }

        let span = slots[i].slotSpan
        if slots[i].state == .zombie {
            for offset in 0 ..< span {
                slots[i + offset] = SlotRecord()
            }
            counters.zombieLate += 1
            lock.unlock()
            return
        }

        guard slots[i].state == .fetched else {
            lock.unlock()
            return
        }

        for offset in 0 ..< span {
            slots[i + offset].state = .completing
        }

        let slot = slots[i]
        let arenaBase = arenaPointer.advanced(by: i * Self.slotPayloadBytes)
        var readData = Data()
        var senseData = Data()
        var transferred = 0

        if scsiStatus != 0 && senseLength > 0 {
            let n = min(senseLength, 96)
            senseData = Data(bytes: arenaBase, count: n)
        } else if slot.direction == 1 && dataLength > 0 {
            let maxBytes = min(dataLength, slot.transferLength)
            readData = Data(bytes: arenaBase, count: maxBytes)
            transferred = maxBytes
        } else if scsiStatus == 0 {
            transferred = dataLength
        }

        callback = slot.completion
        response = DriverKitParallelTaskResponse(
            targetID: slot.targetID,
            controllerTaskID: slot.controllerTaskID,
            serviceResponse: DriverKitParallelTaskResponse.serviceResponseTaskComplete,
            completionStatus: scsiStatus == 0
                ? DriverKitParallelTaskResponse.statusGood
                : DriverKitParallelTaskResponse.statusCheckCondition,
            bytesTransferred: transferred,
            readData: readData,
            senseData: senseData,
            spannedPageCount: slot.spannedPages
        )

        for offset in 0 ..< span {
            slots[i + offset] = SlotRecord()
        }
        counters.completed += 1
        lock.unlock()

        if let callback, let response {
            callback(response)
        }
    }

    // MARK: - Watchdog & Task Management Functions (TMF)

    /// Advance the watchdog clock by `ticks` and process aged `Parked`/`Fetched` and `Zombie` slots.
    public func advanceWatchdog(ticks: UInt64 = 1) {
        for _ in 0 ..< max(1, ticks) {
            stepWatchdogOnce()
        }
    }

    private func stepWatchdogOnce() {
        var callbacksToFire: [(@Sendable (DriverKitParallelTaskResponse) -> Void, DriverKitParallelTaskResponse)] = []

        lock.lock()
        counters.watchdogTick += 1
        let tick = counters.watchdogTick
        let timeoutTicks = config.watchdogTimeoutTicks

        for i in 0 ..< Self.slotCount {
            let s = slots[i]
            if s.isContinuationSlot { continue }
            if s.state == .parked || s.state == .fetched {
                if tick - s.parkTick >= timeoutTicks {
                    if let pair = failParkedSlotLocked(index: i, quarantineIfFetched: true) {
                        callbacksToFire.append(pair)
                    }
                    counters.watchdogFail += 1
                }
            } else if s.state == .zombie {
                // Keep .zombie quarantined while the daemon connection is alive:
                // reclamation occurs only on matching late completion (completeTask -> zombieLate)
                // or daemon disconnect / controller stop (handleDaemonDisconnect -> zombieExpired).
                continue
            }
        }
        lock.unlock()

        for (cb, resp) in callbacksToFire {
            cb(resp)
        }
    }

    /// Mirrors `UserAbortTaskRequest` / `UserLogicalUnitResetRequest` / `UserTargetResetRequest`.
    @discardableResult
    public func abortTasks(targetID: UInt64 = 0, lun: UInt64? = 0, reclaimZombies: Bool = false) -> Int {
        var callbacksToFire: [(@Sendable (DriverKitParallelTaskResponse) -> Void, DriverKitParallelTaskResponse)] = []
        var abortedCount = 0

        lock.lock()
        for i in 0 ..< Self.slotCount {
            let s = slots[i]
            if s.isContinuationSlot { continue }
            let matchesTarget = (s.targetID == targetID)
            let matchesLUN = (lun == nil || s.lun == lun)
            guard matchesTarget && matchesLUN else { continue }

            if s.state == .parked || s.state == .fetched {
                if let pair = failParkedSlotLocked(index: i, quarantineIfFetched: !reclaimZombies) {
                    callbacksToFire.append(pair)
                }
                counters.aborted += 1
                abortedCount += 1
            }
            if reclaimZombies && slots[i].state == .zombie {
                let span = slots[i].slotSpan
                for offset in 0 ..< span {
                    slots[i + offset] = SlotRecord()
                }
                counters.zombieExpired += 1
            }
        }
        lock.unlock()

        for (cb, resp) in callbacksToFire {
            cb(resp)
        }
        return abortedCount
    }

    /// Mirrors `xVolumeDext::AbortAllParkedTasks` on daemon disconnect.
    public func handleDaemonDisconnect() {
        _ = abortTasks(targetID: 0, lun: nil, reclaimZombies: true)
    }

    private func failParkedSlotLocked(
        index: Int,
        quarantineIfFetched: Bool
    ) -> ((@Sendable (DriverKitParallelTaskResponse) -> Void), DriverKitParallelTaskResponse)? {
        let s = slots[index]
        guard s.state == .parked || s.state == .fetched else { return nil }
        let wasFetched = (s.state == .fetched)
        let span = s.slotSpan

        for offset in 0 ..< span {
            slots[index + offset].state = .completing
        }

        let cb = s.completion
        let resp = DriverKitParallelTaskResponse(
            targetID: s.targetID,
            controllerTaskID: s.controllerTaskID,
            serviceResponse: DriverKitParallelTaskResponse.serviceResponseDeliveryFailure,
            completionStatus: DriverKitParallelTaskResponse.statusDeliveryFailure,
            bytesTransferred: 0,
            spannedPageCount: s.spannedPages
        )

        if wasFetched && quarantineIfFetched {
            let zTick = counters.watchdogTick
            for offset in 0 ..< span {
                slots[index + offset].state = .zombie
                slots[index + offset].zombieTick = zTick
                slots[index + offset].completion = nil
            }
        } else {
            for offset in 0 ..< span {
                slots[index + offset] = SlotRecord()
            }
        }

        guard let cb else { return nil }
        return (cb, resp)
    }

    // MARK: - Inline SCSI Command Builders

    private func handleInquiry(
        request: DriverKitParallelTaskRequest,
        avail: Int,
        cfg: DriverKitControllerConfig,
        blockSize: UInt32,
        completion: @escaping @Sendable (DriverKitParallelTaskResponse) -> Void
    ) {
        let cdb = request.cdb
        if (cdb[1] & 0x01) != 0 {
            let pageCode = cdb[2]
            switch pageCode {
            case 0x00:
                var pages: [UInt8] = [0x00, 0x80, 0x83, 0xB0]
                if cfg.supportUnmap { pages.append(0xB2) }
                var inq = [UInt8](repeating: 0, count: 4 + pages.count)
                inq[3] = UInt8(pages.count)
                for (idx, p) in pages.enumerated() { inq[4 + idx] = p }
                completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))

            case 0x80:
                let serialBytes = Array(cfg.unitSerialNumber.utf8)
                var inq = [UInt8](repeating: 0, count: 4 + serialBytes.count)
                inq[1] = 0x80
                inq[3] = UInt8(serialBytes.count)
                for (idx, b) in serialBytes.enumerated() { inq[4 + idx] = b }
                completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))

            case 0x83:
                let desig = Array(("XVOLUME xVolume Virtual " + cfg.unitSerialNumber).utf8)
                var inq = [UInt8](repeating: 0, count: 8 + desig.count)
                inq[1] = 0x83
                inq[3] = UInt8(4 + desig.count)
                inq[4] = 0x02 // ASCII
                inq[5] = 0x01 // T10 vendor ID
                inq[7] = UInt8(desig.count)
                for (idx, b) in desig.enumerated() { inq[8 + idx] = b }
                completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))

            case 0xB0:
                var inq = [UInt8](repeating: 0, count: 64)
                let bs = max(512, Int(blockSize > 0 ? blockSize : 4096))
                let maxBlocks = UInt32(max(1, cfg.maxTransferBytes / bs))
                inq[1] = 0xB0
                inq[3] = 0x3C
                inq[7] = 0x01 // optimal granularity = 1 block
                Self.putBE32(&inq, offset: 8, value: maxBlocks)
                Self.putBE32(&inq, offset: 12, value: maxBlocks)
                if cfg.supportUnmap {
                    Self.putBE32(&inq, offset: 20, value: maxBlocks) // max unmap LBA count
                    Self.putBE32(&inq, offset: 24, value: 1)         // max unmap block descriptor count
                }
                completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))

            case 0xB2 where cfg.supportUnmap:
                var inq = [UInt8](repeating: 0, count: 8)
                inq[1] = 0xB2
                inq[3] = 0x04
                inq[5] = 0x80 // LBPU = 1 (Unmap command supported)
                completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))

            default:
                completion(checkCondition(request: request, key: 0x05, asc: 0x24, ascq: 0x00))
            }
            return
        }

        var inq = [UInt8](repeating: 0, count: 36)
        inq[0] = 0x00 // Direct-access block device
        inq[1] = cfg.removableMedia ? 0x80 : 0x00
        inq[2] = 0x05 // SPC-3
        inq[3] = 0x02 // Response data format
        inq[4] = 31
        let vendor = Array("XVOLUME ".utf8)
        let product = Array("xVolume Virtual ".utf8)
        let rev = Array("0001".utf8)
        for i in 0 ..< 8 { inq[8 + i] = vendor[i] }
        for i in 0 ..< 16 { inq[16 + i] = product[i] }
        for i in 0 ..< 4 { inq[32 + i] = rev[i] }
        completion(goodInline(request: request, data: Data(inq.prefix(min(avail, inq.count)))))
    }

    private func handleModeSense(
        request: DriverKitParallelTaskRequest,
        avail: Int,
        cfg: DriverKitControllerConfig,
        blockSize: UInt32,
        blockCount: UInt64,
        completion: @escaping @Sendable (DriverKitParallelTaskResponse) -> Void
    ) {
        let cdb = request.cdb
        let six = (cdb[0] == 0x1A)
        let dbd = (cdb[1] & 0x08) != 0
        let page = cdb[2] & 0x3F
        var mode = [UInt8](repeating: 0, count: 48)
        var n = six ? 4 : 8

        if cfg.supportFUA {
            mode[six ? 2 : 3] = 0x10 // DPOFUA
        }
        if !dbd {
            let nb = blockCount > 0xFF_FFFF ? UInt32(0xFF_FFFF) : UInt32(blockCount)
            mode[n + 1] = UInt8((nb >> 16) & 0xFF)
            mode[n + 2] = UInt8((nb >> 8) & 0xFF)
            mode[n + 3] = UInt8(nb & 0xFF)
            mode[n + 5] = UInt8((blockSize >> 16) & 0xFF)
            mode[n + 6] = UInt8((blockSize >> 8) & 0xFF)
            mode[n + 7] = UInt8(blockSize & 0xFF)
            mode[six ? 3 : 7] = 8
            n += 8
        }
        if page == 0x08 || page == 0x3F {
            mode[n] = 0x08
            mode[n + 1] = 0x12
            mode[n + 2] = cfg.writeCacheEnabled ? 0x04 : 0x00 // WCE bit
            n += 20
        }
        if six {
            mode[0] = UInt8(n - 1)
        } else {
            mode[0] = UInt8(((n - 2) >> 8) & 0xFF)
            mode[1] = UInt8((n - 2) & 0xFF)
        }
        let clipped = min(avail, n)
        completion(goodInline(request: request, data: Data(mode.prefix(clipped))))
    }

    private func goodInline(request: DriverKitParallelTaskRequest, data: Data = Data()) -> DriverKitParallelTaskResponse {
        DriverKitParallelTaskResponse(
            targetID: request.targetID,
            controllerTaskID: request.controllerTaskID,
            serviceResponse: DriverKitParallelTaskResponse.serviceResponseTaskComplete,
            completionStatus: DriverKitParallelTaskResponse.statusGood,
            bytesTransferred: data.count,
            readData: data
        )
    }

    private func checkCondition(
        request: DriverKitParallelTaskRequest,
        key: UInt8,
        asc: UInt8,
        ascq: UInt8
    ) -> DriverKitParallelTaskResponse {
        DriverKitParallelTaskResponse(
            targetID: request.targetID,
            controllerTaskID: request.controllerTaskID,
            serviceResponse: DriverKitParallelTaskResponse.serviceResponseTaskComplete,
            completionStatus: DriverKitParallelTaskResponse.statusCheckCondition,
            bytesTransferred: 0,
            senseData: Self.makeFixedSense(key: key, asc: asc, ascq: ascq)
        )
    }

    private func taskSetFull(request: DriverKitParallelTaskRequest) -> DriverKitParallelTaskResponse {
        DriverKitParallelTaskResponse(
            targetID: request.targetID,
            controllerTaskID: request.controllerTaskID,
            serviceResponse: DriverKitParallelTaskResponse.serviceResponseTaskComplete,
            completionStatus: DriverKitParallelTaskResponse.statusTaskSetFull,
            bytesTransferred: 0
        )
    }

    // MARK: - Static Helpers

    public static func makeFixedSense(key: UInt8, asc: UInt8, ascq: UInt8) -> Data {
        var sense = [UInt8](repeating: 0, count: 18)
        sense[0] = 0x70
        sense[2] = key & 0x0F
        sense[7] = 10
        sense[12] = asc
        sense[13] = ascq
        return Data(sense)
    }

    public static func decodeLBAAndBlocks(cdb: [UInt8], sixteenByte: Bool) -> (lba: UInt64, blocks: UInt32) {
        if sixteenByte {
            var lba: UInt64 = 0
            for i in 2 ... 9 { lba = (lba << 8) | UInt64(cdb[i]) }
            var blocks: UInt32 = 0
            for i in 10 ... 13 { blocks = (blocks << 8) | UInt32(cdb[i]) }
            return (lba, blocks)
        } else {
            var lba: UInt64 = 0
            for i in 2 ... 5 { lba = (lba << 8) | UInt64(cdb[i]) }
            let blocks = (UInt32(cdb[7]) << 8) | UInt32(cdb[8])
            return (lba, blocks)
        }
    }

    private static func putBE32(_ buf: inout [UInt8], offset: Int, value: UInt32) {
        buf[offset] = UInt8((value >> 24) & 0xFF)
        buf[offset + 1] = UInt8((value >> 16) & 0xFF)
        buf[offset + 2] = UInt8((value >> 8) & 0xFF)
        buf[offset + 3] = UInt8(value & 0xFF)
    }

    private static func putBE64(_ buf: inout [UInt8], offset: Int, value: UInt64) {
        putBE32(&buf, offset: offset, value: UInt32((value >> 32) & 0xFFFF_FFFF))
        putBE32(&buf, offset: offset + 4, value: UInt32(value & 0xFFFF_FFFF))
    }
}

// MARK: - DriverKit Shared-Memory Bridge -> Shared BlockStorageEngine

/// Connects `DriverKitVirtualController` directly to the shared `BlockStorageEngine`,
/// enforcing single-writer LUN exclusivity against FSKit.
public actor DriverKitSharedMemoryBridge {
    public nonisolated let controller: DriverKitVirtualController
    public nonisolated let engine: BlockStorageEngine
    public nonisolated let targetIQN: String
    public nonisolated let lun: UInt64
    public nonisolated let ownerID: String
    private let claimRegistry: LUNExclusiveClaimRegistry
    private var blockSize: Int = 0
    private var activeClaim: LUNFrontendClaim?

    public init(
        controller: DriverKitVirtualController,
        engine: BlockStorageEngine,
        targetIQN: String,
        lun: UInt64,
        ownerID: String = "driverkit-bridge-\(UUID().uuidString)",
        claimRegistry: LUNExclusiveClaimRegistry = .shared
    ) {
        self.controller = controller
        self.engine = engine
        self.targetIQN = targetIQN.lowercased()
        self.lun = lun
        self.ownerID = ownerID
        self.claimRegistry = claimRegistry
    }

    /// Claim the LUN exclusively for the DriverKit frontend and publish its geometry to the virtual controller.
    public func attachAndPublish() async throws -> LUNFrontendClaim {
        let claim = try claimRegistry.acquire(
            targetIQN: targetIQN,
            lun: lun,
            frontend: .driverKit,
            ownerID: ownerID
        )
        do {
            let cap = try await engine.readCapacity()
            self.blockSize = cap.blockSize
            controller.publishLUN(blockSize: UInt32(cap.blockSize), blockCount: cap.blockCount)
            self.activeClaim = claim
            return claim
        } catch {
            claimRegistry.release(targetIQN: targetIQN, lun: lun, ownerID: ownerID)
            throw error
        }
    }

    /// Withdraw the LUN from the HBA, abort parked tasks, and release the single-writer claim.
    public func detach() {
        controller.unpublishLUN()
        controller.handleDaemonDisconnect()
        claimRegistry.release(targetIQN: targetIQN, lun: lun, ownerID: ownerID)
        activeClaim = nil
    }

    /// Service all currently parked tasks in `controller` concurrently through `BlockStorageEngine`.
    /// Returns the number of tasks fetched and serviced.
    @discardableResult
    public func drainPendingTasks() async -> Int {
        var fetchedTasks: [DriverKitFetchedTask] = []
        while let task = controller.fetchPendingTask() {
            fetchedTasks.append(task)
        }
        guard !fetchedTasks.isEmpty else { return 0 }

        let bs = self.blockSize
        let controllerRef = self.controller
        let engineRef = self.engine

        await withTaskGroup(of: Void.self) { group in
            for task in fetchedTasks {
                group.addTask {
                    await Self.serviceOneTask(task, controller: controllerRef, engine: engineRef, blockSize: bs)
                }
            }
        }
        return fetchedTasks.count
    }

    /// Submit a parallel SCSI task and immediately service it through `BlockStorageEngine`.
    public func executeThroughEngine(_ request: DriverKitParallelTaskRequest) async -> DriverKitParallelTaskResponse {
        let responseBox = LockedResponseBox()
        controller.submitParallelTask(request) { response in
            responseBox.store(response)
        }
        if let immediate = responseBox.load() {
            return immediate
        }
        _ = await drainPendingTasks()
        return await responseBox.wait()
    }

    private static func serviceOneTask(
        _ task: DriverKitFetchedTask,
        controller: DriverKitVirtualController,
        engine: BlockStorageEngine,
        blockSize: Int
    ) async {
        do {
            switch task.opcode {
            case 0x35, 0x91: // SYNCHRONIZE CACHE (10/16)
                _ = try await engine.flushTraced()
                controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x00, dataLength: 0)

            case 0x42: // UNMAP
                let paramList = controller.readArenaSlice(slotIndex: task.slotIndex, length: task.transferLength)
                // Parse SBC-3 UNMAP block descriptors (starts at byte 8, 16 bytes per descriptor)
                if paramList.count >= 24, blockSize > 0 {
                    var lba: UInt64 = 0
                    for i in 8 ..< 16 { lba = (lba << 8) | UInt64(paramList[i]) }
                    var blocks: UInt32 = 0
                    for i in 16 ..< 20 { blocks = (blocks << 8) | UInt32(paramList[i]) }
                    _ = try await engine.unmapTraced([BlockUnmapDescriptor(lba: lba, blockCount: blocks)])
                }
                controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x00, dataLength: 0)

            case 0x28, 0x88: // READ (10/16)
                let (lba, blocks) = DriverKitVirtualController.decodeLBAAndBlocks(
                    cdb: task.cdb,
                    sixteenByte: task.opcode == 0x88
                )
                let byteLength = min(Int(blocks) * blockSize, task.transferLength)
                let (data, _) = try await engine.readTraced(offset: lba * UInt64(blockSize), length: byteLength)
                controller.writeArenaSlice(slotIndex: task.slotIndex, data: data)
                controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x00, dataLength: data.count)

            case 0x2A, 0x8A: // WRITE (10/16)
                let (lba, blocks) = DriverKitVirtualController.decodeLBAAndBlocks(
                    cdb: task.cdb,
                    sixteenByte: task.opcode == 0x8A
                )
                let byteLength = min(Int(blocks) * blockSize, task.transferLength)
                let payload = controller.readArenaSlice(slotIndex: task.slotIndex, length: byteLength)
                let fua = (task.cdb[1] & 0x08) != 0
                let opts = IOPersistenceOptions(forceUnitAccess: fua)
                _ = try await engine.writeTraced(
                    offset: lba * UInt64(blockSize),
                    data: payload,
                    options: opts
                )
                controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x00, dataLength: byteLength)

            default:
                let sense = DriverKitVirtualController.makeFixedSense(key: 0x05, asc: 0x20, ascq: 0x00)
                controller.writeArenaSlice(slotIndex: task.slotIndex, data: sense)
                controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x02, dataLength: 0, senseLength: sense.count)
            }
        } catch {
            let sense = DriverKitVirtualController.makeFixedSense(key: 0x04, asc: 0x11, ascq: 0x00)
            controller.writeArenaSlice(slotIndex: task.slotIndex, data: sense)
            controller.completeTask(taskTag: task.taskTag, scsiStatus: 0x02, dataLength: 0, senseLength: sense.count)
        }
    }
}

private final class LockedResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DriverKitParallelTaskResponse?
    private var continuation: CheckedContinuation<DriverKitParallelTaskResponse, Never>?

    func store(_ response: DriverKitParallelTaskResponse) {
        lock.lock()
        value = response
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: response)
    }

    func load() -> DriverKitParallelTaskResponse? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func wait() async -> DriverKitParallelTaskResponse {
        await withCheckedContinuation { cont in
            lock.lock()
            if let existing = value {
                lock.unlock()
                cont.resume(returning: existing)
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}
