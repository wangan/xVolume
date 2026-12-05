import Darwin
import Foundation

// MARK: - Single-Writer Frontend Exclusivity (FSKit vs DriverKit)

/// Identifies which frontend owns an active block-storage writer claim on a `(targetIQN, lun)` unit.
public enum StorageFrontendKind: String, Sendable, Codable, Equatable {
    case fskit = "fskit"
    case driverKit = "driverkit"
    case daemonSession = "daemon-session"
}

/// Active claim metadata for a `(targetIQN, lun)` unit.
public struct LUNFrontendClaim: Sendable, Codable, Equatable {
    public let targetIQN: String
    public let lun: UInt64
    public let frontend: StorageFrontendKind
    public let ownerID: String
    public let claimedAtNanoseconds: UInt64

    public init(
        targetIQN: String,
        lun: UInt64,
        frontend: StorageFrontendKind,
        ownerID: String,
        claimedAtNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.targetIQN = targetIQN.lowercased()
        self.lun = lun
        self.frontend = frontend
        self.ownerID = ownerID
        self.claimedAtNanoseconds = claimedAtNanoseconds
    }
}

/// Enforces single-writer exclusivity across FSKit and DriverKit
/// so two storage frontends can never concurrently mount or write the same LUN.
public final class LUNExclusiveClaimRegistry: @unchecked Sendable {
    public static let shared = LUNExclusiveClaimRegistry()

    private struct Key: Hashable {
        let targetIQN: String
        let lun: UInt64
    }

    private let lock = NSLock()
    private var claims: [Key: LUNFrontendClaim] = [:]

    public init() {}

    /// Attempt to acquire an exclusive writer claim on `(targetIQN, lun)`.
    /// Succeeds if unclaimed or already held by the same `(frontend, ownerID)`.
    public func acquire(
        targetIQN: String,
        lun: UInt64,
        frontend: StorageFrontendKind,
        ownerID: String
    ) throws -> LUNFrontendClaim {
        let key = Key(targetIQN: targetIQN.lowercased(), lun: lun)
        lock.lock()
        defer { lock.unlock() }
        if let existing = claims[key] {
            if existing.frontend == frontend && existing.ownerID == ownerID {
                return existing
            }
            throw DriverKitControllerError.unitAlreadyClaimed(
                targetIQN: key.targetIQN,
                lun: lun,
                existingFrontend: existing.frontend,
                existingOwnerID: existing.ownerID
            )
        }
        let claim = LUNFrontendClaim(
            targetIQN: key.targetIQN,
            lun: lun,
            frontend: frontend,
            ownerID: ownerID
        )
        claims[key] = claim
        return claim
    }

    /// Release a claim previously acquired by `ownerID`.
    public func release(targetIQN: String, lun: UInt64, ownerID: String) {
        let key = Key(targetIQN: targetIQN.lowercased(), lun: lun)
        lock.lock()
        defer { lock.unlock() }
        if let existing = claims[key], existing.ownerID == ownerID {
            claims.removeValue(forKey: key)
        }
    }

    /// Inspect current claim on `(targetIQN, lun)`.
    public func activeClaim(targetIQN: String, lun: UInt64) -> LUNFrontendClaim? {
        let key = Key(targetIQN: targetIQN.lowercased(), lun: lun)
        lock.lock()
        defer { lock.unlock() }
        return claims[key]
    }

    /// Remove all claims (for testing).
    public func resetAll() {
        lock.lock()
        claims.removeAll()
        lock.unlock()
    }
}

// MARK: - Errors & Wire Constants

public enum DriverKitControllerError: Error, Sendable, Equatable, CustomStringConvertible {
    case unitAlreadyClaimed(
        targetIQN: String,
        lun: UInt64,
        existingFrontend: StorageFrontendKind,
        existingOwnerID: String
    )
    case invalidPageAlignment(pageSize: Int, bufferAddress: UInt64)
    case transferExceedsArena(requestedBytes: Int, maxArenaBytes: Int)
    case arenaNotMapped

    public var description: String {
        switch self {
        case .unitAlreadyClaimed(let iqn, let lun, let frontend, let owner):
            return "LUN \(iqn) unit \(lun) is already claimed by \(frontend.rawValue) (\(owner))"
        case .invalidPageAlignment(let pageSize, let addr):
            return "buffer 0x\(String(addr, radix: 16)) is not aligned to runtime page size \(pageSize)"
        case .transferExceedsArena(let req, let maxBytes):
            return "transfer of \(req) bytes exceeds arena capacity (\(maxBytes) bytes)"
        case .arenaNotMapped:
            return "shared memory arena is not mapped"
        }
    }
}
