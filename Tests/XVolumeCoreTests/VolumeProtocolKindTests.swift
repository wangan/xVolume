import Foundation
import Testing
@testable import XVolumeCore

@Suite("VolumeProtocolKind and TargetRecord compatibility")
struct VolumeProtocolKindTests {

    @Test("VolumeProtocolKind covers all 10 protocol cases with unique raw values and Codable round-trip")
    func protocolKindAllCasesAndCodable() throws {
        let all = VolumeProtocolKind.allCases
        #expect(all.count == 10)
        let expected: [VolumeProtocolKind] = [
            .iscsi, .nvmeTCP, .nvmeRDMA, .nbd, .rbd, .aoe, .smb, .nfs, .s3, .virtualDisk
        ]
        #expect(Set(all) == Set(expected))
        #expect(Set(all.map(\.rawValue)).count == all.count)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for kind in all {
            let encoded = try encoder.encode(kind)
            let decoded = try decoder.decode(VolumeProtocolKind.self, from: encoded)
            #expect(decoded == kind)
        }
    }

    @Test("VolumeProtocolKind.infer infers nvmeTCP for nqn.* and iscsi otherwise")
    func inferProtocolKind() {
        #expect(VolumeProtocolKind.infer(targetName: "nqn.2026-01.com.example:disk0") == .nvmeTCP)
        #expect(VolumeProtocolKind.infer(targetName: "nqn.2014-08.org.nvmexpress.discovery") == .nvmeTCP)
        #expect(VolumeProtocolKind.infer(targetName: "iqn.2026-11.io.wangan.xvolume:disk0") == .iscsi)
        #expect(VolumeProtocolKind.infer(targetName: "eui.0123456789abcdef") == .iscsi)
        #expect(VolumeProtocolKind.infer(targetName: "naa.5000000000000001") == .iscsi)
        #expect(VolumeProtocolKind.infer(targetName: "NQN.2026-01.com.example:upper") == .iscsi)
        #expect(VolumeProtocolKind.infer(targetName: "") == .iscsi)
    }

    @Test("isNVMe is true only for nvmeTCP and nvmeRDMA")
    func isNVMeFlags() {
        for kind in VolumeProtocolKind.allCases {
            let expected = (kind == .nvmeTCP || kind == .nvmeRDMA)
            #expect(kind.isNVMe == expected)
        }
    }

    @Test("urlScheme maps every protocol kind to its expected scheme")
    func urlSchemes() {
        #expect(VolumeProtocolKind.iscsi.urlScheme == "iscsi")
        #expect(VolumeProtocolKind.nvmeTCP.urlScheme == "nvme")
        #expect(VolumeProtocolKind.nvmeRDMA.urlScheme == "nvme")
        #expect(VolumeProtocolKind.nbd.urlScheme == "nbd")
        #expect(VolumeProtocolKind.rbd.urlScheme == "rbd")
        #expect(VolumeProtocolKind.aoe.urlScheme == "aoe")
        #expect(VolumeProtocolKind.smb.urlScheme == "smb")
        #expect(VolumeProtocolKind.nfs.urlScheme == "nfs")
        #expect(VolumeProtocolKind.s3.urlScheme == "s3")
        #expect(VolumeProtocolKind.virtualDisk.urlScheme == "vdisk")
    }

    @Test("VolumeRole and TargetPortal round-trip cleanly via JSON")
    func roleAndPortalCodable() throws {
        let roles: [VolumeRole] = [.client, .target]
        let decodedRoles = try JSONDecoder().decode([VolumeRole].self, from: JSONEncoder().encode(roles))
        #expect(decodedRoles == roles)

        let portals = [
            TargetPortal(host: "10.0.0.1", port: 3260, portalGroupTag: nil),
            TargetPortal(host: "fd00::2", port: 10809, portalGroupTag: 2),
        ]
        let decodedPortals = try JSONDecoder().decode([TargetPortal].self, from: JSONEncoder().encode(portals))
        #expect(decodedPortals == portals)
    }

    @Test("Legacy targets.json TargetRecord payloads decode without new optional fields")
    func legacyTargetRecordDecoding() throws {
        let legacyJSON = """
        [
          {
            "id": "legacy-iscsi",
            "displayName": "NAS LUN 0",
            "host": "192.168.1.50",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:disk0",
            "lun": 0,
            "chapUser": "alice",
            "autoAttach": true,
            "flushIntervalSeconds": 5,
            "workloadProfile": "sequential",
            "networkInterface": "en18",
            "interfaceFallback": false,
            "localCacheGB": 4,
            "optimizeSequentialWrites": false
          },
          {
            "id": "legacy-nvme",
            "displayName": "NVMe Vol",
            "host": "192.168.1.51",
            "port": 4420,
            "targetIQN": "nqn.2026-01.com.example:uuid:1234:vol",
            "lun": 1,
            "autoAttach": false,
            "optimizeSequentialWrites": true
          }
        ]
        """
        let records = try JSONDecoder().decode([TargetRecord].self, from: Data(legacyJSON.utf8))
        #expect(records.count == 2)

        let iscsi = records[0]
        #expect(iscsi.protocolKind == nil)
        #expect(iscsi.endpointURI == nil)
        #expect(iscsi.role == nil)
        #expect(iscsi.additionalPortals == nil)
        #expect(iscsi.effectiveProtocolKind == .iscsi)
        #expect(!iscsi.isNVMe)
        #expect(!iscsi.usesSequentialWriteOptimization)

        let nvme = records[1]
        #expect(nvme.protocolKind == nil)
        #expect(nvme.effectiveProtocolKind == .nvmeTCP)
        #expect(nvme.isNVMe)
        #expect(!nvme.usesSequentialWriteOptimization)
    }

    @Test("TargetRecord round-trips with protocolKind, endpointURI, role, and additionalPortals")
    func extendedTargetRecordRoundTripAndSequentialOptimization() throws {
        let portals = [
            TargetPortal(host: "10.0.0.2", port: 4420, portalGroupTag: 1),
            TargetPortal(host: "10.0.0.3", port: 4420, portalGroupTag: nil),
        ]
        let nvmeRDMA = TargetRecord(
            id: "rdma-1",
            displayName: "RDMA Vol",
            host: "10.0.0.1",
            port: 4420,
            targetIQN: "nqn.2026-01.com.example:rdma0",
            lun: 1,
            autoAttach: true,
            optimizeSequentialWrites: true,
            protocolKind: .nvmeRDMA,
            endpointURI: "nvme+rdma://10.0.0.1:4420/nqn.2026-01.com.example:rdma0/1",
            role: .client,
            additionalPortals: portals
        )
        let encoded = try JSONEncoder().encode(nvmeRDMA)
        let decoded = try JSONDecoder().decode(TargetRecord.self, from: encoded)
        #expect(decoded == nvmeRDMA)
        #expect(decoded.effectiveProtocolKind == .nvmeRDMA)
        #expect(decoded.isNVMe)
        #expect(!decoded.usesSequentialWriteOptimization)

        let iscsiSeq = TargetRecord(
            id: "iscsi-seq",
            displayName: "Seq",
            host: "10.0.0.1",
            port: 3260,
            targetIQN: "iqn.2026-11.io.wangan.xvolume:seq",
            lun: 0,
            optimizeSequentialWrites: true,
            protocolKind: .iscsi,
            role: .target
        )
        #expect(iscsiSeq.usesSequentialWriteOptimization)
        let iscsiWithFlush = TargetRecord(
            id: "iscsi-flush",
            displayName: "Flush",
            host: "10.0.0.1",
            port: 3260,
            targetIQN: "iqn.2026-11.io.wangan.xvolume:seq",
            lun: 0,
            flushIntervalSeconds: 5,
            optimizeSequentialWrites: true,
            protocolKind: .iscsi
        )
        #expect(!iscsiWithFlush.usesSequentialWriteOptimization)

        let explicitOverride = TargetRecord(
            id: "nbd-1",
            displayName: "NBD",
            host: "10.0.0.4",
            port: 10809,
            targetIQN: "iqn.2026-11.io.wangan.xvolume:custom",
            lun: 0,
            protocolKind: .nbd,
            endpointURI: "nbd://10.0.0.4:10809/export0",
            role: .client
        )
        #expect(explicitOverride.effectiveProtocolKind == .nbd)
        #expect(!explicitOverride.isNVMe)
    }

    @Test("SessionInfo.isNVMe, MountResourceURL, and MountpointTag derivation match protocol conventions")
    func sessionInfoMountURLAndMountpointTag() {
        let iscsiSession = SessionInfo(
            handle: "h1",
            targetIQN: "iqn.2026-11.io.wangan.xvolume:disk0",
            lun: 0,
            writeThrough: true,
            recoveryCount: 0,
            negotiated: [:]
        )
        let nvmeSession = SessionInfo(
            handle: "h2",
            targetIQN: "nqn.2014-08.org.nvmexpress:uuid:1",
            lun: 1,
            writeThrough: true,
            recoveryCount: 0,
            negotiated: [:]
        )
        #expect(!iscsiSession.isNVMe)
        #expect(nvmeSession.isNVMe)

        let iscsiURL = MountResourceURL.make(
            host: "192.168.1.10",
            port: 3260,
            target: "iqn.2026-11.io.wangan.xvolume:disk0",
            lun: 0
        )
        let nvmeURL = MountResourceURL.make(
            host: "192.168.1.10",
            port: 4420,
            target: "nqn.2026-01.com.example:disk0",
            lun: 1
        )
        #expect(iscsiURL?.scheme == "iscsi")
        #expect(nvmeURL?.scheme == "nvme")

        let tag1 = MountpointTag.derive(
            portal: MountpointTag.portal(host: "192.168.1.10", port: 3260),
            targetIQN: "iqn.2026-11.io.wangan.xvolume:disk0",
            lun: 0
        )
        let tag2 = MountpointTag.derive(
            portal: MountpointTag.portal(host: "192.168.1.10", port: 3260),
            targetIQN: "iqn.2026-11.io.wangan.xvolume:disk0",
            lun: 0
        )
        #expect(tag1.count == 16)
        #expect(tag1 == tag2)
    }
}
