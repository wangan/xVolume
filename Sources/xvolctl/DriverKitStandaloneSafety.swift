//
//  DriverKitStandaloneSafety.swift
//  Thin CLI adapter over the shared DriverKit inspection, mount-dissent, and
//  pump-coordination primitives in `XVolumeDaemon`.
//

#if XVOLUME_DRIVERKIT_STANDALONE && canImport(DiskArbitration)
import Foundation
import XVolumeDaemon

/// Guardrails for the standalone DriverKit CLI helper, delegating directly to
/// `XVolumeDaemon`'s shared `DriverKitMountDissentGuard` and
/// `DriverKitControllerInspector`.
final class DriverKitStandaloneLease: @unchecked Sendable {
    private let guardHandle: DriverKitMountDissentGuard

    init(target: String, lun: UInt64, allowAutomount: Bool) throws {
        self.guardHandle = try DriverKitMountDissentGuard(
            target: target,
            lun: lun,
            allowAutomount: allowAutomount
        )
    }

    func setShutdownMountDissent(_ armed: Bool) async {
        await guardHandle.setShutdownMountDissent(armed)
    }

    static func requireControllerBounce4KConstraints() throws -> String {
        try DriverKitControllerInspector.requireControllerBounce4KConstraints()
    }

    static func waitForControllerTargetAbsent(timeout: Duration = .seconds(3)) async -> Bool {
        await DriverKitControllerInspector.waitForControllerTargetAbsent(timeout: timeout)
    }

    static func waitForKernelWriteCacheBarrierState(
        expectedSizeBytes: UInt64? = nil,
        timeout: Duration = .seconds(5)
    ) async -> KernelWriteCacheBarrierStatus {
        await DriverKitControllerInspector.waitForKernelWriteCacheBarrierState(
            expectedSizeBytes: expectedSizeBytes,
            timeout: timeout
        )
    }

    static func requireNoFSKitMount(target: String, lun: UInt64) throws {
        try FSKitMountExclusion.requireNoFSKitMount(target: target, lun: lun)
    }

    func close() {
        guardHandle.close()
    }

    deinit { close() }
}
#endif
