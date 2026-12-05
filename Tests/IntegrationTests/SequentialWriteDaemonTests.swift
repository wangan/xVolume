import Foundation
import Testing
@testable import MockTarget
@testable import XVolumeCore
@testable import XVolumeDaemon
@testable import iSCSIKit

@Suite("Sequential daemon write limits", .timeLimit(.minutes(1)))
struct SequentialWriteDaemonTests {
    @Test("the per-target profile preserves all data and FUA through bounded batching")
    func boundedDurableWrites() async throws {
        var config = MockTargetConfig()
        config.maximumTransferBlocks = 16384 // 8 MiB at 512 bytes per block
        let (core, cleanup) = DaemonCoreTests().makeDaemon(
            disk: RAMDisk(blockSize: 512, capacityBlocks: 65536), config: config)
        defer { cleanup() }
        let handle = try await core.login(host: "nas", port: 3260,
                                         targetIQN: config.targetName, lun: 0,
                                         optimizeSequentialWrites: true)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    _ = try await core.writeTraced(
                        handle, offset: UInt64(index * 1048576),
                        data: Data(repeating: UInt8(0xa0 + index), count: 1048576),
                        correlatedRequestID: UInt64(index + 1))
                }
            }
            try await group.waitForAll()
        }
        try await core.flush(handle)
        for index in 0..<8 {
            let (actual, _) = try await core.readTraced(
                handle, offset: UInt64(index * 1048576), length: 1048576,
                options: IOPersistenceOptions(bypassReadCache: true))
            #expect(actual == Data(repeating: UInt8(0xa0 + index), count: 1048576))
        }
        let info = try #require(await core.sessionDetails().first)
        #expect(info.writeThrough)
        #expect(info.maximumWriteCommandBytes == 8 << 20)
        #expect(info.backendSchedulerPolicy == "boundedRangeOrdered(maxCmds:1,maxReadCmds:8,maxBytes:25165824,maxCoalesce:8388608)")
        let stats = try #require(info.backendTelemetry)
        #expect(stats.persistence.nonFuaWriteCount == 0)
        #expect(stats.persistence.fuaWriteCount > 0)
        #expect(stats.concurrency.maxInFlightCommands <= 1)
        #expect(stats.concurrency.maxInFlightBytes <= 8 << 20)
        try await core.logout(handle)
    }

    @Test("a 1 MiB frontend hint cannot exceed a target's 4 KiB maximum")
    func smallerTargetLimitWins() async throws {
        var config = MockTargetConfig(); config.maximumTransferBlocks = 8
        let (core, cleanup) = DaemonCoreTests().makeDaemon(config: config)
        defer { cleanup() }
        let h = try await core.login(host: "nas", port: 3260, targetIQN: config.targetName,
                                     lun: 0, optimizeSequentialWrites: true)
        _ = try await core.writeTraced(h, offset: 0, data: Data(repeating: 0x5a, count: 8192),
                                      correlatedRequestID: 1)
        let info = try #require(await core.sessionDetails().first)
        #expect(info.maximumWriteCommandBytes == 4096)
        #expect(info.backendSchedulerPolicy == "standard")
        #expect(info.backendTelemetry?.persistence.fuaWriteCount == 2)
        #expect(info.backendTelemetry?.persistence.nonFuaWriteCount == 0)
        try await core.logout(h)
    }

    @Test("unsupported limits retain conservative command sizing")
    func unknownLimitIsConservative() async throws {
        let (core, cleanup) = DaemonCoreTests().makeDaemon()
        defer { cleanup() }
        let h = try await core.login(host: "nas", port: 3260,
                                     targetIQN: "iqn.2026-08.test.example:disk0", lun: 0,
                                     optimizeSequentialWrites: true)
        _ = try await core.writeTraced(h, offset: 0, data: Data(repeating: 0x73, count: 1048576),
                                      correlatedRequestID: 1)
        let info = try #require(await core.sessionDetails().first)
        #expect(info.maximumWriteCommandBytes == 256 << 10)
        #expect(info.backendSchedulerPolicy == "standard")
        #expect(info.backendTelemetry?.persistence.fuaWriteCount == 4)
        try await core.logout(h)
    }

    @Test("a disabled profile or relaxed flush policy cannot select the batching backend")
    func doesNotOverrideOtherPolicies() async throws {
        var config = MockTargetConfig(); config.maximumTransferBlocks = 16384
        let (core, cleanup) = DaemonCoreTests().makeDaemon(config: config)
        defer { cleanup() }
        let old = try await core.login(host: "nas", port: 3260, targetIQN: config.targetName, lun: 0)
        let oldInfo = try #require(await core.sessionDetails().first)
        #expect(oldInfo.backendSchedulerPolicy == "standard")
        #expect(oldInfo.maximumWriteCommandBytes == nil)
        try await core.logout(old)
        let relaxed = try await core.login(host: "nas", port: 3260, targetIQN: config.targetName,
                                           lun: 0, flushPolicy: .interval(seconds: 60),
                                           optimizeSequentialWrites: true)
        let info = try #require(await core.sessionDetails().first)
        #expect(!info.writeThrough)
        #expect(info.backendSchedulerPolicy == "standard")
        #expect(info.maximumWriteCommandBytes == nil)
        try await core.logout(relaxed)
    }
}
