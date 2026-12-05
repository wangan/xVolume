import Foundation
import XVolumeCore

/// Little-endian, slice-tolerant accessors over `Data`, the NVMe/TCP
/// counterpart of iSCSIKit's big-endian `beU16`/`setBE32` family (which this
/// module reuses for `u8`, `sub`, `setU8`, `setSub`). Every NVMe field is
/// little-endian, including the CRC32C digests on the wire. All offsets are
/// relative to `startIndex`, so these work uniformly on slices handed out by
/// the deframer.
extension Data {
    package func leU16(_ offset: Int) -> UInt16 {
        precondition(offset >= 0 && offset + 2 <= count, "leU16 offset out of bounds")
        return withUnsafeBytes { raw in
            UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    package func leU32(_ offset: Int) -> UInt32 {
        precondition(offset >= 0 && offset + 4 <= count, "leU32 offset out of bounds")
        return withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    package func leU64(_ offset: Int) -> UInt64 {
        precondition(offset >= 0 && offset + 8 <= count, "leU64 offset out of bounds")
        return withUnsafeBytes { raw in
            UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }

    package mutating func setLE16(_ v: UInt16, _ offset: Int) {
        precondition(offset >= 0 && offset + 2 <= count, "setLE16 offset out of bounds")
        var le = v.littleEndian
        withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            Swift.withUnsafeBytes(of: &le) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 2)
            }
        }
    }

    package mutating func setLE32(_ v: UInt32, _ offset: Int) {
        precondition(offset >= 0 && offset + 4 <= count, "setLE32 offset out of bounds")
        var le = v.littleEndian
        withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            Swift.withUnsafeBytes(of: &le) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
            }
        }
    }

    package mutating func setLE64(_ v: UInt64, _ offset: Int) {
        precondition(offset >= 0 && offset + 8 <= count, "setLE64 offset out of bounds")
        var le = v.littleEndian
        withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            Swift.withUnsafeBytes(of: &le) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 8)
            }
        }
    }
}
