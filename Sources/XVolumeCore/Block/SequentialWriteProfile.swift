import Foundation

/// Frontend choices are made per target, before mounting its FSKit resource.
/// A compatibility target retains the existing global engine override.
public struct VolumeAttachOptions: Sendable, Equatable {
    public let engine: ImageAttachEngine
    public let queryItems: [URLQueryItem]

    public init(osMajor: Int, engineOverride: String? = nil,
                optimizeSequentialWrites: Bool = false) {
        if optimizeSequentialWrites && osMajor >= ImageAttachEngine.firstWriteThroughMajor {
            engine = .diskImages2
            queryItems = [
                ImageAttachEngine.mountQuery,
                URLQueryItem(name: "reads", value: "async"),
                URLQueryItem(name: "writes", value: "async"),
                // FSKernelCacheCoherencyTypeReadCache keeps 100% of writes uncached in
                // the kernel (every write reaches the extension and target with FUA=1)
                // while allowing DiskImages2 kernel read-ahead and clean read page caching.
                URLQueryItem(name: "cache", value: "readcache"),
            ]
        } else {
            engine = ImageAttachEngine.choose(osMajor: osMajor, override: engineOverride)
            queryItems = engine == .diskImages2 ? [ImageAttachEngine.mountQuery] : []
        }
    }
}

public enum SequentialWriteProfile {
    /// Batches contain only already-queued adjacent writes; no timer delays
    /// admission and no member is acknowledged before the merged command.
    public static let maximumCoalesceBytes = 8 * 1024 * 1024
    public static let defaultMaxInFlightWriteCommands = 1
    public static let defaultMaxInFlightReadCommands = 8
    public static let defaultMaxInFlightBytes = 24 * 1024 * 1024

    public static func transferBytes(reportedMaximum: Int?) -> Int? {
        guard let reportedMaximum, reportedMaximum > 0 else { return nil }
        return min(reportedMaximum, maximumCoalesceBytes)
    }

    public static func schedulerPolicy(
        transferBytes: Int,
        maxInFlightCommands: Int = defaultMaxInFlightWriteCommands,
        maxInFlightReadCommands: Int = defaultMaxInFlightReadCommands
    ) -> IOSchedulerPolicy {
        guard transferBytes >= 2 * 1024 * 1024 else { return .standard }
        let writeCmds = max(1, maxInFlightCommands)
        let readCmds = max(writeCmds, maxInFlightReadCommands)
        return .boundedRangeOrdered(
            maxInFlightCommands: writeCmds,
            maxInFlightReadCommands: readCmds,
            maxInFlightBytes: defaultMaxInFlightBytes,
            maxCoalesceBytes: min(transferBytes, maximumCoalesceBytes)
        )
    }
}
