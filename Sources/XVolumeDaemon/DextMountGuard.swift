//
//  DextMountGuard.swift
//  Safe pre-exit volume unmount coordinator for DriverKit virtual SCSI.
//
//  Why this exists:
//  When `xvolctl dext attach` publishes a virtual SCSI LUN (`RMB = 0`), macOS
//  synthesizes child partition/APFS container media (`IOMedia` / `AppleAPFSMedia` /
//  `AppleAPFSVolume`) and mounts filesystems on top of it. If `dext-attach`
//  stops its userspace SCSI task pump and calls `UserDestroyTargetForID(0)` while
//  any volume backed by that controller is still mounted, `diskarbitrationd`
//  detects the vanished media ~1 ms later, places the mount on `danglingVolumeList`,
//  and invokes `unmount(..., MNT_FORCE)` against a dead block stack — wedging
//  `diskarbitrationd` in uninterruptible kernel wait (`Us`) until reboot.
//
//  Invariants enforced here:
//  1. Zero `diskarbitrationd` IPC when no controller-owned volume is mounted:
//     ownership discovery uses pure kernel `IORegistry` (`kIOServicePlane` with
//     `IOIteratorIsValid` + `IOIteratorReset` mutation retry) plus non-blocking
//     `getmntinfo_r_np(..., MNT_NOWAIT)`.
//  2. Zero synchronous `DiskArbitration` or `unmount(2)` calls on the Swift
//     Concurrency cooperative thread pool: every `DASessionCreate`, `DADiskCreate*`,
//     `DASessionSetDispatchQueue`, `DADiskUnmount`, and `Darwin.unmount` call runs
//     on a dedicated GCD `DispatchQueue` strictly under `UnmountCompletionBox`
//     timeout protection so a wedged `diskarbitrationd` can never starve
//     `DextBridge`'s SCSI pump tasks.
//  3. The userspace `DextBridge` SCSI pump stays alive throughout unmount so
//     APFS/VFS can flush journal checkpoints and `SYNCHRONIZE CACHE` cleanly.
//  4. Voluntary `unpublish` (`UserDestroyTargetForID(0)`) never runs while any
//     controller-owned mount remains in the kernel mount table.
//

#if canImport(IOKit) && canImport(DiskArbitration)
import Darwin
import DiskArbitration
import Foundation
import IOKit
import XVolumeCore
import os

/// A mounted filesystem backed by an `IOMedia` descendant of our DriverKit
/// `IOUserSCSIParallelInterfaceController` (including synthesized APFS container
/// volumes and mounted APFS snapshots).
public struct DextControllerOwnedMount: Sendable, Equatable {
    public let bsdName: String
    public let mountFromName: String
    public let mountPoint: String
    public let isSnapshot: Bool
    public let isFSKit: Bool
    public let mountFlags: UInt32
    public let fsTypeName: String

    public init(
        bsdName: String,
        mountFromName: String,
        mountPoint: String,
        isSnapshot: Bool = false,
        isFSKit: Bool = false,
        mountFlags: UInt32 = 0,
        fsTypeName: String = ""
    ) {
        self.bsdName = bsdName
        self.mountFromName = mountFromName
        self.mountPoint = mountPoint
        self.isSnapshot = isSnapshot
        self.isFSKit = isFSKit
        self.mountFlags = mountFlags
        self.fsTypeName = fsTypeName
    }
}

/// Outcome of a single volume unmount attempt.
public enum DextVolumeUnmountOutcome: Sendable, Equatable {
    case unmounted
    case notMounted
    case busy(detail: String)
    case failed(detail: String)
    case timedOut
}

/// Seam for unmounting a single controller-owned volume so tests can exercise
/// retry, busy-hold, force escalation, and live-SCSI-pump ordering offline
/// without contacting `diskarbitrationd`.
public protocol DextVolumeUnmounting: Sendable {
    func unmount(
        _ mount: DextControllerOwnedMount,
        force: Bool,
        timeout: Duration
    ) async -> DextVolumeUnmountOutcome
}

/// Pure parsing/matching helpers plus kernel `IORegistry` + `MNT_NOWAIT` mount
/// discovery for a DriverKit virtual SCSI controller.
public enum DextControllerMountInspector {
    private static let maxIteratorResets = 8

    /// Validates a canonical macOS disk BSD name such as `disk6`, `disk7s1`, or
    /// `disk7s1s1` (rejecting `rdisk6`, `disk`, `disk6s`, `disk6/foo`, etc.).
    public static func isValidDiskBSDName(_ candidate: String) -> Bool {
        bsdSliceCountIfValid(candidate) != nil
    }

    /// Returns the number of `s<digits>` slice suffixes on a valid disk BSD name
    /// (`disk6` -> `0`, `disk7s1` -> `1`, `disk7s1s1` -> `2`), or `0` if invalid.
    public static func bsdSliceCount(_ candidate: String) -> Int {
        bsdSliceCountIfValid(candidate) ?? 0
    }

    private static func bsdSliceCountIfValid(_ candidate: String) -> Int? {
        let bytes = Array(candidate.utf8)
        // Minimum valid name is "disk0" (5 ASCII bytes).
        guard bytes.count >= 5,
              bytes[0] == UInt8(ascii: "d"),
              bytes[1] == UInt8(ascii: "i"),
              bytes[2] == UInt8(ascii: "s"),
              bytes[3] == UInt8(ascii: "k") else {
            return nil
        }
        var index = 4
        let diskDigitStart = index
        while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
            index += 1
        }
        guard index > diskDigitStart else { return nil }
        if index == bytes.count { return 0 }
        return countSliceSuffixes(bytes[index...])
    }

    private static func countSliceSuffixes(_ slice: ArraySlice<UInt8>) -> Int? {
        guard !slice.isEmpty else { return nil }
        var index = slice.startIndex
        var count = 0
        while index < slice.endIndex {
            guard slice[index] == UInt8(ascii: "s") else { return nil }
            index += 1
            let digitStart = index
            while index < slice.endIndex,
                  slice[index] >= UInt8(ascii: "0"),
                  slice[index] <= UInt8(ascii: "9") {
                index += 1
            }
            guard index > digitStart else { return nil }
            count += 1
        }
        return count
    }

    /// Extracts the underlying BSD disk/slice name from `statfs.f_mntfromname`.
    /// Recognizes both standard `/dev/diskXsY` mounts and APFS snapshot mounts
    /// of the form `<snapshot>@/dev/diskXsY`.
    public static func extractBSDDeviceName(
        from mountFromName: String
    ) -> (bsdName: String, isSnapshot: Bool)? {
        if mountFromName.hasPrefix("/dev/") {
            let candidate = String(mountFromName.dropFirst("/dev/".count))
            guard isValidDiskBSDName(candidate) else { return nil }
            return (candidate, false)
        }
        if let marker = mountFromName.range(of: "@/dev/", options: .backwards) {
            let candidate = String(mountFromName[marker.upperBound...])
            guard isValidDiskBSDName(candidate) else { return nil }
            return (candidate, true)
        }
        return nil
    }

    /// Returns true iff `candidate` is either an exact member of `ownedBSDNames`
    /// or a partition/snapshot slice (`s<digits>...`) of a member of `ownedBSDNames`.
    /// Never matches `disk60` against `disk6` or `disk7s10` against `disk7s1`.
    public static func bsdName(
        _ candidate: String,
        belongsToOwnedBSDNames ownedBSDNames: Set<String>
    ) -> Bool {
        guard isValidDiskBSDName(candidate), !ownedBSDNames.isEmpty else {
            return false
        }
        if ownedBSDNames.contains(candidate) {
            return true
        }
        for owned in ownedBSDNames where isValidDiskBSDName(owned) {
            guard candidate.hasPrefix(owned) else { continue }
            let remainder = Array(candidate.utf8.dropFirst(owned.utf8.count))
            if countSliceSuffixes(remainder[...]) != nil {
                return true
            }
        }
        return false
    }

    /// Defense-in-depth guard: never target root, `/dev`, `/System`, or core OS paths.
    public static func isProtectedSystemMountPoint(_ mountPoint: String) -> Bool {
        let normalized = normalizeMountPath(mountPoint)
        if normalized.isEmpty || normalized == "/" || normalized == "/Volumes" || normalized == "/private" {
            return true
        }
        if normalized == "/dev" || normalized.hasPrefix("/dev/") {
            return true
        }
        if normalized == "/System" || normalized.hasPrefix("/System/") {
            return true
        }
        if normalized == "/private/var/vm" || normalized.hasPrefix("/private/var/vm/") {
            return true
        }
        if normalized == "/private/var/db" || normalized.hasPrefix("/private/var/db/") {
            return true
        }
        return false
    }

    public static func normalizeMountPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Filters a kernel mount table snapshot down to mounts backed by `ownedBSDNames`,
    /// ordered safest-to-unmount first:
    /// 1. Deeper nested mount paths before ancestor paths
    /// 2. APFS snapshots (`<snap>@/dev/...` or `diskXsYsZ` snapshot slices) before base volumes
    /// 3. Deeper BSD slice hierarchy (`disk7s1s1` before `disk7s1` before `disk7`)
    /// 4. Longer mount paths first, then deterministic lexical tie-break
    public static func matchingMounts(
        entries: [MountTableEntry],
        ownedBSDNames: Set<String>
    ) -> [DextControllerOwnedMount] {
        guard !ownedBSDNames.isEmpty else { return [] }
        var matched: [DextControllerOwnedMount] = []
        for entry in entries {
            if entry.isFSKit { continue }
            let normalizedOn = normalizeMountPath(entry.on)
            if isProtectedSystemMountPoint(normalizedOn) { continue }
            guard let extracted = extractBSDDeviceName(from: entry.from) else { continue }
            guard bsdName(extracted.bsdName, belongsToOwnedBSDNames: ownedBSDNames) else { continue }
            matched.append(
                DextControllerOwnedMount(
                    bsdName: extracted.bsdName,
                    mountFromName: entry.from,
                    mountPoint: normalizedOn,
                    isSnapshot: extracted.isSnapshot,
                    isFSKit: entry.isFSKit,
                    mountFlags: entry.mountFlags,
                    fsTypeName: entry.fsTypeName
                )
            )
        }
        // Compute an effective path depth for every mount so an APFS snapshot
        // mounted at a shallower path than its backing base volume (e.g.
        // `/Volumes/Snap` backing `/Volumes/Group/Disk`) is ALWAYS sorted
        // ahead of its base volume while keeping a strict weak ordering.
        var maxBaseDepthByBSD: [String: Int] = [:]
        for m in matched {
            let sliceDepth = bsdSliceCount(m.bsdName)
            let isSnap = m.isSnapshot || sliceDepth >= 2
            guard !isSnap else { continue }
            let depth = m.mountPoint.split(separator: "/").count
            if let existing = maxBaseDepthByBSD[m.bsdName] {
                if depth > existing { maxBaseDepthByBSD[m.bsdName] = depth }
            } else {
                maxBaseDepthByBSD[m.bsdName] = depth
            }
        }
        func effectiveDepth(for mount: DextControllerOwnedMount) -> Int {
            let ownDepth = mount.mountPoint.split(separator: "/").count
            let sliceDepth = bsdSliceCount(mount.bsdName)
            let isSnap = mount.isSnapshot || sliceDepth >= 2
            guard isSnap else { return ownDepth }
            var best = ownDepth
            if let exact = maxBaseDepthByBSD[mount.bsdName], exact > best {
                best = exact
            }
            for (baseBSD, baseDepth) in maxBaseDepthByBSD where baseDepth > best {
                if bsdName(mount.bsdName, belongsToOwnedBSDNames: [baseBSD]) {
                    best = baseDepth
                }
            }
            return best
        }

        matched.sort { lhs, rhs in
            let lhsDepth = effectiveDepth(for: lhs)
            let rhsDepth = effectiveDepth(for: rhs)
            if lhsDepth != rhsDepth {
                return lhsDepth > rhsDepth
            }
            let lhsSliceDepth = bsdSliceCount(lhs.bsdName)
            let rhsSliceDepth = bsdSliceCount(rhs.bsdName)
            let lhsIsSnapshotLayer = lhs.isSnapshot || lhsSliceDepth >= 2
            let rhsIsSnapshotLayer = rhs.isSnapshot || rhsSliceDepth >= 2
            if lhsIsSnapshotLayer != rhsIsSnapshotLayer {
                return lhsIsSnapshotLayer && !rhsIsSnapshotLayer
            }
            if lhsSliceDepth != rhsSliceDepth {
                return lhsSliceDepth > rhsSliceDepth
            }
            if lhs.mountPoint.utf8.count != rhs.mountPoint.utf8.count {
                return lhs.mountPoint.utf8.count > rhs.mountPoint.utf8.count
            }
            if lhs.mountPoint != rhs.mountPoint {
                return lhs.mountPoint < rhs.mountPoint
            }
            if lhs.bsdName != rhs.bsdName {
                return lhs.bsdName < rhs.bsdName
            }
            return lhs.mountFromName < rhs.mountFromName
        }
        return matched
    }

    /// Classifies a DiskArbitration `DADissenter` status code, handling both
    /// `kDAReturn*` codes (`err_local | err_sub(0x368) | ...`) and Mach
    /// `unix_err(errno)` codes (`err_kern | err_sub(3) | errno`, i.e. `0xC000 | errno`).
    public static func classifyDissenter(
        status: DAReturn,
        statusString: String?
    ) -> DextVolumeUnmountOutcome {
        if status == DAReturn(kDAReturnSuccess) {
            return .unmounted
        }
        let bits = UInt32(bitPattern: status)
        let system = (bits >> 26) & 0x3f
        let subsystem = (bits >> 14) & 0xfff
        let code = Int32(bits & 0x3fff)
        let unixErrno: Int32? = (system == 0 && subsystem == 3)
            ? code
            : ((status > 0 && status < 256) ? Int32(status) : nil)

        if status == DAReturn(kDAReturnBusy)
            || status == DAReturn(kDAReturnExclusiveAccess)
            || unixErrno == EBUSY {
            return .busy(detail: formatStatusDetail(status: status, unixErrno: unixErrno, statusString: statusString))
        }

        if status == DAReturn(kDAReturnNotMounted)
            || status == DAReturn(kDAReturnNotFound)
            || unixErrno == EINVAL
            || unixErrno == ENOENT {
            return .notMounted
        }

        return .failed(detail: formatStatusDetail(status: status, unixErrno: unixErrno, statusString: statusString))
    }

    public static func classifyPosixUnmountError(_ err: Int32) -> DextVolumeUnmountOutcome {
        if err == 0 {
            return .unmounted
        }
        if err == EBUSY {
            return .busy(detail: String(cString: strerror(err)))
        }
        if err == EINVAL || err == ENOENT {
            return .notMounted
        }
        return .failed(detail: "errno=\(err) (\(String(cString: strerror(err))))")
    }

    private static func formatStatusDetail(
        status: DAReturn,
        unixErrno: Int32?,
        statusString: String?
    ) -> String {
        let hex = String(format: "0x%08x", UInt32(bitPattern: status))
        let trimmed = statusString?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return "\(trimmed) (\(hex))"
        }
        if let unixErrno {
            return "\(String(cString: strerror(unixErrno))) (errno=\(unixErrno), \(hex))"
        }
        return "DAReturn \(hex)"
    }

    private static func readBoolProperty(_ entry: io_registry_entry_t, key: String) -> Bool? {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(),
              CFGetTypeID(raw) == CFBooleanGetTypeID() else {
            return nil
        }
        return CFBooleanGetValue((raw as! CFBoolean))
    }

    /// Enumerates every `IOMedia` BSD name in `kIOServicePlane` beneath `rootEntry`,
    /// reporting `valid == false` if IORegistry churn prevented a stable pass so
    /// safety-critical callers fail closed instead of assuming zero media exist.
    public static func ownedBSDNamesChecked(
        underRoot rootEntry: io_registry_entry_t,
        openLeafOnly: Bool = false
    ) -> (names: Set<String>, valid: Bool) {
        guard rootEntry != 0 else { return ([], true) }
        var names = Set<String>()
        func consider(_ entry: io_registry_entry_t) {
            guard IORegistryEntryInPlane(entry, kIOServicePlane) != 0 else { return }
            guard IOObjectConformsTo(entry, "IOMedia") != 0 else { return }
            if openLeafOnly {
                guard readBoolProperty(entry, key: "Leaf") == true,
                      readBoolProperty(entry, key: "Open") == true else {
                    return
                }
            }
            if let bsd = IORegistryEntryCreateCFProperty(
                entry, "BSD Name" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String,
               isValidDiskBSDName(bsd) {
                names.insert(bsd)
            }
        }
        consider(rootEntry)

        var childIterator: io_iterator_t = 0
        let ckr = IORegistryEntryCreateIterator(
            rootEntry,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &childIterator
        )
        guard ckr == KERN_SUCCESS, childIterator != 0 else { return (names, false) }
        defer { IOObjectRelease(childIterator) }

        var stabilized = false
        for resetAttempt in 0...maxIteratorResets {
            while true {
                let child = IOIteratorNext(childIterator)
                if child == 0 { break }
                defer { IOObjectRelease(child) }
                consider(child)
            }
            if IOIteratorIsValid(childIterator) != 0 {
                stabilized = true
                break
            }
            if resetAttempt < maxIteratorResets {
                IOIteratorReset(childIterator)
            }
        }
        return (names, stabilized)
    }

    public static func ownedBSDNames(underRoot rootEntry: io_registry_entry_t) -> Set<String> {
        ownedBSDNamesChecked(underRoot: rootEntry, openLeafOnly: false).names
    }

    /// Fail-safe version of `ownedBSDNames(serverBundleID:)` returning `valid == false`
    /// if IORegistry iterator churn prevents completing a consistent walk.
    public static func ownedBSDNamesChecked(
        serverBundleID: String = DextWireABI.dextBundleID,
        openLeafOnly: Bool = false
    ) -> (names: Set<String>, valid: Bool) {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOUserSCSIParallelInterfaceController"),
            &iterator
        )
        guard kr == KERN_SUCCESS else { return ([], false) }
        // XNU returns KERN_SUCCESS with iterator == 0 when zero services match
        // (e.g. no IOUserSCSIParallelInterfaceController dext is loaded).
        guard iterator != 0 else { return ([], true) }
        defer { IOObjectRelease(iterator) }

        var names = Set<String>()
        var allValid = true
        var outerStabilized = false
        for resetAttempt in 0...maxIteratorResets {
            var passValid = true
            while true {
                let controller = IOIteratorNext(iterator)
                if controller == 0 { break }
                defer { IOObjectRelease(controller) }

                guard let serverName = IORegistryEntryCreateCFProperty(
                    controller, "IOUserServerName" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String, serverName == serverBundleID else {
                    continue
                }
                let childResult = ownedBSDNamesChecked(underRoot: controller, openLeafOnly: openLeafOnly)
                names.formUnion(childResult.names)
                if !childResult.valid {
                    passValid = false
                }
            }
            if IOIteratorIsValid(iterator) != 0 {
                outerStabilized = true
                allValid = passValid
                break
            }
            if resetAttempt < maxIteratorResets {
                IOIteratorReset(iterator)
            }
        }
        return (names, outerStabilized && allValid)
    }

    /// Enumerates every `IOMedia` BSD name in `kIOServicePlane` beneath any
    /// `IOUserSCSIParallelInterfaceController` whose `IOUserServerName` equals
    /// `serverBundleID`. Includes hardware whole/slice `IOMedia` AND synthesized
    /// `AppleAPFSMedia` / `AppleAPFSVolume` / `AppleAPFSSnapshot` nodes.
    /// Does NOT contact `diskarbitrationd`.
    public static func ownedBSDNames(
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Set<String> {
        ownedBSDNamesChecked(serverBundleID: serverBundleID, openLeafOnly: false).names
    }

    /// Enumerates leaf `IOMedia` BSD names (`Leaf == true && Open == true`) beneath
    /// `serverBundleID`, detecting mounted filesystems AND volumes already in kernel
    /// `MNTK_UNMOUNT` drain (`dounmount()` -> `apfs_vfsop_unmount` -> `VNOP_CLOSE`)
    /// even when `getmntinfo_r_np` no longer lists them.
    public static func ownedOpenLeafBSDNamesChecked(
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> (names: Set<String>, valid: Bool) {
        ownedBSDNamesChecked(serverBundleID: serverBundleID, openLeafOnly: true)
    }

    /// Returns all currently mounted filesystems backed by `serverBundleID`,
    /// ordered safest-to-unmount first. Pure kernel `IORegistry` + `MNT_NOWAIT`
    /// read — never contacts `diskarbitrationd`.
    public static func mountedVolumes(
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> [DextControllerOwnedMount] {
        let owned = ownedBSDNames(serverBundleID: serverBundleID)
        guard !owned.isEmpty else { return [] }
        return matchingMounts(entries: MountTable.read(), ownedBSDNames: owned)
    }

    /// Bounded breadth-first ancestor search in `kIOServicePlane` using
    /// `IORegistryEntryGetParentIterator` (handling multi-parent IOKit/APFS DAGs
    /// and `IOIteratorIsValid` churn safely without leaking retained handles).
    public static func entryDescendsFrom(
        entry: io_registry_entry_t,
        maxVisitedNodes: Int = 128,
        matching predicate: (io_registry_entry_t) -> Bool
    ) -> Bool {
        guard entry != 0 else { return false }
        if predicate(entry) {
            return true
        }

        var visited = Set<UInt64>()
        var rootID: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(entry, &rootID) == KERN_SUCCESS {
            visited.insert(rootID)
        }

        var frontier: [io_registry_entry_t] = []
        IOObjectRetain(entry)
        frontier.append(entry)
        defer {
            for item in frontier {
                IOObjectRelease(item)
            }
        }

        var inspectedCount = 0
        while !frontier.isEmpty && inspectedCount < maxVisitedNodes {
            let current = frontier.removeFirst()
            defer { IOObjectRelease(current) }
            inspectedCount += 1

            var parentIterator: io_iterator_t = 0
            let kr = IORegistryEntryGetParentIterator(current, kIOServicePlane, &parentIterator)
            guard kr == KERN_SUCCESS, parentIterator != 0 else { continue }
            defer { IOObjectRelease(parentIterator) }

            for resetAttempt in 0...maxIteratorResets {
                while true {
                    let parent = IOIteratorNext(parentIterator)
                    if parent == 0 { break }
                    if predicate(parent) {
                        IOObjectRelease(parent)
                        return true
                    }
                    var parentID: UInt64 = 0
                    let hasID = IORegistryEntryGetRegistryEntryID(parent, &parentID) == KERN_SUCCESS
                    if hasID {
                        if !visited.insert(parentID).inserted {
                            IOObjectRelease(parent)
                            continue
                        }
                    }
                    if visited.count <= maxVisitedNodes {
                        frontier.append(parent) // transfers +1 retain into frontier
                    } else {
                        IOObjectRelease(parent)
                    }
                }
                if IOIteratorIsValid(parentIterator) != 0 || resetAttempt == maxIteratorResets {
                    break
                }
                IOIteratorReset(parentIterator)
            }
        }
        return false
    }

    /// Verifies in pure kernel `IORegistry` (`kIOServicePlane`) that `mediaEntry`
    /// descends from an `IOService` whose `IOUserServerName` equals `serverBundleID`.
    public static func belongsToController(
        mediaEntry: io_registry_entry_t,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Bool {
        entryDescendsFrom(entry: mediaEntry) { candidate in
            guard let property = IORegistryEntryCreateCFProperty(
                candidate, "IOUserServerName" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String else {
                return false
            }
            return property == serverBundleID
        }
    }

    /// Looks up the `IOMedia` service for `bsdName` in pure kernel `IORegistry`
    /// and returns a `+1` retained `io_service_t` iff it descends from `serverBundleID`.
    /// Caller must call `IOObjectRelease` on the returned handle.
    public static func copyOwnedIOMedia(
        bsdName: String,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> io_service_t? {
        guard isValidDiskBSDName(bsdName),
              let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
            return nil
        }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return nil }
        guard belongsToController(mediaEntry: media, serverBundleID: serverBundleID) else {
            IOObjectRelease(media)
            return nil
        }
        return media
    }

    /// Pure-kernel check returning true iff `bsdName` currently resolves to an
    /// `IOMedia` entry in `kIOServicePlane` descending from `serverBundleID`.
    public static func isBSDNameOwnedByController(
        _ bsdName: String,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Bool {
        guard let media = copyOwnedIOMedia(bsdName: bsdName, serverBundleID: serverBundleID) else {
            return false
        }
        IOObjectRelease(media)
        return true
    }

    /// Pure-kernel check returning true iff `bsdName` resolves to an owned `IOMedia`
    /// node in `kIOServicePlane` whose `"Open"` property is currently `true`.
    ///
    /// Crucial XNU invariant: during `dounmount()`, VFS sets `MNTK_UNMOUNT` (which
    /// hides the volume from `getmntinfo_r_np(..., MNT_NOWAIT)`) *before*
    /// `apfs_vfsop_unmount` finishes its purgatory cleaner + final `tx_flush`
    /// `SYNCHRONIZE CACHE` and *before* `VNOP_CLOSE` closes the volume `IOMedia`.
    /// Checking `"Open" == false` prevents stopping the SCSI pump mid-unmount.
    public static func isBSDMediaOpen(
        _ bsdName: String,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Bool {
        guard let media = copyOwnedIOMedia(bsdName: bsdName, serverBundleID: serverBundleID) else {
            return false
        }
        defer { IOObjectRelease(media) }
        guard let rawOpen = IORegistryEntryCreateCFProperty(
            media, "Open" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(),
              CFGetTypeID(rawOpen) == CFBooleanGetTypeID() else {
            return false
        }
        return CFBooleanGetValue((rawOpen as! CFBoolean))
    }

    /// Waits until the DriverKit SCSI controller has `inflight == 0` and no new
    /// kernel SCSI tasks (`parked`) arrive across a continuous `quietWindow`,
    /// ensuring post-`VNOP_CLOSE` container superblock flushes (`SYNCHRONIZE CACHE`)
    /// complete with `SAMStatus.good` before the userspace SCSI pump is stopped.
    public static func waitForControllerTaskQuiescence(
        statsProvider: @Sendable () async throws -> DextStats,
        quietWindow: Duration = .milliseconds(250),
        pollInterval: Duration = .milliseconds(25),
        timeout: Duration = .seconds(15)
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var quietSince: ContinuousClock.Instant?
        var quietParkedBaseline: UInt64?

        while !Task.isCancelled {
            guard let snap = try? await statsProvider() else {
                return true
            }
            if snap.inflight == 0 {
                if let since = quietSince, quietParkedBaseline == snap.parked {
                    if ContinuousClock.now >= since.advanced(by: quietWindow) {
                        return true
                    }
                } else {
                    quietSince = ContinuousClock.now
                    quietParkedBaseline = snap.parked
                }
            } else {
                quietSince = nil
                quietParkedBaseline = nil
            }

            if ContinuousClock.now >= deadline {
                return false
            }
            if (try? await Task.sleep(for: pollInterval)) == nil {
                return false
            }
        }
        return false
    }

    /// Verifies via `DADiskCopyIOMedia(disk)` + multi-parent `kIOServicePlane`
    /// search that `disk` descends from our `IOUserSCSIParallelInterfaceController`.
    public static func belongsToController(
        _ disk: DADisk,
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> Bool {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        return belongsToController(mediaEntry: media, serverBundleID: serverBundleID)
    }

    /// Checks whether our `IOUserSCSIParallelInterfaceController` currently has
    /// any dynamic SCSI target or `IOMedia` nodes attached in `kIOServicePlane`.
    public static func controllerTargetNodeState(
        serverBundleID: String = DextWireABI.dextBundleID
    ) -> (sawController: Bool, hasActiveTargetNodes: Bool) {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOUserSCSIParallelInterfaceController"),
            &iterator
        )
        guard kr == KERN_SUCCESS, iterator != 0 else {
            return (false, false)
        }
        defer { IOObjectRelease(iterator) }

        var sawController = false
        var hasActiveTargetNodes = false
        for outerReset in 0...maxIteratorResets {
            while true {
                let controller = IOIteratorNext(iterator)
                if controller == 0 { break }
                defer { IOObjectRelease(controller) }

                guard let serverName = IORegistryEntryCreateCFProperty(
                    controller, "IOUserServerName" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String, serverName == serverBundleID else {
                    continue
                }
                sawController = true

                var childIterator: io_iterator_t = 0
                let ckr = IORegistryEntryCreateIterator(
                    controller,
                    kIOServicePlane,
                    IOOptionBits(kIORegistryIterateRecursively),
                    &childIterator
                )
                guard ckr == KERN_SUCCESS, childIterator != 0 else { continue }
                defer { IOObjectRelease(childIterator) }

                var childValid = false
                for childReset in 0...maxIteratorResets {
                    while true {
                        let child = IOIteratorNext(childIterator)
                        if child == 0 { break }
                        defer { IOObjectRelease(child) }
                        guard IORegistryEntryInPlane(child, kIOServicePlane) != 0 else { continue }
                        if IOObjectConformsTo(child, "IOSCSIPeripheralDeviceType00") != 0
                            || IOObjectConformsTo(child, "IOSCSIParallelInterfaceDevice") != 0
                            || IOObjectConformsTo(child, "IOMedia") != 0 {
                            hasActiveTargetNodes = true
                            childValid = true
                            break
                        }
                    }
                    if hasActiveTargetNodes { break }
                    if IOIteratorIsValid(childIterator) != 0 {
                        childValid = true
                        break
                    }
                    if childReset < maxIteratorResets {
                        IOIteratorReset(childIterator)
                    }
                }
                if !childValid {
                    // Fail-safe during heavy kIOServicePlane teardown churn: treat
                    // unconfirmed child iteration as still active until stable.
                    hasActiveTargetNodes = true
                }
            }
            if hasActiveTargetNodes || IOIteratorIsValid(iterator) != 0 || outerReset == maxIteratorResets {
                break
            }
            IOIteratorReset(iterator)
        }
        return (sawController, hasActiveTargetNodes)
    }

    /// Waits for dynamic `Target 0` and its descendant media stack to finish
    /// tearing down in `kIOServicePlane` after `bridge.unpublish()`.
    public static func waitForControllerTargetAbsent(
        serverBundleID: String = DextWireABI.dextBundleID,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled {
            let state = controllerTargetNodeState(serverBundleID: serverBundleID)
            if state.sawController && !state.hasActiveTargetNodes {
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
}

/// Production `DextVolumeUnmounting` implementation:
/// - Runs ALL `DiskArbitration` (`DASessionCreate`, `DADiskCreate*`,
///   `DASessionSetDispatchQueue`, `DADiskUnmount`) and `Darwin.unmount` operations
///   exclusively on a dedicated GCD `DispatchQueue` strictly inside
///   `UnmountCompletionBox` timeout bounds — never blocking Swift's cooperative pool.
/// - Verifies controller ownership in pure kernel `IORegistry` before touching
///   `DiskArbitration` or `Darwin.unmount`.
/// - Handles APFS snapshot mounts (`<snap>@/dev/diskXsY`) via `Darwin.unmount`
///   first and escalates to `DADiskCreateFromVolumePath` + `DADiskUnmount` if
///   the snapshot was mounted by `root` (`EPERM`/`EACCES`).
/// - Falls back to direct kernel `Darwin.unmount` if `diskarbitrationd` is
///   wedged/unresponsive (`.timedOut` or session failure) while our SCSI pump is alive.
public struct DiskArbitrationVolumeUnmounter: DextVolumeUnmounting {
    enum DiskArbitrationTarget: Sendable, Equatable {
        case bsdName(String)
        case volumePath(String)
    }

    typealias DiskArbitrationBackend = @Sendable (
        _ target: DiskArbitrationTarget,
        _ serverBundleID: String,
        _ force: Bool,
        _ queue: DispatchQueue,
        _ box: UnmountCompletionBox
    ) -> Void

    private let serverBundleID: String
    private let inspectMounts: @Sendable () -> [DextControllerOwnedMount]
    private let verifyBSDOwnership: @Sendable (String) -> Bool
    private let isVolumeMediaOpen: @Sendable (String) -> Bool
    private let diskArbitrationBackend: DiskArbitrationBackend
    private let posixUnmount: @Sendable (String, Int32) -> Int32

    public init(serverBundleID: String = DextWireABI.dextBundleID) {
        self.init(
            serverBundleID: serverBundleID,
            inspectMounts: {
                DextControllerMountInspector.mountedVolumes(serverBundleID: serverBundleID)
            },
            verifyBSDOwnership: { bsd in
                DextControllerMountInspector.isBSDNameOwnedByController(bsd, serverBundleID: serverBundleID)
            },
            isVolumeMediaOpen: { bsd in
                DextControllerMountInspector.isBSDMediaOpen(bsd, serverBundleID: serverBundleID)
            },
            diskArbitrationBackend: Self.liveDiskArbitrationBackend,
            posixUnmount: { path, flags in
                Darwin.unmount(path, flags) == 0 ? 0 : errno
            }
        )
    }

    init(
        serverBundleID: String = DextWireABI.dextBundleID,
        inspectMounts: @escaping @Sendable () -> [DextControllerOwnedMount],
        verifyBSDOwnership: @escaping @Sendable (String) -> Bool,
        isVolumeMediaOpen: @escaping @Sendable (String) -> Bool = { _ in false },
        diskArbitrationBackend: @escaping DiskArbitrationBackend = Self.liveDiskArbitrationBackend,
        posixUnmount: @escaping @Sendable (String, Int32) -> Int32
    ) {
        self.serverBundleID = serverBundleID
        self.inspectMounts = inspectMounts
        self.verifyBSDOwnership = verifyBSDOwnership
        self.isVolumeMediaOpen = isVolumeMediaOpen
        self.diskArbitrationBackend = diskArbitrationBackend
        self.posixUnmount = posixUnmount
    }

    final class UnmountCompletionBox: @unchecked Sendable {
        private struct SessionBox: @unchecked Sendable {
            let session: DASession
        }

        private struct State: Sendable {
            var continuation: CheckedContinuation<DextVolumeUnmountOutcome, Never>?
            var sessionBox: SessionBox?
            var settledOutcome: DextVolumeUnmountOutcome?
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())
        private let queue: DispatchQueue

        init(queue: DispatchQueue) {
            self.queue = queue
        }

        var isSettled: Bool {
            lock.withLock { $0.settledOutcome != nil }
        }

        func install(_ continuation: CheckedContinuation<DextVolumeUnmountOutcome, Never>) {
            let immediate: (CheckedContinuation<DextVolumeUnmountOutcome, Never>, DextVolumeUnmountOutcome)? = lock.withLock { state in
                if let outcome = state.settledOutcome {
                    return (continuation, outcome)
                }
                state.continuation = continuation
                return nil
            }
            if let (cont, outcome) = immediate {
                cont.resume(returning: outcome)
            }
        }

        /// Associates a scheduled `DASession` on `queue`. Returns `false` if the
        /// box already timed out/settled before scheduling completed.
        func attachSession(_ session: DASession) -> Bool {
            let wrapped = SessionBox(session: session)
            return lock.withLock { state in
                guard state.settledOutcome == nil else { return false }
                state.sessionBox = wrapped
                return true
            }
        }

        private func takeSessionForTeardown() -> SessionBox? {
            lock.withLock { state in
                let existing = state.sessionBox
                state.sessionBox = nil
                return existing
            }
        }

        func complete(_ outcome: DextVolumeUnmountOutcome) {
            let (cont, hasSession): (CheckedContinuation<DextVolumeUnmountOutcome, Never>?, Bool) = lock.withLock { state in
                guard state.settledOutcome == nil else { return (nil, false) }
                state.settledOutcome = outcome
                let taken = state.continuation
                state.continuation = nil
                return (taken, state.sessionBox != nil)
            }
            if hasSession {
                queue.async { [self] in
                    if let wrapped = self.takeSessionForTeardown() {
                        DASessionSetDispatchQueue(wrapped.session, nil)
                    }
                }
            }
            cont?.resume(returning: outcome)
        }
    }

    private static let liveDiskArbitrationBackend: DiskArbitrationBackend = { target, serverBundleID, force, queue, box in
        guard !box.isSettled else { return }
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            box.complete(.failed(detail: "Cannot create DiskArbitration session"))
            return
        }
        guard !box.isSettled else { return }

        let disk: DADisk
        switch target {
        case .bsdName(let bsdName):
            if let media = DextControllerMountInspector.copyOwnedIOMedia(
                bsdName: bsdName,
                serverBundleID: serverBundleID
            ) {
                defer { IOObjectRelease(media) }
                guard let created = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, media)
                    ?? DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else {
                    box.complete(.failed(detail: "Cannot create DADisk for \(bsdName)"))
                    return
                }
                disk = created
            } else {
                let recheck = DextControllerMountInspector.mountedVolumes(serverBundleID: serverBundleID)
                if !recheck.contains(where: { $0.bsdName == bsdName }) {
                    box.complete(.notMounted)
                } else {
                    box.complete(.failed(detail: "Refusing to unmount \(bsdName): disk does not descend from \(serverBundleID)"))
                }
                return
            }

        case .volumePath(let mountPoint):
            let url = URL(fileURLWithPath: mountPoint, isDirectory: true) as CFURL
            guard let created = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url) else {
                box.complete(.failed(detail: "Cannot create DADisk for volume path \(mountPoint)"))
                return
            }
            // If DiskArbitration exposes an IOMedia for this snapshot/volume, verify
            // ancestry directly; otherwise rely on the caller's pure-kernel mount
            // table + backing-BSD ownership verification.
            let media = DADiskCopyIOMedia(created)
            if media != 0 {
                let owned = DextControllerMountInspector.belongsToController(
                    mediaEntry: media,
                    serverBundleID: serverBundleID
                )
                IOObjectRelease(media)
                if !owned {
                    box.complete(.failed(detail: "Refusing to unmount \(mountPoint): volume disk does not descend from \(serverBundleID)"))
                    return
                }
            }
            disk = created
        }

        DASessionSetDispatchQueue(session, queue)
        guard box.attachSession(session) else {
            DASessionSetDispatchQueue(session, nil)
            return
        }

        let options = DADiskUnmountOptions(
            force ? kDADiskUnmountOptionForce : kDADiskUnmountOptionDefault
        )
        // +1 retain balanced inside the DiskArbitration C callback; if
        // `diskarbitrationd` is wedged and never invokes the callback, `box`
        // settles via `timeoutTask` without risking use-after-free.
        let rawContext = Unmanaged.passRetained(box).toOpaque()
        DADiskUnmount(
            disk,
            options,
            { _, dissenter, context in
                guard let context else { return }
                let completionBox = Unmanaged<UnmountCompletionBox>
                    .fromOpaque(context)
                    .takeRetainedValue()
                if let dissenter {
                    let status = DADissenterGetStatus(dissenter)
                    let statusString = DADissenterGetStatusString(dissenter) as String?
                    completionBox.complete(
                        DextControllerMountInspector.classifyDissenter(
                            status: status,
                            statusString: statusString
                        )
                    )
                } else {
                    completionBox.complete(.unmounted)
                }
            },
            rawContext
        )
    }

    public func unmount(
        _ mount: DextControllerOwnedMount,
        force: Bool,
        timeout: Duration
    ) async -> DextVolumeUnmountOutcome {
        let normalizedPoint = DextControllerMountInspector.normalizeMountPath(mount.mountPoint)
        guard !DextControllerMountInspector.isProtectedSystemMountPoint(normalizedPoint) else {
            return .failed(detail: "Refusing to unmount protected system mount point \(mount.mountPoint)")
        }

        // Pure-kernel mount-table + IORegistry ancestry check before touching
        // DiskArbitration or VFS unmount.
        let currentlyMounted = inspectMounts()
        guard currentlyMounted.contains(where: {
            DextControllerMountInspector.normalizeMountPath($0.mountPoint) == normalizedPoint
                && $0.mountFromName == mount.mountFromName
        }) else {
            return .notMounted
        }

        guard verifyBSDOwnership(mount.bsdName) else {
            let recheck = inspectMounts()
            if !recheck.contains(where: {
                DextControllerMountInspector.normalizeMountPath($0.mountPoint) == normalizedPoint
            }) {
                return .notMounted
            }
            return .failed(detail: "Refusing to unmount \(mount.bsdName): disk does not descend from \(serverBundleID)")
        }

        let overallDeadline = ContinuousClock.now.advanced(by: timeout)

        if mount.isSnapshot {
            return await unmountSnapshot(
                mount: mount,
                normalizedPoint: normalizedPoint,
                force: force,
                overallDeadline: overallDeadline
            )
        }

        // Reserve up to 25% of the timeout budget for a direct kernel VFS
        // `Darwin.unmount` fallback in case `diskarbitrationd` is wedged on an
        // unrelated volume while our DextBridge SCSI pump is still healthy.
        let totalNanos = max(1_000_000, Self.durationNanoseconds(timeout))
        let daNanos = totalNanos >= 80_000_000 ? (totalNanos * 3) / 4 : totalNanos
        let daOutcome = await runDiskArbitrationOnQueue(
            target: .bsdName(mount.bsdName),
            force: force,
            timeout: .nanoseconds(daNanos)
        )

        switch daOutcome {
        case .unmounted, .notMounted, .busy:
            return daOutcome

        case .timedOut, .failed:
            let stillMounted = inspectMounts().contains(where: {
                DextControllerMountInspector.normalizeMountPath($0.mountPoint) == normalizedPoint
                    && $0.mountFromName == mount.mountFromName
            })
            if !stillMounted {
                // XNU `dounmount()` sets `MNTK_UNMOUNT` (hiding the mount from
                // `getmntinfo_r_np`) BEFORE `apfs_vfsop_unmount` finishes its
                // purgatory cleaner + final `tx_flush` `SYNCHRONIZE CACHE` and
                // BEFORE `VNOP_CLOSE` closes the volume `IOMedia`. Never declare
                // `.unmounted` while the volume `IOMedia` still reports `Open == true`.
                if !isVolumeMediaOpen(mount.bsdName) {
                    return .unmounted
                }
                while ContinuousClock.now < overallDeadline && !Task.isCancelled {
                    if (try? await Task.sleep(for: .milliseconds(50))) == nil {
                        break
                    }
                    if !isVolumeMediaOpen(mount.bsdName) {
                        return .unmounted
                    }
                }
                return isVolumeMediaOpen(mount.bsdName) ? .timedOut : .unmounted
            }
            let remaining = ContinuousClock.now.duration(to: overallDeadline)
            guard remaining > .milliseconds(5), verifyBSDOwnership(mount.bsdName) else {
                return daOutcome
            }
            let fallbackOutcome = await runPosixUnmountOnQueue(
                mountPoint: normalizedPoint,
                force: force,
                timeout: remaining
            )
            switch fallbackOutcome {
            case .unmounted, .notMounted, .busy:
                return fallbackOutcome
            case .failed, .timedOut:
                return daOutcome
            }
        }
    }

    private func unmountSnapshot(
        mount: DextControllerOwnedMount,
        normalizedPoint: String,
        force: Bool,
        overallDeadline: ContinuousClock.Instant
    ) async -> DextVolumeUnmountOutcome {
        let initialBudget = max(.milliseconds(1), ContinuousClock.now.duration(to: overallDeadline))
        let totalNanos = max(1_000_000, Self.durationNanoseconds(initialBudget))
        let posixBudget: Duration = .nanoseconds(totalNanos >= 80_000_000 ? totalNanos / 2 : totalNanos)

        let posixResult = await runRawPosixUnmountOnQueue(
            mountPoint: normalizedPoint,
            force: force,
            timeout: posixBudget
        )
        switch posixResult {
        case .errno(0):
            return .unmounted
        case .errno(let err) where err == EINVAL || err == ENOENT:
            return .notMounted
        case .errno(let err) where err == EBUSY:
            return DextControllerMountInspector.classifyPosixUnmountError(err)
        case .errno(let err) where err == EPERM || err == EACCES:
            // Snapshot mounted by root (e.g. Time Machine / backupd) while
            // `xvolctl` runs as console user: delegate by exact volume path to
            // `diskarbitrationd` (NEVER by `mount.bsdName`, which is the base volume).
            let remaining = ContinuousClock.now.duration(to: overallDeadline)
            guard remaining > .milliseconds(5), verifyBSDOwnership(mount.bsdName) else {
                return DextControllerMountInspector.classifyPosixUnmountError(err)
            }
            return await runDiskArbitrationOnQueue(
                target: .volumePath(normalizedPoint),
                force: force,
                timeout: remaining
            )
        case .errno(let err):
            return DextControllerMountInspector.classifyPosixUnmountError(err)
        case .timedOut:
            return .timedOut
        }
    }

    private func runDiskArbitrationOnQueue(
        target: DiskArbitrationTarget,
        force: Bool,
        timeout: Duration
    ) async -> DextVolumeUnmountOutcome {
        let queue = DispatchQueue(
            label: "io.wangan.xvolume.dext-da-unmount",
            qos: .userInitiated
        )
        let box = UnmountCompletionBox(queue: queue)
        let timeoutTask = Task {
            if (try? await Task.sleep(for: timeout)) != nil {
                box.complete(.timedOut)
            }
        }
        defer { timeoutTask.cancel() }

        let serverBundleID = self.serverBundleID
        let backend = self.diskArbitrationBackend
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                queue.async {
                    backend(target, serverBundleID, force, queue, box)
                }
            }
        } onCancel: {
            box.complete(.timedOut)
        }
    }

    private enum RawPosixOutcome: Sendable {
        case errno(Int32)
        case timedOut
    }

    private func runRawPosixUnmountOnQueue(
        mountPoint: String,
        force: Bool,
        timeout: Duration
    ) async -> RawPosixOutcome {
        final class PosixBox: @unchecked Sendable {
            private struct State {
                var continuation: CheckedContinuation<RawPosixOutcome, Never>?
                var settledOutcome: RawPosixOutcome?
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func install(_ cont: CheckedContinuation<RawPosixOutcome, Never>) {
                let immediate: (CheckedContinuation<RawPosixOutcome, Never>, RawPosixOutcome)? = lock.withLock { state in
                    if let outcome = state.settledOutcome { return (cont, outcome) }
                    state.continuation = cont
                    return nil
                }
                if let (c, outcome) = immediate {
                    c.resume(returning: outcome)
                }
            }

            func complete(_ value: RawPosixOutcome) {
                let cont: CheckedContinuation<RawPosixOutcome, Never>? = lock.withLock { state in
                    guard state.settledOutcome == nil else { return nil }
                    state.settledOutcome = value
                    let taken = state.continuation
                    state.continuation = nil
                    return taken
                }
                cont?.resume(returning: value)
            }
        }

        let queue = DispatchQueue(label: "io.wangan.xvolume.dext-posix-unmount", qos: .userInitiated)
        let box = PosixBox()
        let timeoutTask = Task {
            if (try? await Task.sleep(for: timeout)) != nil {
                box.complete(.timedOut)
            }
        }
        defer { timeoutTask.cancel() }

        let posixUnmount = self.posixUnmount
        let flags: Int32 = force ? MNT_FORCE : 0
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                queue.async {
                    let err = posixUnmount(mountPoint, flags)
                    box.complete(.errno(err))
                }
            }
        } onCancel: {
            box.complete(.timedOut)
        }
    }

    private func runPosixUnmountOnQueue(
        mountPoint: String,
        force: Bool,
        timeout: Duration
    ) async -> DextVolumeUnmountOutcome {
        switch await runRawPosixUnmountOnQueue(mountPoint: mountPoint, force: force, timeout: timeout) {
        case .errno(let err):
            return DextControllerMountInspector.classifyPosixUnmountError(err)
        case .timedOut:
            return .timedOut
        }
    }

    private static func durationNanoseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        let secNanos = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if secNanos.overflow {
            return seconds > 0 ? Int64.max : 1_000_000
        }
        let subNanos = attoseconds / 1_000_000_000
        let total = secNanos.partialValue.addingReportingOverflow(subNanos)
        if total.overflow {
            return Int64.max
        }
        return max(1_000_000, total.partialValue)
    }
}

/// Signal kind driving `DextPreDetachUnmountCoordinator`.
public enum DextShutdownSignal: Sendable, Equatable {
    /// Interactive `Ctrl-C`: attempts polite non-forced unmount first; if a
    /// volume remains busy (and `forceUnmountOnExit == false`), keeps the SCSI
    /// pump and LUN alive and awaits a second signal before forcing unmount.
    case sigint
    /// Process termination (`SIGTERM`): attempts polite non-forced unmount first,
    /// then automatically escalates to forced unmount while the SCSI pump is
    /// still active.
    case sigterm
    /// Controlling terminal hangup (`SIGHUP`, e.g. closing Terminal tab/window
    /// or SSH disconnect): escalates automatically like `SIGTERM` because no
    /// interactive terminal remains to confirm a second `Ctrl-C`.
    case sighup
}

/// Final disposition when `DextPreDetachUnmountCoordinator.waitUntilFinished()` returns.
public enum DextPreDetachShutdownResult: Sendable, Equatable {
    case detachedCleanly(unmountedCount: Int, usedForce: Bool)
    case pumpExitedUnexpectedly(remainingMounts: [DextControllerOwnedMount])
}

/// Intermediate step disposition returned by `handleSignalAndSettle(_:)` so
/// callers and deterministic offline tests can observe busy-hold vs completion.
public enum DextShutdownStepOutcome: Sendable, Equatable {
    case detached(DextPreDetachShutdownResult)
    case awaitingForceConfirmation(busyMounts: [DextControllerOwnedMount], reason: String)
}

/// Coordinates safe volume unmounting prior to stopping the userspace `DextBridge`
/// SCSI pump and calling `bridge.unpublish()`.
public actor DextPreDetachUnmountCoordinator {
    private enum Phase {
        case attached
        case unmounting
        case awaitingForceConfirmation
        case detaching
        case completed(DextPreDetachShutdownResult)
    }

    private let forceUnmountOnExit: Bool
    private let politeRetryWindow: Duration
    private let politeRetryInterval: Duration
    private let perMountTimeout: Duration
    private let mountTableSettleWindow: Duration
    private let inspectMounts: @Sendable () -> [DextControllerOwnedMount]
    private let isVolumeMediaOpen: @Sendable (String) -> Bool
    private let inspectOpenLeafBSDNames: @Sendable () -> (names: Set<String>, valid: Bool)
    private let unmounter: any DextVolumeUnmounting
    private let setMountDissent: (@Sendable (_ armed: Bool) async -> Void)?
    private let prepareForShutdown: (@Sendable () async -> Void)?
    private let quiesceBeforePumpStop: (@Sendable () async -> Void)?
    private let stopPumpAndDrain: @Sendable () async -> Void
    private let flushAfterPumpDrain: (@Sendable () async -> Void)?
    private let unpublishTarget: @Sendable () async -> Void
    private let log: @Sendable (String) -> Void

    private var phase: Phase = .attached
    private var signalSequence: UInt64 = 0
    private var allowForceInCurrentCycle = false
    private var resumedFromBusyHold = false
    private var escalationRequestedDuringCycle = false
    private var didRunPrepareHook = false
    private var mountDissentDesired = false
    private var mountDissentApplied = false
    private var mountDissentTask: Task<Void, Never>?
    private var stoppingPumpIntentionally = false
    private var didObserveAnyMount = false
    private var observedBaseMountsByBSD: [String: DextControllerOwnedMount] = [:]
    private var cumulativeUnmountedCount = 0
    private var cumulativeUsedForce = false
    private var workerTask: Task<Void, Never>?
    private var stepWaiters: [CheckedContinuation<DextShutdownStepOutcome, Never>] = []
    private var finishWaiters: [CheckedContinuation<DextPreDetachShutdownResult, Never>] = []

    public init(
        forceUnmountOnExit: Bool = false,
        politeRetryWindow: Duration = .seconds(6),
        politeRetryInterval: Duration = .milliseconds(200),
        perMountTimeout: Duration = .seconds(90),
        mountTableSettleWindow: Duration = .milliseconds(500),
        inspectMounts: @escaping @Sendable () -> [DextControllerOwnedMount] = {
            DextControllerMountInspector.mountedVolumes()
        },
        isVolumeMediaOpen: @escaping @Sendable (String) -> Bool = {
            DextControllerMountInspector.isBSDMediaOpen($0)
        },
        inspectOpenLeafBSDNames: @escaping @Sendable () -> (names: Set<String>, valid: Bool) = {
            DextControllerMountInspector.ownedOpenLeafBSDNamesChecked()
        },
        unmounter: any DextVolumeUnmounting = DiskArbitrationVolumeUnmounter(),
        setMountDissent: (@Sendable (_ armed: Bool) async -> Void)? = nil,
        prepareForShutdown: (@Sendable () async -> Void)? = nil,
        quiesceBeforePumpStop: (@Sendable () async -> Void)? = nil,
        stopPumpAndDrain: @escaping @Sendable () async -> Void,
        flushAfterPumpDrain: (@Sendable () async -> Void)? = nil,
        unpublishTarget: @escaping @Sendable () async -> Void,
        log: @escaping @Sendable (String) -> Void = { message in
            print(message)
            fflush(stdout)
        }
    ) {
        self.forceUnmountOnExit = forceUnmountOnExit
        self.politeRetryWindow = politeRetryWindow
        self.politeRetryInterval = politeRetryInterval
        self.perMountTimeout = perMountTimeout
        self.mountTableSettleWindow = mountTableSettleWindow
        self.inspectMounts = inspectMounts
        self.isVolumeMediaOpen = isVolumeMediaOpen
        self.inspectOpenLeafBSDNames = inspectOpenLeafBSDNames
        self.unmounter = unmounter
        self.setMountDissent = setMountDissent
        self.prepareForShutdown = prepareForShutdown
        self.quiesceBeforePumpStop = quiesceBeforePumpStop
        self.stopPumpAndDrain = stopPumpAndDrain
        self.flushAfterPumpDrain = flushAfterPumpDrain
        self.unpublishTarget = unpublishTarget
        self.log = log
    }

    /// Strictly serializes mount-dissent transitions across actor suspension
    /// points so concurrent `setMountDissent` calls never overlap and DiskArbitration
    /// always converges to the latest desired state.
    internal func updateMountDissent(_ desired: Bool) async {
        mountDissentDesired = desired
        if let existing = mountDissentTask {
            await existing.value
            return
        }
        let task = Task<Void, Never> {
            await self.drainMountDissentTransitions()
        }
        mountDissentTask = task
        await task.value
    }

    private func drainMountDissentTransitions() async {
        defer { mountDissentTask = nil }
        while mountDissentApplied != mountDissentDesired {
            let target = mountDissentDesired
            if let hook = setMountDissent {
                await hook(target)
            }
            mountDissentApplied = target
        }
    }

    /// Triggers shutdown handling for `signal` without blocking the signal handler.
    public func handleSignal(_ signal: DextShutdownSignal) {
        triggerSignalLocked(signal)
    }

    /// Triggers `signal` and awaits until either detach finishes or the
    /// coordinator pauses in `.awaitingForceConfirmation` holding the SCSI pump
    /// alive because a mounted volume is busy.
    public func handleSignalAndSettle(_ signal: DextShutdownSignal) async -> DextShutdownStepOutcome {
        if case .completed(let result) = phase {
            return .detached(result)
        }
        return await withCheckedContinuation { continuation in
            stepWaiters.append(continuation)
            triggerSignalLocked(signal)
        }
    }

    /// Programmatic detach entry point used by `DriverKitSessionManager` (GUI/XPC).
    /// Unlike interactive `SIGINT` (where a second signal escalates to force),
    /// `force: false` NEVER escalates to forced unmount even on repeated polite
    /// detach requests; only an explicit `force: true` escalates.
    public func requestDetachAndSettle(force: Bool) async -> DextShutdownStepOutcome {
        if case .completed(let result) = phase {
            return .detached(result)
        }
        return await withCheckedContinuation { continuation in
            stepWaiters.append(continuation)
            triggerExplicitDetachLocked(force: force)
        }
    }

    private func triggerExplicitDetachLocked(force: Bool) {
        signalSequence &+= 1
        switch phase {
        case .attached:
            phase = .unmounting
            allowForceInCurrentCycle = force || forceUnmountOnExit
            resumedFromBusyHold = false
            escalationRequestedDuringCycle = false
            workerTask = Task { await self.runUnmountCycle() }

        case .awaitingForceConfirmation:
            phase = .unmounting
            allowForceInCurrentCycle = force || forceUnmountOnExit
            resumedFromBusyHold = force
            escalationRequestedDuringCycle = false
            workerTask = Task { await self.runUnmountCycle() }

        case .unmounting:
            if force && (!allowForceInCurrentCycle || !escalationRequestedDuringCycle) {
                allowForceInCurrentCycle = true
                escalationRequestedDuringCycle = true
                log("  Force detach requested during unmount; will escalate if volume remains busy.")
            }

        case .detaching, .completed:
            break
        }
    }

    /// Waits until safe detach finishes (or an unexpected external pump exit occurs).
    public func waitUntilFinished() async -> DextPreDetachShutdownResult {
        if case .completed(let result) = phase {
            return result
        }
        return await withCheckedContinuation { continuation in
            finishWaiters.append(continuation)
        }
    }

    /// Notifies the coordinator that the underlying `DextBridge` pump task
    /// returned without `stopPumpAndDrain` having stopped it.
    public func notifyPumpStoppedExternally() async {
        guard !stoppingPumpIntentionally else { return }
        if case .completed = phase { return }

        workerTask?.cancel()
        workerTask = nil

        await updateMountDissent(false)
        let state = activeMountsIncludingKernelUnmounting()
        let remaining = state.visibleMounts + state.kernelUnmountingMounts
        if remaining.isEmpty {
            stoppingPumpIntentionally = true
            phase = .detaching
            if let flushAfterPumpDrain {
                await flushAfterPumpDrain()
            }
            await unpublishTarget()
            completeShutdown(.pumpExitedUnexpectedly(remainingMounts: []))
        } else {
            let summary = remaining.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
            log("  WARNING: SCSI pump exited unexpectedly while volume(s) remain mounted (\(summary)); skipping voluntary unpublish.")
            completeShutdown(.pumpExitedUnexpectedly(remainingMounts: remaining))
        }
    }

    private func triggerSignalLocked(_ signal: DextShutdownSignal) {
        signalSequence &+= 1
        let nonInteractiveSignal = (signal == .sigterm || signal == .sighup)
        switch phase {
        case .attached:
            let allowForce = nonInteractiveSignal || forceUnmountOnExit
            phase = .unmounting
            allowForceInCurrentCycle = allowForce
            resumedFromBusyHold = false
            escalationRequestedDuringCycle = false
            workerTask = Task { await self.runUnmountCycle() }

        case .awaitingForceConfirmation:
            // A second Ctrl-C (or SIGTERM/SIGHUP) after a busy hold retries
            // safe non-forced unmount first across a brief confirmation window
            // (absorbing transient fds if the user just closed open files), and
            // then escalates promptly to forced unmount while the pump stays live.
            phase = .unmounting
            allowForceInCurrentCycle = true
            resumedFromBusyHold = true
            escalationRequestedDuringCycle = false
            workerTask = Task { await self.runUnmountCycle() }

        case .unmounting:
            // A subsequent signal arriving during the polite retry window promotes
            // the active cycle so it escalates to forced unmount immediately
            // after the in-flight non-forced check finishes.
            if !allowForceInCurrentCycle || !escalationRequestedDuringCycle {
                allowForceInCurrentCycle = true
                escalationRequestedDuringCycle = true
                log("  Second signal received during unmount; will escalate to forced unmount if volume remains busy.")
            }

        case .detaching, .completed:
            break
        }
    }

    private func runUnmountCycle() async {
        if !didRunPrepareHook {
            didRunPrepareHook = true
            if let prepareForShutdown {
                await prepareForShutdown()
            }
        }
        guard case .unmounting = phase, !Task.isCancelled else { return }

        cycleLoop: while !Task.isCancelled {
            let cycleStartSignalSeq = signalSequence
            let initialState = activeMountsIncludingKernelUnmounting()
            if initialState.visibleMounts.isEmpty && initialState.kernelUnmountingMounts.isEmpty {
                break cycleLoop
            }

            // Prevent DiskArbitration from re-automounting slices while we unmount
            // and keep dissent armed through `unpublishTarget()` (disarming only if
            // we pause in `.awaitingForceConfirmation` or after `unpublishTarget()`).
            await updateMountDissent(true)
            guard case .unmounting = phase, !Task.isCancelled else { return }

            if initialState.visibleMounts.isEmpty {
                let lingering = await waitForKernelUnmountingMediaClose(maxWait: perMountTimeout)
                if lingering.isEmpty {
                    log("  All controller-owned volumes safely unmounted.")
                    break cycleLoop
                }
                let checkNow = activeMountsIncludingKernelUnmounting()
                if !checkNow.visibleMounts.isEmpty {
                    continue cycleLoop
                }
                await updateMountDissent(false)
                let drainingSummary = lingering.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                let reason = "kernel VFS unmount (IOMedia Open=true) still draining I/O"
                log("  Cannot safely detach yet: \(drainingSummary); \(reason).")
                log("  Keeping SCSI pump and LUN active until kernel VFS closes volume media. Press Ctrl-C again to continue waiting.")
                pauseAwaitingForceConfirmation(busyMounts: lingering, reason: reason)
                return
            }

            var mounts = initialState.visibleMounts

            let mountSummary = mounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
            log("  Unmounting \(mounts.count) mounted volume(s) before detaching: \(mountSummary)")

            let effectivePoliteWindow: Duration = resumedFromBusyHold
                ? min(politeRetryWindow, .milliseconds(500))
                : politeRetryWindow
            let politeDeadline = ContinuousClock.now.advanced(by: effectivePoliteWindow)
            var lastFailureReason = "volume busy"

            politeLoop: while !mounts.isEmpty && !Task.isCancelled {
                var sawOnlyBusyOrGone = true
                for mount in mounts {
                    if Task.isCancelled { return }
                    let outcome = await unmounter.unmount(
                        mount,
                        force: false,
                        timeout: perMountTimeout
                    )
                    switch outcome {
                    case .unmounted:
                        cumulativeUnmountedCount += 1
                    case .notMounted:
                        break
                    case .busy(let detail):
                        lastFailureReason = "\(mount.mountPoint): \(detail)"
                    case .failed(let detail):
                        sawOnlyBusyOrGone = false
                        lastFailureReason = "\(mount.mountPoint): \(detail)"
                    case .timedOut:
                        sawOnlyBusyOrGone = false
                        lastFailureReason = "\(mount.mountPoint): DiskArbitration unmount timed out"
                    }
                }

                mounts = await waitForMountTableClear(initial: inspectMounts(), maxWait: .milliseconds(150))
                if mounts.isEmpty {
                    break politeLoop
                }

                // If a follow-up signal arrived mid-window or a non-busy error/timeout
                // occurred, exit the polite backoff loop immediately.
                if escalationRequestedDuringCycle || !sawOnlyBusyOrGone {
                    break politeLoop
                }
                if ContinuousClock.now >= politeDeadline {
                    break politeLoop
                }
                if !(await sleepInterruptibly(for: politeRetryInterval)) {
                    break politeLoop
                }
                mounts = activeMountsIncludingKernelUnmounting().visibleMounts
            }

            // Re-evaluate if mounts remain after non-forced attempt(s), including
            // volumes hidden from `getmntinfo_r_np` by XNU `MNTK_UNMOUNT` whose
            // `IOMedia` still reports `Open == true`.
            let postPolite = activeMountsIncludingKernelUnmounting()
            mounts = postPolite.visibleMounts
            if mounts.isEmpty {
                if !postPolite.kernelUnmountingMounts.isEmpty {
                    let lingering = await waitForKernelUnmountingMediaClose(maxWait: perMountTimeout)
                    if lingering.isEmpty {
                        log("  All controller-owned volumes safely unmounted.")
                        break cycleLoop
                    }
                    let recheck = activeMountsIncludingKernelUnmounting()
                    if !recheck.visibleMounts.isEmpty {
                        mounts = recheck.visibleMounts
                    } else {
                        await updateMountDissent(false)
                        let drainingSummary = lingering.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                        let reason = "kernel VFS unmount (IOMedia Open=true) still draining I/O"
                        log("  Cannot safely detach yet: \(drainingSummary); \(reason).")
                        log("  Keeping SCSI pump and LUN active until kernel VFS closes volume media. Press Ctrl-C again to continue waiting.")
                        pauseAwaitingForceConfirmation(busyMounts: lingering, reason: reason)
                        return
                    }
                } else {
                    log("  All controller-owned volumes safely unmounted.")
                    break cycleLoop
                }
            }

            if allowForceInCurrentCycle || escalationRequestedDuringCycle {
                let forceAttemptSignalSeq = signalSequence
                let busySummary = mounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                log("  Volume(s) still mounted (\(busySummary)); escalating to forced unmount while SCSI I/O pump remains active...")
                for mount in mounts {
                    if Task.isCancelled { return }
                    let outcome = await unmounter.unmount(
                        mount,
                        force: true,
                        timeout: perMountTimeout
                    )
                    switch outcome {
                    case .unmounted:
                        cumulativeUnmountedCount += 1
                        cumulativeUsedForce = true
                    case .notMounted:
                        break
                    case .busy(let detail):
                        lastFailureReason = "\(mount.mountPoint): \(detail)"
                    case .failed(let detail):
                        lastFailureReason = "\(mount.mountPoint): \(detail)"
                    case .timedOut:
                        lastFailureReason = "\(mount.mountPoint): forced DiskArbitration unmount timed out"
                    }
                }

                mounts = await waitForMountTableClear(
                    initial: inspectMounts(),
                    maxWait: mountTableSettleWindow
                )
                if mounts.isEmpty {
                    let postForce = activeMountsIncludingKernelUnmounting()
                    if !postForce.kernelUnmountingMounts.isEmpty {
                        let lingering = await waitForKernelUnmountingMediaClose(maxWait: perMountTimeout)
                        if lingering.isEmpty {
                            log("  All controller-owned volumes safely unmounted.")
                            break cycleLoop
                        }
                        mounts = lingering
                        lastFailureReason = "kernel VFS unmount (IOMedia Open=true) still draining I/O"
                    } else {
                        log("  All controller-owned volumes safely unmounted.")
                        break cycleLoop
                    }
                }

                // If another signal arrived while waiting for the mount table to
                // settle after forced unmount, retry immediately instead of dropping it.
                if signalSequence != forceAttemptSignalSeq {
                    resumedFromBusyHold = true
                    escalationRequestedDuringCycle = false
                    continue cycleLoop
                }

                await updateMountDissent(false)
                let stuckSummary = mounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                log("  Cannot safely detach: volume(s) remain mounted even after forced unmount (\(stuckSummary); \(lastFailureReason)).")
                log("  Keeping SCSI pump and LUN active to prevent a kernel/diskarbitrationd mount wedge. Unmount manually or press Ctrl-C to retry.")
                pauseAwaitingForceConfirmation(busyMounts: mounts, reason: lastFailureReason)
                return
            } else {
                // If a second signal arrived just after `politeLoop` exited, loop
                // immediately so `allowForceInCurrentCycle` takes effect.
                if signalSequence != cycleStartSignalSeq {
                    continue cycleLoop
                }
                await updateMountDissent(false)
                let busySummary = mounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                log("  Cannot safely detach yet: volume(s) still mounted (\(busySummary); \(lastFailureReason)).")
                log("  Keeping SCSI pump active. Close open files and press Ctrl-C again for a clean unmount, or press Ctrl-C again while busy (or send SIGTERM) to force-unmount safely.")
                pauseAwaitingForceConfirmation(busyMounts: mounts, reason: lastFailureReason)
                return
            }
        }

        guard !Task.isCancelled else { return }
        if didObserveAnyMount || cumulativeUnmountedCount > 0 {
            if let quiesceBeforePumpStop {
                await quiesceBeforePumpStop()
            }
        }
        guard !Task.isCancelled else { return }
        stoppingPumpIntentionally = true
        phase = .detaching
        await stopPumpAndDrain()
        if let flushAfterPumpDrain {
            await flushAfterPumpDrain()
        }
        await unpublishTarget()
        completeShutdown(
            .detachedCleanly(
                unmountedCount: cumulativeUnmountedCount,
                usedForce: cumulativeUsedForce
            )
        )
    }

    private func activeMountsIncludingKernelUnmounting() -> (
        visibleMounts: [DextControllerOwnedMount],
        kernelUnmountingMounts: [DextControllerOwnedMount]
    ) {
        let visible = inspectMounts()
        if !visible.isEmpty {
            didObserveAnyMount = true
        }
        var visibleBaseBSDs = Set<String>()
        for mount in visible where !mount.isSnapshot {
            visibleBaseBSDs.insert(mount.bsdName)
            observedBaseMountsByBSD[mount.bsdName] = mount
        }
        var kernelUnmountingByBSD: [String: DextControllerOwnedMount] = [:]
        var closedBSDs: [String] = []
        for (bsd, cachedMount) in observedBaseMountsByBSD where !visibleBaseBSDs.contains(bsd) {
            if isVolumeMediaOpen(bsd) {
                kernelUnmountingByBSD[bsd] = cachedMount
            } else {
                closedBSDs.append(bsd)
            }
        }
        for bsd in closedBSDs {
            observedBaseMountsByBSD.removeValue(forKey: bsd)
        }
        // H-DM-4 & H-DM-5: Also inspect all controller-owned leaf IOMedia nodes
        // reporting `Open == true`, catching volumes that entered kernel
        // `MNTK_UNMOUNT` BEFORE the first signal arrived (never observed in
        // `getmntinfo_r_np`), and failing closed if IORegistry churn prevented
        // completing a stable walk.
        let openLeaves = inspectOpenLeafBSDNames()
        for bsd in openLeaves.names where !visibleBaseBSDs.contains(bsd) && kernelUnmountingByBSD[bsd] == nil {
            didObserveAnyMount = true
            let placeholder = DextControllerOwnedMount(
                bsdName: bsd,
                mountFromName: "/dev/\(bsd)",
                mountPoint: "/dev/\(bsd) [draining]",
                isSnapshot: false,
                isFSKit: false
            )
            observedBaseMountsByBSD[bsd] = placeholder
            kernelUnmountingByBSD[bsd] = placeholder
        }
        if !openLeaves.valid && visible.isEmpty && kernelUnmountingByBSD.isEmpty {
            didObserveAnyMount = true
            kernelUnmountingByBSD["ioregistry-churn"] = DextControllerOwnedMount(
                bsdName: "ioregistry-churn",
                mountFromName: "/dev/unknown",
                mountPoint: "<IORegistry iteration unstable>",
                isSnapshot: false,
                isFSKit: false
            )
        }
        let kernelUnmounting = kernelUnmountingByBSD.values.sorted { $0.bsdName < $1.bsdName }
        return (visible, kernelUnmounting)
    }

    private func waitForKernelUnmountingMediaClose(
        maxWait: Duration
    ) async -> [DextControllerOwnedMount] {
        var state = activeMountsIncludingKernelUnmounting()
        guard state.visibleMounts.isEmpty, !state.kernelUnmountingMounts.isEmpty else {
            return state.visibleMounts + state.kernelUnmountingMounts
        }
        let drainingSummary = state.kernelUnmountingMounts
            .map { "\($0.mountPoint) (\($0.bsdName))" }
            .joined(separator: ", ")
        log("  Waiting for kernel VFS unmount / APFS purgatory drain (IOMedia Open=true) to finish before stopping SCSI pump: \(drainingSummary)")
        let deadline = ContinuousClock.now.advanced(by: maxWait)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            if (try? await Task.sleep(for: .milliseconds(50))) == nil {
                break
            }
            state = activeMountsIncludingKernelUnmounting()
            if !state.visibleMounts.isEmpty || state.kernelUnmountingMounts.isEmpty {
                break
            }
        }
        return state.visibleMounts + state.kernelUnmountingMounts
    }

    private func waitForMountTableClear(
        initial: [DextControllerOwnedMount],
        maxWait: Duration
    ) async -> [DextControllerOwnedMount] {
        if initial.isEmpty { return [] }
        let deadline = ContinuousClock.now.advanced(by: maxWait)
        var current = activeMountsIncludingKernelUnmounting().visibleMounts
        while !current.isEmpty && ContinuousClock.now < deadline && !Task.isCancelled {
            if (try? await Task.sleep(for: .milliseconds(25))) == nil {
                break
            }
            current = activeMountsIncludingKernelUnmounting().visibleMounts
        }
        return current
    }

    private func sleepInterruptibly(for duration: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: duration)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            if escalationRequestedDuringCycle {
                return false
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            let step = remaining < .milliseconds(25) ? remaining : .milliseconds(25)
            if step <= .zero { break }
            if (try? await Task.sleep(for: step)) == nil {
                return false
            }
        }
        return !Task.isCancelled && !escalationRequestedDuringCycle
    }

    private func pauseAwaitingForceConfirmation(
        busyMounts: [DextControllerOwnedMount],
        reason: String
    ) {
        workerTask = nil
        phase = .awaitingForceConfirmation
        let waiters = stepWaiters
        stepWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: .awaitingForceConfirmation(busyMounts: busyMounts, reason: reason))
        }
    }

    private func completeShutdown(_ result: DextPreDetachShutdownResult) {
        workerTask = nil
        phase = .completed(result)
        let sWaiters = stepWaiters
        stepWaiters.removeAll()
        for waiter in sWaiters {
            waiter.resume(returning: .detached(result))
        }
        let fWaiters = finishWaiters
        finishWaiters.removeAll()
        for waiter in fWaiters {
            waiter.resume(returning: result)
        }
    }
}
#endif
