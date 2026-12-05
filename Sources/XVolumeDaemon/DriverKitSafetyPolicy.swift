import Darwin
import Foundation

/// A host check is only a necessary prerequisite. The driver separately checks
/// its build SDK and runtime before publishing any LUN. Neither check certifies
/// APFS compatibility or lifts the independent acceptance hold.
public enum DriverKitSafetyPolicy {
    public static func currentHostIsVirtualMachine() -> Bool {
        var present: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 else {
            return false
        }
        return present != 0
    }

    public static func supportsHost(
        _ version: OperatingSystemVersion,
        allowExplicit27_2Host: Bool = false,
        allowApfsAutomount: Bool = false,
        allowBareMetal27_2Bounce4K: Bool = false,
        isVirtualMachine: Bool = currentHostIsVirtualMachine()
    ) -> Bool {
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return true
        }
        if allowExplicit27_2Host && version.majorVersion == 27 {
            if allowApfsAutomount && !isVirtualMachine && !allowBareMetal27_2Bounce4K {
                return false
            }
            return true
        }
        return false
    }

    public static func requireSupportedHost(
        _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        allowExplicit27_2Host: Bool = false,
        allowApfsAutomount: Bool = false,
        allowBareMetal27_2Bounce4K: Bool = false,
        isVirtualMachine: Bool = currentHostIsVirtualMachine()
    ) throws {
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return
        }
        if allowExplicit27_2Host && version.majorVersion == 27 {
            guard !allowApfsAutomount || isVirtualMachine || allowBareMetal27_2Bounce4K else {
                throw DriverKitSafetyError.bareMetal27_2ApfsAutomountForbidden
            }
            return
        }
        throw DriverKitSafetyError.unsupportedHost
    }

    /// Validates live IORegistry controller constraints before allowing bare-metal
    /// `< 27.3` APFS automount:
    /// 1. `maxByteRead/Write` and `maxSegByteRead/Write` in `512...4096` (prevents
    ///    build 1/3 multi-page `IOMapper::gSystem` truncation storm).
    /// 2. `minSegmentAlignment == 4096` (sets VFS `mp->mnt_alignmentmask = 0xfff`,
    ///    preventing build 7 `+0x20` `PyBytesObject` direct UPL page-crossing leaks).
    /// 3. `dmaSpecAlignment == 1` (keeps `IODMACommand` `fAlignMask = 0`, preventing
    ///    build 6 `fCopyMD` 512 B GPT zero-clobber).
    /// 4. `maxSegCountRead >= 2 && maxSegCountWrite >= 2` (sets VFS
    ///    `mp->mnt_seg{read,write}cnt >= 2`, preventing build 8's XNU `cluster_io`
    ///    `w26 = 16384 - (2 - 1)*16384 = 0` unsigned `b.hs` infinite `alloc_io_buf`
    ///    self-deadlock on non-`16 KiB`-multiple APFS extents).
    public static func areBareMetal27_2ControllerConstraintsSafe(
        maxByteRead: Int,
        maxByteWrite: Int,
        maxSegByteRead: Int,
        maxSegByteWrite: Int,
        maxSegCountRead: Int,
        maxSegCountWrite: Int,
        minSegmentAlignment: Int,
        dmaSpecAlignment: Int
    ) -> Bool {
        (512...4096).contains(maxByteRead)
            && (512...4096).contains(maxByteWrite)
            && (512...4096).contains(maxSegByteRead)
            && (512...4096).contains(maxSegByteWrite)
            && (2...256).contains(maxSegCountRead)
            && (2...256).contains(maxSegCountWrite)
            && minSegmentAlignment == 4096
            && dmaSpecAlignment == 1
    }
}

public enum DriverKitSafetyError: Error, Equatable, CustomStringConvertible {
    case unsupportedHost
    case bareMetal27_2ApfsAutomountForbidden

    public var description: String {
        switch self {
        case .unsupportedHost:
            return "DriverKit virtual SCSI HBA requires macOS/DriverKit 27.3 and a driver built with the 27.3 SDK "
                + "(UserCopyDataBuffer + software I/O). Pre-27.3 UserGetDataBuffer is disabled by default "
                + "after native APFS watchdog panics; the FSKit backend remains available."
        case .bareMetal27_2ApfsAutomountForbidden:
            return "Mounted APFS on bare-metal macOS 27.0–27.2 (< 27.3) wedges IOUserSCSIParallelInterfaceController "
                + "and exhausts global kernel VFS buffers (alloc_io_buf (2) watchdog panic). Run --allow-apfs-automount "
                + "inside an isolated Virtualization.framework VM (kern.hv_vmm_present=1), omit --allow-apfs-automount "
                + "for unmounted raw/fsck diagnostics, or upgrade to macOS/DriverKit 27.3."
        }
    }
}

public typealias NativeBackendSafetyPolicy = DriverKitSafetyPolicy
public typealias NativeBackendSafetyError = DriverKitSafetyError
