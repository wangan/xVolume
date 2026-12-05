//
//  TargetManifestGuard.swift
//  Safety guard for destructive raw-block write benchmarks.
//
//  Requires the target IQN, LUN, capacity in bytes, and SCSI INQUIRY identity
//  (vendor, product, optional revision) to match an explicit write manifest,
//  blocks any caller- or environment-protected production/APFS targets, and
//  refuses raw-block writes when the target LUN is mounted locally.
//

import Darwin
import Foundation

public struct TargetWriteManifest: Codable, Sendable, Equatable {
    public var targetIQN: String
    public var lun: UInt64
    public var expectedCapacityBytes: UInt64
    public var expectedBlockSize: UInt32?
    public var expectedVendor: String
    public var expectedProduct: String
    public var expectedProductRevision: String?
    public var allowRawBlockWrites: Bool

    public init(
        targetIQN: String,
        lun: UInt64,
        expectedCapacityBytes: UInt64,
        expectedBlockSize: UInt32? = nil,
        expectedVendor: String,
        expectedProduct: String,
        expectedProductRevision: String? = nil,
        allowRawBlockWrites: Bool = true
    ) {
        self.targetIQN = targetIQN
        self.lun = lun
        self.expectedCapacityBytes = expectedCapacityBytes
        self.expectedBlockSize = expectedBlockSize
        self.expectedVendor = expectedVendor
        self.expectedProduct = expectedProduct
        self.expectedProductRevision = expectedProductRevision
        self.allowRawBlockWrites = allowRawBlockWrites
    }

    public static func load(from url: URL) throws -> TargetWriteManifest {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(TargetWriteManifest.self, from: data)
    }
}

public struct TargetDeviceIdentity: Codable, Sendable, Equatable {
    public var targetIQN: String
    public var lun: UInt64
    public var capacityBytes: UInt64
    public var blockSize: UInt32
    public var vendor: String
    public var product: String
    public var productRevision: String

    public init(
        targetIQN: String,
        lun: UInt64,
        capacityBytes: UInt64,
        blockSize: UInt32,
        vendor: String,
        product: String,
        productRevision: String
    ) {
        self.targetIQN = targetIQN
        self.lun = lun
        self.capacityBytes = capacityBytes
        self.blockSize = blockSize
        self.vendor = vendor
        self.product = product
        self.productRevision = productRevision
    }

    public static func parseInquiry(_ inquiryData: Data) -> (vendor: String, product: String, revision: String) {
        func slice(_ range: Range<Int>) -> String {
            guard inquiryData.count >= range.upperBound else { return "" }
            let lo = inquiryData.startIndex + range.lowerBound
            let hi = inquiryData.startIndex + range.upperBound
            let sub = inquiryData[lo..<hi]
            let raw = String(decoding: sub, as: UTF8.self)
            return raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        }
        return (
            vendor: slice(8..<16),
            product: slice(16..<32),
            revision: slice(32..<36)
        )
    }
}

public enum TargetManifestGuardError: Error, LocalizedError, Sendable, Equatable {
    case rawBlockWritesDisabledInManifest
    case protectedTargetRefused(targetIQN: String)
    case targetIQNMismatch(expected: String, actual: String)
    case lunMismatch(expected: UInt64, actual: UInt64)
    case capacityMismatch(expected: UInt64, actual: UInt64)
    case blockSizeMismatch(expected: UInt32, actual: UInt32)
    case vendorMismatch(expected: String, actual: String)
    case productMismatch(expected: String, actual: String)
    case revisionMismatch(expected: String, actual: String)
    case targetMountedLocally(mountPoint: String)

    public var errorDescription: String? {
        switch self {
        case .rawBlockWritesDisabledInManifest:
            return "Manifest does not allow destructive raw-block writes (allowRawBlockWrites=false)."
        case .protectedTargetRefused(let iqn):
            return "Refusing raw-block write to protected production/APFS target '\(iqn)'."
        case .targetIQNMismatch(let expected, let actual):
            return "Target IQN mismatch: manifest expects '\(expected)', actual is '\(actual)'."
        case .lunMismatch(let expected, let actual):
            return "Target LUN mismatch: manifest expects \(expected), actual is \(actual)."
        case .capacityMismatch(let expected, let actual):
            return "Capacity mismatch: manifest expects \(expected) bytes, actual is \(actual) bytes."
        case .blockSizeMismatch(let expected, let actual):
            return "Block size mismatch: manifest expects \(expected) bytes, actual is \(actual) bytes."
        case .vendorMismatch(let expected, let actual):
            return "INQUIRY vendor mismatch: manifest expects '\(expected)', actual is '\(actual)'."
        case .productMismatch(let expected, let actual):
            return "INQUIRY product mismatch: manifest expects '\(expected)', actual is '\(actual)'."
        case .revisionMismatch(let expected, let actual):
            return "INQUIRY revision mismatch: manifest expects '\(expected)', actual is '\(actual)'."
        case .targetMountedLocally(let mountPoint):
            return "Refusing raw-block write because the target LUN is currently mounted at '\(mountPoint)'."
        }
    }
}

public enum TargetManifestGuard {
    /// Environment variable holding an optional comma-, semicolon-, or newline-separated
    /// list of protected target IQNs that must never be overwritten by raw-block benchmarks.
    public static let protectedTargetIQNsEnvironmentKey = "XVOLUME_PROTECTED_TARGET_IQNS"

    /// Parse a delimited list of protected target IQNs.
    public static func parseProtectedTargetIQNs(_ raw: String?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return [] }
        return Set(
            raw.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    /// Targets that must never be overwritten by raw-block write benchmarks,
    /// populated from `XVOLUME_PROTECTED_TARGET_IQNS` when set.
    public static var defaultProtectedTargetIQNs: Set<String> {
        parseProtectedTargetIQNs(ProcessInfo.processInfo.environment[protectedTargetIQNsEnvironmentKey])
    }

    public static func currentMountEntries() -> [MountTableEntry] {
        var mntbuf: UnsafeMutablePointer<statfs>?
        let count = Int(getmntinfo(&mntbuf, MNT_NOWAIT))
        guard count > 0, let buf = mntbuf else { return [] }
        var entries: [MountTableEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            var s = buf[i]
            let from = withUnsafePointer(to: &s.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            let on = withUnsafePointer(to: &s.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            entries.append(MountTableEntry(from: from, on: on))
        }
        return entries
    }

    public static func validateWriteAccess(
        manifest: TargetWriteManifest,
        device: TargetDeviceIdentity,
        mountedEntries: [MountTableEntry]? = nil,
        protectedTargetIQNs: Set<String> = defaultProtectedTargetIQNs
    ) throws {
        guard manifest.allowRawBlockWrites else {
            throw TargetManifestGuardError.rawBlockWritesDisabledInManifest
        }

        let normalizedActualIQN = device.targetIQN.lowercased()
        if protectedTargetIQNs.contains(where: { $0.lowercased() == normalizedActualIQN }) {
            throw TargetManifestGuardError.protectedTargetRefused(targetIQN: device.targetIQN)
        }

        guard manifest.targetIQN.caseInsensitiveCompare(device.targetIQN) == .orderedSame else {
            throw TargetManifestGuardError.targetIQNMismatch(
                expected: manifest.targetIQN,
                actual: device.targetIQN
            )
        }

        guard manifest.lun == device.lun else {
            throw TargetManifestGuardError.lunMismatch(expected: manifest.lun, actual: device.lun)
        }

        guard manifest.expectedCapacityBytes == device.capacityBytes else {
            throw TargetManifestGuardError.capacityMismatch(
                expected: manifest.expectedCapacityBytes,
                actual: device.capacityBytes
            )
        }

        if let expectedBS = manifest.expectedBlockSize, expectedBS != device.blockSize {
            throw TargetManifestGuardError.blockSizeMismatch(expected: expectedBS, actual: device.blockSize)
        }

        let expectedVendor = manifest.expectedVendor.trimmingCharacters(in: .whitespacesAndNewlines)
        let actualVendor = device.vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard expectedVendor.caseInsensitiveCompare(actualVendor) == .orderedSame else {
            throw TargetManifestGuardError.vendorMismatch(expected: expectedVendor, actual: actualVendor)
        }

        let expectedProduct = manifest.expectedProduct.trimmingCharacters(in: .whitespacesAndNewlines)
        let actualProduct = device.product.trimmingCharacters(in: .whitespacesAndNewlines)
        guard expectedProduct.caseInsensitiveCompare(actualProduct) == .orderedSame else {
            throw TargetManifestGuardError.productMismatch(expected: expectedProduct, actual: actualProduct)
        }

        if let expectedRev = manifest.expectedProductRevision?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedRev.isEmpty {
            let actualRev = device.productRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            guard expectedRev.caseInsensitiveCompare(actualRev) == .orderedSame else {
                throw TargetManifestGuardError.revisionMismatch(expected: expectedRev, actual: actualRev)
            }
        }

        let mounts = mountedEntries ?? currentMountEntries()
        if let activeMount = mounts.first(where: { entry in
            guard let unit = AutoAttachRun.mountedUnit(entry.from) else { return false }
            return unit.unit == device.lun
                && unit.name.caseInsensitiveCompare(device.targetIQN) == .orderedSame
        }) {
            throw TargetManifestGuardError.targetMountedLocally(mountPoint: activeMount.on)
        }
    }
}
