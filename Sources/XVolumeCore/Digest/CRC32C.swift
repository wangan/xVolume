import CCRC32C
import Foundation

/// CRC-32C (Castagnoli) as used by iSCSI header/data digests (RFC 7143 §13.1).
///
/// Standard reflected CRC: polynomial 0x1EDC6F41 (reversed 0x82F63B78),
/// init 0xFFFFFFFF, final XOR 0xFFFFFFFF. The 32-bit result goes on the wire
/// little-endian (the RFC's "32 bytes of zeros → aa 36 91 8a" is the value
/// 0x8a9136aa). In the throughput path; `xvolume_crc32c` uses the CPU's CRC32C
/// instruction where available.
public enum CRC32C {
    /// Starting value for a chained digest; see `update` / `finalize`.
    public static let initial: UInt32 = 0xFFFF_FFFF

    /// Fast path: contiguous bytes go straight to the accelerated routine.
    @inlinable
    public static func checksum(_ bytes: Data) -> UInt32 {
        bytes.withUnsafeBytes { raw in
            checksum(raw)
        }
    }

    @inlinable
    public static func checksum(_ raw: UnsafeRawBufferPointer) -> UInt32 {
        guard let base = raw.baseAddress, !raw.isEmpty else { return 0 }
        return xvolume_crc32c(0xFFFF_FFFF, base, raw.count) ^ 0xFFFF_FFFF
    }

    @inlinable
    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBytes { checksum($0) }
    }

    /// General case: non-contiguous input is copied once — the accelerated
    /// routine needs a buffer.
    @inlinable
    public static func checksum(_ bytes: some Sequence<UInt8>) -> UInt32 {
        if let contiguous = bytes as? [UInt8] { return checksum(contiguous) }
        if let data = bytes as? Data { return checksum(data) }
        return checksum(Array(bytes))
    }

    /// Continues a running digest across several buffers without joining them.
    /// `crc` starts at 0xFFFFFFFF; call `finalize` on the result.
    @inlinable
    public static func update(_ crc: UInt32, _ raw: UnsafeRawBufferPointer) -> UInt32 {
        guard let base = raw.baseAddress, !raw.isEmpty else { return crc }
        return xvolume_crc32c(crc, base, raw.count)
    }

    /// Fused copy + running CRC-32C over `count` non-overlapping bytes from
    /// `src` to `dst` in a single memory pass.
    @inlinable
    public static func copyAndUpdate(
        _ crc: UInt32,
        dst: UnsafeMutableRawPointer,
        src: UnsafeRawPointer,
        count: Int
    ) -> UInt32 {
        guard count > 0 else { return crc }
        return xvolume_memcpy_crc32c(crc, dst, src, count)
    }

    /// Fused copy + finalized CRC-32C over `count` non-overlapping bytes from
    /// `src` to `dst` in a single memory pass.
    @inlinable
    public static func copyAndChecksum(
        dst: UnsafeMutableRawPointer,
        src: UnsafeRawPointer,
        count: Int
    ) -> UInt32 {
        guard count > 0 else { return 0 }
        return xvolume_memcpy_crc32c(0xFFFF_FFFF, dst, src, count) ^ 0xFFFF_FFFF
    }

    @inlinable
    public static func finalize(_ crc: UInt32) -> UInt32 { crc ^ 0xFFFF_FFFF }

    /// The 4 digest bytes as they appear on the wire (little-endian value).
    @inlinable
    public static func wireDigest(_ bytes: some Sequence<UInt8>) -> Data {
        wireBytes(checksum(bytes))
    }

    @inlinable
    public static func wireDigest(_ bytes: Data) -> Data {
        wireBytes(checksum(bytes))
    }

    @inlinable
    public static func wireBytes(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    /// Appends the 4 little-endian digest bytes directly into `data` without
    /// allocating an intermediate `Data` or `[UInt8]` buffer.
    @inlinable
    public static func appendWireBytes(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
