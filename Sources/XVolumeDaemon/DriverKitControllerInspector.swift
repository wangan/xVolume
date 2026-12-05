//
//  DriverKitControllerInspector.swift
//  Shared IORegistry inspection, cross-frontend mount exclusion, DiskArbitration
//  mount dissent, and userspace SCSI pump coordination for DriverKit virtual SCSI.
//
//  Shared between `xvold` (`DriverKitSessionManager`) and `xvolctl` so both the
//  GUI daemon and standalone diagnostic CLI enforce the exact same kernel safety
//  invariants.
//

#if canImport(Darwin)
import Darwin
import Foundation
import XVolumeCore

/// Unconditional cross-frontend mount guard preventing DriverKit attach or raw
/// wipe tools from touching a LUN/namespace currently mounted via FSKit
/// (`iscsi://` or `nvme://`).
public enum FSKitMountExclusion {
    public static func matchesMountSource(_ mountFrom: String, target: String, lun: UInt64) -> Bool {
        let decoded = (mountFrom.removingPercentEncoding ?? mountFrom)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = decoded.lowercased()
        let remainder: Substring
        if lowered.hasPrefix("iscsi://") {
            remainder = decoded.dropFirst("iscsi://".count)
        } else if lowered.hasPrefix("nvme://") {
            remainder = decoded.dropFirst("nvme://".count)
        } else {
            return false
        }
        let beforeQuery = remainder.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? remainder
        let beforeFrag = beforeQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? beforeQuery
        let parts = beforeFrag.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return false }
        let mountedTarget = String(parts[1]).lowercased()
        guard mountedTarget == target.lowercased() else { return false }
        guard let mountedLUN = UInt64(parts[2]) else { return false }
        return mountedLUN == lun
    }

    public static func requireNoFSKitMount(target: String, lun: UInt64) throws {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard let buffer, count > 0 else {
            throw NSError(
                domain: "io.wangan.xvolume.driverkit",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Cannot inspect the host mount table"]
            )
        }
        defer { free(buffer) }
        for index in 0..<Int(count) {
            var entry = buffer[index]
            let from = withUnsafeBytes(of: &entry.f_mntfromname) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            if matchesMountSource(from, target: target, lun: lun) {
                throw NSError(
                    domain: "io.wangan.xvolume.driverkit",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey:
                        "The LUN still has an FSKit mount (\(from)); detach the FSKit mount before attaching via DriverKit or wiping"]
                )
            }
        }
    }
}
#endif

#if canImport(IOKit) && canImport(DiskArbitration)
import CryptoKit
import DiskArbitration
import IOKit
import os

/// Live IORegistry controller constraint snapshot for `io.wangan.xvolume.dext`.
public struct DriverKitControllerProperties: Sendable, Equatable {
    public let matchedCount: Int
    public let softwareIOEnabled: Bool
    public let maxByteRead: Int
    public let maxByteWrite: Int
    public let maxSegByteRead: Int
    public let maxSegByteWrite: Int
    public let maxSegCountRead: Int
    public let maxSegCountWrite: Int
    public let minSegmentAlignment: Int
    public let dmaSpecAlignment: Int

    public init(
        matchedCount: Int,
        softwareIOEnabled: Bool,
        maxByteRead: Int,
        maxByteWrite: Int,
        maxSegByteRead: Int,
        maxSegByteWrite: Int,
        maxSegCountRead: Int,
        maxSegCountWrite: Int,
        minSegmentAlignment: Int,
        dmaSpecAlignment: Int
    ) {
        self.matchedCount = matchedCount
        self.softwareIOEnabled = softwareIOEnabled
        self.maxByteRead = maxByteRead
        self.maxByteWrite = maxByteWrite
        self.maxSegByteRead = maxSegByteRead
        self.maxSegByteWrite = maxSegByteWrite
        self.maxSegCountRead = maxSegCountRead
        self.maxSegCountWrite = maxSegCountWrite
        self.minSegmentAlignment = minSegmentAlignment
        self.dmaSpecAlignment = dmaSpecAlignment
    }

    public var constraintsSafeFor27_2: Bool {
        matchedCount > 0 && DriverKitSafetyPolicy.areBareMetal27_2ControllerConstraintsSafe(
            maxByteRead: maxByteRead,
            maxByteWrite: maxByteWrite,
            maxSegByteRead: maxSegByteRead,
            maxSegByteWrite: maxSegByteWrite,
            maxSegCountRead: maxSegCountRead,
            maxSegCountWrite: maxSegCountWrite,
            minSegmentAlignment: minSegmentAlignment,
            dmaSpecAlignment: dmaSpecAlignment
        )
    }

    public var summary: String {
        "controllers=\(matchedCount) softwareIO=\(softwareIOEnabled) "
            + "maxByteR=\(maxByteRead) maxByteW=\(maxByteWrite) "
            + "maxSegByteR=\(maxSegByteRead) maxSegByteW=\(maxSegByteWrite) "
            + "maxSegCountR=\(maxSegCountRead) maxSegCountW=\(maxSegCountWrite) "
            + "minAlign=\(minSegmentAlignment) dmaSpecAlign=\(dmaSpecAlignment)"
    }
}

/// Live IORegistry descendant media snapshot for `io.wangan.xvolume.dext`.
public struct DriverKitControllerMediaSnapshot: Sendable, Equatable {
    public var sawController: Bool
    public var hasActiveTargetNodes: Bool
    public var writeCacheState: Bool?
    public var wholeDiskBSDName: String?
    public var wholeDiskRemovable: Bool?
    public var wholeDiskSize: UInt64?
    public var blockStorageReadErrors: UInt64
    public var sawAPFSStorePartition: Bool
    public var sawAPFSContainer: Bool

    public init(
        sawController: Bool = false,
        hasActiveTargetNodes: Bool = false,
        writeCacheState: Bool? = nil,
        wholeDiskBSDName: String? = nil,
        wholeDiskRemovable: Bool? = nil,
        wholeDiskSize: UInt64? = nil,
        blockStorageReadErrors: UInt64 = 0,
        sawAPFSStorePartition: Bool = false,
        sawAPFSContainer: Bool = false
    ) {
        self.sawController = sawController
        self.hasActiveTargetNodes = hasActiveTargetNodes
        self.writeCacheState = writeCacheState
        self.wholeDiskBSDName = wholeDiskBSDName
        self.wholeDiskRemovable = wholeDiskRemovable
        self.wholeDiskSize = wholeDiskSize
        self.blockStorageReadErrors = blockStorageReadErrors
        self.sawAPFSStorePartition = sawAPFSStorePartition
        self.sawAPFSContainer = sawAPFSContainer
    }

    public func formatSummary() -> String {
        let disk = wholeDiskBSDName ?? "pending"
        let size = wholeDiskSize.map { String($0) } ?? "nil"
        let rem = wholeDiskRemovable.map { String($0) } ?? "nil"
        let wce = writeCacheState.map { String($0) } ?? "nil"
        return "disk=\(disk) size=\(size) Removable=\(rem) WriteCacheState=\(wce) readErrors=\(blockStorageReadErrors) apfsContainer=\(sawAPFSContainer)"
    }
}

public enum KernelWriteCacheBarrierStatus: Sendable, Equatable {
    case verified(summary: String)
    /// Kernel `IOBlockStorageDriver` recorded `Errors (Read) > 0` before an
    /// `AppleAPFSContainerScheme` child could attach (on macOS 27.0–27.2
    /// without `Software IO`, `AppleAPFSContainerScheme::probe`'s 1536-byte
    /// `nx_superblock_t` `kalloc` buffer occasionally straddles two
    /// non-contiguous 16 KiB pages and is rejected pre-IORPC).
    case probeReadErrorDetected(readErrors: UInt64, summary: String)
    case timedOut(summary: String)
}

public enum DriverKitControllerInspector {
    private static let apfsPartitionTypeGUID = "EF57347C-0000-11AA-AA11-00306543ECAC"
    private static let maxIteratorResets = 8

    private static func readInt(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else {
            return nil
        }
        return (raw as? NSNumber)?.intValue
    }

    private static func readBool(_ entry: io_registry_entry_t, _ key: String) -> Bool? {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(),
              CFGetTypeID(raw) == CFBooleanGetTypeID() else {
            return nil
        }
        return CFBooleanGetValue((raw as! CFBoolean))
    }

    /// Inspects the live `IOUserSCSIParallelInterfaceController` owned by `serverBundleID`.
    /// Returns `nil` when no matching DriverKit controller is loaded in IORegistry.
    public static func inspectControllerProperties(
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> DriverKitControllerProperties? {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOUserSCSIParallelInterfaceController"),
            &iterator
        )
        guard kr == KERN_SUCCESS, iterator != 0 else { return nil }
        defer { IOObjectRelease(iterator) }

        var matched = 0
        var lastProps: DriverKitControllerProperties?

        for resetAttempt in 0...maxIteratorResets {
            matched = 0
            lastProps = nil
            while true {
                let service = IOIteratorNext(iterator)
                if service == 0 { break }
                defer { IOObjectRelease(service) }
                guard let serverName = IORegistryEntryCreateCFProperty(
                    service, "IOUserServerName" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String, serverName == serverBundleID else {
                    continue
                }
                matched += 1
                let maxByteRead = readInt(service, "IOMaximumByteCountRead") ?? -1
                let maxByteWrite = readInt(service, "IOMaximumByteCountWrite") ?? -1
                let maxSegByteRead = readInt(service, "IOMaximumSegmentByteCountRead") ?? -1
                let maxSegByteWrite = readInt(service, "IOMaximumSegmentByteCountWrite") ?? -1
                let maxSegCountRead = readInt(service, "IOMaximumSegmentCountRead") ?? -1
                let maxSegCountWrite = readInt(service, "IOMaximumSegmentCountWrite") ?? -1
                let minAlign = readInt(service, "IOMinimumSegmentAlignmentByteCount") ?? -1
                let dmaSpecAlign = readInt(service, DextWireABI.dmaSpecAlignmentPropertyKey) ?? -1
                let softwareIOProp = readBool(service, "Software IO") ?? false
                let softwareIO = softwareIOProp || (maxByteRead >= 65_536 && maxSegCountRead >= 16)
                lastProps = DriverKitControllerProperties(
                    matchedCount: matched,
                    softwareIOEnabled: softwareIO,
                    maxByteRead: maxByteRead,
                    maxByteWrite: maxByteWrite,
                    maxSegByteRead: maxSegByteRead,
                    maxSegByteWrite: maxSegByteWrite,
                    maxSegCountRead: maxSegCountRead,
                    maxSegCountWrite: maxSegCountWrite,
                    minSegmentAlignment: minAlign,
                    dmaSpecAlignment: dmaSpecAlign
                )
            }
            if IOIteratorIsValid(iterator) != 0 || resetAttempt == maxIteratorResets {
                break
            }
            IOIteratorReset(iterator)
        }
        guard matched > 0 else { return nil }
        return lastProps
    }

    public static func requireControllerBounce4KConstraints(
        serverBundleID: String = DextWireABI.dextBundleID
    ) throws -> String {
        guard let props = inspectControllerProperties(serverBundleID: serverBundleID) else {
            throw NSError(
                domain: "io.wangan.xvolume.driverkit",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "Refusing bare-metal 27.2 APFS automount: no live \(serverBundleID) controller in IORegistry"]
            )
        }
        guard props.constraintsSafeFor27_2 else {
            throw NSError(
                domain: "io.wangan.xvolume.driverkit",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "Refusing bare-metal 27.2 APFS automount: live \(serverBundleID) controller constraints unsafe (\(props.summary))"]
            )
        }
        return props.summary
    }

    public static func snapshotControllerState(
        expectedSizeBytes: UInt64? = nil,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Result<DriverKitControllerMediaSnapshot, Error> {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOUserSCSIParallelInterfaceController"),
            &iterator
        )
        guard kr == KERN_SUCCESS else {
            return .failure(NSError(
                domain: "io.wangan.xvolume.driverkit",
                code: Int(kr),
                userInfo: [NSLocalizedDescriptionKey: "IOServiceGetMatchingServices failed: 0x\(String(kr, radix: 16))"]
            ))
        }
        guard iterator != 0 else {
            return .success(DriverKitControllerMediaSnapshot())
        }
        defer { IOObjectRelease(iterator) }

        var snap = DriverKitControllerMediaSnapshot()

        for outerReset in 0...maxIteratorResets {
            snap = DriverKitControllerMediaSnapshot()
            while true {
                let controller = IOIteratorNext(iterator)
                if controller == 0 { break }
                defer { IOObjectRelease(controller) }

                guard let serverName = IORegistryEntryCreateCFProperty(
                    controller, "IOUserServerName" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String, serverName == serverBundleID else {
                    continue
                }
                snap.sawController = true

                var childIterator: io_iterator_t = 0
                let ckr = IORegistryEntryCreateIterator(
                    controller,
                    kIOServicePlane,
                    IOOptionBits(kIORegistryIterateRecursively),
                    &childIterator
                )
                guard ckr == KERN_SUCCESS, childIterator != 0 else { continue }
                defer { IOObjectRelease(childIterator) }

                var controllerSnap = snap
                var childValid = false
                for childReset in 0...maxIteratorResets {
                    controllerSnap = snap
                    while true {
                        let child = IOIteratorNext(childIterator)
                        if child == 0 { break }
                        defer { IOObjectRelease(child) }
                        guard IORegistryEntryInPlane(child, kIOServicePlane) != 0 else { continue }

                        if IOObjectConformsTo(child, "IOSCSIPeripheralDeviceType00") != 0
                            || IOObjectConformsTo(child, "IOSCSIParallelInterfaceDevice") != 0
                            || IOObjectConformsTo(child, "IOMedia") != 0 {
                            controllerSnap.hasActiveTargetNodes = true
                        }

                        if let wce = readBool(child, "WriteCacheState") {
                            controllerSnap.writeCacheState = wce
                        }

                        if IOObjectConformsTo(child, "IOBlockStorageDriver") != 0,
                           let stats = IORegistryEntryCreateCFProperty(
                               child, "Statistics" as CFString, kCFAllocatorDefault, 0
                           )?.takeRetainedValue() as? NSDictionary,
                           let readErrs = (stats["Errors (Read)"] as? NSNumber)?.uint64Value {
                            controllerSnap.blockStorageReadErrors = max(controllerSnap.blockStorageReadErrors, readErrs)
                        }

                        if IOObjectConformsTo(child, "AppleAPFSMedia") != 0
                            || IOObjectConformsTo(child, "AppleAPFSContainerScheme") != 0 {
                            controllerSnap.sawAPFSContainer = true
                        }

                        if IOObjectConformsTo(child, "IOMedia") != 0,
                           IOObjectConformsTo(child, "AppleAPFSMedia") == 0 {
                            let isWhole = (IORegistryEntryCreateCFProperty(
                                child, "Whole" as CFString, kCFAllocatorDefault, 0
                            )?.takeRetainedValue() as? NSNumber)?.boolValue ?? false
                            if isWhole {
                                let candSize = (IORegistryEntryCreateCFProperty(
                                    child, "Size" as CFString, kCFAllocatorDefault, 0
                                )?.takeRetainedValue() as? NSNumber)?.uint64Value
                                if expectedSizeBytes == nil || candSize == expectedSizeBytes || controllerSnap.wholeDiskBSDName == nil {
                                    controllerSnap.wholeDiskBSDName = IORegistryEntryCreateCFProperty(
                                        child, "BSD Name" as CFString, kCFAllocatorDefault, 0
                                    )?.takeRetainedValue() as? String
                                    controllerSnap.wholeDiskSize = candSize
                                    if let rem = readBool(child, "Removable") {
                                        controllerSnap.wholeDiskRemovable = rem
                                    }
                                }
                            } else if let content = IORegistryEntryCreateCFProperty(
                                child, "Content" as CFString, kCFAllocatorDefault, 0
                            )?.takeRetainedValue() as? String,
                                      content.caseInsensitiveCompare(apfsPartitionTypeGUID) == .orderedSame {
                                controllerSnap.sawAPFSStorePartition = true
                            }
                        }
                    }
                    if IOIteratorIsValid(childIterator) != 0 {
                        childValid = true
                        break
                    }
                    if childReset < maxIteratorResets {
                        IOIteratorReset(childIterator)
                    }
                }
                if !childValid {
                    controllerSnap.hasActiveTargetNodes = true
                }
                snap = controllerSnap
            }
            if IOIteratorIsValid(iterator) != 0 || outerReset == maxIteratorResets {
                break
            }
            IOIteratorReset(iterator)
        }
        return .success(snap)
    }

    public static func waitForControllerTargetAbsent(
        serverBundleID: String = DextWireABI.dextBundleID,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled {
            if case .success(let snap) = snapshotControllerState(expectedSizeBytes: nil, serverBundleID: serverBundleID),
               snap.sawController,
               !snap.hasActiveTargetNodes {
                _ = try? await Task.sleep(for: .milliseconds(150))
                return true
            }
            if ContinuousClock.now >= deadline {
                return false
            }
            if (try? await Task.sleep(for: .milliseconds(25))) == nil {
                return false
            }
        }
        return false
    }

    public static func waitForKernelWriteCacheBarrierState(
        expectedSizeBytes: UInt64? = nil,
        serverBundleID: String = DextWireABI.dextBundleID,
        timeout: Duration = .seconds(5)
    ) async -> KernelWriteCacheBarrierStatus {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var lastObservation = "no controller found"
        var wholeDiskFirstSeenAt: ContinuousClock.Instant? = nil

        while !Task.isCancelled {
            switch snapshotControllerState(expectedSizeBytes: expectedSizeBytes, serverBundleID: serverBundleID) {
            case .failure(let error):
                lastObservation = error.localizedDescription
                wholeDiskFirstSeenAt = nil
            case .success(let snap):
                guard snap.sawController else {
                    lastObservation = "controller \(serverBundleID) not present"
                    wholeDiskFirstSeenAt = nil
                    break
                }
                let sizeMatch = expectedSizeBytes.map { snap.wholeDiskSize == $0 } ?? true
                let summary = snap.formatSummary()
                lastObservation = summary

                if snap.blockStorageReadErrors > 0 && !snap.sawAPFSContainer {
                    if (try? await Task.sleep(for: .milliseconds(75))) == nil {
                        break
                    }
                    if case .success(let settled) = snapshotControllerState(
                        expectedSizeBytes: expectedSizeBytes,
                        serverBundleID: serverBundleID
                    ) {
                        let settledSummary = settled.formatSummary()
                        lastObservation = settledSummary
                        if settled.blockStorageReadErrors > 0 && !settled.sawAPFSContainer {
                            return .probeReadErrorDetected(
                                readErrors: settled.blockStorageReadErrors,
                                summary: settledSummary
                            )
                        }
                        continue
                    }
                    return .probeReadErrorDetected(
                        readErrors: snap.blockStorageReadErrors,
                        summary: summary
                    )
                }

                let baseReady = (snap.writeCacheState == true)
                    && (snap.wholeDiskRemovable == false)
                    && (snap.wholeDiskBSDName?.isEmpty == false)
                    && sizeMatch

                if baseReady {
                    let firstSeen = wholeDiskFirstSeenAt ?? ContinuousClock.now
                    wholeDiskFirstSeenAt = firstSeen
                    if snap.sawAPFSContainer {
                        return .verified(summary: summary)
                    }
                    let settleWindow: Duration = snap.sawAPFSStorePartition
                        ? .milliseconds(600)
                        : .milliseconds(350)
                    if ContinuousClock.now >= firstSeen.advanced(by: settleWindow) {
                        return .verified(summary: summary)
                    }
                } else {
                    wholeDiskFirstSeenAt = nil
                }
            }

            if ContinuousClock.now >= deadline {
                break
            }
            if (try? await Task.sleep(for: .milliseconds(25))) == nil {
                break
            }
        }
        return .timedOut(summary: lastObservation)
    }
}

/// Cross-process single-writer LUN flock lease + lazy DiskArbitration mount-dissent
/// guard scoped strictly to `io.wangan.xvolume.dext`.
public final class DriverKitMountDissentGuard: @unchecked Sendable {
    private final class ApprovalContext: @unchecked Sendable {
        let armed = OSAllocatedUnfairLock(initialState: false)
    }

    private static let mountApprovalCallback: DADiskMountApprovalCallback = { disk, rawContext in
        guard let rawContext else { return nil }
        let context = Unmanaged<ApprovalContext>.fromOpaque(rawContext).takeUnretainedValue()
        guard context.armed.withLock({ $0 }),
              DextControllerMountInspector.belongsToController(disk, serverBundleID: DextWireABI.dextBundleID) else {
            return nil
        }
        return Unmanaged.passRetained(DADissenterCreate(
            kCFAllocatorDefault, DAReturn(kDAReturnNotPermitted),
            "xVolume DriverKit: automatic mounts are paused during detach" as CFString))
    }

    private struct SessionHandle: @unchecked Sendable {
        let session: DASession
        let rawContext: UnsafeMutableRawPointer
    }

    private struct GuardState: Sendable {
        var descriptor: Int32 = -1
        var sessionHandle: SessionHandle? = nil
        var approvalCallbackRegistered = false
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: GuardState())
    private let approvalContext = ApprovalContext()
    private let allowAutomount: Bool
    private let guardQueue = DispatchQueue(label: "io.wangan.xvolume.driverkit-mount-guard")

    public init(target: String, lun: UInt64, allowAutomount: Bool = true) throws {
        self.allowAutomount = allowAutomount
        try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)

        let lockDirPath = "/var/tmp/io.wangan.xvolume.leases"
        var dirStat = stat()
        if lstat(lockDirPath, &dirStat) == 0 {
            guard (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  (dirStat.st_mode & S_ISVTX) != 0 || dirStat.st_uid == 0 || dirStat.st_uid == geteuid() else {
                throw Self.failure("DriverKit lease path \(lockDirPath) is not a safe directory")
            }
        } else {
            if mkdir(lockDirPath, 0o1777) != 0 && errno != EEXIST {
                throw Self.failure("Cannot create DriverKit lease directory \(lockDirPath)")
            }
            _ = chmod(lockDirPath, 0o1777)
            guard lstat(lockDirPath, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                throw Self.failure("DriverKit lease path \(lockDirPath) is unsafe")
            }
        }
        let name = SHA256.hash(data: Data("\(target.lowercased())#\(lun)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let path = (lockDirPath as NSString).appendingPathComponent(name + ".lock")
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard fd >= 0 else { throw Self.failure("Cannot open DriverKit LUN lease at \(path)") }
        var status = stat()
        let euid = geteuid()
        let fileSafe = (fstat(fd, &status) == 0)
            && (status.st_mode & S_IFMT) == S_IFREG
            && status.st_nlink == 1
        guard fileSafe, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw Self.failure("Another process holds the DriverKit LUN lease, or the lease is unsafe")
        }
        if status.st_uid == euid && (status.st_mode & 0o777) != 0o666 {
            _ = fchmod(fd, 0o666)
        }
        if !allowAutomount {
            guard let session = DASessionCreate(kCFAllocatorDefault) else {
                Darwin.close(fd)
                throw Self.failure("Cannot create Disk Arbitration guard")
            }
            approvalContext.armed.withLock { $0 = true }
            let rawContext = Unmanaged.passRetained(approvalContext).toOpaque()
            DARegisterDiskMountApprovalCallback(session, nil, Self.mountApprovalCallback, rawContext)
            DASessionSetDispatchQueue(session, guardQueue)
            let handle = SessionHandle(session: session, rawContext: rawContext)
            state.withLock { guardState in
                guardState.descriptor = fd
                guardState.sessionHandle = handle
                guardState.approvalCallbackRegistered = true
            }
        } else {
            state.withLock { $0.descriptor = fd }
        }
    }

    public func setShutdownMountDissent(_ armed: Bool) async {
        guard allowAutomount else { return }
        approvalContext.armed.withLock { $0 = armed }
        guard armed else { return }

        let needsRegistration = state.withLock { guardState -> Bool in
            guard !guardState.closed, !guardState.approvalCallbackRegistered else {
                return false
            }
            guardState.approvalCallbackRegistered = true
            return true
        }
        guard needsRegistration else { return }

        final class RegistrationWaitBox: @unchecked Sendable {
            private struct WaitState {
                var continuation: CheckedContinuation<Void, Never>?
                var settled = false
            }
            private let lock = OSAllocatedUnfairLock(initialState: WaitState())

            func install(_ cont: CheckedContinuation<Void, Never>) {
                let immediate: CheckedContinuation<Void, Never>? = lock.withLock { s in
                    if s.settled { return cont }
                    s.continuation = cont
                    return nil
                }
                immediate?.resume()
            }

            func complete() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock { s in
                    guard !s.settled else { return nil }
                    s.settled = true
                    let taken = s.continuation
                    s.continuation = nil
                    return taken
                }
                cont?.resume()
            }
        }

        let waitBox = RegistrationWaitBox()
        let timeoutTask = Task {
            if (try? await Task.sleep(for: .milliseconds(250))) != nil {
                waitBox.complete()
            }
        }
        defer { timeoutTask.cancel() }

        await withCheckedContinuation { continuation in
            waitBox.install(continuation)
            guardQueue.async { [self] in
                defer { waitBox.complete() }
                guard !self.state.withLock({ $0.closed }) else { return }
                guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
                let rawContext = Unmanaged.passRetained(self.approvalContext).toOpaque()
                let handle = SessionHandle(session: session, rawContext: rawContext)
                let installed = self.state.withLock { guardState -> Bool in
                    guard !guardState.closed else { return false }
                    guardState.sessionHandle = handle
                    return true
                }
                guard installed else {
                    Unmanaged<ApprovalContext>.fromOpaque(rawContext).release()
                    return
                }
                DARegisterDiskMountApprovalCallback(session, nil, Self.mountApprovalCallback, rawContext)
                DASessionSetDispatchQueue(session, self.guardQueue)
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "io.wangan.xvolume.driverkit", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }

    public func close() {
        approvalContext.armed.withLock { $0 = false }
        let (fd, handle) = state.withLock { guardState -> (Int32, SessionHandle?) in
            let existingFD = guardState.descriptor
            let existingHandle = guardState.sessionHandle
            guardState.descriptor = -1
            guardState.sessionHandle = nil
            guardState.closed = true
            return (existingFD, existingHandle)
        }
        if fd >= 0 {
            Darwin.close(fd)
        }
        if let handle {
            let queue = guardQueue
            queue.async {
                DAUnregisterCallback(
                    handle.session,
                    unsafeBitCast(Self.mountApprovalCallback, to: UnsafeMutableRawPointer.self),
                    handle.rawContext
                )
                DASessionSetDispatchQueue(handle.session, nil)
                Unmanaged<ApprovalContext>.fromOpaque(handle.rawContext).release()
            }
        }
    }

    deinit { close() }
}

/// Coordinates the userspace `DextBridge` pump lifecycle across clean `Target 0`
/// pre-IORPC probe self-healing bounces so `bridge.unpublish()` NEVER runs while
/// any userspace servicer task still holds or writes a shared arena slot.
public actor DriverKitPumpCoordinator {
    private let bridge: DextBridge
    private let handle: String
    private let core: DaemonCore
    private let blockSize: Int
    private let blockCount: UInt64
    private let waitForTargetAbsent: @Sendable (Duration) async -> Bool

    private var currentPump: Task<Void, Never>? = nil
    private var graceCancelTask: Task<Void, Never>? = nil
    private var currentGeneration: UInt64 = 0
    private var stopRequested = false
    private var republishing = false
    private var isFinished = false
    private var doneWaiters: [CheckedContinuation<Void, Never>] = []
    private var baseDextStats: DextStats? = nil
    private var baseFailedTasks: UInt64 = 0
    private let gracefulDrainTimeout: Duration = .seconds(15)

    public init(
        bridge: DextBridge,
        handle: String,
        core: DaemonCore,
        blockSize: Int,
        blockCount: UInt64,
        waitForTargetAbsent: @escaping @Sendable (Duration) async -> Bool = { timeout in
            await DriverKitControllerInspector.waitForControllerTargetAbsent(timeout: timeout)
        }
    ) {
        self.bridge = bridge
        self.handle = handle
        self.core = core
        self.blockSize = blockSize
        self.blockCount = blockCount
        self.waitForTargetAbsent = waitForTargetAbsent
    }

    public func baselines() -> (dextStats: DextStats?, failedTasks: UInt64) {
        (baseDextStats, baseFailedTasks)
    }

    public func start() async throws {
        guard !stopRequested else {
            finishLocked()
            return
        }
        _ = await waitForTargetAbsent(.seconds(3))
        if stopRequested || Task.isCancelled {
            finishLocked()
            return
        }
        baseDextStats = try? await bridge.stats()
        baseFailedTasks = await bridge.failedTaskCount
        if stopRequested || Task.isCancelled {
            finishLocked()
            return
        }
        try await bridge.publish(blockSize: blockSize, blockCount: blockCount)
        if stopRequested || Task.isCancelled {
            try? await bridge.unpublish()
            finishLocked()
            return
        }
        spawnPumpLocked()
    }

    public func drainAndRepublishTarget0() async throws -> Bool {
        guard !stopRequested, !republishing, !isFinished else { return false }
        republishing = true

        if let pump = currentPump {
            currentGeneration &+= 1
            await stopPumpGracefully(pump)
            currentPump = nil
        }

        if stopRequested {
            republishing = false
            finishLocked()
            return false
        }
        if Task.isCancelled {
            republishing = false
            spawnPumpLocked()
            return false
        }

        do {
            try await bridge.unpublish()
            _ = await waitForTargetAbsent(.seconds(3))
            if stopRequested {
                republishing = false
                finishLocked()
                return false
            }
            if Task.isCancelled {
                currentGeneration &+= 1
                republishing = false
                return false
            }
            baseDextStats = try? await bridge.stats()
            baseFailedTasks = await bridge.failedTaskCount
            try await bridge.publish(blockSize: blockSize, blockCount: blockCount)
            republishing = false
            spawnPumpLocked()
            return true
        } catch {
            republishing = false
            finishLocked()
            throw error
        }
    }

    public func requestStop() {
        stopRequested = true
        if let pump = currentPump {
            let bridge = self.bridge
            let grace = self.gracefulDrainTimeout
            graceCancelTask?.cancel()
            graceCancelTask = Task {
                await bridge.requestGracefulDrain()
                do {
                    try await Task.sleep(for: grace)
                    pump.cancel()
                } catch {
                    // Pump finished graceful drain within the grace period.
                }
            }
        }
        if currentPump == nil && !republishing {
            finishLocked()
        }
    }

    public func waitUntilStopped() async {
        if !isFinished {
            await withCheckedContinuation { cont in
                doneWaiters.append(cont)
            }
        }
        if let pump = currentPump {
            await stopPumpGracefully(pump)
            currentPump = nil
        }
        graceCancelTask?.cancel()
        graceCancelTask = nil
    }

    private func stopPumpGracefully(_ pump: Task<Void, Never>) async {
        await bridge.requestGracefulDrain()
        let grace = self.gracefulDrainTimeout
        let fallbackCancel = Task {
            do {
                try await Task.sleep(for: grace)
                pump.cancel()
            } catch {
                // Completed cleanly before grace timeout.
            }
        }
        await pump.value
        fallbackCancel.cancel()
    }

    private func spawnPumpLocked() {
        currentGeneration &+= 1
        let gen = currentGeneration
        let bridge = self.bridge
        let handle = self.handle
        let core = self.core
        let task = Task {
            await bridge.run(handle: handle, core: core, publishLUN: false)
        }
        currentPump = task
        if stopRequested {
            task.cancel()
        }
        Task { [weak self] in
            await task.value
            await self?.pumpDidExit(generation: gen)
        }
    }

    private func pumpDidExit(generation: UInt64) {
        guard generation == currentGeneration else { return }
        currentPump = nil
        graceCancelTask?.cancel()
        graceCancelTask = nil
        if !republishing {
            finishLocked()
        }
    }

    private func finishLocked() {
        stopRequested = true
        graceCancelTask?.cancel()
        graceCancelTask = nil
        guard !isFinished else { return }
        isFinished = true
        let waiters = doneWaiters
        doneWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
#endif
