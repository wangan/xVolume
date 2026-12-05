import Foundation
import Testing
@testable import XVolumeCore

@Suite("IO Telemetry & JSON Schema")
struct IOTelemetryTests {
    @Test("Computes latency percentiles and request size summaries accurately")
    func percentilesAndSummaries() throws {
        let recorder = IOTelemetryRecorder()
        recorder.recordReadRequest(bytes: 4096)
        recorder.recordReadRequest(bytes: 65536)
        recorder.recordReadRequest(bytes: 262_144)
        recorder.recordReadRequest(bytes: 1_048_576)

        recorder.recordWriteRequest(bytes: 4096, isRMW: true)
        recorder.recordWriteRequest(bytes: 262_144, isRMW: false)
        recorder.recordWriteRequest(bytes: 262_144, isRMW: false)
        recorder.recordWriteRequest(bytes: 262_144, isRMW: false)

        for ms in [1, 2, 3, 4, 5, 6, 7, 8, 9, 100] {
            recorder.recordSCSICompletion(kind: .write, nanoseconds: UInt64(ms * 1_000_000), fua: true)
        }
        recorder.recordSCSICompletion(kind: .flush, nanoseconds: 5_000_000)
        recorder.recordLockWait(nanoseconds: 250_000)
        recorder.recordXPCDuration(nanoseconds: 1_500_000)
        recorder.recordCacheLookup(hit: true)
        recorder.recordCacheLookup(hit: true)
        recorder.recordCacheLookup(hit: true)
        recorder.recordCacheLookup(hit: false)
        recorder.recordCacheInvalidation()

        recorder.enterInFlight(commands: 4, bytes: 1_048_576)
        recorder.leaveInFlight(commands: 4, bytes: 1_048_576)

        let report = recorder.snapshot(
            sessionID: "test-session-1",
            targetIQN: "iqn.2026-11.io.wangan:test-lun",
            lun: 0,
            schedulerPolicy: IOSchedulerPolicy.defaultRangeOrdered.description,
            connectionGeneration: 2,
            writeThroughEnabled: true
        )

        #expect(report.schemaVersion == "1.0.0")
        #expect(report.connectionGeneration == 2)
        #expect(report.readRequestSizes.sampleCount == 4)
        #expect(report.readRequestSizes.minBytes == 4096)
        #expect(report.readRequestSizes.maxBytes == 1_048_576)
        #expect(report.writeRequestSizes.sampleCount == 4)
        #expect(report.cacheAndRMW.alignedWriteCount == 3)
        #expect(report.cacheAndRMW.partialBlockRMWCount == 1)
        #expect(report.cacheAndRMW.rmwRatio == 0.25)
        #expect(report.cacheAndRMW.cacheHitCount == 3)
        #expect(report.cacheAndRMW.cacheMissCount == 1)
        #expect(report.cacheAndRMW.cacheHitRatio == 0.75)
        #expect(report.cacheAndRMW.cacheInvalidationCount == 1)
        #expect(report.persistence.fuaWriteCount == 10)
        #expect(report.persistence.nonFuaWriteCount == 0)
        #expect(report.persistence.flushCount == 1)
        #expect(report.persistence.writeThroughEnabled == true)
        #expect(report.scsiWriteCompletionLatencyMs.sampleCount == 10)
        #expect(report.scsiWriteCompletionLatencyMs.minMs == 1.0)
        #expect(report.scsiWriteCompletionLatencyMs.maxMs == 100.0)
        #expect(report.scsiWriteCompletionLatencyMs.p50Ms == 5.5)
        #expect(report.scsiWriteCompletionLatencyMs.p99Ms > 90.0)
        #expect(report.concurrency.maxInFlightCommands == 4)
        #expect(report.concurrency.maxInFlightBytes == 1_048_576)

        let jsonData = try IOTelemetryRecorder.encodeJSON(report)
        let jsonString = String(decoding: jsonData, as: UTF8.self)
        #expect(jsonString.contains("\"schemaVersion\" : \"1.0.0\""))
        #expect(!jsonString.lowercased().contains("secret"))
        #expect(!jsonString.lowercased().contains("password"))

        let decoded = try JSONDecoder().decode(IOTelemetryReport.self, from: jsonData)
        #expect(decoded == report)
    }

    @Test("2,000,000 I/O telemetry events remain strictly bounded in memory and sample buffers")
    func boundedMemoryUnderTwoMillionEvents() {
        func currentResidentBytes() -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
                infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
                }
            }
            return kr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
        }

        let recorder = IOTelemetryRecorder()
        let rssBefore = currentResidentBytes()
        let eventCount = 2_000_000

        for i in 0..<eventCount {
            let bytes = (i % 2 == 0) ? 4096 : 262_144
            let latencyNanos = UInt64((i % 1024) + 1) * 1_000
            recorder.recordWriteRequest(bytes: bytes, isRMW: false)
            recorder.recordRequestCompletion(kind: .write, nanoseconds: latencyNanos)
            recorder.recordSCSICompletion(kind: .write, nanoseconds: latencyNanos, fua: true)
        }

        let rssAfter = currentResidentBytes()
        let rssDeltaBytes = rssAfter > rssBefore ? (rssAfter - rssBefore) : 0

        // Retained histogram buckets per series must never exceed maxRetainedSamplesPerSeries (4096).
        let cap = IOTelemetryRecorder.maxRetainedSamplesPerSeries
        #expect(recorder.totalRetainedSampleCount > 0)
        #expect(recorder.totalRetainedSampleCount <= 3 * cap)
        #expect(recorder.totalRetainedSampleCount <= 11 * cap)
        // Previously 2,000,000 events grew RSS by ~156 MiB; bounded full-stream histograms stay < 8 MiB.
        #expect(rssDeltaBytes < 8 * 1_048_576)

        let report = recorder.snapshot(
            sessionID: "bounded-2m",
            targetIQN: "iqn.2026-11.io.wangan:bounded",
            lun: 0,
            schedulerPolicy: "standard",
            connectionGeneration: 1,
            writeThroughEnabled: true
        )

        // Exact running totals must still reflect all 2,000,000 events.
        #expect(report.writeRequestSizes.sampleCount == eventCount)
        #expect(report.requestWriteLatencyMs.sampleCount == eventCount)
        #expect(report.scsiWriteCompletionLatencyMs.sampleCount == eventCount)
        #expect(report.persistence.fuaWriteCount == UInt64(eventCount))
        #expect(report.scsiWriteCompletionLatencyMs.minMs == 0.001)
        #expect(report.scsiWriteCompletionLatencyMs.maxMs == 1.024)
        #expect(report.scsiWriteCompletionLatencyMs.p50Ms >= 0.51 && report.scsiWriteCompletionLatencyMs.p50Ms <= 0.52)
    }

    @Test("Full-stream quantiles remain accurate under slow-then-fast (先慢后快) and fast-then-slow (先快后慢) 100,000-event streams")
    func fullStreamQuantilesUnderSlowThenFastAndFastThenSlow() {
        // Case 1 (先慢后快 A — Codex reproducer):
        // 100,000 requests: first 10,000 are 100ms (262,144B), remaining 90,000 are 1ms (4,096B).
        // True full-run p50 = 1ms, p95 = 100ms, p99 = 100ms, mean = 10.9ms.
        do {
            let recorder = IOTelemetryRecorder()
            for _ in 0..<10_000 {
                recorder.recordWriteRequest(bytes: 262_144, isRMW: false)
                recorder.recordRequestCompletion(kind: .write, nanoseconds: 100_000_000)
                recorder.recordSCSICompletion(kind: .write, nanoseconds: 100_000_000, fua: true)
            }
            for _ in 0..<90_000 {
                recorder.recordWriteRequest(bytes: 4096, isRMW: false)
                recorder.recordRequestCompletion(kind: .write, nanoseconds: 1_000_000)
                recorder.recordSCSICompletion(kind: .write, nanoseconds: 1_000_000, fua: true)
            }
            let report = recorder.snapshot(
                sessionID: "slow-then-fast-a",
                targetIQN: "iqn.2026-11.io.wangan:test",
                lun: 0,
                schedulerPolicy: "standard",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            let lat = report.requestWriteLatencyMs
            #expect(lat.sampleCount == 100_000)
            #expect(lat.minMs == 1.0)
            #expect(lat.maxMs == 100.0)
            #expect(lat.meanMs == 10.9)
            #expect(lat.p50Ms == 1.0)
            #expect(lat.p95Ms == 100.0)
            #expect(lat.p99Ms == 100.0)

            let sz = report.writeRequestSizes
            #expect(sz.sampleCount == 100_000)
            #expect(sz.p50Bytes == 4096)
            #expect(sz.p95Bytes == 262_144)
            #expect(sz.p99Bytes == 262_144)
        }

        // Case 2 (先慢后快 B — 90% slow followed by 10,000 fast tail):
        // First 90,000 are 100ms, last 10,000 are 1ms.
        // Even though the last 10,000 events are all 1ms, full-stream p50/p90/p95/p99 are all 100ms.
        do {
            let recorder = IOTelemetryRecorder()
            for _ in 0..<90_000 {
                recorder.recordRequestCompletion(kind: .read, nanoseconds: 100_000_000)
            }
            for _ in 0..<10_000 {
                recorder.recordRequestCompletion(kind: .read, nanoseconds: 1_000_000)
            }
            let report = recorder.snapshot(
                sessionID: "slow-then-fast-b",
                targetIQN: "iqn.2026-11.io.wangan:test",
                lun: 0,
                schedulerPolicy: "standard",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            let lat = report.requestReadLatencyMs
            #expect(lat.sampleCount == 100_000)
            #expect(lat.p50Ms == 100.0)
            #expect(lat.p90Ms == 100.0)
            #expect(lat.p95Ms == 100.0)
            #expect(lat.p99Ms == 100.0)
            #expect(lat.meanMs == 90.1)
        }

        // Case 3 (先快后慢 — 98% fast followed by 2,000 slow tail):
        // First 98,000 are 1ms (4,096B), last 2,000 are 100ms (262,144B).
        // A 4,096-sample tail ring window would see ~49% 100ms and falsely report p90=100ms, p95=100ms.
        // Full-stream quantiles must report p50=1ms, p90=1ms, p95=1ms, p99=100ms, mean=2.98ms.
        do {
            let recorder = IOTelemetryRecorder()
            for _ in 0..<98_000 {
                recorder.recordReadRequest(bytes: 4096)
                recorder.recordRequestCompletion(kind: .read, nanoseconds: 1_000_000)
            }
            for _ in 0..<2_000 {
                recorder.recordReadRequest(bytes: 262_144)
                recorder.recordRequestCompletion(kind: .read, nanoseconds: 100_000_000)
            }
            let report = recorder.snapshot(
                sessionID: "fast-then-slow",
                targetIQN: "iqn.2026-11.io.wangan:test",
                lun: 0,
                schedulerPolicy: "standard",
                connectionGeneration: 1,
                writeThroughEnabled: true
            )
            let lat = report.requestReadLatencyMs
            #expect(lat.sampleCount == 100_000)
            #expect(lat.minMs == 1.0)
            #expect(lat.maxMs == 100.0)
            #expect(lat.meanMs == 2.98)
            #expect(lat.p50Ms == 1.0)
            #expect(lat.p90Ms == 1.0)
            #expect(lat.p95Ms == 1.0)
            #expect(lat.p99Ms == 100.0)

            let sz = report.readRequestSizes
            #expect(sz.sampleCount == 100_000)
            #expect(sz.p50Bytes == 4096)
            #expect(sz.p95Bytes == 4096)
            #expect(sz.p99Bytes == 262_144)
        }
    }

    @Test("Zero-CoW liveCounters() and SessionRateDelta compute exact throughput, IOPS, and interval latency")
    func liveCountersAndRateDelta() {
        let recorder = IOTelemetryRecorder()
        let t0: UInt64 = 10_000_000_000
        let snap0 = recorder.liveCounters(sampledAtUptimeNanos: t0)
        #expect(snap0.readOps == 0)
        #expect(snap0.writeOps == 0)
        #expect(snap0.currentInFlightCommands == 0)

        recorder.enterInFlight(commands: 3, bytes: 786_432)
        recorder.recordReadRequest(bytes: 262_144)
        recorder.recordReadRequest(bytes: 262_144)
        recorder.recordRequestCompletion(kind: .read, nanoseconds: 2_000_000)
        recorder.recordRequestCompletion(kind: .read, nanoseconds: 4_000_000)
        recorder.recordWriteRequest(bytes: 1_048_576, isRMW: false)
        recorder.recordRequestCompletion(kind: .write, nanoseconds: 6_000_000)
        recorder.recordSCSICompletion(kind: .write, nanoseconds: 5_000_000, fua: true)
        recorder.recordSCSICompletion(kind: .flush, nanoseconds: 3_000_000)
        recorder.recordCacheLookup(hit: true)
        recorder.recordCacheLookup(hit: true)
        recorder.recordCacheLookup(hit: false)
        recorder.recordCoalescedWrite(mergedCount: 8)

        let t1: UInt64 = 12_000_000_000 // +2.0 seconds
        let snap1 = recorder.liveCounters(sampledAtUptimeNanos: t1)
        #expect(snap1.readOps == 2)
        #expect(snap1.readBytes == 524_288)
        #expect(snap1.writeOps == 1)
        #expect(snap1.writeBytes == 1_048_576)
        #expect(snap1.flushOps == 1)
        #expect(snap1.currentInFlightCommands == 3)
        #expect(snap1.maxInFlightCommands == 3)
        #expect(snap1.currentInFlightBytes == 786_432)
        #expect(snap1.fuaWriteCount == 1)
        #expect(snap1.coalescedWriteGroupCount == 1)
        #expect(snap1.coalescedWriteRequestCount == 8)
        #expect(snap1.coalesceMergeFactor == 8.0)
        #expect(snap1.cacheHitRatio != nil && abs(snap1.cacheHitRatio! - (2.0 / 3.0)) < 0.0001)

        let delta = SessionRateDelta.between(previous: snap0, current: snap1)
        #expect(delta.elapsedSeconds == 2.0)
        #expect(delta.readBytesPerSecond == 262_144.0)
        #expect(delta.writeBytesPerSecond == 524_288.0)
        #expect(delta.readIOPS == 1.0)
        #expect(delta.writeIOPS == 0.5)
        #expect(delta.flushOpsPerSecond == 0.5)
        #expect(delta.intervalReadLatencyMs == 3.0)
        #expect(delta.intervalWriteLatencyMs == 6.0)
        #expect(delta.intervalFlushLatencyMs == 3.0)

        // Idle interval -> 0 rates and nil interval latency
        let snap2 = recorder.liveCounters(sampledAtUptimeNanos: 14_000_000_000)
        let idle = SessionRateDelta.between(previous: snap1, current: snap2)
        #expect(idle.readBytesPerSecond == 0)
        #expect(idle.writeBytesPerSecond == 0)
        #expect(idle.intervalReadLatencyMs == nil)
        #expect(idle.intervalWriteLatencyMs == nil)

        // Guard against clock skew / tiny dt / regressed counters (no underflow or NaN)
        #expect(SessionRateDelta.between(previous: snap1, current: snap0) == .zero)
        let tiny = recorder.liveCounters(sampledAtUptimeNanos: t1 + 10_000_000) // 10 ms < 50 ms
        #expect(SessionRateDelta.between(previous: snap1, current: tiny) == .zero)
        let regressed = IOTelemetryLiveCounters(sampledAtUptimeNanos: t1 + 2_000_000_000)
        let clamped = SessionRateDelta.between(previous: snap1, current: regressed)
        #expect(clamped.readBytesPerSecond == 0)
        #expect(clamped.writeBytesPerSecond == 0)
        #expect(clamped.readIOPS == 0)

        recorder.leaveInFlight(commands: 3, bytes: 786_432)
        #expect(recorder.liveCounters().currentInFlightCommands == 0)
        #expect(recorder.liveCounters().maxInFlightCommands == 3)
    }

    @Test("liveCounters tracks flushLatencyMaxNanos, slowOperationCount without double counting, and decodes legacy payloads")
    func flushMaxSlowOpsAndBackwardCompatDecoding() throws {
        let recorder = IOTelemetryRecorder()
        // Fast read (2 ms) + slow flush trace (1.35 s) + matching SCSI flush completion (1.34 s)
        recorder.recordRequestCompletion(kind: .read, nanoseconds: 2_000_000)
        recorder.recordSCSICompletion(kind: .read, nanoseconds: 1_800_000)
        recorder.recordSCSICompletion(kind: .flush, nanoseconds: 1_340_000_000)
        let flushTrace = IORequestTrace(
            requestID: 1,
            entrySequence: 1,
            connectionGeneration: 1,
            kind: .flush,
            byteOffset: 0,
            byteLength: 0,
            fua: false,
            frontendReceivedNanos: 1_000_000_000,
            schedulerAdmittedNanos: 1_005_000_000,
            transportDispatchedNanos: 1_010_000_000,
            backendCompletedNanos: 2_350_000_000,
            frontendRepliedNanos: 2_350_000_000
        )
        recorder.recordRequestTrace(flushTrace, updateDistributions: true)

        let counters = recorder.liveCounters(sampledAtUptimeNanos: 3_000_000_000)
        #expect(counters.flushLatencyMaxNanos == 1_350_000_000)
        #expect(counters.slowOperationCount == 1) // counted once via request distribution, not doubled by SCSI completion
        #expect(abs(counters.longestLatencyMs - 1350.0) < 0.001)
        #expect(counters.cumulativeMeanFlushLatencyMs != nil && abs(counters.cumulativeMeanFlushLatencyMs! - 1350.0) < 0.001)

        // Legacy JSON missing flushLatencyMaxNanos and slowOperationCount must decode cleanly as 0.
        let legacyJSON = """
        {
          "sampledAtUptimeNanos": 1000,
          "readOps": 5,
          "readBytes": 20480,
          "writeOps": 2,
          "writeBytes": 8192,
          "flushOps": 1,
          "currentInFlightCommands": 0,
          "maxInFlightCommands": 4,
          "currentInFlightBytes": 0,
          "maxInFlightBytes": 16384,
          "readLatencyCount": 5,
          "readLatencySumNanos": 5000000,
          "readLatencyMaxNanos": 2000000,
          "writeLatencyCount": 2,
          "writeLatencySumNanos": 4000000,
          "writeLatencyMaxNanos": 3000000,
          "flushLatencyCount": 1,
          "flushLatencySumNanos": 50000000,
          "fuaWriteCount": 0,
          "nonFuaWriteCount": 2,
          "cacheHitCount": 3,
          "cacheMissCount": 2,
          "coalescedWriteGroupCount": 0,
          "coalescedWriteRequestCount": 0,
          "backpressureWaitCount": 0,
          "rangeConflictWaitCount": 0,
          "alignedWriteCount": 2,
          "partialBlockRMWCount": 0
        }
        """
        let decoded = try JSONDecoder().decode(IOTelemetryLiveCounters.self, from: Data(legacyJSON.utf8))
        #expect(decoded.flushLatencyMaxNanos == 0)
        #expect(decoded.slowOperationCount == 0)
        #expect(decoded.readOps == 5)
        #expect(abs(decoded.longestLatencyMs - 3.0) < 0.001)
    }

    @Test("Batched DirectSessionContext telemetry helpers match per-item counters, distributions, and traces identically")
    func batchedTelemetryMatchesPerItemRecording() {
        let perItem = IOTelemetryRecorder()
        let batched = IOTelemetryRecorder()

        let hitItems: [(taskTag: UInt64, offset: UInt64, length: Int)] = (0..<8).map { i in
            (taskTag: UInt64(100 + i), offset: UInt64(i * 4096), length: 4096)
        }
        let t0: UInt64 = 1_000_000_000
        let tHitReply: UInt64 = 1_000_250_000
        for (idx, it) in hitItems.enumerated() {
            perItem.recordReadRequest(bytes: it.length)
            perItem.recordCacheLookup(hit: true)
            perItem.recordRequestTrace(
                IORequestTrace(
                    requestID: it.taskTag,
                    entrySequence: UInt64(1 + idx),
                    connectionGeneration: 3,
                    kind: .read,
                    byteOffset: it.offset,
                    byteLength: it.length,
                    fua: false,
                    frontendReceivedNanos: t0,
                    schedulerAdmittedNanos: tHitReply,
                    transportDispatchedNanos: tHitReply,
                    backendCompletedNanos: tHitReply,
                    frontendRepliedNanos: tHitReply
                ),
                updateDistributions: true
            )
        }
        batched.recordReadAheadCacheHitBatch(
            items: hitItems,
            firstEntrySequence: 1,
            connectionGeneration: 3,
            frontendReceivedNanos: t0,
            repliedNanos: tHitReply
        )

        let writeItems: [(taskTag: UInt64, offset: UInt64, length: Int)] = (0..<4).map { i in
            (taskTag: UInt64(200 + i), offset: UInt64(65536 + i * 4096), length: 4096)
        }
        for it in writeItems {
            perItem.recordWriteRequest(bytes: it.length, isRMW: false)
        }
        perItem.recordCoalescedWrite(mergedCount: writeItems.count)
        perItem.enterInFlight(commands: 1, bytes: 16_384)
        perItem.recordSCSICompletion(kind: .write, nanoseconds: 3_000_000, fua: true)
        for (idx, it) in writeItems.enumerated() {
            perItem.recordRequestTrace(
                IORequestTrace(
                    requestID: it.taskTag,
                    entrySequence: UInt64(10 + idx),
                    connectionGeneration: 3,
                    kind: .write,
                    byteOffset: it.offset,
                    byteLength: it.length,
                    fua: true,
                    frontendReceivedNanos: t0,
                    schedulerAdmittedNanos: t0 + 100_000,
                    transportDispatchedNanos: t0 + 100_000,
                    backendCompletedNanos: t0 + 3_100_000,
                    frontendRepliedNanos: t0 + 3_100_000
                ),
                updateDistributions: true
            )
        }
        perItem.leaveInFlight(commands: 1, bytes: 16_384)

        batched.recordDirectWriteBatchStart(items: writeItems, inFlightBytes: 16_384)
        batched.recordDirectOperationBatchComplete(
            kind: .write,
            scsiNanoseconds: 3_000_000,
            fua: true,
            items: writeItems,
            firstEntrySequence: 10,
            connectionGeneration: 3,
            frontendReceivedNanos: t0,
            admittedNanos: t0 + 100_000,
            dispatchedNanos: t0 + 100_000,
            completedNanos: t0 + 3_100_000,
            repliedNanos: t0 + 3_100_000
        )
        batched.leaveInFlight(commands: 1, bytes: 16_384)

        let c1 = perItem.liveCounters(sampledAtUptimeNanos: 2_000_000_000)
        let c2 = batched.liveCounters(sampledAtUptimeNanos: 2_000_000_000)
        #expect(c1 == c2)
        #expect(perItem.recentRequestTraces() == batched.recentRequestTraces())
    }
}
