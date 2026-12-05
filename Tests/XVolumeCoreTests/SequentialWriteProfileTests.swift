import Foundation
import Testing
@testable import XVolumeCore

@Suite("Sequential write profile safety")
struct SequentialWriteProfileTests {
    @Test("old targets and global engine preferences keep their existing behavior")
    func compatibility() throws {
        let json = #"{"id":"old","displayName":"NAS","host":"nas","port":3260,"targetIQN":"iqn.test:disk","lun":0,"autoAttach":false}"#
        let target = try JSONDecoder().decode(TargetRecord.self, from: Data(json.utf8))
        #expect(target.optimizeSequentialWrites == nil)
        #expect(!target.usesSequentialWriteOptimization)
        #expect(VolumeAttachOptions(osMajor: 27).engine == .hdiutil)
        #expect(VolumeAttachOptions(osMajor: 27, engineOverride: "diskimages2").queryItems
                == [ImageAttachEngine.mountQuery])
    }

    @Test("the optimized frontend enables read-only kernel cache while keeping writes durable")
    func optimizedFrontend() {
        let profile = VolumeAttachOptions(osMajor: 27, optimizeSequentialWrites: true)
        #expect(profile.engine == .diskImages2)
        let query = Dictionary(uniqueKeysWithValues: profile.queryItems.map { ($0.name, $0.value ?? "") })
        #expect(query == ["engine": "diskimages2", "reads": "async", "writes": "async", "cache": "readcache"])
        #expect(VolumeAttachOptions(osMajor: 26, optimizeSequentialWrites: true).engine == .hdiutil)
        #expect(VolumeAttachOptions(osMajor: 26, optimizeSequentialWrites: true).queryItems.isEmpty)
    }

    @Test("the target opt-in never overrides relaxed durability or NVMe")
    func requiresFUAAndISCSI() {
        var target = TargetRecord(id: "t", displayName: "NAS", host: "nas",
                                  targetIQN: "iqn.test:disk", optimizeSequentialWrites: true)
        #expect(target.usesSequentialWriteOptimization)
        target.flushIntervalSeconds = 1
        #expect(!target.usesSequentialWriteOptimization)
        target.flushIntervalSeconds = nil
        target.targetIQN = "nqn.2026-11.example:disk"
        #expect(!target.usesSequentialWriteOptimization)
    }

    @Test("unknown and small limits cannot enable large coalesced commands")
    func limitsBoundBatching() {
        #expect(SequentialWriteProfile.transferBytes(reportedMaximum: nil) == nil)
        #expect(SequentialWriteProfile.transferBytes(reportedMaximum: 0) == nil)
        #expect(SequentialWriteProfile.transferBytes(reportedMaximum: 4096) == 4096)
        #expect(SequentialWriteProfile.transferBytes(reportedMaximum: 16 << 20) == 8 << 20)
        #expect(SequentialWriteProfile.schedulerPolicy(transferBytes: 1 << 20) == .standard)
        #expect(SequentialWriteProfile.schedulerPolicy(transferBytes: 8 << 20)
                == .boundedRangeOrdered(maxInFlightCommands: 1, maxInFlightReadCommands: 8,
                                        maxInFlightBytes: 24 << 20,
                                        maxCoalesceBytes: 8 << 20))
        #expect(SequentialWriteProfile.schedulerPolicy(transferBytes: 8 << 20, maxInFlightCommands: 2)
                == .boundedRangeOrdered(maxInFlightCommands: 2, maxInFlightReadCommands: 8,
                                        maxInFlightBytes: 24 << 20,
                                        maxCoalesceBytes: 8 << 20))
        #expect(SequentialWriteProfile.schedulerPolicy(transferBytes: 8 << 20, maxInFlightCommands: 16)
                == .boundedRangeOrdered(maxInFlightCommands: 16, maxInFlightReadCommands: 16,
                                        maxInFlightBytes: 24 << 20,
                                        maxCoalesceBytes: 8 << 20))
    }
}
