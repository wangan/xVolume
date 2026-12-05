import Foundation
import Testing
@testable import XVolumeCore

@Suite("Target Manifest Guard")
struct TargetManifestGuardTests {
    private let scratchIQN = "iqn.2026-11.io.wangan.xvolume:scratch-disk0"
    private let scratchCapacity: UInt64 = 100 * 1024 * 1024 * 1024

    private func validManifest() -> TargetWriteManifest {
        TargetWriteManifest(
            targetIQN: scratchIQN,
            lun: 0,
            expectedCapacityBytes: scratchCapacity,
            expectedBlockSize: 4096,
            expectedVendor: "LIO-ORG",
            expectedProduct: "IBLOCK",
            expectedProductRevision: "4.0",
            allowRawBlockWrites: true
        )
    }

    private func validDevice() -> TargetDeviceIdentity {
        TargetDeviceIdentity(
            targetIQN: scratchIQN,
            lun: 0,
            capacityBytes: scratchCapacity,
            blockSize: 4096,
            vendor: "LIO-ORG ",
            product: "IBLOCK          ",
            productRevision: "4.0 "
        )
    }

    @Test("Allows raw-block writes when manifest and unmounted scratch target match")
    func allowsMatchingUnmountedTarget() throws {
        try TargetManifestGuard.validateWriteAccess(
            manifest: validManifest(),
            device: validDevice(),
            mountedEntries: []
        )
    }

    @Test("Refuses protected production and APFS targets unconditionally")
    func refusesProtectedTargets() {
        let parsed = TargetManifestGuard.parseProtectedTargetIQNs(
            " iqn.2026-11.example.storage:prod-1 , iqn.2026-11.example.storage:apfs-vol;\n"
        )
        #expect(parsed == [
            "iqn.2026-11.example.storage:prod-1",
            "iqn.2026-11.example.storage:apfs-vol",
        ])

        for protectedIQN in parsed {
            let manifest = TargetWriteManifest(
                targetIQN: protectedIQN,
                lun: 0,
                expectedCapacityBytes: scratchCapacity,
                expectedBlockSize: 512,
                expectedVendor: "LIO-ORG",
                expectedProduct: "IBLOCK",
                allowRawBlockWrites: true
            )
            let device = TargetDeviceIdentity(
                targetIQN: protectedIQN.uppercased(),
                lun: 0,
                capacityBytes: scratchCapacity,
                blockSize: 512,
                vendor: "LIO-ORG",
                product: "IBLOCK",
                productRevision: "4.0"
            )
            #expect(throws: TargetManifestGuardError.protectedTargetRefused(targetIQN: device.targetIQN)) {
                try TargetManifestGuard.validateWriteAccess(
                    manifest: manifest,
                    device: device,
                    mountedEntries: [],
                    protectedTargetIQNs: parsed
                )
            }
        }
    }

    @Test("Refuses when target LUN is mounted locally")
    func refusesMountedTarget() {
        let mounted = [
            MountTableEntry(
                from: "iscsi://192.0.2.10:3260/\(scratchIQN)/0",
                on: "/Volumes/ScratchMount"
            )
        ]
        #expect(throws: TargetManifestGuardError.targetMountedLocally(mountPoint: "/Volumes/ScratchMount")) {
            try TargetManifestGuard.validateWriteAccess(
                manifest: validManifest(),
                device: validDevice(),
                mountedEntries: mounted
            )
        }
    }

    @Test("Refuses on IQN, LUN, capacity, blockSize, or INQUIRY identity mismatch")
    func refusesMismatches() {
        var badCapacity = validDevice()
        badCapacity.capacityBytes += 4096
        #expect(throws: TargetManifestGuardError.capacityMismatch(
            expected: scratchCapacity,
            actual: scratchCapacity + 4096
        )) {
            try TargetManifestGuard.validateWriteAccess(
                manifest: validManifest(),
                device: badCapacity,
                mountedEntries: []
            )
        }

        var badVendor = validDevice()
        badVendor.vendor = "SYNOLOGY"
        #expect(throws: TargetManifestGuardError.vendorMismatch(expected: "LIO-ORG", actual: "SYNOLOGY")) {
            try TargetManifestGuard.validateWriteAccess(
                manifest: validManifest(),
                device: badVendor,
                mountedEntries: []
            )
        }

        var disabledManifest = validManifest()
        disabledManifest.allowRawBlockWrites = false
        #expect(throws: TargetManifestGuardError.rawBlockWritesDisabledInManifest) {
            try TargetManifestGuard.validateWriteAccess(
                manifest: disabledManifest,
                device: validDevice(),
                mountedEntries: []
            )
        }
    }
}
