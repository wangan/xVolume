//
//  DriverKitVolumeMountNormalizer.swift
//  Automatic root-daemon permission (`noowners`) and `noatime` normalization
//  for filesystems mounted on `io.wangan.xvolume.dext` virtual SCSI disks.
//
//  Why this exists:
//  DriverKit virtual SCSI HBAs present fixed disks (`RMB=0`) whose volumes are
//  auto-mounted by macOS DiskArbitration with POSIX ownership enabled
//  (`Owners: Enabled`, `root:wheel`), causing non-root console users to hit
//  `EACCES` (`PermissionError: [Errno 13] Permission denied`) on volume root
//  writes, and without `noatime`, causing every read to trigger metadata writes
//  over iSCSI. Because `xvold` runs as root, it automatically normalizes newly
//  mounted DriverKit-owned volumes to `noowners,noatime` (preserving all other
//  mount flags) immediately on mount, strictly off Swift's cooperative pool.
//

#if canImport(IOKit) && canImport(DiskArbitration)
import Darwin
import DiskArbitration
import Foundation
import IOKit
import XVolumeCore
import os

public enum DriverKitVolumeNormalizationOutcome: Sendable, Equatable {
    case alreadyCompliant
    case remounted(options: String)
    case ownershipDisabledViaDiskutil(alsoSetNoATime: Bool)
    case skipped(reason: String)
    case failed(detail: String)

    public var succeededOrCompliant: Bool {
        switch self {
        case .alreadyCompliant, .remounted, .ownershipDisabledViaDiskutil:
            return true
        case .skipped, .failed:
            return false
        }
    }
}

public struct DriverKitVolumeMountNormalizer: Sendable {
    public struct StatSnapshot: Sendable, Equatable {
        public let mountFromName: String
        public let mountPoint: String
        public let fsTypeName: String
        public let flags: UInt32

        public init(mountFromName: String, mountPoint: String, fsTypeName: String, flags: UInt32) {
            self.mountFromName = mountFromName
            self.mountPoint = mountPoint
            self.fsTypeName = fsTypeName
            self.flags = flags
        }
    }

    public struct CommandOutcome: Sendable, Equatable {
        public let exitStatus: Int32
        public let output: String
        public let timedOut: Bool

        public init(exitStatus: Int32, output: String = "", timedOut: Bool = false) {
            self.exitStatus = exitStatus
            self.output = output
            self.timedOut = timedOut
        }
    }

    public struct Dependencies: Sendable {
        public var verifyBSDOwnership: @Sendable (String) -> Bool
        public var readStatFS: @Sendable (String) -> StatSnapshot?
        public var runCommand: @Sendable (_ executablePath: String, _ arguments: [String], _ timeout: Duration) async -> CommandOutcome

        public init(
            verifyBSDOwnership: @escaping @Sendable (String) -> Bool,
            readStatFS: @escaping @Sendable (String) -> StatSnapshot?,
            runCommand: @escaping @Sendable (String, [String], Duration) async -> CommandOutcome
        ) {
            self.verifyBSDOwnership = verifyBSDOwnership
            self.readStatFS = readStatFS
            self.runCommand = runCommand
        }

        public static func live(serverBundleID: String = DextWireABI.dextBundleID) -> Dependencies {
            Dependencies(
                verifyBSDOwnership: { bsd in
                    DextControllerMountInspector.isBSDNameOwnedByController(bsd, serverBundleID: serverBundleID)
                },
                readStatFS: { path in
                    DriverKitVolumeMountNormalizer.liveStatFS(path)
                },
                runCommand: { exe, args, timeout in
                    await DriverKitVolumeMountNormalizer.runBoundedSubprocess(
                        executablePath: exe,
                        arguments: args,
                        timeout: timeout
                    )
                }
            )
        }
    }

    private let deps: Dependencies

    public init(dependencies: Dependencies = .live()) {
        self.deps = dependencies
    }

    public static func normalize(
        _ mount: DextControllerOwnedMount,
        serverBundleID: String = DextWireABI.dextBundleID
    ) async -> DriverKitVolumeNormalizationOutcome {
        await DriverKitVolumeMountNormalizer(dependencies: .live(serverBundleID: serverBundleID))
            .normalize(mount)
    }

    public func normalize(_ mount: DextControllerOwnedMount) async -> DriverKitVolumeNormalizationOutcome {
        guard !mount.isFSKit else {
            return .skipped(reason: "FSKit mount")
        }
        guard !mount.isSnapshot else {
            return .skipped(reason: "APFS snapshot")
        }
        let normalizedPoint = DextControllerMountInspector.normalizeMountPath(mount.mountPoint)
        guard !DextControllerMountInspector.isProtectedSystemMountPoint(normalizedPoint) else {
            return .skipped(reason: "protected system mount point")
        }
        guard DextControllerMountInspector.isValidDiskBSDName(mount.bsdName) else {
            return .skipped(reason: "invalid BSD name \(mount.bsdName)")
        }
        guard deps.verifyBSDOwnership(mount.bsdName) else {
            return .skipped(reason: "\(mount.bsdName) does not descend from DriverKit controller")
        }
        guard let before = deps.readStatFS(normalizedPoint) else {
            return .failed(detail: "statfs failed for \(normalizedPoint)")
        }
        let statPoint = DextControllerMountInspector.normalizeMountPath(before.mountPoint)
        guard statPoint == normalizedPoint, before.mountFromName == mount.mountFromName else {
            return .skipped(reason: "mount table changed under \(normalizedPoint)")
        }
        if (before.flags & UInt32(bitPattern: MNT_QUARANTINE)) != 0 {
            return .skipped(reason: "quarantined volume")
        }

        let supportsOwnership = NoATimeRemount.supportsPOSIXOwnership(fsTypeName: before.fsTypeName)
        let needsOwnership = NoATimeRemount.needsOwnershipDisable(
            forMountFlags: before.flags,
            fsTypeName: before.fsTypeName
        )
        let remountOptions = NoATimeRemount.options(
            forMountFlags: before.flags,
            ensureIgnoreOwnership: supportsOwnership
        )

        if !needsOwnership && remountOptions == nil {
            return .alreadyCompliant
        }

        var latest = before
        var remountError: String? = nil

        // Fast path: single atomic kernel VFS MNT_UPDATE (`mount -u -o noatime,noowners,...`).
        if let opts = remountOptions {
            let result = await deps.runCommand("/sbin/mount", ["-u", "-o", opts, normalizedPoint], .seconds(5))
            if result.exitStatus == 0 && !result.timedOut {
                if let refreshed = deps.readStatFS(normalizedPoint) {
                    latest = refreshed
                }
                let ownershipStillNeeded = NoATimeRemount.needsOwnershipDisable(
                    forMountFlags: latest.flags,
                    fsTypeName: latest.fsTypeName
                )
                if !ownershipStillNeeded {
                    return .remounted(options: opts)
                }
            } else {
                remountError = result.timedOut
                    ? "mount -u timed out"
                    : "mount -u failed (status=\(result.exitStatus)): \(result.output)"
            }
        }

        // Fallback path: if APFS/HFS ignored `-o noowners` in `mount -u` (or if
        // `strictatime` skipped `mount -u`), ask `diskutil disableOwnership` on
        // the owned BSD slice, then re-apply `noatime` while preserving `noowners`.
        let stillNeedsOwnership = NoATimeRemount.needsOwnershipDisable(
            forMountFlags: latest.flags,
            fsTypeName: latest.fsTypeName
        )
        if stillNeedsOwnership {
            guard deps.verifyBSDOwnership(mount.bsdName) else {
                return .skipped(reason: "ownership changed before diskutil fallback")
            }
            let du = await deps.runCommand("/usr/sbin/diskutil", ["disableOwnership", mount.bsdName], .seconds(10))
            if let afterDU = deps.readStatFS(normalizedPoint) {
                latest = afterDU
            }
            let ownershipFixed = !NoATimeRemount.needsOwnershipDisable(
                forMountFlags: latest.flags,
                fsTypeName: latest.fsTypeName
            )
            if ownershipFixed {
                var alsoSetNoATime = (latest.flags & UInt32(bitPattern: MNT_NOATIME)) != 0
                if !alsoSetNoATime,
                   let noATimeOpts = NoATimeRemount.options(forMountFlags: latest.flags, ensureIgnoreOwnership: false) {
                    let rem = await deps.runCommand("/sbin/mount", ["-u", "-o", noATimeOpts, normalizedPoint], .seconds(5))
                    if rem.exitStatus == 0 && !rem.timedOut,
                       let afterNoATime = deps.readStatFS(normalizedPoint) {
                        alsoSetNoATime = (afterNoATime.flags & UInt32(bitPattern: MNT_NOATIME)) != 0
                    }
                }
                return .ownershipDisabledViaDiskutil(alsoSetNoATime: alsoSetNoATime)
            }
            let duErr = du.timedOut
                ? "diskutil disableOwnership timed out"
                : "diskutil disableOwnership failed (status=\(du.exitStatus)): \(du.output)"
            let combined = [remountError, duErr].compactMap { $0 }.joined(separator: "; ")
            return .failed(detail: combined.isEmpty ? "ownership remained enabled" : combined)
        }

        return .failed(detail: remountError ?? "remount did not apply requested flags")
    }

    // MARK: - Live system helpers

    private static func liveStatFS(_ path: String) -> StatSnapshot? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let from = withUnsafeBytes(of: &info.f_mntfromname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        let on = withUnsafeBytes(of: &info.f_mntonname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        let fsType = withUnsafeBytes(of: &info.f_fstypename) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        return StatSnapshot(
            mountFromName: from,
            mountPoint: on,
            fsTypeName: fsType,
            flags: info.f_flags
        )
    }

    /// Runs a short-lived system tool strictly off the Swift cooperative pool
    /// with a hard deadline so a hung disk tool can never stall the SCSI pump.
    private static func runBoundedSubprocess(
        executablePath: String,
        arguments: [String],
        timeout: Duration
    ) async -> CommandOutcome {
        final class CompletionBox: @unchecked Sendable {
            private struct State {
                var continuation: CheckedContinuation<CommandOutcome, Never>?
                var settled: CommandOutcome?
                var process: Process?
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func install(_ cont: CheckedContinuation<CommandOutcome, Never>) {
                let immediate: CommandOutcome? = lock.withLock { s in
                    if let done = s.settled { return done }
                    s.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }

            func setProcess(_ proc: Process) -> Bool {
                lock.withLock { s in
                    guard s.settled == nil else { return false }
                    s.process = proc
                    return true
                }
            }

            var isSettled: Bool {
                lock.withLock { $0.settled != nil }
            }

            func finish(_ outcome: CommandOutcome) {
                let (cont, procToKill): (CheckedContinuation<CommandOutcome, Never>?, Process?) = lock.withLock { s in
                    guard s.settled == nil else { return (nil, nil) }
                    s.settled = outcome
                    let taken = s.continuation
                    s.continuation = nil
                    let proc = outcome.timedOut ? s.process : nil
                    s.process = nil
                    return (taken, proc)
                }
                if let procToKill, procToKill.isRunning {
                    procToKill.terminate()
                }
                cont?.resume(returning: outcome)
            }
        }

        let box = CompletionBox()
        let queue = DispatchQueue(label: "io.wangan.xvolume.dext-volume-normalizer", qos: .utility)
        let timeoutTask = Task {
            if (try? await Task.sleep(for: timeout)) != nil {
                box.finish(CommandOutcome(exitStatus: -1, output: "timed out", timedOut: true))
            }
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                queue.async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: executablePath)
                    proc.arguments = arguments
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    defer {
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForReading.close()
                    }
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    guard box.setProcess(proc) else { return }
                    do {
                        try proc.run()
                        if box.isSettled {
                            if proc.isRunning { proc.terminate() }
                            return
                        }
                        let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                        let group = DispatchGroup()
                        group.enter()
                        DispatchQueue.global(qos: .utility).async {
                            let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                            errBox.withLock { $0 = d }
                            group.leave()
                        }
                        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        group.wait()
                        let errData = errBox.withLock { $0 }
                        proc.waitUntilExit()
                        let combined = [
                            String(data: errData, encoding: .utf8) ?? "",
                            String(data: outData, encoding: .utf8) ?? "",
                        ]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " | ")
                        box.finish(CommandOutcome(
                            exitStatus: proc.terminationStatus,
                            output: combined,
                            timedOut: false
                        ))
                    } catch {
                        box.finish(CommandOutcome(
                            exitStatus: -1,
                            output: error.localizedDescription,
                            timedOut: false
                        ))
                    }
                }
            }
        } onCancel: {
            box.finish(CommandOutcome(exitStatus: -1, output: "cancelled", timedOut: true))
        }
    }
}

/// Event-driven, zero-polling DiskArbitration observer scoped strictly to
/// `io.wangan.xvolume.dext` that notifies `DriverKitSessionManager` whenever a
/// controller-owned volume mounts, unmounts, or disappears (e.g. second APFS
/// volume, FileVault unlock, freshly formatted disk, or unmount/remount cycle)
/// so permissions, `noatime`, and live mount paths stay synchronized automatically.
public final class DriverKitVolumeMountWatcher: @unchecked Sendable {
    private final class CallbackContext: @unchecked Sendable {
        let serverBundleID: String
        let onVolumeMounted: @Sendable () -> Void
        let trackedBSDNames = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        init(serverBundleID: String, onVolumeMounted: @escaping @Sendable () -> Void) {
            self.serverBundleID = serverBundleID
            self.onVolumeMounted = onVolumeMounted
        }
    }

    private static let appearedCallback: DADiskAppearedCallback = { disk, rawContext in
        DriverKitVolumeMountWatcher.handleAppearedOrChanged(disk, rawContext: rawContext, requireVolumePath: true)
    }

    private static let descriptionChangedCallback: DADiskDescriptionChangedCallback = { disk, _, rawContext in
        DriverKitVolumeMountWatcher.handleAppearedOrChanged(disk, rawContext: rawContext, requireVolumePath: false)
    }

    private static let disappearedCallback: DADiskDisappearedCallback = { disk, rawContext in
        DriverKitVolumeMountWatcher.handleDisappeared(disk, rawContext: rawContext)
    }

    private static func bsdName(of disk: DADisk) -> String? {
        guard let cstr = DADiskGetBSDName(disk) else { return nil }
        let name = String(cString: cstr)
        return name.isEmpty ? nil : name
    }

    private static func handleAppearedOrChanged(
        _ disk: DADisk,
        rawContext: UnsafeMutableRawPointer?,
        requireVolumePath: Bool
    ) {
        guard let rawContext else { return }
        let context = Unmanaged<CallbackContext>.fromOpaque(rawContext).takeUnretainedValue()
        let desc = DADiskCopyDescription(disk) as? [CFString: Any]
        let hasVolumePath = desc?[kDADiskDescriptionVolumePathKey] != nil
        if requireVolumePath && !hasVolumePath {
            return
        }
        guard DextControllerMountInspector.belongsToController(disk, serverBundleID: context.serverBundleID) else {
            return
        }
        if let bsd = bsdName(of: disk) {
            context.trackedBSDNames.withLock { names in
                if hasVolumePath {
                    names.insert(bsd)
                } else {
                    names.remove(bsd)
                }
            }
        }
        context.onVolumeMounted()
    }

    private static func handleDisappeared(_ disk: DADisk, rawContext: UnsafeMutableRawPointer?) {
        guard let rawContext else { return }
        let context = Unmanaged<CallbackContext>.fromOpaque(rawContext).takeUnretainedValue()
        let bsd = bsdName(of: disk)
        let wasTracked = bsd.map { name in
            context.trackedBSDNames.withLock { $0.remove(name) != nil }
        } ?? false
        guard wasTracked || DextControllerMountInspector.belongsToController(disk, serverBundleID: context.serverBundleID) else {
            return
        }
        context.onVolumeMounted()
    }

    private struct SessionHandle: @unchecked Sendable {
        let session: DASession
        let rawContext: UnsafeMutableRawPointer
    }

    private let queue = DispatchQueue(label: "io.wangan.xvolume.driverkit-volume-watcher", qos: .utility)
    private let state = OSAllocatedUnfairLock<SessionHandle?>(initialState: nil)

    public init?(
        serverBundleID: String = DextWireABI.dextBundleID,
        onVolumeMounted: @escaping @Sendable () -> Void
    ) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return nil
        }
        let context = CallbackContext(serverBundleID: serverBundleID, onVolumeMounted: onVolumeMounted)
        let rawContext = Unmanaged.passRetained(context).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, Self.appearedCallback, rawContext)
        DARegisterDiskDescriptionChangedCallback(
            session,
            nil,
            [kDADiskDescriptionVolumePathKey] as CFArray,
            Self.descriptionChangedCallback,
            rawContext
        )
        DARegisterDiskDisappearedCallback(session, nil, Self.disappearedCallback, rawContext)
        DASessionSetDispatchQueue(session, queue)
        let handle = SessionHandle(session: session, rawContext: rawContext)
        state.withLock { $0 = handle }
    }

    public func close() {
        guard let handle = state.withLock({ s -> SessionHandle? in
            let existing = s
            s = nil
            return existing
        }) else {
            return
        }
        queue.async {
            DAUnregisterCallback(
                handle.session,
                unsafeBitCast(Self.appearedCallback, to: UnsafeMutableRawPointer.self),
                handle.rawContext
            )
            DAUnregisterCallback(
                handle.session,
                unsafeBitCast(Self.descriptionChangedCallback, to: UnsafeMutableRawPointer.self),
                handle.rawContext
            )
            DAUnregisterCallback(
                handle.session,
                unsafeBitCast(Self.disappearedCallback, to: UnsafeMutableRawPointer.self),
                handle.rawContext
            )
            DASessionSetDispatchQueue(handle.session, nil)
            Unmanaged<CallbackContext>.fromOpaque(handle.rawContext).release()
        }
    }

    deinit { close() }
}
#endif
