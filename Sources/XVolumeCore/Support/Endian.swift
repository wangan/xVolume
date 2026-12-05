import Foundation

/// Big-endian, slice-tolerant, unaligned-safe accessors over `Data`. All offsets
/// are relative to `startIndex`, so these work uniformly on slices returned by
/// the framer. Uses `loadUnaligned` and `copyMemory` so multi-byte reads/writes
/// perform a single CoW/bounds check with zero misaligned-pointer UB.
extension Data {

    @inlinable
    package func u8(_ offset: Int) -> UInt8 {
        self[startIndex + offset]
    }

    @inlinable
    package func beU16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { raw in
            precondition(offset >= 0 && offset + 2 <= raw.count)
            return UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    /// 24-bit big-endian field (used by DataSegmentLength).
    @inlinable
    package func beU24(_ offset: Int) -> UInt32 {
        withUnsafeBytes { raw in
            precondition(offset >= 0 && offset + 3 <= raw.count)
            return (UInt32(raw[offset]) << 16) | (UInt32(raw[offset + 1]) << 8) | UInt32(raw[offset + 2])
        }
    }

    @inlinable
    package func beU32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { raw in
            precondition(offset >= 0 && offset + 4 <= raw.count)
            return UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    @inlinable
    package func beU64(_ offset: Int) -> UInt64 {
        withUnsafeBytes { raw in
            precondition(offset >= 0 && offset + 8 <= raw.count)
            return UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }

    @inlinable
    package func sub(_ offset: Int, _ count: Int) -> Data {
        self[startIndex + offset ..< startIndex + offset + count]
    }

    @inlinable
    package mutating func setU8(_ v: UInt8, _ offset: Int) {
        self[startIndex + offset] = v
    }

    @inlinable
    package mutating func setBE16(_ v: UInt16, _ offset: Int) {
        var be = v.bigEndian
        withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            precondition(offset >= 0 && offset + 2 <= dst.count)
            guard let base = dst.baseAddress else { return }
            Swift.withUnsafeBytes(of: &be) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 2)
            }
        }
    }

    @inlinable
    package mutating func setBE24(_ v: UInt32, _ offset: Int) {
        precondition(v <= 0xFF_FFFF)
        withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            precondition(offset >= 0 && offset + 3 <= dst.count)
            dst[offset] = UInt8((v >> 16) & 0xFF)
            dst[offset + 1] = UInt8((v >> 8) & 0xFF)
            dst[offset + 2] = UInt8(v & 0xFF)
        }
    }

    @inlinable
    package mutating func setBE32(_ v: UInt32, _ offset: Int) {
        var be = v.bigEndian
        withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            precondition(offset >= 0 && offset + 4 <= dst.count)
            guard let base = dst.baseAddress else { return }
            Swift.withUnsafeBytes(of: &be) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
            }
        }
    }

    @inlinable
    package mutating func setBE64(_ v: UInt64, _ offset: Int) {
        var be = v.bigEndian
        withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            precondition(offset >= 0 && offset + 8 <= dst.count)
            guard let base = dst.baseAddress else { return }
            Swift.withUnsafeBytes(of: &be) { src in
                base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 8)
            }
        }
    }

    @inlinable
    package mutating func setSub(_ bytes: Data, _ offset: Int) {
        let len = bytes.count
        guard len > 0 else { return }
        withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            precondition(offset >= 0 && offset + len <= dst.count)
            guard let dstBase = dst.baseAddress else { return }
            bytes.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                guard let srcBase = src.baseAddress else { return }
                dstBase.advanced(by: offset).copyMemory(from: srcBase, byteCount: len)
            }
        }
    }
}

/// Round `n` up to the next multiple of 4 (iSCSI PDU segments are 4-byte padded).
@inlinable
package func padded4(_ n: Int) -> Int {
    (n + 3) & ~3
}
