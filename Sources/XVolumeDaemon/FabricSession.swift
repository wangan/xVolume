import Foundation
import XVolumeCore
import NVMeKit
import iSCSIKit

/// What `DaemonCore` needs from a session regardless of protocol: the
/// protocol kind (`TargetRecord.effectiveProtocolKind`), lifecycle, diagnostics
/// the Sessions pane shows, and the list of units (LUNs, or namespaces) behind
/// it. The block I/O itself goes through `BlockDeviceBackend`. A protocol rather
/// than an enum so future protocol plugins (NBD, RBD, SMB, virtual disks, etc.)
/// can register cleanly while existing engines emit `XVolumeCore`'s `SessionEvent`.
protocol FabricSession: Sendable {
    var protocolKind: VolumeProtocolKind { get }
    func logout() async throws
    var recoveryCount: Int { get async }
    var displayPairs: [String: String] { get async }
    func setEventHandler(_ handler: @escaping @Sendable (SessionEvent) -> Void) async
    func clearEventHandler() async
    /// REPORT LUNS for iSCSI; Identify CNS 02h (active namespaces) for NVMe.
    func listUnits() async throws -> [LUNInfo]
}

struct ISCSIFabricSession: FabricSession {
    let protocolKind: VolumeProtocolKind = .iscsi
    let session: ISCSISession

    func logout() async throws { try await session.logout() }

    var recoveryCount: Int {
        get async { await session.recoveryCount }
    }

    var displayPairs: [String: String] {
        get async { await session.parameters?.displayPairs ?? [:] }
    }

    func setEventHandler(_ handler: @escaping @Sendable (SessionEvent) -> Void) async {
        await session.setEventHandler(handler)
    }

    func clearEventHandler() async {
        await session.clearEventHandler()
    }

    /// REPORT LUNS against LUN 0 — the one guaranteed to exist, and the one
    /// the target answers the list from.
    func listUnits() async throws -> [LUNInfo] {
        let result = try await session.executeChecked(
            SCSITask(lun: 0, cdb: CDB.reportLuns(), direction: .read(expectedLength: 1024)))

        // SPC LUN list: 4-byte list length (in bytes), 4 reserved, then one
        // 8-byte LUN per entry.
        let data = result.data
        guard data.count >= 8 else { return [] }
        let listLength = Int(data.beU32(0))
        var luns: [LUNInfo] = []
        var offset = 8
        while offset + 8 <= min(data.count, 8 + listLength) {
            if let lun = DaemonCore.lunNumber(fromReportLUNsEntry: Data(data.sub(offset, 8))) {
                luns.append(LUNInfo(lun: lun))
            }
            offset += 8
        }
        return luns
    }
}

struct NVMeFabricSession: FabricSession {
    let protocolKind: VolumeProtocolKind = .nvmeTCP
    let controller: NVMeController

    func logout() async throws { try await controller.logout() }

    var recoveryCount: Int {
        get async { await controller.recoveryCount }
    }

    var displayPairs: [String: String] {
        get async { await controller.displayPairs }
    }

    func setEventHandler(_ handler: @escaping @Sendable (SessionEvent) -> Void) async {
        await controller.setEventHandler(handler)
    }

    func clearEventHandler() async {
        await controller.clearEventHandler()
    }

    func listUnits() async throws -> [LUNInfo] {
        try await controller.activeNamespaces().map { LUNInfo(lun: UInt64($0)) }
    }
}
