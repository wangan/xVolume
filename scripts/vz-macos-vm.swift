import AppKit
import CryptoKit
import Darwin
import Foundation
import Virtualization

// MARK: - Data Models & Errors

struct VMConfig: Codable {
    var cpus: Int
    var memoryGiB: Int
    var memoryBytes: UInt64
    var diskGiB: Int
    var diskBytes: UInt64
    var displayWidth: Int
    var displayHeight: Int
    var displayPPI: Int
    var macAddress: String
    var restoreImageBuildVersion: String
    var restoreImageOSVersion: String
    var createdAtUTC: String
}

enum VMRunnerError: LocalizedError {
    case invalidUsage(String)
    case virtualizationUnsupported(String)
    case insufficientDiskSpace(path: String, availableBytes: Int64, requiredBytes: Int64)
    case vmLocked(String)
    case missingFile(String)
    case systemCallFailed(call: String, path: String, errnoValue: Int32)
    case restoreImageUnsupported(String)
    case configurationInvalid(String)
    case runtimeFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidUsage(let msg):
            return "Invalid arguments: \(msg)"
        case .virtualizationUnsupported(let msg):
            return "Virtualization unsupported: \(msg)"
        case .insufficientDiskSpace(let path, let avail, let req):
            return String(
                format: "Insufficient free disk space at %@: %.2f GiB available (%lld bytes), require at least %.2f GiB (%lld bytes).",
                path,
                Double(avail) / 1_073_741_824.0,
                avail,
                Double(req) / 1_073_741_824.0,
                req
            )
        case .vmLocked(let msg):
            return "VM directory is locked (VM appears to be running): \(msg)"
        case .missingFile(let path):
            return "Required file missing: \(path)"
        case .systemCallFailed(let call, let path, let err):
            let reason = String(cString: strerror(err))
            return "\(call) failed on \(path): \(reason) (errno=\(err))"
        case .restoreImageUnsupported(let msg):
            return "Restore image unsupported: \(msg)"
        case .configurationInvalid(let msg):
            return "Invalid VM configuration: \(msg)"
        case .runtimeFailure(let msg):
            return msg
        }
    }
}

private let vmStateFiles = [
    "disk.img",
    "aux.img",
    "hardware-model.bin",
    "machine-id.bin",
    "vm-config.json",
]

private let lockFileName = "vm.lock"

// MARK: - Low-level System Helpers

private func iso8601Now() -> String {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fmt.string(from: Date())
}

private func logStderr(_ message: String) {
    FileHandle.standardError.write(Data("[\(iso8601Now())] \(message)\n".utf8))
}

private func printJSON(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func sysctlInt32(_ name: String) -> Int32? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let rc = name.withCString { cName in
        sysctlbyname(cName, &value, &size, nil, 0)
    }
    return rc == 0 ? value : nil
}

private func sysctlString(_ name: String) -> String? {
    var size: Int = 0
    let probe = name.withCString { sysctlbyname($0, nil, &size, nil, 0) }
    guard probe == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    let rc = name.withCString { sysctlbyname($0, &buffer, &size, nil, 0) }
    guard rc == 0 else { return nil }
    return String(cString: buffer)
}

private func existingAncestorPath(for rawPath: String) -> String {
    var url = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL
    let fm = FileManager.default
    while !fm.fileExists(atPath: url.path) {
        let parent = url.deletingLastPathComponent()
        if parent.path == url.path {
            return "/"
        }
        url = parent
    }
    return url.path
}

private func availableBytesOnFilesystem(forPath rawPath: String) throws -> Int64 {
    let probePath = existingAncestorPath(for: rawPath)
    var sfs = statfs()
    guard statfs(probePath, &sfs) == 0 else {
        throw VMRunnerError.systemCallFailed(call: "statfs", path: probePath, errnoValue: errno)
    }
    return Int64(sfs.f_bavail) * Int64(sfs.f_bsize)
}

private func importantUsageAvailableBytes(forPath rawPath: String) -> Int64? {
    let probePath = existingAncestorPath(for: rawPath)
    let url = URL(fileURLWithPath: probePath)
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
}

private func fileStatSizes(path: String) throws -> (logicalBytes: Int64, allocatedBytes: Int64) {
    var st = stat()
    guard lstat(path, &st) == 0 else {
        throw VMRunnerError.systemCallFailed(call: "lstat", path: path, errnoValue: errno)
    }
    return (Int64(st.st_size), Int64(st.st_blocks) * 512)
}

private func sha256Hex(of url: URL) throws -> String {
    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
    let digest = SHA256.hash(data: data)
    return digest.map { String(format: "%02x", $0) }.joined()
}

private func formatOSVersion(_ v: OperatingSystemVersion) -> String {
    "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
}

// MARK: - Lockfile Management

final class VMLockHandle {
    let lockURL: URL
    private var fd: Int32 = -1

    private init(lockURL: URL, fd: Int32) {
        self.lockURL = lockURL
        self.fd = fd
    }

    static func acquire(vmDir: URL, subcommand: String) throws -> VMLockHandle {
        let lockURL = vmDir.appendingPathComponent(lockFileName)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw VMRunnerError.systemCallFailed(call: "open", path: lockURL.path, errnoValue: errno)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            let existing = (try? String(contentsOf: lockURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown holder"
            Darwin.close(fd)
            throw VMRunnerError.vmLocked("\(lockURL.path) held (\(existing), errno=\(err))")
        }
        _ = Darwin.ftruncate(fd, 0)
        let payload: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "subcommand": subcommand,
            "startedAtUTC": iso8601Now(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            data.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = Darwin.pwrite(fd, base, rawBuf.count, 0)
                }
            }
            _ = Darwin.fsync(fd)
        }
        return VMLockHandle(lockURL: lockURL, fd: fd)
    }

    static func ensureUnlockedForSnapshot(vmDir: URL, forceUnlock: Bool) throws {
        let lockURL = vmDir.appendingPathComponent(lockFileName)
        guard FileManager.default.fileExists(atPath: lockURL.path) else {
            return
        }
        let existingText = (try? String(contentsOf: lockURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC)
        if fd >= 0 {
            defer { Darwin.close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                throw VMRunnerError.vmLocked("Active flock held on \(lockURL.path): \(existingText)")
            }
            _ = flock(fd, LOCK_UN)
        }
        if let data = existingText.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pid = obj["pid"] as? Int32, pid > 0 {
            if Darwin.kill(pid, 0) == 0 || errno == EPERM {
                throw VMRunnerError.vmLocked("Lockfile \(lockURL.path) indicates live PID \(pid): \(existingText)")
            }
        }
        if forceUnlock {
            try FileManager.default.removeItem(at: lockURL)
            logStderr("Removed stale lockfile \(lockURL.path) (--force-unlock)")
        } else {
            throw VMRunnerError.vmLocked(
                "Lockfile \(lockURL.path) exists (\(existingText)). Stop the VM cleanly first, or pass --force-unlock if the previous process crashed."
            )
        }
    }

    func release() {
        guard fd >= 0 else { return }
        _ = try? FileManager.default.removeItem(at: lockURL)
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}

// MARK: - Restore Image Loader

private func loadRestoreImage(from ipswURL: URL) throws -> VZMacOSRestoreImage {
    guard FileManager.default.fileExists(atPath: ipswURL.path) else {
        throw VMRunnerError.missingFile(ipswURL.path)
    }
    var loadedResult: Result<VZMacOSRestoreImage, Error>?
    let sem = DispatchSemaphore(value: 0)
    VZMacOSRestoreImage.load(from: ipswURL) { result in
        loadedResult = result
        sem.signal()
    }
    while sem.wait(timeout: .now() + 0.05) == .timedOut {
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    switch loadedResult! {
    case .success(let image):
        return image
    case .failure(let error):
        throw error
    }
}

private func fetchLatestRestoreImageMetadata() throws -> VZMacOSRestoreImage {
    var fetchedResult: Result<VZMacOSRestoreImage, Error>?
    let sem = DispatchSemaphore(value: 0)
    VZMacOSRestoreImage.fetchLatestSupported { result in
        fetchedResult = result
        sem.signal()
    }
    while sem.wait(timeout: .now() + 0.05) == .timedOut {
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    switch fetchedResult! {
    case .success(let image):
        return image
    case .failure(let error):
        throw error
    }
}

// MARK: - VM Configuration Builder

private struct ShareOptions {
    var hostPath: String
    var readOnly: Bool
    var tag: String
}

private func buildVMConfiguration(
    vmDir: URL,
    vmConfig: VMConfig,
    hardwareModel: VZMacHardwareModel,
    machineIdentifier: VZMacMachineIdentifier,
    auxiliaryStorage: VZMacAuxiliaryStorage,
    share: ShareOptions?
) throws -> VZVirtualMachineConfiguration {
    let config = VZVirtualMachineConfiguration()

    let bootLoader = VZMacOSBootLoader()
    config.bootLoader = bootLoader

    let platform = VZMacPlatformConfiguration()
    platform.hardwareModel = hardwareModel
    platform.machineIdentifier = machineIdentifier
    platform.auxiliaryStorage = auxiliaryStorage
    config.platform = platform

    config.cpuCount = max(
        vmConfig.cpus,
        VZVirtualMachineConfiguration.minimumAllowedCPUCount
    )
    config.memorySize = max(
        vmConfig.memoryBytes,
        VZVirtualMachineConfiguration.minimumAllowedMemorySize
    )

    let diskURL = vmDir.appendingPathComponent("disk.img")
    guard FileManager.default.fileExists(atPath: diskURL.path) else {
        throw VMRunnerError.missingFile(diskURL.path)
    }
    let diskAttachment = try VZDiskImageStorageDeviceAttachment(
        url: diskURL,
        readOnly: false,
        cachingMode: .automatic,
        synchronizationMode: .fsync
    )
    let blockDevice = VZVirtioBlockDeviceConfiguration(attachment: diskAttachment)
    config.storageDevices = [blockDevice]

    let netDevice = VZVirtioNetworkDeviceConfiguration()
    netDevice.attachment = VZNATNetworkDeviceAttachment()
    if let parsedMAC = VZMACAddress(string: vmConfig.macAddress) {
        netDevice.macAddress = parsedMAC
    } else {
        netDevice.macAddress = VZMACAddress.randomLocallyAdministered()
    }
    config.networkDevices = [netDevice]

    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

    let graphics = VZMacGraphicsDeviceConfiguration()
    graphics.displays = [
        VZMacGraphicsDisplayConfiguration(
            widthInPixels: vmConfig.displayWidth,
            heightInPixels: vmConfig.displayHeight,
            pixelsPerInch: vmConfig.displayPPI
        )
    ]
    config.graphicsDevices = [graphics]

    config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
    config.keyboards = [VZUSBKeyboardConfiguration()]

    if let share = share {
        let shareURL = URL(fileURLWithPath: (share.hostPath as NSString).expandingTildeInPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: shareURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw VMRunnerError.missingFile("Shared host directory does not exist or is not a directory: \(shareURL.path)")
        }
        let resolvedTag: String
        if share.tag == "automount" {
            resolvedTag = VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
        } else {
            resolvedTag = share.tag
        }
        try VZVirtioFileSystemDeviceConfiguration.validateTag(resolvedTag)
        let sharedDir = VZSharedDirectory(url: shareURL, readOnly: share.readOnly)
        let singleShare = VZSingleDirectoryShare(directory: sharedDir)
        let fsConfig = VZVirtioFileSystemDeviceConfiguration(tag: resolvedTag)
        fsConfig.share = singleShare
        config.directorySharingDevices = [fsConfig]

        if share.tag == "automount" {
            logStderr("VirtioFS share configured: \(shareURL.path) (ro=\(share.readOnly)) -> automounts in guest at '/Volumes/My Shared Files'")
        } else {
            logStderr("VirtioFS share configured: \(shareURL.path) (ro=\(share.readOnly), tag=\(resolvedTag))")
            logStderr("Mount inside guest with: sudo mkdir -p /mnt && sudo mount_virtiofs \(resolvedTag) /mnt")
        }
    }

    try config.validate()
    return config
}

// MARK: - Subcommand: check

private func runCheck(args: [String]) throws {
    var ipswPath: String?
    var vmDirPath: String?
    var fetchLatestInfo = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--ipsw":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--ipsw requires a path") }
            ipswPath = args[i]
        case "--vm-dir":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--vm-dir requires a directory path") }
            vmDirPath = args[i]
        case "--fetch-latest-ipsw-info":
            fetchLatestInfo = true
        case "--help", "-h":
            printCheckHelp()
            return
        default:
            throw VMRunnerError.invalidUsage("Unknown option for check: \(args[i])")
        }
        i += 1
    }

    let osVer = ProcessInfo.processInfo.operatingSystemVersion
    let buildVer = sysctlString("kern.osversion") ?? "unknown"
    let hvPresent = (sysctlInt32("kern.hv_vmm_present") ?? 0) != 0
    let rootAvail = try availableBytesOnFilesystem(forPath: "/")

    var report: [String: Any] = [
        "checkedAtUTC": iso8601Now(),
        "isVirtualizationSupported": VZVirtualMachine.isSupported,
        "hostOSVersion": "\(formatOSVersion(osVer)) (Build \(buildVer))",
        "hostOperatingSystemVersion": formatOSVersion(osVer),
        "hostBuildVersion": buildVer,
        "hostIsVM": hvPresent,
        "rootAvailableBytes": rootAvail,
    ]
    if let rootImportant = importantUsageAvailableBytes(forPath: "/") {
        report["rootAvailableImportantUsageBytes"] = rootImportant
    }

    if let vmDirPath = vmDirPath {
        let expanded = URL(fileURLWithPath: (vmDirPath as NSString).expandingTildeInPath).standardizedFileURL.path
        report["vmDir"] = expanded
        report["vmDirAvailableBytes"] = try availableBytesOnFilesystem(forPath: expanded)
        if let vmImportant = importantUsageAvailableBytes(forPath: expanded) {
            report["vmDirAvailableImportantUsageBytes"] = vmImportant
        }
    }

    if let ipswPath = ipswPath {
        let ipswURL = URL(fileURLWithPath: (ipswPath as NSString).expandingTildeInPath).standardizedFileURL
        let image = try loadRestoreImage(from: ipswURL)
        let req = image.mostFeaturefulSupportedConfiguration
        let isSupported = (req != nil) && image.isSupported
        let minCPU = req?.minimumSupportedCPUCount ?? 0
        let minMem = req?.minimumSupportedMemorySize ?? 0
        let osString = formatOSVersion(image.operatingSystemVersion)

        report["ipswPath"] = ipswURL.path
        report["buildVersion"] = image.buildVersion
        report["operatingSystemVersion"] = osString
        report["isSupported"] = isSupported
        report["minimumSupportedCPUCount"] = minCPU
        report["minimumSupportedMemorySize"] = minMem
        report["restoreImage"] = [
            "ipswPath": ipswURL.path,
            "buildVersion": image.buildVersion,
            "operatingSystemVersion": osString,
            "isSupported": isSupported,
            "minimumSupportedCPUCount": minCPU,
            "minimumSupportedMemorySize": minMem,
        ]
    }

    if fetchLatestInfo {
        let latest = try fetchLatestRestoreImageMetadata()
        let req = latest.mostFeaturefulSupportedConfiguration
        report["latestSupportedRestoreImage"] = [
            "url": latest.url.absoluteString,
            "buildVersion": latest.buildVersion,
            "operatingSystemVersion": formatOSVersion(latest.operatingSystemVersion),
            "isSupported": (req != nil) && latest.isSupported,
            "minimumSupportedCPUCount": req?.minimumSupportedCPUCount ?? 0,
            "minimumSupportedMemorySize": req?.minimumSupportedMemorySize ?? 0,
        ]
    }

    try printJSON(report)
}

// MARK: - Subcommand: install

@MainActor
private func runInstall(args: [String]) throws {
    var ipswPath: String?
    var vmDirPath: String?
    var diskGiB = 48
    var cpus = 4
    var memoryGiB = 8
    var minFreeGiB = 16
    var overwrite = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--ipsw":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--ipsw requires a path") }
            ipswPath = args[i]
        case "--vm-dir":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--vm-dir requires a directory path") }
            vmDirPath = args[i]
        case "--disk-gib":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 16 else {
                throw VMRunnerError.invalidUsage("--disk-gib requires an integer >= 16")
            }
            diskGiB = v
        case "--cpus":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 1 else {
                throw VMRunnerError.invalidUsage("--cpus requires an integer >= 1")
            }
            cpus = v
        case "--memory-gib":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 4 else {
                throw VMRunnerError.invalidUsage("--memory-gib requires an integer >= 4")
            }
            memoryGiB = v
        case "--min-free-gib":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 8 else {
                throw VMRunnerError.invalidUsage("--min-free-gib requires an integer >= 8")
            }
            minFreeGiB = v
        case "--overwrite":
            overwrite = true
        case "--help", "-h":
            printInstallHelp()
            return
        default:
            throw VMRunnerError.invalidUsage("Unknown option for install: \(args[i])")
        }
        i += 1
    }

    guard VZVirtualMachine.isSupported else {
        throw VMRunnerError.virtualizationUnsupported("VZVirtualMachine.isSupported returned false (check entitlement and hardware)")
    }
    guard let ipswRaw = ipswPath else {
        throw VMRunnerError.invalidUsage("install requires --ipsw <path>")
    }
    guard let vmDirRaw = vmDirPath else {
        throw VMRunnerError.invalidUsage("install requires --vm-dir <dir>")
    }

    let ipswURL = URL(fileURLWithPath: (ipswRaw as NSString).expandingTildeInPath).standardizedFileURL
    let vmDirURL = URL(fileURLWithPath: (vmDirRaw as NSString).expandingTildeInPath).standardizedFileURL

    let availBytes = try availableBytesOnFilesystem(forPath: vmDirURL.path)
    let requiredFreeBytes = Int64(minFreeGiB) * 1_073_741_824
    if availBytes < requiredFreeBytes {
        throw VMRunnerError.insufficientDiskSpace(
            path: vmDirURL.path,
            availableBytes: availBytes,
            requiredBytes: requiredFreeBytes
        )
    }

    logStderr("Loading macOS restore image: \(ipswURL.path)")
    let restoreImage = try loadRestoreImage(from: ipswURL)
    guard restoreImage.isSupported, let requirements = restoreImage.mostFeaturefulSupportedConfiguration else {
        throw VMRunnerError.restoreImageUnsupported(
            "Restore image build \(restoreImage.buildVersion) is not supported on this Mac host"
        )
    }

    let memoryBytes = UInt64(memoryGiB) * 1_073_741_824
    let diskBytes = UInt64(diskGiB) * 1_073_741_824

    if cpus < requirements.minimumSupportedCPUCount {
        throw VMRunnerError.configurationInvalid(
            "Requested \(cpus) CPUs is below restore image minimum \(requirements.minimumSupportedCPUCount)"
        )
    }
    if memoryBytes < requirements.minimumSupportedMemorySize {
        throw VMRunnerError.configurationInvalid(
            "Requested \(memoryBytes) bytes RAM is below restore image minimum \(requirements.minimumSupportedMemorySize)"
        )
    }

    let fm = FileManager.default
    try fm.createDirectory(at: vmDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard Darwin.chmod(vmDirURL.path, 0o700) == 0 else {
        throw VMRunnerError.systemCallFailed(call: "chmod", path: vmDirURL.path, errnoValue: errno)
    }

    let lock = try VMLockHandle.acquire(vmDir: vmDirURL, subcommand: "install")
    defer { lock.release() }

    let diskURL = vmDirURL.appendingPathComponent("disk.img")
    if fm.fileExists(atPath: diskURL.path) && !overwrite {
        throw VMRunnerError.invalidUsage(
            "\(diskURL.path) already exists; pass --overwrite or specify a fresh --vm-dir"
        )
    }

    // Create sparse RAW disk image via open + ftruncate (0 physical blocks until written).
    let openFlags: Int32 = overwrite ? (O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC) : (O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC)
    let diskFD = Darwin.open(diskURL.path, openFlags, 0o600)
    guard diskFD >= 0 else {
        throw VMRunnerError.systemCallFailed(call: "open", path: diskURL.path, errnoValue: errno)
    }
    if Darwin.ftruncate(diskFD, off_t(diskBytes)) != 0 {
        let err = errno
        Darwin.close(diskFD)
        throw VMRunnerError.systemCallFailed(call: "ftruncate", path: diskURL.path, errnoValue: err)
    }
    Darwin.close(diskFD)
    let initialDiskStats = try fileStatSizes(path: diskURL.path)
    logStderr("Created sparse disk.img: logical=\(initialDiskStats.logicalBytes) bytes, allocated=\(initialDiskStats.allocatedBytes) bytes")

    let auxURL = vmDirURL.appendingPathComponent("aux.img")
    let auxiliaryStorage = try VZMacAuxiliaryStorage(
        creatingStorageAt: auxURL,
        hardwareModel: requirements.hardwareModel,
        options: [.allowOverwrite]
    )

    let hwModelURL = vmDirURL.appendingPathComponent("hardware-model.bin")
    try requirements.hardwareModel.dataRepresentation.write(to: hwModelURL, options: .atomic)

    let machineID = VZMacMachineIdentifier()
    let machineIDURL = vmDirURL.appendingPathComponent("machine-id.bin")
    try machineID.dataRepresentation.write(to: machineIDURL, options: .atomic)

    let macAddress = VZMACAddress.randomLocallyAdministered().string
    let vmConfig = VMConfig(
        cpus: cpus,
        memoryGiB: memoryGiB,
        memoryBytes: memoryBytes,
        diskGiB: diskGiB,
        diskBytes: diskBytes,
        displayWidth: 1920,
        displayHeight: 1200,
        displayPPI: 144,
        macAddress: macAddress,
        restoreImageBuildVersion: restoreImage.buildVersion,
        restoreImageOSVersion: formatOSVersion(restoreImage.operatingSystemVersion),
        createdAtUTC: iso8601Now()
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let configData = try encoder.encode(vmConfig)
    let vmConfigURL = vmDirURL.appendingPathComponent("vm-config.json")
    try configData.write(to: vmConfigURL, options: .atomic)

    let vzConfig = try buildVMConfiguration(
        vmDir: vmDirURL,
        vmConfig: vmConfig,
        hardwareModel: requirements.hardwareModel,
        machineIdentifier: machineID,
        auxiliaryStorage: auxiliaryStorage,
        share: nil
    )

    let vm = VZVirtualMachine(configuration: vzConfig)
    let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: ipswURL)

    logStderr("Starting VZMacOSInstaller (\(vmConfig.restoreImageOSVersion) build \(vmConfig.restoreImageBuildVersion)) -> \(vmDirURL.path)")
    var nextMilestone = 0
    let observation = installer.progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
        let pct = Int((progress.fractionCompleted * 100.0).rounded(.down))
        while pct >= nextMilestone && nextMilestone <= 100 {
            logStderr("Install progress: \(nextMilestone)%")
            nextMilestone += 5
        }
    }

    var installOutcome: Result<Void, Error>?
    installer.install { result in
        installOutcome = result
    }

    while installOutcome == nil {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
    }
    observation.invalidate()

    switch installOutcome! {
    case .success:
        if nextMilestone <= 100 {
            logStderr("Install progress: 100%")
        }
        let finalDiskStats = try fileStatSizes(path: diskURL.path)
        try printJSON([
            "status": "installed",
            "vmDir": vmDirURL.path,
            "restoreImageOSVersion": vmConfig.restoreImageOSVersion,
            "restoreImageBuildVersion": vmConfig.restoreImageBuildVersion,
            "macAddress": macAddress,
            "diskLogicalBytes": finalDiskStats.logicalBytes,
            "diskAllocatedBytes": finalDiskStats.allocatedBytes,
            "completedAtUTC": iso8601Now(),
        ])
    case .failure(let error):
        throw error
    }
}

// MARK: - Subcommand: boot (Delegate & App Controller)

@MainActor
private final class BootSessionController: NSObject, VZVirtualMachineDelegate, NSApplicationDelegate, NSWindowDelegate {
    let vm: VZVirtualMachine
    let vmDir: URL
    let recovery: Bool
    let headless: Bool
    let lock: VMLockHandle

    private(set) var stopped = false
    private(set) var exitCode: Int32 = 0
    private var stopSignalsCount = 0
    private var window: NSWindow?
    private var sigintSource: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?

    init(vm: VZVirtualMachine, vmDir: URL, recovery: Bool, headless: Bool, lock: VMLockHandle) {
        self.vm = vm
        self.vmDir = vmDir
        self.recovery = recovery
        self.headless = headless
        self.lock = lock
        super.init()
        self.vm.delegate = self
    }

    func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.handleTerminationSignal(name: "SIGINT")
        }
        intSrc.resume()
        self.sigintSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.handleTerminationSignal(name: "SIGTERM")
        }
        termSrc.resume()
        self.sigtermSource = termSrc
    }

    private func handleTerminationSignal(name: String) {
        stopSignalsCount += 1
        if stopSignalsCount == 1 {
            logStderr("Received \(name); requesting clean guest shutdown via vm.requestStop() (send \(name) again to force-stop)...")
            requestGracefulOrForceStop(force: false)
        } else {
            logStderr("Received second signal (\(name)); forcing VM power-off via vm.stop()...")
            requestGracefulOrForceStop(force: true)
        }
    }

    func requestGracefulOrForceStop(force: Bool) {
        if vm.state == .stopped {
            finish(code: exitCode)
            return
        }
        if !force && vm.canRequestStop {
            do {
                try vm.requestStop()
                return
            } catch {
                logStderr("vm.requestStop() failed (\(error.localizedDescription)); falling back to vm.stop()...")
            }
        }
        if vm.canStop {
            vm.stop { [weak self] error in
                if let error = error {
                    logStderr("vm.stop() error: \(error.localizedDescription)")
                    self?.finish(code: 1)
                } else {
                    logStderr("VM force-stopped cleanly.")
                    self?.finish(code: 0)
                }
            }
        }
    }

    func startVM() {
        let startOptions = VZMacOSVirtualMachineStartOptions()
        startOptions.startUpFromMacOSRecovery = recovery
        logStderr("Starting macOS VM (recovery=\(recovery), headless=\(headless), dir=\(vmDir.path))...")
        vm.start(options: startOptions) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                logStderr("VM failed to start: \(error.localizedDescription)")
                self.finish(code: 1)
            } else {
                logStderr("VM is running (state=\(self.vm.state.rawValue)).")
                if self.recovery {
                    logStderr("Booted into macOS Recovery: open Terminal inside Recovery and run `csrutil disable` + `systemextensionsctl developer on` (after normal boot).")
                }
            }
        }
    }

    func setupGUIWindow(vmConfig: VMConfig) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = self

        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let quitItem = NSMenuItem(
            title: "Stop & Quit VM",
            action: #selector(onQuitMenu(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        let forceStopItem = NSMenuItem(
            title: "Force Power Off VM",
            action: #selector(onForceStopMenu(_:)),
            keyEquivalent: "Q"
        )
        forceStopItem.target = self
        appMenu.addItem(forceStopItem)
        appMenuItem.submenu = appMenu
        app.mainMenu = mainMenu

        let rect = NSRect(x: 0, y: 0, width: 1280, height: 800)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let win = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        let modeSuffix = recovery ? " [macOS Recovery]" : ""
        win.title = "xVolume macOS VM — \(vmDir.lastPathComponent)\(modeSuffix) (\(vmConfig.macAddress))"
        win.delegate = self
        win.center()

        let vmView = VZVirtualMachineView(frame: rect)
        vmView.virtualMachine = vm
        vmView.capturesSystemKeys = true
        vmView.automaticallyReconfiguresDisplay = true
        vmView.autoresizingMask = [.width, .height]
        win.contentView = vmView
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(vmView)
        app.activate(ignoringOtherApps: true)
        self.window = win
    }

    @objc private func onQuitMenu(_ sender: Any?) {
        requestGracefulOrForceStop(force: false)
    }

    @objc private func onForceStopMenu(_ sender: Any?) {
        requestGracefulOrForceStop(force: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        stopSignalsCount += 1
        requestGracefulOrForceStop(force: stopSignalsCount > 1)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated {
            logStderr("Guest shut down cleanly.")
            finish(code: 0)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated {
            logStderr("VM stopped with error: \(error.localizedDescription)")
            finish(code: 1)
        }
    }

    nonisolated func virtualMachine(
        _ virtualMachine: VZVirtualMachine,
        networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: Error
    ) {
        MainActor.assumeIsolated {
            logStderr("Warning: network attachment disconnected: \(error.localizedDescription)")
        }
    }

    private func finish(code: Int32) {
        guard !stopped else { return }
        stopped = true
        exitCode = code
        lock.release()
        if !headless {
            window?.orderOut(nil)
            NSApplication.shared.stop(nil)
            let event = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 0,
                data1: 0,
                data2: 0
            )
            if let event = event {
                NSApplication.shared.postEvent(event, atStart: true)
            }
        }
    }
}

@MainActor
private func runBoot(args: [String]) throws -> Int32 {
    var vmDirPath: String?
    var recovery = false
    var shareHostPath: String?
    var shareReadOnly = false
    var shareTag = "workspace"
    var headless = false
    var overrideCPUs: Int?
    var overrideMemoryGiB: Int?

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--vm-dir":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--vm-dir requires a directory path") }
            vmDirPath = args[i]
        case "--recovery":
            recovery = true
        case "--share":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--share requires a host directory path") }
            shareHostPath = args[i]
        case "--share-ro":
            shareReadOnly = true
        case "--share-tag":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--share-tag requires a tag string (or 'automount')") }
            shareTag = args[i]
        case "--headless":
            headless = true
        case "--cpus":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 1 else {
                throw VMRunnerError.invalidUsage("--cpus requires an integer >= 1")
            }
            overrideCPUs = v
        case "--memory-gib":
            i += 1
            guard i < args.count, let v = Int(args[i]), v >= 4 else {
                throw VMRunnerError.invalidUsage("--memory-gib requires an integer >= 4")
            }
            overrideMemoryGiB = v
        case "--help", "-h":
            printBootHelp()
            return 0
        default:
            throw VMRunnerError.invalidUsage("Unknown option for boot: \(args[i])")
        }
        i += 1
    }

    guard VZVirtualMachine.isSupported else {
        throw VMRunnerError.virtualizationUnsupported("VZVirtualMachine.isSupported returned false")
    }
    guard let vmDirRaw = vmDirPath else {
        throw VMRunnerError.invalidUsage("boot requires --vm-dir <dir>")
    }

    let vmDirURL = URL(fileURLWithPath: (vmDirRaw as NSString).expandingTildeInPath).standardizedFileURL
    for file in vmStateFiles {
        let p = vmDirURL.appendingPathComponent(file).path
        guard FileManager.default.fileExists(atPath: p) else {
            throw VMRunnerError.missingFile(p)
        }
    }

    let lock = try VMLockHandle.acquire(vmDir: vmDirURL, subcommand: recovery ? "boot --recovery" : "boot")
    defer { lock.release() }

    let configURL = vmDirURL.appendingPathComponent("vm-config.json")
    var vmConfig = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: configURL))
    if let cpus = overrideCPUs {
        vmConfig.cpus = cpus
    }
    if let memGiB = overrideMemoryGiB {
        vmConfig.memoryGiB = memGiB
        vmConfig.memoryBytes = UInt64(memGiB) * 1_073_741_824
    }

    let hwData = try Data(contentsOf: vmDirURL.appendingPathComponent("hardware-model.bin"))
    guard let hardwareModel = VZMacHardwareModel(dataRepresentation: hwData) else {
        throw VMRunnerError.configurationInvalid("Could not decode hardware-model.bin")
    }
    guard hardwareModel.isSupported else {
        throw VMRunnerError.restoreImageUnsupported("Persisted hardware-model.bin is not supported on this host")
    }

    let machineData = try Data(contentsOf: vmDirURL.appendingPathComponent("machine-id.bin"))
    guard let machineIdentifier = VZMacMachineIdentifier(dataRepresentation: machineData) else {
        throw VMRunnerError.configurationInvalid("Could not decode machine-id.bin")
    }

    let auxiliaryStorage = VZMacAuxiliaryStorage(url: vmDirURL.appendingPathComponent("aux.img"))
    let shareOptions = shareHostPath.map {
        ShareOptions(hostPath: $0, readOnly: shareReadOnly, tag: shareTag)
    }

    let vzConfig = try buildVMConfiguration(
        vmDir: vmDirURL,
        vmConfig: vmConfig,
        hardwareModel: hardwareModel,
        machineIdentifier: machineIdentifier,
        auxiliaryStorage: auxiliaryStorage,
        share: shareOptions
    )

    let vm = VZVirtualMachine(configuration: vzConfig)
    let controller = BootSessionController(
        vm: vm,
        vmDir: vmDirURL,
        recovery: recovery,
        headless: headless,
        lock: lock
    )
    controller.installSignalHandlers()

    if headless {
        controller.startVM()
        while !controller.stopped {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.2))
        }
    } else {
        controller.setupGUIWindow(vmConfig: vmConfig)
        DispatchQueue.main.async {
            controller.startVM()
        }
        NSApplication.shared.run()
    }
    return controller.exitCode
}

// MARK: - Subcommands: snapshot-save & snapshot-restore

private func validateSnapshotName(_ name: String) throws {
    guard !name.isEmpty,
          name != "." && name != "..",
          name.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
        throw VMRunnerError.invalidUsage("Snapshot name '\(name)' must contain only [A-Za-z0-9._-]")
    }
}

private func cloneSingleFile(from src: URL, to dst: URL) throws {
    if Darwin.clonefile(src.path, dst.path, 0) != 0 {
        throw VMRunnerError.systemCallFailed(call: "clonefile", path: "\(src.path) -> \(dst.path)", errnoValue: errno)
    }
}

private func runSnapshotSave(args: [String]) throws {
    var vmDirPath: String?
    var snapshotName = "baseline"
    var overwrite = false
    var forceUnlock = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--vm-dir":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--vm-dir requires a directory path") }
            vmDirPath = args[i]
        case "--name":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--name requires a snapshot name") }
            snapshotName = args[i]
        case "--overwrite":
            overwrite = true
        case "--force-unlock":
            forceUnlock = true
        case "--help", "-h":
            printSnapshotHelp()
            return
        default:
            throw VMRunnerError.invalidUsage("Unknown option for snapshot-save: \(args[i])")
        }
        i += 1
    }

    guard let vmDirRaw = vmDirPath else {
        throw VMRunnerError.invalidUsage("snapshot-save requires --vm-dir <dir>")
    }
    try validateSnapshotName(snapshotName)

    let vmDirURL = URL(fileURLWithPath: (vmDirRaw as NSString).expandingTildeInPath).standardizedFileURL
    try VMLockHandle.ensureUnlockedForSnapshot(vmDir: vmDirURL, forceUnlock: forceUnlock)

    let fm = FileManager.default
    for file in vmStateFiles {
        let p = vmDirURL.appendingPathComponent(file).path
        guard fm.fileExists(atPath: p) else {
            throw VMRunnerError.missingFile(p)
        }
    }

    let snapshotsRoot = vmDirURL.appendingPathComponent("snapshots", isDirectory: true)
    try fm.createDirectory(at: snapshotsRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let destDir = snapshotsRoot.appendingPathComponent(snapshotName, isDirectory: true)
    if fm.fileExists(atPath: destDir.path) && !overwrite {
        throw VMRunnerError.invalidUsage(
            "Snapshot '\(snapshotName)' already exists at \(destDir.path); pass --overwrite to replace it"
        )
    }

    let stagingDir = snapshotsRoot.appendingPathComponent(".\(snapshotName).staging.\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    if fm.fileExists(atPath: stagingDir.path) {
        try fm.removeItem(at: stagingDir)
    }
    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        if fm.fileExists(atPath: stagingDir.path) {
            try? fm.removeItem(at: stagingDir)
        }
    }

    var fileStatsReport: [String: Any] = [:]
    for file in vmStateFiles {
        let src = vmDirURL.appendingPathComponent(file)
        let dst = stagingDir.appendingPathComponent(file)
        try cloneSingleFile(from: src, to: dst)
        let st = try fileStatSizes(path: dst.path)
        var entry: [String: Any] = [
            "logicalBytes": st.logicalBytes,
            "allocatedBytes": st.allocatedBytes,
        ]
        if file != "disk.img" && st.logicalBytes <= 67_108_864 {
            entry["sha256"] = try sha256Hex(of: dst)
        }
        fileStatsReport[file] = entry
    }

    let receipt: [String: Any] = [
        "action": "snapshot-save",
        "snapshotName": snapshotName,
        "vmDir": vmDirURL.path,
        "snapshotDir": destDir.path,
        "method": "Darwin.clonefile(2)",
        "createdAtUTC": iso8601Now(),
        "files": fileStatsReport,
    ]
    let receiptData = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
    try receiptData.write(to: stagingDir.appendingPathComponent("snapshot-receipt.json"), options: .atomic)

    if fm.fileExists(atPath: destDir.path) {
        try fm.removeItem(at: destDir)
    }
    try fm.moveItem(at: stagingDir, to: destDir)
    try printJSON(receipt)
}

private func runSnapshotRestore(args: [String]) throws {
    var vmDirPath: String?
    var snapshotName = "baseline"
    var forceUnlock = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--vm-dir":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--vm-dir requires a directory path") }
            vmDirPath = args[i]
        case "--name":
            i += 1
            guard i < args.count else { throw VMRunnerError.invalidUsage("--name requires a snapshot name") }
            snapshotName = args[i]
        case "--force-unlock":
            forceUnlock = true
        case "--help", "-h":
            printSnapshotHelp()
            return
        default:
            throw VMRunnerError.invalidUsage("Unknown option for snapshot-restore: \(args[i])")
        }
        i += 1
    }

    guard let vmDirRaw = vmDirPath else {
        throw VMRunnerError.invalidUsage("snapshot-restore requires --vm-dir <dir>")
    }
    try validateSnapshotName(snapshotName)

    let vmDirURL = URL(fileURLWithPath: (vmDirRaw as NSString).expandingTildeInPath).standardizedFileURL
    try VMLockHandle.ensureUnlockedForSnapshot(vmDir: vmDirURL, forceUnlock: forceUnlock)

    let fm = FileManager.default
    let snapshotDir = vmDirURL.appendingPathComponent("snapshots", isDirectory: true)
        .appendingPathComponent(snapshotName, isDirectory: true)
    for file in vmStateFiles {
        let p = snapshotDir.appendingPathComponent(file).path
        guard fm.fileExists(atPath: p) else {
            throw VMRunnerError.missingFile(p)
        }
    }

    // Stage CoW clones inside vmDir first so every replacement is an atomic rename(2).
    let stagingDir = vmDirURL.appendingPathComponent(".restore-staging.\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    if fm.fileExists(atPath: stagingDir.path) {
        try fm.removeItem(at: stagingDir)
    }
    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        if fm.fileExists(atPath: stagingDir.path) {
            try? fm.removeItem(at: stagingDir)
        }
    }

    for file in vmStateFiles {
        let src = snapshotDir.appendingPathComponent(file)
        let staged = stagingDir.appendingPathComponent(file)
        try cloneSingleFile(from: src, to: staged)
    }

    var restoredStats: [String: Any] = [:]
    for file in vmStateFiles {
        let staged = stagingDir.appendingPathComponent(file)
        let live = vmDirURL.appendingPathComponent(file)
        guard Darwin.rename(staged.path, live.path) == 0 else {
            throw VMRunnerError.systemCallFailed(call: "rename", path: "\(staged.path) -> \(live.path)", errnoValue: errno)
        }
        let st = try fileStatSizes(path: live.path)
        var entry: [String: Any] = [
            "logicalBytes": st.logicalBytes,
            "allocatedBytes": st.allocatedBytes,
        ]
        if file != "disk.img" && st.logicalBytes <= 67_108_864 {
            entry["sha256"] = try sha256Hex(of: live)
        }
        restoredStats[file] = entry
    }

    try printJSON([
        "action": "snapshot-restore",
        "snapshotName": snapshotName,
        "vmDir": vmDirURL.path,
        "snapshotDir": snapshotDir.path,
        "method": "Darwin.clonefile(2)+rename(2)",
        "restoredAtUTC": iso8601Now(),
        "files": restoredStats,
    ])
}

// MARK: - Help Text

private func printGeneralHelp() {
    let text = """
    vz-macos-vm — Zero-dependency Apple Silicon Virtualization.framework macOS VM runner

    USAGE:
      vz-macos-vm <subcommand> [options]

    SUBCOMMANDS:
      check             Inspect host Virtualization support, free space, and optional .ipsw compatibility
      install           Create sparse VM bundle and install macOS from a local .ipsw restore image
      boot              Boot an installed macOS VM (GUI window or --headless, normal or --recovery)
      snapshot-save     Instant APFS copy-on-write snapshot via clonefile(2) while VM is stopped
      snapshot-restore  Instant APFS copy-on-write restore via clonefile(2) while VM is stopped

    EXAMPLES:
      # 1. Check host capabilities and target directory free space
      vz-macos-vm check --vm-dir /Volumes/ExternalSSD/xvolume-vm --ipsw /Volumes/ExternalSSD/UniversalMac.ipsw

      # 2. Install macOS into a sparse 48 GiB VM bundle
      vz-macos-vm install --ipsw /Volumes/ExternalSSD/UniversalMac.ipsw --vm-dir /Volumes/ExternalSSD/xvolume-vm

      # 3. Boot interactively to complete Setup Assistant & enable Remote Login (SSH)
      vz-macos-vm boot --vm-dir /Volumes/ExternalSSD/xvolume-vm

      # 4. Boot into Apple Silicon recoveryOS (`startUpFromMacOSRecovery = true`) to run `csrutil disable`
      vz-macos-vm boot --vm-dir /Volumes/ExternalSSD/xvolume-vm --recovery

      # 5. Save clean SIP-off baseline CoW snapshot (0 extra physical blocks until blocks diverge)
      vz-macos-vm snapshot-save --vm-dir /Volumes/ExternalSSD/xvolume-vm --name baseline

      # 6. Boot headless with read-only host workspace VirtioFS share
      vz-macos-vm boot --vm-dir /Volumes/ExternalSSD/xvolume-vm --share ~/workspace/xVolume --share-ro --headless
      #    Inside guest VM, mount VirtioFS share with:
      #      sudo mkdir -p /mnt && sudo mount_virtiofs workspace /mnt
    """
    print(text)
}

private func printCheckHelp() {
    print("""
    USAGE:
      vz-macos-vm check [--ipsw <path>] [--vm-dir <dir>] [--fetch-latest-ipsw-info]
    """)
}

private func printInstallHelp() {
    print("""
    USAGE:
      vz-macos-vm install --ipsw <path> --vm-dir <dir> [--disk-gib 48] [--cpus 4] [--memory-gib 8] [--min-free-gib 16] [--overwrite]
    """)
}

private func printBootHelp() {
    print("""
    USAGE:
      vz-macos-vm boot --vm-dir <dir> [--recovery] [--share <hostPath>] [--share-ro] [--share-tag workspace|automount|<tag>] [--headless] [--cpus <n>] [--memory-gib <n>]

    GUEST VIRTIOFS MOUNT:
      When --share <hostPath> is passed with default tag 'workspace', mount inside the guest via:
        sudo mkdir -p /mnt && sudo mount_virtiofs workspace /mnt
      Or pass --share-tag automount to auto-mount at '/Volumes/My Shared Files'.
    """)
}

private func printSnapshotHelp() {
    print("""
    USAGE:
      vz-macos-vm snapshot-save --vm-dir <dir> [--name baseline] [--overwrite] [--force-unlock]
      vz-macos-vm snapshot-restore --vm-dir <dir> [--name baseline] [--force-unlock]
    """)
}

// MARK: - Entry Point

@main
struct VZMacOSVMMain {
    static func main() {
        let allArgs = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = allArgs.first else {
            printGeneralHelp()
            Darwin.exit(0)
        }
        let subArgs = Array(allArgs.dropFirst())

        do {
            switch subcommand {
            case "--help", "-h", "help":
                printGeneralHelp()
                Darwin.exit(0)
            case "check":
                try runCheck(args: subArgs)
                Darwin.exit(0)
            case "install":
                let code: Int32 = try MainActor.assumeIsolated {
                    try runInstall(args: subArgs)
                    return 0
                }
                Darwin.exit(code)
            case "boot":
                let code: Int32 = try MainActor.assumeIsolated {
                    try runBoot(args: subArgs)
                }
                Darwin.exit(code)
            case "snapshot-save":
                try runSnapshotSave(args: subArgs)
                Darwin.exit(0)
            case "snapshot-restore":
                try runSnapshotRestore(args: subArgs)
                Darwin.exit(0)
            default:
                throw VMRunnerError.invalidUsage("Unknown subcommand '\(subcommand)'. Run with --help for usage.")
            }
        } catch {
            logStderr("ERROR: \(error.localizedDescription)")
            Darwin.exit(1)
        }
    }
}
