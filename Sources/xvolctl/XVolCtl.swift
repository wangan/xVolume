import ArgumentParser

import Foundation
import XVolumeCore
import XVolumeDaemon
import iSCSIKit
#if canImport(os)
import os
#endif

/// A secret from a file or the environment — never from `argv`, which
/// `ps -axww` publishes to every local user (and shell history keeps).
/// Trailing whitespace is stripped so `echo secret > file` does the obvious
/// thing.
func readSecret(file: String?, env: String, label: String) throws -> String {
    if let file {
        guard let contents = try? String(contentsOfFile: file, encoding: .utf8) else {
            throw ValidationError("cannot read the \(label) from \(file)")
        }
        return contents.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let value = ProcessInfo.processInfo.environment[env], !value.isEmpty {
        return value
    }
    let flag = label.contains("mutual") ? "--mutual-secret-file" : "--chap-secret-file"
    throw ValidationError("no \(label): pass \(flag) or set $\(env)")
}

// xvolctl — control CLI: protocol operations run directly against a target
// over TCP as one-shots, independent of the daemon.

@main
struct XVolCtl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xvolctl",
        abstract: "Control the macOS xVolume storage initiator.",
        version: "0.9.0",
        subcommands: XVolCtl.enabledSubcommands
    )
}

extension XVolCtl {
    /// The dext subcommands exist only when the DriverKit backend is compiled in, so the
    /// list is assembled rather than literal — otherwise turning the flag off
    /// leaves a reference to a type that is no longer there.
    static var enabledSubcommands: [any ParsableCommand.Type] {
        var commands: [any ParsableCommand.Type] = [
            ISCSICommand.self,
            NVMe.self,
            ImportTargets.self,
        ]
        #if XVOLUME_DRIVERKIT
        commands.append(DextCommand.self)
        #endif
        return commands
    }
}

struct ISCSICommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "iscsi",
        abstract: "iSCSI protocol operations: discover, inspect, verify, benchmark, wipe.",
        subcommands: [
            Discover.self,
            InspectTarget.self,
            Verify.self,
            ReadBench.self,
            WriteBench.self,
            StabilityBench.self,
            Wipe.self,
        ]
    )
}

struct ImportTargets: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import-targets",
        abstract: "Read-only import of target configurations from a targets.json file into xVolume."
    )

    @Flag(name: .long, help: "Preview what would be imported without writing to the destination store.")
    var dryRun = false

    @Option(name: .long, help: "Path to source targets.json file.")
    var source: String

    @Option(name: .long, help: "Path to destination xVolume targets.json.")
    var destination: String = TargetStore.defaultURL.path

    func run() async throws {
        let report = try await TargetConfigImporter.importTargets(
            fromFileAt: URL(fileURLWithPath: source),
            destinationURL: URL(fileURLWithPath: destination),
            dryRun: dryRun
        )
        if !report.sourceExists {
            print("No configuration file found at \(report.sourcePath); nothing to import.")
            return
        }
        let mode = report.dryRun ? " (dry-run)" : ""
        print("Import\(mode): source=\(report.sourcePath) destination=\(report.destinationPath)")
        print("  Imported: \(report.importedCount)")
        print("  Skipped (duplicates): \(report.skippedCount)")
        for target in report.importedTargets {
            print("  + [\(target.protocolKind.rawValue)] \(target.displayName) (\(target.host):\(target.port) \(target.targetIQN) unit \(target.lun))")
        }
        for target in report.skippedTargets {
            print("  = [skip] \(target.displayName) (\(target.host):\(target.port) \(target.targetIQN) unit \(target.lun))")
        }
        if !report.targetsNeedingCredentials.isEmpty {
            print("Action required: CHAP secrets are not imported automatically; re-enter credentials in Keychain service '\(report.keychainService)' for:")
            for target in report.targetsNeedingCredentials {
                print("  ! \(target.displayName) (id=\(target.id))")
            }
        }
    }
}

struct GlobalOptions: ParsableArguments {
    @Argument(help: "Target portal host (IP or DNS name).")
    var host: String

    @Option(help: "Target portal TCP port.")
    var port: UInt16 = 3260

    @Option(help: "Initiator IQN.")
    var initiator = IQN.defaultInitiatorName(
        hostIdentifier: Host.current().localizedName ?? "mac"
    )

    @Option(help: "CHAP username.")
    var chapUser: String?

    @Option(help: ArgumentHelp("File containing the CHAP secret.",
                               discussion: "Or set $XVOLUME_CHAP_SECRET."))
    var chapSecretFile: String?

    @Option(help: "Mutual CHAP username (target authenticates to us).")
    var mutualUser: String?

    @Option(help: ArgumentHelp("File containing the mutual CHAP secret.",
                               discussion: "Or set $XVOLUME_MUTUAL_SECRET."))
    var mutualSecretFile: String?

    @Flag(help: "Trace every PDU on the wire to stderr.")
    var debug = false

    /// Credentials, or nil when no CHAP user was given. Throws rather than
    /// substituting an empty secret — a missing secret (e.g. `sudo` stripping
    /// the environment) would otherwise produce a well-formed exchange over
    /// `MD5(id ‖ "" ‖ challenge)`. Deliberately no `--chap-secret` option:
    /// see `readSecret`.
    func credentials() throws -> CHAP.Credentials? {
        guard let user = chapUser else { return nil }
        let secret = try readSecret(file: chapSecretFile,
                                    env: "XVOLUME_CHAP_SECRET",
                                    label: "CHAP secret")
        let mutual = mutualUser == nil ? nil
            : try readSecret(file: mutualSecretFile,
                             env: "XVOLUME_MUTUAL_SECRET",
                             label: "mutual CHAP secret")
        return try CHAP.Credentials.validated(name: user, secret: secret,
                                              mutualName: mutualUser,
                                              mutualSecret: mutual)
    }

    /// The login exchange's narration, under the same flag as the PDU trace:
    /// the trace shows what crossed the wire (CHAP values redacted), this says
    /// what we were trying to do with it.
    var authTrace: (@Sendable (String) -> Void)? {
        guard debug else { return nil }
        let label = host
        return { message in
            FileHandle.standardError.write(Data("[\(label)] \(message)\n".utf8))
        }
    }

    @Option(help: ArgumentHelp(
        "Network interface to connect over, by BSD name (e.g. en18).",
        discussion: "Strict: the connection fails rather than use any other interface. "
            + "Omit to let macOS routing choose."))
    var interface: String?

    /// Connects to this portal, or to one a login redirect names, the same
    /// way: same interface pin, same tracing.
    var dialer: PortalDialer {
        PortalDialer(host: host, port: port, interface: interface, debug: debug)
    }

    func openTransport() async throws -> any ConnectionTransport {
        try await dialer.open(nil)
    }

    /// Log a bare connection in, following redirects the way the daemon does —
    /// an EqualLogic group address redirects every login to a member port.
    func login(_ config: LoginConfig) async throws -> (ISCSIConnection, LoginResult) {
        let dialer = self.dialer
        let outcome = try await RedirectingLogin.login(config) { try await dialer.open($0) }
        return (outcome.connection, outcome.result)
    }

    /// A session whose logins, recovery included, start at this portal and
    /// follow redirects.
    func session(_ config: LoginConfig) -> ISCSISession {
        let dialer = self.dialer
        return ISCSISession(login: config,
                            transportFactory: { try await dialer.open(nil) },
                            redirectTransportFactory: { try await dialer.open($0) })
    }
}

/// Opens a TCP connection to the command line's portal (nil) or to a portal a
/// redirect named. A value type so the session's factories can carry it.
struct PortalDialer: Sendable {
    let host: String
    let port: UInt16
    let interface: String?
    let debug: Bool

    func open(_ portal: TargetPortal?) async throws -> any ConnectionTransport {
        #if canImport(Network)
        let host = portal?.host ?? self.host
        let port = portal?.port ?? self.port
        if portal != nil {
            FileHandle.standardError.write(Data("redirected to \(host):\(port)\n".utf8))
        }
        let tcp = try await NetworkTransport.connect(
            host: host, port: port,
            binding: InterfaceBinding.named(interface, fallback: false))
        if interface != nil {
            FileHandle.standardError.write(Data(
                "connected via \(tcp.connectedPath.interfaceName ?? "an unknown interface")\n".utf8))
        }
        return debug ? TracingTransport(tcp, label: host) : tcp
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }
}

// MARK: discover

struct Discover: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a SendTargets discovery session and list targets."
    )

    @OptionGroup var options: GlobalOptions

    func run() async throws {
        #if canImport(Network)
        let transport = try await options.openTransport()
        let targets = try await Discovery.sendTargets(
            transport: transport,
            initiatorName: options.initiator,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        if targets.isEmpty {
            print("No targets advertised by \(options.host):\(options.port)")
        }
        for target in targets {
            print(target.name)
            for address in target.addresses {
                print("    \(address)")
            }
        }
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }
}

// MARK: verify

struct Verify: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Log in and run a read/write/verify sweep against a scratch LUN. DESTRUCTIVE."
    )

    @OptionGroup var options: GlobalOptions

    @Option(help: "Target IQN to log into.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Flag(help: "Also write (DESTRUCTIVE — only use a scratch LUN).")
    var write = false

    @Option(help: "Starting LBA for the write/verify sweep.")
    var lba: UInt64 = 0

    @Option(help: "Number of blocks per I/O.")
    var blocks: UInt32 = 8

    func run() async throws {
        #if canImport(Network)
        guard lun <= 16383 else {
            throw ValidationError("--lun must be in 0...16383 (SAM-5 flat/peripheral LUN limit)")
        }
        guard blocks > 0 else {
            throw ValidationError("--blocks must be at least 1")
        }
        #if canImport(Darwin)
        if write {
            try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
        }
        #endif
        var config = LoginConfig(
            initiatorName: options.initiator,
            sessionType: .normal,
            targetName: target,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        config.desired.offerDigests = true
        let (connection, result) = try await options.login(config)
        print("Logged in. TSIH=\(result.tsih)")
        print("  HeaderDigest=\(result.parameters.headerDigest) DataDigest=\(result.parameters.dataDigest)")
        print("  InitialR2T=\(result.parameters.initialR2T) ImmediateData=\(result.parameters.immediateData)")
        print("  MaxBurst=\(result.parameters.maxBurstLength) FirstBurst=\(result.parameters.firstBurstLength)")

        let lunAddress = SCSITask.lunField(lun)
        do {
            let inquiry = try await connection.execute(SCSITask(
                lun: lunAddress, cdb: CDB.inquiry(), direction: .read(expectedLength: 96)
            ))
            if inquiry.data.count >= 32 {
                let vendor = String(data: inquiry.data.sub(8, 8), encoding: .ascii) ?? "?"
                let product = String(data: inquiry.data.sub(16, 16), encoding: .ascii) ?? "?"
                print("  INQUIRY: \(vendor.trimmingCharacters(in: .whitespaces)) / \(product.trimmingCharacters(in: .whitespaces))")
            }

            // A fresh nexus answers its first non-INQUIRY command with UNIT
            // ATTENTION; absorb it. Never guess the block size: a 512 fallback
            // against a 4Kn LUN makes every CDB describe 8× the data carried.
            var capacity = SCSITaskResult(status: 0x02)
            for _ in 0 ..< 3 {
                capacity = try await connection.execute(SCSITask(
                    lun: lunAddress, cdb: CDB.readCapacity16(), direction: .read(expectedLength: 32)
                ))
                if capacity.isGood { break }
                guard capacity.sense.flatMap(SenseData.init)?.key == 0x06 else { break }
            }
            guard capacity.isGood else {
                throw ValidationError("READ CAPACITY failed: status \(capacity.status)")
            }
            let (blockSizeInt, blockCount) = try ISCSIBlockDevice
                .geometry(fromReadCapacity16: capacity.data)
            let blockSize = UInt32(blockSizeInt)
            print("  CAPACITY: \(blockCount) blocks × \(blockSize) bytes = \(blockCount * UInt64(blockSize) / 1_048_576) MiB")

            let (byteCount64, overflow) = UInt64(blocks).multipliedReportingOverflow(by: UInt64(blockSize))
            guard !overflow, byteCount64 <= UInt64(UInt32.max), byteCount64 <= UInt64(Int.max) else {
                throw ValidationError("--blocks * blockSize exceeds single SCSI command transfer range")
            }
            let byteCount = Int(byteCount64)
            if write {
                let pattern = Data((0 ..< byteCount).map { UInt8(($0 &* 0x9E) & 0xFF) })
                let w = try await connection.executeChecked(SCSITask(
                    lun: lunAddress, cdb: CDB.write16(lba: lba, blocks: blocks), direction: .write(pattern)
                ))
                _ = w
                _ = try await connection.execute(SCSITask(lun: lunAddress, cdb: CDB.synchronizeCache16()))
                let readback = try await connection.executeChecked(SCSITask(
                    lun: lunAddress, cdb: CDB.read16(lba: lba, blocks: blocks), direction: .read(expectedLength: UInt32(byteCount))
                ))
                if readback.data == pattern {
                    print("  VERIFY: OK (\(byteCount) bytes round-tripped at LBA \(lba))")
                } else {
                    print("  VERIFY: FAILED — data mismatch")
                    throw ExitCode(1)
                }
            } else {
                let readback = try await connection.executeChecked(SCSITask(
                    lun: lunAddress, cdb: CDB.read16(lba: lba, blocks: blocks), direction: .read(expectedLength: UInt32(byteCount))
                ))
                print("  READ: \(readback.data.count) bytes at LBA \(lba) (read-only; pass --write to test integrity)")
            }
        } catch {
            _ = try? await connection.logout()
            await connection.close()
            throw error
        }

        _ = try await connection.logout()
        print("Logged out.")
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }
}

// MARK: - Benchmark helpers & JSON schema

enum BenchPattern: String, ExpressibleByArgument, Codable, Sendable {
    case sequential
    case random
}

enum BenchSchedulerOption: String, ExpressibleByArgument, Codable, Sendable {
    case standard
    case rangeOrdered = "range-ordered"

    init?(argument: String) {
        switch argument.lowercased() {
        case "standard", "legacy":
            self = .standard
        case "range-ordered", "experimental":
            self = .rangeOrdered
        default:
            return nil
        }
    }

    var policy: IOSchedulerPolicy {
        switch self {
        case .standard: return .standard
        case .rangeOrdered: return .defaultRangeOrdered
        }
    }
}

struct ProcessResourceSnapshot: Codable, Sendable {
    let userCPUMs: Double
    let systemCPUMs: Double
    let maxRSSBytes: UInt64
    let maxRSSMiB: Double

    static func capture() -> ProcessResourceSnapshot {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let userMs = Double(usage.ru_utime.tv_sec) * 1000.0 + Double(usage.ru_utime.tv_usec) / 1000.0
        let sysMs = Double(usage.ru_stime.tv_sec) * 1000.0 + Double(usage.ru_stime.tv_usec) / 1000.0
        let rssBytes = UInt64(max(0, usage.ru_maxrss))
        return ProcessResourceSnapshot(
            userCPUMs: (userMs * 100.0).rounded() / 100.0,
            systemCPUMs: (sysMs * 100.0).rounded() / 100.0,
            maxRSSBytes: rssBytes,
            maxRSSMiB: ((Double(rssBytes) / 1_048_576.0) * 100.0).rounded() / 100.0
        )
    }
}

struct BenchmarkNegotiatedParams: Codable, Sendable {
    let firstBurstLength: Int
    let maxBurstLength: Int
    let targetMaxRecvDataSegmentLength: Int
    let initiatorMaxRecvDataSegmentLength: Int
    let immediateData: Bool
    let initialR2T: Bool
    let headerDigest: String
    let dataDigest: String
}

struct BenchmarkRunReport: Codable, Sendable {
    static let currentSchemaVersion = "1.0.0"

    let schemaVersion: String
    let operation: String
    let pattern: String
    let scheduler: String
    let host: String
    let port: UInt16
    let targetIQN: String
    let lun: UInt64
    let blockSize: Int
    let capacityBytes: UInt64
    let requestBytes: Int
    let maxTransferBytes: Int
    let queueDepth: Int
    let fuaEnabled: Bool
    let targetWriteCacheEnabled: Bool?
    let persistencePolicyDescription: String
    let totalBytesMoved: Int
    let elapsedSeconds: Double
    let throughputMBps: Double
    let throughputMiBps: Double
    let iops: Double
    let completedRequests: Int
    let verifiedRequests: Int
    let verifiedBytes: Int
    let verificationCoverageRatio: Double
    let verified: Bool
    let verifyErrorCount: Int
    let cpuUserDeltaMs: Double
    let cpuSystemDeltaMs: Double
    let cpuUtilizationPercent: Double
    let maxRSSBytes: UInt64
    let maxRSSMiB: Double
    let deviceIdentity: TargetDeviceIdentity
    let negotiatedParameters: BenchmarkNegotiatedParams
    let telemetry: IOTelemetryReport
}

struct TargetInspectionReport: Codable, Sendable {
    let schemaVersion: String
    let host: String
    let port: UInt16
    let deviceIdentity: TargetDeviceIdentity
    let writeCacheEnabled: Bool?
    let isProtectedTarget: Bool
    let mountedAt: String?
    let negotiatedParameters: BenchmarkNegotiatedParams
}

func makeDeterministicPattern(seed: UInt64, offset: UInt64, length: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: length)
    var state = seed ^ (offset &* 0x9E37_79B9_7F4A_7C15)
    if state == 0 { state = 0xCAFE_BABE_DEAD_BEEF }
    var i = 0
    while i + 8 <= length {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        let word = state &* 0x2545_F491_4F6C_DD1D
        bytes[i] = UInt8(truncatingIfNeeded: word)
        bytes[i + 1] = UInt8(truncatingIfNeeded: word >> 8)
        bytes[i + 2] = UInt8(truncatingIfNeeded: word >> 16)
        bytes[i + 3] = UInt8(truncatingIfNeeded: word >> 24)
        bytes[i + 4] = UInt8(truncatingIfNeeded: word >> 32)
        bytes[i + 5] = UInt8(truncatingIfNeeded: word >> 40)
        bytes[i + 6] = UInt8(truncatingIfNeeded: word >> 48)
        bytes[i + 7] = UInt8(truncatingIfNeeded: word >> 56)
        i += 8
    }
    while i < length {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        let word = state &* 0x2545_F491_4F6C_DD1D
        bytes[i] = UInt8(truncatingIfNeeded: word)
        i += 1
    }
    return Data(bytes)
}

func buildIOPlan(
    pattern: BenchPattern,
    seed: UInt64,
    startOffset: UInt64,
    totalBytes: Int,
    requestBytes: Int,
    blockSize: Int,
    capacity: UInt64,
    randomWindowMiB: Int
) -> [(offset: UInt64, length: Int)] {
    let alignedRequest = max(blockSize, requestBytes - (requestBytes % blockSize))
    guard alignedRequest > 0, startOffset + UInt64(alignedRequest) <= capacity else { return [] }
    let count = max(1, totalBytes / alignedRequest)
    var plan: [(offset: UInt64, length: Int)] = []
    plan.reserveCapacity(count)

    switch pattern {
    case .sequential:
        var off = startOffset - (startOffset % UInt64(blockSize))
        var rem = totalBytes
        while rem > 0, off < capacity {
            var n = min(alignedRequest, rem, Int(capacity - off))
            n -= n % blockSize
            guard n > 0 else { break }
            plan.append((off, n))
            off += UInt64(n)
            rem -= n
        }
    case .random:
        let base = startOffset - (startOffset % UInt64(blockSize))
        let maxWindowBytes = min(capacity - base, UInt64(max(16, randomWindowMiB)) * 1_048_576)
        let slotCount = max(1, Int(maxWindowBytes / UInt64(alignedRequest)))
        var state = seed == 0 ? 0xA5A5_5A5A_F0F0_0F0F : seed
        var usedSlots = Set<Int>()
        for _ in 0..<count {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let raw = state &* 0x2545_F491_4F6C_DD1D
            var slot = Int(raw % UInt64(slotCount))
            if usedSlots.count < slotCount {
                while usedSlots.contains(slot) {
                    slot = (slot + 1) % slotCount
                }
                usedSlots.insert(slot)
            }
            let off = base + UInt64(slot) * UInt64(alignedRequest)
            if off + UInt64(alignedRequest) <= capacity {
                plan.append((off, alignedRequest))
            }
        }
    }
    return plan
}

// MARK: inspect-target

struct InspectTarget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inspect-target",
        abstract: "Non-destructively inspect target INQUIRY identity, READ CAPACITY(16), caching mode page (WCE), and mount status."
    )

    @OptionGroup var options: GlobalOptions

    @Option(help: "Target IQN to inspect.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Option(help: "Write structured inspection JSON to this path.")
    var jsonOutput: String?

    @Option(help: "Write a TargetWriteManifest template JSON to this path.")
    var manifestOutput: String?

    func run() async throws {
        #if canImport(Network)
        var config = LoginConfig(
            initiatorName: options.initiator,
            sessionType: .normal,
            targetName: target,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        config.desired.offerDigests = true
        let session = options.session(config)
        let login = try await session.activate()
        let device = ISCSIBlockDevice(session: session, lun: lun)
        let identity = try await device.probeDeviceIdentity(targetIQN: target)
        let wce = try? await device.writeCacheEnabled()
        let params = login.parameters
        try await session.logout()

        let mounts = TargetManifestGuard.currentMountEntries()
        let mountedAt = mounts.first(where: { entry in
            guard let unit = AutoAttachRun.mountedUnit(entry.from) else { return false }
            return unit.unit == lun && unit.name.caseInsensitiveCompare(target) == .orderedSame
        })?.on

        let isProtected = TargetManifestGuard.defaultProtectedTargetIQNs.contains {
            $0.caseInsensitiveCompare(target) == .orderedSame
        }

        let report = TargetInspectionReport(
            schemaVersion: "1.0.0",
            host: options.host,
            port: options.port,
            deviceIdentity: identity,
            writeCacheEnabled: wce ?? nil,
            isProtectedTarget: isProtected,
            mountedAt: mountedAt,
            negotiatedParameters: BenchmarkNegotiatedParams(
                firstBurstLength: Int(params.firstBurstLength),
                maxBurstLength: Int(params.maxBurstLength),
                targetMaxRecvDataSegmentLength: Int(params.targetMaxRecvDataSegmentLength),
                initiatorMaxRecvDataSegmentLength: Int(params.initiatorMaxRecvDataSegmentLength),
                immediateData: params.immediateData,
                initialR2T: params.initialR2T,
                headerDigest: "\(params.headerDigest)",
                dataDigest: "\(params.dataDigest)"
            )
        )

        print("Target: \(identity.targetIQN) LUN \(identity.lun)")
        print("  Vendor/Product/Rev: \(identity.vendor) / \(identity.product) / \(identity.productRevision)")
        print("  Capacity: \(identity.capacityBytes) bytes (\(identity.capacityBytes / 1_048_576) MiB), blockSize=\(identity.blockSize)")
        print("  WriteCacheEnabled (WCE): \(wce.map { $0 ? "true" : "false" } ?? "unknown")")
        print("  ProtectedTarget: \(isProtected), MountedAt: \(mountedAt ?? "unmounted")")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonOutput {
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: jsonOutput))
        }
        if let manifestOutput {
            let manifest = TargetWriteManifest(
                targetIQN: identity.targetIQN,
                lun: identity.lun,
                expectedCapacityBytes: identity.capacityBytes,
                expectedBlockSize: identity.blockSize,
                expectedVendor: identity.vendor,
                expectedProduct: identity.product,
                expectedProductRevision: identity.productRevision,
                allowRawBlockWrites: !isProtected && mountedAt == nil
            )
            let data = try encoder.encode(manifest)
            try data.write(to: URL(fileURLWithPath: manifestOutput))
        }
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }
}

// MARK: write-bench and read-bench

/// Raw sequential or random write benchmark over iSCSI — defaults to FUA enabled
/// (`--fua=true`) and requires an explicit `--manifest` matching target IQN, LUN,
/// capacity, and INQUIRY device identity on an independent, unmounted test LUN.
struct WriteBench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "write-bench",
        abstract: "Raw iSCSI write benchmark (sequential/random, queue depth, FUA default, manifest-guarded). DESTRUCTIVE."
    )

    @OptionGroup var options: GlobalOptions

    @Option(help: "Target IQN to log into.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Option(help: "Megabytes to write.")
    var megabytes: Int = 128

    @Option(help: "Request size in bytes (e.g. 4096 for 4 KiB or 1048576 for 1 MiB).")
    var chunk: Int = 1 << 20

    @Option(help: "Starting offset in megabytes.")
    var offsetMB: Int = 0

    @Option(help: "Commands/requests to keep outstanding at once (e.g. 1, 4, 8).")
    var queueDepth: Int = 1

    @Option(help: "I/O access pattern: sequential or random.")
    var pattern: BenchPattern = .sequential

    @Option(help: "Scheduler policy: standard or range-ordered.")
    var scheduler: BenchSchedulerOption = .standard

    @Option(help: "Send every write with Force Unit Access (FUA). Defaults to true.")
    var fua: Bool = true

    @Flag(help: "Disable FUA (overrides --fua=true for explicit non-FUA diagnostic comparisons).")
    var noFua: Bool = false

    @Option(help: ArgumentHelp(
        "Cap on a single SCSI command in bytes.", discussion: """
        A request larger than this is split into several commands. Defaults to \
        256 KiB (what the shipping daemon uses) or --chunk when smaller.
        """))
    var maxTransfer: Int?

    @Flag(help: "Read back and verify all written blocks after the write pass.")
    var verify: Bool = false

    @Option(help: "Deterministic PRNG seed for payload and random offset generation.")
    var seed: UInt64 = 0x2026_1107

    @Option(help: "Window size in MiB for random I/O offsets.")
    var windowMiB: Int = 256

    @Option(help: "Path to the required TargetWriteManifest JSON file authorizing raw-block writes.")
    var manifest: String

    @Option(help: "Write structured benchmark + telemetry JSON report to this path.")
    var jsonOutput: String?

    func run() async throws {
        #if canImport(Network)
        guard lun <= 16383 else {
            throw ValidationError("--lun must be in 0...16383")
        }
        guard queueDepth >= 1 else {
            throw ValidationError("--queue-depth must be at least 1")
        }
        guard megabytes > 0, chunk > 0, offsetMB >= 0, windowMiB > 0 else {
            throw ValidationError("--megabytes, --chunk, --window-mib must be positive and --offset-mb non-negative")
        }
        if let maxTransfer, maxTransfer <= 0 {
            throw ValidationError("--max-transfer must be positive")
        }
        let manifestURL = URL(fileURLWithPath: manifest)
        let writeManifest = try TargetWriteManifest.load(from: manifestURL)
        let effectiveFUA = noFua ? false : fua
        let effectiveMaxTransfer = min(maxTransfer ?? (256 << 10), max(4096, chunk))

        var config = LoginConfig(
            initiatorName: options.initiator,
            sessionType: .normal,
            targetName: target,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        config.desired.offerDigests = true
        let session = options.session(config)
        let login = try await session.activate()
        let device = ISCSIBlockDevice(
            session: session,
            lun: lun,
            maxTransferBytes: effectiveMaxTransfer,
            writeThrough: effectiveFUA,
            schedulerPolicy: scheduler.policy
        )

        let identity = try await device.probeDeviceIdentity(targetIQN: target)
        do {
            try TargetManifestGuard.validateWriteAccess(manifest: writeManifest, device: identity)
        } catch {
            try? await session.logout()
            throw ValidationError("Manifest guard rejected raw-block write: \(error.localizedDescription)")
        }

        let wce = try? await device.writeCacheEnabled()
        let blockSize = Int(identity.blockSize)
        let capacity = identity.capacityBytes
        let params = login.parameters
        print("capacity \(capacity / 1_048_576) MiB, blockSize \(blockSize), "
              + "pattern \(pattern.rawValue), scheduler \(scheduler.rawValue), "
              + "chunk \(chunk), maxTransfer \(effectiveMaxTransfer), queueDepth \(queueDepth), fua \(effectiveFUA)")
        print("negotiated: FirstBurst=\(params.firstBurstLength) MaxBurst=\(params.maxBurstLength) "
            + "ImmediateData=\(params.immediateData) InitialR2T=\(params.initialR2T) "
            + "HeaderDigest=\(params.headerDigest) DataDigest=\(params.dataDigest)")

        let baseOffset = UInt64(offsetMB) * 1_048_576
        let plan = buildIOPlan(
            pattern: pattern,
            seed: seed,
            startOffset: baseOffset,
            totalBytes: megabytes * 1_048_576,
            requestBytes: chunk,
            blockSize: blockSize,
            capacity: capacity,
            randomWindowMiB: windowMiB
        )
        guard !plan.isEmpty else {
            try? await session.logout()
            throw ValidationError("Empty I/O plan for offsetMB=\(offsetMB), megabytes=\(megabytes)")
        }

        // Pre-build a deterministic template buffer so timed section measures I/O, not PRNG.
        let alignedChunk = plan[0].length
        let basePayload = makeDeterministicPattern(seed: seed, offset: 0, length: alignedChunk)
        @Sendable func payloadForOffset(_ off: UInt64, _ len: Int) -> Data {
            var copy = basePayload.prefix(len)
            let tag = off.bigEndian
            withUnsafeBytes(of: tag) { raw in
                if copy.count >= 8 {
                    copy.replaceSubrange(0..<8, with: raw)
                }
            }
            return Data(copy)
        }

        device.telemetry.reset()
        let resBefore = ProcessResourceSnapshot.capture()
        let start = Date()
        var moved = 0

        if queueDepth == 1 {
            for req in plan {
                try await device.write(offset: req.offset, data: payloadForOffset(req.offset, req.length))
                moved += req.length
            }
        } else {
            moved = try await withThrowingTaskGroup(of: Int.self) { group in
                var issued = 0
                var total = 0
                for _ in 0 ..< min(queueDepth, plan.count) {
                    let req = plan[issued]
                    issued += 1
                    group.addTask {
                        try await device.write(offset: req.offset, data: payloadForOffset(req.offset, req.length))
                        return req.length
                    }
                }
                while let done = try await group.next() {
                    total += done
                    guard issued < plan.count else { continue }
                    let req = plan[issued]
                    issued += 1
                    group.addTask {
                        try await device.write(offset: req.offset, data: payloadForOffset(req.offset, req.length))
                        return req.length
                    }
                }
                return total
            }
        }
        try await device.flush()
        let el = max(0.000_001, Date().timeIntervalSince(start))
        let resAfter = ProcessResourceSnapshot.capture()
        let telemetryReport = await device.telemetryReport(targetIQN: target)

        var verifyErrors = 0
        if verify {
            for req in plan {
                let readback = try await device.read(offset: req.offset, length: req.length)
                let expected = payloadForOffset(req.offset, req.length)
                if readback != expected {
                    verifyErrors += 1
                }
            }
            if verifyErrors == 0 {
                print("  VERIFY: OK (\(plan.count) blocks verified, 0 errors)")
            } else {
                print("  VERIFY: FAILED (\(verifyErrors) mismatched blocks)")
            }
        }

        let mbps = Double(moved) / el / 1_000_000.0
        let mibps = Double(moved) / el / 1_048_576.0
        let iops = Double(plan.count) / el
        let userDelta = max(0, resAfter.userCPUMs - resBefore.userCPUMs)
        let sysDelta = max(0, resAfter.systemCPUMs - resBefore.systemCPUMs)
        let cpuPct = ((userDelta + sysDelta) / (el * 1000.0)) * 100.0

        print(String(
            format: "wrote %.2f MiB in %.2fs = %.2f MB/s (%.2f MiB/s, %.1f IOPS, req_p50=%.2fms, req_p99=%.2fms, scsi_p50=%.2fms, scsi_p99=%.2fms, sched_p99=%.2fms)",
            Double(moved) / 1_048_576.0,
            el,
            mbps,
            mibps,
            iops,
            telemetryReport.requestWriteLatencyMs.p50Ms,
            telemetryReport.requestWriteLatencyMs.p99Ms,
            telemetryReport.scsiWriteCompletionLatencyMs.p50Ms,
            telemetryReport.scsiWriteCompletionLatencyMs.p99Ms,
            telemetryReport.schedulerWaitLatencyMs.p99Ms
        ))

        if let jsonOutput {
            let report = BenchmarkRunReport(
                schemaVersion: BenchmarkRunReport.currentSchemaVersion,
                operation: "write",
                pattern: pattern.rawValue,
                scheduler: scheduler.rawValue,
                host: options.host,
                port: options.port,
                targetIQN: target,
                lun: lun,
                blockSize: blockSize,
                capacityBytes: capacity,
                requestBytes: alignedChunk,
                maxTransferBytes: effectiveMaxTransfer,
                queueDepth: queueDepth,
                fuaEnabled: effectiveFUA,
                targetWriteCacheEnabled: wce ?? nil,
                persistencePolicyDescription: effectiveFUA ? "per-write FUA + final SYNCHRONIZE CACHE" : "write-back + final SYNCHRONIZE CACHE",
                totalBytesMoved: moved,
                elapsedSeconds: (el * 10000.0).rounded() / 10000.0,
                throughputMBps: (mbps * 1000.0).rounded() / 1000.0,
                throughputMiBps: (mibps * 1000.0).rounded() / 1000.0,
                iops: (iops * 100.0).rounded() / 100.0,
                completedRequests: plan.count,
                verifiedRequests: verify ? plan.count : 0,
                verifiedBytes: verify ? moved : 0,
                verificationCoverageRatio: verify ? 1.0 : 0.0,
                verified: verify && verifyErrors == 0,
                verifyErrorCount: verifyErrors,
                cpuUserDeltaMs: (userDelta * 100.0).rounded() / 100.0,
                cpuSystemDeltaMs: (sysDelta * 100.0).rounded() / 100.0,
                cpuUtilizationPercent: (cpuPct * 100.0).rounded() / 100.0,
                maxRSSBytes: resAfter.maxRSSBytes,
                maxRSSMiB: resAfter.maxRSSMiB,
                deviceIdentity: identity,
                negotiatedParameters: BenchmarkNegotiatedParams(
                    firstBurstLength: Int(params.firstBurstLength),
                    maxBurstLength: Int(params.maxBurstLength),
                    targetMaxRecvDataSegmentLength: Int(params.targetMaxRecvDataSegmentLength),
                    initiatorMaxRecvDataSegmentLength: Int(params.initiatorMaxRecvDataSegmentLength),
                    immediateData: params.immediateData,
                    initialR2T: params.initialR2T,
                    headerDigest: "\(params.headerDigest)",
                    dataDigest: "\(params.dataDigest)"
                ),
                telemetry: telemetryReport
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: jsonOutput))
        }

        try await session.logout()
        if verify && verifyErrors > 0 {
            throw ExitCode(1)
        }
        #else
        print("requires macOS")
        #endif
    }
}

// MARK: - stability-bench

struct StabilityCaseResult: Codable, Sendable {
    let round: Int
    let testCase: String
    let passed: Bool
    let errorCount: Int
    let elapsedSeconds: Double
    let throughputMBps: Double
    let cpuUtilizationPercent: Double
    let maxRSSMiB: Double
    let details: [String: String]
    let telemetry: IOTelemetryReport
}

struct StabilityMatrixReport: Codable, Sendable {
    let schemaVersion: String
    let generatedAtISO8601: String
    let rounds: Int
    let allPassed: Bool
    let totalErrorCount: Int
    let results: [StabilityCaseResult]
}

private actor SimulatedDiskActor {
    private let blockSize: Int
    private var blocks: [UInt64: Data] = [:]
    private var cache: [UInt64: (data: Data, generation: UInt64)] = [:]
    private var generation: UInt64 = 1
    private var events: [String] = []
    private var activeWrites = 0
    private var activeFlush = false
    private(set) var flushBarrierViolations = 0
    private(set) var overlapOrderViolations = 0
    private(set) var cacheInvalidations = 0
    private(set) var staleGenerationRejections = 0

    init(blockSize: Int = 4096) {
        self.blockSize = blockSize
    }

    func currentGeneration() -> UInt64 { generation }
    func advanceGeneration() -> UInt64 {
        generation &+= 1
        return generation
    }
    func recordStaleRejection() { staleGenerationRejections += 1 }

    func writeBlocks(lba: UInt64, data: Data, eventTag: String? = nil) {
        if activeFlush { flushBarrierViolations += 1 }
        let count = max(1, data.count / blockSize)
        for i in 0..<count {
            let start = i * blockSize
            let end = min(data.count, (i + 1) * blockSize)
            var slice = Data(data[start..<end])
            if slice.count < blockSize {
                slice.append(Data(repeating: 0, count: blockSize - slice.count))
            }
            blocks[lba + UInt64(i)] = slice
        }
        if let eventTag { events.append(eventTag) }
    }

    func beginWrite() {
        if activeFlush { flushBarrierViolations += 1 }
        activeWrites += 1
    }

    func endWrite() {
        activeWrites = max(0, activeWrites - 1)
    }

    func runFlush() async throws {
        if activeWrites > 0 { flushBarrierViolations += 1 }
        activeFlush = true
        try await Task.sleep(for: .microseconds(300))
        if activeWrites > 0 { flushBarrierViolations += 1 }
        activeFlush = false
    }

    func readBlocks(lba: UInt64, count: Int) -> Data {
        var out = Data(capacity: count * blockSize)
        for i in 0..<count {
            out.append(blocks[lba + UInt64(i)] ?? Data(repeating: 0, count: blockSize))
        }
        return out
    }

    func rmw(range: LBARange, byteOffset: UInt64, patch: Data, eventTag: String? = nil) {
        if activeFlush { flushBarrierViolations += 1 }
        var whole = readBlocks(lba: range.startLBA, count: Int(range.blockCount))
        let baseByte = range.startLBA * UInt64(blockSize)
        let relStart = Int(byteOffset - baseByte)
        if relStart >= 0 && (relStart + patch.count) <= whole.count {
            whole.replaceSubrange(relStart..<(relStart + patch.count), with: patch)
        }
        writeBlocks(lba: range.startLBA, data: whole, eventTag: eventTag)
    }

    func updateCache(byteOffset: UInt64, data: Data, gen: UInt64) {
        guard gen == generation else { return }
        let startLBA = byteOffset / UInt64(blockSize)
        let count = data.count / blockSize
        guard Int(byteOffset) % blockSize == 0, count > 0 else { return }
        for i in 0..<count {
            let slice = Data(data[(i * blockSize)..<((i + 1) * blockSize)])
            cache[startLBA + UInt64(i)] = (slice, gen)
        }
    }

    func invalidateCache(byteOffset: UInt64, byteLength: Int) {
        cacheInvalidations += 1
        let startLBA = byteOffset / UInt64(blockSize)
        let endByte = byteOffset + UInt64(max(1, byteLength))
        let endLBA = (endByte + UInt64(blockSize) - 1) / UInt64(blockSize)
        for lba in startLBA..<endLBA {
            cache.removeValue(forKey: lba)
        }
    }

    func readThroughCache(lba: UInt64, telemetry: IOTelemetryRecorder) -> Data {
        if let hit = cache[lba], hit.generation == generation {
            telemetry.recordCacheLookup(hit: true)
            return hit.data
        }
        telemetry.recordCacheLookup(hit: false)
        let d = readBlocks(lba: lba, count: 1)
        cache[lba] = (d, generation)
        return d
    }

    func recordedEvents() -> [String] { events }
}

struct StabilityBench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stability-bench",
        abstract: "Run the multi-round stability and fault-injection verification matrix."
    )

    @Option(help: "Number of alternating rounds to execute.")
    var rounds: Int = 3

    @Option(help: "Write structured JSON stability report to this file path.")
    var jsonOutput: String?

    func run() async throws {
        var allResults: [StabilityCaseResult] = []
        let blockSize = 4096

        for r in 1...max(1, rounds) {
            do {
                let disk = SimulatedDiskActor(blockSize: blockSize)
                let telemetry = IOTelemetryRecorder()
                let sched = IOScheduler(
                    maxInFlightCommands: 8,
                    maxInFlightBytes: 16 * 1024 * 1024,
                    maxCoalesceBytes: 64 * 1024,
                    blockSize: UInt32(blockSize),
                    telemetry: telemetry,
                    generationProvider: { await disk.currentGeneration() },
                    invalidateCache: { off, len in Task { await disk.invalidateCache(byteOffset: off, byteLength: len) } },
                    updateCache: { off, data, gen in Task { await disk.updateCache(byteOffset: off, data: data, gen: gen) } }
                )

                let resBefore = ProcessResourceSnapshot.capture()
                let t0 = Date()
                var movedBytes = 0

                // 64 disjoint out-of-order writes (reverse delay 7..0 * 250us)
                try await withThrowingTaskGroup(of: Int.self) { group in
                    for i in 0..<64 {
                        let lba = UInt64(100 + i)
                        let delayUs = UInt64((7 - (i % 8)) * 250)
                        let payload = makeDeterministicPattern(seed: UInt64(r * 1000 + i), offset: lba * 4096, length: blockSize)
                        group.addTask {
                            try await sched.scheduleWrite(lba: lba, data: payload, fua: true) { wLBA, wData, _ in
                                await disk.beginWrite()
                                try await Task.sleep(for: .microseconds(delayUs))
                                await disk.writeBlocks(lba: wLBA, data: wData)
                                await disk.endWrite()
                            }
                            return blockSize
                        }
                    }
                    for try await b in group { movedBytes += b }
                }

                // Sequential overlapping full writes + partial-block RMWs on LBA 0..<4
                for step in 1...16 {
                    let targetLBA = UInt64(step % 4)
                    let fullData = Data(repeating: UInt8(step), count: blockSize)
                    try await sched.scheduleWrite(lba: targetLBA, data: fullData, fua: true) { wLBA, wData, _ in
                        await disk.beginWrite()
                        await disk.writeBlocks(lba: wLBA, data: wData, eventTag: "W-\(step)")
                        await disk.endWrite()
                    }
                    movedBytes += blockSize

                    let patchOffset = targetLBA * UInt64(blockSize) + 128
                    let patchData = Data(repeating: UInt8(0x80 + step), count: 256)
                    try await sched.scheduleRMW(
                        lbaRange: LBARange(startLBA: targetLBA, blockCount: 1),
                        byteOffset: patchOffset,
                        data: patchData,
                        fua: true
                    ) { range, off, pData, _ in
                        await disk.beginWrite()
                        await disk.rmw(range: range, byteOffset: off, patch: pData, eventTag: "RMW-\(step)")
                        await disk.endWrite()
                    }
                    movedBytes += patchData.count
                }

                // Flush barrier interleaved with writes
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for b in 0..<4 {
                        for w in 0..<8 {
                            let lba = UInt64(200 + b * 16 + w)
                            let payload = Data(repeating: UInt8(b + 1), count: blockSize)
                            group.addTask {
                                try await sched.scheduleWrite(lba: lba, data: payload, fua: true) { wLBA, wData, _ in
                                    await disk.beginWrite()
                                    try await Task.sleep(for: .microseconds(200))
                                    await disk.writeBlocks(lba: wLBA, data: wData)
                                    await disk.endWrite()
                                }
                            }
                        }
                        group.addTask {
                            try await sched.scheduleFlush {
                                try await disk.runFlush()
                            }
                        }
                    }
                    try await group.waitForAll()
                }
                movedBytes += 32 * blockSize

                // Verify all 64 disjoint writes and 4 RMW blocks + cache consistency
                var verifyErrors = 0
                for i in 0..<64 {
                    let lba = UInt64(100 + i)
                    let expected = makeDeterministicPattern(seed: UInt64(r * 1000 + i), offset: lba * 4096, length: blockSize)
                    let got = try await sched.scheduleRead(lba: lba, blocks: 1) { rLBA, _ in
                        await disk.readThroughCache(lba: rLBA, telemetry: telemetry)
                    }
                    if got != expected { verifyErrors += 1 }
                    let gotCached = try await sched.scheduleRead(lba: lba, blocks: 1) { rLBA, _ in
                        await disk.readThroughCache(lba: rLBA, telemetry: telemetry)
                    }
                    if gotCached != expected { verifyErrors += 1 }
                    movedBytes += 2 * blockSize
                }

                for step in 13...16 {
                    let targetLBA = UInt64(step % 4)
                    let got = await disk.readBlocks(lba: targetLBA, count: 1)
                    if got[0] != UInt8(step) || got[128] != UInt8(0x80 + step) || got[383] != UInt8(0x80 + step) || got[384] != UInt8(step) {
                        verifyErrors += 1
                    }
                }

                // Error propagation & cache invalidation
                var propagatedError = false
                do {
                    try await sched.scheduleWrite(lba: 100, data: Data(repeating: 0xEE, count: blockSize), fua: true) { _, _, _ in
                        throw BlockDeviceError.notReady
                    }
                } catch {
                    propagatedError = true
                }
                if !propagatedError { verifyErrors += 1 }

                // Safe disconnect/reconnect & connectionGeneration isolation
                let staleTask = Task {
                    try await sched.scheduleWrite(lba: 101, data: Data(repeating: 0xDD, count: blockSize), fua: true) { _, _, _ in
                        try await Task.sleep(for: .milliseconds(15))
                    }
                }
                try await Task.sleep(for: .milliseconds(3))
                let newGen = await disk.advanceGeneration()
                do {
                    try await staleTask.value
                    verifyErrors += 1
                } catch is IOSchedulerError {
                    await disk.recordStaleRejection()
                } catch {
                    verifyErrors += 1
                }

                try await sched.scheduleWrite(lba: 101, data: Data(repeating: 0xCC, count: blockSize), fua: true) { wLBA, wData, _ in
                    await disk.writeBlocks(lba: wLBA, data: wData)
                }
                let postReconnectBlock = await disk.readBlocks(lba: 101, count: 1)
                if postReconnectBlock[0] != 0xCC { verifyErrors += 1 }

                try await Task.sleep(for: .milliseconds(5))
                let flushViolations = await disk.flushBarrierViolations
                let invalidations = await disk.cacheInvalidations
                let staleRejections = await disk.staleGenerationRejections
                let totalErrors = verifyErrors + flushViolations + (invalidations > 0 ? 0 : 1) + (staleRejections > 0 ? 0 : 1)

                let el = max(0.000_001, Date().timeIntervalSince(t0))
                let resAfter = ProcessResourceSnapshot.capture()
                let userDelta = max(0, resAfter.userCPUMs - resBefore.userCPUMs)
                let sysDelta = max(0, resAfter.systemCPUMs - resBefore.systemCPUMs)
                let cpuPct = ((userDelta + sysDelta) / (el * 1000.0)) * 100.0
                let snap = telemetry.snapshot(
                    sessionID: "stability-r\(r)",
                    targetIQN: "iqn.2026-11.io.wangan.xvolume.sim:stability",
                    lun: 0,
                    schedulerPolicy: "range-ordered",
                    connectionGeneration: newGen,
                    writeThroughEnabled: true
                )

                let caseResult = StabilityCaseResult(
                    round: r,
                    testCase: "all_invariants_combined",
                    passed: totalErrors == 0,
                    errorCount: totalErrors,
                    elapsedSeconds: (el * 10000.0).rounded() / 10000.0,
                    throughputMBps: ((Double(movedBytes) / el / 1_000_000.0) * 1000.0).rounded() / 1000.0,
                    cpuUtilizationPercent: (cpuPct * 100.0).rounded() / 100.0,
                    maxRSSMiB: resAfter.maxRSSMiB,
                    details: [
                        "dataChecksumVerifyErrors": "\(verifyErrors)",
                        "flushBarrierViolations": "\(flushViolations)",
                        "cacheInvalidationsOnFault": "\(invalidations)",
                        "staleGenerationRejections": "\(staleRejections)",
                        "finalConnectionGeneration": "\(newGen)"
                    ],
                    telemetry: snap
                )
                allResults.append(caseResult)
                let p50 = snap.scsiWriteCompletionLatencyMs.p50Ms
                let p99 = snap.scsiWriteCompletionLatencyMs.p99Ms
                let rmw = snap.cacheAndRMW.partialBlockRMWCount
                let hits = snap.cacheAndRMW.cacheHitCount
                print("[Round \(r)] stability-bench: passed=\(caseResult.passed) errors=\(totalErrors) MB/s=\(caseResult.throughputMBps) p50=\(p50)ms p99=\(p99)ms RMW=\(rmw) cacheHits=\(hits) invalidations=\(invalidations) staleRejected=\(staleRejections)")
            }
        }

        let totalErr = allResults.reduce(0) { $0 + $1.errorCount }
        let matrixReport = StabilityMatrixReport(
            schemaVersion: BenchmarkRunReport.currentSchemaVersion,
            generatedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            rounds: max(1, rounds),
            allPassed: totalErr == 0,
            totalErrorCount: totalErr,
            results: allResults
        )
        if let jsonOutput {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(matrixReport)
            try data.write(to: URL(fileURLWithPath: jsonOutput))
        }
        if totalErr > 0 {
            throw ExitCode(2)
        }
    }
}

struct ReadBench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read-bench",
        abstract: "Raw iSCSI read benchmark (sequential/random, queue depth, maxTransfer, JSON output)."
    )

    @OptionGroup var options: GlobalOptions

    @Option(help: "Target IQN to log into.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Option(help: "Megabytes to read.")
    var megabytes: Int = 512

    @Option(help: "Request size in bytes (e.g. 4096 for 4 KiB or 1048576 for 1 MiB).")
    var chunk: Int = 1 << 20

    @Option(help: "Starting offset in megabytes (skip cached regions).")
    var offsetMB: Int = 0

    @Option(help: """
        Commands to keep outstanding at once. 1 issues one read, waits for it, \
        then issues the next — which leaves the link idle for a whole round \
        trip every time.
        """)
    var queueDepth: Int = 1

    @Option(help: """
        Cap on a single SCSI command, which is a different thing from --chunk: \
        a request larger than this is split into several commands issued \
        together. Defaults to what the daemon uses. Set it equal to --chunk to \
        measure one command per request, which is how the large-command cliff \
        in docs/queue-depth.md was found.
        """)
    var maxTransfer: Int = 256 << 10

    @Option(help: "I/O access pattern: sequential or random.")
    var pattern: BenchPattern = .sequential

    @Option(help: "Scheduler policy: standard or range-ordered.")
    var scheduler: BenchSchedulerOption = .standard

    @Flag(help: "Verify read payloads match deterministic pattern written by write-bench with matching --seed.")
    var verify: Bool = false

    @Flag(help: "Pre-read a non-destructive baseline snapshot of 100% of unique plan offsets before timing, and verify every subsequent read byte-for-byte.")
    var verifyBaseline: Bool = false

    @Option(help: "Deterministic PRNG seed for random offset generation and optional verification.")
    var seed: UInt64 = 0x2026_1107

    @Option(help: "Window size in MiB for random I/O offsets.")
    var windowMiB: Int = 256

    @Option(help: "Run continuously for at least this many seconds (cycles through the I/O plan until the duration elapses).")
    var durationSeconds: Double?

    @Option(help: "Write structured benchmark + telemetry JSON report to this path.")
    var jsonOutput: String?

    func run() async throws {
        #if canImport(Network)
        guard lun <= 16383 else {
            throw ValidationError("--lun must be in 0...16383")
        }
        guard queueDepth >= 1 else {
            throw ValidationError("--queue-depth must be at least 1")
        }
        guard megabytes > 0, chunk > 0, maxTransfer > 0, offsetMB >= 0, windowMiB > 0 else {
            throw ValidationError("--megabytes, --chunk, --max-transfer, --window-mib must be positive and --offset-mb non-negative")
        }
        let effectiveMaxTransfer = min(maxTransfer, max(4096, chunk))
        var config = LoginConfig(
            initiatorName: options.initiator,
            sessionType: .normal,
            targetName: target,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        config.desired.offerDigests = true
        let session = options.session(config)
        let login = try await session.activate()
        let device = ISCSIBlockDevice(
            session: session,
            lun: lun,
            maxTransferBytes: effectiveMaxTransfer,
            schedulerPolicy: scheduler.policy
        )
        let identity = try await device.probeDeviceIdentity(targetIQN: target)
        let wce = try? await device.writeCacheEnabled()
        let blockSize = Int(identity.blockSize)
        let capacity = identity.capacityBytes
        let params = login.parameters
        print("capacity \(capacity / 1_048_576) MiB, blockSize \(blockSize), "
              + "pattern \(pattern.rawValue), scheduler \(scheduler.rawValue), "
              + "chunk \(chunk), maxTransfer \(effectiveMaxTransfer), queueDepth \(queueDepth)")

        let baseOffset = UInt64(offsetMB) * 1_048_576
        let plan = buildIOPlan(
            pattern: pattern,
            seed: seed,
            startOffset: baseOffset,
            totalBytes: megabytes * 1_048_576,
            requestBytes: chunk,
            blockSize: blockSize,
            capacity: capacity,
            randomWindowMiB: windowMiB
        )
        guard !plan.isEmpty else {
            try? await session.logout()
            throw ValidationError("Empty I/O plan for offsetMB=\(offsetMB), megabytes=\(megabytes)")
        }

        let alignedChunk = plan[0].length
        let basePayload = verify ? makeDeterministicPattern(seed: seed, offset: 0, length: alignedChunk) : Data()
        var preReadSnapshots: [UInt64: Data] = [:]
        var preReadBytes = 0
        if verifyBaseline {
            for req in plan {
                if preReadSnapshots[req.offset] != nil { continue }
                let snap = try await device.read(offset: req.offset, length: req.length)
                preReadSnapshots[req.offset] = snap
                preReadBytes += snap.count
            }
        }
        let baselineSnapshots = preReadSnapshots
        let baselineSnapshotBytes = preReadBytes
        let useVerifySeed = verify
        let useVerifyBaseline = verifyBaseline
        @Sendable func expectedForOffset(_ off: UInt64, _ len: Int) -> Data? {
            if useVerifyBaseline {
                return baselineSnapshots[off]
            }
            guard useVerifySeed else { return nil }
            var copy = basePayload.prefix(len)
            let tag = off.bigEndian
            withUnsafeBytes(of: tag) { raw in
                if copy.count >= 8 {
                    copy.replaceSubrange(0..<8, with: raw)
                }
            }
            return Data(copy)
        }

        device.telemetry.reset()
        let resBefore = ProcessResourceSnapshot.capture()
        let start = Date()
        var moved = 0
        var verifyErrors = 0
        var completedRequests = 0
        var verifiedRequests = 0
        var verifiedBytes = 0
        let targetDuration = durationSeconds

        if queueDepth == 1 {
            var idx = 0
            while true {
                if let targetDuration, targetDuration > 0 {
                    if idx > 0 && Date().timeIntervalSince(start) >= targetDuration {
                        break
                    }
                } else if idx >= plan.count {
                    break
                }
                let request = plan[idx % plan.count]
                idx += 1
                let data = try await device.read(offset: request.offset, length: request.length)
                moved += data.count
                completedRequests += 1
                if let expected = expectedForOffset(request.offset, request.length) {
                    verifiedRequests += 1
                    verifiedBytes += data.count
                    if data != expected {
                        verifyErrors += 1
                    }
                } else if useVerifySeed || useVerifyBaseline {
                    verifyErrors += 1
                }
            }
        } else {
            let outcome = try await withThrowingTaskGroup(of: (Int, Int, Int, Int).self) { group in
                var issued = 0
                var totalBytes = 0
                var totalErrors = 0
                var totalCompleted = 0
                var totalVerifiedReqs = 0
                var totalVerifiedBytes = 0
                let initialBatch = (targetDuration != nil && targetDuration! > 0)
                    ? queueDepth
                    : min(queueDepth, plan.count)
                for _ in 0 ..< initialBatch {
                    let request = plan[issued % plan.count]
                    issued += 1
                    group.addTask {
                        let data = try await device.read(offset: request.offset, length: request.length)
                        if let expected = expectedForOffset(request.offset, request.length) {
                            let err = (data != expected) ? 1 : 0
                            return (data.count, err, 1, data.count)
                        } else if useVerifySeed || useVerifyBaseline {
                            return (data.count, 1, 0, 0)
                        } else {
                            return (data.count, 0, 0, 0)
                        }
                    }
                }
                while let (doneBytes, errCount, verReq, verBytes) = try await group.next() {
                    totalBytes += doneBytes
                    totalErrors += errCount
                    totalCompleted += 1
                    totalVerifiedReqs += verReq
                    totalVerifiedBytes += verBytes
                    let keepIssuing: Bool
                    if let targetDuration, targetDuration > 0 {
                        keepIssuing = Date().timeIntervalSince(start) < targetDuration
                    } else {
                        keepIssuing = issued < plan.count
                    }
                    guard keepIssuing else { continue }
                    let request = plan[issued % plan.count]
                    issued += 1
                    group.addTask {
                        let data = try await device.read(offset: request.offset, length: request.length)
                        if let expected = expectedForOffset(request.offset, request.length) {
                            let err = (data != expected) ? 1 : 0
                            return (data.count, err, 1, data.count)
                        } else if useVerifySeed || useVerifyBaseline {
                            return (data.count, 1, 0, 0)
                        } else {
                            return (data.count, 0, 0, 0)
                        }
                    }
                }
                return (totalBytes, totalErrors, totalCompleted, totalVerifiedReqs, totalVerifiedBytes)
            }
            moved = outcome.0
            verifyErrors = outcome.1
            completedRequests = outcome.2
            verifiedRequests = outcome.3
            verifiedBytes = outcome.4
        }
        let el = max(0.000_001, Date().timeIntervalSince(start))
        let resAfter = ProcessResourceSnapshot.capture()
        let telemetryReport = await device.telemetryReport(targetIQN: target)

        let mbps = Double(moved) / el / 1_000_000.0
        let mibps = Double(moved) / el / 1_048_576.0
        let iops = Double(max(1, completedRequests)) / el
        let userDelta = max(0, resAfter.userCPUMs - resBefore.userCPUMs)
        let sysDelta = max(0, resAfter.systemCPUMs - resBefore.systemCPUMs)
        let cpuPct = ((userDelta + sysDelta) / (el * 1000.0)) * 100.0
        let coverageRatio = completedRequests > 0 ? Double(verifiedRequests) / Double(completedRequests) : 0.0
        let fullVerified = (verify || verifyBaseline)
            && completedRequests > 0
            && verifiedRequests == completedRequests
            && verifiedBytes == moved
            && verifyErrors == 0

        print(String(
            format: "read %.2f MiB in %.2fs = %.2f MB/s (%.2f MiB/s, %.1f IOPS, req_p50=%.2fms, req_p99=%.2fms, scsi_p50=%.2fms, scsi_p99=%.2fms, sched_p99=%.2fms, verified=%d/%d [%.1f%%], errors=%d)",
            Double(moved) / 1_048_576.0,
            el,
            mbps,
            mibps,
            iops,
            telemetryReport.requestReadLatencyMs.p50Ms,
            telemetryReport.requestReadLatencyMs.p99Ms,
            telemetryReport.scsiReadCompletionLatencyMs.p50Ms,
            telemetryReport.scsiReadCompletionLatencyMs.p50Ms >= 0 ? telemetryReport.scsiReadCompletionLatencyMs.p99Ms : 0,
            telemetryReport.schedulerWaitLatencyMs.p99Ms,
            verifiedRequests,
            completedRequests,
            coverageRatio * 100.0,
            verifyErrors
        ))

        if let jsonOutput {
            let policyDesc: String
            if verifyBaseline {
                policyDesc = "read-only (100% working-set baseline-byte-verified: \(baselineSnapshots.count) unique offsets / \(baselineSnapshotBytes) B, \(verifiedRequests)/\(completedRequests) requests)"
            } else if verify {
                policyDesc = "read-only (seed-byte-verified \(verifiedRequests)/\(completedRequests) requests)"
            } else {
                policyDesc = "read-only"
            }
            let negParams = BenchmarkNegotiatedParams(
                firstBurstLength: Int(params.firstBurstLength),
                maxBurstLength: Int(params.maxBurstLength),
                targetMaxRecvDataSegmentLength: Int(params.targetMaxRecvDataSegmentLength),
                initiatorMaxRecvDataSegmentLength: Int(params.initiatorMaxRecvDataSegmentLength),
                immediateData: params.immediateData,
                initialR2T: params.initialR2T,
                headerDigest: "\(params.headerDigest)",
                dataDigest: "\(params.dataDigest)"
            )
            let report = BenchmarkRunReport(
                schemaVersion: BenchmarkRunReport.currentSchemaVersion,
                operation: "read",
                pattern: pattern.rawValue,
                scheduler: scheduler.rawValue,
                host: options.host,
                port: options.port,
                targetIQN: target,
                lun: lun,
                blockSize: blockSize,
                capacityBytes: capacity,
                requestBytes: alignedChunk,
                maxTransferBytes: effectiveMaxTransfer,
                queueDepth: queueDepth,
                fuaEnabled: false,
                targetWriteCacheEnabled: wce ?? nil,
                persistencePolicyDescription: policyDesc,
                totalBytesMoved: moved,
                elapsedSeconds: (el * 10000.0).rounded() / 10000.0,
                throughputMBps: (mbps * 1000.0).rounded() / 1000.0,
                throughputMiBps: (mibps * 1000.0).rounded() / 1000.0,
                iops: (iops * 1000.0 > 0 ? (iops * 100.0).rounded() / 100.0 : 0.0),
                completedRequests: completedRequests,
                verifiedRequests: verifiedRequests,
                verifiedBytes: verifiedBytes,
                verificationCoverageRatio: (coverageRatio * 10000.0).rounded() / 10000.0,
                verified: fullVerified,
                verifyErrorCount: verifyErrors,
                cpuUserDeltaMs: (userDelta * 100.0).rounded() / 100.0,
                cpuSystemDeltaMs: (sysDelta * 100.0).rounded() / 100.0,
                cpuUtilizationPercent: (cpuPct * 100.0).rounded() / 100.0,
                maxRSSBytes: resAfter.maxRSSBytes,
                maxRSSMiB: resAfter.maxRSSMiB,
                deviceIdentity: identity,
                negotiatedParameters: negParams,
                telemetry: telemetryReport
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: jsonOutput))
        }

        try await session.logout()
        if (verify || verifyBaseline) && (!fullVerified || verifyErrors > 0) {
            throw ExitCode(1)
        }
        #else
        print("requires macOS")
        #endif
    }
}


struct Wipe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Zero the partition-table regions of a scratch LUN so macOS sees a blank disk. DESTRUCTIVE."
    )

    @OptionGroup var options: GlobalOptions

    @Option(help: "Target IQN to log into.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Option(help: "MiB to zero at the start of the LUN (GPT + filesystem superblocks).")
    var headMiB: Int = 16

    @Option(help: "MiB to zero at the end of the LUN (backup GPT).")
    var tailMiB: Int = 1

    func run() async throws {
        #if canImport(Network)
        guard lun <= 16383 else {
            throw ValidationError("--lun must be in 0...16383 (SAM-5 flat/peripheral LUN limit)")
        }
        guard headMiB >= 0, tailMiB >= 0 else {
            throw ValidationError("--head-mib and --tail-mib must be non-negative")
        }
        #if canImport(Darwin)
        try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
        #endif
        let config = LoginConfig(
            initiatorName: options.initiator,
            sessionType: .normal,
            targetName: target,
            chap: try options.credentials(),
            trace: options.authTrace
        )
        let (connection, _) = try await options.login(config)

        let lunAddress = SCSITask.lunField(lun)
        do {
            // A fresh I_T nexus answers its first non-INQUIRY command with UNIT
            // ATTENTION (6/29/00, power-on/reset); absorb it and retry.
            func checked(_ task: SCSITask) async throws -> SCSITaskResult {
                for _ in 0 ..< 3 {
                    let result = try await connection.execute(task)
                    if result.isGood { return result }
                    let sense = result.sense.flatMap(SenseData.init)
                    if sense?.key == 0x06 { continue }
                    throw ValidationError("SCSI error: status \(result.status), sense \(sense.map(String.init(describing:)) ?? "none")")
                }
                throw ValidationError("persistent UNIT ATTENTION")
            }

            let capacity = try await checked(SCSITask(
                lun: lunAddress, cdb: CDB.readCapacity16(), direction: .read(expectedLength: 32)
            ))
            // The daemon's validated parse, which guards the trapping
            // `lastLBA + 1` and the division by an unchecked zero block size.
            let (blockSize, blockCount) = try ISCSIBlockDevice
                .geometry(fromReadCapacity16: capacity.data)
            print("LUN: \(blockCount) x \(blockSize)-byte blocks")

            // 256 KiB per WRITE(16) keeps each burst well inside any negotiated
            // MaxBurstLength while still finishing a 17 MiB wipe in ~70 commands.
            let chunkBlocks = max(1, (256 * 1024) / blockSize)
            let zeros = Data(count: chunkBlocks * blockSize)

            func zero(range: Range<UInt64>, label: String) async throws {
                var lba = range.lowerBound
                while lba < range.upperBound {
                    let blocks = min(UInt64(chunkBlocks), range.upperBound - lba)
                    let chunk = blocks == UInt64(chunkBlocks) ? zeros : Data(count: Int(blocks) * blockSize)
                    _ = try await checked(SCSITask(
                        lun: lunAddress,
                        cdb: CDB.write16(lba: lba, blocks: UInt32(blocks)),
                        direction: .write(chunk)
                    ))
                    lba += blocks
                }
                print("  zeroed \(label): LBA \(range.lowerBound) ..< \(range.upperBound)")
            }

            let headBytes = UInt64(headMiB).multipliedReportingOverflow(by: 1_048_576)
            let headBlocks = headBytes.overflow ? blockCount : min(blockCount, headBytes.partialValue / UInt64(blockSize))
            try await zero(range: 0 ..< headBlocks, label: "head")
            let tailBytes = UInt64(tailMiB).multipliedReportingOverflow(by: 1_048_576)
            let tailBlocks = tailBytes.overflow ? blockCount : min(blockCount, tailBytes.partialValue / UInt64(blockSize))
            if tailBlocks > 0 && blockCount > headBlocks {
                let start = max(headBlocks, blockCount - tailBlocks)
                try await zero(range: start ..< blockCount, label: "tail")
            }

            _ = try await checked(SCSITask(lun: lunAddress, cdb: CDB.synchronizeCache16()))
        } catch {
            _ = try? await connection.logout()
            await connection.close()
            throw error
        }
        _ = try await connection.logout()
        print("Wipe complete; the LUN now presents as a blank disk.")
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }
}

// MARK: dext

/// Read the dext's task counters straight out of the driver. During a wedge
/// `log show` hangs and logd loses the window, but bare ssh keeps working —
/// this is the channel that still answers "was every task completed" and
/// "is the dext watchdog alive".
#if XVOLUME_DRIVERKIT  // DriverKit virtual SCSI HBA — see DextBridge.swift
struct DextCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dext",
        abstract: "DriverKit virtual SCSI HBA operations.",
        subcommands: DextCommand.enabledSubcommands
    )

    static var enabledSubcommands: [any ParsableCommand.Type] {
        var commands: [any ParsableCommand.Type] = [DextAttach.self, DextStatsCommand.self]
        #if XVOLUME_DRIVERKIT_STANDALONE
        commands.append(DextMemoryProbe.self)
        #endif
        return commands
    }
}

struct DextStatsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stats",
        abstract: "Read the dext's task counters (works while the device is wedged)."
    )

    @Option(help: "Sample twice, this many seconds apart, to show the watchdog tick advancing.")
    var interval: Double = 0

    func run() async throws {
        #if canImport(IOKit)
        let reader = try DextStatisticsReader()
        defer { reader.close() }

        // Built in pieces: as one interpolated expression the type checker
        // gives up on it ("unable to type-check in reasonable time").
        func dump(_ s: DextStats, label: String) {
            var line = "\(label): parked=\(s.parked)"
            line += " full=\(s.parkFull)"
            line += " fetched=\(s.fetched)"
            line += " completed=\(s.completed)"
            line += " wdFail=\(s.watchdogFail)"
            line += " aborted=\(s.aborted)"
            line += " zLate=\(s.zombieLate)"
            line += " zExpired=\(s.zombieExpired)"
            line += " inflight=\(s.inflight)"
            line += " zombies=\(s.zombies)"
            line += " tick=\(s.watchdogTick)"
            line += " truncated=\(s.truncated)"
            print(line)
        }

        let first = try reader.stats()
        dump(first, label: "stats")

        if interval > 0 {
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            let second = try reader.stats()
            dump(second, label: "stats")
            // A tick that does not advance means the dext's watchdog thread is
            // not running — which is exactly what a stopped LOG heartbeat could
            // never distinguish from logging having died.
            let advanced = second.watchdogTick > first.watchdogTick
            print(advanced
                ? "watchdog: ALIVE (tick advanced \(first.watchdogTick) -> \(second.watchdogTick))"
                : "watchdog: STALLED (tick stuck at \(first.watchdogTick))")
            let outstanding = second.fetched &- second.completed
            print("outstanding (fetched - completed): \(outstanding)")
        }
        #else
        print("xvolctl dext stats requires IOKit (macOS).")
        #endif
    }
}

#if XVOLUME_DRIVERKIT_STANDALONE
struct DextMemoryProbe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memory-probe",
        abstract: "Validate authorized user-client memory mapping without a NAS connection or LUN publication."
    )
    func run() async throws {
        let bridge = DextBridge()
        try await bridge.open()
        do {
            let bytes = await bridge.arenaSize
            guard bytes >= DextWireABI.dataRegionBytes else {
                throw ValidationError("Driver payload arena is smaller than the wire contract")
            }
            let stats = try await bridge.stats()
            print("bundle=\(DextWireABI.dextBundleID) mappedBytes=\(bytes) inflight=\(stats.inflight) NASConnected=false LUNPublished=false")
            await bridge.close()
        } catch {
            await bridge.close()
            throw error
        }
    }
}
#endif

struct DextAttach: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach",
        abstract: "Log in and serve the LUN to the DriverKit dext as a real block device."
    )

    @Option(help: "Target portal host (IP or DNS name).")
    var portal: String

    @Option(help: "Target portal TCP port.")
    var port: UInt16 = 3260

    @Option(help: "Target IQN to log into.")
    var target: String

    @Option(help: "LUN number.")
    var lun: UInt64 = 0

    @Option(help: "Initiator IQN.")
    var initiator = IQN.defaultInitiatorName(
        hostIdentifier: Host.current().localizedName ?? "mac"
    )

    @Option(help: "CHAP username.")
    var chapUser: String?

    @Option(help: ArgumentHelp("File containing the CHAP secret.",
                               discussion: "Or set $XVOLUME_CHAP_SECRET."))
    var chapSecretFile: String?

    @Option(help: "Mutual CHAP username (target authenticates to us).")
    var mutualUser: String?

    @Option(help: ArgumentHelp("File containing the mutual CHAP secret.",
                               discussion: "Or set $XVOLUME_MUTUAL_SECRET."))
    var mutualSecretFile: String?

    @Flag(help: "Trace every PDU on the wire to stderr.")
    var debug = false

    @Flag(help: "Escalate automatically to forced unmount on first signal if a mounted volume on this LUN remains busy after polite unmount retries.")
    var forceUnmountOnExit = false

    #if XVOLUME_DRIVERKIT_STANDALONE
    @Flag(help: "Confirm that the target LUN has been cleanly detached from every other frontend/host.")
    var offlineLunVerified = false

    @Option(help: "Optional safety check requiring the target LUN capacity in GiB to match before publishing.")
    var expectedSizeGiB: UInt64?

    @Flag(help: "Permit Disk Arbitration APFS automounts after separate raw I/O and authorization validation.")
    var allowApfsAutomount = false

    @Flag(name: .customLong("allow-27-2-compat"),
          help: "Permit macOS 27.0–27.2 runs when paired with an opt-in 27.2-databuffer DriverKit dext.")
    var allow27_2Compat = false

    @Flag(name: .customLong("allow-baremetal-27-2-bounce4k"),
          help: "Permit bare-metal macOS 27.0–27.2 APFS automount only after verifying live IORegistry <= 4096 B single-segment bounce-aligned controller constraints.")
    var allowBaremetal272Bounce4K = false

    @Flag(help: "Enable bounded sequential FUA write coalescing in DaemonCore for comparison runs.")
    var optimizeSequentialWrites = false
    #endif

    /// Credentials, or nil when no CHAP user was given. Throws rather than
    /// substituting an empty secret — a missing secret (e.g. `sudo` stripping
    /// the environment) would otherwise produce a well-formed exchange over
    /// `MD5(id ‖ "" ‖ challenge)`. Deliberately no `--chap-secret` option:
    /// see `readSecret`.
    func credentials() throws -> CHAP.Credentials? {
        guard let user = chapUser else { return nil }
        let secret = try readSecret(file: chapSecretFile,
                                    env: "XVOLUME_CHAP_SECRET",
                                    label: "CHAP secret")
        let mutual = mutualUser == nil ? nil
            : try readSecret(file: mutualSecretFile,
                             env: "XVOLUME_MUTUAL_SECRET",
                             label: "mutual CHAP secret")
        return try CHAP.Credentials.validated(name: user, secret: secret,
                                              mutualName: mutualUser,
                                              mutualSecret: mutual)
    }

    func run() async throws {
        #if canImport(IOKit) && canImport(Network)
        guard lun <= 16383 else {
            throw ValidationError("--lun must be in 0...16383")
        }
        // Before acquiring a lease, opening a UserClient or connecting to NAS.
        // Shipping builds never bypass < 27.3; standalone DriverKit CLI builds require
        // an explicit compatibility flag AND an opt-in 27.2-databuffer dext build.
        #if XVOLUME_DRIVERKIT_STANDALONE
        try DriverKitSafetyPolicy.requireSupportedHost(
            allowExplicit27_2Host: allow27_2Compat,
            allowApfsAutomount: allowApfsAutomount,
            allowBareMetal27_2Bounce4K: allowBaremetal272Bounce4K
        )
        if allowBaremetal272Bounce4K {
            let verifiedConstraints = try DriverKitStandaloneLease.requireControllerBounce4KConstraints()
            print("  CONTROLLER CONSTRAINTS VERIFIED: \(verifiedConstraints)")
        }
        guard offlineLunVerified else {
            throw ValidationError("Standalone DriverKit publication requires --offline-lun-verified after clean, exclusive FSKit handoff")
        }
        let standaloneLease = try DriverKitStandaloneLease(target: target, lun: lun,
                                                           allowAutomount: allowApfsAutomount)
        defer { standaloneLease.close() }
        #else
        try DriverKitSafetyPolicy.requireSupportedHost()
        #if canImport(Darwin)
        try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
        #endif
        #endif
        // DextBridge performs zero-wait 256 KiB batch coalescing, range-ordered
        // admission, and 128-slot pipelined dispatch directly against ISCSIBlockDevice
        // without mounting FSKit's single-actor IOScheduler queue.
        #if XVOLUME_DRIVERKIT_STANDALONE
        if optimizeSequentialWrites {
            print("  NOTE: dext attach uses DextBridge native 256 KiB coalescing (128 slots); bypassing FSKit IOScheduler.")
        }
        #endif
        let effectiveOptimizeSequentialWrites = false
        let sequentialWriteMaxInFlight: Int? = nil
        let trace = debug
        let label = portal
        // DriverKit SCSI frontends receive up to 121 concurrent tasks
        // per LUN from IOSCSIBlockCommandsDevice (up to 4 KiB per task on 27.2
        // bounce hosts). Match the 128-slot command pool so tasks never age out
        // in kSlotParked behind an 8-slot FSKit admission cap, and enforce a
        // strictly monotonic 4-layer timeout hierarchy:
        //   ISCSISession (25s) < DextBridge (28s) < XNU IOSCSIBlockCommandsDevice (30s)
        //   < xVolumeDext safety-net watchdog (~34s).
        var driverKitSessionPolicy = SessionPolicy()
        driverKitSessionPolicy.taskTimeout = .seconds(25)
        let driverKitStorageConfig = BlockStorageEngineConfig(
            maxInFlightRequests: 128,
            maxInFlightBytes: 16 * 1024 * 1024,
            maxBufferedBytes: 32 * 1024 * 1024,
            enableReadCache: false
        )
        let core = DaemonCore(
            initiatorName: initiator,
            policy: driverKitSessionPolicy,
            storageEngineConfig: driverKitStorageConfig
        ) { host, port, _ in
            let tcp = try await NetworkTransport.connect(host: host, port: port)
            return trace ? TracingTransport(tcp, label: label) : tcp
        }

        let handle = try await core.login(
            host: portal, port: port, targetIQN: target, lun: lun, chap: try credentials(),
            optimizeSequentialWrites: effectiveOptimizeSequentialWrites,
            sequentialWriteMaxInFlightCommands: sequentialWriteMaxInFlight
        )
        print("Logged in to \(target) LUN \(lun). Session=\(handle)")

        do {
            let (blockSize, blockCount) = try await core.capacity(handle)
            let bytes = blockCount * UInt64(blockSize)
            #if XVOLUME_DRIVERKIT_STANDALONE
            if let expectedSizeGiB {
                guard bytes == expectedSizeGiB * 1_073_741_824 else {
                    throw ValidationError("Target LUN size (\(bytes) bytes) does not match --expected-size-gib \(expectedSizeGiB)")
                }
            }
            #endif
            #if canImport(Darwin)
            try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
            #endif
            print("  CAPACITY: \(blockCount) blocks × \(blockSize) bytes = \(bytes / 1_048_576) MiB "
                + "(\(String(format: "%.2f", Double(bytes) / 1_073_741_824)) GiB)")

            let bridge = DextBridge(maxInFlight: 128, taskTimeout: .seconds(28))
            do {
                try await bridge.open()
            } catch {
                print("Cannot open the dext user client: \(error)")
                print("  Is the dext loaded? Check `systemextensionsctl list`.")
                throw ExitCode(1)
            }

            // Ctrl-C / SIGTERM / SIGHUP MUST be armed BEFORE publishing Target 0
            // so a signal arriving during Target 0 creation/probe unwinds cleanly
            // instead of killing the process with an orphan published LUN.
            #if XVOLUME_DRIVERKIT_STANDALONE && canImport(DiskArbitration)
            let pumpCoordinator = DriverKitPumpCoordinator(
                bridge: bridge,
                handle: handle,
                core: core,
                blockSize: Int(blockSize),
                blockCount: blockCount
            )
            let barrierMonitorBox = OSAllocatedUnfairLock<(task: Task<Void, Never>?, cancelled: Bool)>(
                initialState: (nil, false)
            )
            let shutdownCoordinator = DextPreDetachUnmountCoordinator(
                forceUnmountOnExit: forceUnmountOnExit,
                setMountDissent: { [standaloneLease] armed in
                    await standaloneLease.setShutdownMountDissent(armed)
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
                    try? await core.flush(handle)
                },
                unpublishTarget: {
                    try? await bridge.unpublish()
                    _ = await DextControllerMountInspector.waitForControllerTargetAbsent(
                        serverBundleID: DextWireABI.dextBundleID,
                        timeout: .seconds(3)
                    )
                }
            )
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            interrupts.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sigint) }
            }
            interrupts.resume()
            let terminations = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            terminations.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sigterm) }
            }
            terminations.resume()
            let hangups = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
            hangups.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sighup) }
            }
            hangups.resume()
            defer {
                interrupts.cancel()
                terminations.cancel()
                hangups.cancel()
            }

            do {
                try await pumpCoordinator.start()
            } catch {
                try? await bridge.unpublish()
                await bridge.close()
                throw error
            }
            // Start fail-closed in writeThrough (per-command FUA=1). Relax to
            // barrier-managed write cache ONLY after live IORegistry confirms
            // Removable=false, WriteCacheState=true, and Errors(Read)==0 on this
            // controller's child peripheral/media nodes. If macOS 27.2 rejects
            // AppleAPFSContainerScheme::probe's 1536-byte kalloc buffer pre-IORPC
            // (Errors(Read) > 0 with 0 dext/daemon task errors and no attached
            // APFS container), cleanly drain pump + bounce Target 0 up to 4 times.
            let maxProbeReadRetries = 4
            let barrierMonitor = Task {
                for attempt in 0...maxProbeReadRetries {
                    let check = await DriverKitStandaloneLease.waitForKernelWriteCacheBarrierState(
                        expectedSizeBytes: bytes,
                        timeout: .seconds(5)
                    )
                    guard !Task.isCancelled else { return }
                    switch check {
                    case .verified(let summary):
                        do {
                            try await core.enableBarrierManagedWriteCache(handle)
                            print("  WRITE CACHE BARRIER VERIFIED: \(summary) -> barrier-managed mode enabled")
                            fflush(stdout)
                        } catch {
                            print("  WRITE CACHE BARRIER STAYING FAIL-CLOSED (FUA=1): \(error)")
                            fflush(stdout)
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
                        let activeMounts = DextControllerMountInspector.mountedVolumes(
                            serverBundleID: DextWireABI.dextBundleID
                        )
                        guard attempt < maxProbeReadRetries,
                              dextErrorsClean,
                              daemonFailuresClean,
                              activeMounts.isEmpty else {
                            print("  WRITE CACHE BARRIER NOT VERIFIED (probe read error; attempt=\(attempt)/\(maxProbeReadRetries) dextClean=\(dextErrorsClean) daemonClean=\(daemonFailuresClean) activeMounts=\(activeMounts.count) \(summary)) -> staying fail-closed (FUA=1)")
                            fflush(stdout)
                            return
                        }
                        print("  PROBE READ RETRY (\(attempt + 1)/\(maxProbeReadRetries)): kernel pre-IORPC probe read error (Errors(Read)=\(readErrors), dextErrorsDelta=0, daemonFailuresDelta=0; \(summary)) -> draining pump & republishing Target 0")
                        fflush(stdout)
                        do {
                            let republished = try await pumpCoordinator.drainAndRepublishTarget0()
                            guard republished, !Task.isCancelled else { return }
                        } catch {
                            print("  WRITE CACHE BARRIER STAYING FAIL-CLOSED (FUA=1) after republish error: \(error)")
                            fflush(stdout)
                            return
                        }

                    case .timedOut(let summary):
                        print("  WRITE CACHE BARRIER NOT VERIFIED (\(summary)) -> staying fail-closed (FUA=1)")
                        fflush(stdout)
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
            let pumpExitWatcher = Task {
                await pumpCoordinator.waitUntilStopped()
                await shutdownCoordinator.notifyPumpStoppedExternally()
            }

            print("  Attached: servicing SCSI tasks; press Ctrl-C to stop.")
            fflush(stdout)
            let shutdownResult = await shutdownCoordinator.waitUntilFinished()
            pumpExitWatcher.cancel()
            _ = await pumpExitWatcher.value
            barrierMonitor.cancel()
            _ = await barrierMonitor.value
            let abnormalRemainingMounts: [DextControllerOwnedMount]? = {
                if case .pumpExitedUnexpectedly(let remaining) = shutdownResult {
                    return remaining
                }
                return nil
            }()
            #elseif canImport(DiskArbitration)
            let pumpBox = OSAllocatedUnfairLock<(task: Task<Void, Never>?, stopRequested: Bool)>(
                initialState: (nil, false)
            )
            let shutdownCoordinator = DextPreDetachUnmountCoordinator(
                forceUnmountOnExit: forceUnmountOnExit,
                quiesceBeforePumpStop: {
                    _ = await DextControllerMountInspector.waitForControllerTaskQuiescence(
                        statsProvider: { try await bridge.stats() }
                    )
                },
                stopPumpAndDrain: {
                    let task = pumpBox.withLock { state -> Task<Void, Never>? in
                        state.stopRequested = true
                        return state.task
                    }
                    task?.cancel()
                    if let task { await task.value }
                },
                flushAfterPumpDrain: {
                    try? await core.flush(handle)
                },
                unpublishTarget: {
                    try? await bridge.unpublish()
                    _ = await DextControllerMountInspector.waitForControllerTargetAbsent(
                        serverBundleID: DextWireABI.dextBundleID,
                        timeout: .seconds(3)
                    )
                }
            )
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            interrupts.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sigint) }
            }
            interrupts.resume()
            let terminations = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            terminations.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sigterm) }
            }
            terminations.resume()
            let hangups = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
            hangups.setEventHandler {
                Task { await shutdownCoordinator.handleSignal(.sighup) }
            }
            hangups.resume()
            defer {
                interrupts.cancel()
                terminations.cancel()
                hangups.cancel()
            }
            let pump: Task<Void, Never>? = pumpBox.withLock { state -> Task<Void, Never>? in
                guard !state.stopRequested else { return nil }
                let t = Task { await bridge.run(handle: handle, core: core) }
                state.task = t
                return t
            }
            let pumpExitWatcher = Task {
                if let pump {
                    await pump.value
                    await shutdownCoordinator.notifyPumpStoppedExternally()
                }
            }

            print("  Attached: servicing SCSI tasks; press Ctrl-C to stop.")
            fflush(stdout)
            let shutdownResult = await shutdownCoordinator.waitUntilFinished()
            pumpExitWatcher.cancel()
            _ = await pumpExitWatcher.value
            let abnormalRemainingMounts: [DextControllerOwnedMount]? = {
                if case .pumpExitedUnexpectedly(let remaining) = shutdownResult {
                    return remaining
                }
                return nil
            }()
            #else
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let pump = Task { await bridge.run(handle: handle, core: core) }
            let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            interrupts.setEventHandler { pump.cancel() }
            interrupts.resume()
            let terminations = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            terminations.setEventHandler { pump.cancel() }
            terminations.resume()
            let hangups = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
            hangups.setEventHandler { pump.cancel() }
            hangups.resume()

            print("  Attached: servicing SCSI tasks; press Ctrl-C to stop.")
            fflush(stdout)
            await pump.value
            interrupts.cancel()
            terminations.cancel()
            hangups.cancel()
            try? await bridge.unpublish()
            let abnormalRemainingMounts: [DextControllerOwnedMount]? = nil
            #endif

            await bridge.close()
            if let abnormalRemainingMounts {
                let detail = abnormalRemainingMounts.isEmpty
                    ? "no controller volumes mounted"
                    : "remaining mounts: "
                        + abnormalRemainingMounts.map { "\($0.mountPoint) (\($0.bsdName))" }.joined(separator: ", ")
                print("ERROR: dext attach SCSI pump exited unexpectedly (\(detail)).")
                fflush(stdout)
                throw ExitCode(1)
            }
            print("Detached.")
        } catch {
            try? await core.logout(handle)
            throw error
        }

        try await core.logout(handle)
        print("Logged out.")
        #else
        throw ValidationError("IOKit/Network unavailable on this platform — dext attach requires macOS")
        #endif
    }
}

#endif // XVOLUME_DRIVERKIT
