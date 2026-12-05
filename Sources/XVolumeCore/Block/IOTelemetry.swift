//
//  IOTelemetry.swift
//  Structured, versioned bottleneck observability for iSCSI test sessions.
//
//  Captures request sizes, actual in-flight command/byte concurrency, lock wait,
//  scheduler wait, XPC round-trip duration, end-to-end request latencies,
//  per-command SCSI completion latencies, FUA/Flush counts, cache hits/misses/
//  invalidations, and partial-block RMW ratios. Uses fixed-capacity ring sample
//  windows so long-running daemon sessions have strictly O(1) bounded memory.
//  Payload bytes and authentication credentials are never recorded.
//

import Foundation
import os

public struct LatencyDistribution: Codable, Sendable, Equatable {
    public let sampleCount: Int
    public let minMs: Double
    public let p50Ms: Double
    public let p90Ms: Double
    public let p95Ms: Double
    public let p99Ms: Double
    public let maxMs: Double
    public let meanMs: Double

    public static let empty = LatencyDistribution(
        sampleCount: 0,
        minMs: 0,
        p50Ms: 0,
        p90Ms: 0,
        p95Ms: 0,
        p99Ms: 0,
        maxMs: 0,
        meanMs: 0
    )

    public static func fromNanoseconds(
        _ samples: [UInt64],
        totalSampleCount: Int? = nil,
        sumNanoseconds: Double? = nil,
        minNanoseconds: UInt64? = nil,
        maxNanoseconds: UInt64? = nil
    ) -> LatencyDistribution {
        guard !samples.isEmpty else { return .empty }
        let sorted = samples.sorted()
        let windowCount = sorted.count
        let totalCount = max(windowCount, totalSampleCount ?? windowCount)
        let sumNanos = sumNanoseconds ?? sorted.reduce(0.0) { $0 + Double($1) }
        let minNanos = minNanoseconds ?? sorted[0]
        let maxNanos = maxNanoseconds ?? sorted[windowCount - 1]
        func toMs(_ nanos: Double) -> Double {
            ((nanos / 1_000_000.0) * 1000.0).rounded() / 1000.0
        }
        func percentile(_ p: Double) -> Double {
            if windowCount == 1 { return toMs(Double(sorted[0])) }
            let pos = p * Double(windowCount - 1)
            let lower = Int(pos.rounded(.down))
            let upper = Int(pos.rounded(.up))
            if lower == upper { return toMs(Double(sorted[lower])) }
            let weight = pos - Double(lower)
            let interp = Double(sorted[lower]) * (1.0 - weight) + Double(sorted[upper]) * weight
            return toMs(interp)
        }
        return LatencyDistribution(
            sampleCount: totalCount,
            minMs: toMs(Double(minNanos)),
            p50Ms: percentile(0.50),
            p90Ms: percentile(0.90),
            p95Ms: percentile(0.95),
            p99Ms: percentile(0.99),
            maxMs: toMs(Double(maxNanos)),
            meanMs: toMs(sumNanos / Double(totalCount))
        )
    }
}

public struct RequestSizeSummary: Codable, Sendable, Equatable {
    public let sampleCount: Int
    public let totalBytes: UInt64
    public let minBytes: Int
    public let p50Bytes: Int
    public let p95Bytes: Int
    public let p99Bytes: Int
    public let maxBytes: Int
    public let meanBytes: Double

    public static let empty = RequestSizeSummary(
        sampleCount: 0,
        totalBytes: 0,
        minBytes: 0,
        p50Bytes: 0,
        p95Bytes: 0,
        p99Bytes: 0,
        maxBytes: 0,
        meanBytes: 0
    )

    public static func fromSizes(
        _ sizes: [Int],
        totalSampleCount: Int? = nil,
        totalBytesAccumulated: UInt64? = nil,
        minSize: Int? = nil,
        maxSize: Int? = nil
    ) -> RequestSizeSummary {
        guard !sizes.isEmpty else { return .empty }
        let sorted = sizes.sorted()
        let windowCount = sorted.count
        let totalCount = max(windowCount, totalSampleCount ?? windowCount)
        let total = totalBytesAccumulated ?? sorted.reduce(UInt64(0)) { $0 &+ UInt64(max(0, $1)) }
        let overallMin = minSize ?? sorted[0]
        let overallMax = maxSize ?? sorted[windowCount - 1]
        func rank(_ p: Double) -> Int {
            let idx = min(windowCount - 1, max(0, Int((p * Double(windowCount - 1)).rounded())))
            return sorted[idx]
        }
        let mean = ((Double(total) / Double(totalCount)) * 100.0).rounded() / 100.0
        return RequestSizeSummary(
            sampleCount: totalCount,
            totalBytes: total,
            minBytes: overallMin,
            p50Bytes: rank(0.50),
            p95Bytes: rank(0.95),
            p99Bytes: rank(0.99),
            maxBytes: overallMax,
            meanBytes: mean
        )
    }
}

public struct ConcurrencySummary: Codable, Sendable, Equatable {
    public let maxInFlightCommands: Int
    public let meanInFlightCommands: Double
    public let maxInFlightBytes: Int
    public let meanInFlightBytes: Double
    public let backpressureWaitCount: UInt64
    public let rangeConflictWaitCount: UInt64
    public let coalescedWriteGroupCount: UInt64
    public let coalescedWriteRequestCount: UInt64
}

public struct CacheAndRMWSummary: Codable, Sendable, Equatable {
    public let cacheHitCount: UInt64
    public let cacheMissCount: UInt64
    public let cacheHitRatio: Double
    public let cacheInvalidationCount: UInt64
    public let alignedWriteCount: UInt64
    public let partialBlockRMWCount: UInt64
    public let rmwRatio: Double
}

public struct PersistenceSummary: Codable, Sendable, Equatable {
    public let fuaWriteCount: UInt64
    public let nonFuaWriteCount: UInt64
    public let flushCount: UInt64
    public let writeThroughEnabled: Bool
}

/// Pure-scalar counter & live-gauge snapshot read in O(1) without copying any
/// sample/histogram arrays (zero Copy-on-Write impact on the I/O hot path).
///
/// Clients compute real-time throughput (B/s), IOPS, and interval latency by
/// taking the monotonic delta across two consecutive snapshots.
public struct IOTelemetryLiveCounters: Codable, Sendable, Equatable {
    public let sampledAtUptimeNanos: UInt64
    public let readOps: UInt64
    public let readBytes: UInt64
    public let writeOps: UInt64
    public let writeBytes: UInt64
    public let flushOps: UInt64
    public let currentInFlightCommands: Int
    public let maxInFlightCommands: Int
    public let currentInFlightBytes: Int
    public let maxInFlightBytes: Int
    public let readLatencyCount: UInt64
    public let readLatencySumNanos: Double
    public let readLatencyMaxNanos: UInt64
    public let writeLatencyCount: UInt64
    public let writeLatencySumNanos: Double
    public let writeLatencyMaxNanos: UInt64
    public let flushLatencyCount: UInt64
    public let flushLatencySumNanos: Double
    public let flushLatencyMaxNanos: UInt64
    public let slowOperationCount: UInt64
    public let fuaWriteCount: UInt64
    public let nonFuaWriteCount: UInt64
    public let cacheHitCount: UInt64
    public let cacheMissCount: UInt64
    public let coalescedWriteGroupCount: UInt64
    public let coalescedWriteRequestCount: UInt64
    public let backpressureWaitCount: UInt64
    public let rangeConflictWaitCount: UInt64
    public let alignedWriteCount: UInt64
    public let partialBlockRMWCount: UInt64

    public init(
        sampledAtUptimeNanos: UInt64 = 0,
        readOps: UInt64 = 0,
        readBytes: UInt64 = 0,
        writeOps: UInt64 = 0,
        writeBytes: UInt64 = 0,
        flushOps: UInt64 = 0,
        currentInFlightCommands: Int = 0,
        maxInFlightCommands: Int = 0,
        currentInFlightBytes: Int = 0,
        maxInFlightBytes: Int = 0,
        readLatencyCount: UInt64 = 0,
        readLatencySumNanos: Double = 0,
        readLatencyMaxNanos: UInt64 = 0,
        writeLatencyCount: UInt64 = 0,
        writeLatencySumNanos: Double = 0,
        writeLatencyMaxNanos: UInt64 = 0,
        flushLatencyCount: UInt64 = 0,
        flushLatencySumNanos: Double = 0,
        flushLatencyMaxNanos: UInt64 = 0,
        slowOperationCount: UInt64 = 0,
        fuaWriteCount: UInt64 = 0,
        nonFuaWriteCount: UInt64 = 0,
        cacheHitCount: UInt64 = 0,
        cacheMissCount: UInt64 = 0,
        coalescedWriteGroupCount: UInt64 = 0,
        coalescedWriteRequestCount: UInt64 = 0,
        backpressureWaitCount: UInt64 = 0,
        rangeConflictWaitCount: UInt64 = 0,
        alignedWriteCount: UInt64 = 0,
        partialBlockRMWCount: UInt64 = 0
    ) {
        self.sampledAtUptimeNanos = sampledAtUptimeNanos
        self.readOps = readOps
        self.readBytes = readBytes
        self.writeOps = writeOps
        self.writeBytes = writeBytes
        self.flushOps = flushOps
        self.currentInFlightCommands = currentInFlightCommands
        self.maxInFlightCommands = maxInFlightCommands
        self.currentInFlightBytes = currentInFlightBytes
        self.maxInFlightBytes = maxInFlightBytes
        self.readLatencyCount = readLatencyCount
        self.readLatencySumNanos = readLatencySumNanos
        self.readLatencyMaxNanos = readLatencyMaxNanos
        self.writeLatencyCount = writeLatencyCount
        self.writeLatencySumNanos = writeLatencySumNanos
        self.writeLatencyMaxNanos = writeLatencyMaxNanos
        self.flushLatencyCount = flushLatencyCount
        self.flushLatencySumNanos = flushLatencySumNanos
        self.flushLatencyMaxNanos = flushLatencyMaxNanos
        self.slowOperationCount = slowOperationCount
        self.fuaWriteCount = fuaWriteCount
        self.nonFuaWriteCount = nonFuaWriteCount
        self.cacheHitCount = cacheHitCount
        self.cacheMissCount = cacheMissCount
        self.coalescedWriteGroupCount = coalescedWriteGroupCount
        self.coalescedWriteRequestCount = coalescedWriteRequestCount
        self.backpressureWaitCount = backpressureWaitCount
        self.rangeConflictWaitCount = rangeConflictWaitCount
        self.alignedWriteCount = alignedWriteCount
        self.partialBlockRMWCount = partialBlockRMWCount
    }

    private enum CodingKeys: String, CodingKey {
        case sampledAtUptimeNanos
        case readOps
        case readBytes
        case writeOps
        case writeBytes
        case flushOps
        case currentInFlightCommands
        case maxInFlightCommands
        case currentInFlightBytes
        case maxInFlightBytes
        case readLatencyCount
        case readLatencySumNanos
        case readLatencyMaxNanos
        case writeLatencyCount
        case writeLatencySumNanos
        case writeLatencyMaxNanos
        case flushLatencyCount
        case flushLatencySumNanos
        case flushLatencyMaxNanos
        case slowOperationCount
        case fuaWriteCount
        case nonFuaWriteCount
        case cacheHitCount
        case cacheMissCount
        case coalescedWriteGroupCount
        case coalescedWriteRequestCount
        case backpressureWaitCount
        case rangeConflictWaitCount
        case alignedWriteCount
        case partialBlockRMWCount
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sampledAtUptimeNanos = try c.decodeIfPresent(UInt64.self, forKey: .sampledAtUptimeNanos) ?? 0
        self.readOps = try c.decodeIfPresent(UInt64.self, forKey: .readOps) ?? 0
        self.readBytes = try c.decodeIfPresent(UInt64.self, forKey: .readBytes) ?? 0
        self.writeOps = try c.decodeIfPresent(UInt64.self, forKey: .writeOps) ?? 0
        self.writeBytes = try c.decodeIfPresent(UInt64.self, forKey: .writeBytes) ?? 0
        self.flushOps = try c.decodeIfPresent(UInt64.self, forKey: .flushOps) ?? 0
        self.currentInFlightCommands = try c.decodeIfPresent(Int.self, forKey: .currentInFlightCommands) ?? 0
        self.maxInFlightCommands = try c.decodeIfPresent(Int.self, forKey: .maxInFlightCommands) ?? 0
        self.currentInFlightBytes = try c.decodeIfPresent(Int.self, forKey: .currentInFlightBytes) ?? 0
        self.maxInFlightBytes = try c.decodeIfPresent(Int.self, forKey: .maxInFlightBytes) ?? 0
        self.readLatencyCount = try c.decodeIfPresent(UInt64.self, forKey: .readLatencyCount) ?? 0
        self.readLatencySumNanos = try c.decodeIfPresent(Double.self, forKey: .readLatencySumNanos) ?? 0
        self.readLatencyMaxNanos = try c.decodeIfPresent(UInt64.self, forKey: .readLatencyMaxNanos) ?? 0
        self.writeLatencyCount = try c.decodeIfPresent(UInt64.self, forKey: .writeLatencyCount) ?? 0
        self.writeLatencySumNanos = try c.decodeIfPresent(Double.self, forKey: .writeLatencySumNanos) ?? 0
        self.writeLatencyMaxNanos = try c.decodeIfPresent(UInt64.self, forKey: .writeLatencyMaxNanos) ?? 0
        self.flushLatencyCount = try c.decodeIfPresent(UInt64.self, forKey: .flushLatencyCount) ?? 0
        self.flushLatencySumNanos = try c.decodeIfPresent(Double.self, forKey: .flushLatencySumNanos) ?? 0
        self.flushLatencyMaxNanos = try c.decodeIfPresent(UInt64.self, forKey: .flushLatencyMaxNanos) ?? 0
        self.slowOperationCount = try c.decodeIfPresent(UInt64.self, forKey: .slowOperationCount) ?? 0
        self.fuaWriteCount = try c.decodeIfPresent(UInt64.self, forKey: .fuaWriteCount) ?? 0
        self.nonFuaWriteCount = try c.decodeIfPresent(UInt64.self, forKey: .nonFuaWriteCount) ?? 0
        self.cacheHitCount = try c.decodeIfPresent(UInt64.self, forKey: .cacheHitCount) ?? 0
        self.cacheMissCount = try c.decodeIfPresent(UInt64.self, forKey: .cacheMissCount) ?? 0
        self.coalescedWriteGroupCount = try c.decodeIfPresent(UInt64.self, forKey: .coalescedWriteGroupCount) ?? 0
        self.coalescedWriteRequestCount = try c.decodeIfPresent(UInt64.self, forKey: .coalescedWriteRequestCount) ?? 0
        self.backpressureWaitCount = try c.decodeIfPresent(UInt64.self, forKey: .backpressureWaitCount) ?? 0
        self.rangeConflictWaitCount = try c.decodeIfPresent(UInt64.self, forKey: .rangeConflictWaitCount) ?? 0
        self.alignedWriteCount = try c.decodeIfPresent(UInt64.self, forKey: .alignedWriteCount) ?? 0
        self.partialBlockRMWCount = try c.decodeIfPresent(UInt64.self, forKey: .partialBlockRMWCount) ?? 0
    }

    public var totalCacheLookups: UInt64 { cacheHitCount &+ cacheMissCount }

    public var cacheHitRatio: Double? {
        let total = totalCacheLookups
        guard total > 0 else { return nil }
        return Double(cacheHitCount) / Double(total)
    }

    public var rmwRatio: Double? {
        let total = alignedWriteCount &+ partialBlockRMWCount
        guard total > 0 else { return nil }
        return Double(partialBlockRMWCount) / Double(total)
    }

    public var averageReadSizeBytes: Double {
        readOps > 0 ? Double(readBytes) / Double(readOps) : 0
    }

    public var averageWriteSizeBytes: Double {
        writeOps > 0 ? Double(writeBytes) / Double(writeOps) : 0
    }

    public var cumulativeMeanReadLatencyMs: Double? {
        guard readLatencyCount > 0 else { return nil }
        return (readLatencySumNanos / Double(readLatencyCount)) / 1_000_000.0
    }

    public var cumulativeMeanWriteLatencyMs: Double? {
        guard writeLatencyCount > 0 else { return nil }
        return (writeLatencySumNanos / Double(writeLatencyCount)) / 1_000_000.0
    }

    public var cumulativeMeanFlushLatencyMs: Double? {
        guard flushLatencyCount > 0 else { return nil }
        return (flushLatencySumNanos / Double(flushLatencyCount)) / 1_000_000.0
    }

    public var longestLatencyMs: Double {
        Double(max(readLatencyMaxNanos, max(writeLatencyMaxNanos, flushLatencyMaxNanos))) / 1_000_000.0
    }

    public var coalesceMergeFactor: Double? {
        guard coalescedWriteGroupCount > 0 else { return nil }
        return Double(coalescedWriteRequestCount) / Double(coalescedWriteGroupCount)
    }
}

/// Documents the exact mathematical precision and memory bounds of `FullStreamLogLinearHistogram`.
public struct HistogramPrecisionSpec: Codable, Sendable, Equatable {
    public let algorithm: String
    public let exactSampleThreshold: Int
    public let linearPrefixLimit: UInt64
    public let subBucketsPerOctave: Int
    public let maxRelativeBucketWidthFraction: Double
    public let maxTotalBuckets: Int

    public static let fullStreamLogLinear = HistogramPrecisionSpec(
        algorithm: "FullStreamLogLinearHistogram(exact<=4096,HDR-base2-sub64)",
        exactSampleThreshold: IOTelemetryRecorder.maxRetainedSamplesPerSeries,
        linearPrefixLimit: FullStreamLogLinearHistogram.linearLimit,
        subBucketsPerOctave: FullStreamLogLinearHistogram.subBucketCount,
        maxRelativeBucketWidthFraction: 1.0 / Double(FullStreamLogLinearHistogram.subBucketCount),
        maxTotalBuckets: FullStreamLogLinearHistogram.maxBucketCount
    )
}

/// End-to-end request trace capturing stable identifiers, ordering metadata,
/// and 5-stage nanosecond timestamps across frontend → admission → transport → backend → reply.
public struct IORequestTrace: Codable, Sendable, Equatable {
    public enum OperationKind: String, Codable, Sendable, Equatable {
        case read
        case write
        case rmw
        case flush
        case unmap
    }

    public let requestID: UInt64
    public let entrySequence: UInt64
    public var connectionGeneration: UInt64
    public let kind: OperationKind
    public let byteOffset: UInt64
    public let byteLength: Int
    public let fua: Bool

    public var frontendReceivedNanos: UInt64
    public var schedulerAdmittedNanos: UInt64
    public var transportDispatchedNanos: UInt64
    public var backendCompletedNanos: UInt64
    public var frontendRepliedNanos: UInt64

    public init(
        requestID: UInt64,
        entrySequence: UInt64,
        connectionGeneration: UInt64,
        kind: OperationKind,
        byteOffset: UInt64,
        byteLength: Int,
        fua: Bool,
        frontendReceivedNanos: UInt64,
        schedulerAdmittedNanos: UInt64 = 0,
        transportDispatchedNanos: UInt64 = 0,
        backendCompletedNanos: UInt64 = 0,
        frontendRepliedNanos: UInt64 = 0
    ) {
        self.requestID = requestID
        self.entrySequence = entrySequence
        self.connectionGeneration = connectionGeneration
        self.kind = kind
        self.byteOffset = byteOffset
        self.byteLength = byteLength
        self.fua = fua
        self.frontendReceivedNanos = frontendReceivedNanos
        self.schedulerAdmittedNanos = schedulerAdmittedNanos
        self.transportDispatchedNanos = transportDispatchedNanos
        self.backendCompletedNanos = backendCompletedNanos
        self.frontendRepliedNanos = frontendRepliedNanos
    }

    public var admissionWaitNanos: UInt64 {
        schedulerAdmittedNanos >= frontendReceivedNanos
            ? schedulerAdmittedNanos &- frontendReceivedNanos
            : 0
    }

    public var transportDispatchLagNanos: UInt64 {
        transportDispatchedNanos >= schedulerAdmittedNanos
            ? transportDispatchedNanos &- schedulerAdmittedNanos
            : 0
    }

    public var backendExecutionNanos: UInt64 {
        backendCompletedNanos >= transportDispatchedNanos
            ? backendCompletedNanos &- transportDispatchedNanos
            : 0
    }

    public var replyCompletionLagNanos: UInt64 {
        frontendRepliedNanos >= backendCompletedNanos
            ? frontendRepliedNanos &- backendCompletedNanos
            : 0
    }

    public var totalEndToEndNanos: UInt64 {
        frontendRepliedNanos >= frontendReceivedNanos
            ? frontendRepliedNanos &- frontendReceivedNanos
            : 0
    }

    /// Zero-reflection UTF-8 JSON serializer matching `JSONEncoder().encode(self)`
    /// for high-frequency traced XPC replies without allocating a `JSONEncoder`.
    public func encodeJSONFast() -> Data {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buf in
            guard let base = buf.baseAddress else {
                return (try? JSONEncoder().encode(self)) ?? Data()
            }
            var pos = 0

            @inline(__always)
            func writeASCII(_ str: StaticString) {
                let len = str.utf8CodeUnitCount
                if len > 0 {
                    UnsafeMutableRawPointer(base.advanced(by: pos))
                        .copyMemory(from: str.utf8Start, byteCount: len)
                    pos += len
                }
            }

            @inline(__always)
            func writeUInt64(_ value: UInt64) {
                if value == 0 {
                    base[pos] = 0x30
                    pos += 1
                    return
                }
                var v = value
                var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                             UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
                    (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                withUnsafeMutableBytes(of: &digits) { raw in
                    guard let d = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    var n = 0
                    while v > 0 {
                        let q = v / 10
                        let r = v &- q &* 10
                        d[n] = UInt8(0x30 &+ r)
                        n += 1
                        v = q
                    }
                    while n > 0 {
                        n -= 1
                        base[pos] = d[n]
                        pos += 1
                    }
                }
            }

            @inline(__always)
            func writeInt(_ value: Int) {
                if value < 0 {
                    base[pos] = 0x2D // '-'
                    pos += 1
                    writeUInt64(UInt64(value.magnitude))
                } else {
                    writeUInt64(UInt64(value))
                }
            }

            writeASCII("{\"requestID\":")
            writeUInt64(requestID)
            writeASCII(",\"entrySequence\":")
            writeUInt64(entrySequence)
            writeASCII(",\"connectionGeneration\":")
            writeUInt64(connectionGeneration)
            writeASCII(",\"kind\":\"")
            switch kind {
            case .read: writeASCII("read")
            case .write: writeASCII("write")
            case .rmw: writeASCII("rmw")
            case .flush: writeASCII("flush")
            case .unmap: writeASCII("unmap")
            }
            writeASCII("\",\"byteOffset\":")
            writeUInt64(byteOffset)
            writeASCII(",\"byteLength\":")
            writeInt(byteLength)
            writeASCII(",\"fua\":")
            if fua {
                writeASCII("true")
            } else {
                writeASCII("false")
            }
            writeASCII(",\"frontendReceivedNanos\":")
            writeUInt64(frontendReceivedNanos)
            writeASCII(",\"schedulerAdmittedNanos\":")
            writeUInt64(schedulerAdmittedNanos)
            writeASCII(",\"transportDispatchedNanos\":")
            writeUInt64(transportDispatchedNanos)
            writeASCII(",\"backendCompletedNanos\":")
            writeUInt64(backendCompletedNanos)
            writeASCII(",\"frontendRepliedNanos\":")
            writeUInt64(frontendRepliedNanos)
            base[pos] = 0x7D // '}'
            pos += 1
            return Data(bytes: base, count: pos)
        }
    }
}

public struct IOTelemetryReport: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = "1.0.0"

    public let schemaVersion: String
    public let sessionID: String
    public let targetIQN: String
    public let lun: UInt64
    public let schedulerPolicy: String
    public let connectionGeneration: UInt64
    public let generatedAtISO8601: String
    public let readRequestSizes: RequestSizeSummary
    public let writeRequestSizes: RequestSizeSummary
    public let concurrency: ConcurrencySummary
    public let lockWaitLatencyMs: LatencyDistribution
    public let schedulerWaitLatencyMs: LatencyDistribution
    public let xpcDurationMs: LatencyDistribution
    public let requestReadLatencyMs: LatencyDistribution
    public let requestWriteLatencyMs: LatencyDistribution
    public let requestFlushLatencyMs: LatencyDistribution
    public let scsiReadCompletionLatencyMs: LatencyDistribution
    public let scsiWriteCompletionLatencyMs: LatencyDistribution
    public let scsiFlushCompletionLatencyMs: LatencyDistribution
    public let persistence: PersistenceSummary
    public let cacheAndRMW: CacheAndRMWSummary
    public let histogramPrecision: HistogramPrecisionSpec

    public init(
        schemaVersion: String = IOTelemetryReport.currentSchemaVersion,
        sessionID: String,
        targetIQN: String,
        lun: UInt64,
        schedulerPolicy: String,
        connectionGeneration: UInt64,
        generatedAtISO8601: String,
        readRequestSizes: RequestSizeSummary,
        writeRequestSizes: RequestSizeSummary,
        concurrency: ConcurrencySummary,
        lockWaitLatencyMs: LatencyDistribution,
        schedulerWaitLatencyMs: LatencyDistribution,
        xpcDurationMs: LatencyDistribution,
        requestReadLatencyMs: LatencyDistribution = .empty,
        requestWriteLatencyMs: LatencyDistribution = .empty,
        requestFlushLatencyMs: LatencyDistribution = .empty,
        scsiReadCompletionLatencyMs: LatencyDistribution,
        scsiWriteCompletionLatencyMs: LatencyDistribution,
        scsiFlushCompletionLatencyMs: LatencyDistribution,
        persistence: PersistenceSummary,
        cacheAndRMW: CacheAndRMWSummary,
        histogramPrecision: HistogramPrecisionSpec = .fullStreamLogLinear
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.targetIQN = targetIQN
        self.lun = lun
        self.schedulerPolicy = schedulerPolicy
        self.connectionGeneration = connectionGeneration
        self.generatedAtISO8601 = generatedAtISO8601
        self.readRequestSizes = readRequestSizes
        self.writeRequestSizes = writeRequestSizes
        self.concurrency = concurrency
        self.lockWaitLatencyMs = lockWaitLatencyMs
        self.schedulerWaitLatencyMs = schedulerWaitLatencyMs
        self.xpcDurationMs = xpcDurationMs
        self.requestReadLatencyMs = requestReadLatencyMs
        self.requestWriteLatencyMs = requestWriteLatencyMs
        self.requestFlushLatencyMs = requestFlushLatencyMs
        self.scsiReadCompletionLatencyMs = scsiReadCompletionLatencyMs
        self.scsiWriteCompletionLatencyMs = scsiWriteCompletionLatencyMs
        self.scsiFlushCompletionLatencyMs = scsiFlushCompletionLatencyMs
        self.persistence = persistence
        self.cacheAndRMW = cacheAndRMW
        self.histogramPrecision = histogramPrecision
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case sessionID
        case targetIQN
        case lun
        case schedulerPolicy
        case connectionGeneration
        case generatedAtISO8601
        case readRequestSizes
        case writeRequestSizes
        case concurrency
        case lockWaitLatencyMs
        case schedulerWaitLatencyMs
        case xpcDurationMs
        case requestReadLatencyMs
        case requestWriteLatencyMs
        case requestFlushLatencyMs
        case scsiReadCompletionLatencyMs
        case scsiWriteCompletionLatencyMs
        case scsiFlushCompletionLatencyMs
        case persistence
        case cacheAndRMW
        case histogramPrecision
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        self.sessionID = try c.decode(String.self, forKey: .sessionID)
        self.targetIQN = try c.decode(String.self, forKey: .targetIQN)
        self.lun = try c.decode(UInt64.self, forKey: .lun)
        self.schedulerPolicy = try c.decode(String.self, forKey: .schedulerPolicy)
        self.connectionGeneration = try c.decode(UInt64.self, forKey: .connectionGeneration)
        self.generatedAtISO8601 = try c.decode(String.self, forKey: .generatedAtISO8601)
        self.readRequestSizes = try c.decode(RequestSizeSummary.self, forKey: .readRequestSizes)
        self.writeRequestSizes = try c.decode(RequestSizeSummary.self, forKey: .writeRequestSizes)
        self.concurrency = try c.decode(ConcurrencySummary.self, forKey: .concurrency)
        self.lockWaitLatencyMs = try c.decode(LatencyDistribution.self, forKey: .lockWaitLatencyMs)
        self.schedulerWaitLatencyMs = try c.decode(LatencyDistribution.self, forKey: .schedulerWaitLatencyMs)
        self.xpcDurationMs = try c.decode(LatencyDistribution.self, forKey: .xpcDurationMs)
        self.requestReadLatencyMs = try c.decodeIfPresent(LatencyDistribution.self, forKey: .requestReadLatencyMs) ?? .empty
        self.requestWriteLatencyMs = try c.decodeIfPresent(LatencyDistribution.self, forKey: .requestWriteLatencyMs) ?? .empty
        self.requestFlushLatencyMs = try c.decodeIfPresent(LatencyDistribution.self, forKey: .requestFlushLatencyMs) ?? .empty
        self.scsiReadCompletionLatencyMs = try c.decode(LatencyDistribution.self, forKey: .scsiReadCompletionLatencyMs)
        self.scsiWriteCompletionLatencyMs = try c.decode(LatencyDistribution.self, forKey: .scsiWriteCompletionLatencyMs)
        self.scsiFlushCompletionLatencyMs = try c.decode(LatencyDistribution.self, forKey: .scsiFlushCompletionLatencyMs)
        self.persistence = try c.decode(PersistenceSummary.self, forKey: .persistence)
        self.cacheAndRMW = try c.decode(CacheAndRMWSummary.self, forKey: .cacheAndRMW)
        self.histogramPrecision = try c.decodeIfPresent(HistogramPrecisionSpec.self, forKey: .histogramPrecision) ?? .fullStreamLogLinear
    }
}

/// O(1)-space sub-bucketed base-2 (HDR-style) full-stream histogram over `UInt64`.
///
/// Splits each power-of-two octave (`>= 128`) into 64 linear sub-buckets (`<= 1.56%`
/// width) and tracks exact per-bucket `(count, minVal, maxVal)`. Across the entire
/// 64-bit unsigned range `0 ... UInt64.max`, at most `128 + 57 * 64 = 3,776`
/// buckets can ever exist (`< 4,096`), guaranteeing strictly bounded O(1) memory
/// while computing full-stream quantiles across 100% of observed samples.
struct FullStreamLogLinearHistogram: Sendable {
    static let subBucketBits = 6
    static let subBucketCount = 1 << subBucketBits // 64
    static let subBucketMask = UInt64(subBucketCount - 1)
    static let linearLimit: UInt64 = 128
    static let maxBucketCount = 128 + 57 * 64 // 3,776 (< 4,096)

    struct Bucket: Sendable {
        var index: UInt16
        var count: UInt64
        var minVal: UInt64
        var maxVal: UInt64
    }

    private var slotByBucketIndex: [Int16] = []
    private(set) var buckets: [Bucket] = []

    var activeBucketCount: Int {
        buckets.count
    }

    @inline(__always)
    static func bucketIndex(for value: UInt64) -> Int {
        if value < linearLimit {
            return Int(value)
        }
        let msb = 63 - value.leadingZeroBitCount // 7...63
        let shift = msb - subBucketBits
        let sub = Int((value >> shift) & subBucketMask)
        return 128 + (msb - 7) * subBucketCount + sub
    }

    @inline(__always)
    mutating func record(_ value: UInt64) {
        recordRepeated(value, count: 1)
    }

    mutating func recordRepeated(_ value: UInt64, count: Int) {
        guard count > 0 else { return }
        if slotByBucketIndex.isEmpty {
            slotByBucketIndex = [Int16](repeating: -1, count: Self.maxBucketCount)
        }
        let idx = Self.bucketIndex(for: value)
        let slot = Int(slotByBucketIndex[idx])
        if slot >= 0 {
            buckets[slot].count &+= UInt64(count)
            if value < buckets[slot].minVal { buckets[slot].minVal = value }
            if value > buckets[slot].maxVal { buckets[slot].maxVal = value }
        } else {
            let newSlot = buckets.count
            slotByBucketIndex[idx] = Int16(newSlot)
            buckets.append(Bucket(index: UInt16(idx), count: UInt64(count), minVal: value, maxVal: value))
        }
    }

    private static func quantileFromSorted(
        _ sortedBuckets: [Bucket],
        p: Double,
        totalCount: Int
    ) -> Double {
        if totalCount == 1 {
            return Double(sortedBuckets[0].minVal)
        }
        let clampedP = min(1.0, max(0.0, p))
        let pos = clampedP * Double(totalCount - 1)
        let lowerRank = UInt64(pos.rounded(.down))
        let upperRank = UInt64(pos.rounded(.up))

        func valueAtRank(_ rank: UInt64) -> Double {
            var cum: UInt64 = 0
            for b in sortedBuckets {
                let nextCum = cum &+ b.count
                if rank < nextCum {
                    if b.count <= 1 || b.minVal == b.maxVal {
                        return Double(b.minVal)
                    }
                    let offset = Double(rank - cum) / Double(b.count - 1)
                    return Double(b.minVal) + offset * Double(b.maxVal - b.minVal)
                }
                cum = nextCum
            }
            return Double(sortedBuckets.last?.maxVal ?? 0)
        }

        let vLow = valueAtRank(lowerRank)
        if lowerRank == upperRank {
            return vLow
        }
        let vHigh = valueAtRank(upperRank)
        let weight = pos - Double(lowerRank)
        return vLow * (1.0 - weight) + vHigh * weight
    }

    func quantile(_ p: Double, totalCount: Int) -> Double {
        guard totalCount > 0, !buckets.isEmpty else { return 0 }
        let sortedBuckets = buckets.sorted { $0.index < $1.index }
        return Self.quantileFromSorted(sortedBuckets, p: p, totalCount: totalCount)
    }

    func quantiles4(
        _ p1: Double,
        _ p2: Double,
        _ p3: Double,
        _ p4: Double,
        totalCount: Int
    ) -> (Double, Double, Double, Double) {
        guard totalCount > 0, !buckets.isEmpty else { return (0, 0, 0, 0) }
        let sortedBuckets = buckets.sorted { $0.index < $1.index }
        return (
            Self.quantileFromSorted(sortedBuckets, p: p1, totalCount: totalCount),
            Self.quantileFromSorted(sortedBuckets, p: p2, totalCount: totalCount),
            Self.quantileFromSorted(sortedBuckets, p: p3, totalCount: totalCount),
            Self.quantileFromSorted(sortedBuckets, p: p4, totalCount: totalCount)
        )
    }

    func quantiles3(
        _ p1: Double,
        _ p2: Double,
        _ p3: Double,
        totalCount: Int
    ) -> (Double, Double, Double) {
        guard totalCount > 0, !buckets.isEmpty else { return (0, 0, 0) }
        let sortedBuckets = buckets.sorted { $0.index < $1.index }
        return (
            Self.quantileFromSorted(sortedBuckets, p: p1, totalCount: totalCount),
            Self.quantileFromSorted(sortedBuckets, p: p2, totalCount: totalCount),
            Self.quantileFromSorted(sortedBuckets, p: p3, totalCount: totalCount)
        )
    }
}

/// Bounded-memory full-stream nanosecond latency sampler.
///
/// For `totalCount <= capacity` (default 4,096), retains exact samples for
/// zero-error small-N interpolation. Once `totalCount > capacity`, transitions
/// all prior and subsequent samples into `FullStreamLogLinearHistogram` (`<= 3,776`
/// buckets) and releases the raw array, ensuring strictly O(1) memory while
/// computing full-stream `p50/p90/p95/p99` across all `totalCount` events.
struct BoundedNanosecondSampler: Sendable {
    let capacity: Int
    private var exactSamples: [UInt64] = []
    private var histogram = FullStreamLogLinearHistogram()
    private var usingHistogram: Bool = false
    private(set) var totalCount: Int = 0
    private(set) var sumNanoseconds: Double = 0
    private(set) var minNanoseconds: UInt64 = .max
    private(set) var maxNanoseconds: UInt64 = 0

    init(capacity: Int = IOTelemetryRecorder.maxRetainedSamplesPerSeries) {
        self.capacity = max(1, capacity)
    }

    var retainedCount: Int {
        usingHistogram ? histogram.activeBucketCount : exactSamples.count
    }

    mutating func append(_ value: UInt64) {
        totalCount &+= 1
        sumNanoseconds += Double(value)
        if value < minNanoseconds { minNanoseconds = value }
        if value > maxNanoseconds { maxNanoseconds = value }

        if !usingHistogram {
            if exactSamples.count < capacity {
                exactSamples.append(value)
                return
            }
            usingHistogram = true
            for prior in exactSamples {
                histogram.record(prior)
            }
            exactSamples.removeAll(keepingCapacity: false)
        }
        histogram.record(value)
    }

    mutating func appendRepeated(_ value: UInt64, count: Int) {
        guard count > 0 else { return }
        if count == 1 {
            append(value)
            return
        }
        totalCount &+= count
        sumNanoseconds += Double(value) * Double(count)
        if value < minNanoseconds { minNanoseconds = value }
        if value > maxNanoseconds { maxNanoseconds = value }

        if !usingHistogram {
            if exactSamples.count + count <= capacity {
                exactSamples.reserveCapacity(min(capacity, exactSamples.count + count))
                for _ in 0 ..< count {
                    exactSamples.append(value)
                }
                return
            }
            usingHistogram = true
            for prior in exactSamples {
                histogram.record(prior)
            }
            exactSamples.removeAll(keepingCapacity: false)
        }
        histogram.recordRepeated(value, count: count)
    }

    func toDistribution() -> LatencyDistribution {
        guard totalCount > 0 else { return .empty }
        if !usingHistogram {
            return LatencyDistribution.fromNanoseconds(
                exactSamples,
                totalSampleCount: totalCount,
                sumNanoseconds: sumNanoseconds,
                minNanoseconds: minNanoseconds,
                maxNanoseconds: maxNanoseconds
            )
        }
        func toMs(_ nanos: Double) -> Double {
            ((nanos / 1_000_000.0) * 1000.0).rounded() / 1000.0
        }
        let (q50, q90, q95, q99) = histogram.quantiles4(0.50, 0.90, 0.95, 0.99, totalCount: totalCount)
        return LatencyDistribution(
            sampleCount: totalCount,
            minMs: toMs(Double(minNanoseconds)),
            p50Ms: toMs(q50),
            p90Ms: toMs(q90),
            p95Ms: toMs(q95),
            p99Ms: toMs(q99),
            maxMs: toMs(Double(maxNanoseconds)),
            meanMs: toMs(sumNanoseconds / Double(totalCount))
        )
    }
}

/// Bounded-memory full-stream byte size sampler.
///
/// Retains exact samples up to `capacity` and transitions seamlessly to
/// `FullStreamLogLinearHistogram` (`<= 3,776` buckets) once `totalCount > capacity`,
/// preserving full-stream `p50/p95/p99` over all `totalCount` requests in O(1) memory.
struct BoundedSizeSampler: Sendable {
    let capacity: Int
    private var exactSamples: [Int] = []
    private var histogram = FullStreamLogLinearHistogram()
    private var usingHistogram: Bool = false
    private(set) var totalCount: Int = 0
    private(set) var totalBytes: UInt64 = 0
    private(set) var minBytes: Int = .max
    private(set) var maxBytes: Int = 0

    init(capacity: Int = IOTelemetryRecorder.maxRetainedSamplesPerSeries) {
        self.capacity = max(1, capacity)
    }

    var retainedCount: Int {
        usingHistogram ? histogram.activeBucketCount : exactSamples.count
    }

    mutating func append(_ bytes: Int) {
        let clamped = max(0, bytes)
        totalCount &+= 1
        totalBytes &+= UInt64(clamped)
        if clamped < minBytes { minBytes = clamped }
        if clamped > maxBytes { maxBytes = clamped }

        if !usingHistogram {
            if exactSamples.count < capacity {
                exactSamples.append(clamped)
                return
            }
            usingHistogram = true
            for prior in exactSamples {
                histogram.record(UInt64(prior))
            }
            exactSamples.removeAll(keepingCapacity: false)
        }
        histogram.record(UInt64(clamped))
    }

    mutating func appendRepeated(_ bytes: Int, count: Int) {
        guard count > 0 else { return }
        if count == 1 {
            append(bytes)
            return
        }
        let clamped = max(0, bytes)
        totalCount &+= count
        totalBytes &+= UInt64(clamped) &* UInt64(count)
        if clamped < minBytes { minBytes = clamped }
        if clamped > maxBytes { maxBytes = clamped }

        if !usingHistogram {
            if exactSamples.count + count <= capacity {
                exactSamples.reserveCapacity(min(capacity, exactSamples.count + count))
                for _ in 0 ..< count {
                    exactSamples.append(clamped)
                }
                return
            }
            usingHistogram = true
            for prior in exactSamples {
                histogram.record(UInt64(prior))
            }
            exactSamples.removeAll(keepingCapacity: false)
        }
        histogram.recordRepeated(UInt64(clamped), count: count)
    }

    func toSummary() -> RequestSizeSummary {
        guard totalCount > 0 else { return .empty }
        if !usingHistogram {
            return RequestSizeSummary.fromSizes(
                exactSamples,
                totalSampleCount: totalCount,
                totalBytesAccumulated: totalBytes,
                minSize: minBytes,
                maxSize: maxBytes
            )
        }
        let mean = ((Double(totalBytes) / Double(totalCount)) * 100.0).rounded() / 100.0
        let (q50, q95, q99) = histogram.quantiles3(0.50, 0.95, 0.99, totalCount: totalCount)
        return RequestSizeSummary(
            sampleCount: totalCount,
            totalBytes: totalBytes,
            minBytes: minBytes,
            p50Bytes: Int(q50.rounded()),
            p95Bytes: Int(q95.rounded()),
            p99Bytes: Int(q99.rounded()),
            maxBytes: maxBytes,
            meanBytes: mean
        )
    }
}

public final class IOTelemetryRecorder: Sendable {
    /// Maximum number of samples retained in memory per latency/size series.
    /// At 4,096 samples (32 KiB per series), all 11 series together use at most
    /// 352 KiB regardless of how many millions of I/Os a daemon session serves.
    public static let maxRetainedSamplesPerSeries = 4096
    public static let maxRetainedTraces = 64
    public static let slowOperationThresholdNanos: UInt64 = 1_000_000_000

    public enum SCSIOperationKind: Sendable {
        case read
        case write
        case flush
    }

    private struct State {
        var readSizes: BoundedSizeSampler
        var writeSizes: BoundedSizeSampler

        var currentInFlightCommands: Int = 0
        var maxInFlightCommands: Int = 0
        var inFlightCommandSamplesSum: UInt64 = 0
        var inFlightSampleCount: UInt64 = 0

        var currentInFlightBytes: Int = 0
        var maxInFlightBytes: Int = 0
        var inFlightBytesSamplesSum: UInt64 = 0

        var backpressureWaitCount: UInt64 = 0
        var rangeConflictWaitCount: UInt64 = 0
        var coalescedWriteGroupCount: UInt64 = 0
        var coalescedWriteRequestCount: UInt64 = 0

        var lockWaitNanos: BoundedNanosecondSampler
        var schedulerWaitNanos: BoundedNanosecondSampler
        var xpcDurationNanos: BoundedNanosecondSampler
        var requestReadNanos: BoundedNanosecondSampler
        var requestWriteNanos: BoundedNanosecondSampler
        var requestFlushNanos: BoundedNanosecondSampler
        var scsiReadNanos: BoundedNanosecondSampler
        var scsiWriteNanos: BoundedNanosecondSampler
        var scsiFlushNanos: BoundedNanosecondSampler

        var fuaWriteCount: UInt64 = 0
        var nonFuaWriteCount: UInt64 = 0
        var flushCount: UInt64 = 0
        var requestSlowOperationCount: UInt64 = 0
        var scsiSlowOperationCount: UInt64 = 0

        var cacheHitCount: UInt64 = 0
        var cacheMissCount: UInt64 = 0
        var cacheInvalidationCount: UInt64 = 0
        var alignedWriteCount: UInt64 = 0
        var partialBlockRMWCount: UInt64 = 0

        var recentTraces: [IORequestTrace] = []
        var recentTraceWriteIndex: Int = 0
        var tracedRequestCount: UInt64 = 0
        var nextAutoEntrySequence: UInt64 = 0

        init(sampleCapacity: Int) {
            self.readSizes = BoundedSizeSampler(capacity: sampleCapacity)
            self.writeSizes = BoundedSizeSampler(capacity: sampleCapacity)
            self.lockWaitNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.schedulerWaitNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.xpcDurationNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.requestReadNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.requestWriteNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.requestFlushNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.scsiReadNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.scsiWriteNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
            self.scsiFlushNanos = BoundedNanosecondSampler(capacity: sampleCapacity)
        }

        var totalRetainedSamples: Int {
            readSizes.retainedCount
                + writeSizes.retainedCount
                + lockWaitNanos.retainedCount
                + schedulerWaitNanos.retainedCount
                + xpcDurationNanos.retainedCount
                + requestReadNanos.retainedCount
                + requestWriteNanos.retainedCount
                + requestFlushNanos.retainedCount
                + scsiReadNanos.retainedCount
                + scsiWriteNanos.retainedCount
                + scsiFlushNanos.retainedCount
        }
    }

    public let sampleCapacityPerSeries: Int
    private let state: OSAllocatedUnfairLock<State>

    public init(sampleCapacityPerSeries: Int = IOTelemetryRecorder.maxRetainedSamplesPerSeries) {
        let cap = max(1, sampleCapacityPerSeries)
        self.sampleCapacityPerSeries = cap
        self.state = OSAllocatedUnfairLock(initialState: State(sampleCapacity: cap))
    }

    public func reset() {
        let cap = sampleCapacityPerSeries
        state.withLock { $0 = State(sampleCapacity: cap) }
    }

    /// Total number of raw sample elements currently retained in memory across
    /// all 11 size and latency series (always `<= 11 * sampleCapacityPerSeries`).
    public var totalRetainedSampleCount: Int {
        state.withLock { $0.totalRetainedSamples }
    }

    public func recordReadRequest(bytes: Int) {
        state.withLock { $0.readSizes.append(bytes) }
    }

    public func recordWriteRequest(bytes: Int, isRMW: Bool) {
        state.withLock { s in
            s.writeSizes.append(bytes)
            if isRMW {
                s.partialBlockRMWCount &+= 1
            } else {
                s.alignedWriteCount &+= 1
            }
        }
    }

    private static func enterInFlightLocked(_ s: inout State, commands: Int, bytes: Int) {
        s.currentInFlightCommands += commands
        s.currentInFlightBytes += bytes
        if s.currentInFlightCommands > s.maxInFlightCommands {
            s.maxInFlightCommands = s.currentInFlightCommands
        }
        if s.currentInFlightBytes > s.maxInFlightBytes {
            s.maxInFlightBytes = s.currentInFlightBytes
        }
        s.inFlightCommandSamplesSum &+= UInt64(max(0, s.currentInFlightCommands))
        s.inFlightBytesSamplesSum &+= UInt64(max(0, s.currentInFlightBytes))
        s.inFlightSampleCount &+= 1
    }

    private static func recordSCSICompletionLocked(
        _ s: inout State,
        kind: SCSIOperationKind,
        nanoseconds: UInt64,
        fua: Bool
    ) {
        if nanoseconds >= Self.slowOperationThresholdNanos {
            s.scsiSlowOperationCount &+= 1
        }
        switch kind {
        case .read:
            s.scsiReadNanos.append(nanoseconds)
        case .write:
            s.scsiWriteNanos.append(nanoseconds)
            if fua {
                s.fuaWriteCount &+= 1
            } else {
                s.nonFuaWriteCount &+= 1
            }
        case .flush:
            s.scsiFlushNanos.append(nanoseconds)
            s.flushCount &+= 1
        }
    }

    private static func leaveInFlightLocked(_ s: inout State, commands: Int, bytes: Int) {
        s.currentInFlightCommands = max(0, s.currentInFlightCommands - commands)
        s.currentInFlightBytes = max(0, s.currentInFlightBytes - bytes)
    }

    @inline(__always)
    private static func appendTraceRingLocked(_ s: inout State, _ trace: IORequestTrace) {
        if s.recentTraces.count < Self.maxRetainedTraces {
            if s.recentTraces.isEmpty {
                s.recentTraces.reserveCapacity(Self.maxRetainedTraces)
            }
            s.recentTraces.append(trace)
        } else {
            s.recentTraces[s.recentTraceWriteIndex] = trace
            s.recentTraceWriteIndex = (s.recentTraceWriteIndex &+ 1) & (Self.maxRetainedTraces - 1)
        }
    }

    private static func recordRequestTraceLocked(
        _ s: inout State,
        _ trace: IORequestTrace,
        updateDistributions: Bool
    ) {
        s.tracedRequestCount &+= 1
        Self.appendTraceRingLocked(&s, trace)
        guard updateDistributions else { return }
        if trace.admissionWaitNanos > 0 {
            s.schedulerWaitNanos.append(trace.admissionWaitNanos)
        }
        let totalNanos = trace.totalEndToEndNanos
        if totalNanos >= Self.slowOperationThresholdNanos {
            s.requestSlowOperationCount &+= 1
        }
        switch trace.kind {
        case .read:
            s.requestReadNanos.append(totalNanos)
        case .write, .rmw, .unmap:
            s.requestWriteNanos.append(totalNanos)
        case .flush:
            s.requestFlushNanos.append(totalNanos)
        }
    }

    private static func recordBatchDistributionsLocked(
        _ s: inout State,
        kind: IORequestTrace.OperationKind,
        count: Int,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        repliedNanos: UInt64
    ) {
        guard count > 0 else { return }
        s.tracedRequestCount &+= UInt64(count)
        let admissionWait = admittedNanos >= frontendReceivedNanos ? (admittedNanos &- frontendReceivedNanos) : 0
        if admissionWait > 0 {
            s.schedulerWaitNanos.appendRepeated(admissionWait, count: count)
        }
        let totalNanos = repliedNanos >= frontendReceivedNanos ? (repliedNanos &- frontendReceivedNanos) : 0
        if totalNanos >= Self.slowOperationThresholdNanos {
            s.requestSlowOperationCount &+= UInt64(count)
        }
        switch kind {
        case .read:
            s.requestReadNanos.appendRepeated(totalNanos, count: count)
        case .write, .rmw, .unmap:
            s.requestWriteNanos.appendRepeated(totalNanos, count: count)
        case .flush:
            s.requestFlushNanos.appendRepeated(totalNanos, count: count)
        }
    }

    private static func recordMappedSizesLocked<C: Collection>(
        _ sampler: inout BoundedSizeSampler,
        items: C,
        lengthOf: (C.Element) -> Int
    ) {
        var iter = items.makeIterator()
        guard let first = iter.next() else { return }
        var runLength = lengthOf(first)
        var runCount = 1
        while let next = iter.next() {
            let len = lengthOf(next)
            if len == runLength {
                runCount &+= 1
            } else {
                sampler.appendRepeated(runLength, count: runCount)
                runLength = len
                runCount = 1
            }
        }
        sampler.appendRepeated(runLength, count: runCount)
    }

    private static func recordMappedTraceTailLocked<C: RandomAccessCollection>(
        _ s: inout State,
        items: C,
        firstEntrySequence: UInt64,
        connectionGeneration: UInt64,
        kind: IORequestTrace.OperationKind,
        fua: Bool,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let count = items.count
        guard count > 0 else { return }
        let skip = count > Self.maxRetainedTraces ? (count - Self.maxRetainedTraces) : 0
        if skip > 0 {
            // More than 64 items overwrite the entire ring buffer; write the final 64
            // entries directly in chronological order at index 0..63.
            s.recentTraces.removeAll(keepingCapacity: true)
            s.recentTraces.reserveCapacity(Self.maxRetainedTraces)
            s.recentTraceWriteIndex = 0
            let startIdx = items.index(items.startIndex, offsetBy: skip)
            var seq = firstEntrySequence &+ UInt64(skip)
            var idx = startIdx
            while idx != items.endIndex {
                let item = project(items[idx])
                s.recentTraces.append(IORequestTrace(
                    requestID: item.taskTag,
                    entrySequence: seq,
                    connectionGeneration: connectionGeneration,
                    kind: kind,
                    byteOffset: item.offset,
                    byteLength: item.length,
                    fua: fua,
                    frontendReceivedNanos: frontendReceivedNanos,
                    schedulerAdmittedNanos: admittedNanos,
                    transportDispatchedNanos: dispatchedNanos,
                    backendCompletedNanos: completedNanos,
                    frontendRepliedNanos: repliedNanos
                ))
                seq &+= 1
                idx = items.index(after: idx)
            }
            return
        }
        if s.recentTraces.count == Self.maxRetainedTraces {
            let mask = Self.maxRetainedTraces - 1
            var writeIdx = s.recentTraceWriteIndex
            var seq = firstEntrySequence
            s.recentTraces.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for elem in items {
                    let item = project(elem)
                    base[writeIdx] = IORequestTrace(
                        requestID: item.taskTag,
                        entrySequence: seq,
                        connectionGeneration: connectionGeneration,
                        kind: kind,
                        byteOffset: item.offset,
                        byteLength: item.length,
                        fua: fua,
                        frontendReceivedNanos: frontendReceivedNanos,
                        schedulerAdmittedNanos: admittedNanos,
                        transportDispatchedNanos: dispatchedNanos,
                        backendCompletedNanos: completedNanos,
                        frontendRepliedNanos: repliedNanos
                    )
                    writeIdx = (writeIdx &+ 1) & mask
                    seq &+= 1
                }
            }
            s.recentTraceWriteIndex = writeIdx
            return
        }
        var seq = firstEntrySequence
        for elem in items {
            let item = project(elem)
            Self.appendTraceRingLocked(&s, IORequestTrace(
                requestID: item.taskTag,
                entrySequence: seq,
                connectionGeneration: connectionGeneration,
                kind: kind,
                byteOffset: item.offset,
                byteLength: item.length,
                fua: fua,
                frontendReceivedNanos: frontendReceivedNanos,
                schedulerAdmittedNanos: admittedNanos,
                transportDispatchedNanos: dispatchedNanos,
                backendCompletedNanos: completedNanos,
                frontendRepliedNanos: repliedNanos
            ))
            seq &+= 1
        }
    }

    public func enterInFlight(commands: Int = 1, bytes: Int) {
        state.withLock { Self.enterInFlightLocked(&$0, commands: commands, bytes: bytes) }
    }

    public func leaveInFlight(commands: Int = 1, bytes: Int) {
        state.withLock { Self.leaveInFlightLocked(&$0, commands: commands, bytes: bytes) }
    }

    public func recordLockWait(nanoseconds: UInt64) {
        state.withLock { $0.lockWaitNanos.append(nanoseconds) }
    }

    public func recordSchedulerWait(nanoseconds: UInt64, backpressure: Bool, rangeConflict: Bool) {
        state.withLock { s in
            s.schedulerWaitNanos.append(nanoseconds)
            if backpressure { s.backpressureWaitCount &+= 1 }
            if rangeConflict { s.rangeConflictWaitCount &+= 1 }
        }
    }

    public func recordCoalescedWrite(mergedCount: Int) {
        guard mergedCount > 1 else { return }
        state.withLock { s in
            s.coalescedWriteGroupCount &+= 1
            s.coalescedWriteRequestCount &+= UInt64(mergedCount)
        }
    }

    public func recordXPCDuration(nanoseconds: UInt64) {
        state.withLock { $0.xpcDurationNanos.append(nanoseconds) }
    }

    /// Records full end-to-end caller request latency from submission to completion
    /// (covering all chunk splitting, scheduler queueing/backpressure, and SCSI execution).
    public func recordRequestCompletion(kind: SCSIOperationKind, nanoseconds: UInt64) {
        state.withLock { s in
            if nanoseconds >= Self.slowOperationThresholdNanos {
                s.requestSlowOperationCount &+= 1
            }
            switch kind {
            case .read:
                s.requestReadNanos.append(nanoseconds)
            case .write:
                s.requestWriteNanos.append(nanoseconds)
            case .flush:
                s.requestFlushNanos.append(nanoseconds)
            }
        }
    }

    public func recordSCSICompletion(kind: SCSIOperationKind, nanoseconds: UInt64, fua: Bool = false) {
        state.withLock { Self.recordSCSICompletionLocked(&$0, kind: kind, nanoseconds: nanoseconds, fua: fua) }
    }

    public func recordSCSICompletionAndLeaveInFlight(
        kind: SCSIOperationKind,
        nanoseconds: UInt64,
        fua: Bool = false,
        commands: Int = 1,
        bytes: Int
    ) {
        state.withLock { s in
            Self.recordSCSICompletionLocked(&s, kind: kind, nanoseconds: nanoseconds, fua: fua)
            Self.leaveInFlightLocked(&s, commands: commands, bytes: bytes)
        }
    }

    public func recordCacheLookup(hit: Bool) {
        state.withLock { s in
            if hit {
                s.cacheHitCount &+= 1
            } else {
                s.cacheMissCount &+= 1
            }
        }
    }

    public func recordCacheInvalidation() {
        state.withLock { $0.cacheInvalidationCount &+= 1 }
    }

    /// Records a completed `IORequestTrace` into a bounded 64-entry ring buffer
    /// for diagnostic inspection and optionally updates the full-stream latency
    /// distributions.
    public func recordRequestTrace(_ trace: IORequestTrace, updateDistributions: Bool = false) {
        state.withLock { Self.recordRequestTraceLocked(&$0, trace, updateDistributions: updateDistributions) }
    }

    /// Zero-allocation single-item recorder for read-ahead RAM cache hits.
    public func recordReadAheadCacheHit(
        taskTag: UInt64,
        offset: UInt64,
        length: Int,
        entrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        repliedNanos: UInt64
    ) {
        state.withLock { s in
            s.cacheHitCount &+= 1
            s.readSizes.append(length)
            Self.recordRequestTraceLocked(
                &s,
                IORequestTrace(
                    requestID: taskTag,
                    entrySequence: entrySequence,
                    connectionGeneration: connectionGeneration,
                    kind: .read,
                    byteOffset: offset,
                    byteLength: length,
                    fua: false,
                    frontendReceivedNanos: frontendReceivedNanos,
                    schedulerAdmittedNanos: repliedNanos,
                    transportDispatchedNanos: repliedNanos,
                    backendCompletedNanos: repliedNanos,
                    frontendRepliedNanos: repliedNanos
                ),
                updateDistributions: true
            )
        }
    }

    /// Single-lock, zero-intermediate-allocation batch recorder for read-ahead RAM cache hits
    /// using run-length histogram updates so uniform 4 KiB batches do O(1) histogram work.
    public func recordReadAheadCacheHitMapped<C: RandomAccessCollection>(
        _ items: C,
        firstEntrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        repliedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let count = items.count
        guard count > 0 else { return }
        state.withLockUnchecked { s in
            s.cacheHitCount &+= UInt64(count)
            Self.recordMappedSizesLocked(&s.readSizes, items: items) { project($0).length }
            Self.recordBatchDistributionsLocked(
                &s,
                kind: .read,
                count: count,
                frontendReceivedNanos: frontendReceivedNanos,
                admittedNanos: repliedNanos,
                repliedNanos: repliedNanos
            )
            Self.recordMappedTraceTailLocked(
                &s,
                items: items,
                firstEntrySequence: firstEntrySequence,
                connectionGeneration: connectionGeneration,
                kind: .read,
                fua: false,
                frontendReceivedNanos: frontendReceivedNanos,
                admittedNanos: repliedNanos,
                dispatchedNanos: repliedNanos,
                completedNanos: repliedNanos,
                repliedNanos: repliedNanos,
                project: project
            )
        }
    }

    /// Single-lock batch recorder for read-ahead RAM cache hits (collapses `3*N`
    /// unfair-lock acquisitions into 1 for a coalesced batch).
    public func recordReadAheadCacheHitBatch(
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        firstEntrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        repliedNanos: UInt64
    ) {
        recordReadAheadCacheHitMapped(
            items,
            firstEntrySequence: firstEntrySequence,
            connectionGeneration: connectionGeneration,
            frontendReceivedNanos: frontendReceivedNanos,
            repliedNanos: repliedNanos,
            project: { $0 }
        )
    }

    /// Single-lock, zero-allocation start recorder for a single direct read.
    public func recordDirectReadStart(
        length: Int,
        recordCacheMiss: Bool,
        recordRequestCounters: Bool,
        inFlightBytes: Int
    ) {
        state.withLock { s in
            if recordRequestCounters {
                s.readSizes.append(length)
                if recordCacheMiss {
                    s.cacheMissCount &+= 1
                }
            }
            Self.enterInFlightLocked(&s, commands: 1, bytes: inFlightBytes)
        }
    }

    /// Single-lock, zero-intermediate-allocation start recorder for a direct coalesced read batch.
    public func recordDirectReadMappedStart<C: Collection>(
        _ items: C,
        recordCacheMiss: Bool,
        recordRequestCounters: Bool,
        inFlightBytes: Int,
        lengthOf: (C.Element) -> Int
    ) {
        state.withLockUnchecked { s in
            if recordRequestCounters {
                Self.recordMappedSizesLocked(&s.readSizes, items: items, lengthOf: lengthOf)
                if recordCacheMiss {
                    s.cacheMissCount &+= UInt64(items.count)
                }
            }
            Self.enterInFlightLocked(&s, commands: 1, bytes: inFlightBytes)
        }
    }

    /// Single-lock start recorder for a direct coalesced read batch (`recordReadRequest`
    /// + optional `recordCacheLookup(hit: false)` + `enterInFlight`).
    public func recordDirectReadBatchStart(
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        recordCacheMiss: Bool,
        recordRequestCounters: Bool,
        inFlightBytes: Int
    ) {
        recordDirectReadMappedStart(
            items,
            recordCacheMiss: recordCacheMiss,
            recordRequestCounters: recordRequestCounters,
            inFlightBytes: inFlightBytes,
            lengthOf: { $0.length }
        )
    }

    /// Single-lock, zero-allocation start recorder for a single direct write.
    public func recordDirectWriteStart(
        length: Int,
        inFlightBytes: Int
    ) {
        state.withLock { s in
            s.writeSizes.append(length)
            s.alignedWriteCount &+= 1
            Self.enterInFlightLocked(&s, commands: 1, bytes: inFlightBytes)
        }
    }

    /// Single-lock, zero-intermediate-allocation start recorder for a direct coalesced write batch.
    public func recordDirectWriteMappedStart<C: Collection>(
        _ items: C,
        inFlightBytes: Int,
        lengthOf: (C.Element) -> Int
    ) {
        let count = items.count
        state.withLockUnchecked { s in
            Self.recordMappedSizesLocked(&s.writeSizes, items: items, lengthOf: lengthOf)
            s.alignedWriteCount &+= UInt64(count)
            if count > 1 {
                s.coalescedWriteGroupCount &+= 1
                s.coalescedWriteRequestCount &+= UInt64(count)
            }
            Self.enterInFlightLocked(&s, commands: 1, bytes: inFlightBytes)
        }
    }

    /// Single-lock start recorder for a direct coalesced write batch (`recordWriteRequest`
    /// + `recordCoalescedWrite` + `enterInFlight`).
    public func recordDirectWriteBatchStart(
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        inFlightBytes: Int
    ) {
        recordDirectWriteMappedStart(
            items,
            inFlightBytes: inFlightBytes,
            lengthOf: { $0.length }
        )
    }

    /// Single-lock, zero-allocation completion recorder for a single direct read/write/flush,
    /// optionally retiring in-flight command/byte counters in the same lock acquisition.
    public func recordDirectOperationComplete(
        kind: SCSIOperationKind,
        scsiNanoseconds: UInt64,
        fua: Bool = false,
        taskTag: UInt64,
        offset: UInt64,
        length: Int,
        entrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64,
        leaveInFlightCommands: Int = 0,
        leaveInFlightBytes: Int = 0
    ) {
        let traceKind: IORequestTrace.OperationKind
        switch kind {
        case .read: traceKind = .read
        case .write: traceKind = .write
        case .flush: traceKind = .flush
        }
        state.withLock { s in
            Self.recordSCSICompletionLocked(&s, kind: kind, nanoseconds: scsiNanoseconds, fua: fua)
            Self.recordRequestTraceLocked(
                &s,
                IORequestTrace(
                    requestID: taskTag,
                    entrySequence: entrySequence,
                    connectionGeneration: connectionGeneration,
                    kind: traceKind,
                    byteOffset: offset,
                    byteLength: length,
                    fua: fua,
                    frontendReceivedNanos: frontendReceivedNanos,
                    schedulerAdmittedNanos: admittedNanos,
                    transportDispatchedNanos: dispatchedNanos,
                    backendCompletedNanos: completedNanos,
                    frontendRepliedNanos: repliedNanos
                ),
                updateDistributions: true
            )
            if leaveInFlightCommands > 0 || leaveInFlightBytes > 0 {
                Self.leaveInFlightLocked(&s, commands: leaveInFlightCommands, bytes: leaveInFlightBytes)
            }
        }
    }

    /// Single-lock, zero-intermediate-allocation completion recorder for direct read/write/flush batches
    /// using O(1) repeated histogram updates and optional fused `leaveInFlight`.
    public func recordDirectOperationMappedComplete<C: RandomAccessCollection>(
        kind: SCSIOperationKind,
        scsiNanoseconds: UInt64,
        fua: Bool = false,
        items: C,
        firstEntrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64,
        leaveInFlightCommands: Int = 0,
        leaveInFlightBytes: Int = 0,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let traceKind: IORequestTrace.OperationKind
        switch kind {
        case .read: traceKind = .read
        case .write: traceKind = .write
        case .flush: traceKind = .flush
        }
        let count = items.count
        state.withLockUnchecked { s in
            Self.recordSCSICompletionLocked(&s, kind: kind, nanoseconds: scsiNanoseconds, fua: fua)
            if count > 0 {
                Self.recordBatchDistributionsLocked(
                    &s,
                    kind: traceKind,
                    count: count,
                    frontendReceivedNanos: frontendReceivedNanos,
                    admittedNanos: admittedNanos,
                    repliedNanos: repliedNanos
                )
                Self.recordMappedTraceTailLocked(
                    &s,
                    items: items,
                    firstEntrySequence: firstEntrySequence,
                    connectionGeneration: connectionGeneration,
                    kind: traceKind,
                    fua: fua,
                    frontendReceivedNanos: frontendReceivedNanos,
                    admittedNanos: admittedNanos,
                    dispatchedNanos: dispatchedNanos,
                    completedNanos: completedNanos,
                    repliedNanos: repliedNanos,
                    project: project
                )
            }
            if leaveInFlightCommands > 0 || leaveInFlightBytes > 0 {
                Self.leaveInFlightLocked(&s, commands: leaveInFlightCommands, bytes: leaveInFlightBytes)
            }
        }
    }

    /// Single-lock completion recorder for direct read/write/flush batches
    /// (`recordSCSICompletion` + all per-item `recordRequestTrace(..., updateDistributions: true)`).
    public func recordDirectOperationBatchComplete(
        kind: SCSIOperationKind,
        scsiNanoseconds: UInt64,
        fua: Bool = false,
        items: [(taskTag: UInt64, offset: UInt64, length: Int)],
        firstEntrySequence: UInt64,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64
    ) {
        recordDirectOperationMappedComplete(
            kind: kind,
            scsiNanoseconds: scsiNanoseconds,
            fua: fua,
            items: items,
            firstEntrySequence: firstEntrySequence,
            connectionGeneration: connectionGeneration,
            frontendReceivedNanos: frontendReceivedNanos,
            admittedNanos: admittedNanos,
            dispatchedNanos: dispatchedNanos,
            completedNanos: completedNanos,
            repliedNanos: repliedNanos,
            project: { $0 }
        )
    }

    /// Zero-allocation single-item recorder for read-ahead RAM cache hits
    /// that allocates its monotonic `entrySequence` under the same telemetry lock.
    public func recordReadAheadCacheHitAutoSequence(
        taskTag: UInt64,
        offset: UInt64,
        length: Int,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        repliedNanos: UInt64
    ) {
        state.withLock { s in
            s.nextAutoEntrySequence &+= 1
            let entrySequence = s.nextAutoEntrySequence
            s.cacheHitCount &+= 1
            s.readSizes.append(length)
            Self.recordRequestTraceLocked(
                &s,
                IORequestTrace(
                    requestID: taskTag,
                    entrySequence: entrySequence,
                    connectionGeneration: connectionGeneration,
                    kind: .read,
                    byteOffset: offset,
                    byteLength: length,
                    fua: false,
                    frontendReceivedNanos: frontendReceivedNanos,
                    schedulerAdmittedNanos: repliedNanos,
                    transportDispatchedNanos: repliedNanos,
                    backendCompletedNanos: repliedNanos,
                    frontendRepliedNanos: repliedNanos
                ),
                updateDistributions: true
            )
        }
    }

    /// Single-lock, zero-intermediate-allocation batch recorder for read-ahead RAM cache hits
    /// that allocates monotonic `entrySequence` values inside the same telemetry lock.
    public func recordReadAheadCacheHitMappedAutoSequence<C: RandomAccessCollection>(
        _ items: C,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        repliedNanos: UInt64,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let count = items.count
        guard count > 0 else { return }
        state.withLockUnchecked { s in
            let firstSeq = s.nextAutoEntrySequence &+ 1
            s.nextAutoEntrySequence &+= UInt64(count)
            s.cacheHitCount &+= UInt64(count)
            Self.recordMappedSizesLocked(&s.readSizes, items: items) { project($0).length }
            Self.recordBatchDistributionsLocked(
                &s,
                kind: .read,
                count: count,
                frontendReceivedNanos: frontendReceivedNanos,
                admittedNanos: repliedNanos,
                repliedNanos: repliedNanos
            )
            Self.recordMappedTraceTailLocked(
                &s,
                items: items,
                firstEntrySequence: firstSeq,
                connectionGeneration: connectionGeneration,
                kind: .read,
                fua: false,
                frontendReceivedNanos: frontendReceivedNanos,
                admittedNanos: repliedNanos,
                dispatchedNanos: repliedNanos,
                completedNanos: repliedNanos,
                repliedNanos: repliedNanos,
                project: project
            )
        }
    }

    /// Single-lock completion recorder for a single direct operation that allocates
    /// its monotonic `entrySequence` inside the same telemetry lock.
    public func recordDirectOperationCompleteAutoSequence(
        kind: SCSIOperationKind,
        scsiNanoseconds: UInt64,
        fua: Bool = false,
        taskTag: UInt64,
        offset: UInt64,
        length: Int,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64,
        leaveInFlightCommands: Int = 0,
        leaveInFlightBytes: Int = 0
    ) {
        let traceKind: IORequestTrace.OperationKind
        switch kind {
        case .read: traceKind = .read
        case .write: traceKind = .write
        case .flush: traceKind = .flush
        }
        state.withLock { s in
            s.nextAutoEntrySequence &+= 1
            let entrySequence = s.nextAutoEntrySequence
            Self.recordSCSICompletionLocked(&s, kind: kind, nanoseconds: scsiNanoseconds, fua: fua)
            Self.recordRequestTraceLocked(
                &s,
                IORequestTrace(
                    requestID: taskTag,
                    entrySequence: entrySequence,
                    connectionGeneration: connectionGeneration,
                    kind: traceKind,
                    byteOffset: offset,
                    byteLength: length,
                    fua: fua,
                    frontendReceivedNanos: frontendReceivedNanos,
                    schedulerAdmittedNanos: admittedNanos,
                    transportDispatchedNanos: dispatchedNanos,
                    backendCompletedNanos: completedNanos,
                    frontendRepliedNanos: repliedNanos
                ),
                updateDistributions: true
            )
            if leaveInFlightCommands > 0 || leaveInFlightBytes > 0 {
                Self.leaveInFlightLocked(&s, commands: leaveInFlightCommands, bytes: leaveInFlightBytes)
            }
        }
    }

    /// Single-lock batch completion recorder for direct operations that allocates
    /// monotonic `entrySequence` values inside the same telemetry lock.
    public func recordDirectOperationMappedCompleteAutoSequence<C: RandomAccessCollection>(
        kind: SCSIOperationKind,
        scsiNanoseconds: UInt64,
        fua: Bool = false,
        items: C,
        connectionGeneration: UInt64,
        frontendReceivedNanos: UInt64,
        admittedNanos: UInt64,
        dispatchedNanos: UInt64,
        completedNanos: UInt64,
        repliedNanos: UInt64,
        leaveInFlightCommands: Int = 0,
        leaveInFlightBytes: Int = 0,
        project: (C.Element) -> (taskTag: UInt64, offset: UInt64, length: Int)
    ) {
        let traceKind: IORequestTrace.OperationKind
        switch kind {
        case .read: traceKind = .read
        case .write: traceKind = .write
        case .flush: traceKind = .flush
        }
        let count = items.count
        state.withLockUnchecked { s in
            Self.recordSCSICompletionLocked(&s, kind: kind, nanoseconds: scsiNanoseconds, fua: fua)
            if count > 0 {
                let firstSeq = s.nextAutoEntrySequence &+ 1
                s.nextAutoEntrySequence &+= UInt64(count)
                Self.recordBatchDistributionsLocked(
                    &s,
                    kind: traceKind,
                    count: count,
                    frontendReceivedNanos: frontendReceivedNanos,
                    admittedNanos: admittedNanos,
                    repliedNanos: repliedNanos
                )
                Self.recordMappedTraceTailLocked(
                    &s,
                    items: items,
                    firstEntrySequence: firstSeq,
                    connectionGeneration: connectionGeneration,
                    kind: traceKind,
                    fua: fua,
                    frontendReceivedNanos: frontendReceivedNanos,
                    admittedNanos: admittedNanos,
                    dispatchedNanos: dispatchedNanos,
                    completedNanos: completedNanos,
                    repliedNanos: repliedNanos,
                    project: project
                )
            }
            if leaveInFlightCommands > 0 || leaveInFlightBytes > 0 {
                Self.leaveInFlightLocked(&s, commands: leaveInFlightCommands, bytes: leaveInFlightBytes)
            }
        }
    }

    /// Returns the most recent `<= 64` traced requests in chronological order.
    public func recentRequestTraces() -> [IORequestTrace] {
        state.withLock { s in
            guard s.recentTraces.count == Self.maxRetainedTraces, s.recentTraceWriteIndex > 0 else {
                return s.recentTraces
            }
            let head = s.recentTraces[s.recentTraceWriteIndex...]
            let tail = s.recentTraces[..<s.recentTraceWriteIndex]
            return Array(head + tail)
        }
    }

    public var totalTracedRequestCount: UInt64 {
        state.withLock { $0.tracedRequestCount }
    }

    /// O(1) lock-lightweight scalar snapshot of live counters and gauges.
    ///
    /// Deliberately reads ONLY primitive fields inside `state` without copying
    /// any sample arrays or histogram buffers, preventing Copy-on-Write
    /// reallocations on the I/O hot path during frequent UI monitoring polls.
    public func liveCounters(
        sampledAtUptimeNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> IOTelemetryLiveCounters {
        state.withLock { s in
            let useReqRead = s.requestReadNanos.totalCount > 0
            let useReqWrite = s.requestWriteNanos.totalCount > 0
            let useReqFlush = s.requestFlushNanos.totalCount > 0
            let hasReqSamples = useReqRead || useReqWrite || useReqFlush
            return IOTelemetryLiveCounters(
                sampledAtUptimeNanos: sampledAtUptimeNanos,
                readOps: UInt64(max(0, s.readSizes.totalCount)),
                readBytes: s.readSizes.totalBytes,
                writeOps: UInt64(max(0, s.writeSizes.totalCount)),
                writeBytes: s.writeSizes.totalBytes,
                flushOps: s.flushCount,
                currentInFlightCommands: s.currentInFlightCommands,
                maxInFlightCommands: s.maxInFlightCommands,
                currentInFlightBytes: s.currentInFlightBytes,
                maxInFlightBytes: s.maxInFlightBytes,
                readLatencyCount: UInt64(max(0, useReqRead ? s.requestReadNanos.totalCount : s.scsiReadNanos.totalCount)),
                readLatencySumNanos: useReqRead ? s.requestReadNanos.sumNanoseconds : s.scsiReadNanos.sumNanoseconds,
                readLatencyMaxNanos: useReqRead ? s.requestReadNanos.maxNanoseconds : s.scsiReadNanos.maxNanoseconds,
                writeLatencyCount: UInt64(max(0, useReqWrite ? s.requestWriteNanos.totalCount : s.scsiWriteNanos.totalCount)),
                writeLatencySumNanos: useReqWrite ? s.requestWriteNanos.sumNanoseconds : s.scsiWriteNanos.sumNanoseconds,
                writeLatencyMaxNanos: useReqWrite ? s.requestWriteNanos.maxNanoseconds : s.scsiWriteNanos.maxNanoseconds,
                flushLatencyCount: UInt64(max(0, useReqFlush ? s.requestFlushNanos.totalCount : s.scsiFlushNanos.totalCount)),
                flushLatencySumNanos: useReqFlush ? s.requestFlushNanos.sumNanoseconds : s.scsiFlushNanos.sumNanoseconds,
                flushLatencyMaxNanos: useReqFlush ? s.requestFlushNanos.maxNanoseconds : s.scsiFlushNanos.maxNanoseconds,
                slowOperationCount: hasReqSamples ? s.requestSlowOperationCount : s.scsiSlowOperationCount,
                fuaWriteCount: s.fuaWriteCount,
                nonFuaWriteCount: s.nonFuaWriteCount,
                cacheHitCount: s.cacheHitCount,
                cacheMissCount: s.cacheMissCount,
                coalescedWriteGroupCount: s.coalescedWriteGroupCount,
                coalescedWriteRequestCount: s.coalescedWriteRequestCount,
                backpressureWaitCount: s.backpressureWaitCount,
                rangeConflictWaitCount: s.rangeConflictWaitCount,
                alignedWriteCount: s.alignedWriteCount,
                partialBlockRMWCount: s.partialBlockRMWCount
            )
        }
    }

    public func snapshot(
        sessionID: String,
        targetIQN: String,
        lun: UInt64,
        schedulerPolicy: String,
        connectionGeneration: UInt64,
        writeThroughEnabled: Bool
    ) -> IOTelemetryReport {
        let s = state.withLock { $0 }
        let meanCommands: Double
        let meanBytes: Double
        if s.inFlightSampleCount > 0 {
            meanCommands = ((Double(s.inFlightCommandSamplesSum) / Double(s.inFlightSampleCount)) * 1000.0).rounded() / 1000.0
            meanBytes = ((Double(s.inFlightBytesSamplesSum) / Double(s.inFlightSampleCount)) * 100.0).rounded() / 100.0
        } else {
            meanCommands = 0
            meanBytes = 0
        }

        let totalCacheLookups = s.cacheHitCount &+ s.cacheMissCount
        let cacheHitRatio = totalCacheLookups > 0
            ? ((Double(s.cacheHitCount) / Double(totalCacheLookups)) * 10000.0).rounded() / 10000.0
            : 0.0

        let totalWrites = s.alignedWriteCount &+ s.partialBlockRMWCount
        let rmwRatio = totalWrites > 0
            ? ((Double(s.partialBlockRMWCount) / Double(totalWrites)) * 10000.0).rounded() / 10000.0
            : 0.0

        let scsiReadDist = s.scsiReadNanos.toDistribution()
        let scsiWriteDist = s.scsiWriteNanos.toDistribution()
        let scsiFlushDist = s.scsiFlushNanos.toDistribution()
        let reqReadDist = s.requestReadNanos.totalCount > 0 ? s.requestReadNanos.toDistribution() : scsiReadDist
        let reqWriteDist = s.requestWriteNanos.totalCount > 0 ? s.requestWriteNanos.toDistribution() : scsiWriteDist
        let reqFlushDist = s.requestFlushNanos.totalCount > 0 ? s.requestFlushNanos.toDistribution() : scsiFlushDist

        return IOTelemetryReport(
            schemaVersion: IOTelemetryReport.currentSchemaVersion,
            sessionID: sessionID,
            targetIQN: targetIQN,
            lun: lun,
            schedulerPolicy: schedulerPolicy,
            connectionGeneration: connectionGeneration,
            generatedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            readRequestSizes: s.readSizes.toSummary(),
            writeRequestSizes: s.writeSizes.toSummary(),
            concurrency: ConcurrencySummary(
                maxInFlightCommands: s.maxInFlightCommands,
                meanInFlightCommands: meanCommands,
                maxInFlightBytes: s.maxInFlightBytes,
                meanInFlightBytes: meanBytes,
                backpressureWaitCount: s.backpressureWaitCount,
                rangeConflictWaitCount: s.rangeConflictWaitCount,
                coalescedWriteGroupCount: s.coalescedWriteGroupCount,
                coalescedWriteRequestCount: s.coalescedWriteRequestCount
            ),
            lockWaitLatencyMs: s.lockWaitNanos.toDistribution(),
            schedulerWaitLatencyMs: s.schedulerWaitNanos.toDistribution(),
            xpcDurationMs: s.xpcDurationNanos.toDistribution(),
            requestReadLatencyMs: reqReadDist,
            requestWriteLatencyMs: reqWriteDist,
            requestFlushLatencyMs: reqFlushDist,
            scsiReadCompletionLatencyMs: scsiReadDist,
            scsiWriteCompletionLatencyMs: scsiWriteDist,
            scsiFlushCompletionLatencyMs: scsiFlushDist,
            persistence: PersistenceSummary(
                fuaWriteCount: s.fuaWriteCount,
                nonFuaWriteCount: s.nonFuaWriteCount,
                flushCount: s.flushCount,
                writeThroughEnabled: writeThroughEnabled
            ),
            cacheAndRMW: CacheAndRMWSummary(
                cacheHitCount: s.cacheHitCount,
                cacheMissCount: s.cacheMissCount,
                cacheHitRatio: cacheHitRatio,
                cacheInvalidationCount: s.cacheInvalidationCount,
                alignedWriteCount: s.alignedWriteCount,
                partialBlockRMWCount: s.partialBlockRMWCount,
                rmwRatio: rmwRatio
            )
        )
    }

    public static func encodeJSON(_ report: IOTelemetryReport, prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return try encoder.encode(report)
    }
}
