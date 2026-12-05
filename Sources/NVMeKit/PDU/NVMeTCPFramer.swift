import Foundation
import XVolumeCore

/// Serializes a PDU to wire bytes: CH + PSH [+ HDGST] + data [+ DDGST].
///
/// HPDA and CPDA are 0's based in dwords, so 0 means 4-byte alignment. We
/// send HPDA = 0 and require CPDA = 0 at ICResp; every fixed header length
/// (24, 72) plus an optional 4-byte HDGST already sits on a dword boundary,
/// so PDO is exactly HLEN + HDGST and no padding is ever emitted.
public struct NVMeTCPSerializer: Sendable {
    public var digests: NVMeTCPDigests

    public init(digests: NVMeTCPDigests = NVMeTCPDigests()) {
        self.digests = digests
    }

    public func serialize(_ raw: RawNVMeTCPPDU) -> Data {
        let hlen = raw.hlen
        if Self.isTerminationRequest(raw.type) {
            // §3.6.2.4/5: FLAGS and PDO reserved, never a digest, the
            // offending header at byte 24, PLEN at most 152.
            let dataLen = min(raw.data.count, NVMeTCPDeframer.maxTermReqDataBytes)
            let plen = hlen + dataLen
            return Self.allocateWireBuffer(byteCount: plen) { base in
                Self.writeCommonHeader(into: base, type: raw.type, flags: [], hlen: UInt8(hlen),
                                       pdo: 0, plen: UInt32(plen))
                Self.copyBytes(raw.psh, to: base.advanced(by: NVMeTCPHeader.size), count: raw.psh.count)
                if dataLen > 0 {
                    Self.copyBytes(raw.data, to: base.advanced(by: hlen), count: dataLen)
                }
            }
        }
        let hdgst = digests.header ? 4 : 0
        let dataLen = raw.data.count
        let hasData = dataLen > 0
        let ddgst = (digests.data && hasData) ? 4 : 0
        var flags = raw.flags.subtracting([.headerDigest, .dataDigest])
        if hdgst > 0 { flags.insert(.headerDigest) }
        if ddgst > 0 { flags.insert(.dataDigest) }
        let pdo = hasData ? hlen + hdgst : 0
        let plen = hlen + hdgst + dataLen + ddgst

        return Self.allocateWireBuffer(byteCount: plen) { base in
            Self.writeCommonHeader(into: base, type: raw.type, flags: flags, hlen: UInt8(hlen),
                                   pdo: UInt8(pdo), plen: UInt32(plen))
            Self.copyBytes(raw.psh, to: base.advanced(by: NVMeTCPHeader.size), count: raw.psh.count)
            // HDGST covers CH + PSH only.
            if hdgst > 0 {
                let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base, count: hlen))
                Self.writeLE32(crc, to: base, at: hlen)
            }
            if hasData {
                Self.copyBytes(raw.data, to: base.advanced(by: pdo), count: dataLen)
                // DDGST covers the DATA field only — never the header, never padding.
                if ddgst > 0 {
                    let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: pdo), count: dataLen))
                    Self.writeLE32(crc, to: base, at: pdo + dataLen)
                }
            }
        }
    }

    /// Hot-path single-allocation CapsuleCmd serializer: writes CH + SQE +
    /// optional HDGST + optional in-capsule data + optional DDGST directly
    /// without intermediate `NVMeTCPHeader`, `CapsuleCmdPDU`, `RawNVMeTCPPDU`,
    /// or `CRC32C.wireDigest` heap allocations.
    package func serializeCapsuleCmd(sqe: Data, inCapsuleData: Data?) -> Data {
        precondition(sqe.count == CapsuleCmdPDU.sqeSize, "an SQE is exactly 64 bytes")
        let hlen = NVMeTCPHeader.size + CapsuleCmdPDU.sqeSize
        let dataLen = inCapsuleData?.count ?? 0
        let hasData = dataLen > 0
        let hdgst = digests.header ? 4 : 0
        let ddgst = (digests.data && hasData) ? 4 : 0
        var flags: NVMeTCPFlags = []
        if hdgst > 0 { flags.insert(.headerDigest) }
        if ddgst > 0 { flags.insert(.dataDigest) }
        let pdo = hasData ? hlen + hdgst : 0
        let plen = hlen + hdgst + dataLen + ddgst

        return Self.allocateWireBuffer(byteCount: plen) { base in
            Self.writeCommonHeader(into: base, type: NVMeTCPPDUType.capsuleCmd.rawValue,
                                   flags: flags, hlen: UInt8(hlen), pdo: UInt8(pdo), plen: UInt32(plen))
            Self.copyBytes(sqe, to: base.advanced(by: NVMeTCPHeader.size), count: CapsuleCmdPDU.sqeSize)
            if hdgst > 0 {
                let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base, count: hlen))
                Self.writeLE32(crc, to: base, at: hlen)
            }
            if hasData, let inCapsuleData {
                Self.copyBytes(inCapsuleData, to: base.advanced(by: pdo), count: dataLen)
                if ddgst > 0 {
                    let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: pdo), count: dataLen))
                    Self.writeLE32(crc, to: base, at: pdo + dataLen)
                }
            }
        }
    }

    /// Hot-path single-allocation H2CData serializer that slices directly out
    /// of `data` at `byteRange` (relative to `0 ..< data.count`) with zero
    /// intermediate slice or PSH allocations.
    package func serializeH2CData(
        cccid: UInt16,
        ttag: UInt16,
        dataOffset: UInt32,
        data: Data,
        byteRange: Range<Int>,
        last: Bool
    ) -> Data {
        precondition(byteRange.lowerBound >= 0 && byteRange.upperBound <= data.count,
                     "H2CData byteRange out of bounds")
        let hlen = NVMeTCPHeader.size + H2CDataPDU.pshSize
        let dataLen = byteRange.count
        let hasData = dataLen > 0
        let hdgst = digests.header ? 4 : 0
        let ddgst = (digests.data && hasData) ? 4 : 0
        var flags: NVMeTCPFlags = last ? [.lastPDU] : []
        if hdgst > 0 { flags.insert(.headerDigest) }
        if ddgst > 0 { flags.insert(.dataDigest) }
        let pdo = hasData ? hlen + hdgst : 0
        let plen = hlen + hdgst + dataLen + ddgst

        return Self.allocateWireBuffer(byteCount: plen) { base in
            Self.writeCommonHeader(into: base, type: NVMeTCPPDUType.h2cData.rawValue,
                                   flags: flags, hlen: UInt8(hlen), pdo: UInt8(pdo), plen: UInt32(plen))
            Self.writeLE16(cccid, to: base, at: 8)
            Self.writeLE16(ttag, to: base, at: 10)
            Self.writeLE32(dataOffset, to: base, at: 12)
            Self.writeLE32(UInt32(dataLen), to: base, at: 16)
            Self.writeLE32(0, to: base, at: 20)
            if hdgst > 0 {
                let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base, count: hlen))
                Self.writeLE32(crc, to: base, at: hlen)
            }
            if hasData {
                data.withUnsafeBytes { src in
                    guard let srcBase = src.baseAddress else { return }
                    base.advanced(by: pdo).copyMemory(
                        from: srcBase.advanced(by: byteRange.lowerBound),
                        byteCount: dataLen
                    )
                }
                if ddgst > 0 {
                    let crc = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: pdo), count: dataLen))
                    Self.writeLE32(crc, to: base, at: pdo + dataLen)
                }
            }
        }
    }

    @inline(__always)
    private static func writeCommonHeader(
        into base: UnsafeMutableRawPointer,
        type: UInt8,
        flags: NVMeTCPFlags,
        hlen: UInt8,
        pdo: UInt8,
        plen: UInt32
    ) {
        base.storeBytes(of: type, toByteOffset: 0, as: UInt8.self)
        base.storeBytes(of: flags.rawValue, toByteOffset: 1, as: UInt8.self)
        base.storeBytes(of: hlen, toByteOffset: 2, as: UInt8.self)
        base.storeBytes(of: pdo, toByteOffset: 3, as: UInt8.self)
        Self.writeLE32(plen, to: base, at: 4)
    }

    @inline(__always)
    private static func writeLE16(_ value: UInt16, to base: UnsafeMutableRawPointer, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 2)
        }
    }

    @inline(__always)
    private static func writeLE32(_ value: UInt32, to base: UnsafeMutableRawPointer, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
        }
    }

    @inline(__always)
    private static func copyBytes(_ srcData: Data, to dst: UnsafeMutableRawPointer, count: Int) {
        guard count > 0 else { return }
        srcData.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress else { return }
            dst.copyMemory(from: srcBase, byteCount: count)
        }
    }

    @inline(__always)
    private static func allocateWireBuffer(byteCount: Int, _ fill: (UnsafeMutableRawPointer) -> Void) -> Data {
        guard byteCount > 0 else { return Data() }
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
        fill(ptr)
        return Data(bytesNoCopy: ptr, count: byteCount, deallocator: .custom { p, _ in
            p.deallocate()
        })
    }
}

extension NVMeTCPSerializer {
    static func isTerminationRequest(_ type: UInt8) -> Bool {
        type == NVMeTCPPDUType.h2cTermReq.rawValue || type == NVMeTCPPDUType.c2hTermReq.rawValue
    }
}

/// Decoded hot-path packet returned by `NVMeTCPDeframer.nextPacket()` without
/// heap-allocating a 16-byte `psh` `Data` buffer for `CapsuleResp`, `C2HData`,
/// or `R2T`.
package enum DecodedNVMePacket: Sendable {
    case capsuleResp(CQE)
    case c2hData(cccid: UInt16, dataOffset: UInt32, data: Data, last: Bool, success: Bool, dataDigestFailed: Bool)
    case r2t(NVMeR2TPDU)
    case raw(RawNVMeTCPPDU)
}

/// Incremental deframer: feed arbitrary byte chunks, pull complete PDUs.
/// Verifies digests, enforces a PLEN ceiling before buffering a byte of the
/// payload, and locates data by PDO (which absorbs the header digest and any
/// controller-side alignment padding) rather than by HLEN.
///
/// A header digest error throws: the header, PLEN included, cannot be
/// trusted, so the stream is lost (NVMe/TCP 1.1 §3.5). A data digest error
/// does not: the PDU is delivered with `dataDigestFailed` set, and the
/// command it belongs to fails while the connection carries on.
///
/// Same buffer discipline as iSCSIKit's `PDUDeframer`: a bounded reusable
/// backing store compacted in place via `memmove` (or `removeAll(keepingCapacity:)`)
/// up to `maxRetainedBufferCapacity`, releasing oversized buffers immediately.
public struct NVMeTCPDeframer: Sendable {
    public var digests: NVMeTCPDigests
    /// Upper bound accepted for PLEN. Bounds memory per PDU against a hostile
    /// or broken peer; sized by the caller from MAXH2CDATA / the transfer cap.
    public var maxPDUBytes: Int

    private var buffer = Data()
    private var consumed = 0
    /// Compact once the dead prefix exceeds this, or half the buffer.
    private static let compactThreshold = 512 * 1024
    /// Maximum buffer size retained across drained PDUs (fits a 1 MiB C2HData
    /// PDU + headers/digests without reallocating, while dropping oversized
    /// buffers so a giant PDU never pins multi-megabyte RSS).
    private static let maxRetainedBufferCapacity = (1 << 20) + 4096
    /// A termination request is a 24-byte header plus at most 128 bytes of
    /// the offending PDU header (§3.5).
    static let termReqHeaderBytes = 24
    static let maxTermReqDataBytes = 128

    public init(digests: NVMeTCPDigests = NVMeTCPDigests(), maxPDUBytes: Int = 1 << 20) {
        self.digests = digests
        self.maxPDUBytes = maxPDUBytes
    }

    public mutating func append(_ bytes: Data) {
        compactIfNeeded()
        buffer.append(bytes)
    }

    /// Bytes buffered but not yet consumed as a complete PDU.
    public var buffered: Int { buffer.count - consumed }

    /// The header (CH + PSH, at most 128 bytes) of the PDU most recently
    /// returned or being parsed when `next()` threw: what an H2CTermReq
    /// carries as its data (§3.5).
    public private(set) var lastHeader = Data()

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

    private mutating func recordLastHeader(hlen: Int, avail: Int) {
        let copyLen = min(max(hlen, NVMeTCPHeader.size), avail, Self.maxTermReqDataBytes)
        lastHeader.removeAll(keepingCapacity: true)
        guard copyLen > 0 else { return }
        buffer.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            lastHeader.append(
                base.advanced(by: consumed).assumingMemoryBound(to: UInt8.self),
                count: copyLen
            )
        }
    }

    private struct FrameLayout {
        let type: UInt8
        let flags: NVMeTCPFlags
        let hlen: Int
        let pdo: Int
        let plen: Int
        let dataStart: Int
        let dataLen: Int
        let dataDigestFailed: Bool
        let isTermReq: Bool
    }

    /// Validates header lengths, digest flags, and header/data digests for the
    /// next frame in `buffer` at `consumed`. Returns `nil` when more bytes are
    /// needed. Updates `lastHeader` only on error or complete frame.
    private mutating func parseCompleteFrame() throws -> FrameLayout? {
        let avail = buffer.count - consumed
        guard avail >= NVMeTCPHeader.size else { return nil }

        let (type, flagsRaw, hlen, pdo, plen): (UInt8, UInt8, Int, Int, Int) = buffer.withUnsafeBytes { ptr in
            let type = ptr[consumed]
            let flagsRaw = ptr[consumed + 1]
            let hlen = Int(ptr[consumed + 2])
            let pdo = Int(ptr[consumed + 3])
            let plen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: consumed + 4, as: UInt32.self)))
            return (type, flagsRaw, hlen, pdo, plen)
        }
        let flags = NVMeTCPFlags(rawValue: flagsRaw)

        guard plen <= maxPDUBytes else {
            recordLastHeader(hlen: hlen, avail: avail)
            throw NVMeTCPError.pduTooLarge(length: plen, limit: maxPDUBytes)
        }
        guard hlen >= NVMeTCPHeader.size else {
            recordLastHeader(hlen: hlen, avail: avail)
            throw NVMeTCPError.malformed("HLEN \(hlen) is shorter than the common header")
        }
        if NVMeTCPSerializer.isTerminationRequest(type) {
            // Exempt from digests whatever was negotiated; FLAGS and PDO are
            // reserved, so the data is found at byte 24, not by PDO. Outside
            // 24...152 the spec says ignore it and terminate — which a throw
            // does.
            guard hlen == Self.termReqHeaderBytes,
                  plen >= Self.termReqHeaderBytes,
                  plen <= Self.termReqHeaderBytes + Self.maxTermReqDataBytes
            else {
                recordLastHeader(hlen: hlen, avail: avail)
                throw NVMeTCPError.malformed("termination request with HLEN \(hlen) / PLEN \(plen)")
            }
            guard avail >= plen else { return nil }
            recordLastHeader(hlen: hlen, avail: avail)
            return FrameLayout(
                type: type,
                flags: [],
                hlen: hlen,
                pdo: hlen,
                plen: plen,
                dataStart: consumed + hlen,
                dataLen: plen - hlen,
                dataDigestFailed: false,
                isTermReq: true
            )
        }

        // The digest bits must agree with what was negotiated; the Linux host
        // treats a disagreement as a protocol error, and so do we.
        guard flags.contains(.headerDigest) == digests.header else {
            recordLastHeader(hlen: hlen, avail: avail)
            throw NVMeTCPError.malformed("HDGSTF does not match the negotiated header digest")
        }
        let hdgst = digests.header ? 4 : 0
        guard plen >= hlen + hdgst else {
            recordLastHeader(hlen: hlen, avail: avail)
            throw NVMeTCPError.malformed("PLEN \(plen) is shorter than the header (\(hlen + hdgst))")
        }

        let dataLen: Int
        let ddgst: Int
        if pdo == 0 {
            guard plen == hlen + hdgst else {
                recordLastHeader(hlen: hlen, avail: avail)
                throw NVMeTCPError.malformed("PDO 0 but PLEN \(plen) exceeds the header (\(hlen + hdgst))")
            }
            guard !flags.contains(.dataDigest) else {
                recordLastHeader(hlen: hlen, avail: avail)
                throw NVMeTCPError.malformed("DDGSTF set on a PDU with no data")
            }
            dataLen = 0
            ddgst = 0
        } else {
            guard flags.contains(.dataDigest) == digests.data else {
                recordLastHeader(hlen: hlen, avail: avail)
                throw NVMeTCPError.malformed("DDGSTF does not match the negotiated data digest")
            }
            ddgst = digests.data ? 4 : 0
            guard pdo >= hlen + hdgst, pdo + ddgst <= plen else {
                recordLastHeader(hlen: hlen, avail: avail)
                throw NVMeTCPError.malformed("PDO \(pdo) is inconsistent with HLEN \(hlen) / PLEN \(plen)")
            }
            dataLen = plen - pdo - ddgst
        }

        guard avail >= plen else { return nil }

        let dataStart = consumed + pdo
        var headerDigestOK = true
        var dataDigestFailed = false
        if hdgst > 0 || ddgst > 0 {
            buffer.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                if hdgst > 0 {
                    let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: consumed), count: hlen))
                    let onWire = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: consumed + hlen, as: UInt32.self))
                    if expected != onWire {
                        headerDigestOK = false
                        return
                    }
                }
                if ddgst > 0 {
                    let expected = CRC32C.checksum(UnsafeRawBufferPointer(start: base.advanced(by: dataStart), count: dataLen))
                    let onWire = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: dataStart + dataLen, as: UInt32.self))
                    dataDigestFailed = (expected != onWire)
                }
            }
        }
        recordLastHeader(hlen: hlen, avail: avail)
        guard headerDigestOK else {
            throw NVMeTCPError.headerDigestMismatch
        }
        return FrameLayout(
            type: type,
            flags: flags,
            hlen: hlen,
            pdo: pdo,
            plen: plen,
            dataStart: dataStart,
            dataLen: dataLen,
            dataDigestFailed: dataDigestFailed,
            isTermReq: false
        )
    }

    /// Returns the next complete PDU, or nil if more bytes are needed. On a
    /// thrown error the deframer is poisoned: any framing or digest error
    /// tears the connection down, so no resync is attempted.
    public mutating func next() throws -> RawNVMeTCPPDU? {
        guard let frame = try parseCompleteFrame() else { return nil }
        let pshLen = frame.hlen - NVMeTCPHeader.size
        // Copy fields directly from raw buffer memory so returned `Data` values
        // never retain `buffer`'s backing storage, keeping `buffer` uniquely
        // referenced for zero-allocation compaction.
        var raw: RawNVMeTCPPDU = buffer.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else {
                return RawNVMeTCPPDU(rawType: frame.type, flags: frame.flags, psh: Data(), data: Data())
            }
            let psh = pshLen > 0
                ? Data(bytes: base.advanced(by: consumed + NVMeTCPHeader.size), count: pshLen)
                : Data()
            let data = frame.dataLen > 0
                ? Data(bytes: base.advanced(by: frame.dataStart), count: frame.dataLen)
                : Data()
            return RawNVMeTCPPDU(rawType: frame.type, flags: frame.flags, psh: psh, data: data)
        }
        raw.dataDigestFailed = frame.dataDigestFailed
        consumed += frame.plen
        reclaimIfDrained()
        return raw
    }

    /// Hot-path decoder used by `NVMeQueue.runReadLoop()`: decodes `CapsuleResp`,
    /// `C2HData`, and `R2T` PSH fields directly from `buffer` without allocating
    /// a 16-byte heap `Data` for `psh`.
    package mutating func nextPacket() throws -> DecodedNVMePacket? {
        guard let frame = try parseCompleteFrame() else { return nil }
        let pshOffset = consumed + NVMeTCPHeader.size
        let pshLen = frame.hlen - NVMeTCPHeader.size

        if !frame.isTermReq {
            switch frame.type {
            case NVMeTCPPDUType.capsuleResp.rawValue:
                guard pshLen == CapsuleRespPDU.cqeSize else {
                    throw NVMeTCPError.malformed("\(NVMeTCPPDUType.capsuleResp) PSH must be \(CapsuleRespPDU.cqeSize) bytes, got \(pshLen)")
                }
                guard frame.dataLen == 0 else {
                    throw NVMeTCPError.malformed("CapsuleResp carries \(frame.dataLen) bytes of data")
                }
                let cqe: CQE = buffer.withUnsafeBytes { ptr in
                    var c = CQE(
                        dw0: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset, as: UInt32.self)),
                        dw1: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 4, as: UInt32.self)),
                        sqHead: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 8, as: UInt16.self)),
                        sqID: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 10, as: UInt16.self)),
                        commandID: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 12, as: UInt16.self))
                    )
                    c.statusField = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 14, as: UInt16.self))
                    return c
                }
                consumed += frame.plen
                reclaimIfDrained()
                return .capsuleResp(cqe)

            case NVMeTCPPDUType.c2hData.rawValue:
                guard pshLen == C2HDataPDU.pshSize else {
                    throw NVMeTCPError.malformed("\(NVMeTCPPDUType.c2hData) PSH must be \(C2HDataPDU.pshSize) bytes, got \(pshLen)")
                }
                let (cccid, dataOffset, dataLength, payload): (UInt16, UInt32, UInt32, Data) = buffer.withUnsafeBytes { ptr in
                    let cccid = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset, as: UInt16.self))
                    let dataOffset = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 4, as: UInt32.self))
                    let dataLength = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 8, as: UInt32.self))
                    let payload: Data
                    if dataLength == UInt32(frame.dataLen), frame.dataLen > 0, let base = ptr.baseAddress {
                        payload = Data(bytes: base.advanced(by: frame.dataStart), count: frame.dataLen)
                    } else {
                        payload = Data()
                    }
                    return (cccid, dataOffset, dataLength, payload)
                }
                guard dataLength == UInt32(frame.dataLen) else {
                    throw NVMeTCPError.malformed("C2HData DATAL \(dataLength) but \(frame.dataLen) bytes of data")
                }
                consumed += frame.plen
                reclaimIfDrained()
                return .c2hData(
                    cccid: cccid,
                    dataOffset: dataOffset,
                    data: payload,
                    last: frame.flags.contains(.lastPDU),
                    success: frame.flags.contains(.success),
                    dataDigestFailed: frame.dataDigestFailed
                )

            case NVMeTCPPDUType.r2t.rawValue:
                guard pshLen == NVMeR2TPDU.pshSize else {
                    throw NVMeTCPError.malformed("\(NVMeTCPPDUType.r2t) PSH must be \(NVMeR2TPDU.pshSize) bytes, got \(pshLen)")
                }
                guard frame.dataLen == 0 else {
                    throw NVMeTCPError.malformed("R2T carries \(frame.dataLen) bytes of data")
                }
                let r2t: NVMeR2TPDU = buffer.withUnsafeBytes { ptr in
                    NVMeR2TPDU(
                        cccid: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset, as: UInt16.self)),
                        ttag: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 2, as: UInt16.self)),
                        offset: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 4, as: UInt32.self)),
                        length: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: pshOffset + 8, as: UInt32.self))
                    )
                }
                consumed += frame.plen
                reclaimIfDrained()
                return .r2t(r2t)

            default:
                break
            }
        }

        var raw: RawNVMeTCPPDU = buffer.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else {
                return RawNVMeTCPPDU(rawType: frame.type, flags: frame.flags, psh: Data(), data: Data())
            }
            let psh = pshLen > 0
                ? Data(bytes: base.advanced(by: pshOffset), count: pshLen)
                : Data()
            let data = frame.dataLen > 0
                ? Data(bytes: base.advanced(by: frame.dataStart), count: frame.dataLen)
                : Data()
            return RawNVMeTCPPDU(rawType: frame.type, flags: frame.flags, psh: psh, data: data)
        }
        raw.dataDigestFailed = frame.dataDigestFailed
        consumed += frame.plen
        reclaimIfDrained()
        return .raw(raw)
    }
}
