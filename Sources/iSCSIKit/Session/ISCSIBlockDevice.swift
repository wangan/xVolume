import Foundation
import os
import XVolumeCore

public enum ISCSIBlockDeviceError: Error, Equatable, Sendable {
    case scsiError(status: UInt8, sense: SenseData?)
}

/// Concrete block device over an `ISCSISession`. Reads/writes are chunked into
/// SCSI tasks, so recovery applies per chunk. A command may span multiple
/// negotiated data bursts; the connection handles the target's R2T requests.
public actor ISCSIBlockDevice: BlockDeviceBackend {
    private let session: ISCSISession
    private let lun: UInt64
    private var cachedBlockSize: Int = 0
    private var cachedBlockCount: UInt64 = 0
    private var capacityKnown = false

    /// Baseline per-command transfer size. The compatibility default is 256 KiB
    /// (see docs/queue-depth.md); an explicit preferred transfer may enlarge it.
    /// The opt-in sequential daemon profile clamps both to the probed VPD limit.
    /// MaxBurstLength bounds each data burst, independently of command size.
    public nonisolated let maxTransferBytes: Int

    /// When true, every WRITE carries Force Unit Access. The FSKit frontend gets
    /// no barrier signal from FSKit, so with a volatile target cache an
    /// acknowledged-but-cached write breaks APFS's ordering guarantees;
    /// write-through keeps each acknowledged write durable, at a throughput
    /// cost. Native SCSI frontends that verify kernel `WriteCacheState == true`
    /// (`SYNCHRONIZE CACHE` + CDB `FUA` barriers) may relax this dynamically.
    private var writeThrough: Bool

    /// Active scheduling policy (`.standard` by default; switchable to
    /// `.boundedRangeOrdered`).
    public nonisolated let schedulerPolicy: IOSchedulerPolicy

    /// Per-device telemetry recorder for bottleneck observability.
    public nonisolated let telemetry: IOTelemetryRecorder

    private let invalidateCacheHook: (@Sendable (UInt64, Int) -> Void)?
    private let updateCacheHook: (@Sendable (UInt64, Data, UInt64) -> Void)?
    private let enableUnmap: Bool
    private var cachedUnmapCapability: BlockUnmapCapability?
    private var scheduler: IOScheduler?
    /// Lock-protected hot-path mirror of geometry, write-through flag, and
    /// singleton `IOScheduler` so steady-state `read`, `write`, and `flush`
    /// execute `nonisolated` without hopping onto `ISCSIBlockDevice`'s actor.
    private struct HotState: Sendable {
        var capacityKnown: Bool = false
        var blockSize: Int = 0
        var blockCount: UInt64 = 0
        var writeThrough: Bool
        var scheduler: IOScheduler? = nil
    }
    private let hotState: OSAllocatedUnfairLock<HotState>
    /// Serializes `.standard`-mode read-modify-write across actor reentrancy
    /// so two concurrent unaligned writes cannot interleave R-R-W-W and lose an update.
    private var standardRMWBusy = false
    private var standardRMWWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireStandardRMWLock() async {
        if !standardRMWBusy {
            standardRMWBusy = true
            return
        }
        await withCheckedContinuation { cont in
            standardRMWWaiters.append(cont)
        }
    }

    private func releaseStandardRMWLock() {
        if !standardRMWWaiters.isEmpty {
            let next = standardRMWWaiters.removeFirst()
            next.resume()
        } else {
            standardRMWBusy = false
        }
    }

    public init(
        session: ISCSISession,
        lun: UInt64 = 0,
        maxTransferBytes: Int = 256 << 10,
        writeThrough: Bool = false,
        enableUnmap: Bool = false,
        schedulerPolicy: IOSchedulerPolicy? = nil,
        telemetry: IOTelemetryRecorder = IOTelemetryRecorder(),
        invalidateCache: (@Sendable (UInt64, Int) -> Void)? = nil,
        updateCache: (@Sendable (UInt64, Data, UInt64) -> Void)? = nil
    ) {
        self.session = session
        self.lun = lun
        self.maxTransferBytes = maxTransferBytes
        self.writeThrough = writeThrough
        self.hotState = OSAllocatedUnfairLock(initialState: HotState(writeThrough: writeThrough))
        self.enableUnmap = enableUnmap
        self.schedulerPolicy = schedulerPolicy ?? IOSchedulerPolicy.resolve()
        self.telemetry = telemetry
        self.invalidateCacheHook = invalidateCache
        self.updateCacheHook = updateCache
    }

    public var connectionGeneration: UInt64 {
        get async { session.connectionGenerationSnapshot }
    }

    /// Synchronous snapshot of the underlying `ISCSISession`'s connection generation.
    public nonisolated var connectionGenerationSnapshot: UInt64 {
        session.connectionGenerationSnapshot
    }

    /// An absent, unsupported or malformed page leaves command sizing at the
    /// compatibility limit; only an advertised block count permits expansion.
    public func advertisedMaximumTransferBytes() async throws -> Int? {
        let (bs, _) = try await readCapacity()
        let result = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.inquiryVPD(pageCode: 0xb0, allocationLength: 64),
            direction: .read(expectedLength: 64)
        ))
        guard result.isGood else { return nil }
        return BlockTransferLimits.maximumBytes(vpd: result.data, blockSize: bs)
    }

    /// Negotiated iSCSI `MaxBurstLength` (in bytes) from the underlying session, if active.
    public func negotiatedMaxBurstLength() async -> Int? {
        await session.parameters.map { Int($0.maxBurstLength) }
    }

    /// Singleton scheduler initialization on actor isolation without suspension
    /// points, preventing concurrent cold-start callers from creating duplicate
    /// `IOScheduler` instances.
    private func ensureScheduler(blockSize bs: Int) -> IOScheduler? {
        if let existing = scheduler { return existing }
        guard case .boundedRangeOrdered(let maxCmds, let maxReadCmds, let maxBytes, let maxCoalesce) = schedulerPolicy else {
            return nil
        }
        let sessionRef = session
        let created = IOScheduler(
            maxInFlightCommands: maxCmds,
            maxInFlightReadCommands: maxReadCmds ?? max(8, maxCmds),
            maxInFlightBytes: maxBytes,
            maxCoalesceBytes: min(maxCoalesce, maxTransferBytes),
            blockSize: UInt32(bs),
            telemetry: telemetry,
            generationProvider: { sessionRef.connectionGenerationSnapshot },
            invalidateCache: invalidateCacheHook,
            updateCache: updateCacheHook
        )
        scheduler = created
        hotState.withLock { $0.scheduler = created }
        return created
    }

    private func initializeHotIOContext() async throws -> (
        blockSize: Int,
        blockCount: UInt64,
        writeThrough: Bool,
        scheduler: IOScheduler?
    ) {
        let (bs, count) = try await readCapacity()
        let sched = ensureScheduler(blockSize: bs)
        return (bs, count, writeThrough, sched)
    }

    private nonisolated func resolveHotIOContext() async throws -> (
        blockSize: Int,
        blockCount: UInt64,
        writeThrough: Bool,
        scheduler: IOScheduler?
    ) {
        let snap = hotState.withLock { $0 }
        if snap.capacityKnown {
            if case .boundedRangeOrdered = schedulerPolicy, snap.scheduler == nil {
                let sched = await ensureScheduler(blockSize: snap.blockSize)
                return (snap.blockSize, snap.blockCount, snap.writeThrough, sched)
            }
            return (snap.blockSize, snap.blockCount, snap.writeThrough, snap.scheduler)
        }
        return try await initializeHotIOContext()
    }

    /// Exposed for unit/integration tests to verify singleton scheduler identity.
    package var schedulerObjectIdentifier: ObjectIdentifier? {
        scheduler.map(ObjectIdentifier.init)
    }

    /// Snapshot structured telemetry for this block device session.
    public func telemetryReport(
        sessionID: String = UUID().uuidString,
        targetIQN: String
    ) async -> IOTelemetryReport {
        let gen = session.connectionGenerationSnapshot
        return telemetry.snapshot(
            sessionID: sessionID,
            targetIQN: targetIQN,
            lun: lun,
            schedulerPolicy: schedulerPolicy.description,
            connectionGeneration: gen,
            writeThroughEnabled: writeThrough
        )
    }

    /// Probe INQUIRY + READ CAPACITY(16) to build a `TargetDeviceIdentity`
    /// for manifest verification and target inspection.
    public func probeDeviceIdentity(targetIQN: String) async throws -> TargetDeviceIdentity {
        let inquiryResult = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.inquiry(),
            direction: .read(expectedLength: 96)
        ))
        guard inquiryResult.isGood else {
            throw ISCSIBlockDeviceError.scsiError(
                status: inquiryResult.status,
                sense: inquiryResult.sense.flatMap(SenseData.init)
            )
        }
        let parsed = TargetDeviceIdentity.parseInquiry(inquiryResult.data)
        let (bs, count) = try await readCapacity()
        return TargetDeviceIdentity(
            targetIQN: targetIQN,
            lun: lun,
            capacityBytes: UInt64(bs) * count,
            blockSize: UInt32(bs),
            vendor: parsed.vendor,
            product: parsed.product,
            productRevision: parsed.revision
        )
    }

    /// Reads the caching mode page (0x08) and reports whether the target's
    /// write cache is enabled (WCE). If it is, cached writes are volatile and
    /// `writeThrough` (or an explicit flush) is required for durability.
    ///
    /// Returns nil when the target does not provide the page.
    public func writeCacheEnabled() async throws -> Bool? {
        let result = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.modeSense10(pageCode: 0x08),
            direction: .read(expectedLength: 192)
        ))
        guard result.isGood else { return nil }
        return ModeSense.writeCacheEnabled(inResponse: result.data)
    }

    private nonisolated var lunAddress: UInt64 { SCSITask.lunField(lun) }

    /// Executes a task, absorbing UNIT ATTENTION (sense key 0x06): targets
    /// report it on the first non-INQUIRY command of a fresh I_T nexus and
    /// after resets. Reporting clears it, so retry here — re-login re-arms it.
    private nonisolated func executeAbsorbingUnitAttention(
        _ task: SCSITask,
        retries: Int = 2
    ) async throws -> SCSITaskResult {
        var attempt = 0
        while true {
            let result = try await session.execute(task)
            if result.isGood { return result }
            let sense = result.sense.flatMap(SenseData.init)
            guard sense?.key == 0x06, attempt < retries else { return result }
            attempt += 1
        }
    }

    /// Parse and sanity-check a READ CAPACITY(16) Data-In. Pure and `static`
    /// so the fuzzer can reach a parser of attacker-controlled bytes without a
    /// session. The power-of-two block-size rule is load-bearing: it is what
    /// keeps `BlockAligner.alignUp`'s wrapping `&+` from rolling over near
    /// 2^64 (regression-tested); relaxing it silently reopens that.
    public static func geometry(fromReadCapacity16 data: Data) throws
        -> (blockSize: Int, blockCount: UInt64) {
        guard data.count >= 12 else {
            throw BlockDeviceError.invalidGeometry(
                blockSize: 0, blockCount: 0,
                reason: "READ CAPACITY(16) returned \(data.count) bytes, needs at least 12")
        }
        let lastLBA = data.beU64(0)
        let blockSize = Int(data.beU32(8))

        guard lastLBA != .max else {
            throw BlockDeviceError.invalidGeometry(
                blockSize: blockSize, blockCount: 0,
                reason: "last LBA is 2^64-1, so the block count would overflow")
        }
        let blockCount = lastLBA &+ 1

        guard blockSize >= 512, blockSize <= 1 << 20, blockSize.nonzeroBitCount == 1 else {
            throw BlockDeviceError.invalidGeometry(
                blockSize: blockSize, blockCount: blockCount,
                reason: "block size must be a power of two between 512 and 1048576")
        }
        guard blockCount > 0 else {
            throw BlockDeviceError.invalidGeometry(
                blockSize: blockSize, blockCount: 0, reason: "zero blocks")
        }
        guard !blockSize.multipliedReportingOverflow(by: Int(clamping: blockCount)).overflow,
              !UInt64(blockSize).multipliedReportingOverflow(by: blockCount).overflow else {
            throw BlockDeviceError.invalidGeometry(
                blockSize: blockSize, blockCount: blockCount,
                reason: "block size x block count exceeds 2^64 bytes")
        }
        return (blockSize, blockCount)
    }

    /// READ CAPACITY(16) to learn geometry; cached after first call.
    public func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
        if capacityKnown { return (cachedBlockSize, cachedBlockCount) }
        let result = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.readCapacity16(),
            direction: .read(expectedLength: 32)
        ))
        guard result.isGood, result.data.count >= 12 else {
            throw ISCSIBlockDeviceError.scsiError(status: result.status, sense: result.sense.flatMap(SenseData.init))
        }
        let (blockSize, blockCount) = try Self.geometry(fromReadCapacity16: result.data)
        cachedBlockSize = blockSize
        cachedBlockCount = blockCount
        capacityKnown = true
        hotState.withLock { s in
            s.blockSize = blockSize
            s.blockCount = blockCount
            s.capacityKnown = true
        }
        return (cachedBlockSize, cachedBlockCount)
    }

    public var blockSize: Int {
        get async { capacityKnown ? cachedBlockSize : ((try? await readCapacity().blockSize) ?? 0) }
    }

    public var blockCount: UInt64 {
        get async { capacityKnown ? cachedBlockCount : ((try? await readCapacity().blockCount) ?? 0) }
    }

    public nonisolated func read(offset: UInt64, length: Int) async throws -> Data {
        try await read(offset: offset, length: length, options: .default)
    }

    public nonisolated func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data {
        let effectiveFUA = options.forceUnitAccess
        let trackTelemetry = options.recordBackendTelemetry
        let requestStartNanos = trackTelemetry ? DispatchTime.now().uptimeNanoseconds : 0
        let ctx = try await resolveHotIOContext()
        let bs = ctx.blockSize
        let count = ctx.blockCount
        let (firstLBA, totalBlocks) = try validate(offset: offset, length: length, blockSize: bs, capacity: count)
        if trackTelemetry {
            telemetry.recordReadRequest(bytes: length)
        }
        var effectiveMaxTransferBytes = max(maxTransferBytes, options.preferredMaxTransferBytes ?? maxTransferBytes)
        if let cap = options.maxTransferCapBytes, cap > 0 {
            effectiveMaxTransferBytes = min(effectiveMaxTransferBytes, cap)
        }
        let blocksPerChunk = max(1, effectiveMaxTransferBytes / bs)

        if let sched = ctx.scheduler {
            if totalBlocks <= blocksPerChunk {
                let data = try await sched.scheduleRead(
                    lba: firstLBA,
                    blocks: UInt32(totalBlocks),
                    recordRequestSize: false
                ) { [self] lba, blocks in
                    try await rawReadChunk(lba: lba, blocks: Int(blocks), blockSize: bs, fua: effectiveFUA)
                }
                if trackTelemetry {
                    telemetry.recordRequestCompletion(
                        kind: .read,
                        nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                    )
                }
                return data
            }
            var plan: [(index: Int, lba: UInt64, blocks: Int)] = []
            plan.reserveCapacity((totalBlocks + blocksPerChunk - 1) / blocksPerChunk)
            var lba = firstLBA
            var remaining = totalBlocks
            while remaining > 0 {
                let blocks = min(remaining, blocksPerChunk)
                plan.append((plan.count, lba, blocks))
                lba += UInt64(blocks)
                remaining -= blocks
            }
            let chunkCount = plan.count
            let parts = try await withThrowingTaskGroup(
                of: (Int, Data).self, returning: [Data?].self
            ) { group in
                for chunk in plan {
                    group.addTask { [self] in
                        let data = try await sched.scheduleRead(
                            lba: chunk.lba,
                            blocks: UInt32(chunk.blocks),
                            recordRequestSize: false
                        ) { [self] lba, blocks in
                            try await rawReadChunk(lba: lba, blocks: Int(blocks), blockSize: bs, fua: effectiveFUA)
                        }
                        return (chunk.index, data)
                    }
                }
                var collected = [Data?](repeating: nil, count: chunkCount)
                for try await (index, data) in group { collected[index] = data }
                return collected
            }
            var out = Data(capacity: length)
            for idx in 0 ..< chunkCount {
                guard let part = parts[idx] else { throw BlockDeviceError.notReady }
                out.append(part)
            }
            if trackTelemetry {
                telemetry.recordRequestCompletion(
                    kind: .read,
                    nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                )
            }
            return out
        }

        // One command: the overwhelmingly common case, and not worth a task
        // group.
        if totalBlocks <= blocksPerChunk {
            let data = trackTelemetry
                ? try await readChunk(lba: firstLBA, blocks: totalBlocks, blockSize: bs, fua: effectiveFUA)
                : try await rawReadChunk(lba: firstLBA, blocks: totalBlocks, blockSize: bs, fua: effectiveFUA)
            if trackTelemetry {
                telemetry.recordRequestCompletion(
                    kind: .read,
                    nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                )
            }
            return data
        }

        // Several commands, issued concurrently: sequential chunks would make
        // splitting strictly worse than not splitting. Chunks are independent
        // and reassembled by index, so completion order is irrelevant.
        var plan: [(index: Int, lba: UInt64, blocks: Int)] = []
        plan.reserveCapacity((totalBlocks + blocksPerChunk - 1) / blocksPerChunk)
        var lba = firstLBA
        var remaining = totalBlocks
        while remaining > 0 {
            let blocks = min(remaining, blocksPerChunk)
            plan.append((plan.count, lba, blocks))
            lba += UInt64(blocks)
            remaining -= blocks
        }

        let chunkCount = plan.count
        let parts = try await withThrowingTaskGroup(
            of: (Int, Data).self, returning: [Data?].self
        ) { group in
            for chunk in plan {
                group.addTask { [self] in
                    let chunkData = trackTelemetry
                        ? try await readChunk(lba: chunk.lba, blocks: chunk.blocks, blockSize: bs, fua: effectiveFUA)
                        : try await rawReadChunk(lba: chunk.lba, blocks: chunk.blocks, blockSize: bs, fua: effectiveFUA)
                    return (chunk.index, chunkData)
                }
            }
            var collected = [Data?](repeating: nil, count: chunkCount)
            for try await (index, data) in group { collected[index] = data }
            return collected
        }

        var out = Data(capacity: length)
        for idx in 0 ..< chunkCount {
            guard let part = parts[idx] else { throw BlockDeviceError.notReady }
            out.append(part)
        }
        if trackTelemetry {
            telemetry.recordRequestCompletion(
                kind: .read,
                nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
            )
        }
        return out
    }

    private nonisolated func rawReadChunk(lba: UInt64, blocks: Int, blockSize bs: Int, fua: Bool = false) async throws -> Data {
        let expectedBytes = blocks * bs
        var attempt = 0
        let result: SCSITaskResult
        while true {
            let res = try await session.executeRead16(
                lun: lunAddress,
                lba: lba,
                blocks: UInt32(blocks),
                expectedLength: UInt32(expectedBytes),
                fua: fua
            )
            if res.isGood {
                result = res
                break
            }
            let sense = res.sense.flatMap(SenseData.init)
            guard sense?.key == 0x06, attempt < 2 else {
                result = res
                break
            }
            attempt += 1
        }
        guard result.isGood else {
            throw ISCSIBlockDeviceError.scsiError(
                status: result.status, sense: result.sense.flatMap(SenseData.init))
        }
        guard result.data.count == expectedBytes, result.residualCount == 0 else {
            throw BlockDeviceError.shortTransfer(expected: expectedBytes, actual: result.data.count)
        }
        return result.data
    }

    private nonisolated func readChunk(lba: UInt64, blocks: Int, blockSize bs: Int, fua: Bool = false) async throws -> Data {
        let byteLen = blocks * bs
        telemetry.enterInFlight(commands: 1, bytes: byteLen)
        let startNanos = DispatchTime.now().uptimeNanoseconds
        defer { telemetry.leaveInFlight(commands: 1, bytes: byteLen) }
        let data = try await rawReadChunk(lba: lba, blocks: blocks, blockSize: bs, fua: fua)
        let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
        telemetry.recordSCSICompletion(kind: .read, nanoseconds: elapsed)
        return data
    }

    /// Chunks of one write pipeline concurrently: they are disjoint by
    /// construction, and disjoint FUA writes are each still durable when
    /// acknowledged, so write-through loses nothing. The gain only applies to
    /// requests larger than `maxTransferBytes` — the extension holds `ioLock`
    /// across each FSKit write.
    /// Dynamically updates device-level write-through (`FUA` on every write).
    /// Keep `true` (fail-closed) unless a native SCSI frontend has verified in
    /// `IORegistry` that kernel `WriteCacheState == true` barrier management
    /// (`SYNCHRONIZE CACHE` + per-CDB `FUA`) is active for this LUN.
    public func setWriteThrough(_ enabled: Bool) {
        writeThrough = enabled
        hotState.withLock { $0.writeThrough = enabled }
    }

    public nonisolated func write(offset: UInt64, data: Data) async throws {
        try await write(
            offset: offset,
            data: data,
            options: .default
        )
    }

    public nonisolated func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        let trackTelemetry = options.recordBackendTelemetry
        let requestStartNanos = trackTelemetry ? DispatchTime.now().uptimeNanoseconds : 0
        let ctx = try await resolveHotIOContext()
        let bs = ctx.blockSize
        let count = ctx.blockCount
        let effectiveFUA = ctx.writeThrough || options.forceUnitAccess
        let (firstLBA, totalBlocks) = try validate(offset: offset, length: data.count, blockSize: bs, capacity: count)
        if trackTelemetry {
            telemetry.recordWriteRequest(bytes: data.count, isRMW: false)
        }
        var effectiveMaxTransferBytes = max(maxTransferBytes, options.preferredMaxTransferBytes ?? maxTransferBytes)
        if let cap = options.maxTransferCapBytes, cap > 0 {
            effectiveMaxTransferBytes = min(effectiveMaxTransferBytes, cap)
        }
        let blocksPerChunk = max(1, effectiveMaxTransferBytes / bs)

        // Single-chunk fast path: avoids allocating the `plan` array on every
        // 4 KiB – 256 KiB write.
        if totalBlocks <= blocksPerChunk {
            if let sched = ctx.scheduler {
                let singlePayload = (data.startIndex == 0 || updateCacheHook == nil)
                    ? data
                    : Data(data)
                try await sched.scheduleWrite(
                    lba: firstLBA,
                    data: singlePayload,
                    fua: effectiveFUA,
                    recordRequestSize: false
                ) { [self] writeLBA, payload, fua in
                    try await rawWriteChunk(lba: writeLBA, payload: payload, blockSize: bs, fua: fua)
                }
                if trackTelemetry {
                    telemetry.recordRequestCompletion(
                        kind: .write,
                        nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                    )
                }
                return
            }

            do {
                if trackTelemetry {
                    try await writeChunk(
                        lba: firstLBA,
                        payload: data,
                        blockSize: bs,
                        fua: effectiveFUA
                    )
                } else {
                    try await rawWriteChunk(
                        lba: firstLBA,
                        payload: data,
                        blockSize: bs,
                        fua: effectiveFUA
                    )
                }
                let gen = session.connectionGenerationSnapshot
                updateCacheHook?(offset, data, gen)
                if trackTelemetry {
                    telemetry.recordRequestCompletion(
                        kind: .write,
                        nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                    )
                }
            } catch {
                invalidateCacheHook?(offset, data.count)
                if trackTelemetry {
                    telemetry.recordCacheInvalidation()
                }
                throw error
            }
            return
        }

        // Multi-chunk write: build range plan without pre-copying payloads.
        var plan: [(lba: UInt64, bytes: Range<Data.Index>)] = []
        plan.reserveCapacity(max(1, (totalBlocks + blocksPerChunk - 1) / blocksPerChunk))
        var lba = firstLBA
        var cursor = data.startIndex
        var remaining = totalBlocks
        while remaining > 0 {
            let blocks = min(remaining, blocksPerChunk)
            let byteLen = blocks * bs
            plan.append((lba, cursor ..< cursor + byteLen))
            lba += UInt64(blocks)
            cursor += byteLen
            remaining -= blocks
        }

        if let sched = ctx.scheduler {
            let normalizeForCache = updateCacheHook != nil
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                func addNext() {
                    let chunk = plan[next]
                    next += 1
                    group.addTask { [self] in
                        let slice = normalizeForCache ? Data(data[chunk.bytes]) : data[chunk.bytes]
                        try await sched.scheduleWrite(
                            lba: chunk.lba,
                            data: slice,
                            fua: effectiveFUA,
                            recordRequestSize: false
                        ) { [self] writeLBA, payload, fua in
                            try await rawWriteChunk(lba: writeLBA, payload: payload, blockSize: bs, fua: fua)
                        }
                    }
                }
                while next < min(Self.maxChunksInFlight, plan.count) { addNext() }
                while try await group.next() != nil {
                    if next < plan.count { addNext() }
                }
            }
            if trackTelemetry {
                telemetry.recordRequestCompletion(
                    kind: .write,
                    nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                )
            }
            return
        }

        // Bounded concurrent multi-chunk write using zero-copy Data slices
        // (PDUSerializer reads via `withUnsafeBytes`, which is natively slice-safe).
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                func addNext() {
                    let chunk = plan[next]
                    next += 1
                    group.addTask { [self] in
                        if trackTelemetry {
                            try await writeChunk(
                                lba: chunk.lba,
                                payload: data[chunk.bytes],
                                blockSize: bs,
                                fua: effectiveFUA
                            )
                        } else {
                            try await rawWriteChunk(
                                lba: chunk.lba,
                                payload: data[chunk.bytes],
                                blockSize: bs,
                                fua: effectiveFUA
                            )
                        }
                    }
                }
                while next < min(Self.maxChunksInFlight, plan.count) { addNext() }
                while try await group.next() != nil {
                    if next < plan.count { addNext() }
                }
            }
            let gen = session.connectionGenerationSnapshot
            updateCacheHook?(offset, data, gen)
            if trackTelemetry {
                telemetry.recordRequestCompletion(
                    kind: .write,
                    nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
                )
            }
        } catch {
            invalidateCacheHook?(offset, data.count)
            if trackTelemetry {
                telemetry.recordCacheInvalidation()
            }
            throw error
        }
    }

    /// Chunked aligned read helper respecting `maxTransferBytes` (used by RMW).
    private func rawReadBlocksChunked(lba: UInt64, totalBlocks: Int, blockSize bs: Int, recordTelemetry: Bool) async throws -> Data {
        let blocksPerChunk = max(1, maxTransferBytes / bs)
        if totalBlocks <= blocksPerChunk {
            return recordTelemetry
                ? try await readChunk(lba: lba, blocks: totalBlocks, blockSize: bs)
                : try await rawReadChunk(lba: lba, blocks: totalBlocks, blockSize: bs)
        }
        var out = Data(capacity: totalBlocks * bs)
        var curLBA = lba
        var remaining = totalBlocks
        while remaining > 0 {
            let chunkBlocks = min(remaining, blocksPerChunk)
            let part = recordTelemetry
                ? try await readChunk(lba: curLBA, blocks: chunkBlocks, blockSize: bs)
                : try await rawReadChunk(lba: curLBA, blocks: chunkBlocks, blockSize: bs)
            out.append(part)
            curLBA &+= UInt64(chunkBlocks)
            remaining -= chunkBlocks
        }
        return out
    }

    /// Chunked aligned write helper respecting `maxTransferBytes` (used by RMW).
    private func rawWriteBlocksChunked(lba: UInt64, payload: Data, blockSize bs: Int, fua: Bool, recordTelemetry: Bool) async throws {
        let blocksPerChunk = max(1, maxTransferBytes / bs)
        let totalBlocks = payload.count / bs
        if totalBlocks <= blocksPerChunk {
            if recordTelemetry {
                try await writeChunk(lba: lba, payload: payload, blockSize: bs, fua: fua)
            } else {
                try await rawWriteChunk(lba: lba, payload: payload, blockSize: bs, fua: fua)
            }
            return
        }
        var curLBA = lba
        var cursor = payload.startIndex
        var remaining = totalBlocks
        while remaining > 0 {
            let chunkBlocks = min(remaining, blocksPerChunk)
            let byteLen = chunkBlocks * bs
            let slice = Data(payload[cursor ..< (cursor + byteLen)])
            if recordTelemetry {
                try await writeChunk(lba: curLBA, payload: slice, blockSize: bs, fua: fua)
            } else {
                try await rawWriteChunk(lba: curLBA, payload: slice, blockSize: bs, fua: fua)
            }
            curLBA &+= UInt64(chunkBlocks)
            cursor += byteLen
            remaining -= chunkBlocks
        }
    }

    /// Write an arbitrary byte range, performing a range-ordered read-modify-write
    /// when `offset` or `data.count` is not block-aligned.
    @discardableResult
    public func writeUnaligned(offset: UInt64, data: Data) async throws -> Int {
        let requestStartNanos = DispatchTime.now().uptimeNanoseconds
        let (bs, count) = try await readCapacity()
        let capacityBytes = UInt64(bs) * count
        let aligner = BlockAligner(blockSize: UInt64(bs), capacity: capacityBytes)
        guard let plan = aligner.plan(offset: offset, length: data.count) else {
            return 0
        }
        let payload = plan.count == data.count ? data : Data(data.prefix(plan.count))
        if plan.isExact {
            try await write(offset: plan.alignedOffset, data: payload)
            return plan.count
        }

        telemetry.recordWriteRequest(bytes: plan.count, isRMW: true)
        let firstLBA = plan.alignedOffset / UInt64(bs)
        let blockCount = UInt32(plan.alignedLength / bs)
        let lbaRange = LBARange(startLBA: firstLBA, blockCount: blockCount)

        if let sched = ensureScheduler(blockSize: bs) {
            try await sched.scheduleRMW(
                lbaRange: lbaRange,
                byteOffset: offset,
                data: payload,
                fua: writeThrough,
                recordRequestSize: false
            ) { [self] range, _, rmwPayload, fua in
                var block = try await rawReadBlocksChunked(
                    lba: range.startLBA,
                    totalBlocks: Int(range.blockCount),
                    blockSize: bs,
                    recordTelemetry: false
                )
                block.replaceSubrange(plan.skip ..< (plan.skip + plan.count), with: rmwPayload)
                try await rawWriteBlocksChunked(
                    lba: range.startLBA,
                    payload: block,
                    blockSize: bs,
                    fua: fua,
                    recordTelemetry: false
                )
            }
            telemetry.recordRequestCompletion(
                kind: .write,
                nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
            )
            return plan.count
        }

        await acquireStandardRMWLock()
        defer { releaseStandardRMWLock() }
        do {
            var block = try await rawReadBlocksChunked(
                lba: firstLBA,
                totalBlocks: Int(blockCount),
                blockSize: bs,
                recordTelemetry: true
            )
            block.replaceSubrange(plan.skip ..< (plan.skip + plan.count), with: payload)
            try await rawWriteBlocksChunked(
                lba: firstLBA,
                payload: block,
                blockSize: bs,
                fua: writeThrough,
                recordTelemetry: true
            )
            let gen = session.connectionGenerationSnapshot
            updateCacheHook?(plan.alignedOffset, block, gen)
            telemetry.recordRequestCompletion(
                kind: .write,
                nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
            )
            return plan.count
        } catch {
            invalidateCacheHook?(plan.alignedOffset, plan.alignedLength)
            telemetry.recordCacheInvalidation()
            throw error
        }
    }

    /// Commands one request may have outstanding; caps a single request at
    /// this many chunk copies regardless of its size.
    static let maxChunksInFlight = 8

    private nonisolated func rawWriteChunk(lba: UInt64, payload: Data, blockSize bs: Int, fua: Bool) async throws {
        let blocks = UInt32(payload.count / bs)
        var attempt = 0
        let result: SCSITaskResult
        while true {
            let res = try await session.executeWrite16(
                lun: lunAddress,
                lba: lba,
                blocks: blocks,
                data: payload,
                fua: fua
            )
            if res.isGood {
                result = res
                break
            }
            let sense = res.sense.flatMap(SenseData.init)
            guard sense?.key == 0x06, attempt < 2 else {
                result = res
                break
            }
            attempt += 1
        }
        guard result.isGood else {
            throw ISCSIBlockDeviceError.scsiError(
                status: result.status, sense: result.sense.flatMap(SenseData.init))
        }
        guard result.residualCount == 0 else {
            let actual = result.residualIsOverflow
                ? payload.count
                : max(0, payload.count - Int(result.residualCount))
            throw BlockDeviceError.shortTransfer(expected: payload.count, actual: actual)
        }
    }

    /// One WRITE(16). On failure the group cancels its siblings, so which
    /// chunks reached the medium is indeterminate; `DaemonStore.write` drops
    /// the whole overlap from its cache on any error for that reason.
    private nonisolated func writeChunk(lba: UInt64, payload: Data, blockSize bs: Int, fua: Bool? = nil) async throws {
        let effectiveFUA = fua ?? hotState.withLock { $0.writeThrough }
        telemetry.enterInFlight(commands: 1, bytes: payload.count)
        let startNanos = DispatchTime.now().uptimeNanoseconds
        defer { telemetry.leaveInFlight(commands: 1, bytes: payload.count) }
        try await rawWriteChunk(lba: lba, payload: payload, blockSize: bs, fua: effectiveFUA)
        let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
        telemetry.recordSCSICompletion(kind: .write, nanoseconds: elapsed, fua: effectiveFUA)
    }

    /// Probes VPD 0xB0 (Block Limits) and 0xB2 (Logical Block Provisioning)
    /// when `enableUnmap` is true. Never advertises UNMAP when `enableUnmap`
    /// is false or the target does not support it.
    public func unmapCapability() async throws -> BlockUnmapCapability {
        guard enableUnmap else { return .unsupported }
        if let cached = cachedUnmapCapability { return cached }
        let b2 = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.inquiryVPD(pageCode: 0xB2, allocationLength: 64),
            direction: .read(expectedLength: 64)
        ))
        guard b2.isGood, b2.data.count >= 8, (b2.data.u8(5) & 0x80) != 0 else {
            cachedUnmapCapability = .unsupported
            return .unsupported
        }
        let b0 = try await executeAbsorbingUnitAttention(SCSITask(
            lun: lunAddress,
            cdb: CDB.inquiryVPD(pageCode: 0xB0, allocationLength: 64),
            direction: .read(expectedLength: 64)
        ))
        guard b0.isGood, b0.data.count >= 32 else {
            cachedUnmapCapability = .unsupported
            return .unsupported
        }
        let maxLbaCount = b0.data.beU32(20)
        let maxDescCount = b0.data.beU32(24)
        let optGranularity = max(1, b0.data.beU32(28))
        guard maxLbaCount > 0, maxDescCount > 0 else {
            cachedUnmapCapability = .unsupported
            return .unsupported
        }
        let cap = BlockUnmapCapability(
            isSupported: true,
            maxUnmapLbaCount: maxLbaCount,
            maxUnmapBlockDescriptorCount: maxDescCount,
            optimalUnmapGranularity: optGranularity
        )
        cachedUnmapCapability = cap
        return cap
    }

    /// Splits caller UNMAP descriptors into SBC-4 compliant command batches
    /// bounded by VPD 0xB0 `maxUnmapLbaCount`, `maxUnmapBlockDescriptorCount`,
    /// and the 16-bit UNMAP CDB parameter list length limit (`4095` descriptors).
    static func batchUnmapDescriptors(
        _ descriptors: [BlockUnmapDescriptor],
        capability: BlockUnmapCapability
    ) -> [[BlockUnmapDescriptor]] {
        let maxLbaPerCmd = max(1, UInt64(capability.maxUnmapLbaCount))
        let maxDescsPerCmd = min(
            max(1, Int(capability.maxUnmapBlockDescriptorCount)),
            CDB.maxUnmapDescriptorsPerCommand
        )
        var expanded: [BlockUnmapDescriptor] = []
        expanded.reserveCapacity(descriptors.count)
        for desc in descriptors where desc.blockCount > 0 {
            var curLBA = desc.lba
            var remaining = UInt64(desc.blockCount)
            while remaining > 0 {
                let piece = min(remaining, maxLbaPerCmd)
                expanded.append(BlockUnmapDescriptor(lba: curLBA, blockCount: UInt32(piece)))
                curLBA &+= piece
                remaining -= piece
            }
        }
        guard !expanded.isEmpty else { return [] }
        var batches: [[BlockUnmapDescriptor]] = []
        var currentBatch: [BlockUnmapDescriptor] = []
        var currentBlocks: UInt64 = 0
        for desc in expanded {
            let blocks = UInt64(desc.blockCount)
            if !currentBatch.isEmpty && (currentBatch.count >= maxDescsPerCmd || currentBlocks + blocks > maxLbaPerCmd) {
                batches.append(currentBatch)
                currentBatch = []
                currentBlocks = 0
            }
            currentBatch.append(desc)
            currentBlocks += blocks
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }
        return batches
    }

    private func invalidateUnmapRanges(_ descriptors: [BlockUnmapDescriptor], blockSize bs: Int) {
        let bs64 = UInt64(bs)
        for desc in descriptors where desc.blockCount > 0 {
            let (byteLen, lenOverflow) = UInt64(desc.blockCount).multipliedReportingOverflow(by: bs64)
            let (byteOffset, offOverflow) = desc.lba.multipliedReportingOverflow(by: bs64)
            if !lenOverflow, !offOverflow, byteLen <= UInt64(Int.max) {
                invalidateCacheHook?(byteOffset, Int(byteLen))
                telemetry.recordCacheInvalidation()
            }
        }
    }

    private func rawUnmapBatches(_ batches: [[BlockUnmapDescriptor]]) async throws {
        for batch in batches {
            let paramList = CDB.unmapParameterList(descriptors: batch)
            let result = try await executeAbsorbingUnitAttention(SCSITask(
                lun: lunAddress,
                cdb: CDB.unmap(parameterListLength: UInt16(paramList.count)),
                direction: .write(paramList)
            ))
            guard result.isGood else {
                throw ISCSIBlockDeviceError.scsiError(
                    status: result.status,
                    sense: result.sense.flatMap(SenseData.init)
                )
            }
        }
    }

    public func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
        let cap = try await unmapCapability()
        guard cap.isSupported else {
            throw BlockDeviceError.unmapNotSupported
        }
        guard !descriptors.isEmpty else { return }
        let (bs, count) = try await readCapacity()
        var ranges: [LBARange] = []
        ranges.reserveCapacity(descriptors.count)
        for desc in descriptors {
            guard desc.lba <= count, UInt64(desc.blockCount) <= count - desc.lba else {
                throw BlockDeviceError.outOfRange(
                    lba: desc.lba,
                    blocks: desc.blockCount,
                    capacity: count
                )
            }
            if desc.blockCount > 0 {
                ranges.append(LBARange(startLBA: desc.lba, blockCount: desc.blockCount))
            }
        }
        let batches = Self.batchUnmapDescriptors(descriptors, capability: cap)
        guard !batches.isEmpty else { return }

        if let sched = ensureScheduler(blockSize: bs) {
            try await sched.scheduleUnmap(ranges: ranges) { [self] in
                await invalidateUnmapRanges(descriptors, blockSize: bs)
                do {
                    try await rawUnmapBatches(batches)
                    await invalidateUnmapRanges(descriptors, blockSize: bs)
                } catch {
                    await invalidateUnmapRanges(descriptors, blockSize: bs)
                    throw error
                }
            }
            return
        }

        invalidateUnmapRanges(descriptors, blockSize: bs)
        do {
            try await rawUnmapBatches(batches)
            invalidateUnmapRanges(descriptors, blockSize: bs)
        } catch {
            invalidateUnmapRanges(descriptors, blockSize: bs)
            throw error
        }
    }

    private nonisolated func rawFlush() async throws {
        var attempt = 0
        let result: SCSITaskResult
        while true {
            let res = try await session.executeSynchronizeCache16(lun: lunAddress)
            if res.isGood {
                result = res
                break
            }
            let sense = res.sense.flatMap(SenseData.init)
            guard sense?.key == 0x06, attempt < 2 else {
                result = res
                break
            }
            attempt += 1
        }
        guard result.isGood else {
            throw ISCSIBlockDeviceError.scsiError(status: result.status, sense: result.sense.flatMap(SenseData.init))
        }
    }

    public nonisolated func flush() async throws {
        let requestStartNanos = DispatchTime.now().uptimeNanoseconds
        let snap = hotState.withLock { $0 }
        let activeScheduler: IOScheduler?
        if snap.capacityKnown {
            if case .boundedRangeOrdered = schedulerPolicy, snap.scheduler == nil {
                activeScheduler = await ensureScheduler(blockSize: snap.blockSize)
            } else {
                activeScheduler = snap.scheduler
            }
        } else {
            activeScheduler = nil
        }
        if let sched = activeScheduler {
            try await sched.scheduleFlush { [self] in
                try await rawFlush()
            }
            telemetry.recordRequestCompletion(
                kind: .flush,
                nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
            )
            return
        }
        telemetry.enterInFlight(commands: 1, bytes: 0)
        let startNanos = DispatchTime.now().uptimeNanoseconds
        defer { telemetry.leaveInFlight(commands: 1, bytes: 0) }
        try await rawFlush()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- startNanos
        telemetry.recordSCSICompletion(kind: .flush, nanoseconds: elapsed)
        telemetry.recordRequestCompletion(
            kind: .flush,
            nanoseconds: DispatchTime.now().uptimeNanoseconds &- requestStartNanos
        )
    }

    private nonisolated func validate(offset: UInt64, length: Int, blockSize: Int, capacity: UInt64) throws -> (firstLBA: UInt64, totalBlocks: Int) {
        guard blockSize > 0, length >= 0 else {
            throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
        }
        let lba: UInt64
        let blocks: Int
        if (blockSize & (blockSize - 1)) == 0 {
            let mask = UInt64(blockSize - 1)
            let shift = blockSize.trailingZeroBitCount
            guard (offset & mask) == 0, (UInt64(length) & mask) == 0 else {
                throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
            }
            lba = offset >> shift
            blocks = length >> shift
        } else {
            guard offset % UInt64(blockSize) == 0, length % blockSize == 0 else {
                throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
            }
            lba = offset / UInt64(blockSize)
            blocks = length / blockSize
        }
        guard lba <= capacity, UInt64(blocks) <= capacity - lba else {
            throw BlockDeviceError.outOfRange(lba: lba, blocks: UInt32(clamping: blocks), capacity: capacity)
        }
        return (lba, blocks)
    }
}
