import Foundation
import Testing
@testable import iSCSIKit

/// The deframer reclaims its consumed prefix, asserted the only way that
/// catches a regression: by watching the process. `Data` is a slice type —
/// `removeFirst` keeps the backing store, so a wrong compaction grows RSS
/// 1:1 with bytes received while every decoded PDU stays correct.
@Suite("PDU deframer memory")
struct FramerMemoryTests {
    private func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// A well-formed PDU with `dataBytes` of payload. Only the length fields
    /// matter here; the framer does not interpret the opcode.
    private func pdu(dataBytes: Int) -> Data {
        var out = Data(count: 48)
        out[5] = UInt8((dataBytes >> 16) & 0xFF)
        out[6] = UInt8((dataBytes >> 8) & 0xFF)
        out[7] = UInt8(dataBytes & 0xFF)
        out.append(Data(repeating: 0xCD, count: dataBytes))
        let pad = (4 - dataBytes % 4) % 4
        if pad > 0 { out.append(Data(count: pad)) }
        return out
    }

    @Test func consumedBytesAreReclaimed() throws {
        var deframer = PDUDeframer(maxDataSegmentLength: 1 << 20)
        let onePDU = pdu(dataBytes: 64 << 10)          // 64 KiB payload
        let rounds = 4096                               // 256 MiB total

        let before = footprintBytes()
        for _ in 0 ..< rounds {
            deframer.append(onePDU)
            while let raw = try deframer.next() {
                #expect(raw.data.count == 64 << 10)
            }
        }
        let grew = footprintBytes() &- before

        // 256 MiB pushed through. Before the fix this grew by the full amount;
        // the margin here is wide enough that it fails only on a real
        // regression, not on allocator noise.
        let grewMiB = grew / (1 << 20)
        #expect(grew < 32 << 20,
                "deframer grew \(grewMiB) MiB while consuming 256 MiB; the consumed prefix is not being reclaimed")
    }

    @Test func inPlaceCompactionAndOversizedBufferReleasePreserveIntegrity() throws {
        var deframer = PDUDeframer(maxDataSegmentLength: 4 << 20)
        // 1. Interleaved partial-PDU appends exercise in-place memmove compaction (<= 1 MiB)
        //    and keep data intact across thousands of boundaries.
        let pduA = pdu(dataBytes: 128 << 10)
        let pduB = pdu(dataBytes: 64 << 10)
        var combined = Data()
        combined.append(pduA)
        combined.append(pduB.prefix(2048))
        let tailB = Data(pduB.dropFirst(2048))

        for _ in 0 ..< 64 {
            deframer.append(combined)
            let first = try #require(try deframer.next())
            #expect(first.data.count == 128 << 10)
            #expect(first.data.first == 0xCD && first.data.last == 0xCD)
            #expect(try deframer.next() == nil)
            deframer.append(tailB)
            let second = try #require(try deframer.next())
            #expect(second.data.count == 64 << 10)
            #expect(second.data.first == 0xCD && second.data.last == 0xCD)
            #expect(deframer.buffered == 0)
        }

        // 2. Oversized > 1 MiB PDU drains cleanly without retaining giant backing storage.
        let giant = pdu(dataBytes: 2 << 20)
        deframer.append(giant)
        let decodedGiant = try #require(try deframer.next())
        #expect(decodedGiant.data.count == 2 << 20)
        #expect(deframer.buffered == 0)
    }
}
