import Foundation

public struct BlockUnmapCapability: Sendable, Equatable, Codable {
    public let isSupported: Bool
    public let maxUnmapLbaCount: UInt32
    public let maxUnmapBlockDescriptorCount: UInt32
    public let optimalUnmapGranularity: UInt32

    public static let unsupported = BlockUnmapCapability(
        isSupported: false,
        maxUnmapLbaCount: 0,
        maxUnmapBlockDescriptorCount: 0,
        optimalUnmapGranularity: 0
    )

    public init(
        isSupported: Bool,
        maxUnmapLbaCount: UInt32,
        maxUnmapBlockDescriptorCount: UInt32,
        optimalUnmapGranularity: UInt32 = 1
    ) {
        self.isSupported = isSupported
        self.maxUnmapLbaCount = maxUnmapLbaCount
        self.maxUnmapBlockDescriptorCount = maxUnmapBlockDescriptorCount
        self.optimalUnmapGranularity = optimalUnmapGranularity
    }
}

/// One LBA extent for an UNMAP / deallocate command.
public struct BlockUnmapDescriptor: Sendable, Equatable, Hashable, Codable {
    public let lba: UInt64
    public let blockCount: UInt32

    public init(lba: UInt64, blockCount: UInt32) {
        self.lba = lba
        self.blockCount = blockCount
    }
}

public struct IOPersistenceOptions: Sendable, Equatable, Codable {
    public var forceUnitAccess: Bool
    public var bypassReadCache: Bool
    public var timeout: Duration?
    public var preferredMaxTransferBytes: Int?
    public var maxTransferCapBytes: Int?
    /// When `false`, the backend device skips duplicate per-device telemetry
    /// recording because the caller (e.g. `DirectSessionContext` on DriverKit)
    /// already records authoritative telemetry on `engine.telemetry`.
    public var recordBackendTelemetry: Bool

    public static let `default` = IOPersistenceOptions(
        forceUnitAccess: false,
        bypassReadCache: false,
        timeout: nil,
        preferredMaxTransferBytes: nil,
        maxTransferCapBytes: nil,
        recordBackendTelemetry: true
    )
    public static let writeThrough = IOPersistenceOptions(
        forceUnitAccess: true,
        bypassReadCache: false,
        timeout: nil,
        preferredMaxTransferBytes: nil,
        maxTransferCapBytes: nil,
        recordBackendTelemetry: true
    )

    public init(
        forceUnitAccess: Bool = false,
        bypassReadCache: Bool = false,
        timeout: Duration? = nil,
        preferredMaxTransferBytes: Int? = nil,
        maxTransferCapBytes: Int? = nil,
        recordBackendTelemetry: Bool = true
    ) {
        self.forceUnitAccess = forceUnitAccess
        self.bypassReadCache = bypassReadCache
        self.timeout = timeout
        self.preferredMaxTransferBytes = preferredMaxTransferBytes
        self.maxTransferCapBytes = maxTransferCapBytes
        self.recordBackendTelemetry = recordBackendTelemetry
    }

    private enum CodingKeys: String, CodingKey {
        case forceUnitAccess
        case bypassReadCache
        case timeout
        case preferredMaxTransferBytes
        case maxTransferCapBytes
        case recordBackendTelemetry
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.forceUnitAccess = try c.decode(Bool.self, forKey: .forceUnitAccess)
        self.bypassReadCache = try c.decode(Bool.self, forKey: .bypassReadCache)
        self.timeout = try c.decodeIfPresent(Duration.self, forKey: .timeout)
        self.preferredMaxTransferBytes = try c.decodeIfPresent(Int.self, forKey: .preferredMaxTransferBytes)
        self.maxTransferCapBytes = try c.decodeIfPresent(Int.self, forKey: .maxTransferCapBytes)
        self.recordBackendTelemetry = try c.decodeIfPresent(Bool.self, forKey: .recordBackendTelemetry) ?? true
    }
}

/// A linear, byte-addressable block device backed by a remote storage unit.
/// Translates byte offsets to LBAs and splits large transfers to respect the
/// negotiated burst/segment limits. This is the surface both backends (FSKit
/// file, dext HBA) consume via the daemon.
public protocol BlockDeviceBackend: Sendable {
    var blockSize: Int { get async }
    var blockCount: UInt64 { get async }
    var connectionGeneration: UInt64 { get async }
    /// Read `length` bytes at `offset` (both must be block-aligned).
    func read(offset: UInt64, length: Int) async throws -> Data
    /// Read `length` bytes at `offset` with explicit persistence/transfer options (`FUA`, transfer cap).
    func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data
    /// Write `data` at `offset` (block-aligned, whole blocks).
    func write(offset: UInt64, data: Data) async throws
    /// Write `data` at `offset` with explicit persistence options (FUA, timeout).
    func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws
    /// Flush the device cache (SCSI SYNCHRONIZE CACHE, NVMe Flush).
    func flush() async throws
    /// Negotiated UNMAP/TRIM capability; defaults to `.unsupported` so UNMAP
    /// is never advertised unless explicitly implemented and enabled.
    func unmapCapability() async throws -> BlockUnmapCapability
    /// Unmap (deallocate) LBA extents when `unmapCapability().isSupported` is true.
    func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws
    /// Geometry, fetched on first use and cached; `blockSize`/`blockCount`
    /// are the non-throwing view of the same answer.
    func readCapacity() async throws -> (blockSize: Int, blockCount: UInt64)
    /// Whether the device has a volatile write cache (SCSI WCE, NVMe VWC),
    /// so FUA and flushes decide durability. nil when the device did not say.
    func writeCacheEnabled() async throws -> Bool?
}

public extension BlockDeviceBackend {
    var connectionGeneration: UInt64 {
        get async { 1 }
    }

    func read(offset: UInt64, length: Int, options: IOPersistenceOptions) async throws -> Data {
        try await read(offset: offset, length: length)
    }

    func write(offset: UInt64, data: Data, options: IOPersistenceOptions) async throws {
        try await write(offset: offset, data: data)
    }

    func unmapCapability() async throws -> BlockUnmapCapability {
        .unsupported
    }

    func unmap(_ descriptors: [BlockUnmapDescriptor]) async throws {
        throw BlockDeviceError.unmapNotSupported
    }
}

public enum BlockDeviceError: Error, Equatable, Sendable {
    case notReady
    case misaligned(offset: UInt64, length: Int, blockSize: Int)
    case outOfRange(lba: UInt64, blocks: UInt32, capacity: UInt64)
    /// Capacity/geometry probe described a device that cannot exist; nothing
    /// the initiator does will make this target usable.
    case invalidGeometry(blockSize: Int, blockCount: UInt64, reason: String)
    case unmapNotSupported
    case operationTimedOut(String)
    /// Target returned GOOD status with fewer bytes than requested or a non-zero residual count.
    case shortTransfer(expected: Int, actual: Int)
}
