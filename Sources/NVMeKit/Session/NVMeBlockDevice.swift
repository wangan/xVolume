import Foundation
import os
import XVolumeCore

/// A linear, byte-addressable block device backed by one NVMe namespace —
/// the `ISCSIBlockDevice` twin, with the same chunking, the same in-flight
/// bound, and FUA on every write when `writeThrough` is set.
public actor NVMeBlockDevice: BlockDeviceBackend {
    private let controller: NVMeController
    public let nsid: UInt32
    private var cachedBlockSize: Int = 0
    private var cachedBlockCount: UInt64 = 0
    private var capacityKnown = false
    /// Lock-protected cache of namespace geometry once learned so hot-path
    /// reads, writes, and flushes bypass actor serialization on `NVMeBlockDevice`.
    private let capacitySnapshot = OSAllocatedUnfairLock<(blockSize: Int, blockCount: UInt64)?>(initialState: nil)

    /// Cap per-command transfer, further clamped to MDTS. 256 KiB for the
    /// same reasons as iSCSI (docs/queue-depth.md), and never above what one
    /// inbound PDU can carry: nvmet answers a read with a single C2HData for
    /// the whole transfer, so a larger cap would make every large read a
    /// protocol error. NLB is 16-bit, which this never approaches at any
    /// block size in use.
    private let requestedMaxTransferBytes: Int

    /// When true, every Write carries Force Unit Access. The FSKit frontend gets
    /// no barrier signal from FSKit, so with a volatile controller cache an
    /// acknowledged-but-cached write breaks APFS's ordering guarantees.
    private let writeThrough: Bool

    public init(controller: NVMeController, nsid: UInt32, maxTransferBytes: Int = 256 << 10,
                writeThrough: Bool = false) {
        self.controller = controller
        self.nsid = nsid
        self.requestedMaxTransferBytes = min(maxTransferBytes, NVMeController.maxIOTransferBytes)
        self.writeThrough = writeThrough
    }

    /// VWC from Identify Controller: never nil once the controller is up.
    public func writeCacheEnabled() async throws -> Bool? {
        await controller.volatileWriteCachePresent
    }

    public nonisolated var connectionGenerationSnapshot: UInt64 {
        controller.connectionGenerationSnapshot
    }

    public nonisolated var connectionGeneration: UInt64 {
        get async { controller.connectionGenerationSnapshot }
    }

    private func loadCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
        if capacityKnown { return (cachedBlockSize, cachedBlockCount) }
        let (blockSize, blockCount) = try await controller.identifyNamespace(nsid)
        cachedBlockSize = blockSize
        cachedBlockCount = blockCount
        capacityKnown = true
        capacitySnapshot.withLock { $0 = (blockSize, blockCount) }
        return (blockSize, blockCount)
    }

    /// Identify Namespace, cached after the first call.
    public nonisolated func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64) {
        if let cached = capacitySnapshot.withLock({ $0 }) {
            return cached
        }
        return try await loadCapacity()
    }

    public nonisolated var blockSize: Int {
        get async {
            if let cached = capacitySnapshot.withLock({ $0 }) { return cached.blockSize }
            return (try? await loadCapacity().blockSize) ?? 0
        }
    }

    public nonisolated var blockCount: UInt64 {
        get async {
            if let cached = capacitySnapshot.withLock({ $0 }) { return cached.blockCount }
            return (try? await loadCapacity().blockCount) ?? 0
        }
    }

    private nonisolated func effectiveMaxTransferBytes(cap: Int?) -> Int {
        var effectiveMax = min(requestedMaxTransferBytes, controller.maxTransferBytesSnapshot ?? Int.max)
        if let cap, cap > 0 {
            effectiveMax = min(effectiveMax, cap)
        }
        return effectiveMax
    }

    public nonisolated func read(offset: UInt64, length: Int) async throws -> Data {
        try await read(offset: offset, length: length, options: .default)
    }

    public nonisolated func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data {
        let (bs, count) = try await readCapacity()
        let (firstLBA, totalBlocks) = try Self.validate(offset: offset, length: length, blockSize: bs, capacity: count)
        guard length > 0 else { return Data() }
        let effectiveMax = effectiveMaxTransferBytes(cap: options.maxTransferCapBytes)
        let blocksPerChunk = max(1, Self.blocksForBytes(effectiveMax, blockSize: bs))

        if totalBlocks <= blocksPerChunk {
            return try await readChunk(lba: firstLBA, blocks: totalBlocks, blockSize: bs, fua: options.forceUnitAccess)
        }

        let chunkCount = (totalBlocks + blocksPerChunk - 1) / blocksPerChunk
        var plan: [(index: Int, lba: UInt64, blocks: Int)] = []
        plan.reserveCapacity(chunkCount)
        var lba = firstLBA
        var remaining = totalBlocks
        while remaining > 0 {
            let blocks = min(remaining, blocksPerChunk)
            plan.append((plan.count, lba, blocks))
            lba += UInt64(blocks)
            remaining -= blocks
        }

        let fua = options.forceUnitAccess
        let parts = try await withThrowingTaskGroup(
            of: (Int, Data).self, returning: [Data?].self
        ) { group in
            for chunk in plan {
                group.addTask { [self] in
                    (chunk.index, try await self.readChunk(lba: chunk.lba, blocks: chunk.blocks, blockSize: bs, fua: fua))
                }
            }
            var collected = [Data?](repeating: nil, count: plan.count)
            for try await (index, data) in group { collected[index] = data }
            return collected
        }

        var out = Data(capacity: length)
        for idx in 0 ..< plan.count {
            guard let part = parts[idx] else { throw BlockDeviceError.notReady }
            out.append(part)
        }
        return out
    }

    private nonisolated func readChunk(lba: UInt64, blocks: Int, blockSize bs: Int, fua: Bool = false) async throws -> Data {
        let completion = try await controller.executeBlockIO(
            opcode: NVMeOpcode.NVM.read,
            nsid: nsid,
            slba: lba,
            blocks: UInt32(blocks),
            fua: fua,
            expectedRead: blocks * bs
        )
        return completion.data
    }

    /// Chunks of one write pipeline concurrently, bounded: they are disjoint
    /// by construction, and disjoint FUA writes are each still durable when
    /// acknowledged, so write-through loses nothing.
    public nonisolated func write(offset: UInt64, data: Data) async throws {
        try await write(
            offset: offset,
            data: data,
            options: IOPersistenceOptions(forceUnitAccess: writeThrough)
        )
    }

    public nonisolated func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        let effectiveFUA = writeThrough || options.forceUnitAccess
        let (bs, count) = try await readCapacity()
        let (firstLBA, totalBlocks) = try Self.validate(offset: offset, length: data.count, blockSize: bs, capacity: count)
        guard !data.isEmpty else { return }
        let effectiveMax = effectiveMaxTransferBytes(cap: options.maxTransferCapBytes)
        let blocksPerChunk = max(1, Self.blocksForBytes(effectiveMax, blockSize: bs))

        if totalBlocks <= blocksPerChunk {
            try await writeChunk(lba: firstLBA, blocks: totalBlocks, payload: data, fua: effectiveFUA)
            return
        }

        let chunkCount = (totalBlocks + blocksPerChunk - 1) / blocksPerChunk
        var plan: [(lba: UInt64, blocks: Int, bytes: Range<Data.Index>)] = []
        plan.reserveCapacity(chunkCount)
        var lba = firstLBA
        var cursor = data.startIndex
        var remaining = totalBlocks
        while remaining > 0 {
            let blocks = min(remaining, blocksPerChunk)
            let byteLen = blocks * bs
            plan.append((lba, blocks, cursor ..< cursor + byteLen))
            lba += UInt64(blocks)
            cursor += byteLen
            remaining -= blocks
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func addNext() {
                let chunk = plan[next]
                next += 1
                group.addTask { [self] in
                    // Pass zero-copy Data slice directly; NVMeQueue and
                    // NVMeTCPSerializer handle non-zero startIndex slices natively.
                    try await self.writeChunk(lba: chunk.lba, blocks: chunk.blocks, payload: data[chunk.bytes], fua: effectiveFUA)
                }
            }
            while next < min(Self.maxChunksInFlight, plan.count) { addNext() }
            while try await group.next() != nil {
                if next < plan.count { addNext() }
            }
        }
    }

    /// Commands one request may have outstanding; the same bound as iSCSI.
    public static let maxChunksInFlight = 8

    private nonisolated func writeChunk(lba: UInt64, blocks: Int, payload: Data, fua: Bool) async throws {
        _ = try await controller.executeBlockIO(
            opcode: NVMeOpcode.NVM.write,
            nsid: nsid,
            slba: lba,
            blocks: UInt32(blocks),
            fua: fua,
            data: payload
        )
    }

    public nonisolated func flush() async throws {
        _ = try await controller.executeBlockIO(
            opcode: NVMeOpcode.NVM.flush,
            nsid: nsid,
            slba: 0,
            blocks: 0,
            fua: false
        )
    }

    @inline(__always)
    private static func blocksForBytes(_ bytes: Int, blockSize: Int) -> Int {
        if (blockSize & (blockSize - 1)) == 0 {
            return bytes >> blockSize.trailingZeroBitCount
        }
        return bytes / blockSize
    }

    @inline(__always)
    private static func validate(offset: UInt64, length: Int, blockSize: Int, capacity: UInt64) throws -> (firstLBA: UInt64, totalBlocks: Int) {
        guard blockSize > 0, length >= 0 else {
            throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
        }
        let lba: UInt64
        let totalBlocks: Int
        if (blockSize & (blockSize - 1)) == 0 {
            let shift = blockSize.trailingZeroBitCount
            let mask = UInt64(blockSize - 1)
            guard (offset & mask) == 0, (length & (blockSize - 1)) == 0 else {
                throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
            }
            lba = offset >> shift
            totalBlocks = length >> shift
        } else {
            guard offset % UInt64(blockSize) == 0, length % blockSize == 0 else {
                throw BlockDeviceError.misaligned(offset: offset, length: length, blockSize: blockSize)
            }
            lba = offset / UInt64(blockSize)
            totalBlocks = length / blockSize
        }
        guard lba <= capacity, UInt64(totalBlocks) <= capacity - lba else {
            throw BlockDeviceError.outOfRange(lba: lba, blocks: UInt32(clamping: totalBlocks), capacity: capacity)
        }
        return (lba, totalBlocks)
    }
}
