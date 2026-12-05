import Foundation
#if canImport(Network)
import Network
#endif
import os
import Testing
@testable import NVMeKit
@testable import XVolumeCore

/// Dedicated performance & correctness regression suite for NVMeKit hot-path
/// optimizations:
/// - Single-allocation `NVMeTCPSerializer` (`serializeCapsuleCmd`, `serializeH2CData`)
/// - Bounded in-place compacting `NVMeTCPDeframer` & zero-PSH-alloc `nextPacket()`
/// - Unaligned `LittleEndian` / direct `SQE.sgl` accessors
/// - Persistent `OutboundSendPipeline`, zero-copy single-PDU C2HData, zero-copy R2T,
///   and `slotWaiters` cancellation non-starvation on `NVMeQueue`
/// - `SharedDeadlineWatchdog` & lock-protected fast-path `NVMeController` / `NVMeBlockDevice`
@Suite("NVMeKit perf and regression", .timeLimit(.minutes(1)))
struct NVMePerfRegressionTests {

    // MARK: - Helpers

    private func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    private static func pattern(_ count: Int, seed: UInt8 = 0x5A) -> Data {
        Data((0 ..< count).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ Int(seed)) })
    }

    // MARK: - Serializer parity

    @Test("serializeCapsuleCmd matches serialize(CapsuleCmdPDU.encode()) across all digest modes")
    func serializeCapsuleCmdParity() {
        var sqe = NVMeCommands.write(
            commandID: 42, nsid: 1, slba: 128, blocks: 8, blockSize: 512, fua: true, inCapsule: true
        )
        sqe.sgl = .inCapsule(length: 4096)

        // Include a non-zero startIndex Data slice to verify slice handling.
        let backing = Self.pattern(8192, seed: 0x33)
        let slice = backing[1024 ..< 5120]
        #expect(slice.startIndex == 1024)

        let digestCombos: [NVMeTCPDigests] = [
            NVMeTCPDigests(header: false, data: false),
            NVMeTCPDigests(header: true, data: false),
            NVMeTCPDigests(header: false, data: true),
            NVMeTCPDigests(header: true, data: true),
        ]

        for digests in digestCombos {
            let s = NVMeTCPSerializer(digests: digests)
            // Without in-capsule data
            let refNoData = s.serialize(CapsuleCmdPDU(sqe: sqe.bytes, inCapsuleData: Data()).encode())
            let fastNil = s.serializeCapsuleCmd(sqe: sqe.bytes, inCapsuleData: nil)
            let fastEmpty = s.serializeCapsuleCmd(sqe: sqe.bytes, inCapsuleData: Data())
            #expect(fastNil == refNoData)
            #expect(fastEmpty == refNoData)

            // With in-capsule data (slice with non-zero startIndex)
            let refWithData = s.serialize(CapsuleCmdPDU(sqe: sqe.bytes, inCapsuleData: slice).encode())
            let fastWithData = s.serializeCapsuleCmd(sqe: sqe.bytes, inCapsuleData: slice)
            #expect(fastWithData == refWithData)
        }
    }

    @Test("serializeH2CData matches serialize(H2CDataPDU.encode()) across digests, flags, and slice ranges")
    func serializeH2CDataParity() {
        let backing = Self.pattern(20480, seed: 0x71)
        // Test both zero-startIndex Data and non-zero startIndex Data slice.
        let subSlice = backing[4096 ..< 16384]
        #expect(subSlice.startIndex == 4096)

        let digestCombos: [NVMeTCPDigests] = [
            NVMeTCPDigests(header: false, data: false),
            NVMeTCPDigests(header: true, data: false),
            NVMeTCPDigests(header: false, data: true),
            NVMeTCPDigests(header: true, data: true),
        ]

        for digests in digestCombos {
            let s = NVMeTCPSerializer(digests: digests)
            for last in [false, true] {
                for range in [0 ..< 4096, 4096 ..< 8192, 8192 ..< 12288, 0 ..< 0] {
                    let sliceData = Data(subSlice[subSlice.startIndex + range.lowerBound ..< subSlice.startIndex + range.upperBound])
                    let ref = s.serialize(
                        H2CDataPDU(
                            cccid: 0x1234,
                            ttag: 0x5678,
                            dataOffset: UInt32(range.lowerBound),
                            data: sliceData,
                            last: last
                        ).encode()
                    )
                    let fast = s.serializeH2CData(
                        cccid: 0x1234,
                        ttag: 0x5678,
                        dataOffset: UInt32(range.lowerBound),
                        data: subSlice,
                        byteRange: range,
                        last: last
                    )
                    #expect(fast == ref)
                }
            }
        }
    }

    // MARK: - LittleEndian & SQE.sgl parity

    @Test("LittleEndian and SQE.sgl work on zero and non-zero startIndex slices")
    func littleEndianAndSQESGLParity() throws {
        var buf = Data(repeating: 0xEE, count: 64)
        buf.setLE16(0x1234, 2)
        buf.setLE32(0x89AB_CDEF, 4)
        buf.setLE64(0x0123_4567_89AB_CDEF, 8)

        let slice = buf[2 ..< 24]
        #expect(slice.startIndex == 2)
        #expect(slice.leU16(0) == 0x1234)
        #expect(slice.leU32(2) == 0x89AB_CDEF)
        #expect(slice.leU64(6) == 0x0123_4567_89AB_CDEF)

        var sqe = SQE()
        sqe.flags = 0x03 // FUSE bits preserved
        sqe.sgl = .inCapsule(offset: 0x1020_3040_5060_7080, length: 0x0001_0000)
        #expect(sqe.flags == 0x43)
        #expect(sqe.sgl == .inCapsule(offset: 0x1020_3040_5060_7080, length: 0x0001_0000))
        #expect(sqe.bytes.u8(36) == 0 && sqe.bytes.u8(37) == 0 && sqe.bytes.u8(38) == 0)

        sqe.sgl = .transport(length: 262_144)
        #expect(sqe.sgl == .transport(length: 262_144))
        #expect(sqe.sgl.address == 0)
        #expect(!sqe.sgl.isInCapsule)

        // Odd byte offsets on 0-based Data and odd-startIndex slices must not trap on alignment
        var oddBuf = Data(repeating: 0, count: 64)
        oddBuf.setLE16(0xBEEF, 1)
        oddBuf.setLE32(0xDEAD_C0DE, 3)
        oddBuf.setLE64(0x1122_3344_5566_7788, 7)
        #expect(oddBuf.leU16(1) == 0xBEEF)
        #expect(oddBuf.leU32(3) == 0xDEAD_C0DE)
        #expect(oddBuf.leU64(7) == 0x1122_3344_5566_7788)

        var oddSlice = oddBuf[1 ..< 33]
        #expect(oddSlice.startIndex == 1)
        oddSlice.setLE16(0xCAFE, 1)
        oddSlice.setLE32(0xFEED_FACE, 3)
        oddSlice.setLE64(0x8877_6655_4433_2211, 7)
        #expect(oddSlice.leU16(1) == 0xCAFE)
        #expect(oddSlice.leU32(3) == 0xFEED_FACE)
        #expect(oddSlice.leU64(7) == 0x8877_6655_4433_2211)

        // SQE backed by an odd-startIndex Data slice must also read/write SGL without alignment traps
        let rawSQEBacking = Data(repeating: 0, count: 70)
        var slicedSQE = try SQE(bytes: rawSQEBacking[1 ..< 65])
        #expect(slicedSQE.bytes.startIndex == 1)
        slicedSQE.sgl = .transport(length: 0x0000_4000)
        #expect(slicedSQE.sgl == .transport(length: 0x0000_4000))
    }

    @Test("Odd payload lengths with data digests serialize and deframe without misaligned storeBytes traps")
    func oddPayloadLengthWithDataDigests() throws {
        let digests = NVMeTCPDigests(header: true, data: true)
        let serializer = NVMeTCPSerializer(digests: digests)
        let sqe = NVMeCommands.write(
            commandID: 9, nsid: 1, slba: 0, blocks: 1, blockSize: 512, fua: true, inCapsule: true
        )

        for oddLen in [1, 3, 5, 7, 13] {
            let payload = Self.pattern(oddLen, seed: UInt8(oddLen))
            // 1. serialize(RawNVMeTCPPDU) + serializeCapsuleCmd parity
            let refCmd = serializer.serialize(CapsuleCmdPDU(sqe: sqe.bytes, inCapsuleData: payload).encode())
            let fastCmd = serializer.serializeCapsuleCmd(sqe: sqe.bytes, inCapsuleData: payload)
            #expect(fastCmd == refCmd)

            var deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: 65536)
            deframer.append(fastCmd)
            let decodedCmd = try #require(try deframer.next())
            #expect(!decodedCmd.dataDigestFailed)
            #expect(decodedCmd.data == payload)

            // 2. serializeH2CData with odd slice range
            let padded = Self.pattern(oddLen + 5, seed: 0x55)
            let range = 3 ..< (3 + oddLen)
            let expectedSlice = Data(padded[range])
            let refH2C = serializer.serialize(
                H2CDataPDU(cccid: 7, ttag: 2, dataOffset: 0, data: expectedSlice, last: true).encode()
            )
            let fastH2C = serializer.serializeH2CData(
                cccid: 7, ttag: 2, dataOffset: 0, data: padded, byteRange: range, last: true
            )
            #expect(fastH2C == refH2C)

            deframer.append(fastH2C)
            let decodedH2C = try #require(try deframer.next())
            #expect(!decodedH2C.dataDigestFailed)
            #expect(decodedH2C.data == expectedSlice)

            // 3. C2HData odd-length round-trip through nextPacket()
            let c2hWire = serializer.serialize(
                C2HDataPDU(cccid: 7, dataOffset: 0, data: payload, last: true, success: true).encode()
            )
            deframer.append(c2hWire)
            let pkt = try #require(try deframer.nextPacket())
            if case .c2hData(let cid, let off, let data, let last, let success, let ddFailed) = pkt {
                #expect(cid == 7 && off == 0 && data == payload && last && success && !ddFailed)
            } else {
                Issue.record("Expected .c2hData for oddLen=\(oddLen), got \(pkt)")
            }
        }
    }

    // MARK: - Deframer memory reuse, compaction, and nextPacket parity

    @Test("NVMeTCPDeframer reclaims consumed bytes and compacts in place without RSS growth")
    func deframerMemoryReclaimAndInPlaceCompaction() throws {
        let digests = NVMeTCPDigests(header: true, data: true)
        let serializer = NVMeTCPSerializer(digests: digests)
        let payload64K = Self.pattern(64 << 10, seed: 0xCD)
        let onePDU = serializer.serialize(
            C2HDataPDU(cccid: 7, dataOffset: 0, data: payload64K, last: true, success: true).encode()
        )

        var deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: (4 << 20))
        let before = footprintBytes()
        for _ in 0 ..< 4096 { // 256 MiB total
            deframer.append(onePDU)
            while let pkt = try deframer.nextPacket() {
                guard case .c2hData(let cid, let off, let data, let last, let success, let badDigest) = pkt else {
                    Issue.record("expected c2hData packet")
                    return
                }
                #expect(cid == 7 && off == 0 && data.count == 64 << 10 && last && success && !badDigest)
            }
        }
        let grew = footprintBytes() &- before
        #expect(grew < 32 << 20, "NVMeTCPDeframer grew \(grew / (1 << 20)) MiB over 256 MiB stream")

        // Interleaved partial-PDU appends exercise in-place memmove compaction (<= 1 MiB)
        let pduA = serializer.serialize(
            C2HDataPDU(cccid: 1, dataOffset: 0, data: Self.pattern(128 << 10, seed: 0x11), last: false, success: false).encode()
        )
        let pduB = serializer.serialize(
            C2HDataPDU(cccid: 2, dataOffset: 0, data: Self.pattern(64 << 10, seed: 0x22), last: true, success: true).encode()
        )
        var combined = Data()
        combined.append(pduA)
        combined.append(pduB.prefix(2048))
        let tailB = Data(pduB.dropFirst(2048))

        for _ in 0 ..< 64 {
            deframer.append(combined)
            guard case .c2hData(let cid1, _, let d1, false, false, false) = try deframer.nextPacket() else {
                Issue.record("expected first c2hData")
                return
            }
            #expect(cid1 == 1 && d1.count == 128 << 10 && d1.first == 0x11)
            #expect(try deframer.nextPacket() == nil)
            deframer.append(tailB)
            guard case .c2hData(let cid2, _, let d2, true, true, false) = try deframer.nextPacket() else {
                Issue.record("expected second c2hData")
                return
            }
            #expect(cid2 == 2 && d2.count == 64 << 10 && d2.first == 0x22)
            #expect(deframer.buffered == 0)
        }

        // Oversized > 1 MiB PDU drains cleanly without pinning giant buffer
        let giant = serializer.serialize(
            C2HDataPDU(cccid: 9, dataOffset: 0, data: Self.pattern(2 << 20, seed: 0x99), last: true, success: true).encode()
        )
        deframer.append(giant)
        guard case .c2hData(let cidG, _, let dG, true, true, false) = try deframer.nextPacket() else {
            Issue.record("expected giant c2hData")
            return
        }
        #expect(cidG == 9 && dG.count == 2 << 20 && deframer.buffered == 0)
    }

    @Test("NVMeTCPDeframer.nextPacket matches next()+decode across PDU types and records lastHeader on error")
    func deframerNextPacketParityAndLastHeader() throws {
        let digests = NVMeTCPDigests(header: true, data: true)
        let serializer = NVMeTCPSerializer(digests: digests)

        let cqe = CQE(dw0: 0xDEAD_BEEF, dw1: 0xCAFE_BABE, sqHead: 3, sqID: 1, commandID: 17, status: .success)
        let c2h = C2HDataPDU(cccid: 18, dataOffset: 4096, data: Self.pattern(512, seed: 0x44), last: true, success: false)
        let r2t = NVMeR2TPDU(cccid: 19, ttag: 7, offset: 8192, length: 16384)
        let term = C2HTermReqPDU(fes: .pduSequenceError, fei: 0x10, offendingHeader: Data([4, 0, 72, 0, 72, 0, 0, 0]))

        var stream = Data()
        stream.append(serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
        stream.append(serializer.serialize(c2h.encode()))
        stream.append(serializer.serialize(r2t.encode()))
        stream.append(serializer.serialize(term.encode()))

        var deframer = NVMeTCPDeframer(digests: digests)
        deframer.append(stream)

        guard case .capsuleResp(let gotCQE) = try deframer.nextPacket() else {
            Issue.record("expected capsuleResp"); return
        }
        #expect(gotCQE == cqe)

        guard case .c2hData(let cid, let off, let data, let last, let success, let failed) = try deframer.nextPacket() else {
            Issue.record("expected c2hData"); return
        }
        #expect(cid == c2h.cccid && off == c2h.dataOffset && data == c2h.data && last == c2h.last && success == c2h.success && !failed)

        guard case .r2t(let gotR2T) = try deframer.nextPacket() else {
            Issue.record("expected r2t"); return
        }
        #expect(gotR2T == r2t)

        guard case .raw(let rawTerm) = try deframer.nextPacket(),
              case .c2hTermReq(let gotTerm) = try AnyNVMeTCPPDU.decode(rawTerm) else {
            Issue.record("expected c2hTermReq"); return
        }
        #expect(gotTerm == term)
        #expect(deframer.buffered == 0)

        // Header digest error must still populate lastHeader for H2CTermReq diagnostics.
        var corrupted = serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode())
        corrupted.setU8(corrupted.u8(12) ^ 0xFF, 12)
        var errDeframer = NVMeTCPDeframer(digests: digests)
        errDeframer.append(corrupted)
        #expect(throws: NVMeTCPError.headerDigestMismatch) {
            _ = try errDeframer.nextPacket()
        }
        #expect(errDeframer.lastHeader == corrupted.prefix(24))
    }

    // MARK: - Minimal loopback pipe & NVMe responder (zero MockTarget dependency)

    private final class LocalPipeEndpoint: ConnectionTransport, @unchecked Sendable {
        private struct State {
            var closed = false
            var chunks: [Data] = []
            var head = 0
            var waiter: CheckedContinuation<Data?, any Error>?
        }
        private let incoming = OSAllocatedUnfairLock<State>(initialState: State())
        private weak var peer: LocalPipeEndpoint?

        static func pair() -> (LocalPipeEndpoint, LocalPipeEndpoint) {
            let a = LocalPipeEndpoint()
            let b = LocalPipeEndpoint()
            a.peer = b
            b.peer = a
            return (a, b)
        }

        private func deliver(_ data: Data) throws {
            let wake: CheckedContinuation<Data?, any Error>? = try incoming.withLock { s in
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

        private func markPeerClosed() {
            let wake = incoming.withLock { s -> CheckedContinuation<Data?, any Error>? in
                s.closed = true
                let w = s.waiter
                s.waiter = nil
                return w
            }
            wake?.resume(returning: nil)
        }

        func send(_ data: Data) async throws {
            guard let peer else { throw TransportError.closed }
            try peer.deliver(data)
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
                if let resolved = immediate {
                    cont.resume(returning: resolved)
                }
            }
        }

        func close() async {
            markPeerClosed()
            peer?.markPeerClosed()
        }
    }

    /// Tiny programmable NVMe/TCP responder for unit-testing `NVMeQueue` directly
    /// without depending on `MockTarget`.
    private actor MiniNVMeQueueServer {
        let transport: any ConnectionTransport
        var digests: NVMeTCPDigests
        var serializer = NVMeTCPSerializer()
        var deframer = NVMeTCPDeframer(maxPDUBytes: 4 << 20)
        var holdIOCommands: Bool
        var multiPDUChunkBytes: Int
        var r2tChunkBytes: Int
        var storage: Data
        var heldCIDs: [(cid: UInt16, opcode: UInt8, slba: UInt64, blocks: Int)] = []
        var completedCommands = 0

        init(
            transport: any ConnectionTransport,
            digests: NVMeTCPDigests = NVMeTCPDigests(),
            holdIOCommands: Bool = false,
            multiPDUChunkBytes: Int = 0,
            r2tChunkBytes: Int = 0,
            capacityBytes: Int = 1 << 20
        ) {
            self.transport = transport
            self.digests = digests
            self.holdIOCommands = holdIOCommands
            self.multiPDUChunkBytes = multiPDUChunkBytes
            self.r2tChunkBytes = r2tChunkBytes
            self.storage = Data(count: capacityBytes)
        }

        func releaseNextHeld() async throws {
            guard !heldCIDs.isEmpty else { return }
            let item = heldCIDs.removeFirst()
            try await completeCommand(cid: item.cid, opcode: item.opcode, slba: item.slba, blocks: item.blocks)
        }

        func run() async {
            var pendingWrites: [UInt16: (offset: Int, length: Int, buf: Data)] = [:]
            do {
                while let chunk = try await transport.receive() {
                    deframer.append(chunk)
                    while let raw = try deframer.next() {
                        switch try AnyNVMeTCPPDU.decode(raw) {
                        case .icReq:
                            let resp = ICRespPDU(pfv: 0, cpda: 0, digests: digests, maxH2CData: 4096)
                            try await transport.send(serializer.serialize(resp.encode()))
                            serializer = NVMeTCPSerializer(digests: digests)
                            deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: 4 << 20)
                        case .capsuleCmd(let cmd):
                            let sqe = try SQE(bytes: cmd.sqe)
                            if sqe.opcode == NVMeOpcode.Admin.fabrics {
                                let cqe = CQE(dw0: 1, sqID: 0, commandID: sqe.commandID, status: .success)
                                try await transport.send(serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
                                continue
                            }
                            let slba = sqe.bytes.leU64(40)
                            let blocks = Int(sqe.bytes.leU16(48)) + 1
                            if sqe.opcode == NVMeOpcode.NVM.write {
                                let byteOff = Int(slba) * 4096
                                let byteLen = blocks * 4096
                                if !cmd.inCapsuleData.isEmpty {
                                    storage.replaceSubrange(byteOff ..< (byteOff + cmd.inCapsuleData.count), with: cmd.inCapsuleData)
                                    let cqe = CQE(sqID: 1, commandID: sqe.commandID, status: .success)
                                    completedCommands += 1
                                    try await transport.send(serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
                                } else {
                                    pendingWrites[sqe.commandID] = (byteOff, byteLen, Data(capacity: byteLen))
                                    let r2t = NVMeR2TPDU(cccid: sqe.commandID, ttag: 1, offset: 0, length: UInt32(byteLen))
                                    try await transport.send(serializer.serialize(r2t.encode()))
                                }
                            } else if holdIOCommands {
                                heldCIDs.append((sqe.commandID, sqe.opcode, slba, blocks))
                            } else {
                                try await completeCommand(cid: sqe.commandID, opcode: sqe.opcode, slba: slba, blocks: blocks)
                            }
                        case .h2cData(let h2c):
                            guard var entry = pendingWrites[h2c.cccid] else { continue }
                            entry.buf.append(h2c.data)
                            if h2c.last {
                                pendingWrites.removeValue(forKey: h2c.cccid)
                                storage.replaceSubrange(entry.offset ..< (entry.offset + entry.buf.count), with: entry.buf)
                                completedCommands += 1
                                let cqe = CQE(sqID: 1, commandID: h2c.cccid, status: .success)
                                try await transport.send(serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
                            } else {
                                pendingWrites[h2c.cccid] = entry
                            }
                        default:
                            break
                        }
                    }
                }
            } catch {}
        }

        private func completeCommand(cid: UInt16, opcode: UInt8, slba: UInt64, blocks: Int) async throws {
            completedCommands += 1
            if opcode == NVMeOpcode.NVM.read {
                let byteOff = Int(slba) * 4096
                let byteLen = blocks * 4096
                let payload = Data(storage[byteOff ..< (byteOff + byteLen)])
                if multiPDUChunkBytes > 0 && multiPDUChunkBytes < byteLen {
                    var pos = 0
                    while pos < byteLen {
                        let next = min(pos + multiPDUChunkBytes, byteLen)
                        let part = Data(payload[pos ..< next])
                        let last = next == byteLen
                        let pdu = C2HDataPDU(cccid: cid, dataOffset: UInt32(pos), data: part, last: last, success: last)
                        try await transport.send(serializer.serialize(pdu.encode()))
                        pos = next
                    }
                } else {
                    let pdu = C2HDataPDU(cccid: cid, dataOffset: 0, data: payload, last: true, success: true)
                    try await transport.send(serializer.serialize(pdu.encode()))
                }
            } else {
                let cqe = CQE(sqID: 1, commandID: cid, status: .success)
                try await transport.send(serializer.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
            }
        }
    }

    // MARK: - NVMeQueue regressions

    @Test("Cancelling a woken slot waiter hands the free slot to the next waiter without starvation")
    func slotWaiterCancellationDoesNotStarveNextWaiter() async throws {
        let (client, serverEnd) = LocalPipeEndpoint.pair()
        let server = MiniNVMeQueueServer(transport: serverEnd, holdIOCommands: true)
        let serverTask = Task { await server.run() }
        defer { serverTask.cancel() }

        // entries = 2 -> at most 1 command in flight at a time!
        let queue = NVMeQueue(transport: client, queueID: 1, entries: 2, requestDigests: false, maxPDUBytes: 1 << 20)
        _ = try await queue.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:slot-starve",
            controllerID: 1,
            keepAliveMS: 0
        )

        let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 0, blocks: 1, blockSize: 4096)

        // Command 1 takes the only available slot.
        let cmd1 = Task { try await queue.submitChecked(readSQE, expectedRead: 4096) }
        while await server.heldCIDs.count < 1 {
            try await Task.sleep(for: .milliseconds(2))
        }

        // Waiter A and Waiter B both park in slotWaiters.
        let waiterA = Task { try await queue.submitChecked(readSQE, expectedRead: 4096) }
        try await Task.sleep(for: .milliseconds(5))
        let waiterB = Task { try await queue.submitChecked(readSQE, expectedRead: 4096) }
        try await Task.sleep(for: .milliseconds(5))

        // Cancel Waiter A, then complete Cmd 1: Waiter B MUST wake and execute!
        waiterA.cancel()
        try await server.releaseNextHeld()
        _ = try await cmd1.value

        let deadline = ContinuousClock.now + .seconds(2)
        while await server.heldCIDs.count < 1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await server.heldCIDs.count == 1, "Waiter B starved after Waiter A was cancelled")
        try await server.releaseNextHeld()
        let resB = try await waiterB.value
        #expect(resB.data.count == 4096)

        await queue.close()
    }

    @Test("NVMeQueue handles single-PDU read, multi-PDU read, and R2T solicited write from non-zero startIndex slices")
    func queueSingleAndMultiPDUAndSlicedR2T() async throws {
        for multiChunk in [0, 4096] {
            let (client, serverEnd) = LocalPipeEndpoint.pair()
            let server = MiniNVMeQueueServer(
                transport: serverEnd,
                digests: NVMeTCPDigests(header: true, data: true),
                holdIOCommands: false,
                multiPDUChunkBytes: multiChunk
            )
            let serverTask = Task { await server.run() }
            defer { serverTask.cancel() }

            let queue = NVMeQueue(
                transport: client,
                queueID: 1,
                entries: 64,
                requestDigests: true,
                maxPDUBytes: 1 << 20,
                inCapsuleLimit: 0 // force solicited R2T -> chunked H2CData (4 KiB maxH2CData)
            )
            _ = try await queue.connect(
                host: NVMeHostIdentity(uuid: UUID()),
                subsystemNQN: "nqn.2026-12.test:slice-r2t",
                controllerID: 1,
                keepAliveMS: 0
            )

            let big = Self.pattern(40960, seed: 0x61)
            let slicedPayload = big[4096 ..< 28672] // 24 KiB slice at startIndex 4096
            #expect(slicedPayload.startIndex == 4096)
            #expect(slicedPayload.count == 24576)

            let writeSQE = NVMeCommands.write(
                commandID: 0, nsid: 1, slba: 2, blocks: 6, blockSize: 4096, fua: true, inCapsule: false
            )
            _ = try await queue.submitChecked(writeSQE, data: slicedPayload)

            let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 2, blocks: 6, blockSize: 4096)
            let comp = try await queue.submitChecked(readSQE, expectedRead: 24576)
            #expect(comp.data == Data(slicedPayload))

            await queue.close()
        }
    }

    private final class BatchPipeTransport: BatchSendTransport, @unchecked Sendable {
        let inner: LocalPipeEndpoint
        struct Counters {
            var singleSends = 0
            var batchSends = 0
            var maxBatchSize = 0
            var delayNextSingleSend = false
        }
        let counters = OSAllocatedUnfairLock(initialState: Counters())

        init(inner: LocalPipeEndpoint) {
            self.inner = inner
        }

        func armSingleSendDelay() {
            counters.withLock { $0.delayNextSingleSend = true }
        }

        func send(_ data: Data) async throws {
            let shouldYield = counters.withLock { c -> Bool in
                c.singleSends += 1
                if c.delayNextSingleSend {
                    c.delayNextSingleSend = false
                    return true
                }
                return false
            }
            if shouldYield {
                try? await Task.sleep(for: .milliseconds(8))
            }
            try await inner.send(data)
        }

        func sendBatch(_ frames: [Data]) async throws {
            counters.withLock { c in
                c.batchSends += 1
                if frames.count > c.maxBatchSize { c.maxBatchSize = frames.count }
            }
            var combined = Data()
            combined.reserveCapacity(frames.reduce(0) { $0 + $1.count })
            for f in frames { combined.append(f) }
            try await inner.send(combined)
        }

        func receive() async throws -> Data? {
            try await inner.receive()
        }

        func close() async {
            await inner.close()
        }
    }

    @Test("NVMeQueue coalesces concurrently queued PDUs over BatchSendTransport without dropping frames")
    func nvmeQueueBatchSendTransportCoalescing() async throws {
        let (rawClient, serverEnd) = LocalPipeEndpoint.pair()
        let client = BatchPipeTransport(inner: rawClient)
        let server = MiniNVMeQueueServer(transport: serverEnd, digests: NVMeTCPDigests(header: true, data: true))
        let serverTask = Task { await server.run() }
        defer { serverTask.cancel() }

        let queue = NVMeQueue(transport: client, queueID: 1, entries: 128, requestDigests: true, maxPDUBytes: 1 << 20)
        _ = try await queue.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:batch",
            controllerID: 1,
            keepAliveMS: 0
        )

        // Pause the first I/O send briefly so concurrent callers queue behind it and coalesce into sendBatch().
        client.armSingleSendDelay()
        let burst = 64
        let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 0, blocks: 1, blockSize: 4096)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0 ..< burst {
                group.addTask {
                    let comp = try await queue.submitChecked(readSQE, expectedRead: 4096)
                    return comp.data.count
                }
            }
            var total = 0
            for try await n in group {
                #expect(n == 4096)
                total += 1
            }
            #expect(total == burst)
        }
        let stats = client.counters.withLock { $0 }
        #expect(stats.batchSends > 0 && stats.maxBatchSize >= 2,
                "Expected OutboundSendPipeline to coalesce queued frames via sendBatch, got \(stats)")
        await queue.close()
    }

    // MARK: - Micro-benchmarks

    @Test("Micro-benchmark: NVMeTCPSerializer + NVMeTCPDeframer + pipelined QD=32 NVMeQueue throughput")
    func nvmeHotPathMicroBenchmark() async throws {
        // 1. Frame + Deframe 256 KiB x 256 iterations (64 MiB) with CRC32C digests enabled
        let digests = NVMeTCPDigests(header: true, data: true)
        let serializer = NVMeTCPSerializer(digests: digests)
        var deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: (1 << 20) + 4096)
        let payload256K = Self.pattern(256 << 10, seed: 0xA5)
        let c2hWire = serializer.serialize(
            C2HDataPDU(cccid: 1, dataOffset: 0, data: payload256K, last: true, success: true).encode()
        )
        let rounds = 256
        let t0 = ContinuousClock.now
        var checksumAcc: UInt8 = 0
        for i in 0 ..< rounds {
            let h2c = serializer.serializeH2CData(
                cccid: UInt16(i & 0xFF),
                ttag: 1,
                dataOffset: 0,
                data: payload256K,
                byteRange: 0 ..< payload256K.count,
                last: true
            )
            checksumAcc ^= h2c.u8(0)
            deframer.append(c2hWire)
            if case .c2hData(_, _, let data, true, true, false) = try deframer.nextPacket() {
                checksumAcc ^= data.u8(0)
            } else {
                Issue.record("expected c2hData in benchmark")
            }
        }
        let framingElapsed = t0.duration(to: ContinuousClock.now)
        let framingSec = Double(framingElapsed.components.seconds) + Double(framingElapsed.components.attoseconds) / 1e18
        let framingMBps = (Double(rounds * payload256K.count * 2) / (1024.0 * 1024.0)) / max(framingSec, 1e-6)
        #expect(framingMBps > 100.0, "Expected >100 MiB/s combined NVMe CRC32C serialize+deframe, got \(framingMBps) MiB/s (acc=\(checksumAcc))")

        // 2. Pipelined QD=32 4 KiB reads over LocalPipeEndpoint (2,048 ops)
        let (client, serverEnd) = LocalPipeEndpoint.pair()
        let server = MiniNVMeQueueServer(transport: serverEnd, digests: NVMeTCPDigests(), holdIOCommands: false)
        let serverTask = Task { await server.run() }
        defer { serverTask.cancel() }

        let queue = NVMeQueue(transport: client, queueID: 1, entries: 128, requestDigests: false, maxPDUBytes: 1 << 20)
        _ = try await queue.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:bench",
            controllerID: 1,
            keepAliveMS: 0
        )

        let totalOps = 2048
        let qd = 32
        let opsPerWorker = totalOps / qd
        let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 0, blocks: 1, blockSize: 4096)

        let qStart = ContinuousClock.now
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0 ..< qd {
                group.addTask {
                    var done = 0
                    for _ in 0 ..< opsPerWorker {
                        let comp = try await queue.submitChecked(readSQE, expectedRead: 4096)
                        if comp.data.count == 4096 { done += 1 }
                    }
                    return done
                }
            }
            var sum = 0
            for try await n in group { sum += n }
            #expect(sum == totalOps)
        }
        let qElapsed = qStart.duration(to: ContinuousClock.now)
        let qSec = Double(qElapsed.components.seconds) + Double(qElapsed.components.attoseconds) / 1e18
        let iops = Double(totalOps) / max(qSec, 1e-6)
        print(String(format: "[NVMePerfBench] CRC32C frame+deframe=%.1f MiB/s, QD=32 4K pipe=%.0f IOPS (%.1f ms)",
                     framingMBps, iops, qSec * 1000.0))
        #expect(iops > 1000.0, "Expected >1000 IOPS on pipelined NVMeQueue, got \(iops)")
        await queue.close()
    }

    // MARK: - Round 2 Regressions & Loopback DirectPipeline Benchmark

    @Test("Round 2: zero-CoW serializeCapsuleCmd, serializeBlockIOCapsule, and serializeH2CDataBatch parity")
    func round2SerializerBlockIOAndH2CBatchParity() {
        let digestCombos: [NVMeTCPDigests] = [
            NVMeTCPDigests(header: false, data: false),
            NVMeTCPDigests(header: true, data: false),
            NVMeTCPDigests(header: false, data: true),
            NVMeTCPDigests(header: true, data: true),
        ]
        let payload = Self.pattern(20480, seed: 0x47)
        let slice = payload[1024 ..< 17408] // 16 KiB slice at startIndex 1024

        for digests in digestCombos {
            let s = NVMeTCPSerializer(digests: digests)

            // 1. Zero-CoW commandIDOverride + sglOverride parity (caller's SQE untouched)
            let baseSQE = NVMeCommands.write(
                commandID: 0, nsid: 3, slba: 0x1020_3040, blocks: 8, blockSize: 512, fua: true, inCapsule: false
            )
            var mutated = baseSQE
            mutated.commandID = 0x2233
            mutated.sgl = .inCapsule(length: 4096)
            let refMut = s.serializeCapsuleCmd(sqe: mutated.bytes, inCapsuleData: payload.prefix(4096))
            let fastZeroCoW = s.serializeCapsuleCmd(
                sqe: baseSQE.bytes,
                commandIDOverride: 0x2233,
                sglOverride: .inCapsule(length: 4096),
                inCapsuleData: payload.prefix(4096)
            )
            #expect(fastZeroCoW == refMut)
            #expect(baseSQE.commandID == 0 && !baseSQE.sgl.isInCapsule)

            // 2. serializeBlockIOCapsule parity for Read, Write (in-capsule & R2T), 65536-block boundary, and Flush
            for fua in [false, true] {
                let refRead = s.serializeCapsuleCmd(
                    sqe: NVMeCommands.read(commandID: 99, nsid: 2, slba: 123456, blocks: 65536, blockSize: 512, fua: fua).bytes,
                    inCapsuleData: nil
                )
                let fastRead = s.serializeBlockIOCapsule(
                    opcode: NVMeOpcode.NVM.read,
                    commandID: 99,
                    nsid: 2,
                    slba: 123456,
                    blocks: 65536,
                    fua: fua,
                    transferLength: 65536 * 512,
                    inCapsuleData: nil
                )
                #expect(fastRead == refRead)

                let refWriteInCap = s.serializeCapsuleCmd(
                    sqe: NVMeCommands.write(commandID: 100, nsid: 2, slba: 4096, blocks: 8, blockSize: 512, fua: fua, inCapsule: true).bytes,
                    inCapsuleData: payload.prefix(4096)
                )
                let fastWriteInCap = s.serializeBlockIOCapsule(
                    opcode: NVMeOpcode.NVM.write,
                    commandID: 100,
                    nsid: 2,
                    slba: 4096,
                    blocks: 8,
                    fua: fua,
                    transferLength: 4096,
                    inCapsuleData: payload.prefix(4096)
                )
                #expect(fastWriteInCap == refWriteInCap)

                let refWriteR2T = s.serializeCapsuleCmd(
                    sqe: NVMeCommands.write(commandID: 101, nsid: 2, slba: 8192, blocks: 32, blockSize: 512, fua: fua, inCapsule: false).bytes,
                    inCapsuleData: nil
                )
                let fastWriteR2T = s.serializeBlockIOCapsule(
                    opcode: NVMeOpcode.NVM.write,
                    commandID: 101,
                    nsid: 2,
                    slba: 8192,
                    blocks: 32,
                    fua: fua,
                    transferLength: 16384,
                    inCapsuleData: nil
                )
                #expect(fastWriteR2T == refWriteR2T)
            }

            let refFlush = s.serializeCapsuleCmd(sqe: NVMeCommands.flush(commandID: 7, nsid: 1).bytes, inCapsuleData: nil)
            let fastFlush = s.serializeBlockIOCapsule(
                opcode: NVMeOpcode.NVM.flush,
                commandID: 7,
                nsid: 1,
                slba: 0,
                blocks: 0,
                fua: false,
                transferLength: 0,
                inCapsuleData: nil
            )
            #expect(fastFlush == refFlush)

            // 3. serializeH2CDataBatch matches individually concatenated H2CData PDUs (incl. non-zero startIndex & odd tail)
            for markLast in [false, true] {
                let oddRange = 0 ..< 13_003
                let maxH2C = 4096
                var expected = Data()
                var off = 0
                while off < oddRange.count {
                    let end = min(off + maxH2C, oddRange.count)
                    expected.append(s.serializeH2CData(
                        cccid: 0x3456,
                        ttag: 0x0009,
                        dataOffset: UInt32(4096 + off),
                        data: slice,
                        byteRange: off ..< end,
                        last: markLast && (end == oddRange.count)
                    ))
                    off = end
                }
                let batched = s.serializeH2CDataBatch(
                    cccid: 0x3456,
                    ttag: 0x0009,
                    dataOffsetBase: 4096,
                    data: slice,
                    byteRange: oddRange,
                    maxH2CData: maxH2C,
                    markLastPDU: markLast
                )
                #expect(batched == expected)
            }
        }
    }

    @Test("Round 2: NVMeTCPDeframer.drain zero-copy fused DDGST and lazy lastHeader on framing/body errors")
    func round2DeframerDrainFusedDDGSTAndLazyLastHeader() throws {
        let digests = NVMeTCPDigests(header: true, data: true)
        let s = NVMeTCPSerializer(digests: digests)
        let payload8K = Self.pattern(8192, seed: 0x91)
        let cqe = CQE(dw0: 1, dw1: 2, sqHead: 3, sqID: 1, commandID: 44, status: .success)
        let r2t = NVMeR2TPDU(cccid: 45, ttag: 7, offset: 0, length: 8192)
        let c2hWire = s.serialize(C2HDataPDU(cccid: 46, dataOffset: 0, data: payload8K, last: true, success: true).encode())

        var stream = Data()
        stream.append(s.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode()))
        stream.append(c2hWire)
        stream.append(s.serialize(r2t.encode()))

        for step in [stream.count, 1009, 257, 13] {
            var deframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: 65536)
            var gotCQE: CQE? = nil
            var gotC2H: Data? = nil
            var sawPreCopied = false
            var gotR2T: NVMeR2TPDU? = nil

            var pos = 0
            while pos < stream.count {
                let end = min(pos + step, stream.count)
                let chunk = Data(stream[pos ..< end])
                try deframer.drain(chunk) { pkt in
                    switch pkt {
                    case .capsuleResp(let c): gotCQE = c
                    case .c2hData(_, _, let borrowed, let preCopied, true, true, false):
                        if let preCopied {
                            sawPreCopied = true
                            gotC2H = preCopied
                        } else {
                            gotC2H = Data(borrowed)
                        }
                    case .r2t(let r): gotR2T = r
                    default: Issue.record("unexpected packet in drain test")
                    }
                }
                pos = end
            }
            #expect(deframer.buffered == 0)
            #expect(gotCQE == cqe)
            #expect(gotC2H == payload8K && sawPreCopied)
            #expect(gotR2T == r2t)
        }

        // Corrupted DDGST on fused single-PDU C2HData sets dataDigestFailed=true without throwing
        var badDataWire = c2hWire
        badDataWire[40] ^= 0xFF
        var badDataDeframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: 65536)
        var flaggedBad = false
        try badDataDeframer.drain(badDataWire) { pkt in
            if case .c2hData(_, _, _, _, true, true, let failed) = pkt {
                flaggedBad = failed
            }
        }
        #expect(flaggedBad)

        // Body-thrown error lazily populates lastHeader for H2CTermReq diagnostics
        struct SyntheticHandlerError: Error {}
        var bodyErrDeframer = NVMeTCPDeframer(digests: digests, maxPDUBytes: 65536)
        let respWire = s.serialize(CapsuleRespPDU(cqe: cqe.encoded).encode())
        #expect(throws: SyntheticHandlerError.self) {
            try bodyErrDeframer.drain(respWire) { _ in
                throw SyntheticHandlerError()
            }
        }
        #expect(bodyErrDeframer.lastHeader == respWire.prefix(24))
    }

    @Test("Round 2: Inline NVMeQueue deadline timer times out hung commands and parked slot waiters cleanly")
    func round2InlineDeadlineTimerOnNVMeQueue() async throws {
        let (client, serverEnd) = LocalPipeEndpoint.pair()
        let server = MiniNVMeQueueServer(transport: serverEnd, holdIOCommands: true)
        let serverTask = Task { await server.run() }
        defer { serverTask.cancel() }

        let queue = NVMeQueue(transport: client, queueID: 1, entries: 2, requestDigests: false, maxPDUBytes: 1 << 20)
        _ = try await queue.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:inline-deadline",
            controllerID: 1,
            keepAliveMS: 0
        )

        // Hold the sole slot with cmd1, then let waiter2 time out on slot wait.
        let cmd1 = Task {
            try await queue.submitBlockIO(
                opcode: NVMeOpcode.NVM.read, nsid: 1, slba: 0, blocks: 1, fua: false,
                expectedRead: 4096, timeout: .seconds(5)
            )
        }
        while await server.heldCIDs.count < 1 {
            try await Task.sleep(for: .milliseconds(2))
        }

        await #expect(throws: DeadlineError.self) {
            _ = try await queue.submitBlockIO(
                opcode: NVMeOpcode.NVM.read, nsid: 1, slba: 0, blocks: 1, fua: false,
                expectedRead: 4096, timeout: .milliseconds(40)
            )
        }
        _ = await cmd1.result
        _ = await queue.waitClosed()

        // Active in-flight command timeout via submit(_:timeout:)
        let (client2, serverEnd2) = LocalPipeEndpoint.pair()
        let server2 = MiniNVMeQueueServer(transport: serverEnd2, holdIOCommands: true)
        let serverTask2 = Task { await server2.run() }
        defer { serverTask2.cancel() }

        let queue2 = NVMeQueue(transport: client2, queueID: 1, entries: 8, requestDigests: false, maxPDUBytes: 1 << 20)
        _ = try await queue2.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:inline-deadline-2",
            controllerID: 1,
            keepAliveMS: 0
        )
        let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 0, blocks: 1, blockSize: 4096)
        await #expect(throws: DeadlineError.self) {
            _ = try await queue2.submit(readSQE, expectedRead: 4096, timeout: .milliseconds(40))
        }
        _ = await queue2.waitClosed()

        // Staggered deadlines: shorter-deadline cmd1 completes before firing;
        // timer MUST re-arm for longer-deadline hung cmd2 and time it out cleanly.
        let (client3, serverEnd3) = LocalPipeEndpoint.pair()
        let server3 = MiniNVMeQueueServer(transport: serverEnd3, holdIOCommands: true)
        let serverTask3 = Task { await server3.run() }
        defer { serverTask3.cancel() }

        let queue3 = NVMeQueue(transport: client3, queueID: 1, entries: 8, requestDigests: false, maxPDUBytes: 1 << 20)
        _ = try await queue3.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:inline-deadline-3",
            controllerID: 1,
            keepAliveMS: 0
        )
        let fastCmd = Task {
            try await queue3.submit(readSQE, expectedRead: 4096, timeout: .milliseconds(30))
        }
        while await server3.heldCIDs.count < 1 {
            try await Task.sleep(for: .milliseconds(2))
        }
        let hungCmd = Task {
            try await queue3.submit(readSQE, expectedRead: 4096, timeout: .milliseconds(90))
        }
        while await server3.heldCIDs.count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        // Release ONLY fastCmd; timer fires at ~30ms and must re-arm for hungCmd at ~90ms.
        try await server3.releaseNextHeld()
        let fastRes = try await fastCmd.value
        #expect(fastRes.cqe.status.isSuccess)

        await #expect(throws: DeadlineError.self) {
            _ = try await hungCmd.value
        }
        _ = await queue3.waitClosed()
    }

    #if canImport(Network)
    private final class NVMeLoopbackServerConnection: ConnectionTransport, @unchecked Sendable {
        let conn: NWConnection
        let queue = DispatchQueue(label: "io.wangan.xvolume.test.nvme-loopback-server")

        init(_ conn: NWConnection) { self.conn = conn }

        func start() async throws {
            let resumed = OSAllocatedUnfairLock(initialState: false)
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.withLock({ let p = $0; $0 = true; return !p }) { c.resume() }
                    case .failed(let err):
                        if resumed.withLock({ let p = $0; $0 = true; return !p }) {
                            c.resume(throwing: TransportError.connectFailed("\(err)"))
                        }
                    case .cancelled:
                        if resumed.withLock({ let p = $0; $0 = true; return !p }) {
                            c.resume(throwing: TransportError.closed)
                        }
                    default: break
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

        func close() async { conn.cancel() }
    }

    @Test("Round 2: Real loopback TCP DirectAsyncSendTransport NVMeQueue QD=32 4K + coalesced R2T 64K CRC32C benchmark")
    func round2LoopbackTCPDirectPipelineNVMeBenchmark() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        let queue = DispatchQueue(label: "io.wangan.xvolume.test.nvme-r2-listener")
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

        let digests = NVMeTCPDigests(header: true, data: true)
        let serverTask = Task {
            let rawConn: NWConnection = try await withCheckedThrowingContinuation { c in
                let existing = acceptState.withLock { s -> NWConnection? in
                    if let conn = s.conn { s.conn = nil; return conn }
                    s.waiter = c
                    return nil
                }
                if let existing { c.resume(returning: existing) }
            }
            let serverTx = NVMeLoopbackServerConnection(rawConn)
            try await serverTx.start()
            defer { Task { await serverTx.close() } }
            let server = MiniNVMeQueueServer(transport: serverTx, digests: digests, holdIOCommands: false)
            await server.run()
        }
        defer { serverTask.cancel() }

        let clientTx = try await NetworkTransport.connect(host: "127.0.0.1", port: port, timeout: .seconds(5))
        let nvmeQueue = NVMeQueue(
            transport: clientTx,
            queueID: 1,
            entries: 128,
            requestDigests: true,
            maxPDUBytes: 1 << 20,
            inCapsuleLimit: 0 // force R2T solicited writes (16x4KiB H2CData batch per 64KiB write)
        )
        _ = try await nvmeQueue.connect(
            host: NVMeHostIdentity(uuid: UUID()),
            subsystemNQN: "nqn.2026-12.test:r2-tcp-bench",
            controllerID: 1,
            keepAliveMS: 0
        )

        let payload64K = Self.pattern(65536, seed: 0x3B)
        // Seed disk with known pattern via solicited R2T write and verify readback.
        _ = try await nvmeQueue.submitBlockIO(
            opcode: NVMeOpcode.NVM.write, nsid: 1, slba: 0, blocks: 16, fua: false,
            data: payload64K, timeout: .seconds(5)
        )
        let verify = try await nvmeQueue.submitBlockIO(
            opcode: NVMeOpcode.NVM.read, nsid: 1, slba: 0, blocks: 16, fua: false,
            expectedRead: 65536, timeout: .seconds(5)
        )
        #expect(verify.cqe.status.isSuccess && verify.data == payload64K)

        let clock = ContinuousClock()
        let readOps = 1024
        let qd = 32
        let perWorker = readOps / qd
        let tRead = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< qd {
                group.addTask {
                    for _ in 0 ..< perWorker {
                        let comp = try await nvmeQueue.submitBlockIO(
                            opcode: NVMeOpcode.NVM.read, nsid: 1, slba: 0, blocks: 1, fua: false,
                            expectedRead: 4096, timeout: .seconds(5)
                        )
                        #expect(comp.cqe.status.isSuccess && comp.data.count == 4096)
                    }
                }
            }
            try await group.waitForAll()
        }
        let readDur = tRead.duration(to: clock.now)

        let writeOps = 64
        let tWrite = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    for _ in 0 ..< (writeOps / 8) {
                        let comp = try await nvmeQueue.submitBlockIO(
                            opcode: NVMeOpcode.NVM.write, nsid: 1, slba: 0, blocks: 16, fua: false,
                            data: payload64K, timeout: .seconds(5)
                        )
                        #expect(comp.cqe.status.isSuccess)
                    }
                }
            }
            try await group.waitForAll()
        }
        let writeDur = tWrite.duration(to: clock.now)

        let readSec = Double(readDur.components.seconds) + Double(readDur.components.attoseconds) * 1e-18
        let writeSec = Double(writeDur.components.seconds) + Double(writeDur.components.attoseconds) * 1e-18
        let iops = Double(readOps) / max(readSec, 1e-6)
        let writeMBps = (Double(writeOps * payload64K.count) / (1024.0 * 1024.0)) / max(writeSec, 1e-6)
        print(String(format: "[NVMePerfBench] Loopback TCP DirectPipeline (CRC32C): QD=32 4K=%.0f IOPS (%.1fms), 64K R2T write=%.1f MiB/s (%.1fms)",
                     iops, readSec * 1000, writeMBps, writeSec * 1000))
        #expect(iops > 1000.0 && writeMBps > 50.0)

        await nvmeQueue.close()
    }
    #endif

    @Test("Round 2: Timed NVMeQueue submit/submitBlockIO while sendPipeline is backpressured times out cleanly")
    func round2BackpressuredTimedSubmitTimesOutCleanly() async throws {
        final class StallingDirectNVMeTransport: DirectAsyncSendTransport, @unchecked Sendable {
            let base: LocalPipeEndpoint
            let maxPipelinedSends = 1
            let state = OSAllocatedUnfairLock(initialState: (
                stall: false,
                held: [@Sendable ((any Error)?) -> Void]()
            ))

            init(base: LocalPipeEndpoint) { self.base = base }

            func send(_ data: Data) async throws { try await base.send(data) }
            func sendBatch(_ frames: [Data]) async throws {
                var combined = Data()
                for f in frames { combined.append(f) }
                try await base.send(combined)
            }

            func enqueueDirectSend(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
                let stalled = state.withLock { s -> Bool in
                    if s.stall {
                        s.held.append(completion)
                        return true
                    }
                    return false
                }
                if stalled { return }
                Task {
                    do {
                        try await self.base.send(data)
                        completion(nil)
                    } catch {
                        completion(error)
                    }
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

            func receive() async throws -> Data? { try await base.receive() }
            func close() async {
                let cbs = state.withLock { s -> [@Sendable ((any Error)?) -> Void] in
                    let out = s.held
                    s.held = []
                    return out
                }
                await base.close()
                for cb in cbs { cb(TransportError.closed) }
            }
        }

        let payload256K = Data(repeating: 0xCD, count: 262_144)

        // Test both submitBlockIO and submit(_:timeout:) while sendPipeline is backpressured (> 4 MiB).
        for useBlockIO in [true, false] {
            let (rawClient, serverEnd) = LocalPipeEndpoint.pair()
            let tx = StallingDirectNVMeTransport(base: rawClient)
            let server = MiniNVMeQueueServer(transport: serverEnd, holdIOCommands: true)
            let serverTask = Task { await server.run() }
            defer { serverTask.cancel() }

            let queue = NVMeQueue(
                transport: tx,
                queueID: 1,
                entries: 64,
                requestDigests: false,
                maxPDUBytes: 1 << 20,
                inCapsuleLimit: 262_144
            )
            _ = try await queue.connect(
                host: NVMeHostIdentity(uuid: UUID()),
                subsystemNQN: "nqn.2026-12.test:nvme-bp-timeout",
                controllerID: 1,
                keepAliveMS: 0
            )

            tx.state.withLock { $0.stall = true }
            var fillers: [Task<NVMeCompletion, any Error>] = []
            for _ in 0 ..< 17 { // 17 x 256 KiB = 4.25 MiB > 4 MiB maxQueuedBytes
                fillers.append(Task {
                    try await queue.submitBlockIO(
                        opcode: NVMeOpcode.NVM.write,
                        nsid: 1,
                        slba: 0,
                        blocks: 64,
                        fua: false,
                        data: payload256K,
                        timeout: .seconds(10)
                    )
                })
            }
            try await Task.sleep(for: .milliseconds(20))

            let t0 = ContinuousClock.now
            await #expect(throws: DeadlineError.self) {
                if useBlockIO {
                    _ = try await queue.submitBlockIO(
                        opcode: NVMeOpcode.NVM.read,
                        nsid: 1,
                        slba: 0,
                        blocks: 1,
                        fua: false,
                        expectedRead: 4096,
                        timeout: .milliseconds(50)
                    )
                } else {
                    let readSQE = NVMeCommands.read(commandID: 0, nsid: 1, slba: 0, blocks: 1, blockSize: 4096)
                    _ = try await queue.submit(readSQE, expectedRead: 4096, timeout: .milliseconds(50))
                }
            }
            let elapsed = t0.duration(to: ContinuousClock.now)
            #expect(elapsed < .seconds(2), "Backpressured timed NVMe submit took too long: \(elapsed)")
            _ = await queue.waitClosed()
            for f in fillers { f.cancel(); _ = await f.result }
        }
    }
}
