import Foundation
#if canImport(Network)
import Network
#endif
import os
import Testing
@testable import XVolumeCore
@testable import iSCSIKit

@Suite("iSCSI Protocol, Transport & CRC Performance Regressions", .timeLimit(.minutes(2)))
struct ISCSIPerfRegressionTests {

    // MARK: - Minimal Scripted Peer (no MockTarget dependency)

    private final class Peer: @unchecked Sendable {
        let pipe: any ConnectionTransport
        var serializer: PDUSerializer
        var deframer: PDUDeframer
        var statSN: UInt32 = 1
        var expCmdSN: UInt32 = 1
        var maxCmdSN: UInt32 = 64

        init(
            pipe: any ConnectionTransport,
            digests: DigestConfig = DigestConfig()
        ) {
            self.pipe = pipe
            self.serializer = PDUSerializer(digests: digests)
            self.deframer = PDUDeframer(digests: digests)
        }

        func nextPDU() async throws -> AnyPDU {
            try await withDeadline(.seconds(5)) { [self] in
                while true {
                    if let raw = try deframer.next() {
                        return try AnyPDU.decode(raw)
                    }
                    guard let chunk = try await pipe.receive() else {
                        throw ConnectionError.connectionLost("EOF")
                    }
                    deframer.append(chunk)
                }
            }
        }

        func send(_ pdu: some ProtocolDataUnit) async throws {
            try await pipe.send(serializer.serialize(pdu))
        }

        func nextStatSN() -> UInt32 {
            defer { statSN &+= 1 }
            return statSN
        }

        func performLogin(
            commandWindow: UInt32 = 64,
            initialR2T: Bool = true,
            immediateData: Bool = true,
            targetMRDSL: UInt32 = 8192,
            firstBurstLength: UInt32 = 65536,
            maxBurstLength: UInt32 = 262_144,
            digests: DigestConfig = DigestConfig()
        ) async throws {
            guard case .loginRequest(let req1) = try await nextPDU() else {
                throw ConnectionError.protocolError("expected security login request")
            }
            expCmdSN = req1.cmdSN
            maxCmdSN = req1.cmdSN &+ commandWindow &- 1
            var r1 = LoginResponsePDU()
            r1.transit = true
            r1.currentStage = .securityNegotiation
            r1.nextStage = .loginOperationalNegotiation
            r1.isid = req1.isid
            r1.tsih = 1
            r1.initiatorTaskTag = req1.initiatorTaskTag
            r1.statSN = nextStatSN()
            r1.expCmdSN = expCmdSN
            r1.maxCmdSN = maxCmdSN
            r1.dataSegment = TextParameters([("AuthMethod", "None")]).encode()
            try await send(r1)

            guard case .loginRequest(let req2) = try await nextPDU() else {
                throw ConnectionError.protocolError("expected operational login request")
            }
            var r2 = LoginResponsePDU()
            r2.transit = true
            r2.currentStage = .loginOperationalNegotiation
            r2.nextStage = .fullFeaturePhase
            r2.isid = req2.isid
            r2.tsih = 1
            r2.initiatorTaskTag = req2.initiatorTaskTag
            r2.statSN = nextStatSN()
            r2.expCmdSN = expCmdSN
            r2.maxCmdSN = maxCmdSN
            r2.dataSegment = TextParameters([
                ("InitialR2T", initialR2T ? "Yes" : "No"),
                ("ImmediateData", immediateData ? "Yes" : "No"),
                ("MaxRecvDataSegmentLength", String(targetMRDSL)),
                ("FirstBurstLength", String(firstBurstLength)),
                ("MaxBurstLength", String(maxBurstLength)),
                ("HeaderDigest", digests.headerDigest ? "CRC32C" : "None"),
                ("DataDigest", digests.dataDigest ? "CRC32C" : "None"),
                ("DefaultTime2Wait", "0"),
                ("DefaultTime2Retain", "0"),
                ("MaxOutstandingR2T", "1"),
                ("DataPDUInOrder", "Yes"),
                ("DataSequenceInOrder", "Yes"),
                ("ErrorRecoveryLevel", "0"),
            ]).encode()
            try await send(r2)
            serializer = PDUSerializer(digests: digests)
            deframer = PDUDeframer(digests: digests)
        }
    }

    private func makeLoginConfig(
        initialR2T: Bool = true,
        immediateData: Bool = true,
        offerDigests: Bool = false
    ) -> LoginConfig {
        var cfg = LoginConfig(
            initiatorName: "iqn.2026-11.io.wangan.xvolume:perf-test",
            sessionType: .normal,
            targetName: "iqn.2026-11.io.wangan.xvolume:perf-target"
        )
        cfg.desired.initialR2T = initialR2T
        cfg.desired.immediateData = immediateData
        cfg.desired.offerDigests = offerDigests
        return cfg
    }

    // MARK: - 1. 4-Way Hardware CRC32C Correctness & Throughput

    @Test("CRC32C 4-way hardware acceleration matches reference across all block/alignment boundaries")
    func crc32cFourWayMatchesReferenceAcrossAllBoundaries() {
        func referenceCRC32C(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                crc ^= UInt32(b)
                for _ in 0 ..< 8 {
                    crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1
                }
            }
            return crc ^ 0xFFFF_FFFF
        }

        // Cover every 4-way boundary (256/512/768/1024/2048/3072/4096/8192/65536/262144)
        // plus unaligned tail lengths (1..7 bytes).
        let lengths = [
            0, 1, 2, 3, 4, 5, 6, 7, 8, 15, 16, 48, 63, 64, 65,
            255, 256, 257, 511, 512, 513, 767, 768, 769,
            1023, 1024, 1025, 1031, 2047, 2048, 2049,
            3071, 3072, 3073, 4095, 4096, 4097, 4103,
            5120, 8191, 8192, 8199, 12288, 16385,
        ]
        var storage = [UInt8](repeating: 0, count: 16400)
        for i in 0 ..< storage.count {
            storage[i] = UInt8(truncatingIfNeeded: (i &* 131 &+ 17) ^ (i >> 5))
        }

        storage.withUnsafeBytes { full in
            for len in lengths {
                // Test both aligned (offset 0) and misaligned (offsets 1, 3, 7) slices.
                for alignOff in [0, 1, 3, 7] where alignOff + len <= storage.count {
                    let slice = UnsafeRawBufferPointer(
                        start: full.baseAddress!.advanced(by: alignOff),
                        count: len
                    )
                    let hw = CRC32C.checksum(slice)
                    let ref = referenceCRC32C(slice)
                    #expect(hw == ref, "CRC32C mismatch at len=\(len) alignOff=\(alignOff)")
                }
            }

            // Chained streaming across 4 KiB + 1 KiB + 8 B boundaries.
            let totalLen = 13579
            let fullSlice = UnsafeRawBufferPointer(start: full.baseAddress!, count: totalLen)
            let expected = CRC32C.checksum(fullSlice)
            for split in [0, 1, 7, 255, 1023, 1024, 4095, 4096, 4097, 8193, 13578, 13579] {
                var running = CRC32C.initial
                running = CRC32C.update(running, UnsafeRawBufferPointer(start: full.baseAddress!, count: split))
                running = CRC32C.update(
                    running,
                    UnsafeRawBufferPointer(start: full.baseAddress!.advanced(by: split), count: totalLen - split)
                )
                #expect(CRC32C.finalize(running) == expected, "Chained CRC32C mismatch at split=\(split)")
            }
        }

        // Verify wireBytes & appendWireBytes agree with little-endian RFC 7143 order.
        let value: UInt32 = 0x8A91_36AA
        let expectedWire = Data([0xAA, 0x36, 0x91, 0x8A])
        #expect(CRC32C.wireBytes(value) == expectedWire)
        var appended = Data([0x01, 0x02])
        CRC32C.appendWireBytes(value, to: &appended)
        #expect(appended == Data([0x01, 0x02, 0xAA, 0x36, 0x91, 0x8A]))
    }

    @Test("CRC32C throughput micro-benchmark on 4 KiB and 256 KiB payloads")
    func crc32cThroughputMicroBenchmark() {
        let buf256K = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 5) })
        let buf4K = Data(buf256K.prefix(4096))

        let clock = ContinuousClock()
        var sink: UInt32 = 0

        let iters256K = 512 // 128 MiB
        let t0 = clock.now
        for _ in 0 ..< iters256K {
            sink ^= CRC32C.checksum(buf256K)
        }
        let d256K = t0.duration(to: clock.now)

        let iters4K = 16_384 // 64 MiB
        let t1 = clock.now
        for _ in 0 ..< iters4K {
            sink ^= CRC32C.checksum(buf4K)
        }
        let d4K = t1.duration(to: clock.now)

        #expect(sink == 0) // even iteration counts XOR identically to 0
        let sec256 = Double(d256K.components.seconds) + Double(d256K.components.attoseconds) * 1e-18
        let sec4 = Double(d4K.components.seconds) + Double(d4K.components.attoseconds) * 1e-18
        let gibPerSec256 = (128.0 / 1024.0) / max(sec256, 1e-9)
        let gibPerSec4 = (64.0 / 1024.0) / max(sec4, 1e-9)
        print(String(format: "[perf] CRC32C: 256KiB=%.2f GiB/s (%.2fms/128MiB), 4KiB=%.2f GiB/s (%.2fms/64MiB)",
                     gibPerSec256, sec256 * 1000, gibPerSec4, sec4 * 1000))
        // Even in unoptimized Debug builds, hardware CRC32C easily exceeds 1 GiB/s.
        #expect(gibPerSec256 > 1.0)
        #expect(gibPerSec4 > 1.0)
    }

    // MARK: - 2. PDUSerializer Fast Paths & PDUDeframer.drain Zero-Copy Parity

    @Test("PDUSerializer fast paths produce byte-identical wire frames to generic encode() across all digest configs")
    func serializerFastPathsMatchGenericEncode() throws {
        let digestConfigs = [
            DigestConfig(headerDigest: false, dataDigest: false),
            DigestConfig(headerDigest: true, dataDigest: false),
            DigestConfig(headerDigest: false, dataDigest: true),
            DigestConfig(headerDigest: true, dataDigest: true),
        ]

        for digests in digestConfigs {
            let ser = PDUSerializer(digests: digests)

            // 1. READ(16) command PDU (no data segment)
            var readPDU = SCSICommandPDU()
            readPDU.read = true
            readPDU.lun = SCSITask.lunField(3)
            readPDU.initiatorTaskTag = 0x1234_5678
            readPDU.expectedDataTransferLength = 262_144
            readPDU.cmdSN = 42
            readPDU.expStatSN = 99
            readPDU.cdb = CDB.read16(lba: 0x0010_2030, blocks: 64, fua: true)
            let expectedRead = ser.serialize(readPDU)
            let fastRead = ser.serializeSCSICommand(
                read: true,
                write: false,
                attribute: .simple,
                lun: readPDU.lun,
                initiatorTaskTag: readPDU.initiatorTaskTag,
                expectedDataTransferLength: readPDU.expectedDataTransferLength,
                cmdSN: readPDU.cmdSN,
                expStatSN: readPDU.expStatSN,
                cdb: readPDU.cdb
            )
            #expect(fastRead == expectedRead)

            // 2. WRITE(16) with non-4-byte-aligned ImmediateData + multi-PDU unsolicited Data-Out tail
            let payload = Data((0 ..< 19_001).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 11) })
            let mrdsl = 8192
            var writeCmd = SCSICommandPDU()
            writeCmd.write = true
            writeCmd.final = false
            writeCmd.lun = SCSITask.lunField(0)
            writeCmd.initiatorTaskTag = 0xABCD_0001
            writeCmd.expectedDataTransferLength = UInt32(payload.count)
            writeCmd.cmdSN = 100
            writeCmd.expStatSN = 55
            writeCmd.cdb = CDB.write16(lba: 500, blocks: 38, fua: false)
            writeCmd.dataSegment = Data(payload[0 ..< mrdsl])

            var expectedWrite = ser.serialize(writeCmd)
            var dsn: UInt32 = 0
            var off = mrdsl
            while off < payload.count {
                let end = min(off + mrdsl, payload.count)
                var dataOut = DataOutPDU()
                dataOut.final = end == payload.count
                dataOut.lun = writeCmd.lun
                dataOut.initiatorTaskTag = writeCmd.initiatorTaskTag
                dataOut.targetTransferTag = 0xFFFF_FFFF
                dataOut.expStatSN = writeCmd.expStatSN
                dataOut.dataSN = dsn
                dataOut.bufferOffset = UInt32(off)
                dataOut.dataSegment = Data(payload[off ..< end])
                expectedWrite.append(ser.serialize(dataOut))
                dsn &+= 1
                off = end
            }

            let fastWrite = ser.serializeSCSICommand(
                read: false,
                write: true,
                attribute: .simple,
                lun: writeCmd.lun,
                initiatorTaskTag: writeCmd.initiatorTaskTag,
                expectedDataTransferLength: writeCmd.expectedDataTransferLength,
                cmdSN: writeCmd.cmdSN,
                expStatSN: writeCmd.expStatSN,
                cdb: writeCmd.cdb,
                writeData: payload,
                immediateLength: mrdsl,
                unsolicitedEnd: payload.count,
                targetMRDSL: mrdsl
            )
            #expect(fastWrite == expectedWrite)

            // 3. Split R2T Data-Out sequence with non-zero startingDataSN & markFinalPDU=false/true
            let (part1, count1) = ser.serializeDataOutSequence(
                itt: 0x77,
                lun: 0,
                ttt: 0x9999,
                expStatSN: 12,
                data: payload,
                range: 0 ..< 16_384,
                bufferOffsetBase: 0,
                maxSegmentLength: mrdsl,
                startingDataSN: 0,
                markFinalPDU: false
            )
            #expect(count1 == 2)
            let (part2, count2) = ser.serializeDataOutSequence(
                itt: 0x77,
                lun: 0,
                ttt: 0x9999,
                expStatSN: 12,
                data: payload,
                range: 16_384 ..< payload.count,
                bufferOffsetBase: 16_384,
                maxSegmentLength: mrdsl,
                startingDataSN: count1,
                markFinalPDU: true
            )
            #expect(count2 == 1)
            let (whole, wholeCount) = ser.serializeDataOutSequence(
                itt: 0x77,
                lun: 0,
                ttt: 0x9999,
                expStatSN: 12,
                data: payload,
                range: 0 ..< payload.count,
                bufferOffsetBase: 0,
                maxSegmentLength: mrdsl
            )
            #expect(wholeCount == 3)
            #expect(part1 + part2 == whole)
        }
    }

    @Test("PDUDeframer.drain zero-copy fast path and buffered path match append+next under arbitrary chunking and digest faults")
    func deframerDrainMatchesAppendNextAndDetectsFaults() throws {
        let digests = DigestConfig(headerDigest: true, dataDigest: true)
        let ser = PDUSerializer(digests: digests)

        var stream = Data()
        var expectedPDUs: [RawPDU] = []
        for idx in 0 ..< 16 {
            var pdu = DataInPDU()
            pdu.final = true
            pdu.statusPresent = true
            pdu.initiatorTaskTag = UInt32(idx + 1)
            pdu.statSN = UInt32(idx + 10)
            pdu.dataSN = 0
            pdu.bufferOffset = 0
            let len = (idx % 4 == 0) ? 0 : (idx * 513 + 3)
            pdu.dataSegment = Data((0 ..< len).map { UInt8(truncatingIfNeeded: $0 &+ idx) })
            let raw = pdu.encode()
            expectedPDUs.append(raw)
            stream.append(ser.serialize(raw))
        }

        // Test whole-stream fast path, exact-PDU fast path, and odd fragmented chunks (17B, 257B, 1009B).
        for step in [stream.count, 1009, 257, 17] {
            var deframer = PDUDeframer(digests: digests, maxDataSegmentLength: 65536)
            var decoded: [RawPDU] = []
            var cursor = 0
            while cursor < stream.count {
                let end = min(cursor + step, stream.count)
                let chunk = Data(stream[cursor ..< end])
                try deframer.drain(chunk) { borrowed in
                    decoded.append(borrowed.materialize())
                }
                cursor = end
            }
            #expect(deframer.buffered == 0)
            #expect(decoded == expectedPDUs, "drain mismatch at chunk step=\(step)")
        }

        // Header digest corruption caught on fast path (buffered == 0)
        var badHeader = ser.serialize(expectedPDUs[1])
        badHeader[20] ^= 0xFF
        var hdrDeframer = PDUDeframer(digests: digests)
        #expect(throws: PDUError.headerDigestMismatch) {
            try hdrDeframer.drain(badHeader) { _ in }
        }

        // Data digest corruption caught on fast path (buffered == 0)
        var badData = ser.serialize(expectedPDUs[1])
        badData[52 + 10] ^= 0x01
        var dataDeframer = PDUDeframer(digests: digests)
        #expect(throws: PDUError.dataDigestMismatch) {
            try dataDeframer.drain(badData) { _ in }
        }
    }

    // MARK: - 3. Targeted CmdSN Window Wakeups (Zero Thundering Herd & Cancel Safety)

    @Test("ISCSIConnection.updateWindow wakes strictly 1 waiter per opened CmdSN slot (zero thundering herd)")
    func updateWindowWakesOnlyOpenedSlots() async throws {
        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        let peer = Peer(pipe: tgtPipe)
        let connection = ISCSIConnection(transport: iniPipe, login: makeLoginConfig())

        let windowSize: UInt32 = 2
        let totalCommands = 34 // 2 fill window + 32 parked waiters
        async let loginResult = connection.login()
        try await peer.performLogin(commandWindow: windowSize)
        _ = try await loginResult

        let peerTask = Task { () throws -> [UInt32] in
            var seenCmdSNs: [UInt32] = []
            seenCmdSNs.reserveCapacity(totalCommands)

            // Wait until the initial window (2 commands) arrives and the other
            // 32 tasks have parked in `windowWaiters`.
            var inFlight: [SCSICommandPDU] = []
            for _ in 0 ..< Int(windowSize) {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected initial SCSI command")
                }
                seenCmdSNs.append(cmd.cmdSN)
                inFlight.append(cmd)
            }
            // Give the remaining 32 tasks a moment to park in `windowWaiters`.
            try await Task.sleep(for: .milliseconds(30))

            // Complete commands one at a time, advancing MaxCmdSN by EXACTLY 1
            // slot per completion. With thundering-herd wakeups this would do
            // ~528 wakeups; with targeted wakeups it must be exactly 32.
            while !inFlight.isEmpty {
                let done = inFlight.removeFirst()
                peer.expCmdSN = done.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var resp = SCSIResponsePDU()
                resp.status = 0x00
                resp.initiatorTaskTag = done.initiatorTaskTag
                resp.statSN = peer.nextStatSN()
                resp.expCmdSN = peer.expCmdSN
                resp.maxCmdSN = peer.maxCmdSN
                try await peer.send(resp)

                if seenCmdSNs.count < totalCommands {
                    guard case .scsiCommand(let nextCmd) = try await peer.nextPDU() else {
                        throw ConnectionError.protocolError("expected next SCSI command")
                    }
                    seenCmdSNs.append(nextCmd.cmdSN)
                    inFlight.append(nextCmd)
                }
            }
            return seenCmdSNs
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< totalCommands {
                group.addTask {
                    let res = try await connection.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
                    #expect(res.isGood)
                }
            }
            try await group.waitForAll()
        }

        let cmdSNs = try await peerTask.value
        #expect(cmdSNs.count == totalCommands)
        for i in 1 ..< cmdSNs.count {
            #expect(cmdSNs[i] == cmdSNs[i - 1] &+ 1, "CmdSN wire order must stay strictly sequential")
        }

        let wakeups = await connection.windowWakeupCount
        let expectedWaiters = UInt64(totalCommands - Int(windowSize))
        // Before the fix, 32 parked waiters woken 1 slot at a time produced
        // 32 + 31 + ... + 1 = 528 wakeups. Targeted wakeups produce <= 32.
        #expect(wakeups <= expectedWaiters,
                "Expected O(N) <= \(expectedWaiters) targeted window wakeups, got \(wakeups) (thundering herd!)")
        #expect(wakeups > 0, "Test must actually exercise parked window waiters")

        await connection.close()
    }

    @Test("Cancelling a woken window waiter hands the unused CmdSN slot to the next parked waiter without deadlocking")
    func cancelledWindowWaiterPassesPermitToNextWaiter() async throws {
        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        let peer = Peer(pipe: tgtPipe)
        let connection = ISCSIConnection(transport: iniPipe, login: makeLoginConfig())

        async let loginResult = connection.login()
        try await peer.performLogin(commandWindow: 1)
        _ = try await loginResult

        // Task 0 fills the single-slot CmdSN window.
        let t0 = Task { try await connection.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady())) }
        guard case .scsiCommand(let cmd0) = try await peer.nextPDU() else {
            Issue.record("expected cmd0")
            return
        }

        // Park 4 waiters behind the closed window; we will cancel waiters 1 and 2
        // right before/as the window opens by 1 slot and verify waiters 3 and 4
        // never deadlock.
        let t1 = Task { try await connection.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady())) }
        let t2 = Task { try await connection.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady())) }
        let t3 = Task { try await connection.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady())) }
        try await Task.sleep(for: .milliseconds(15))

        t1.cancel()
        t2.cancel()

        // Complete cmd0 and open exactly 1 slot.
        peer.expCmdSN = cmd0.cmdSN &+ 1
        peer.maxCmdSN &+= 1
        var resp0 = SCSIResponsePDU()
        resp0.status = 0x00
        resp0.initiatorTaskTag = cmd0.initiatorTaskTag
        resp0.statSN = peer.nextStatSN()
        resp0.expCmdSN = peer.expCmdSN
        resp0.maxCmdSN = peer.maxCmdSN
        try await peer.send(resp0)

        #expect((try await t0.value).isGood)
        _ = await t1.result
        _ = await t2.result

        // Waiter t3 MUST acquire the opened slot within the deadline (no deadlock!).
        guard case .scsiCommand(let cmd3) = try await peer.nextPDU() else {
            Issue.record("expected cmd3 after cancelled waiters released slot")
            return
        }
        #expect(cmd3.cmdSN == cmd0.cmdSN &+ 1)
        peer.expCmdSN = cmd3.cmdSN &+ 1
        peer.maxCmdSN &+= 1
        var resp3 = SCSIResponsePDU()
        resp3.status = 0x00
        resp3.initiatorTaskTag = cmd3.initiatorTaskTag
        resp3.statSN = peer.nextStatSN()
        resp3.expCmdSN = peer.expCmdSN
        resp3.maxCmdSN = peer.maxCmdSN
        try await peer.send(resp3)

        #expect((try await t3.value).isGood)
        await connection.close()
    }

    // MARK: - 4. Pipelined BatchSendTransport Coalescing & Strict Wire CmdSN Order

    private final class ObservingBatchTransport: BatchSendTransport, @unchecked Sendable {
        let base: MemoryPipe
        private let state = OSAllocatedUnfairLock(initialState: (
            singleSends: 0,
            batchSends: 0,
            maxBatchCount: 0,
            armedHold: Duration.zero
        ))

        init(base: MemoryPipe) {
            self.base = base
        }

        /// Arms a one-shot hold on the next `send(_:)` call (armed after login
        /// so concurrent full-feature commands deterministically queue and coalesce).
        func armNextSendHold(_ duration: Duration) {
            state.withLock { $0.armedHold = duration }
        }

        var metrics: (singleSends: Int, batchSends: Int, maxBatchCount: Int) {
            state.withLock { ($0.singleSends, $0.batchSends, $0.maxBatchCount) }
        }

        func send(_ data: Data) async throws {
            let hold: Duration = state.withLock { s in
                s.singleSends += 1
                let d = s.armedHold
                if d > .zero {
                    s.armedHold = .zero
                }
                return d
            }
            if hold > .zero {
                try? await Task.sleep(for: hold)
            }
            try await base.send(data)
        }

        func sendBatch(_ frames: [Data]) async throws {
            state.withLock { s in
                s.batchSends += 1
                s.maxBatchCount = max(s.maxBatchCount, frames.count)
            }
            var merged = Data()
            for f in frames { merged.append(f) }
            try await base.send(merged)
        }

        func receive() async throws -> Data? { try await base.receive() }
        func close() async { await base.close() }
    }

    @Test("OutboundSendPipeline pipelines and coalesces concurrent commands on BatchSendTransport in strict CmdSN FIFO order")
    func outboundPipelineCoalescesOnBatchSendTransport() async throws {
        let (iniRaw, tgtPipe) = MemoryPipe.pair()
        let batchTx = ObservingBatchTransport(base: iniRaw)
        let peer = Peer(pipe: tgtPipe)
        let conn = ISCSIConnection(transport: batchTx, login: makeLoginConfig())

        async let loginDone = conn.login()
        try await peer.performLogin(commandWindow: 64)
        _ = try await loginDone

        // Arm the 8ms hold AFTER login completes so the first full-feature PDU
        // pauses briefly while the remaining 31 concurrent commands enqueue and
        // deterministically coalesce into `sendBatch`.
        batchTx.armNextSendHold(.milliseconds(8))

        let total = 32
        let serverTask = Task { () throws -> [UInt32] in
            var seen: [UInt32] = []
            seen.reserveCapacity(total)
            for _ in 0 ..< total {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected SCSI command")
                }
                seen.append(cmd.cmdSN)
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var resp = SCSIResponsePDU()
                resp.status = 0x00
                resp.initiatorTaskTag = cmd.initiatorTaskTag
                resp.statSN = peer.nextStatSN()
                resp.expCmdSN = peer.expCmdSN
                resp.maxCmdSN = peer.maxCmdSN
                try await peer.send(resp)
            }
            return seen
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< total {
                group.addTask {
                    let res = try await conn.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
                    #expect(res.isGood)
                }
            }
            try await group.waitForAll()
        }

        let wireCmdSNs = try await serverTask.value
        #expect(wireCmdSNs.count == total)
        for i in 1 ..< wireCmdSNs.count {
            #expect(wireCmdSNs[i] == wireCmdSNs[i - 1] &+ 1, "BatchSendTransport must preserve strict CmdSN wire order")
        }
        let m = batchTx.metrics
        #expect(m.batchSends >= 1 && m.maxBatchCount >= 2,
                "Concurrent QD=32 commands on BatchSendTransport must coalesce into sendBatch (metrics: \(m))")
        await conn.close()
    }

    // MARK: - 5. Multi-PDU Data-In Reassembly & Coalesced R2T Data-Out

    @Test("Multi-PDU 256 KiB Data-In reassembly (phase-collapsed and separate response) and coalesced R2T Data-Out preserve exact payload integrity")
    func multiPDUDataInAndCoalescedR2TIntegrity() async throws {
        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        let peer = Peer(pipe: tgtPipe)
        let digests = DigestConfig(headerDigest: true, dataDigest: true)
        let connection = ISCSIConnection(
            transport: iniPipe,
            login: makeLoginConfig(initialR2T: true, immediateData: false, offerDigests: true)
        )

        async let loginDone = connection.login()
        try await peer.performLogin(
            commandWindow: 32,
            initialR2T: true,
            immediateData: false,
            targetMRDSL: 8192,
            firstBurstLength: 65536,
            maxBurstLength: 262_144,
            digests: digests
        )
        _ = try await loginDone

        let payload256K = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: ($0 &* 13 &+ 7) ^ ($0 >> 8)) })

        // Case A: 256 KiB READ delivered as 32 x 8 KiB Data-In PDUs with phase-collapsed S=1 on final PDU.
        async let readA = connection.execute(SCSITask(
            lun: 0,
            cdb: CDB.read16(lba: 0, blocks: 64),
            direction: .read(expectedLength: 262_144)
        ))
        guard case .scsiCommand(let cmdA) = try await peer.nextPDU() else {
            Issue.record("expected readA")
            return
        }
        peer.expCmdSN = cmdA.cmdSN &+ 1
        peer.maxCmdSN &+= 1
        var burstA = Data()
        for idx in 0 ..< 32 {
            var dataIn = DataInPDU()
            let isLast = idx == 31
            dataIn.final = isLast
            dataIn.statusPresent = isLast
            dataIn.status = 0x00
            dataIn.initiatorTaskTag = cmdA.initiatorTaskTag
            dataIn.dataSN = UInt32(idx)
            dataIn.bufferOffset = UInt32(idx * 8192)
            dataIn.statSN = isLast ? peer.nextStatSN() : peer.statSN
            dataIn.expCmdSN = peer.expCmdSN
            dataIn.maxCmdSN = peer.maxCmdSN
            dataIn.dataSegment = Data(payload256K[idx * 8192 ..< (idx + 1) * 8192])
            burstA.append(peer.serializer.serialize(dataIn))
        }
        try await tgtPipe.send(burstA)
        let resA = try await readA
        #expect(resA.isGood)
        #expect(resA.data.startIndex == 0)
        #expect(resA.data == payload256K)

        // Case B: 256 KiB READ delivered as 4 x 64 KiB Data-In PDUs followed by separate SCSIResponsePDU.
        async let readB = connection.execute(SCSITask(
            lun: 0,
            cdb: CDB.read16(lba: 64, blocks: 64),
            direction: .read(expectedLength: 262_144)
        ))
        guard case .scsiCommand(let cmdB) = try await peer.nextPDU() else {
            Issue.record("expected readB")
            return
        }
        peer.expCmdSN = cmdB.cmdSN &+ 1
        peer.maxCmdSN &+= 1
        for idx in 0 ..< 4 {
            var dataIn = DataInPDU()
            dataIn.final = idx == 3
            dataIn.statusPresent = false
            dataIn.initiatorTaskTag = cmdB.initiatorTaskTag
            dataIn.dataSN = UInt32(idx)
            dataIn.bufferOffset = UInt32(idx * 65536)
            dataIn.expCmdSN = peer.expCmdSN
            dataIn.maxCmdSN = peer.maxCmdSN
            dataIn.dataSegment = Data(payload256K[idx * 65536 ..< (idx + 1) * 65536])
            try await peer.send(dataIn)
        }
        var respB = SCSIResponsePDU()
        respB.status = 0x00
        respB.initiatorTaskTag = cmdB.initiatorTaskTag
        respB.statSN = peer.nextStatSN()
        respB.expCmdSN = peer.expCmdSN
        respB.maxCmdSN = peer.maxCmdSN
        try await peer.send(respB)
        let resB = try await readB
        #expect(resB.isGood)
        #expect(resB.data == payload256K)

        // Case C: 256 KiB WRITE solicited via R2T (targetMRDSL=8192 -> 32 Data-Out PDUs serialized in one pass).
        async let writeC = connection.execute(SCSITask(
            lun: 0,
            cdb: CDB.write16(lba: 128, blocks: 64),
            direction: .write(payload256K)
        ))
        guard case .scsiCommand(let cmdC) = try await peer.nextPDU() else {
            Issue.record("expected writeC")
            return
        }
        #expect(cmdC.dataSegment.isEmpty)
        peer.expCmdSN = cmdC.cmdSN &+ 1
        peer.maxCmdSN &+= 1
        var r2t = R2TPDU()
        r2t.initiatorTaskTag = cmdC.initiatorTaskTag
        r2t.targetTransferTag = 0x4242_0001
        r2t.statSN = peer.statSN
        r2t.expCmdSN = peer.expCmdSN
        r2t.maxCmdSN = peer.maxCmdSN
        r2t.r2tSN = 0
        r2t.bufferOffset = 0
        r2t.desiredDataTransferLength = 262_144
        try await peer.send(r2t)

        var receivedWrite = Data(capacity: 262_144)
        for expectedDSN in 0 ..< UInt32(32) {
            guard case .scsiDataOut(let dOut) = try await peer.nextPDU() else {
                Issue.record("expected Data-Out #\(expectedDSN)")
                return
            }
            #expect(dOut.initiatorTaskTag == cmdC.initiatorTaskTag)
            #expect(dOut.targetTransferTag == 0x4242_0001)
            #expect(dOut.dataSN == expectedDSN)
            #expect(dOut.bufferOffset == expectedDSN * 8192)
            #expect(dOut.final == (expectedDSN == 31))
            receivedWrite.append(dOut.dataSegment)
        }
        #expect(receivedWrite == payload256K)

        var respC = SCSIResponsePDU()
        respC.status = 0x00
        respC.initiatorTaskTag = cmdC.initiatorTaskTag
        respC.statSN = peer.nextStatSN()
        respC.expCmdSN = peer.expCmdSN
        respC.maxCmdSN = peer.maxCmdSN
        try await peer.send(respC)
        #expect((try await writeC).isGood)

        await connection.close()
    }

    // MARK: - 6. Nonisolated ISCSISession / ISCSIBlockDevice Hot Path & UncertainWriteOutcome

    @Test("Nonisolated ISCSISession & ISCSIBlockDevice handle concurrent QD=16 reads/writes, dynamic writeThrough, and uncertainWriteOutcome on write timeout")
    func sessionAndBlockDeviceNonisolatedHotPathAndWriteTimeoutSafety() async throws {
        let blockSize = 4096
        let blockCount: UInt64 = 256
        let disk = OSAllocatedUnfairLock<[UInt64: Data]>(initialState: [:])
        let observedWriteFUA = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let stallNextWrite = OSAllocatedUnfairLock<Bool>(initialState: false)
        let serverTasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

        for lba in 0 ..< UInt64(64) {
            disk.withLock { $0[lba] = Data(repeating: UInt8(0x20 + (lba & 0x3F)), count: blockSize) }
        }

        var policy = SessionPolicy()
        policy.nopInterval = nil
        policy.taskTimeout = .milliseconds(120)
        policy.taskRetries = 1
        policy.honorTime2Wait = false
        policy.recoveryBackoffBase = .milliseconds(5)
        policy.recoveryBackoffCap = .milliseconds(15)

        let session = ISCSISession(login: makeLoginConfig(), policy: policy) {
            let (ini, tgt) = MemoryPipe.pair()
            let peer = Peer(pipe: tgt)
            let t = Task {
                do {
                    try await peer.performLogin(commandWindow: 64)
                    while !Task.isCancelled {
                        let pdu = try await peer.nextPDU()
                        guard case .scsiCommand(let cmd) = pdu else { continue }
                        peer.expCmdSN = cmd.cmdSN &+ 1
                        peer.maxCmdSN &+= 1
                        let op = cmd.cdb.first ?? 0
                        if op == 0x9E {
                            // READ CAPACITY(16)
                            var cap = Data(count: 32)
                            cap.setBE64(blockCount - 1, 0)
                            cap.setBE32(UInt32(blockSize), 8)
                            var dIn = DataInPDU()
                            dIn.final = true
                            dIn.statusPresent = true
                            dIn.status = 0x00
                            dIn.initiatorTaskTag = cmd.initiatorTaskTag
                            dIn.statSN = peer.nextStatSN()
                            dIn.expCmdSN = peer.expCmdSN
                            dIn.maxCmdSN = peer.maxCmdSN
                            dIn.dataSegment = cap
                            try await peer.send(dIn)
                        } else if op == 0x88 {
                            // READ(16)
                            let lba = cmd.cdb.beU64(2)
                            let blocks = Int(cmd.cdb.beU32(10))
                            var out = Data(capacity: blocks * blockSize)
                            for b in 0 ..< blocks {
                                let blk = disk.withLock { $0[lba + UInt64(b)] ?? Data(count: blockSize) }
                                out.append(blk)
                            }
                            var dIn = DataInPDU()
                            dIn.final = true
                            dIn.statusPresent = true
                            dIn.status = 0x00
                            dIn.initiatorTaskTag = cmd.initiatorTaskTag
                            dIn.statSN = peer.nextStatSN()
                            dIn.expCmdSN = peer.expCmdSN
                            dIn.maxCmdSN = peer.maxCmdSN
                            dIn.dataSegment = out
                            try await peer.send(dIn)
                        } else if op == 0x8A {
                            // WRITE(16)
                            let fua = (cmd.cdb.u8(1) & 0x08) != 0
                            observedWriteFUA.withLock { $0.append(fua) }
                            if stallNextWrite.withLock({ $0 }) {
                                try await Task.sleep(for: .seconds(5))
                                continue
                            }
                            let lba = cmd.cdb.beU64(2)
                            let blocks = Int(cmd.cdb.beU32(10))
                            let payload = cmd.dataSegment
                            for b in 0 ..< blocks {
                                let slice = Data(payload[b * blockSize ..< (b + 1) * blockSize])
                                disk.withLock { $0[lba + UInt64(b)] = slice }
                            }
                            var resp = SCSIResponsePDU()
                            resp.status = 0x00
                            resp.initiatorTaskTag = cmd.initiatorTaskTag
                            resp.statSN = peer.nextStatSN()
                            resp.expCmdSN = peer.expCmdSN
                            resp.maxCmdSN = peer.maxCmdSN
                            try await peer.send(resp)
                        } else if op == 0x91 {
                            // SYNCHRONIZE CACHE(16)
                            var resp = SCSIResponsePDU()
                            resp.status = 0x00
                            resp.initiatorTaskTag = cmd.initiatorTaskTag
                            resp.statSN = peer.nextStatSN()
                            resp.expCmdSN = peer.expCmdSN
                            resp.maxCmdSN = peer.maxCmdSN
                            try await peer.send(resp)
                        }
                    }
                } catch {
                    await tgt.close()
                }
            }
            serverTasks.withLock { $0.append(t) }
            return ini
        }
        defer {
            Task {
                try? await session.logout()
                for t in serverTasks.withLock({ $0 }) { t.cancel() }
            }
        }

        try await session.activate()
        let device = ISCSIBlockDevice(session: session, lun: 0, maxTransferBytes: 16 * 1024, writeThrough: true)

        // Concurrent QD=16 reads (including multi-chunk 32 KiB reads across 16 KiB maxTransferBytes)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0 ..< 16 {
                group.addTask {
                    let data = try await device.read(offset: UInt64(i * blockSize), length: blockSize)
                    #expect(data == Data(repeating: UInt8(0x20 + (i & 0x3F)), count: blockSize))
                }
            }
            try await group.waitForAll()
        }
        let multiChunk = try await device.read(offset: 0, length: 32 * 1024)
        #expect(multiChunk.count == 32 * 1024)
        #expect(multiChunk[0] == 0x20 && multiChunk[7 * blockSize] == 0x27)

        // Verify dynamic setWriteThrough toggle is immediately observed by nonisolated write().
        try await device.write(offset: UInt64(100 * blockSize), data: Data(repeating: 0xAA, count: blockSize))
        await device.setWriteThrough(false)
        try await device.write(offset: UInt64(101 * blockSize), data: Data(repeating: 0xBB, count: blockSize))
        try await device.flush()
        #expect(observedWriteFUA.withLock { $0 } == [true, false])

        // Verify write timeout MUST surface `SessionError.uncertainWriteOutcome` (never replayed!).
        stallNextWrite.withLock { $0 = true }
        let beforeWrites = observedWriteFUA.withLock { $0.count }
        do {
            try await device.write(offset: UInt64(102 * blockSize), data: Data(repeating: 0xCC, count: blockSize))
            Issue.record("Expected uncertainWriteOutcome on timed-out write")
        } catch SessionError.uncertainWriteOutcome(let opcode, _) {
            #expect(opcode == 0x8A)
        }
        #expect(observedWriteFUA.withLock { $0.count } == beforeWrites + 1,
                "Mutating write must NEVER be replayed on timeout")

        // Subsequent reads recover cleanly on the re-established connection.
        stallNextWrite.withLock { $0 = false }
        let readAfterRecovery = try await device.read(offset: UInt64(100 * blockSize), length: blockSize)
        #expect(readAfterRecovery == Data(repeating: 0xAA, count: blockSize))
    }

    // MARK: - 7. End-to-End Pipeline & Reassembly Micro-Benchmark

    @Test("Micro-benchmark: multi-PDU 256 KiB Data-In reassembly and QD=16 4 KiB pipelined reads")
    func multiPDUReassemblyAndQD16PipelineMicroBenchmark() async throws {
        let (iniPipe, tgtPipe) = MemoryPipe.pair()
        let peer = Peer(pipe: tgtPipe)
        let connection = ISCSIConnection(transport: iniPipe, login: makeLoginConfig())

        async let loginDone = connection.login()
        try await peer.performLogin(commandWindow: 64)
        _ = try await loginDone

        let template256K = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let template4K = Data(template256K.prefix(4096))

        // Pre-serialize 32 x 8 KiB Data-In frames template offsets so server cost stays minimal.
        let rounds256K = 64 // 16 MiB across 64 * 32 = 2,048 Data-In PDUs
        let rounds4K = 512  // 512 x 4 KiB reads at QD=16

        let serverTask = Task {
            // Phase 1: serve `rounds256K` multi-PDU reads (32 x 8 KiB Data-In each).
            for _ in 0 ..< rounds256K {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected 256K read")
                }
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var burst = Data(capacity: 32 * (48 + 8192))
                for seg in 0 ..< 32 {
                    var dIn = DataInPDU()
                    let isLast = seg == 31
                    dIn.final = isLast
                    dIn.statusPresent = isLast
                    dIn.status = 0x00
                    dIn.initiatorTaskTag = cmd.initiatorTaskTag
                    dIn.dataSN = UInt32(seg)
                    dIn.bufferOffset = UInt32(seg * 8192)
                    dIn.statSN = isLast ? peer.nextStatSN() : peer.statSN
                    dIn.expCmdSN = peer.expCmdSN
                    dIn.maxCmdSN = peer.maxCmdSN
                    dIn.dataSegment = Data(template256K[seg * 8192 ..< (seg + 1) * 8192])
                    burst.append(peer.serializer.serialize(dIn))
                }
                try await tgtPipe.send(burst)
            }

            // Phase 2: serve `rounds4K` single-PDU 4 KiB reads.
            for _ in 0 ..< rounds4K {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected 4K read")
                }
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var dIn = DataInPDU()
                dIn.final = true
                dIn.statusPresent = true
                dIn.status = 0x00
                dIn.initiatorTaskTag = cmd.initiatorTaskTag
                dIn.dataSN = 0
                dIn.bufferOffset = 0
                dIn.statSN = peer.nextStatSN()
                dIn.expCmdSN = peer.expCmdSN
                dIn.maxCmdSN = peer.maxCmdSN
                dIn.dataSegment = template4K
                try await peer.send(dIn)
            }
        }

        let clock = ContinuousClock()

        // Measure Phase 1: multi-PDU 256 KiB reassembly (32 x 8 KiB PDUs each).
        let t0 = clock.now
        for _ in 0 ..< rounds256K {
            let res = try await connection.execute(SCSITask(
                lun: 0,
                cdb: CDB.read16(lba: 0, blocks: 64),
                direction: .read(expectedLength: 262_144)
            ))
            #expect(res.data.count == 262_144)
        }
        let d256 = t0.duration(to: clock.now)

        // Measure Phase 2: QD=16 pipelined 4 KiB reads.
        let t1 = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 16 {
                group.addTask {
                    for _ in 0 ..< (rounds4K / 16) {
                        let res = try await connection.execute(SCSITask(
                            lun: 0,
                            cdb: CDB.read16(lba: 0, blocks: 1),
                            direction: .read(expectedLength: 4096)
                        ))
                        #expect(res.data.count == 4096)
                    }
                }
            }
            try await group.waitForAll()
        }
        let d4K = t1.duration(to: clock.now)
        try await serverTask.value

        let sec256 = Double(d256.components.seconds) + Double(d256.components.attoseconds) * 1e-18
        let sec4K = Double(d4K.components.seconds) + Double(d4K.components.attoseconds) * 1e-18
        let mibPerSec = 16.0 / max(sec256, 1e-9)
        let iops4K = Double(rounds4K) / max(sec4K, 1e-9)
        print(String(format: "[perf] Multi-PDU 256KiB (32x8KiB): %.1f MiB/s (%.2fms/16MiB) | QD=16 4KiB: %.0f IOPS (%.2fms/%d ops)",
                     mibPerSec, sec256 * 1000, iops4K, sec4K * 1000, rounds4K))
        await connection.close()
    }

    #if canImport(Network)
    @Test("NetworkTransport receiveChunkSize accommodates a full 256 KiB Data-In PDU plus BHS and digests in one receive")
    func networkTransportReceiveChunkSizeCovers256KiBPDU() {
        let max256KiBPDU = 48 + 4 + 262_144 + 4
        #expect(NetworkTransport.receiveChunkSize >= max256KiBPDU)
        #expect(NetworkTransport.receiveChunkSize == 512 * 1024)
    }

    /// Minimal server-side `NWConnection` wrapper for loopback TCP testing without `MockTarget`.
    private final class LoopbackServerConnection: ConnectionTransport, @unchecked Sendable {
        let conn: NWConnection
        let queue = DispatchQueue(label: "io.wangan.xvolume.test.loopback-server")

        init(_ conn: NWConnection) {
            self.conn = conn
        }

        func start() async throws {
            let resumed = OSAllocatedUnfairLock(initialState: false)
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.withLock({ let prev = $0; $0 = true; return !prev }) {
                            c.resume()
                        }
                    case .failed(let err):
                        if resumed.withLock({ let prev = $0; $0 = true; return !prev }) {
                            c.resume(throwing: TransportError.connectFailed("\(err)"))
                        }
                    case .cancelled:
                        if resumed.withLock({ let prev = $0; $0 = true; return !prev }) {
                            c.resume(throwing: TransportError.closed)
                        }
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        }

        func send(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err { c.resume(throwing: TransportError.connectFailed("\(err)")) }
                    else { c.resume() }
                })
            }
        }

        func receive() async throws -> Data? {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, any Error>) in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { data, _, isComplete, err in
                    if let err { c.resume(throwing: TransportError.connectFailed("\(err)")) }
                    else if let data, !data.isEmpty { c.resume(returning: data) }
                    else if isComplete { c.resume(returning: nil) }
                    else { c.resume(returning: Data()) }
                }
            }
        }

        func close() async {
            conn.cancel()
        }
    }

    @Test("Real loopback TCP NetworkTransport executes pipelined QD=32 reads and 256 KiB single-receive Data-In with sendBatch")
    func loopbackTCPNetworkTransportPipelinedAnd256KiB() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        let queue = DispatchQueue(label: "io.wangan.xvolume.test.loopback-listener")

        let acceptState = OSAllocatedUnfairLock<(conn: NWConnection?, waiter: CheckedContinuation<NWConnection, any Error>?)>(
            initialState: (nil, nil)
        )
        listener.newConnectionHandler = { newConn in
            let waiter = acceptState.withLock { s -> CheckedContinuation<NWConnection, any Error>? in
                if let w = s.waiter {
                    s.waiter = nil
                    return w
                }
                s.conn = newConn
                return nil
            }
            waiter?.resume(returning: newConn)
        }

        let readyLock = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16 = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if readyLock.withLock({ let p = $0; $0 = true; return !p }) {
                        c.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let err):
                    if readyLock.withLock({ let p = $0; $0 = true; return !p }) {
                        c.resume(throwing: TransportError.connectFailed("\(err)"))
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }
        #expect(port != 0)

        let payload256K = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: ($0 &* 17 &+ 3) ^ ($0 >> 7)) })
        let payload4K = Data(payload256K.prefix(4096))

        let serverTask = Task {
            let rawConn: NWConnection = try await withCheckedThrowingContinuation { c in
                let existing = acceptState.withLock { s -> NWConnection? in
                    if let conn = s.conn {
                        s.conn = nil
                        return conn
                    }
                    s.waiter = c
                    return nil
                }
                if let existing { c.resume(returning: existing) }
            }
            let serverTx = LoopbackServerConnection(rawConn)
            try await serverTx.start()
            defer { Task { await serverTx.close() } }

            let peer = Peer(pipe: serverTx)
            try await peer.performLogin(commandWindow: 64)

            // Serve 32 x 4 KiB reads + 1 x 256 KiB read.
            for _ in 0 ..< 33 {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected SCSI command over TCP")
                }
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var dIn = DataInPDU()
                dIn.final = true
                dIn.statusPresent = true
                dIn.status = 0x00
                dIn.initiatorTaskTag = cmd.initiatorTaskTag
                dIn.dataSN = 0
                dIn.bufferOffset = 0
                dIn.statSN = peer.nextStatSN()
                dIn.expCmdSN = peer.expCmdSN
                dIn.maxCmdSN = peer.maxCmdSN
                dIn.dataSegment = cmd.expectedDataTransferLength == 262_144 ? payload256K : payload4K
                try await peer.send(dIn)
            }
        }

        let clientTx = try await NetworkTransport.connect(host: "127.0.0.1", port: port, timeout: .seconds(5))
        let connection = ISCSIConnection(transport: clientTx, login: makeLoginConfig())
        _ = try await connection.login()

        // QD=32 concurrent 4 KiB reads over real loopback TCP (exercises BatchSendTransport coalescing).
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 32 {
                group.addTask {
                    let res = try await connection.execute(SCSITask(
                        lun: 0,
                        cdb: CDB.read16(lba: 0, blocks: 1),
                        direction: .read(expectedLength: 4096)
                    ))
                    #expect(res.isGood)
                    #expect(res.data == payload4K)
                }
            }
            try await group.waitForAll()
        }

        // Single 256 KiB Data-In PDU over real loopback TCP.
        let big = try await connection.execute(SCSITask(
            lun: 0,
            cdb: CDB.read16(lba: 0, blocks: 64),
            direction: .read(expectedLength: 262_144)
        ))
        #expect(big.isGood)
        #expect(big.data == payload256K)

        try await serverTask.value
        await connection.close()
    }
    #endif

    @Test("Cancelled mid-send task drains cleanly when link is healthy and tears down after cancelledSendDrainGrace when wedged")
    func midSendCancellationDrainSafetyAndGraceTeardown() async throws {
        final class ControlledSendTransport: ConnectionTransport, @unchecked Sendable {
            let base: MemoryPipe
            let state = OSAllocatedUnfairLock(initialState: (
                delay: Duration.zero,
                hang: false,
                cancelInterrupted: 0
            ))

            init(base: MemoryPipe) { self.base = base }

            func send(_ data: Data) async throws {
                let (delay, hang) = state.withLock { ($0.delay, $0.hang) }
                if hang {
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        state.withLock { $0.cancelInterrupted += 1 }
                        throw TransportError.closed
                    }
                }
                if delay > .zero {
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        state.withLock { $0.cancelInterrupted += 1 }
                        throw TransportError.closed
                    }
                }
                try await base.send(data)
            }

            func receive() async throws -> Data? { try await base.receive() }
            func close() async { await base.close() }
        }

        // Part 1: Healthy delayed send (8ms < 500ms grace) -> cancelling caller MUST NOT tear down connection!
        let (ini1, tgt1) = MemoryPipe.pair()
        let ctrl1 = ControlledSendTransport(base: ini1)
        let peer1 = Peer(pipe: tgt1)
        let conn1 = ISCSIConnection(transport: ctrl1, login: makeLoginConfig(), cancelledSendDrainGrace: .milliseconds(500))
        async let login1 = conn1.login()
        try await peer1.performLogin(commandWindow: 16)
        _ = try await login1

        ctrl1.state.withLock { $0.delay = .milliseconds(8) }
        let specTask = Task {
            try await conn1.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        try await Task.sleep(for: .milliseconds(2))
        specTask.cancel()

        // Peer receives the committed command AND the subsequent ABORT TASK TMF without socket tear!
        guard case .scsiCommand(let cmd1) = try await peer1.nextPDU() else {
            Issue.record("expected committed command")
            return
        }
        peer1.expCmdSN = cmd1.cmdSN &+ 1
        peer1.maxCmdSN &+= 1
        var resp1 = SCSIResponsePDU()
        resp1.status = 0x00
        resp1.initiatorTaskTag = cmd1.initiatorTaskTag
        resp1.statSN = peer1.nextStatSN()
        resp1.expCmdSN = peer1.expCmdSN
        resp1.maxCmdSN = peer1.maxCmdSN
        try await peer1.send(resp1)

        _ = await specTask.result
        #expect(ctrl1.state.withLock { $0.cancelInterrupted } == 0,
                "Healthy delayed send must drain without cancelling transport.send")

        // Follow-up command succeeds cleanly on the same connection.
        ctrl1.state.withLock { $0.delay = .zero }
        async let followUp = conn1.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        while true {
            let pdu = try await peer1.nextPDU()
            switch pdu {
            case .tmfRequest(let tmf):
                var tr = TMFResponsePDU()
                tr.response = .taskDoesNotExist
                tr.initiatorTaskTag = tmf.initiatorTaskTag
                tr.statSN = peer1.nextStatSN()
                tr.expCmdSN = peer1.expCmdSN
                tr.maxCmdSN = peer1.maxCmdSN
                try await peer1.send(tr)
            case .scsiCommand(let cmd2):
                peer1.expCmdSN = cmd2.cmdSN &+ 1
                peer1.maxCmdSN &+= 1
                var r2 = SCSIResponsePDU()
                r2.status = 0x00
                r2.initiatorTaskTag = cmd2.initiatorTaskTag
                r2.statSN = peer1.nextStatSN()
                r2.expCmdSN = peer1.expCmdSN
                r2.maxCmdSN = peer1.maxCmdSN
                try await peer1.send(r2)
                break
            default:
                continue
            }
            if case .scsiCommand = pdu { break }
        }
        #expect((try await followUp).isGood)
        await conn1.close()

        // Part 2: Permanently wedged send + caller cancel -> tears down after 50ms grace and interrupts hung send!
        let (ini2, tgt2) = MemoryPipe.pair()
        let ctrl2 = ControlledSendTransport(base: ini2)
        let peer2 = Peer(pipe: tgt2)
        let conn2 = ISCSIConnection(transport: ctrl2, login: makeLoginConfig(), cancelledSendDrainGrace: .milliseconds(50))
        async let login2 = conn2.login()
        try await peer2.performLogin(commandWindow: 16)
        _ = try await login2

        ctrl2.state.withLock { $0.hang = true }
        let wedged = Task {
            try await conn2.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        try await Task.sleep(for: .milliseconds(10))
        wedged.cancel()
        _ = await wedged.result
        let closeErr = await conn2.waitClosed()
        if case .connectionLost = closeErr {
            // Expected
        } else {
            Issue.record("Expected .connectionLost on wedged post-cancel drain, got \(closeErr)")
        }
        #expect(ctrl2.state.withLock { $0.cancelInterrupted } >= 1,
                "Wedged send must be cancelled on grace expiry")

        // Part 3: Zero-duration grace on wedged send never deadlocks waitForFrameSent,
        // and a transport send failure drains all queued tasks cleanly with zero leaks.
        let (ini3, tgt3) = MemoryPipe.pair()
        let ctrl3 = ControlledSendTransport(base: ini3)
        let peer3 = Peer(pipe: tgt3)
        let conn3 = ISCSIConnection(transport: ctrl3, login: makeLoginConfig(), cancelledSendDrainGrace: .zero)
        async let login3 = conn3.login()
        try await peer3.performLogin(commandWindow: 16)
        _ = try await login3

        ctrl3.state.withLock { $0.hang = true }
        let zeroGraceTask = Task {
            try await conn3.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()))
        }
        try await Task.sleep(for: .milliseconds(5))
        zeroGraceTask.cancel()
        _ = await zeroGraceTask.result
        let zeroGraceClose = await conn3.waitClosed()
        if case .connectionLost = zeroGraceClose {
            // Expected immediate teardown with zero deadlock
        } else {
            Issue.record("Expected .connectionLost on zero-grace wedged send, got \(zeroGraceClose)")
        }

        // Part 4: Transport send throw drains queued pipelined tasks & closes promptly.
        final class FailingSendTransport: ConnectionTransport, @unchecked Sendable {
            let base: MemoryPipe
            let fail = OSAllocatedUnfairLock(initialState: false)
            init(base: MemoryPipe) { self.base = base }
            func send(_ data: Data) async throws {
                if fail.withLock({ $0 }) {
                    throw TransportError.connectFailed("injected EPIPE")
                }
                try await base.send(data)
            }
            func receive() async throws -> Data? { try await base.receive() }
            func close() async { await base.close() }
        }
        let (ini4, tgt4) = MemoryPipe.pair()
        let failTx = FailingSendTransport(base: ini4)
        let peer4 = Peer(pipe: tgt4)
        let conn4 = ISCSIConnection(transport: failTx, login: makeLoginConfig())
        async let login4 = conn4.login()
        try await peer4.performLogin(commandWindow: 16)
        _ = try await login4

        failTx.fail.withLock { $0 = true }
        let failedTasks = (0 ..< 8).map { _ in
            Task { try await conn4.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady())) }
        }
        for t in failedTasks {
            await #expect(throws: ConnectionError.self) {
                _ = try await t.value
            }
        }
        let err4 = await conn4.waitClosed()
        if case .connectionLost = err4 {
            // Expected
        } else {
            Issue.record("Expected .connectionLost on transport send error, got \(err4)")
        }
    }

    // MARK: - Round 2 Regressions & Loopback DirectPipeline Benchmarks

    @Test("Round 2: Fused CRC32C.copyAndChecksum / copyAndUpdate parity across alignments and throughput")
    func round2FusedCopyAndChecksumParityAndThroughput() {
        let lengths = [
            0, 1, 2, 3, 4, 5, 6, 7, 8, 15, 16, 48, 63, 64, 65,
            127, 128, 129, 255, 256, 257, 511, 512, 513,
            1023, 1024, 1025, 4095, 4096, 4097, 8192, 16384, 16385,
            65536, 262_144,
        ]
        var srcStorage = [UInt8](repeating: 0, count: 262_160)
        for i in 0 ..< srcStorage.count {
            srcStorage[i] = UInt8(truncatingIfNeeded: (i &* 131 &+ 29) ^ (i >> 6))
        }
        var dstStorage = [UInt8](repeating: 0xAA, count: 262_160)

        srcStorage.withUnsafeBytes { srcRaw in
            dstStorage.withUnsafeMutableBytes { dstRaw in
                let srcBase = srcRaw.baseAddress!
                let dstBase = dstRaw.baseAddress!
                for len in lengths {
                    for alignOff in [0, 1, 3, 7] where alignOff + len <= srcStorage.count {
                        let s = srcBase.advanced(by: alignOff)
                        let d = dstBase.advanced(by: alignOff)
                        let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: s, count: len))
                        let fused = CRC32C.copyAndChecksum(dst: d, src: s, count: len)
                        #expect(fused == expected, "Fused CRC mismatch at len=\(len) align=\(alignOff)")
                        if len > 0 {
                            #expect(memcmp(d, s, len) == 0, "Fused copy mismatch at len=\(len) align=\(alignOff)")
                        }
                    }
                }
                // Chained copyAndUpdate across split boundaries
                let total = 19_003
                let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: srcBase, count: total))
                for split in [0, 1, 127, 128, 255, 256, 4095, 4096, 16384, total] {
                    var state = CRC32C.initial
                    state = CRC32C.copyAndUpdate(state, dst: dstBase, src: srcBase, count: split)
                    state = CRC32C.copyAndUpdate(
                        state,
                        dst: dstBase.advanced(by: split),
                        src: srcBase.advanced(by: split),
                        count: total - split
                    )
                    #expect(CRC32C.finalize(state) == expected, "Chained copyAndUpdate mismatch at split=\(split)")
                    #expect(memcmp(dstBase, srcBase, total) == 0)
                }
            }
        }

        // Throughput micro-benchmark for fused copy+CRC32C on 256 KiB and 4 KiB
        let src256 = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
        var dst256 = Data(count: 262_144)
        let clock = ContinuousClock()
        var sink: UInt32 = 0
        src256.withUnsafeBytes { sRaw in
            dst256.withUnsafeMutableBytes { dRaw in
                let s = sRaw.baseAddress!
                let d = dRaw.baseAddress!
                let t0 = clock.now
                for _ in 0 ..< 512 { // 128 MiB
                    sink ^= CRC32C.copyAndChecksum(dst: d, src: s, count: 262_144)
                }
                let d256 = t0.duration(to: clock.now)

                let t1 = clock.now
                for _ in 0 ..< 16_384 { // 64 MiB
                    sink ^= CRC32C.copyAndChecksum(dst: d, src: s, count: 4096)
                }
                let d4 = t1.duration(to: clock.now)

                let sec256 = Double(d256.components.seconds) + Double(d256.components.attoseconds) * 1e-18
                let sec4 = Double(d4.components.seconds) + Double(d4.components.attoseconds) * 1e-18
                let g256 = (128.0 / 1024.0) / max(sec256, 1e-9)
                let g4 = (64.0 / 1024.0) / max(sec4, 1e-9)
                print(String(format: "[perf] Fused copy+CRC32C: 256KiB=%.2f GiB/s (%.2fms/128MiB), 4KiB=%.2f GiB/s (%.2fms/64MiB)",
                             g256, sec256 * 1000, g4, sec4 * 1000))
                #expect(g256 > 1.0 && g4 > 1.0)
            }
        }
        #expect(sink == 0)
    }

    @Test("Round 2: InlineCDB16, lock-split prepare+stamp serializer, and fused RX drainForConnection digest checks")
    func round2InlineCDBLockSplitAndFusedRXDigest() throws {
        let digestConfigs = [
            DigestConfig(headerDigest: false, dataDigest: false),
            DigestConfig(headerDigest: true, dataDigest: false),
            DigestConfig(headerDigest: false, dataDigest: true),
            DigestConfig(headerDigest: true, dataDigest: true),
        ]

        // 1. InlineCDB16 matches CDB builders byte-for-byte + lock-split prepare+stamp parity
        let payload = Data((0 ..< 19_001).map { UInt8(truncatingIfNeeded: ($0 &* 13 &+ 7) ^ ($0 >> 4)) })
        let mrdsl = 8192
        for digests in digestConfigs {
            let ser = PDUSerializer(digests: digests)
            for fua in [false, true] {
                let refRead = ser.serializeSCSICommand(
                    read: true, write: false, attribute: .simple,
                    lun: SCSITask.lunField(2), initiatorTaskTag: 0x1122_3344,
                    expectedDataTransferLength: 4096, cmdSN: 77, expStatSN: 88,
                    cdb: CDB.read16(lba: 0x0102_0304_0506_0708, blocks: 8, fua: fua)
                )
                let inlineRead = ser.serializeSCSICommand(
                    read: true, write: false, attribute: .simple,
                    lun: SCSITask.lunField(2), initiatorTaskTag: 0x1122_3344,
                    expectedDataTransferLength: 4096, cmdSN: 77, expStatSN: 88,
                    cdb16: InlineCDB16.read16(lba: 0x0102_0304_0506_0708, blocks: 8, fua: fua)
                )
                #expect(inlineRead == refRead)

                let refWrite = ser.serializeSCSICommand(
                    read: false, write: true, attribute: .simple,
                    lun: SCSITask.lunField(1), initiatorTaskTag: 0x5566_7788,
                    expectedDataTransferLength: UInt32(payload.count), cmdSN: 101, expStatSN: 202,
                    cdb: CDB.write16(lba: 9001, blocks: 38, fua: fua),
                    writeData: payload, immediateLength: mrdsl, unsolicitedEnd: payload.count, targetMRDSL: mrdsl
                )
                let inlineWrite = ser.serializeSCSICommand(
                    read: false, write: true, attribute: .simple,
                    lun: SCSITask.lunField(1), initiatorTaskTag: 0x5566_7788,
                    expectedDataTransferLength: UInt32(payload.count), cmdSN: 101, expStatSN: 202,
                    cdb16: InlineCDB16.write16(lba: 9001, blocks: 38, fua: fua),
                    writeData: payload, immediateLength: mrdsl, unsolicitedEnd: payload.count, targetMRDSL: mrdsl
                )
                #expect(inlineWrite == refWrite)

                // Two-phase lock-split prepare + stamp must match single-phase byte-for-byte
                var prepared = ser.prepareSCSICommandWire(
                    read: false, write: true, attribute: .simple,
                    lun: SCSITask.lunField(1),
                    expectedDataTransferLength: UInt32(payload.count),
                    cdb16: InlineCDB16.write16(lba: 9001, blocks: 38, fua: fua),
                    writeData: payload, immediateLength: mrdsl, unsolicitedEnd: payload.count, targetMRDSL: mrdsl
                )
                ser.stampPreparedSCSICommand(
                    &prepared,
                    initiatorTaskTag: 0x5566_7788,
                    cmdSN: 101,
                    expStatSN: 202,
                    immediateLength: mrdsl,
                    unsolicitedEnd: payload.count,
                    targetMRDSL: mrdsl
                )
                #expect(prepared == refWrite)
            }

            let refSync = ser.serializeSCSICommand(
                read: false, write: false, attribute: .simple,
                lun: 0, initiatorTaskTag: 0x42, expectedDataTransferLength: 0, cmdSN: 5, expStatSN: 6,
                cdb: CDB.synchronizeCache16()
            )
            let inlineSync = ser.serializeSCSICommand(
                read: false, write: false, attribute: .simple,
                lun: 0, initiatorTaskTag: 0x42, expectedDataTransferLength: 0, cmdSN: 5, expStatSN: 6,
                cdb16: InlineCDB16.synchronizeCache16()
            )
            #expect(inlineSync == refSync)
        }

        // 2. Fused RX drainForConnection delivers preCopiedData and catches payload AND wire-padding corruption
        let fullDigests = DigestConfig(headerDigest: true, dataDigest: true)
        let ser = PDUSerializer(digests: fullDigests)
        for segLen in [4096, 4097, 4099] {
            var pdu = DataInPDU()
            pdu.final = true
            pdu.statusPresent = true
            pdu.status = 0x00
            pdu.initiatorTaskTag = 0x1234
            pdu.statSN = 1
            pdu.dataSN = 0
            pdu.bufferOffset = 0
            pdu.dataSegment = Data((0 ..< segLen).map { UInt8(truncatingIfNeeded: $0 &* 19 &+ 3) })
            let wire = ser.serialize(pdu)

            var deframer = PDUDeframer(digests: fullDigests, maxDataSegmentLength: 65536)
            var gotPreCopied: Data? = nil
            try deframer.drainForConnection(wire) { _, preCopied in
                gotPreCopied = preCopied
            }
            #expect(gotPreCopied == pdu.dataSegment, "Expected fused preCopied payload for segLen=\(segLen)")

            // Flip a payload byte -> must throw dataDigestMismatch
            var badPayload = wire
            badPayload[48 + 4 + 100] ^= 0xFF
            var badDeframer1 = PDUDeframer(digests: fullDigests, maxDataSegmentLength: 65536)
            #expect(throws: PDUError.dataDigestMismatch) {
                try badDeframer1.drainForConnection(badPayload) { _, _ in }
            }

            // For non-4-byte-aligned segLen, flip a wire padding byte -> must throw dataDigestMismatch
            if (segLen & 3) != 0 {
                var badPad = wire
                badPad[48 + 4 + segLen] ^= 0x01
                var badDeframer2 = PDUDeframer(digests: fullDigests, maxDataSegmentLength: 65536)
                #expect(throws: PDUError.dataDigestMismatch) {
                    try badDeframer2.drainForConnection(badPad) { _, _ in }
                }
            }
        }
    }

    @Test("Round 2: Inline per-connection deadline timer times out active tasks and parked window waiters cleanly")
    func round2InlineDeadlineTimerTimeouts() async throws {
        // 1. Active in-flight task times out via inline DispatchSourceTimer
        let (ini1, tgt1) = MemoryPipe.pair()
        let peer1 = Peer(pipe: tgt1)
        let conn1 = ISCSIConnection(transport: ini1, login: makeLoginConfig())
        async let login1 = conn1.login()
        try await peer1.performLogin(commandWindow: 4)
        _ = try await login1

        // Drain the command on peer side without answering so it hangs until timeout.
        let sinkTask = Task { _ = try? await peer1.nextPDU() }
        defer { sinkTask.cancel() }

        await #expect(throws: DeadlineError.self) {
            _ = try await conn1.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .milliseconds(40))
        }
        let err1 = await conn1.waitClosed()
        if case .closed = err1 {
            // Expected teardown on deadline expiry
        } else {
            Issue.record("Expected .closed after inline deadline expiry, got \(err1)")
        }

        // 2. Parked window waiter times out cleanly when CmdSN window is exhausted
        let (ini2, tgt2) = MemoryPipe.pair()
        let peer2 = Peer(pipe: tgt2)
        let conn2 = ISCSIConnection(transport: ini2, login: makeLoginConfig())
        async let login2 = conn2.login()
        try await peer2.performLogin(commandWindow: 1)
        _ = try await login2

        let holder = Task {
            try await conn2.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .seconds(5))
        }
        _ = try await peer2.nextPDU() // holder occupies the only CmdSN slot

        await #expect(throws: DeadlineError.self) {
            _ = try await conn2.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .milliseconds(40))
        }
        holder.cancel()
        _ = await holder.result
        await conn2.close()

        // 3. Staggered deadlines: shorter-deadline cmd1 completes before firing;
        //    timer MUST re-arm for longer-deadline hung cmd2 and time it out cleanly.
        let (ini3, tgt3) = MemoryPipe.pair()
        let peer3 = Peer(pipe: tgt3)
        let conn3 = ISCSIConnection(transport: ini3, login: makeLoginConfig())
        async let login3 = conn3.login()
        try await peer3.performLogin(commandWindow: 8)
        _ = try await login3

        let fastCmd = Task {
            try await conn3.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .milliseconds(30))
        }
        guard case .scsiCommand(let firstWire) = try await peer3.nextPDU() else {
            Issue.record("expected fastCmd")
            return
        }
        let hungCmd = Task {
            try await conn3.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .milliseconds(90))
        }
        _ = try await peer3.nextPDU() // drain hungCmd without replying

        // Complete fastCmd immediately (before 30ms); timer fires at 30ms and must re-arm for 90ms.
        peer3.expCmdSN = firstWire.cmdSN &+ 2
        peer3.maxCmdSN &+= 2
        var okResp = SCSIResponsePDU()
        okResp.status = 0x00
        okResp.initiatorTaskTag = firstWire.initiatorTaskTag
        okResp.statSN = peer3.nextStatSN()
        okResp.expCmdSN = peer3.expCmdSN
        okResp.maxCmdSN = peer3.maxCmdSN
        try await peer3.send(okResp)
        #expect((try await fastCmd.value).isGood)

        await #expect(throws: DeadlineError.self) {
            _ = try await hungCmd.value
        }
        _ = await conn3.waitClosed()
    }

    #if canImport(Network)
    @Test("Round 2: Real loopback TCP DirectAsyncSendTransport pipelining and DispatchData batch benchmark with CRC32C")
    func round2LoopbackTCPDirectPipelineAndCRC32CBenchmark() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        let queue = DispatchQueue(label: "io.wangan.xvolume.test.r2-loopback-listener")
        let acceptState = OSAllocatedUnfairLock<(conn: NWConnection?, waiter: CheckedContinuation<NWConnection, any Error>?)>(
            initialState: (nil, nil)
        )
        listener.newConnectionHandler = { newConn in
            let waiter = acceptState.withLock { s -> CheckedContinuation<NWConnection, any Error>? in
                if let w = s.waiter { s.waiter = nil; return w }
                s.conn = newConn
                return nil
            }
            waiter?.resume(returning: newConn)
        }
        let readyLock = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16 = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if readyLock.withLock({ let p = $0; $0 = true; return !p }) {
                        c.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let err):
                    if readyLock.withLock({ let p = $0; $0 = true; return !p }) {
                        c.resume(throwing: TransportError.connectFailed("\(err)"))
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let digests = DigestConfig(headerDigest: true, dataDigest: true)
        let payload4K = Data((0 ..< 4096).map { UInt8(truncatingIfNeeded: ($0 &* 23 &+ 5) ^ ($0 >> 5)) })
        let payload256K = Data((0 ..< 262_144).map { UInt8(truncatingIfNeeded: ($0 &* 17 &+ 13) ^ ($0 >> 6)) })
        let readOps = 512
        let writeOps = 16

        let serverTask = Task {
            let rawConn: NWConnection = try await withCheckedThrowingContinuation { c in
                let existing = acceptState.withLock { s -> NWConnection? in
                    if let conn = s.conn { s.conn = nil; return conn }
                    s.waiter = c
                    return nil
                }
                if let existing { c.resume(returning: existing) }
            }
            let serverTx = LoopbackServerConnection(rawConn)
            try await serverTx.start()
            defer { Task { await serverTx.close() } }

            let peer = Peer(pipe: serverTx)
            try await peer.performLogin(
                commandWindow: 64,
                initialR2T: false,
                immediateData: true,
                targetMRDSL: 262_144,
                firstBurstLength: 262_144,
                maxBurstLength: 262_144,
                digests: digests
            )
            // Serve 512 x 4 KiB reads then 16 x 256 KiB immediate writes.
            for _ in 0 ..< readOps {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected read command")
                }
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var dIn = DataInPDU()
                dIn.final = true
                dIn.statusPresent = true
                dIn.status = 0x00
                dIn.initiatorTaskTag = cmd.initiatorTaskTag
                dIn.dataSN = 0
                dIn.bufferOffset = 0
                dIn.statSN = peer.nextStatSN()
                dIn.expCmdSN = peer.expCmdSN
                dIn.maxCmdSN = peer.maxCmdSN
                dIn.dataSegment = payload4K
                try await peer.send(dIn)
            }
            for _ in 0 ..< writeOps {
                guard case .scsiCommand(let cmd) = try await peer.nextPDU() else {
                    throw ConnectionError.protocolError("expected write command")
                }
                #expect(cmd.dataSegment == payload256K)
                peer.expCmdSN = cmd.cmdSN &+ 1
                peer.maxCmdSN &+= 1
                var resp = SCSIResponsePDU()
                resp.status = 0x00
                resp.initiatorTaskTag = cmd.initiatorTaskTag
                resp.statSN = peer.nextStatSN()
                resp.expCmdSN = peer.expCmdSN
                resp.maxCmdSN = peer.maxCmdSN
                try await peer.send(resp)
            }
        }

        let clientTx = try await NetworkTransport.connect(host: "127.0.0.1", port: port, timeout: .seconds(5))
        let connection = ISCSIConnection(
            transport: clientTx,
            login: makeLoginConfig(initialR2T: false, immediateData: true, offerDigests: true)
        )
        let negotiated = try await connection.login()
        #expect(negotiated.parameters.headerDigest && negotiated.parameters.dataDigest)

        let clock = ContinuousClock()
        let tRead = clock.now
        let qd = 32
        let perWorker = readOps / qd
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< qd {
                group.addTask {
                    for _ in 0 ..< perWorker {
                        let res = try await connection.executeBlockIO(
                            lun: 0,
                            cdb16: InlineCDB16.read16(lba: 0, blocks: 8, fua: false),
                            direction: .read(expected: 4096),
                            timeout: .seconds(5)
                        )
                        #expect(res.isGood && res.data == payload4K)
                    }
                }
            }
            try await group.waitForAll()
        }
        let readDur = tRead.duration(to: clock.now)

        let tWrite = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< writeOps {
                group.addTask {
                    let res = try await connection.executeBlockIO(
                        lun: 0,
                        cdb16: InlineCDB16.write16(lba: 0, blocks: 512, fua: false),
                        direction: .write(payload256K),
                        timeout: .seconds(5)
                    )
                    #expect(res.isGood)
                }
            }
            try await group.waitForAll()
        }
        let writeDur = tWrite.duration(to: clock.now)

        let readSec = Double(readDur.components.seconds) + Double(readDur.components.attoseconds) * 1e-18
        let writeSec = Double(writeDur.components.seconds) + Double(writeDur.components.attoseconds) * 1e-18
        let iops = Double(readOps) / max(readSec, 1e-6)
        let writeMBps = (Double(writeOps * payload256K.count) / (1024.0 * 1024.0)) / max(writeSec, 1e-6)
        print(String(format: "[perf] Loopback TCP DirectPipeline (CRC32C): QD=32 4KiB=%.0f IOPS (%.1fms), 256KiB write=%.1f MiB/s (%.1fms)",
                     iops, readSec * 1000, writeMBps, writeSec * 1000))
        #expect(iops > 500.0 && writeMBps > 50.0)

        try await serverTask.value
        await connection.close()
    }
    #endif

    @Test("Round 2: Timed submit while backpressured times out cleanly, and sync DirectAsyncSendTransport completion never deadlocks coreLock")
    func round2BackpressuredTimedSubmitAndSyncDirectTransportNoDeadlock() async throws {
        // Synchronous-delivery pipe endpoint so `ScriptedDirectTransport` can
        // deliver bytes and fire `DirectAsyncSendTransport` completions in strict
        // FIFO order WITHOUT spawning out-of-order `Task`s.
        final class SyncPipeEndpoint: ConnectionTransport, @unchecked Sendable {
            struct PState {
                var closed = false
                var chunks: [Data] = []
                var head = 0
                var waiter: CheckedContinuation<Data?, any Error>?
            }
            let incoming = OSAllocatedUnfairLock(initialState: PState())
            weak var peer: SyncPipeEndpoint?

            static func pair() -> (SyncPipeEndpoint, SyncPipeEndpoint) {
                let a = SyncPipeEndpoint()
                let b = SyncPipeEndpoint()
                a.peer = b
                b.peer = a
                return (a, b)
            }

            func deliverSync(_ data: Data) throws {
                guard let peer else { throw TransportError.closed }
                let wake: CheckedContinuation<Data?, any Error>? = try peer.incoming.withLock { s in
                    if s.closed { throw TransportError.closed }
                    if let w = s.waiter {
                        s.waiter = nil
                        return w
                    }
                    s.chunks.append(data)
                    return nil
                }
                wake?.resume(returning: data)
            }

            func send(_ data: Data) async throws {
                try deliverSync(data)
            }

            func receive() async throws -> Data? {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Data?? = incoming.withLock { s in
                        if s.head < s.chunks.count {
                            let d = s.chunks[s.head]
                            s.head += 1
                            if s.head >= s.chunks.count {
                                s.chunks.removeAll(keepingCapacity: true)
                                s.head = 0
                            }
                            return .some(d)
                        }
                        if s.closed { return .some(nil) }
                        s.waiter = cont
                        return nil
                    }
                    if let immediate { cont.resume(returning: immediate) }
                }
            }

            func close() async {
                let peerWake = peer?.incoming.withLock { s -> CheckedContinuation<Data?, any Error>? in
                    s.closed = true
                    let w = s.waiter
                    s.waiter = nil
                    return w
                }
                let selfWake = incoming.withLock { s -> CheckedContinuation<Data?, any Error>? in
                    s.closed = true
                    let w = s.waiter
                    s.waiter = nil
                    return w
                }
                peerWake?.resume(returning: nil)
                selfWake?.resume(returning: nil)
            }
        }

        // DirectAsyncSendTransport mock that can either stall sends (to trigger
        // backpressure) or invoke completion closures SYNCHRONOUSLY inside
        // enqueueDirectSend/enqueueDirectSendBatch (testing zero coreLock re-entrancy).
        final class ScriptedDirectTransport: DirectAsyncSendTransport, @unchecked Sendable {
            let base: SyncPipeEndpoint
            let maxPipelinedSends: Int
            struct State {
                var stall: Bool = false
                var syncComplete: Bool = false
                var pendingCompletions: [(Data, @Sendable ((any Error)?) -> Void)] = []
                var syncCompletionsFired: Int = 0
            }
            let state = OSAllocatedUnfairLock(initialState: State())

            init(base: SyncPipeEndpoint, maxPipelinedSends: Int = 1) {
                self.base = base
                self.maxPipelinedSends = maxPipelinedSends
            }

            func send(_ data: Data) async throws {
                try base.deliverSync(data)
            }

            func sendBatch(_ frames: [Data]) async throws {
                var combined = Data()
                for f in frames { combined.append(f) }
                try base.deliverSync(combined)
            }

            func enqueueDirectSend(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
                let mode = state.withLock { s -> (stall: Bool, sync: Bool) in
                    if s.stall {
                        s.pendingCompletions.append((data, completion))
                        return (true, false)
                    }
                    if s.syncComplete {
                        s.syncCompletionsFired += 1
                        return (false, true)
                    }
                    return (false, false)
                }
                if mode.stall { return }
                let err: (any Error)?
                do {
                    try base.deliverSync(data)
                    err = nil
                } catch {
                    err = error
                }
                if mode.sync {
                    // Fire completion SYNCHRONOUSLY right inside enqueueDirectSend
                    // to verify zero coreLock / sendPipeline.state re-entrancy deadlock!
                    completion(err)
                } else {
                    Task { completion(err) }
                }
            }

            func enqueueDirectSendBatch(
                _ frames: [Data],
                totalBytes: Int,
                completion: @escaping @Sendable ((any Error)?) -> Void
            ) {
                var combined = Data(capacity: totalBytes)
                for f in frames { combined.append(f) }
                enqueueDirectSend(combined, completion: completion)
            }

            func flushStalledSynchronously() {
                let items = state.withLock { s -> [(Data, @Sendable ((any Error)?) -> Void)] in
                    s.stall = false
                    s.syncComplete = true
                    let out = s.pendingCompletions
                    s.pendingCompletions = []
                    return out
                }
                for (data, cb) in items {
                    do {
                        try base.deliverSync(data)
                        cb(nil)
                    } catch {
                        cb(error)
                    }
                }
            }

            func receive() async throws -> Data? { try await base.receive() }
            func close() async {
                let items = state.withLock { s -> [(Data, @Sendable ((any Error)?) -> Void)] in
                    let out = s.pendingCompletions
                    s.pendingCompletions = []
                    return out
                }
                await base.close()
                for (_, cb) in items { cb(TransportError.closed) }
            }
        }

        // Part A: Timed execute() while sendPipeline is backpressured (> 4 MiB queued)
        // must time out with DeadlineError.timedOut and close the connection promptly.
        let (ini1, tgt1) = SyncPipeEndpoint.pair()
        let tx1 = ScriptedDirectTransport(base: ini1, maxPipelinedSends: 1)
        let peer1 = Peer(pipe: tgt1)
        let conn1 = ISCSIConnection(
            transport: tx1,
            login: makeLoginConfig(initialR2T: false, immediateData: true, offerDigests: false)
        )
        async let login1 = conn1.login()
        try await peer1.performLogin(
            commandWindow: 64,
            initialR2T: false,
            immediateData: true,
            targetMRDSL: 262_144,
            firstBurstLength: 262_144,
            maxBurstLength: 262_144
        )
        _ = try await login1

        tx1.state.withLock { $0.stall = true }
        let payload256K = Data(repeating: 0xAB, count: 262_144)
        // Enqueue 17 x 256 KiB = 4.25 MiB (> 4 MiB maxQueuedBytes) to trip backpressure.
        var fillers: [Task<SCSITaskResult, any Error>] = []
        for _ in 0 ..< 17 {
            fillers.append(Task {
                try await conn1.executeBlockIO(
                    lun: 0,
                    cdb16: InlineCDB16.write16(lba: 0, blocks: 512, fua: false),
                    direction: .write(payload256K),
                    timeout: .seconds(10)
                )
            })
        }
        try await Task.sleep(for: .milliseconds(20))

        let t0 = ContinuousClock.now
        await #expect(throws: DeadlineError.self) {
            _ = try await conn1.execute(SCSITask(lun: 0, cdb: CDB.testUnitReady()), timeout: .milliseconds(50))
        }
        let elapsed = t0.duration(to: ContinuousClock.now)
        #expect(elapsed < .seconds(2), "Backpressured timed submit took too long: \(elapsed)")
        _ = await conn1.waitClosed()
        for f in fillers { f.cancel(); _ = await f.result }

        // Part B: Synchronous-completion DirectAsyncSendTransport across a
        // backpressure -> spaceAvailable transition (invoking spaceCallback ->
        // wakeWindowWaitersAndResume -> coreLock.withLock synchronously) MUST NOT deadlock.
        let (ini2, tgt2) = SyncPipeEndpoint.pair()
        let tx2 = ScriptedDirectTransport(base: ini2, maxPipelinedSends: 1)
        let peer2 = Peer(pipe: tgt2)
        let conn2 = ISCSIConnection(
            transport: tx2,
            login: makeLoginConfig(initialR2T: false, immediateData: true, offerDigests: false)
        )
        async let login2 = conn2.login()
        try await peer2.performLogin(
            commandWindow: 64,
            initialR2T: false,
            immediateData: true,
            targetMRDSL: 262_144,
            firstBurstLength: 262_144,
            maxBurstLength: 262_144
        )
        _ = try await login2

        let totalCmds = 24
        let responder = Task {
            for _ in 0 ..< totalCmds {
                guard case .scsiCommand(let cmd) = try await peer2.nextPDU() else {
                    throw ConnectionError.protocolError("expected command")
                }
                peer2.expCmdSN = cmd.cmdSN &+ 1
                peer2.maxCmdSN &+= 1
                var resp = SCSIResponsePDU()
                resp.status = 0x00
                resp.initiatorTaskTag = cmd.initiatorTaskTag
                resp.statSN = peer2.nextStatSN()
                resp.expCmdSN = peer2.expCmdSN
                resp.maxCmdSN = peer2.maxCmdSN
                try await peer2.send(resp)
            }
        }

        // First stall 18 x 256 KiB writes (> 4 MiB) so subsequent commands park on backpressure,
        // then switch to synchronous direct completions and flush — triggering spaceCallback
        // synchronously while callers submit more commands!
        tx2.state.withLock { $0.stall = true }
        var tasks: [Task<SCSITaskResult, any Error>] = []
        for i in 0 ..< totalCmds {
            tasks.append(Task {
                if i < 18 {
                    return try await conn2.executeBlockIO(
                        lun: 0,
                        cdb16: InlineCDB16.write16(lba: UInt64(i * 512), blocks: 512, fua: false),
                        direction: .write(payload256K),
                        timeout: .seconds(5)
                    )
                } else {
                    return try await conn2.execute(
                        SCSITask(lun: 0, cdb: CDB.testUnitReady()),
                        timeout: .seconds(5)
                    )
                }
            })
        }
        try await Task.sleep(for: .milliseconds(20))
        tx2.flushStalledSynchronously()

        for t in tasks {
            #expect((try await t.value).isGood)
        }
        try await responder.value
        #expect(tx2.state.withLock { $0.syncCompletionsFired } > 0)
        await conn2.close()
    }
}
