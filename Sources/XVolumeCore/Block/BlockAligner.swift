import Foundation

/// Translates arbitrary byte ranges into the block-aligned requests
/// `ISCSIBlockDevice` demands; lives here so the arithmetic is testable
/// without a mounted volume. The failure it prevents is subtle: unaligned
/// access still appears to work through the page cache and only breaks for
/// direct finer-grained readers — which is how DiskImages reads a raw image.
public struct BlockAligner: Sendable {
    public let blockSize: UInt64
    public let capacity: UInt64
    @usableFromInline internal let isPowerOfTwo: Bool
    @usableFromInline internal let powerOfTwoMask: UInt64

    @inlinable
    public init(blockSize: UInt64, capacity: UInt64) {
        precondition(blockSize > 0, "block size must be positive")
        self.blockSize = blockSize
        self.capacity = capacity
        let pow2 = blockSize.nonzeroBitCount == 1
        self.isPowerOfTwo = pow2
        self.powerOfTwoMask = pow2 ? (blockSize &- 1) : 0
    }

    /// A widened, block-aligned request plus how to slice the caller's bytes
    /// back out of it.
    public struct Plan: Equatable, Sendable {
        /// Block-aligned start of the request to issue.
        public let alignedOffset: UInt64
        /// Whole-block length of the request to issue.
        public let alignedLength: Int
        /// Byte offset of the caller's data within the aligned buffer.
        public let skip: Int
        /// Number of bytes the caller actually gets, after clamping to capacity.
        public let count: Int

        @inlinable
        public init(alignedOffset: UInt64, alignedLength: Int, skip: Int, count: Int) {
            self.alignedOffset = alignedOffset
            self.alignedLength = alignedLength
            self.skip = skip
            self.count = count
        }

        /// True when the caller's range already covers whole blocks, so a
        /// read-modify-write can be skipped on the write path.
        @inlinable
        public var isExact: Bool { skip == 0 && count == alignedLength }
    }

    @inlinable
    public func alignDown(_ v: UInt64) -> UInt64 {
        if isPowerOfTwo {
            return v & ~powerOfTwoMask
        }
        return (v / blockSize) * blockSize
    }

    @inlinable
    public func alignUp(_ v: UInt64) -> UInt64 {
        if isPowerOfTwo {
            return (v &+ powerOfTwoMask) & ~powerOfTwoMask
        }
        return ((v &+ blockSize &- 1) / blockSize) * blockSize
    }

    /// Plans access to `length` bytes at `offset`, clamped to capacity.
    /// Returns nil when the range starts at or beyond the end of the device, or
    /// is empty — callers should treat that as a short read of zero bytes.
    @inlinable
    public func plan(offset: UInt64, length: Int) -> Plan? {
        guard offset < capacity, length > 0 else { return nil }
        let count = min(UInt64(length), capacity &- offset)
        guard count > 0 else { return nil }

        let start = alignDown(offset)
        let end = min(alignUp(offset &+ count), capacity)
        return Plan(alignedOffset: start,
                    alignedLength: Int(end &- start),
                    skip: Int(offset &- start),
                    count: Int(count))
    }
}
