import Foundation
import XVolumeCore

/// Stack-allocated 16-byte CDB for hot-path block commands (`READ(16)`,
/// `WRITE(16)`, `SYNCHRONIZE CACHE(16)`), avoiding Foundation's >14-byte
/// `Data` heap allocation on every I/O while keeping exact wire bytes.
package struct InlineCDB16: Sendable {
    package var raw: (UInt64, UInt64)
    package let opcode: UInt8

    @inline(__always)
    package static func read16(lba: UInt64, blocks: UInt32, fua: Bool = false) -> InlineCDB16 {
        var storage: (UInt64, UInt64) = (0, 0)
        withUnsafeMutableBytes(of: &storage) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x88
            buf[1] = fua ? 0x08 : 0x00
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
        }
        return InlineCDB16(raw: storage, opcode: 0x88)
    }

    @inline(__always)
    package static func write16(lba: UInt64, blocks: UInt32, fua: Bool = false) -> InlineCDB16 {
        var storage: (UInt64, UInt64) = (0, 0)
        withUnsafeMutableBytes(of: &storage) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x8A
            buf[1] = fua ? 0x08 : 0x00
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
        }
        return InlineCDB16(raw: storage, opcode: 0x8A)
    }

    @inline(__always)
    package static func synchronizeCache16(lba: UInt64 = 0, blocks: UInt32 = 0) -> InlineCDB16 {
        var storage: (UInt64, UInt64) = (0, 0)
        withUnsafeMutableBytes(of: &storage) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x91
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
        }
        return InlineCDB16(raw: storage, opcode: 0x91)
    }

    @inline(__always)
    package func copyBytes(to dst: UnsafeMutableRawPointer) {
        var copy = raw
        withUnsafeBytes(of: &copy) { src in
            dst.copyMemory(from: src.baseAddress!, byteCount: 16)
        }
    }
}

/// One SCSI task as submitted to a session: CDB + data direction.
public struct SCSITask: Sendable {
    public enum Direction: Sendable, Equatable {
        case none
        case read(expectedLength: UInt32)
        case write(Data)
    }

    public var lun: UInt64
    public var cdb: Data
    public var direction: Direction
    public var attribute: SCSICommandPDU.TaskAttribute

    public init(
        lun: UInt64,
        cdb: Data,
        direction: Direction = .none,
        attribute: SCSICommandPDU.TaskAttribute = .simple
    ) {
        self.lun = lun
        self.cdb = cdb
        self.direction = direction
        self.attribute = attribute
    }

    /// The 64-bit LUN field for a LUN number (SAM-2): single-level peripheral
    /// addressing for 0–255, flat-space addressing above that.
    public static func lunField(_ lun: UInt64) -> UInt64 {
        precondition(lun <= 16383, "flat-space addressing carries 14 bits")
        return lun <= 255 ? lun << 48 : (0x4000 | lun) << 48
    }

    /// The SCSI operation code (CDB byte 0), or nil if the CDB is empty.
    public var opcode: UInt8? {
        cdb.first
    }

    /// Whether this task is a read-only / non-mutating command that is safe to
    /// automatically re-issue on a recovered session after a transport drop or
    /// command timeout.
    ///
    /// Mutating commands (WRITE, RMW write phase, SYNCHRONIZE CACHE / FLUSH,
    /// UNMAP, MODE SELECT, etc.) and any unknown opcodes return `false`
    /// (fail-closed) because once dispatched on a connection that drops or
    /// times out before status delivery, the initiator cannot know whether the
    /// target already committed the mutation.
    public var isSafeToRetryAfterDispatch: Bool {
        if case .write = direction {
            return false
        }
        guard let op = cdb.first else {
            return false
        }
        switch op {
        case 0x00: // TEST UNIT READY
            return direction == .none
        case 0x03, // REQUEST SENSE
             0x08, // READ(6)
             0x12, // INQUIRY (standard + EVPD)
             0x1A, // MODE SENSE(6)
             0x25, // READ CAPACITY(10)
             0x28, // READ(10)
             0x5A, // MODE SENSE(10)
             0x88, // READ(16)
             0xA0, // REPORT LUNS
             0xA8: // READ(12)
            return true
        case 0x9E: // SERVICE ACTION IN(16) — only READ CAPACITY(16) (service action 0x10)
            guard cdb.count >= 2 else { return false }
            return (cdb.u8(1) & 0x1F) == 0x10
        default:
            // Conservative fail-closed default: WRITE(6/10/12/16),
            // SYNCHRONIZE CACHE(10/16) (0x35/0x91), UNMAP (0x42), and any
            // unknown opcode are never auto-retried after dispatch.
            return false
        }
    }
}

/// Completion of a SCSI task.
public struct SCSITaskResult: Sendable, Equatable {
    /// SAM status byte: 0x00 GOOD, 0x02 CHECK CONDITION, 0x08 BUSY, 0x28 TASK
    /// SET FULL, ...
    public var status: UInt8
    /// Data-In payload (reads).
    public var data: Data
    /// Sense bytes when status is CHECK CONDITION.
    public var sense: Data?
    public var residualCount: UInt32
    public var residualIsOverflow: Bool

    public var isGood: Bool { status == 0x00 }

    public init(
        status: UInt8,
        data: Data = Data(),
        sense: Data? = nil,
        residualCount: UInt32 = 0,
        residualIsOverflow: Bool = false
    ) {
        self.status = status
        self.data = data
        self.sense = sense
        self.residualCount = residualCount
        self.residualIsOverflow = residualIsOverflow
    }
}

/// Sense data essentials, fixed (SPC-4 §4.5.3) or descriptor (§4.5.2) format.
public struct SenseData: Sendable, Equatable {
    public var key: UInt8
    public var asc: UInt8
    public var ascq: UInt8

    public init?(_ bytes: Data) {
        guard !bytes.isEmpty else { return nil }
        switch bytes.u8(0) & 0x7F {
        case 0x70, 0x71: // fixed format
            guard bytes.count >= 14 else { return nil }
            key = bytes.u8(2) & 0x0F
            asc = bytes.u8(12)
            ascq = bytes.u8(13)
        case 0x72, 0x73: // descriptor format: key/ASC/ASCQ in the header
            guard bytes.count >= 4 else { return nil }
            key = bytes.u8(1) & 0x0F
            asc = bytes.u8(2)
            ascq = bytes.u8(3)
        default:
            return nil
        }
    }

    public var description: String {
        String(format: "sense key 0x%02x asc 0x%02x ascq 0x%02x", key, asc, ascq)
    }
}

/// CDB builders for the commands the initiator issues itself. LBA/length
/// fields are big-endian per SBC/SPC.
public enum CDB {
    public static func testUnitReady() -> Data {
        Data(count: 6)
    }

    public static func inquiry(allocationLength: UInt16 = 255) -> Data {
        var cdb = Data(count: 6)
        cdb.setU8(0x12, 0)
        cdb.setBE16(allocationLength, 3)
        return cdb
    }

    /// INQUIRY with EVPD=1 for a Vital Product Data page (e.g. 0x00, 0x80, 0x83, 0xB0, 0xB2).
    public static func inquiryVPD(pageCode: UInt8, allocationLength: UInt16 = 255) -> Data {
        var cdb = Data(count: 6)
        cdb.setU8(0x12, 0)
        cdb.setU8(0x01, 1)
        cdb.setU8(pageCode, 2)
        cdb.setBE16(allocationLength, 3)
        return cdb
    }

    public static func readCapacity10() -> Data {
        var cdb = Data(count: 10)
        cdb.setU8(0x25, 0)
        return cdb
    }

    /// READ CAPACITY(16) — service action in of READ CAPACITY.
    public static func readCapacity16(allocationLength: UInt32 = 32) -> Data {
        var cdb = Data(count: 16)
        cdb.setU8(0x9E, 0)
        cdb.setU8(0x10, 1)
        cdb.setBE32(allocationLength, 10)
        return cdb
    }

    public static func read16(lba: UInt64, blocks: UInt32, fua: Bool = false) -> Data {
        var raw: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &raw) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x88
            buf[1] = fua ? 0x08 : 0x00
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
            return Data(bytes: base, count: 16)
        }
    }

    /// WRITE(16). `fua` (CDB byte 1 bit 3) forces the data to stable media
    /// before status — the only durability signal available when FSKit
    /// delivers no barriers (see `FlushPolicy`).
    public static func write16(lba: UInt64, blocks: UInt32, fua: Bool = false) -> Data {
        var raw: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &raw) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x8A
            buf[1] = fua ? 0x08 : 0x00
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
            return Data(bytes: base, count: 16)
        }
    }

    /// MODE SENSE(10) for one mode page. Page 0x08 is the caching page, whose
    /// WCE bit says whether the target's write cache is volatile — i.e. whether
    /// FUA / SYNCHRONIZE CACHE are doing anything.
    public static func modeSense10(pageCode: UInt8, allocationLength: UInt16 = 192) -> Data {
        var cdb = Data(count: 10)
        cdb.setU8(0x5A, 0)
        cdb.setU8(pageCode & 0x3F, 2)   // PC=0: current values
        cdb.setBE16(allocationLength, 7)
        return cdb
    }

    public static func synchronizeCache16(lba: UInt64 = 0, blocks: UInt32 = 0) -> Data {
        var raw: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &raw) { buf in
            let base = buf.baseAddress!
            buf[0] = 0x91
            var beLBA = lba.bigEndian
            withUnsafeBytes(of: &beLBA) { base.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            var beBlocks = blocks.bigEndian
            withUnsafeBytes(of: &beBlocks) { base.advanced(by: 10).copyMemory(from: $0.baseAddress!, byteCount: 4) }
            return Data(bytes: base, count: 16)
        }
    }

    public static func reportLuns(allocationLength: UInt32 = 1024) -> Data {
        var cdb = Data(count: 12)
        cdb.setU8(0xA0, 0)
        cdb.setBE32(allocationLength, 6)
        return cdb
    }

    /// UNMAP (0x42) CDB (SBC-3 §5.28).
    public static func unmap(
        anchor: Bool = false,
        groupNumber: UInt8 = 0,
        parameterListLength: UInt16
    ) -> Data {
        var cdb = Data(count: 10)
        cdb.setU8(0x42, 0)
        cdb.setU8(anchor ? 0x01 : 0x00, 1)
        cdb.setU8(groupNumber & 0x1F, 6)
        cdb.setBE16(parameterListLength, 7)
        return cdb
    }

    /// Maximum UNMAP block descriptors that fit inside a single 16-bit UNMAP
    /// parameter list length (`8 + 4095 * 16 = 65528 <= UInt16.max`).
    public static let maxUnmapDescriptorsPerCommand: Int = (Int(UInt16.max) - 8) / 16

    /// Builds the UNMAP parameter list (8-byte header + 16-byte block descriptors).
    public static func unmapParameterList(descriptors: [BlockUnmapDescriptor]) -> Data {
        precondition(
            descriptors.count <= maxUnmapDescriptorsPerCommand,
            "UNMAP descriptor count \(descriptors.count) exceeds 16-bit parameter list limit (\(maxUnmapDescriptorsPerCommand))"
        )
        let blockDataLength = UInt16(descriptors.count * 16)
        let unmapDataLength = UInt16(6 + Int(blockDataLength))
        var out = Data(count: 8 + Int(blockDataLength))
        out.setBE16(unmapDataLength, 0)
        out.setBE16(blockDataLength, 2)
        for (idx, desc) in descriptors.enumerated() {
            let base = 8 + idx * 16
            out.setBE64(desc.lba, base)
            out.setBE32(desc.blockCount, base + 8)
        }
        return out
    }
}
