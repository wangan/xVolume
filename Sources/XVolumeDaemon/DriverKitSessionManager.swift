//
//  DriverKitSessionManager.swift
//  Daemon-hosted lifecycle manager for DriverKit virtual SCSI LUN publication,
//  kernel write-cache barrier verification, probe self-healing, and safe
//  pre-detach volume unmounting (`DextPreDetachUnmountCoordinator`).
//

#if canImport(IOKit) && canImport(DiskArbitration) && canImport(Network)
import Darwin
import Foundation
import IOKit
import XVolumeCore
import iSCSIKit
import os

public enum DriverKitSessionError: LocalizedError, Sendable, Equatable {
    case unavailable(reason: DriverKitUnavailableReason, detail: String)
    case slotOccupied(activeTargetID: String, activeTargetName: String)
    case volumeBusy(detail: String)
    case incompleteDetach(detail: String)
    case targetNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(_, let detail):
            return detail
        case .slotOccupied(_, let activeName):
            return "DriverKit virtual SCSI controller is currently serving “\(activeName)”."
        case .volumeBusy(let detail):
            return detail
        case .incompleteDetach(let detail):
            return "DriverKit detach did not finish cleanly: \(detail)"
        case .targetNotFound(let id):
            return "Configured target \(id) was not found."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unavailable(let reason, _):
            switch reason {
            case .dextNotEmbedded, .dextNotLoaded:
                return "Activate the xVolume DriverKit extension in Setup, then allow it in System Settings → General → Login Items & Extensions → Driver Extensions."
            case .entitlementDenied:
                return "Ensure xVolume was signed with an authorized DriverKit profile (team-pinned Apple Development profile or approved userclient-access profile) and reinstall the background service."
            case .unsupportedHostOS:
                return "Use the FSKit backend on this macOS version, or upgrade to macOS 27.3+ (or build with macOS 27.2 bounce-safe DriverKit support)."
            case .unsafeControllerConstraints:
                return "Re-activate the latest xVolume DriverKit extension (4 KiB bounce-safe mode) in Setup, or fall back to FSKit."
            case .slotOccupied:
                return "Detach the active DriverKit volume first, or use Auto mode so additional volumes fall back to FSKit."
            case .bridgeError:
                return "Check Setup → Diagnostics and try re-activating the DriverKit extension."
            }
        case .slotOccupied:
            return "Detach the currently mounted DriverKit volume first, or use Auto mode to mount additional volumes via FSKit."
        case .volumeBusy:
            return "Close files or apps using this volume and try again, or choose Force Eject."
        case .incompleteDetach:
            return "Retry detaching once I/O completes."
        case .targetNotFound:
            return "Refresh your target list and try again."
        }
    }

    public func toNSError() -> NSError {
        switch self {
        case .volumeBusy(let detail):
            var userInfo: [String: Any] = [NSLocalizedDescriptionKey: detail]
            if let suggestion = recoverySuggestion {
                userInfo[NSLocalizedRecoverySuggestionErrorKey] = suggestion
            }
            return NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY), userInfo: userInfo)
        default:
            var userInfo: [String: Any] = [
                NSLocalizedDescriptionKey: errorDescription ?? "DriverKit error",
            ]
            if let suggestion = recoverySuggestion {
                userInfo[NSLocalizedRecoverySuggestionErrorKey] = suggestion
            }
            return NSError(domain: "io.wangan.xvolume.driverkit", code: errorCode, userInfo: userInfo)
        }
    }

    private var errorCode: Int {
        switch self {
        case .unavailable: return 1001
        case .slotOccupied: return 1002
        case .volumeBusy: return Int(EBUSY)
        case .incompleteDetach: return 1004
        case .targetNotFound: return 1005
        }
    }
}

/// Manages the single `io.wangan.xvolume.dext` Target 0 data plane inside `xvold`.
public actor DriverKitSessionManager {
    /// Injectable environment hooks so deterministic unit/integration tests can
    /// exercise every DriverKit attach, barrier-verify, busy-detach, force-detach,
    /// slot-occupied, and shutdown path offline without a loaded kernel dext.
    public struct Environment: Sendable {
        public var osVersion: @Sendable () -> OperatingSystemVersion
        public var isVirtualMachine: @Sendable () -> Bool
        public var authMode: @Sendable () -> String
        public var allow27_2Bounce4KByBuild: @Sendable () -> Bool
        public var inspectController: @Sendable () -> DriverKitControllerProperties?
        public var probeStats: @Sendable () -> Result<DextStats, Error>
        public var makeBridge: @Sendable () async throws -> DextBridge
        public var inspectMounts: @Sendable () -> [DextControllerOwnedMount]
        public var isVolumeMediaOpen: @Sendable (String) -> Bool
        public var inspectOpenLeafBSDNames: @Sendable () -> (names: Set<String>, valid: Bool)
        public var unmounter: any DextVolumeUnmounting
        public var snapshotMedia: @Sendable (UInt64?) -> Result<DriverKitControllerMediaSnapshot, Error>
        public var waitForTargetAbsent: @Sendable (Duration) async -> Bool
        public var waitForWriteCacheBarrier: @Sendable (UInt64?, Duration) async -> KernelWriteCacheBarrierStatus
        public var acquireLease: @Sendable (String, UInt64) throws -> DriverKitMountDissentGuard?
        public var requireNoFSKitMount: @Sendable (String, UInt64) throws -> Void
        public var normalizeVolumeMount: @Sendable (DextControllerOwnedMount) async -> DriverKitVolumeNormalizationOutcome
        public var startVolumeMountWatcher: @Sendable (@escaping @Sendable () -> Void) -> DriverKitVolumeMountWatcher?
        public var diskDiscoveryTimeout: Duration
        public var diskDiscoveryPollInterval: Duration
        public var politeRetryWindow: Duration
        public var politeRetryInterval: Duration
        public var mountTableSettleWindow: Duration

        public init(
            osVersion: @escaping @Sendable () -> OperatingSystemVersion,
            isVirtualMachine: @escaping @Sendable () -> Bool,
            authMode: @escaping @Sendable () -> String,
            allow27_2Bounce4KByBuild: @escaping @Sendable () -> Bool,
            inspectController: @escaping @Sendable () -> DriverKitControllerProperties?,
            probeStats: @escaping @Sendable () -> Result<DextStats, Error>,
            makeBridge: @escaping @Sendable () async throws -> DextBridge,
            inspectMounts: @escaping @Sendable () -> [DextControllerOwnedMount],
            isVolumeMediaOpen: @escaping @Sendable (String) -> Bool,
            inspectOpenLeafBSDNames: @escaping @Sendable () -> (names: Set<String>, valid: Bool),
            unmounter: any DextVolumeUnmounting,
            snapshotMedia: @escaping @Sendable (UInt64?) -> Result<DriverKitControllerMediaSnapshot, Error>,
            waitForTargetAbsent: @escaping @Sendable (Duration) async -> Bool,
            waitForWriteCacheBarrier: @escaping @Sendable (UInt64?, Duration) async -> KernelWriteCacheBarrierStatus,
            acquireLease: @escaping @Sendable (String, UInt64) throws -> DriverKitMountDissentGuard?,
            requireNoFSKitMount: @escaping @Sendable (String, UInt64) throws -> Void,
            normalizeVolumeMount: @escaping @Sendable (DextControllerOwnedMount) async -> DriverKitVolumeNormalizationOutcome = { _ in .alreadyCompliant },
            startVolumeMountWatcher: @escaping @Sendable (@escaping @Sendable () -> Void) -> DriverKitVolumeMountWatcher? = { _ in nil },
            diskDiscoveryTimeout: Duration = .seconds(6),
            diskDiscoveryPollInterval: Duration = .milliseconds(150),
            politeRetryWindow: Duration = .seconds(3),
            politeRetryInterval: Duration = .milliseconds(200),
            mountTableSettleWindow: Duration = .milliseconds(500)
        ) {
            self.osVersion = osVersion
            self.isVirtualMachine = isVirtualMachine
            self.authMode = authMode
            self.allow27_2Bounce4KByBuild = allow27_2Bounce4KByBuild
            self.inspectController = inspectController
            self.probeStats = probeStats
            self.makeBridge = makeBridge
            self.inspectMounts = inspectMounts
            self.isVolumeMediaOpen = isVolumeMediaOpen
            self.inspectOpenLeafBSDNames = inspectOpenLeafBSDNames
            self.unmounter = unmounter
            self.snapshotMedia = snapshotMedia
            self.waitForTargetAbsent = waitForTargetAbsent
            self.waitForWriteCacheBarrier = waitForWriteCacheBarrier
            self.acquireLease = acquireLease
            self.requireNoFSKitMount = requireNoFSKitMount
            self.normalizeVolumeMount = normalizeVolumeMount
            self.startVolumeMountWatcher = startVolumeMountWatcher
            self.diskDiscoveryTimeout = diskDiscoveryTimeout
            self.diskDiscoveryPollInterval = diskDiscoveryPollInterval
            self.politeRetryWindow = politeRetryWindow
            self.politeRetryInterval = politeRetryInterval
            self.mountTableSettleWindow = mountTableSettleWindow
        }

        public static var live: Environment {
            Environment(
                osVersion: { ProcessInfo.processInfo.operatingSystemVersion },
                isVirtualMachine: { DriverKitSafetyPolicy.currentHostIsVirtualMachine() },
                authMode: { DriverKitSessionManager.detectedDaemonAuthMode() },
                allow27_2Bounce4KByBuild: { DriverKitSessionManager.detectedBuildAllows27_2Bounce4K() },
                inspectController: { DriverKitControllerInspector.inspectControllerProperties() },
                probeStats: {
                    do {
                        let reader = try DextStatisticsReader()
                        defer { reader.close() }
                        return .success(try reader.stats())
                    } catch {
                        return .failure(error)
                    }
                },
                makeBridge: {
                    let bridge = DextBridge(
                        maxInFlight: 64,
                        prefetchWindowDepth: DextWireABI.defaultReadAheadPrefetchDepth,
                        taskTimeout: .seconds(28)
                    )
                    try await bridge.open()
                    return bridge
                },
                inspectMounts: { DextControllerMountInspector.mountedVolumes() },
                isVolumeMediaOpen: { DextControllerMountInspector.isBSDMediaOpen($0) },
                inspectOpenLeafBSDNames: { DextControllerMountInspector.ownedOpenLeafBSDNamesChecked() },
                unmounter: DiskArbitrationVolumeUnmounter(),
                snapshotMedia: { expectedBytes in
                    DriverKitControllerInspector.snapshotControllerState(expectedSizeBytes: expectedBytes)
                },
                waitForTargetAbsent: { timeout in
                    await DriverKitControllerInspector.waitForControllerTargetAbsent(timeout: timeout)
                },
                waitForWriteCacheBarrier: { expectedBytes, timeout in
                    await DriverKitControllerInspector.waitForKernelWriteCacheBarrierState(
                        expectedSizeBytes: expectedBytes,
                        timeout: timeout
                    )
                },
                acquireLease: { target, lun in
                    try DriverKitMountDissentGuard(target: target, lun: lun, allowAutomount: true)
                },
                requireNoFSKitMount: { target, lun in
                    try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
                },
                normalizeVolumeMount: { mount in
                    await DriverKitVolumeMountNormalizer.normalize(mount)
                },
                startVolumeMountWatcher: { onMounted in
                    DriverKitVolumeMountWatcher(onVolumeMounted: onMounted)
                }
            )
        }
    }

    private struct ActiveAttachment {
        let targetID: String
        let displayName: String
        let tag: String
        let targetIQN: String
        let lun: UInt64
        let expectedBytes: UInt64
        let sessionHandle: String
        let attachedAt: Date
        let softwareIOEnabled: Bool
        let bridge: DextBridge
        let pumpCoordinator: DriverKitPumpCoordinator
        let shutdownCoordinator: DextPreDetachUnmountCoordinator
        let lease: DriverKitMountDissentGuard?
        var volumeWatcher: DriverKitVolumeMountWatcher?
        var barrierMonitorTask: Task<Void, Never>?
        var pumpExitWatcherTask: Task<Void, Never>?
        var writeCacheBarrierVerified: Bool
        var wholeDiskBSDName: String?
        var volumePaths: [String]
        var ownersIgnored: Bool?
        var noATime: Bool?
        var normalizedMountKeys: Set<String>
        var inFlightNormalizationTasks: [String: Task<Void, Never>]
        var normalizationFailureCounts: [String: Int]
    }

    private static let maxNormalizationAttempts = 3

    private let core: DaemonCore
    private let env: Environment
    private var active: ActiveAttachment?
    private var attachInFlightTargetID: String?

    public init(core: DaemonCore, environment: Environment = .live) {
        self.core = core
        self.env = environment
    }

    // MARK: - Bundle metadata helpers

    public static func detectedDaemonAuthMode(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundlePath: String = Bundle.main.bundlePath
    ) -> String {
        if let explicit = infoDictionary?["XVolumeDriverKitAuthMode"] as? String,
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        guard bundlePath.hasSuffix("io.wangan.xvolume.daemon.app") else {
            return "none"
        }
        if let pinnedCertSHA1 = infoDictionary?[ClientAuthorization.appleDevelopmentCertSHA1InfoPlistKey] as? String,
           !pinnedCertSHA1.isEmpty {
            return "team-pinned"
        }
        return "userclient-access"
    }

    public static func detectedBuildAllows27_2Bounce4K(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundlePath: String = Bundle.main.bundlePath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let flag = infoDictionary?["XVolumeDriverKitAllow27_2Bounce4K"] as? Bool {
            return flag
        }
        if environment["XVOLUME_ALLOW_27_2_BOUNCE4K"] == "1" {
            return true
        }
        return detectedDaemonAuthMode(infoDictionary: infoDictionary, bundlePath: bundlePath) == "team-pinned"
    }

    // MARK: - Status & Listing

    public func status() async -> DriverKitStatus {
        let osVer = env.osVersion()
        let isVM = env.isVirtualMachine()
        let authMode = env.authMode()
        let allows27_2 = env.allow27_2Bounce4KByBuild()
        let controllerProps = env.inspectController()
        let dextLoaded = (controllerProps != nil)
        let softwareIO = controllerProps?.softwareIOEnabled ?? false
        let constraintsSafe = softwareIO || (controllerProps?.constraintsSafeFor27_2 ?? false)

        let hostCompatible = DriverKitSafetyPolicy.supportsHost(
            osVer,
            allowExplicit27_2Host: allows27_2,
            allowApfsAutomount: true,
            allowBareMetal27_2Bounce4K: allows27_2 && constraintsSafe,
            isVirtualMachine: isVM
        )

        var userClientOpenable = false
        var statsSnapshot: DriverKitStatsSnapshot? = nil
        var probeErrorDescription: String? = nil
        var probePermissionDenied = false

        if let current = active {
            userClientOpenable = true
            if let liveStats = try? await current.bridge.stats() {
                statsSnapshot = Self.snapshot(from: liveStats)
            }
        } else if dextLoaded {
            switch env.probeStats() {
            case .success(let stats):
                userClientOpenable = true
                statsSnapshot = Self.snapshot(from: stats)
            case .failure(let error):
                probeErrorDescription = "\(error)"
                if case DextBridgeError.openFailed(let kr) = error,
                   kr == kIOReturnNotPermitted {
                    probePermissionDenied = true
                }
            }
        }

        let activeInfo = refreshActiveInfoLocked()

        let unavailableReason: DriverKitUnavailableReason?
        let diagnostic: String

        if !dextLoaded {
            unavailableReason = .dextNotLoaded
            diagnostic = "DriverKit extension io.wangan.xvolume.dext is not loaded in IORegistry."
        } else if !userClientOpenable {
            if probePermissionDenied {
                unavailableReason = .entitlementDenied
                diagnostic = "DriverKit extension is loaded, but IOServiceOpen was denied (0xe00002e2); authMode=\(authMode)."
            } else {
                unavailableReason = .bridgeError
                diagnostic = "DriverKit extension is loaded, but user-client probe failed: \(probeErrorDescription ?? "unknown")."
            }
        } else if !hostCompatible {
            if osVer.majorVersion == 27 && osVer.minorVersion < 3 && allows27_2 && !constraintsSafe {
                unavailableReason = .unsafeControllerConstraints
                diagnostic = "Loaded DriverKit controller constraints failed macOS 27.2 safety checks (\(controllerProps?.summary ?? "none"))."
            } else {
                unavailableReason = .unsupportedHostOS
                diagnostic = "macOS \(osVer.majorVersion).\(osVer.minorVersion) requires DriverKit 27.3+ (or an explicit 27.2 bounce-safe build)."
            }
        } else if let activeInfo {
            unavailableReason = .slotOccupied
            diagnostic = "DriverKit active (serving \(activeInfo.targetIQN) LUN \(activeInfo.lun)); \(controllerProps?.summary ?? "")"
        } else {
            unavailableReason = nil
            let modeLabel = softwareIO ? "Software I/O 64 KiB" : "macOS 27.2 bounce-safe 4 KiB"
            diagnostic = "DriverKit ready (\(modeLabel), auth=\(authMode)); \(controllerProps?.summary ?? "")"
        }

        return DriverKitStatus(
            dextLoaded: dextLoaded,
            userClientOpenable: userClientOpenable,
            authMode: authMode,
            hostOSCompatible: hostCompatible,
            controllerConstraintsSafe: constraintsSafe,
            softwareIOEnabled: softwareIO,
            allows27_2Bounce4K: allows27_2,
            isReadyForAttach: unavailableReason == nil,
            unavailableReason: unavailableReason,
            diagnosticSummary: diagnostic,
            activeAttachment: activeInfo,
            stats: statsSnapshot
        )
    }

    public func listAttachments() async -> [DriverKitAttachmentInfo] {
        guard let info = refreshActiveInfoLocked() else { return [] }
        if let current = active {
            let targetID = current.targetID
            let hasUnnormalized = currentOwnedDataMounts().contains {
                let key = Self.mountNormalizationKey($0)
                return !current.normalizedMountKeys.contains(key)
                    && current.inFlightNormalizationTasks[key] == nil
            }
            if hasUnnormalized {
                Task { [weak self] in
                    await self?.normalizePendingMounts(targetID: targetID)
                }
            }
        }
        return [info]
    }

    /// Lightweight live monitor readout for `listSessionLiveMetrics`: avoids
    /// walking IORegistry and only reads cached attachment metadata plus the
    /// dext's 12 relaxed-atomic task counters.
    public func liveMonitorState() async -> (
        attachment: DriverKitAttachmentInfo?,
        stats: DriverKitStatsSnapshot?,
        softwareIOEnabled: Bool?
    ) {
        guard let current = active else { return (nil, nil, nil) }
        let liveStats = (try? await current.bridge.stats()).map(Self.snapshot(from:))
        return (Self.makeInfo(from: current), liveStats, current.softwareIOEnabled)
    }

    // MARK: - Attach

    public func attach(
        target: TargetRecord,
        chap: CHAP.Credentials?
    ) async throws -> DriverKitAttachmentInfo {
        if let current = active {
            if current.targetID == target.id {
                return refreshActiveInfoLocked() ?? Self.makeInfo(from: current)
            }
            throw DriverKitSessionError.slotOccupied(
                activeTargetID: current.targetID,
                activeTargetName: current.displayName
            )
        }
        if let inflight = attachInFlightTargetID {
            throw DriverKitSessionError.slotOccupied(
                activeTargetID: inflight,
                activeTargetName: inflight
            )
        }

        attachInFlightTargetID = target.id
        defer { attachInFlightTargetID = nil }

        let currentStatus = await status()
        if let reason = currentStatus.unavailableReason {
            throw DriverKitSessionError.unavailable(
                reason: reason,
                detail: currentStatus.diagnosticSummary
            )
        }

        // Cross-frontend guard: never attach a LUN that is still mounted via FSKit
        // or already claimed by another frontend inside this daemon.
        try env.requireNoFSKitMount(target.targetIQN, target.lun)
        if let existingClaim = core.claimRegistry.activeClaim(targetIQN: target.targetIQN, lun: target.lun) {
            throw DriverKitControllerError.unitAlreadyClaimed(
                targetIQN: existingClaim.targetIQN,
                lun: existingClaim.lun,
                existingFrontend: existingClaim.frontend,
                existingOwnerID: existingClaim.ownerID
            )
        }
        let lease = try env.acquireLease(target.targetIQN, target.lun)

        let portal = MountpointTag.portal(host: target.host, port: target.port)
        let tag = MountpointTag.derive(portal: portal, targetIQN: target.targetIQN, lun: target.lun)

        // DriverKit SCSI frontends receive up to 121 concurrent tasks per LUN.
        // Match the 128-slot command pool and keep writeThrough initially enabled
        // until live IORegistry verifies Removable=false & WriteCacheState=true.
        // Pass `claimingUnit: false` here because `DaemonCore.login(claimingUnit: true)`
        // reserves `frontendClaimRegistry` as `.fskit`; `DextBridge.run` acquires and
        // owns the `.driverKit` exclusive claim on `core.claimRegistry` for the pump's life.
        let driverKitEngineConfig = BlockStorageEngineConfig(
            maxInFlightRequests: 128,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxBufferedBytes: 32 * 1024 * 1024,
            enableReadCache: false
        )

        let sessionHandle: String
        do {
            sessionHandle = try await core.login(
                host: target.host,
                port: target.port,
                targetIQN: target.targetIQN,
                lun: target.lun,
                chap: chap,
                protocolKind: target.effectiveProtocolKind,
                flushPolicy: .writeThrough,
                binding: target.interfaceBinding,
                claimingUnit: false,
                optimizeSequentialWrites: false,
                storageEngineConfigOverride: driverKitEngineConfig,
                frontend: .driverKit
            )
        } catch {
            lease?.close()
            throw error
        }

        let blockSize: Int
        let blockCount: UInt64
        let bridge: DextBridge
        do {
            (blockSize, blockCount) = try await core.capacity(sessionHandle)
            try env.requireNoFSKitMount(target.targetIQN, target.lun)
            bridge = try await env.makeBridge()
        } catch {
            try? await core.logout(sessionHandle)
            lease?.close()
            throw error
        }

        let expectedBytes = blockCount * UInt64(blockSize)
        let pumpCoordinator = DriverKitPumpCoordinator(
            bridge: bridge,
            handle: sessionHandle,
            core: core,
            blockSize: blockSize,
            blockCount: blockCount,
            waitForTargetAbsent: env.waitForTargetAbsent
        )

        let barrierMonitorBox = OSAllocatedUnfairLock<(task: Task<Void, Never>?, cancelled: Bool)>(
            initialState: (nil, false)
        )
        let waitForTargetAbsent = env.waitForTargetAbsent
        let coreRef = self.core

        let shutdownCoordinator = DextPreDetachUnmountCoordinator(
            forceUnmountOnExit: false,
            politeRetryWindow: env.politeRetryWindow,
            politeRetryInterval: env.politeRetryInterval,
            mountTableSettleWindow: env.mountTableSettleWindow,
            inspectMounts: env.inspectMounts,
            isVolumeMediaOpen: env.isVolumeMediaOpen,
            inspectOpenLeafBSDNames: env.inspectOpenLeafBSDNames,
            unmounter: env.unmounter,
            setMountDissent: { armed in
                await lease?.setShutdownMountDissent(armed)
            },
            prepareForShutdown: {
                let monitor = barrierMonitorBox.withLock { state -> Task<Void, Never>? in
                    state.cancelled = true
                    return state.task
                }
                monitor?.cancel()
                if let monitor { _ = await monitor.value }
            },
            quiesceBeforePumpStop: {
                _ = await DextControllerMountInspector.waitForControllerTaskQuiescence(
                    statsProvider: { try await bridge.stats() }
                )
            },
            stopPumpAndDrain: {
                await pumpCoordinator.requestStop()
                await pumpCoordinator.waitUntilStopped()
            },
            flushAfterPumpDrain: {
                try? await coreRef.flush(sessionHandle)
            },
            unpublishTarget: {
                try? await bridge.unpublish()
                _ = await waitForTargetAbsent(.seconds(3))
            },
            log: { message in
                DaemonLog.dextMessage(message)
            }
        )

        do {
            try await pumpCoordinator.start()
        } catch {
            try? await bridge.unpublish()
            await bridge.close()
            try? await core.logout(sessionHandle)
            lease?.close()
            throw error
        }

        let targetID = target.id
        let waitForBarrier = env.waitForWriteCacheBarrier
        let inspectMounts = env.inspectMounts

        let barrierMonitor = Task { [weak self] in
            let maxProbeReadRetries = 4
            for attempt in 0...maxProbeReadRetries {
                let check = await waitForBarrier(expectedBytes, .seconds(5))
                guard !Task.isCancelled else { return }
                switch check {
                case .verified(let summary):
                    do {
                        try await coreRef.enableBarrierManagedWriteCache(sessionHandle)
                        await self?.markWriteCacheBarrierVerified(targetID: targetID)
                        DaemonLog.dextMessage("DriverKit barrier verified (\(summary)); barrier-managed write cache enabled")
                    } catch {
                        DaemonLog.dextMessage("DriverKit barrier staying fail-closed (FUA=1): \(error)")
                    }
                    return

                case .probeReadErrorDetected(let readErrors, let summary):
                    let baselines = await pumpCoordinator.baselines()
                    let curStats = try? await bridge.stats()
                    let curFailed = await bridge.failedTaskCount
                    let dextErrorsClean: Bool = {
                        guard let base = baselines.dextStats, let cur = curStats else { return false }
                        return cur.watchdogFail == base.watchdogFail
                            && cur.aborted == base.aborted
                            && cur.truncated == base.truncated
                    }()
                    let daemonFailuresClean = (curFailed == baselines.failedTasks)
                    let activeMounts = inspectMounts()
                    guard attempt < maxProbeReadRetries,
                          dextErrorsClean,
                          daemonFailuresClean,
                          activeMounts.isEmpty else {
                        DaemonLog.dextMessage("DriverKit probe read error without retry (attempt=\(attempt) readErrors=\(readErrors) \(summary)); staying FUA=1")
                        return
                    }
                    DaemonLog.dextMessage("DriverKit probe read retry (\(attempt + 1)/\(maxProbeReadRetries)): Errors(Read)=\(readErrors); republishing Target 0")
                    do {
                        let republished = try await pumpCoordinator.drainAndRepublishTarget0()
                        guard republished, !Task.isCancelled else { return }
                    } catch {
                        DaemonLog.dextMessage("DriverKit republish failed; staying FUA=1: \(error)")
                        return
                    }

                case .timedOut(let summary):
                    DaemonLog.dextMessage("DriverKit write-cache barrier probe timed out (\(summary)); staying FUA=1")
                    return
                }
            }
        }

        let shouldCancelMonitor = barrierMonitorBox.withLock { state -> Bool in
            state.task = barrierMonitor
            return state.cancelled
        }
        if shouldCancelMonitor {
            barrierMonitor.cancel()
        }

        let pumpExitWatcher = Task { [weak self] in
            await pumpCoordinator.waitUntilStopped()
            await shutdownCoordinator.notifyPumpStoppedExternally()
            await self?.handleUnexpectedPumpExit(targetID: targetID)
        }

        let volumeWatcher = env.startVolumeMountWatcher { [weak self] in
            Task { [weak self] in
                await self?.handleLateVolumeMounted(targetID: targetID)
            }
        }

        active = ActiveAttachment(
            targetID: target.id,
            displayName: target.displayName,
            tag: tag,
            targetIQN: target.targetIQN,
            lun: target.lun,
            expectedBytes: expectedBytes,
            sessionHandle: sessionHandle,
            attachedAt: Date(),
            softwareIOEnabled: currentStatus.softwareIOEnabled,
            bridge: bridge,
            pumpCoordinator: pumpCoordinator,
            shutdownCoordinator: shutdownCoordinator,
            lease: lease,
            volumeWatcher: volumeWatcher,
            barrierMonitorTask: barrierMonitor,
            pumpExitWatcherTask: pumpExitWatcher,
            writeCacheBarrierVerified: false,
            wholeDiskBSDName: nil,
            volumePaths: [],
            ownersIgnored: nil,
            noATime: nil,
            normalizedMountKeys: [],
            inFlightNormalizationTasks: [:],
            normalizationFailureCounts: [:]
        )

        // Wait briefly for macOS to synthesize the disk BSD node and auto-mount
        // filesystems, then normalize permissions (`noowners`) and `noatime`
        // BEFORE returning so immediate user writes succeed without EACCES.
        await waitForInitialDiskAndVolumes(targetID: target.id)
        await normalizePendingMounts(targetID: target.id, retryOnceOnTransientFailure: true)

        guard let settled = refreshActiveInfoLocked() else {
            throw DriverKitSessionError.unavailable(
                reason: .bridgeError,
                detail: "DriverKit SCSI pump exited before the disk became ready."
            )
        }
        DaemonLog.lifecycle(
            "xvold: DriverKit attached \(target.displayName) (\(target.targetIQN) lun \(target.lun)) "
            + "disk=\(settled.wholeDiskBSDName ?? "pending") volumes=\(settled.volumePaths) "
            + "noowners=\(settled.ownersIgnored.map(String.init) ?? "n/a") "
            + "noatime=\(settled.noATime.map(String.init) ?? "n/a")"
        )
        return settled
    }

    // MARK: - Detach

    public func detach(targetID: String, force: Bool) async throws {
        guard let current = active else { return }
        guard targetID.isEmpty || current.targetID == targetID || current.tag == targetID else {
            return
        }

        let outcome = await current.shutdownCoordinator.requestDetachAndSettle(force: force)
        switch outcome {
        case .awaitingForceConfirmation(let busyMounts, let reason):
            let summary: String
            if busyMounts.isEmpty {
                summary = reason
            } else {
                let names = busyMounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                summary = "\(names): \(reason)"
            }
            throw DriverKitSessionError.volumeBusy(detail: summary)

        case .detached(let result):
            await finalizeTeardown(expectedTargetID: current.targetID)
            if case .pumpExitedUnexpectedly(let remaining) = result, !remaining.isEmpty {
                let summary = remaining.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                throw DriverKitSessionError.incompleteDetach(detail: "remaining mounts: \(summary)")
            }
            DaemonLog.lifecycle("xvold: DriverKit detached \(current.displayName) (force=\(force))")
        }
    }

    /// Invoked on daemon `SIGTERM`/`SIGINT` so mounted DriverKit volumes are
    /// unmounted cleanly before `xvold` exits and tears down `Target 0`.
    public func detachAllForShutdown(force: Bool = true) async {
        guard let current = active else { return }
        DaemonLog.lifecycle("xvold: draining active DriverKit volume \(current.displayName) before shutdown")
        do {
            try await detach(targetID: current.targetID, force: force)
        } catch {
            DaemonLog.error("xvold: DriverKit shutdown detach failed for \(current.displayName): \(error)")
        }
    }

    // MARK: - Private helpers

    private func markWriteCacheBarrierVerified(targetID: String) {
        guard var current = active, current.targetID == targetID else { return }
        current.writeCacheBarrierVerified = true
        active = current
    }

    private func handleUnexpectedPumpExit(targetID: String) async {
        guard let current = active, current.targetID == targetID else { return }
        let result = await current.shutdownCoordinator.waitUntilFinished()
        if case .pumpExitedUnexpectedly = result {
            DaemonLog.error("xvold: DriverKit SCSI pump for \(current.displayName) exited unexpectedly")
            await finalizeTeardown(expectedTargetID: targetID)
        }
    }

    private func finalizeTeardown(expectedTargetID: String) async {
        guard let current = active, current.targetID == expectedTargetID else { return }
        active = nil
        current.volumeWatcher?.close()
        for task in current.inFlightNormalizationTasks.values {
            task.cancel()
        }
        current.barrierMonitorTask?.cancel()
        current.pumpExitWatcherTask?.cancel()
        if let monitor = current.barrierMonitorTask { _ = await monitor.value }
        await current.bridge.close()
        try? await core.logout(current.sessionHandle)
        current.lease?.close()
    }

    private func handleLateVolumeMounted(targetID: String) async {
        guard active?.targetID == targetID else { return }
        await normalizePendingMounts(targetID: targetID, retryOnceOnTransientFailure: true)
        _ = refreshActiveInfoLocked()
    }

    private func currentOwnedDataMounts() -> [DextControllerOwnedMount] {
        env.inspectMounts().filter { !$0.isFSKit && !$0.isSnapshot }
    }

    private static func mountNormalizationKey(_ mount: DextControllerOwnedMount) -> String {
        "\(mount.bsdName)|\(DextControllerMountInspector.normalizeMountPath(mount.mountPoint))"
    }

    private static func pruneStaleMountKeys(
        in current: inout ActiveAttachment,
        liveMountKeys: Set<String>
    ) {
        current.normalizedMountKeys = current.normalizedMountKeys.filter {
            liveMountKeys.contains($0) || current.inFlightNormalizationTasks[$0] != nil
        }
        current.normalizationFailureCounts = current.normalizationFailureCounts.filter {
            liveMountKeys.contains($0.key) || current.inFlightNormalizationTasks[$0.key] != nil
        }
    }

    /// Normalizes permissions (`noowners`) and `noatime` once per active mount
    /// cycle of each DriverKit volume.
    ///
    /// - Awaits any already in-flight normalization tasks for mounted volumes so
    ///   `attach()` can never race ahead of an early DiskArbitration watcher event.
    /// - Prunes keys for volumes that have unmounted so a subsequent remount or
    ///   Disk Utility reformat re-normalizes cleanly, while still respecting
    ///   manual ownership changes made while a volume stays mounted.
    /// - Retries transient failures up to `maxNormalizationAttempts` times before
    ///   giving up on a persistently refusing volume.
    private func normalizePendingMounts(
        targetID: String,
        retryOnceOnTransientFailure: Bool = false
    ) async {
        guard var current = active, current.targetID == targetID else { return }
        let mounts = currentOwnedDataMounts()
        let liveKeys = Set(mounts.map(Self.mountNormalizationKey))
        Self.pruneStaleMountKeys(in: &current, liveMountKeys: liveKeys)
        active = current
        guard !mounts.isEmpty else { return }

        var tasksToAwait: [Task<Void, Never>] = []
        for mount in mounts {
            let key = Self.mountNormalizationKey(mount)
            if current.normalizedMountKeys.contains(key) {
                continue
            }
            if let existingTask = current.inFlightNormalizationTasks[key] {
                tasksToAwait.append(existingTask)
                continue
            }
            let normalizeMount = env.normalizeVolumeMount
            let retryDelay = env.diskDiscoveryPollInterval
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.executeNormalization(
                    targetID: targetID,
                    key: key,
                    mount: mount,
                    normalizeMount: normalizeMount,
                    retryOnceOnTransientFailure: retryOnceOnTransientFailure,
                    retryDelay: retryDelay
                )
            }
            current.inFlightNormalizationTasks[key] = task
            tasksToAwait.append(task)
        }
        active = current

        for task in tasksToAwait {
            await task.value
        }
    }

    private func executeNormalization(
        targetID: String,
        key: String,
        mount: DextControllerOwnedMount,
        normalizeMount: @escaping @Sendable (DextControllerOwnedMount) async -> DriverKitVolumeNormalizationOutcome,
        retryOnceOnTransientFailure: Bool,
        retryDelay: Duration
    ) async {
        var outcome = await normalizeMount(mount)
        if retryOnceOnTransientFailure,
           !Task.isCancelled,
           case .failed = outcome {
            try? await Task.sleep(for: retryDelay)
            if !Task.isCancelled, active?.targetID == targetID {
                outcome = await normalizeMount(mount)
            }
        }

        switch outcome {
        case .alreadyCompliant:
            break
        case .remounted(let opts):
            DaemonLog.dextMessage(
                "DriverKit volume \(mount.mountPoint) (\(mount.bsdName)): normalized mount options (\(opts))"
            )
        case .ownershipDisabledViaDiskutil(let alsoSetNoATime):
            DaemonLog.dextMessage(
                "DriverKit volume \(mount.mountPoint) (\(mount.bsdName)): disabled POSIX ownership via diskutil (noatime=\(alsoSetNoATime))"
            )
        case .skipped(let reason):
            DaemonLog.dextMessage(
                "DriverKit volume \(mount.mountPoint) (\(mount.bsdName)): skipped mount normalization (\(reason))"
            )
        case .failed(let detail):
            DaemonLog.error(
                "DriverKit volume \(mount.mountPoint) (\(mount.bsdName)): mount normalization failed (\(detail))"
            )
        }

        guard var latest = active, latest.targetID == targetID else { return }
        latest.inFlightNormalizationTasks.removeValue(forKey: key)

        switch outcome {
        case .alreadyCompliant, .remounted, .ownershipDisabledViaDiskutil:
            latest.normalizationFailureCounts.removeValue(forKey: key)
            latest.normalizedMountKeys.insert(key)
        case .skipped(let reason):
            if reason.contains("changed") {
                // Transient mount-table churn; allow retry on next mount event.
            } else {
                latest.normalizationFailureCounts.removeValue(forKey: key)
                latest.normalizedMountKeys.insert(key)
            }
        case .failed:
            let attempts = (latest.normalizationFailureCounts[key] ?? 0) + 1
            latest.normalizationFailureCounts[key] = attempts
            if attempts >= Self.maxNormalizationAttempts {
                latest.normalizedMountKeys.insert(key)
            }
        }
        active = latest
    }

    private func waitForInitialDiskAndVolumes(targetID: String) async {
        let deadline = ContinuousClock.now.advanced(by: env.diskDiscoveryTimeout)
        var diskSeenAt: ContinuousClock.Instant? = nil
        let blankDiskSettle: Duration = .milliseconds(1200)

        while !Task.isCancelled, let current = active, current.targetID == targetID {
            let info = refreshActiveInfoLocked()
            if let info, !info.volumePaths.isEmpty {
                return
            }
            if info?.wholeDiskBSDName != nil {
                let first = diskSeenAt ?? ContinuousClock.now
                diskSeenAt = first
                if ContinuousClock.now >= first.advanced(by: blankDiskSettle) {
                    return
                }
            }
            if ContinuousClock.now >= deadline {
                return
            }
            if (try? await Task.sleep(for: env.diskDiscoveryPollInterval)) == nil {
                return
            }
        }
    }

    @discardableResult
    private func refreshActiveInfoLocked() -> DriverKitAttachmentInfo? {
        guard var current = active else { return nil }
        if case .success(let snap) = env.snapshotMedia(current.expectedBytes),
           let bsd = snap.wholeDiskBSDName, !bsd.isEmpty {
            current.wholeDiskBSDName = bsd
        }
        let mounts = currentOwnedDataMounts()
        let liveKeys = Set(mounts.map(Self.mountNormalizationKey))
        Self.pruneStaleMountKeys(in: &current, liveMountKeys: liveKeys)
        current.volumePaths = Array(NSOrderedSet(array: mounts.map(\.mountPoint)).compactMap { $0 as? String })
        let mountsWithFlags = mounts.filter { $0.mountFlags != 0 }
        if !mountsWithFlags.isEmpty {
            let ownershipMounts = mountsWithFlags.filter {
                $0.fsTypeName.isEmpty || NoATimeRemount.supportsPOSIXOwnership(fsTypeName: $0.fsTypeName)
            }
            if !ownershipMounts.isEmpty {
                let ignoreBit = UInt32(bitPattern: MNT_IGNORE_OWNERSHIP)
                current.ownersIgnored = ownershipMounts.allSatisfy { ($0.mountFlags & ignoreBit) != 0 }
            } else {
                current.ownersIgnored = nil
            }
            let noATimeBit = UInt32(bitPattern: MNT_NOATIME)
            current.noATime = mountsWithFlags.allSatisfy { ($0.mountFlags & noATimeBit) != 0 }
        } else {
            current.ownersIgnored = nil
            current.noATime = nil
        }
        active = current
        return Self.makeInfo(from: current)
    }

    private static func makeInfo(from current: ActiveAttachment) -> DriverKitAttachmentInfo {
        DriverKitAttachmentInfo(
            targetID: current.targetID,
            tag: current.tag,
            targetIQN: current.targetIQN,
            lun: current.lun,
            sessionHandle: current.sessionHandle,
            wholeDiskBSDName: current.wholeDiskBSDName,
            volumePaths: current.volumePaths,
            writeCacheBarrierVerified: current.writeCacheBarrierVerified,
            attachedAt: current.attachedAt,
            ownersIgnored: current.ownersIgnored,
            noATime: current.noATime
        )
    }

    private static func snapshot(from stats: DextStats) -> DriverKitStatsSnapshot {
        DriverKitStatsSnapshot(
            parked: stats.parked,
            parkFull: stats.parkFull,
            fetched: stats.fetched,
            completed: stats.completed,
            watchdogFail: stats.watchdogFail,
            aborted: stats.aborted,
            zombieLate: stats.zombieLate,
            zombieExpired: stats.zombieExpired,
            inflight: stats.inflight,
            zombies: stats.zombies,
            watchdogTick: stats.watchdogTick,
            truncated: stats.truncated
        )
    }
}
#endif
