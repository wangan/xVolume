import Foundation
import Testing
@testable import iSCSIKit

@Suite("SCSI advertised transfer limits")
struct BlockTransferLimitsTests {
    private func page(_ blocks: UInt32) -> Data {
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes[1] = 0xb0; bytes[3] = 60
        for i in 0..<4 { bytes[8 + i] = UInt8(truncatingIfNeeded: blocks >> (24 - i * 8)) }
        return Data(bytes)
    }

    @Test("the advertised count uses logical blocks, including 4Kn")
    func logicalBlockUnits() {
        #expect(BlockTransferLimits.maximumBytes(vpd: page(16384), blockSize: 512) == 8 << 20)
        #expect(BlockTransferLimits.maximumBytes(vpd: page(2048), blockSize: 4096) == 8 << 20)
    }

    @Test("truncated, wrong-page and zero limits do not authorize larger writes")
    func malformedPages() {
        let valid = page(16384)
        for length in 0..<12 {
            #expect(BlockTransferLimits.maximumBytes(vpd: Data(valid.prefix(length)), blockSize: 512) == nil)
        }
        var wrong = valid; wrong[1] = 0
        #expect(BlockTransferLimits.maximumBytes(vpd: wrong, blockSize: 512) == nil)
        wrong = valid; wrong[3] = 4
        #expect(BlockTransferLimits.maximumBytes(vpd: wrong, blockSize: 512) == nil)
        #expect(BlockTransferLimits.maximumBytes(vpd: page(0), blockSize: 512) == nil)
    }

    @Test("hostile geometry cannot overflow the byte limit")
    func overflowAndInvalidGeometry() {
        #expect(BlockTransferLimits.maximumBytes(vpd: page(1), blockSize: 0) == nil)
        #expect(BlockTransferLimits.maximumBytes(vpd: page(1), blockSize: -512) == nil)
        #expect(BlockTransferLimits.maximumBytes(vpd: page(.max), blockSize: Int.max) == nil)
    }
}
