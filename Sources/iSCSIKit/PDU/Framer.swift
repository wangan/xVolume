import Foundation
import XVolumeCore

/// Digest configuration for one connection direction pair, fixed at the end
/// of login negotiation.
public struct DigestConfig: Sendable, Equatable {
    public var headerDigest: Bool
    public var dataDigest: Bool

    public init(headerDigest: Bool = false, dataDigest: Bool = false) {
        self.headerDigest = headerDigest
        self.dataDigest = dataDigest
    }
}

/// Zero-copy borrowed view of one framed PDU inside a deframer buffer or
/// inbound transport chunk. Valid only for the synchronous duration of the
/// `PDUDeframer.drain(_:_:)` callback.
package struct BorrowedPDU {
    package let bhs: UnsafeRawBufferPointer // exactly 48 bytes
    package let ahs: UnsafeRawBufferPointer
    package let data: UnsafeRawBufferPointer

    @inline(__always)
    package var opcodeByte: UInt8 { bhs[0] & 0x3F }

    @inline(__always)
    package var immediate: Bool { (bhs[0] & 0x40) != 0 }

    @inline(__always)
    package var opcode: Opcode? { Opcode(rawValue: opcodeByte) }

    @inline(__always)
    package func u8(_ offset: Int) -> UInt8 { bhs[offset] }

    @inline(__always)
    package func beU16(_ offset: Int) -> UInt16 {
        UInt16(bigEndian: bhs.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always)
    package func beU32(_ offset: Int) -> UInt32 {
        UInt32(bigEndian: bhs.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    package func beU64(_ offset: Int) -> UInt64 {
        UInt64(bigEndian: bhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    /// Materializes an owned `RawPDU` (used for cold control-path opcodes).
    package func materialize() -> RawPDU {
        let bhsData = Data(bytes: bhs.baseAddress!, count: 48)
        let ahsData = ahs.isEmpty ? Data() : Data(bytes: ahs.baseAddress!, count: ahs.count)
        let payloadData = data.isEmpty ? Data() : Data(bytes: data.baseAddress!, count: data.count)
        return RawPDU(bhs: bhsData, ahs: ahsData, data: payloadData)
    }
}

/// Serializes framed PDUs to wire bytes: BHS + AHS [+ HeaderDigest] + data
/// (4-byte padded) [+ DataDigest].
public struct PDUSerializer: Sendable {
    public var digests: DigestConfig

    public init(digests: DigestConfig = DigestConfig()) {
        self.digests = digests
    }

    /// Exact wire length of a PDU with `ahsLength` AHS bytes and `dataLength`
    /// data-segment bytes under the active `digests` config.
    @inline(__always)
    package func wireLength(ahsLength: Int = 0, dataLength: Int) -> Int {
        let headerLen = 48 + ahsLength
        let headerDigestLen = digests.headerDigest ? 4 : 0
        let paddedData = padded4(dataLength)
        let dataDigestLen = (digests.dataDigest && dataLength > 0) ? 4 : 0
        return headerLen + headerDigestLen + paddedData + dataDigestLen
    }

    public func serialize(_ raw: RawPDU) -> Data {
        precondition(raw.ahs.count % 4 == 0, "AHS must be 4-byte aligned")
        let ahsLen = raw.ahs.count
        let dataLen = raw.data.count
        let headerLen = 48 + ahsLen
        let paddedDataLen = padded4(dataLen)
        let padLen = paddedDataLen - dataLen
        var out = Data(capacity: wireLength(ahsLength: ahsLen, dataLength: dataLen))

        // Append BHS directly and patch TotalAHSLength / DataSegmentLength in
        // place inside `out`, avoiding a CoW copy of `raw.bhs`.
        out.append(raw.bhs)
        out.setU8(UInt8(ahsLen / 4), 4)
        out.setBE24(UInt32(dataLen), 5)
        if ahsLen > 0 {
            out.append(raw.ahs)
        }
        if digests.headerDigest {
            let hdrCRC = out.withUnsafeBytes { rawBuf in
                CRC32C.checksum(UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: headerLen))
            }
            CRC32C.appendWireBytes(hdrCRC, to: &out)
        }
        if dataLen > 0 {
            let dataStart = out.count
            out.append(raw.data)
            if padLen > 0 {
                var zeros: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
                withUnsafeBytes(of: &zeros) { z in
                    out.append(contentsOf: UnsafeRawBufferPointer(start: z.baseAddress, count: padLen))
                }
            }
            if digests.dataDigest {
                let dataCRC = out.withUnsafeBytes { rawBuf in
                    CRC32C.checksum(UnsafeRawBufferPointer(
                        start: rawBuf.baseAddress!.advanced(by: dataStart),
                        count: paddedDataLen
                    ))
                }
                CRC32C.appendWireBytes(dataCRC, to: &out)
            }
        }
        return out
    }

    public func serialize(_ pdu: some ProtocolDataUnit) -> Data {
        serialize(pdu.encode())
    }

    // MARK: - Zero-intermediate-allocation hot-path serializers

    /// Writes a 48-byte stack-built BHS + optional HeaderDigest + payload +
    /// 4-byte padding + optional DataDigest directly into `out`.
    @inline(__always)
    private func appendFramedBHS(
        _ bhs: UnsafeRawBufferPointer,
        dataSegment: UnsafeRawBufferPointer,
        to out: inout Data
    ) {
        out.append(contentsOf: bhs)
        if digests.headerDigest {
            CRC32C.appendWireBytes(CRC32C.checksum(bhs), to: &out)
        }
        let dataLen = dataSegment.count
        if dataLen > 0 {
            let paddedDataLen = padded4(dataLen)
            let padLen = paddedDataLen - dataLen
            let dataStart = out.count
            out.append(contentsOf: dataSegment)
            if padLen > 0 {
                var zeros: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
                withUnsafeBytes(of: &zeros) { z in
                    out.append(contentsOf: UnsafeRawBufferPointer(start: z.baseAddress, count: padLen))
                }
            }
            if digests.dataDigest {
                let dataCRC = out.withUnsafeBytes { rawBuf in
                    CRC32C.checksum(UnsafeRawBufferPointer(
                        start: rawBuf.baseAddress!.advanced(by: dataStart),
                        count: paddedDataLen
                    ))
                }
                CRC32C.appendWireBytes(dataCRC, to: &out)
            }
        }
    }

    /// Serializes a `SCSICommandPDU` (and optional contiguous unsolicited
    /// `Data-Out` burst when `InitialR2T=No`) directly into one wire `Data`
    /// with zero intermediate `BHSBuilder` / `Data` slice allocations.
    package func serializeSCSICommand(
        immediate: Bool = false,
        read: Bool,
        write: Bool,
        attribute: SCSICommandPDU.TaskAttribute,
        lun: UInt64,
        initiatorTaskTag: UInt32,
        expectedDataTransferLength: UInt32,
        cmdSN: UInt32,
        expStatSN: UInt32,
        cdb: Data,
        writeData: Data? = nil,
        immediateLength: Int = 0,
        unsolicitedEnd: Int = 0,
        targetMRDSL: Int = 8192
    ) -> Data {
        precondition(cdb.count <= 16, "CDBs longer than 16 bytes require AHS")
        let hasUnsolicitedTail = writeData != nil && unsolicitedEnd > immediateLength
        let chunkSize = max(1, targetMRDSL)

        var totalWire = wireLength(dataLength: immediateLength)
        if hasUnsolicitedTail {
            var off = immediateLength
            while off < unsolicitedEnd {
                let end = min(off + chunkSize, unsolicitedEnd)
                totalWire += wireLength(dataLength: end - off)
                off = end
            }
        }

        var out = Data(capacity: totalWire)
        var bhsStorage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &bhsStorage) { buf in
            buf[0] = Opcode.scsiCommand.rawValue | (immediate ? 0x40 : 0)
            let finalBit: UInt8 = hasUnsolicitedTail ? 0x00 : 0x80
            buf[1] = finalBit | (read ? 0x40 : 0) | (write ? 0x20 : 0) | attribute.rawValue
            buf[5] = UInt8((immediateLength >> 16) & 0xFF)
            buf[6] = UInt8((immediateLength >> 8) & 0xFF)
            buf[7] = UInt8(immediateLength & 0xFF)
            buf.storeBytes(of: lun.bigEndian, toByteOffset: 8, as: UInt64.self)
            buf.storeBytes(of: initiatorTaskTag.bigEndian, toByteOffset: 16, as: UInt32.self)
            buf.storeBytes(of: expectedDataTransferLength.bigEndian, toByteOffset: 20, as: UInt32.self)
            buf.storeBytes(of: cmdSN.bigEndian, toByteOffset: 24, as: UInt32.self)
            buf.storeBytes(of: expStatSN.bigEndian, toByteOffset: 28, as: UInt32.self)
            if !cdb.isEmpty {
                cdb.withUnsafeBytes { cdbRaw in
                    if let src = cdbRaw.baseAddress {
                        buf.baseAddress!.advanced(by: 32).copyMemory(from: src, byteCount: cdb.count)
                    }
                }
            }

            let rawBHS = UnsafeRawBufferPointer(buf)
            if let writeData, immediateLength > 0 {
                writeData.withUnsafeBytes { dataRaw in
                    let seg = UnsafeRawBufferPointer(start: dataRaw.baseAddress, count: immediateLength)
                    appendFramedBHS(rawBHS, dataSegment: seg, to: &out)
                }
            } else {
                appendFramedBHS(rawBHS, dataSegment: UnsafeRawBufferPointer(start: nil, count: 0), to: &out)
            }
        }

        if let writeData, hasUnsolicitedTail {
            appendDataOutSequence(
                to: &out,
                itt: initiatorTaskTag,
                lun: lun,
                ttt: 0xFFFF_FFFF,
                expStatSN: expStatSN,
                data: writeData,
                range: immediateLength ..< unsolicitedEnd,
                bufferOffsetBase: UInt32(immediateLength),
                maxSegmentLength: chunkSize
            )
        }
        return out
    }

    /// Serializes a `Data-Out` sequence (or sub-batch of an R2T burst) directly
    /// from `data[range]` into one contiguous wire `Data`, eliminating per-chunk
    /// `Data` slice copies and `BHSBuilder` allocations.
    package func serializeDataOutSequence(
        itt: UInt32,
        lun: UInt64,
        ttt: UInt32,
        expStatSN: UInt32,
        data: Data,
        range: Range<Int>,
        bufferOffsetBase: UInt32,
        maxSegmentLength: Int,
        startingDataSN: UInt32 = 0,
        markFinalPDU: Bool = true
    ) -> (wire: Data, pduCount: UInt32) {
        let chunkSize = max(1, maxSegmentLength)
        let length = range.count
        guard length > 0 else { return (Data(), 0) }
        var totalWire = 0
        var off = 0
        while off < length {
            let end = min(off + chunkSize, length)
            totalWire += wireLength(dataLength: end - off)
            off = end
        }
        var out = Data(capacity: totalWire)
        let pduCount = appendDataOutSequence(
            to: &out,
            itt: itt,
            lun: lun,
            ttt: ttt,
            expStatSN: expStatSN,
            data: data,
            range: range,
            bufferOffsetBase: bufferOffsetBase,
            maxSegmentLength: chunkSize,
            startingDataSN: startingDataSN,
            markFinalPDU: markFinalPDU
        )
        return (out, pduCount)
    }

    @discardableResult
    private func appendDataOutSequence(
        to out: inout Data,
        itt: UInt32,
        lun: UInt64,
        ttt: UInt32,
        expStatSN: UInt32,
        data: Data,
        range: Range<Int>,
        bufferOffsetBase: UInt32,
        maxSegmentLength: Int,
        startingDataSN: UInt32 = 0,
        markFinalPDU: Bool = true
    ) -> UInt32 {
        let length = range.count
        guard length > 0 else { return 0 }
        var emitted: UInt32 = 0
        data.withUnsafeBytes { dataRaw in
            guard let dataBase = dataRaw.baseAddress else { return }
            var bhsStorage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &bhsStorage) { buf in
                buf[0] = Opcode.scsiDataOut.rawValue
                buf.storeBytes(of: lun.bigEndian, toByteOffset: 8, as: UInt64.self)
                buf.storeBytes(of: itt.bigEndian, toByteOffset: 16, as: UInt32.self)
                buf.storeBytes(of: ttt.bigEndian, toByteOffset: 20, as: UInt32.self)
                buf.storeBytes(of: expStatSN.bigEndian, toByteOffset: 28, as: UInt32.self)
                let rawBHS = UnsafeRawBufferPointer(buf)

                var dataSN = startingDataSN
                var offset = 0
                while offset < length {
                    let end = min(offset + maxSegmentLength, length)
                    let segLen = end - offset
                    let isFinal = markFinalPDU && (end == length)
                    buf[1] = isFinal ? 0x80 : 0x00
                    buf[5] = UInt8((segLen >> 16) & 0xFF)
                    buf[6] = UInt8((segLen >> 8) & 0xFF)
                    buf[7] = UInt8(segLen & 0xFF)
                    buf.storeBytes(of: dataSN.bigEndian, toByteOffset: 36, as: UInt32.self)
                    buf.storeBytes(of: (bufferOffsetBase &+ UInt32(offset)).bigEndian, toByteOffset: 40, as: UInt32.self)
                    let seg = UnsafeRawBufferPointer(
                        start: dataBase.advanced(by: range.lowerBound + offset),
                        count: segLen
                    )
                    appendFramedBHS(rawBHS, dataSegment: seg, to: &out)
                    dataSN &+= 1
                    emitted &+= 1
                    offset = end
                }
            }
        }
        return emitted
    }
}

/// Incremental deframer: feed arbitrary byte chunks, pull complete PDUs.
/// Verifies digests and enforces a data-segment length limit (protects the
/// receive path from a hostile/broken peer allocating unbounded memory).
public struct PDUDeframer: Sendable {
    public var digests: DigestConfig
    /// Upper bound accepted for DataSegmentLength; our negotiated
    /// MaxRecvDataSegmentLength plus slack for login-phase PDUs.
    public var maxDataSegmentLength: Int

    private var buffer = Data()
    /// Bytes at the front of `buffer` already handed out as PDUs. Consuming
    /// via `removeFirst` per PDU would be quadratic; an index is O(1), and the
    /// front is reclaimed in one copy once large enough.
    private var consumed = 0

    /// Compact once the dead prefix exceeds this, or half the buffer.
    private static let compactThreshold = 512 * 1024
    /// Maximum buffer size retained across drained PDUs; larger buffers are
    /// released so a single giant PDU never pins multi-megabyte RSS.
    private static let maxRetainedBufferCapacity = 1024 * 1024

    public init(digests: DigestConfig = DigestConfig(), maxDataSegmentLength: Int = 1 << 24) {
        self.digests = digests
        self.maxDataSegmentLength = min(maxDataSegmentLength, 1 << 24)
    }

    public mutating func append(_ bytes: Data) {
        compactIfNeeded()
        buffer.append(bytes)
    }

    /// Bytes buffered but not yet consumed as a complete PDU.
    public var buffered: Int { buffer.count - consumed }

    /// Reclaim the dead prefix while reusing the underlying backing store up to
    /// `maxRetainedBufferCapacity` (`1 MiB`) to eliminate per-PDU heap churn.
    ///
    /// **Must not use `removeFirst`**: `Data` is a slice type, so that keeps
    /// the original backing store and grows RSS 1:1 with bytes received. Instead,
    /// buffers within `maxRetainedBufferCapacity` shift in place via `memmove`
    /// (or `removeAll(keepingCapacity: true)` when empty), while oversized buffers
    /// copy into a fresh `Data` to drop the large backing store immediately.
    private mutating func compactIfNeeded() {
        guard consumed > 0 else { return }
        guard consumed >= Self.compactThreshold || consumed * 2 >= buffer.count else { return }
        let remaining = buffer.count - consumed
        if remaining <= 0 {
            if buffer.count <= Self.maxRetainedBufferCapacity {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data()
            }
        } else if buffer.startIndex == 0 && buffer.count <= Self.maxRetainedBufferCapacity {
            buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memmove(base, base.advanced(by: consumed), remaining)
            }
            buffer.count = remaining
        } else {
            var fresh = Data(capacity: remaining)
            fresh.append(contentsOf: buffer[(buffer.startIndex + consumed)...])
            buffer = fresh
        }
        consumed = 0
    }

    /// Zero-copy fast-path framing over an inbound transport chunk:
    /// - When `buffered == 0`, complete PDUs in `chunk` are parsed, digest-checked,
    ///   and handed directly to `body` as `BorrowedPDU` views WITHOUT copying
    ///   `chunk` into `self.buffer` or allocating a 48-byte `bhs` `Data` per PDU.
    ///   Only a trailing incomplete fragment (if any) is retained in `self.buffer`.
    /// - When `buffered > 0`, `chunk` is appended to `self.buffer` and complete
    ///   PDUs are likewise yielded as `BorrowedPDU` views with bounded buffer reuse.
    package mutating func drain(_ chunk: Data, _ body: (BorrowedPDU) throws -> Void) throws {
        guard !chunk.isEmpty else { return }

        if buffered == 0 {
            let chunkCount = chunk.count
            var pos = 0
            try chunk.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                pos = try parseAllComplete(base: base, count: chunkCount, start: 0, body)
            }
            if pos < chunkCount {
                // Only retain the incomplete trailing fragment.
                if consumed != 0 {
                    consumed = 0
                    buffer.removeAll(keepingCapacity: buffer.count <= Self.maxRetainedBufferCapacity)
                }
                let startIdx = chunk.startIndex + pos
                buffer.append(contentsOf: chunk[startIdx ..< chunk.endIndex])
            }
            return
        }

        compactIfNeeded()
        buffer.append(chunk)
        let bufCount = buffer.count
        var pos = consumed
        defer {
            consumed = pos
            reclaimIfDrained()
        }
        try buffer.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            pos = try parseAllComplete(base: base, count: bufCount, start: pos, body)
        }
    }

    @inline(__always)
    private func parseAllComplete(
        base: UnsafeRawPointer,
        count: Int,
        start: Int,
        _ body: (BorrowedPDU) throws -> Void
    ) throws -> Int {
        var pos = start
        let checkHeaderDigest = digests.headerDigest
        let checkDataDigest = digests.dataDigest
        let maxSeg = maxDataSegmentLength

        while true {
            let avail = count - pos
            guard avail >= 48 else { break }

            let pduBase = base.advanced(by: pos)
            let ahsLen = Int(pduBase.load(fromByteOffset: 4, as: UInt8.self)) * 4
            let b5 = Int(pduBase.load(fromByteOffset: 5, as: UInt8.self))
            let b6 = Int(pduBase.load(fromByteOffset: 6, as: UInt8.self))
            let b7 = Int(pduBase.load(fromByteOffset: 7, as: UInt8.self))
            let dataLen = (b5 << 16) | (b6 << 8) | b7
            guard dataLen <= maxSeg else {
                throw PDUError.dataSegmentTooLarge(length: dataLen, limit: maxSeg)
            }

            let headerLen = 48 + ahsLen
            let headerDigestLen = checkHeaderDigest ? 4 : 0
            let paddedData = padded4(dataLen)
            let dataDigestLen = (checkDataDigest && dataLen > 0) ? 4 : 0
            let total = headerLen + headerDigestLen + paddedData + dataDigestLen
            guard avail >= total else { break }

            if checkHeaderDigest {
                let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: pduBase, count: headerLen))
                let onWire = UInt32(littleEndian: pduBase.loadUnaligned(fromByteOffset: headerLen, as: UInt32.self))
                guard expected == onWire else { throw PDUError.headerDigestMismatch }
            }
            let dataOff = headerLen + headerDigestLen
            if dataDigestLen > 0 {
                let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: pduBase.advanced(by: dataOff), count: paddedData))
                let onWire = UInt32(littleEndian: pduBase.loadUnaligned(fromByteOffset: dataOff + paddedData, as: UInt32.self))
                guard expected == onWire else { throw PDUError.dataDigestMismatch }
            }

            let borrowed = BorrowedPDU(
                bhs: UnsafeRawBufferPointer(start: pduBase, count: 48),
                ahs: ahsLen > 0
                    ? UnsafeRawBufferPointer(start: pduBase.advanced(by: 48), count: ahsLen)
                    : UnsafeRawBufferPointer(start: nil, count: 0),
                data: dataLen > 0
                    ? UnsafeRawBufferPointer(start: pduBase.advanced(by: dataOff), count: dataLen)
                    : UnsafeRawBufferPointer(start: nil, count: 0)
            )
            pos += total
            try body(borrowed)
        }
        return pos
    }

    @inline(__always)
    private mutating func reclaimIfDrained() {
        if consumed >= buffer.count {
            if buffer.count <= Self.maxRetainedBufferCapacity {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data()
            }
            consumed = 0
        }
    }

    /// Returns the next complete PDU, or nil if more bytes are needed.
    /// On a thrown error the deframer state is poisoned — at ERL0 any framing
    /// or digest error tears down the connection, so no resync is attempted.
    public mutating func next() throws -> RawPDU? {
        let avail = buffer.count - consumed
        guard avail >= 48 else { return nil }

        let ahsLen = Int(buffer.u8(consumed + 4)) * 4
        let dataLen = Int(buffer.beU24(consumed + 5))
        guard dataLen <= maxDataSegmentLength else {
            throw PDUError.dataSegmentTooLarge(length: dataLen, limit: maxDataSegmentLength)
        }

        let headerLen = 48 + ahsLen
        let headerDigestLen = digests.headerDigest ? 4 : 0
        let paddedData = padded4(dataLen)
        let dataDigestLen = (digests.dataDigest && dataLen > 0) ? 4 : 0
        let total = headerLen + headerDigestLen + paddedData + dataDigestLen
        guard avail >= total else { return nil }

        let dataStart = consumed + headerLen + headerDigestLen

        // Verify digests and copy fields directly from raw buffer memory so
        // `raw` never shares `buffer`'s backing storage (keeping `buffer`
        // uniquely referenced for zero-allocation `removeAll(keepingCapacity: true)`
        // / in-place memmove) and zero intermediate `Data` slices are created.
        let raw: RawPDU = try buffer.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else {
                return RawPDU(bhs: Data(), ahs: Data(), data: Data())
            }
            let pduBase = base.advanced(by: consumed)
            if digests.headerDigest {
                let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: pduBase, count: headerLen))
                let onWire = UInt32(littleEndian: pduBase.loadUnaligned(fromByteOffset: headerLen, as: UInt32.self))
                guard expected == onWire else { throw PDUError.headerDigestMismatch }
            }
            if dataDigestLen > 0 {
                let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: dataStart), count: paddedData))
                let onWire = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: dataStart + paddedData, as: UInt32.self))
                guard expected == onWire else { throw PDUError.dataDigestMismatch }
            }
            let bhs = Data(bytes: pduBase, count: 48)
            let ahs = ahsLen > 0
                ? Data(bytes: pduBase.advanced(by: 48), count: ahsLen)
                : Data()
            let data = dataLen > 0
                ? Data(bytes: base.advanced(by: dataStart), count: dataLen)
                : Data()
            return RawPDU(bhs: bhs, ahs: ahs, data: data)
        }
        consumed += total
        reclaimIfDrained()
        return raw
    }
}
