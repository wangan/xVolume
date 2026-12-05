//
//  XPCModels.swift
//  Data transfer objects for the daemon's XPC surface.
//
//  These cross the wire as `Data` holding Codable structs, not NSSecureCoding
//  classes: NSXPC's per-method class allowlisting is unchecked by the compiler
//  and fails silently at runtime; Codable is checked.
//

import Foundation

/// Protocol plugin identifier for a configured volume or session.
public enum VolumeProtocolKind: String, Codable, Sendable, CaseIterable {
    case iscsi
    case nvmeTCP
    case nvmeRDMA
    case nbd
    case rbd
    case aoe
    case smb
    case nfs
    case s3
    case virtualDisk

    /// Infer protocol kind from a target name when no explicit `protocolKind`
    /// is stored. NQN names (`nqn.*`) map to `.nvmeTCP`; everything else
    /// defaults to `.iscsi` for full backward compatibility with legacy records.
    public static func infer(targetName: String) -> VolumeProtocolKind {
        targetName.hasPrefix("nqn.") ? .nvmeTCP : .iscsi
    }

    public var isNVMe: Bool {
        self == .nvmeTCP || self == .nvmeRDMA
    }

    public var urlScheme: String {
        switch self {
        case .nvmeTCP, .nvmeRDMA:
            return "nvme"
        case .iscsi:
            return "iscsi"
        case .nbd:
            return "nbd"
        case .rbd:
            return "rbd"
        case .aoe:
            return "aoe"
        case .smb:
            return "smb"
        case .nfs:
            return "nfs"
        case .s3:
            return "s3"
        case .virtualDisk:
            return "vdisk"
        }
    }
}

/// Whether a record represents a client/initiator mount or a target-side export.
public enum VolumeRole: String, Codable, Sendable {
    case client
    case target
}

/// Identity and liveness of the running daemon. `SMAppService.status` cannot
/// answer either: `.enabled` only means launchd is willing to start the job.
/// This round trip distinguishes "approved and working" from "approved and
/// crashing".
public struct DaemonInfo: Codable, Sendable, Equatable {
    /// CFBundleShortVersionString of the app bundle the daemon shipped inside,
    /// or "local" when it is running loose from `swift run`.
    public let version: String
    /// CFBundleVersion, to tell two builds of the same marketing version apart.
    public let build: String
    public let pid: Int32
    /// True when the daemon skipped its XPC code-signing check because it was
    /// built with DEBUG. Surfaced so the UI can say so rather than looking
    /// identical to a hardened one.
    public let authorizationRelaxed: Bool
    /// The NVMe host NQN this daemon presents, for the user to add to a
    /// subsystem's allowed hosts. Optional so an app and a daemon of
    /// different builds decode each other's reply.
    public var hostNQN: String?
    /// The iSCSI initiator name (IQN) this daemon presents, for the user to
    /// add to a target's allowed initiators. Optional for the same reason.
    public var initiatorName: String?
    /// The app bundle this daemon runs from — which copy launchd actually
    /// starts. Optional so an app and an older daemon still decode each
    /// other; nil for a daemon not inside an .app (a loose `swift run`).
    public var bundlePath: String?
    /// True when the daemon includes the DriverKit virtual SCSI controller manager.
    /// Optional for backward compatibility with older daemons.
    public var driverKitCompiled: Bool?
    /// Sealed DriverKit authorization mode read from the daemon bundle's Info.plist
    /// ("userclient-access", "team-pinned", or "none").
    public var driverKitAuthMode: String?

    public init(version: String, build: String, pid: Int32, authorizationRelaxed: Bool,
                hostNQN: String? = nil, initiatorName: String? = nil,
                bundlePath: String? = nil,
                driverKitCompiled: Bool? = nil,
                driverKitAuthMode: String? = nil) {
        self.version = version
        self.build = build
        self.pid = pid
        self.authorizationRelaxed = authorizationRelaxed
        self.hostNQN = hostNQN
        self.initiatorName = initiatorName
        self.bundlePath = bundlePath
        self.driverKitCompiled = driverKitCompiled
        self.driverKitAuthMode = driverKitAuthMode
    }
}

/// User-selected storage backend preference (global default or per-target override).
/// `.auto` prefers DriverKit whenever ready and automatically falls back to FSKit.
public enum StorageBackendPreference: String, Codable, Sendable, CaseIterable, Equatable {
    case auto = "auto"
    case driverKitOnly = "driverkit"
    case fskitOnly = "fskit"
}

/// Concrete storage backend actually serving a mounted volume.
public enum VolumeStorageBackend: String, Codable, Sendable, Equatable {
    case driverKit = "driverkit"
    case fskit = "fskit"
}

/// Machine-readable reason why DriverKit cannot currently accept a new attach.
public enum DriverKitUnavailableReason: String, Codable, Sendable, Equatable {
    case dextNotEmbedded = "dext_not_embedded"
    case dextNotLoaded = "dext_not_loaded"
    case entitlementDenied = "entitlement_denied"
    case unsupportedHostOS = "unsupported_host_os"
    case unsafeControllerConstraints = "unsafe_controller_constraints"
    case slotOccupied = "slot_occupied"
    case bridgeError = "bridge_error"
}

/// Serializable snapshot of `xVolumeDext`'s live task counters.
public struct DriverKitStatsSnapshot: Codable, Sendable, Equatable {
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

/// Metadata for a target currently published through `io.wangan.xvolume.dext`.
public struct DriverKitAttachmentInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { targetID }
    public let targetID: String
    public let tag: String
    public let targetIQN: String
    public let lun: UInt64
    public let sessionHandle: String
    public let wholeDiskBSDName: String?
    public let volumePaths: [String]
    public let writeCacheBarrierVerified: Bool
    public let attachedAt: Date
    /// True when all currently mounted POSIX-ownership volumes on this attachment
    /// have `MNT_IGNORE_OWNERSHIP` (`noowners`) active. Optional for wire compatibility.
    public let ownersIgnored: Bool?
    /// True when all currently mounted volumes on this attachment have `MNT_NOATIME` active.
    public let noATime: Bool?

    public init(
        targetID: String,
        tag: String,
        targetIQN: String,
        lun: UInt64,
        sessionHandle: String,
        wholeDiskBSDName: String?,
        volumePaths: [String],
        writeCacheBarrierVerified: Bool,
        attachedAt: Date = Date(),
        ownersIgnored: Bool? = nil,
        noATime: Bool? = nil
    ) {
        self.targetID = targetID
        self.tag = tag
        self.targetIQN = targetIQN
        self.lun = lun
        self.sessionHandle = sessionHandle
        self.wholeDiskBSDName = wholeDiskBSDName
        self.volumePaths = volumePaths
        self.writeCacheBarrierVerified = writeCacheBarrierVerified
        self.attachedAt = attachedAt
        self.ownersIgnored = ownersIgnored
        self.noATime = noATime
    }

    public var devicePath: String? {
        guard let wholeDiskBSDName, !wholeDiskBSDName.isEmpty else { return nil }
        return wholeDiskBSDName.hasPrefix("/dev/") ? wholeDiskBSDName : "/dev/\(wholeDiskBSDName)"
    }
}

/// Live readiness and diagnostic report for the DriverKit virtual SCSI backend,
/// computed by `xvold` via IORegistry inspection and a non-owning stats probe.
public struct DriverKitStatus: Codable, Sendable, Equatable {
    public let dextLoaded: Bool
    public let userClientOpenable: Bool
    public let authMode: String
    public let hostOSCompatible: Bool
    public let controllerConstraintsSafe: Bool
    public let softwareIOEnabled: Bool
    public let allows27_2Bounce4K: Bool
    public let isReadyForAttach: Bool
    public let unavailableReason: DriverKitUnavailableReason?
    public let diagnosticSummary: String
    public let activeAttachment: DriverKitAttachmentInfo?
    public let stats: DriverKitStatsSnapshot?

    public init(
        dextLoaded: Bool,
        userClientOpenable: Bool,
        authMode: String,
        hostOSCompatible: Bool,
        controllerConstraintsSafe: Bool,
        softwareIOEnabled: Bool,
        allows27_2Bounce4K: Bool,
        isReadyForAttach: Bool,
        unavailableReason: DriverKitUnavailableReason?,
        diagnosticSummary: String,
        activeAttachment: DriverKitAttachmentInfo? = nil,
        stats: DriverKitStatsSnapshot? = nil
    ) {
        self.dextLoaded = dextLoaded
        self.userClientOpenable = userClientOpenable
        self.authMode = authMode
        self.hostOSCompatible = hostOSCompatible
        self.controllerConstraintsSafe = controllerConstraintsSafe
        self.softwareIOEnabled = softwareIOEnabled
        self.allows27_2Bounce4K = allows27_2Bounce4K
        self.isReadyForAttach = isReadyForAttach
        self.unavailableReason = unavailableReason
        self.diagnosticSummary = diagnosticSummary
        self.activeAttachment = activeAttachment
        self.stats = stats
    }
}

/// A target the user has configured. Persisted by the daemon; the CHAP *secret*
/// is deliberately not a field — it lives in the keychain and is referenced by
/// `id`, so a targets file that leaks discloses no credentials.
///
/// One record type across protocols: legacy records have no stored
/// `protocolKind` and infer it from `targetIQN` (`nqn.` -> `.nvmeTCP`,
/// otherwise `.iscsi`), keeping every pre-existing `targets.json` 100%
/// decodable without migration loss.
public struct TargetRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var host: String
    public var port: UInt16
    /// The target name: an IQN, or for NVMe the subsystem NQN.
    public var targetIQN: String
    /// The LUN, or for NVMe the namespace ID (which starts at 1).
    public var lun: UInt64
    /// CHAP username, if the target requires authentication. Keyed by `id` in
    /// the keychain rather than by username, because two targets can legitimately
    /// share a username with different secrets.
    public var chapUser: String?
    /// Mutual CHAP: we authenticate the target too.
    public var mutualChapUser: String?
    public var autoAttach: Bool
    /// Durability trade-off, as the user configured it. nil (the default, and
    /// what every pre-0.3.9 record decodes as) means write-through: FUA on
    /// every write. N > 0 means no FUA and a SYNCHRONIZE CACHE every N
    /// seconds; 0 means the user has declared the target's cache non-volatile
    /// and wants no periodic flush at all. See `FlushPolicy`.
    public var flushIntervalSeconds: Int?
    /// Pins this LUN's readahead depth, overriding the adaptive controller.
    /// nil (every record, unless hand-edited) means `ReadaheadDepthController`
    /// sets depth from measured waste. No UI; exists to hold depth still for
    /// debugging or A/B measurement. See `WorkloadProfile`.
    public var workloadProfile: String?
    /// BSD name of the interface this target's connections must use
    /// ("en18"). nil: macOS routing chooses, as before 0.7.0.
    public var networkInterface: String?
    /// When `networkInterface` cannot carry the connection: nil/false fails
    /// it (strict), true falls back to macOS routing (prefer).
    public var interfaceFallback: Bool?
    /// Local disk cache size in GB (GiB), 1…16, used only while attached.
    /// nil — and any other value — is off. See `DiskChunkTier`.
    public var localCacheGB: Int?
    /// Per-target opt-in for bounded sequential write batching and the macOS
    /// 27 uncached DiskImages2 path. Existing records remain compatible.
    public var optimizeSequentialWrites: Bool?
    /// Explicit protocol plugin kind (nil for legacy records, which infer from `targetIQN`).
    public var protocolKind: VolumeProtocolKind?
    /// Optional URI for future transports / remote filesystems / virtual disks.
    public var endpointURI: String?
    /// Optional client/target role (nil defaults to `.client`).
    public var role: VolumeRole?
    /// Optional additional portals for MPIO / multipath failover.
    public var additionalPortals: [TargetPortal]?
    /// Optional per-target storage backend override (nil follows the app's
    /// global default, which is `.auto` — DriverKit first with FSKit fallback).
    public var preferredBackend: StorageBackendPreference?

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case host
        case port
        case targetIQN
        case lun
        case chapUser
        case mutualChapUser
        case autoAttach
        case flushIntervalSeconds
        case workloadProfile
        case networkInterface
        case interfaceFallback
        case localCacheGB
        case optimizeSequentialWrites
        case protocolKind
        case endpointURI
        case role
        case additionalPortals
        case preferredBackend
    }

    public init(id: String, displayName: String, host: String, port: UInt16 = 3260,
                targetIQN: String, lun: UInt64 = 0, chapUser: String? = nil,
                mutualChapUser: String? = nil, autoAttach: Bool = false,
                flushIntervalSeconds: Int? = nil, workloadProfile: String? = nil,
                networkInterface: String? = nil, interfaceFallback: Bool? = nil,
                localCacheGB: Int? = nil, optimizeSequentialWrites: Bool? = nil,
                protocolKind: VolumeProtocolKind? = nil, endpointURI: String? = nil,
                role: VolumeRole? = nil, additionalPortals: [TargetPortal]? = nil,
                preferredBackend: StorageBackendPreference? = nil) {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.port = port
        self.targetIQN = targetIQN
        self.lun = lun
        self.chapUser = chapUser
        self.mutualChapUser = mutualChapUser
        self.autoAttach = autoAttach
        self.flushIntervalSeconds = flushIntervalSeconds
        self.workloadProfile = workloadProfile
        self.networkInterface = networkInterface
        self.interfaceFallback = interfaceFallback
        self.localCacheGB = localCacheGB
        self.optimizeSequentialWrites = optimizeSequentialWrites
        self.protocolKind = protocolKind
        self.endpointURI = endpointURI
        self.role = role
        self.additionalPortals = additionalPortals
        self.preferredBackend = preferredBackend
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(UInt16.self, forKey: .port)
        targetIQN = try container.decode(String.self, forKey: .targetIQN)
        lun = try container.decode(UInt64.self, forKey: .lun)
        chapUser = try container.decodeIfPresent(String.self, forKey: .chapUser)
        mutualChapUser = try container.decodeIfPresent(String.self, forKey: .mutualChapUser)
        autoAttach = try container.decode(Bool.self, forKey: .autoAttach)
        flushIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .flushIntervalSeconds)
        workloadProfile = try container.decodeIfPresent(String.self, forKey: .workloadProfile)
        networkInterface = try container.decodeIfPresent(String.self, forKey: .networkInterface)
        interfaceFallback = try container.decodeIfPresent(Bool.self, forKey: .interfaceFallback)
        localCacheGB = try container.decodeIfPresent(Int.self, forKey: .localCacheGB)
        optimizeSequentialWrites = try container.decodeIfPresent(Bool.self, forKey: .optimizeSequentialWrites)
        protocolKind = try container.decodeIfPresent(VolumeProtocolKind.self, forKey: .protocolKind)
        endpointURI = try container.decodeIfPresent(String.self, forKey: .endpointURI)
        role = try container.decodeIfPresent(VolumeRole.self, forKey: .role)
        additionalPortals = try container.decodeIfPresent([TargetPortal].self, forKey: .additionalPortals)
        preferredBackend = try container.decodeIfPresent(StorageBackendPreference.self, forKey: .preferredBackend)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encode(targetIQN, forKey: .targetIQN)
        try container.encode(lun, forKey: .lun)
        try container.encodeIfPresent(chapUser, forKey: .chapUser)
        try container.encodeIfPresent(mutualChapUser, forKey: .mutualChapUser)
        try container.encode(autoAttach, forKey: .autoAttach)
        try container.encodeIfPresent(flushIntervalSeconds, forKey: .flushIntervalSeconds)
        try container.encodeIfPresent(workloadProfile, forKey: .workloadProfile)
        try container.encodeIfPresent(networkInterface, forKey: .networkInterface)
        try container.encodeIfPresent(interfaceFallback, forKey: .interfaceFallback)
        try container.encodeIfPresent(localCacheGB, forKey: .localCacheGB)
        try container.encodeIfPresent(optimizeSequentialWrites, forKey: .optimizeSequentialWrites)
        try container.encodeIfPresent(protocolKind, forKey: .protocolKind)
        try container.encodeIfPresent(endpointURI, forKey: .endpointURI)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(additionalPortals, forKey: .additionalPortals)
        try container.encodeIfPresent(preferredBackend, forKey: .preferredBackend)
    }

    /// Explicit `protocolKind` when present; otherwise inferred from `targetIQN`.
    public var effectiveProtocolKind: VolumeProtocolKind {
        protocolKind ?? VolumeProtocolKind.infer(targetName: targetIQN)
    }

    /// Derived from `effectiveProtocolKind`, never stored separately.
    public var isNVMe: Bool { effectiveProtocolKind.isNVMe }

    /// This profile never silently changes durability or another protocol.
    public var usesSequentialWriteOptimization: Bool {
        optimizeSequentialWrites == true && flushIntervalSeconds == nil && !isNVMe
    }

    /// The pin every connection for this target uses, or nil for macOS
    /// routing. Derived, never stored.
    public var interfaceBinding: InterfaceBinding? {
        InterfaceBinding.named(networkInterface, fallback: interfaceFallback ?? false)
    }

    /// The cache size in bytes; 0 when off. A hand-edited value outside
    /// 1…16 is off rather than clamped: a typo must not silently claim disk.
    public var localCacheBytes: Int {
        guard let gb = localCacheGB, (1 ... 16).contains(gb) else { return 0 }
        return gb << 30
    }
}

/// How much speculation a LUN's access pattern justifies.
///
/// Measured: deeper readahead never moved the hit rate, only queue occupancy
/// and wasted bandwidth (docs/performance.md), so this is no longer a
/// user-facing choice — `ReadaheadDepthController` steers depth from measured
/// waste, and these survive only as a debugging override in targets.json.
/// Stored as the symbolic name so the hand-editable file cannot hold values
/// the editor cannot represent.
public enum WorkloadProfile: String, Sendable {
    /// Scattered small reads: a database, or a VM image being booted.
    case randomAccess = "random"
    /// A middling override. No longer a default — nothing is, since an
    /// unpinned target is steered by `ReadaheadDepthController`.
    case mixed = "mixed"
    /// Long sequential reads: media files, backups, bulk copies.
    case sequential = "sequential"

    /// Readahead budget. `ReadaheadPolicy` divides this by the chunk size to
    /// get the depth cap, so at the usual 256 KiB chunk these are depths 2, 8
    /// and 16.
    public var readaheadBudgetBytes: Int {
        switch self {
        case .randomAccess: return 512 << 10
        case .mixed: return 2 << 20
        case .sequential: return 4 << 20
        }
    }

    /// The readahead budget a stored `TargetRecord.workloadProfile` pins, or
    /// nil for no override — which is the normal case, and means
    /// `ReadaheadDepthController` chooses the depth instead. An unrecognised
    /// string pins nothing: targets.json is hand-editable, and a typo must not
    /// silently fix how deeply a volume reads ahead.
    public static func pinnedBudgetBytes(stored: String?) -> Int? {
        stored.flatMap(WorkloadProfile.init(rawValue:))?.readaheadBudgetBytes
    }
}

/// What keeps an acknowledged write from being a lie.
///
/// FSKit never delivers a barrier,
/// so the initiator cannot know when the filesystem above the disk image
/// wanted a flush. `.writeThrough` closes that hole per-write with FUA and is
/// the only mode that preserves APFS's ordering assumptions; the other two
/// trade that away and are only genuinely safe when the target's cache is
/// non-volatile. Derived from `TargetRecord.flushIntervalSeconds` rather than
/// stored, so the persisted format stays a plain optional integer.
public enum FlushPolicy: Sendable, Equatable {
    /// Every WRITE carries FUA. The default.
    case writeThrough
    /// No FUA; SYNCHRONIZE CACHE every `seconds`, and always on detach.
    /// Bounds staleness after a power cut, but not corruption: between
    /// flushes the target destages in arbitrary order.
    case interval(seconds: Int)
    /// No FUA and no periodic flush; the user has declared the target's cache
    /// non-volatile. Still flushes on detach.
    case never

    public init(intervalSeconds: Int?) {
        switch intervalSeconds {
        case nil: self = .writeThrough
        case 0: self = .never
        case let n? where n > 0: self = .interval(seconds: n)
        // The record file is hand-editable; a nonsense value must not
        // silently become a durability downgrade.
        case .some: self = .writeThrough
        }
    }
}

/// One target as advertised by a portal's SendTargets response.
public struct DiscoveredTargetInfo: Codable, Sendable, Equatable {
    public var targetIQN: String
    public var addresses: [String]

    public init(targetIQN: String, addresses: [String]) {
        self.targetIQN = targetIQN
        self.addresses = addresses
    }
}

/// One LUN behind a target, from REPORT LUNS.
public struct LUNInfo: Codable, Sendable, Equatable {
    public var lun: UInt64
    public var blockSize: Int?
    public var blockCount: UInt64?

    public var byteCount: UInt64? {
        guard let blockSize, let blockCount else { return nil }
        return UInt64(blockSize) * blockCount
    }

    public init(lun: UInt64, blockSize: Int? = nil, blockCount: UInt64? = nil) {
        self.lun = lun
        self.blockSize = blockSize
        self.blockCount = blockCount
    }
}

/// Live transport health reported by `SessionLiveMetrics` without hopping onto
/// the underlying protocol actor.
public enum SessionLinkState: String, Codable, Sendable, Equatable {
    case connected
    case recovering
    case degraded
}

/// Ultra-lightweight, zero-CoW live metrics payload for one active session,
/// sampled on demand by the GUI's Sessions monitor without touching histogram
/// arrays or blocking protocol I/O actors.
public struct SessionLiveMetrics: Codable, Sendable, Equatable, Identifiable {
    public var id: String { handle }
    public let handle: String
    public let targetIQN: String
    public let lun: UInt64
    public let backend: VolumeStorageBackend?
    public let linkState: SessionLinkState
    public let connectionGeneration: UInt64
    public let recoveryCount: Int
    public let writeThrough: Bool
    public let barrierManagedWriteCache: Bool
    public let interfaceName: String?
    public let interfaceFallbackFrom: String?
    public let startedAt: Date
    public let slowOperationCount: Int
    public let longestOperationMs: Double
    public let counters: IOTelemetryLiveCounters

    public var isNVMe: Bool { VolumeProtocolKind.infer(targetName: targetIQN).isNVMe }

    public init(
        handle: String,
        targetIQN: String,
        lun: UInt64,
        backend: VolumeStorageBackend? = nil,
        linkState: SessionLinkState = .connected,
        connectionGeneration: UInt64 = 0,
        recoveryCount: Int = 0,
        writeThrough: Bool = true,
        barrierManagedWriteCache: Bool = false,
        interfaceName: String? = nil,
        interfaceFallbackFrom: String? = nil,
        startedAt: Date = Date(),
        slowOperationCount: Int = 0,
        longestOperationMs: Double = 0,
        counters: IOTelemetryLiveCounters = IOTelemetryLiveCounters()
    ) {
        self.handle = handle
        self.targetIQN = targetIQN
        self.lun = lun
        self.backend = backend
        self.linkState = linkState
        self.connectionGeneration = connectionGeneration
        self.recoveryCount = recoveryCount
        self.writeThrough = writeThrough
        self.barrierManagedWriteCache = barrierManagedWriteCache
        self.interfaceName = interfaceName
        self.interfaceFallbackFrom = interfaceFallbackFrom
        self.startedAt = startedAt
        self.slowOperationCount = slowOperationCount
        self.longestOperationMs = longestOperationMs
        self.counters = counters
    }
}

/// Aggregated low-overhead live monitoring payload returned by `listSessionLiveMetrics`.
public struct SessionMonitorSnapshot: Codable, Sendable, Equatable {
    public let sampledAtUptimeNanos: UInt64
    public let sessions: [SessionLiveMetrics]
    public let driverKitAttachment: DriverKitAttachmentInfo?
    public let driverKitStats: DriverKitStatsSnapshot?
    public let driverKitSoftwareIOEnabled: Bool?

    public init(
        sampledAtUptimeNanos: UInt64 = DispatchTime.now().uptimeNanoseconds,
        sessions: [SessionLiveMetrics] = [],
        driverKitAttachment: DriverKitAttachmentInfo? = nil,
        driverKitStats: DriverKitStatsSnapshot? = nil,
        driverKitSoftwareIOEnabled: Bool? = nil
    ) {
        self.sampledAtUptimeNanos = sampledAtUptimeNanos
        self.sessions = sessions
        self.driverKitAttachment = driverKitAttachment
        self.driverKitStats = driverKitStats
        self.driverKitSoftwareIOEnabled = driverKitSoftwareIOEnabled
    }
}

/// Real-time rates derived client-side from two consecutive `IOTelemetryLiveCounters`
/// samples, keeping all rolling history and smoothing out of `xvold`.
public struct SessionRateDelta: Sendable, Equatable {
    public let elapsedSeconds: Double
    public let readBytesPerSecond: Double
    public let writeBytesPerSecond: Double
    public let readIOPS: Double
    public let writeIOPS: Double
    public let flushOpsPerSecond: Double
    public let intervalReadLatencyMs: Double?
    public let intervalWriteLatencyMs: Double?
    public let intervalFlushLatencyMs: Double?

    public static let zero = SessionRateDelta(
        elapsedSeconds: 0,
        readBytesPerSecond: 0,
        writeBytesPerSecond: 0,
        readIOPS: 0,
        writeIOPS: 0,
        flushOpsPerSecond: 0,
        intervalReadLatencyMs: nil,
        intervalWriteLatencyMs: nil,
        intervalFlushLatencyMs: nil
    )

    public static func between(
        previous: IOTelemetryLiveCounters,
        current: IOTelemetryLiveCounters
    ) -> SessionRateDelta {
        guard current.sampledAtUptimeNanos > previous.sampledAtUptimeNanos else {
            return .zero
        }
        let elapsedSeconds = Double(current.sampledAtUptimeNanos - previous.sampledAtUptimeNanos) / 1_000_000_000.0
        guard elapsedSeconds >= 0.05 else {
            return .zero
        }

        let dReadBytes = current.readBytes >= previous.readBytes ? (current.readBytes - previous.readBytes) : 0
        let dWriteBytes = current.writeBytes >= previous.writeBytes ? (current.writeBytes - previous.writeBytes) : 0
        let dReadOps = current.readOps >= previous.readOps ? (current.readOps - previous.readOps) : 0
        let dWriteOps = current.writeOps >= previous.writeOps ? (current.writeOps - previous.writeOps) : 0
        let dFlushOps = current.flushOps >= previous.flushOps ? (current.flushOps - previous.flushOps) : 0

        let readLatMs: Double? = {
            guard current.readLatencyCount > previous.readLatencyCount,
                  current.readLatencySumNanos >= previous.readLatencySumNanos else { return nil }
            let dCount = current.readLatencyCount - previous.readLatencyCount
            let dSum = current.readLatencySumNanos - previous.readLatencySumNanos
            return (dSum / Double(dCount)) / 1_000_000.0
        }()

        let writeLatMs: Double? = {
            guard current.writeLatencyCount > previous.writeLatencyCount,
                  current.writeLatencySumNanos >= previous.writeLatencySumNanos else { return nil }
            let dCount = current.writeLatencyCount - previous.writeLatencyCount
            let dSum = current.writeLatencySumNanos - previous.writeLatencySumNanos
            return (dSum / Double(dCount)) / 1_000_000.0
        }()

        let flushLatMs: Double? = {
            guard current.flushLatencyCount > previous.flushLatencyCount,
                  current.flushLatencySumNanos >= previous.flushLatencySumNanos else { return nil }
            let dCount = current.flushLatencyCount - previous.flushLatencyCount
            let dSum = current.flushLatencySumNanos - previous.flushLatencySumNanos
            return (dSum / Double(dCount)) / 1_000_000.0
        }()

        return SessionRateDelta(
            elapsedSeconds: elapsedSeconds,
            readBytesPerSecond: Double(dReadBytes) / elapsedSeconds,
            writeBytesPerSecond: Double(dWriteBytes) / elapsedSeconds,
            readIOPS: Double(dReadOps) / elapsedSeconds,
            writeIOPS: Double(dWriteOps) / elapsedSeconds,
            flushOpsPerSecond: Double(dFlushOps) / elapsedSeconds,
            intervalReadLatencyMs: readLatMs,
            intervalWriteLatencyMs: writeLatMs,
            intervalFlushLatencyMs: flushLatMs
        )
    }
}

/// Everything known about a live session — deliberately generous: this is
/// what turns "it was slow" into an actionable bug report.
public struct SessionInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { handle }
    public var handle: String
    public var targetIQN: String
    public var lun: UInt64
    public var blockSize: Int?
    public var blockCount: UInt64?
    /// nil when the target returned no caching mode page.
    public var writeCacheEnabled: Bool?
    /// Whether we force FUA on every write, which is what makes durability
    /// independent of a flush the FSKit path never receives.
    public var writeThrough: Bool
    /// How many times this session has been transparently rebuilt under a
    /// dropped connection. Non-zero is not an error, but it is the first thing
    /// worth knowing when someone reports intermittent slowness.
    public var recoveryCount: Int
    /// Negotiated login parameters, as label/value pairs ready to display.
    /// A dictionary rather than a mirror of OperationalParameters so that adding
    /// a parameter to the engine does not break the wire format.
    public var negotiated: [String: String]
    /// The interface the session's current connection runs over. nil when
    /// unknown: an older daemon, or an in-memory transport.
    public var interfaceName: String?
    /// The pinned interface a prefer-mode connection fell back from.
    public var interfaceFallbackFrom: String?
    /// Actual backend policy, not inferred from the FSKit sandbox's defaults.
    public var backendSchedulerPolicy: String?
    public var maximumWriteCommandBytes: Int?
    public var backendTelemetry: IOTelemetryReport?
    /// Storage backend serving this session (`.driverKit` or `.fskit`), optional for wire compatibility.
    public var backend: VolumeStorageBackend?
    /// True when DriverKit verified kernel `WriteCacheState=true` and enabled
    /// native `SYNCHRONIZE CACHE` + CDB `FUA` barrier-managed write caching.
    public var barrierManagedWriteCache: Bool?
    /// When the daemon established this session.
    public var startedAt: Date?
    /// Count of operations taking >= `slowOperationThreshold` (1s) and max duration in ms.
    public var slowOperationCount: Int?
    public var longestOperationMs: Double?
    /// Lightweight live counters captured alongside the full detail snapshot.
    public var liveMetrics: SessionLiveMetrics?

    public var byteCount: UInt64? {
        guard let blockSize, let blockCount else { return nil }
        return UInt64(blockSize) * blockCount
    }

    /// Derived from the name, never stored.
    public var isNVMe: Bool { VolumeProtocolKind.infer(targetName: targetIQN).isNVMe }

    public init(handle: String, targetIQN: String, lun: UInt64,
                blockSize: Int? = nil, blockCount: UInt64? = nil,
                writeCacheEnabled: Bool? = nil, writeThrough: Bool,
                recoveryCount: Int, negotiated: [String: String],
                interfaceName: String? = nil, interfaceFallbackFrom: String? = nil,
                backendSchedulerPolicy: String? = nil, maximumWriteCommandBytes: Int? = nil,
                backendTelemetry: IOTelemetryReport? = nil,
                backend: VolumeStorageBackend? = nil,
                barrierManagedWriteCache: Bool? = nil,
                startedAt: Date? = nil,
                slowOperationCount: Int? = nil,
                longestOperationMs: Double? = nil,
                liveMetrics: SessionLiveMetrics? = nil) {
        self.handle = handle
        self.targetIQN = targetIQN
        self.lun = lun
        self.blockSize = blockSize
        self.blockCount = blockCount
        self.writeCacheEnabled = writeCacheEnabled
        self.writeThrough = writeThrough
        self.recoveryCount = recoveryCount
        self.negotiated = negotiated
        self.interfaceName = interfaceName
        self.interfaceFallbackFrom = interfaceFallbackFrom
        self.backendSchedulerPolicy = backendSchedulerPolicy
        self.maximumWriteCommandBytes = maximumWriteCommandBytes
        self.backendTelemetry = backendTelemetry
        self.backend = backend
        self.barrierManagedWriteCache = barrierManagedWriteCache
        self.startedAt = startedAt
        self.slowOperationCount = slowOperationCount
        self.longestOperationMs = longestOperationMs
        self.liveMetrics = liveMetrics
    }
}

/// Summary of one target parsed from an external `targets.json` configuration
/// for previewing or reporting a read-only import into `xVolume`.
public struct TargetImportSummary: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let displayName: String
    public let host: String
    public let port: UInt16
    public let targetIQN: String
    public let lun: UInt64
    public let protocolKind: VolumeProtocolKind
    public let chapUser: String?
    public let mutualChapUser: String?
    public let needsCredentialReentry: Bool

    public init(
        id: String,
        displayName: String,
        host: String,
        port: UInt16,
        targetIQN: String,
        lun: UInt64,
        protocolKind: VolumeProtocolKind,
        chapUser: String?,
        mutualChapUser: String?,
        needsCredentialReentry: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.port = port
        self.targetIQN = targetIQN
        self.lun = lun
        self.protocolKind = protocolKind
        self.chapUser = chapUser
        self.mutualChapUser = mutualChapUser
        self.needsCredentialReentry = needsCredentialReentry
    }
}

/// Result of previewing (`dryRun == true`) or executing (`dryRun == false`) a
/// read-only import of target records into `xVolume`.
public struct TargetImportReport: Sendable, Equatable, Codable {
    public static let defaultDestinationKeychainService = "io.wangan.xvolume.credentials"

    public let sourcePath: String
    public let destinationPath: String
    public let keychainService: String
    public let dryRun: Bool
    public let sourceExists: Bool
    public let importedCount: Int
    public let skippedCount: Int
    public let importedTargets: [TargetImportSummary]
    public let skippedTargets: [TargetImportSummary]
    public let targetsNeedingCredentials: [TargetImportSummary]

    public init(
        sourcePath: String,
        destinationPath: String,
        keychainService: String = TargetImportReport.defaultDestinationKeychainService,
        dryRun: Bool,
        sourceExists: Bool,
        importedTargets: [TargetImportSummary],
        skippedTargets: [TargetImportSummary],
        targetsNeedingCredentials: [TargetImportSummary]
    ) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.keychainService = keychainService
        self.dryRun = dryRun
        self.sourceExists = sourceExists
        self.importedCount = importedTargets.count
        self.skippedCount = skippedTargets.count
        self.importedTargets = importedTargets
        self.skippedTargets = skippedTargets
        self.targetsNeedingCredentials = targetsNeedingCredentials
    }
}
