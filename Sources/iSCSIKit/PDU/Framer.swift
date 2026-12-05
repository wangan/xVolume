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
        let total = wireLength(ahsLength: ahsLen, dataLength: dataLen)

        return Self.allocateWireBuffer(byteCount: total) { base in
            raw.bhs.withUnsafeBytes { bhsRaw in
                if let src = bhsRaw.baseAddress {
                    base.copyMemory(from: src, byteCount: 48)
                }
            }
            base.storeBytes(of: UInt8(ahsLen / 4), toByteOffset: 4, as: UInt8.self)
            base.storeBytes(of: UInt8((dataLen >> 16) & 0xFF), toByteOffset: 5, as: UInt8.self)
            base.storeBytes(of: UInt8((dataLen >> 8) & 0xFF), toByteOffset: 6, as: UInt8.self)
            base.storeBytes(of: UInt8(dataLen & 0xFF), toByteOffset: 7, as: UInt8.self)
            if ahsLen > 0 {
                raw.ahs.withUnsafeBytes { ahsRaw in
                    if let src = ahsRaw.baseAddress {
                        base.advanced(by: 48).copyMemory(from: src, byteCount: ahsLen)
                    }
                }
            }
            var offset = headerLen
            if digests.headerDigest {
                let hdrCRC = CRC32C.checksum(UnsafeRawBufferPointer(start: base, count: headerLen))
                Self.writeLE32(hdrCRC, to: base, at: offset)
                offset += 4
            }
            if dataLen > 0 {
                let dataDst = base.advanced(by: offset)
                if digests.dataDigest {
                    var running = raw.data.withUnsafeBytes { dataRaw -> UInt32 in
                        guard let src = dataRaw.baseAddress else { return CRC32C.initial }
                        return CRC32C.copyAndUpdate(CRC32C.initial, dst: dataDst, src: src, count: dataLen)
                    }
                    if padLen > 0 {
                        let padPtr = dataDst.advanced(by: dataLen)
                        for i in 0 ..< padLen {
                            padPtr.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self)
                        }
                        running = CRC32C.update(running, UnsafeRawBufferPointer(start: padPtr, count: padLen))
                    }
                    Self.writeLE32(CRC32C.finalize(running), to: dataDst, at: paddedDataLen)
                } else {
                    raw.data.withUnsafeBytes { dataRaw in
                        if let src = dataRaw.baseAddress {
                            dataDst.copyMemory(from: src, byteCount: dataLen)
                        }
                    }
                    if padLen > 0 {
                        let padPtr = dataDst.advanced(by: dataLen)
                        for i in 0 ..< padLen {
                            padPtr.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self)
                        }
                    }
                }
            }
        }
    }

    public func serialize(_ pdu: some ProtocolDataUnit) -> Data {
        serialize(pdu.encode())
    }

    // MARK: - Zero-intermediate-allocation hot-path serializers

    @inline(__always)
    private static func allocateWireBuffer(byteCount: Int, _ fill: (UnsafeMutableRawPointer) -> Void) -> Data {
        guard byteCount > 0 else { return Data() }
        guard let ptr = malloc(byteCount) else {
            var fallback = Data(count: byteCount)
            fallback.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { fill(base) }
            }
            return fallback
        }
        fill(ptr)
        return Data(bytesNoCopy: ptr, count: byteCount, deallocator: .free)
    }

    @inline(__always)
    private static func writeLE32(_ value: UInt32, to base: UnsafeMutableRawPointer, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
        }
    }

    @inline(__always)
    private static func writeBE32(_ value: UInt32, to base: UnsafeMutableRawPointer, at offset: Int) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
        }
    }

    @inline(__always)
    private static func writeBE64(_ value: UInt64, to base: UnsafeMutableRawPointer, at offset: Int) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 8)
        }
    }

    /// Writes optional HeaderDigest + payload (fused copy + CRC32C when
    /// `dataDigest` is enabled) + 4-byte zero padding + optional DataDigest
    /// directly after a 48-byte BHS at `pduBase`, returning total bytes written.
    @inline(__always)
    private func finishFramedBHS(
        at pduBase: UnsafeMutableRawPointer,
        dataSegment: UnsafeRawBufferPointer,
        computeHeaderDigest: Bool = true
    ) -> Int {
        var offset = 48
        if digests.headerDigest {
            if computeHeaderDigest {
                let hdrCRC = CRC32C.checksum(UnsafeRawBufferPointer(start: pduBase, count: 48))
                Self.writeLE32(hdrCRC, to: pduBase, at: 48)
            }
            offset = 52
        }
        let dataLen = dataSegment.count
        if dataLen > 0 {
            let paddedDataLen = padded4(dataLen)
            let padLen = paddedDataLen - dataLen
            let dataDst = pduBase.advanced(by: offset)
            if digests.dataDigest {
                var running = CRC32C.copyAndUpdate(
                    CRC32C.initial,
                    dst: dataDst,
                    src: dataSegment.baseAddress!,
                    count: dataLen
                )
                if padLen > 0 {
                    let padPtr = dataDst.advanced(by: dataLen)
                    for i in 0 ..< padLen {
                        padPtr.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self)
                    }
                    running = CRC32C.update(running, UnsafeRawBufferPointer(start: padPtr, count: padLen))
                }
                Self.writeLE32(CRC32C.finalize(running), to: dataDst, at: paddedDataLen)
                offset += paddedDataLen + 4
            } else {
                dataDst.copyMemory(from: dataSegment.baseAddress!, byteCount: dataLen)
                if padLen > 0 {
                    let padPtr = dataDst.advanced(by: dataLen)
                    for i in 0 ..< padLen {
                        padPtr.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self)
                    }
                }
                offset += paddedDataLen
            }
        }
        return offset
    }

    /// Serializes a `SCSICommandPDU` (and optional contiguous unsolicited
    /// `Data-Out` burst when `InitialR2T=No`) directly into one `malloc`-backed
    /// wire `Data` with single-pass fused copy+CRC32C and zero intermediate
    /// allocations.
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
        return serializeSCSICommandCore(
            immediate: immediate,
            read: read,
            write: write,
            attribute: attribute,
            lun: lun,
            initiatorTaskTag: initiatorTaskTag,
            expectedDataTransferLength: expectedDataTransferLength,
            cmdSN: cmdSN,
            expStatSN: expStatSN,
            writeCDB: { dst in
                if !cdb.isEmpty {
                    cdb.withUnsafeBytes { cdbRaw in
                        if let src = cdbRaw.baseAddress {
                            dst.copyMemory(from: src, byteCount: cdb.count)
                        }
                    }
                }
            },
            writeData: writeData,
            immediateLength: immediateLength,
            unsolicitedEnd: unsolicitedEnd,
            targetMRDSL: targetMRDSL,
            computeHeaderDigest: true
        )
    }

    /// Zero-CDB-allocation overload accepting stack-inline `InlineCDB16`.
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
        cdb16: InlineCDB16,
        writeData: Data? = nil,
        immediateLength: Int = 0,
        unsolicitedEnd: Int = 0,
        targetMRDSL: Int = 8192
    ) -> Data {
        serializeSCSICommandCore(
            immediate: immediate,
            read: read,
            write: write,
            attribute: attribute,
            lun: lun,
            initiatorTaskTag: initiatorTaskTag,
            expectedDataTransferLength: expectedDataTransferLength,
            cmdSN: cmdSN,
            expStatSN: expStatSN,
            writeCDB: { dst in cdb16.copyBytes(to: dst) },
            writeData: writeData,
            immediateLength: immediateLength,
            unsolicitedEnd: unsolicitedEnd,
            targetMRDSL: targetMRDSL,
            computeHeaderDigest: true
        )
    }

    /// Phase 1 of lock-split write serialization: builds the entire wire buffer
    /// (including fused payload copy + DataDigest for ImmediateData and any
    /// unsolicited Data-Out tail) OUTSIDE `ISCSIConnection`'s hot lock, leaving
    /// only ITT/CmdSN/ExpStatSN (+ 48-byte HeaderDigest) to be stamped under
    /// lock in ~40 ns via `stampPreparedSCSICommand`.
    package func prepareSCSICommandWire(
        read: Bool,
        write: Bool,
        attribute: SCSICommandPDU.TaskAttribute,
        lun: UInt64,
        expectedDataTransferLength: UInt32,
        cdb: Data? = nil,
        cdb16: InlineCDB16? = nil,
        writeData: Data,
        immediateLength: Int,
        unsolicitedEnd: Int,
        targetMRDSL: Int
    ) -> Data {
        if let cdb {
            precondition(cdb.count <= 16, "CDBs longer than 16 bytes require AHS")
        }
        return serializeSCSICommandCore(
            immediate: false,
            read: read,
            write: write,
            attribute: attribute,
            lun: lun,
            initiatorTaskTag: 0,
            expectedDataTransferLength: expectedDataTransferLength,
            cmdSN: 0,
            expStatSN: 0,
            writeCDB: { dst in
                if let cdb16 {
                    cdb16.copyBytes(to: dst)
                } else if let cdb, !cdb.isEmpty {
                    cdb.withUnsafeBytes { cdbRaw in
                        if let src = cdbRaw.baseAddress {
                            dst.copyMemory(from: src, byteCount: cdb.count)
                        }
                    }
                }
            },
            writeData: writeData,
            immediateLength: immediateLength,
            unsolicitedEnd: unsolicitedEnd,
            targetMRDSL: targetMRDSL,
            computeHeaderDigest: false
        )
    }

    /// Phase 2 of lock-split write serialization: stamps `itt`, `cmdSN`,
    /// `expStatSN` (and optional 48-byte HeaderDigest on the command PDU and
    /// any unsolicited Data-Out PDUs) in-place inside a uniquely-owned wire
    /// buffer prepared by `prepareSCSICommandWire`.
    package func stampPreparedSCSICommand(
        _ wire: inout Data,
        initiatorTaskTag: UInt32,
        cmdSN: UInt32,
        expStatSN: UInt32,
        immediateLength: Int,
        unsolicitedEnd: Int,
        targetMRDSL: Int
    ) {
        let headerDigest = digests.headerDigest
        let chunkSize = max(1, targetMRDSL)
        wire.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            Self.writeBE32(initiatorTaskTag, to: base, at: 16)
            Self.writeBE32(cmdSN, to: base, at: 24)
            Self.writeBE32(expStatSN, to: base, at: 28)
            if headerDigest {
                let hdrCRC = CRC32C.checksum(UnsafeRawBufferPointer(start: base, count: 48))
                Self.writeLE32(hdrCRC, to: base, at: 48)
            }
            if unsolicitedEnd > immediateLength {
                var pduOffset = wireLength(dataLength: immediateLength)
                var dataOff = immediateLength
                while dataOff < unsolicitedEnd {
                    let end = min(dataOff + chunkSize, unsolicitedEnd)
                    let segLen = end - dataOff
                    let pduBase = base.advanced(by: pduOffset)
                    Self.writeBE32(initiatorTaskTag, to: pduBase, at: 16)
                    Self.writeBE32(expStatSN, to: pduBase, at: 28)
                    if headerDigest {
                        let hdrCRC = CRC32C.checksum(UnsafeRawBufferPointer(start: pduBase, count: 48))
                        Self.writeLE32(hdrCRC, to: pduBase, at: 48)
                    }
                    pduOffset += wireLength(dataLength: segLen)
                    dataOff = end
                }
            }
        }
    }

    @inline(__always)
    private func serializeSCSICommandCore(
        immediate: Bool,
        read: Bool,
        write: Bool,
        attribute: SCSICommandPDU.TaskAttribute,
        lun: UInt64,
        initiatorTaskTag: UInt32,
        expectedDataTransferLength: UInt32,
        cmdSN: UInt32,
        expStatSN: UInt32,
        writeCDB: (UnsafeMutableRawPointer) -> Void,
        writeData: Data?,
        immediateLength: Int,
        unsolicitedEnd: Int,
        targetMRDSL: Int,
        computeHeaderDigest: Bool
    ) -> Data {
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

        return Self.allocateWireBuffer(byteCount: totalWire) { base in
            memset(base, 0, 48)
            base.storeBytes(of: Opcode.scsiCommand.rawValue | (immediate ? 0x40 : 0), toByteOffset: 0, as: UInt8.self)
            let finalBit: UInt8 = hasUnsolicitedTail ? 0x00 : 0x80
            base.storeBytes(of: finalBit | (read ? 0x40 : 0) | (write ? 0x20 : 0) | attribute.rawValue, toByteOffset: 1, as: UInt8.self)
            base.storeBytes(of: UInt8((immediateLength >> 16) & 0xFF), toByteOffset: 5, as: UInt8.self)
            base.storeBytes(of: UInt8((immediateLength >> 8) & 0xFF), toByteOffset: 6, as: UInt8.self)
            base.storeBytes(of: UInt8(immediateLength & 0xFF), toByteOffset: 7, as: UInt8.self)
            Self.writeBE64(lun, to: base, at: 8)
            Self.writeBE32(initiatorTaskTag, to: base, at: 16)
            Self.writeBE32(expectedDataTransferLength, to: base, at: 20)
            Self.writeBE32(cmdSN, to: base, at: 24)
            Self.writeBE32(expStatSN, to: base, at: 28)
            writeCDB(base.advanced(by: 32))

            var written = 0
            if let writeData, immediateLength > 0 {
                writeData.withUnsafeBytes { dataRaw in
                    let seg = UnsafeRawBufferPointer(start: dataRaw.baseAddress, count: immediateLength)
                    written = finishFramedBHS(at: base, dataSegment: seg, computeHeaderDigest: computeHeaderDigest)
                }
            } else {
                written = finishFramedBHS(
                    at: base,
                    dataSegment: UnsafeRawBufferPointer(start: nil, count: 0),
                    computeHeaderDigest: computeHeaderDigest
                )
            }

            if let writeData, hasUnsolicitedTail {
                _ = writeDataOutSequence(
                    into: base.advanced(by: written),
                    itt: initiatorTaskTag,
                    lun: lun,
                    ttt: 0xFFFF_FFFF,
                    expStatSN: expStatSN,
                    data: writeData,
                    range: immediateLength ..< unsolicitedEnd,
                    bufferOffsetBase: UInt32(immediateLength),
                    maxSegmentLength: chunkSize,
                    startingDataSN: 0,
                    markFinalPDU: true,
                    computeHeaderDigest: computeHeaderDigest
                )
            }
        }
    }

    /// Serializes a `Data-Out` sequence (or sub-batch of an R2T burst) directly
    /// from `data[range]` into one contiguous `malloc`-backed wire `Data` with
    /// fused copy+CRC32C, eliminating per-chunk `Data` slice copies and
    /// `BHSBuilder` allocations.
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
        var pduCount: UInt32 = 0
        let out = Self.allocateWireBuffer(byteCount: totalWire) { base in
            pduCount = writeDataOutSequence(
                into: base,
                itt: itt,
                lun: lun,
                ttt: ttt,
                expStatSN: expStatSN,
                data: data,
                range: range,
                bufferOffsetBase: bufferOffsetBase,
                maxSegmentLength: chunkSize,
                startingDataSN: startingDataSN,
                markFinalPDU: markFinalPDU,
                computeHeaderDigest: true
            )
        }
        return (out, pduCount)
    }

    @discardableResult
    private func writeDataOutSequence(
        into dst: UnsafeMutableRawPointer,
        itt: UInt32,
        lun: UInt64,
        ttt: UInt32,
        expStatSN: UInt32,
        data: Data,
        range: Range<Int>,
        bufferOffsetBase: UInt32,
        maxSegmentLength: Int,
        startingDataSN: UInt32 = 0,
        markFinalPDU: Bool = true,
        computeHeaderDigest: Bool = true
    ) -> UInt32 {
        let length = range.count
        guard length > 0 else { return 0 }
        var emitted: UInt32 = 0
        data.withUnsafeBytes { dataRaw in
            guard let dataBase = dataRaw.baseAddress else { return }
            var cursor = dst
            var dataSN = startingDataSN
            var offset = 0
            while offset < length {
                let end = min(offset + maxSegmentLength, length)
                let segLen = end - offset
                let isFinal = markFinalPDU && (end == length)
                memset(cursor, 0, 48)
                cursor.storeBytes(of: Opcode.scsiDataOut.rawValue, toByteOffset: 0, as: UInt8.self)
                cursor.storeBytes(of: isFinal ? 0x80 : 0x00, toByteOffset: 1, as: UInt8.self)
                cursor.storeBytes(of: UInt8((segLen >> 16) & 0xFF), toByteOffset: 5, as: UInt8.self)
                cursor.storeBytes(of: UInt8((segLen >> 8) & 0xFF), toByteOffset: 6, as: UInt8.self)
                cursor.storeBytes(of: UInt8(segLen & 0xFF), toByteOffset: 7, as: UInt8.self)
                Self.writeBE64(lun, to: cursor, at: 8)
                Self.writeBE32(itt, to: cursor, at: 16)
                Self.writeBE32(ttt, to: cursor, at: 20)
                Self.writeBE32(expStatSN, to: cursor, at: 28)
                Self.writeBE32(dataSN, to: cursor, at: 36)
                Self.writeBE32(bufferOffsetBase &+ UInt32(offset), to: cursor, at: 40)

                let seg = UnsafeRawBufferPointer(
                    start: dataBase.advanced(by: range.lowerBound + offset),
                    count: segLen
                )
                let written = finishFramedBHS(at: cursor, dataSegment: seg, computeHeaderDigest: computeHeaderDigest)
                cursor = cursor.advanced(by: written)
                dataSN &+= 1
                emitted &+= 1
                offset = end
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
        try drainWithPreCopy(chunk, fuseSingleDataIn: false) { pdu, _ in
            try body(pdu)
        }
    }

    /// Connection-specialized zero-copy drain that additionally fuses DataDigest
    /// verification with payload copy into a single memory pass for single-PDU
    /// phase-collapsed `Data-In` responses (S=1, bufferOffset=0, dataLen >= 1024).
    /// On a digest mismatch, frees the pre-copied buffer and throws
    /// `PDUError.dataDigestMismatch` without invoking `body`.
    package mutating func drainForConnection(
        _ chunk: Data,
        _ body: (BorrowedPDU, Data?) throws -> Void
    ) throws {
        try drainWithPreCopy(chunk, fuseSingleDataIn: true, body)
    }

    @inline(__always)
    private mutating func drainWithPreCopy(
        _ chunk: Data,
        fuseSingleDataIn: Bool,
        _ body: (BorrowedPDU, Data?) throws -> Void
    ) throws {
        guard !chunk.isEmpty else { return }

        if buffered == 0 {
            let chunkCount = chunk.count
            var pos = 0
            try chunk.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                pos = try parseAllComplete(
                    base: base,
                    count: chunkCount,
                    start: 0,
                    fuseSingleDataIn: fuseSingleDataIn,
                    body
                )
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
            pos = try parseAllComplete(
                base: base,
                count: bufCount,
                start: pos,
                fuseSingleDataIn: fuseSingleDataIn,
                body
            )
        }
    }

    @inline(__always)
    private func parseAllComplete(
        base: UnsafeRawPointer,
        count: Int,
        start: Int,
        fuseSingleDataIn: Bool,
        _ body: (BorrowedPDU, Data?) throws -> Void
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
            var preCopied: Data? = nil
            if dataDigestLen > 0 {
                let dataSrc = pduBase.advanced(by: dataOff)
                let onWire = UInt32(littleEndian: pduBase.loadUnaligned(fromByteOffset: dataOff + paddedData, as: UInt32.self))
                // Fuse DataDigest verification + payload copy into a single memory
                // pass for phase-collapsed single-PDU Data-In reads (opcode 0x25,
                // F=1 & S=1, BufferOffset == 0, payload >= 1 KiB).
                let isFusableDataIn = fuseSingleDataIn
                    && dataLen >= 1024
                    && (pduBase.load(fromByteOffset: 0, as: UInt8.self) & 0x3F) == Opcode.scsiDataIn.rawValue
                    && (pduBase.load(fromByteOffset: 1, as: UInt8.self) & 0x81) == 0x81
                    && pduBase.loadUnaligned(fromByteOffset: 40, as: UInt32.self) == 0
                if isFusableDataIn, let dst = malloc(dataLen) {
                    var running = CRC32C.copyAndUpdate(CRC32C.initial, dst: dst, src: dataSrc, count: dataLen)
                    let padLen = paddedData - dataLen
                    if padLen > 0 {
                        running = CRC32C.update(
                            running,
                            UnsafeRawBufferPointer(start: dataSrc.advanced(by: dataLen), count: padLen)
                        )
                    }
                    let expected = CRC32C.finalize(running)
                    guard expected == onWire else {
                        free(dst)
                        throw PDUError.dataDigestMismatch
                    }
                    preCopied = Data(bytesNoCopy: dst, count: dataLen, deallocator: .free)
                } else {
                    let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: dataSrc, count: paddedData))
                    guard expected == onWire else { throw PDUError.dataDigestMismatch }
                }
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
            try body(borrowed, preCopied)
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
