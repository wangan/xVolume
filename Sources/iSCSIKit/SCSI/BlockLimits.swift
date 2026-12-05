import Foundation

/// SBC Block Limits VPD (0xB0): MAXIMUM TRANSFER LENGTH is a big-endian
/// count of logical blocks at bytes 8...11. Zero is not permission to expand
/// the compatibility command size when no usable limit was advertised.
public enum BlockTransferLimits {
    public static func maximumBytes(vpd: Data, blockSize: Int) -> Int? {
        let bytes = [UInt8](vpd.prefix(12))
        guard bytes.count == 12, bytes[0] & 0x1f == 0, bytes[1] == 0xb0,
              (Int(bytes[2]) << 8 | Int(bytes[3])) >= 8, blockSize > 0 else { return nil }
        let blocks = bytes[8...11].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard blocks > 0 else { return nil }
        let (total, overflow) = blocks.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !overflow, total <= UInt64(Int.max) else { return nil }
        return Int(total)
    }
}
