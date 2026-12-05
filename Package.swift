// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPluginDir = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let useCLTTestingPlugin: Bool = {
    let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? ""
    if !devDir.isEmpty && !devDir.contains("CommandLineTools") {
        return false
    }
    return FileManager.default.fileExists(atPath: "\(cltTestingPluginDir)/libTestingMacros.dylib")
}()
let testSwiftSettings: [SwiftSetting] = useCLTTestingPlugin
    ? [.swiftLanguageMode(.v6), .unsafeFlags(["-plugin-path", cltTestingPluginDir])]
    : [.swiftLanguageMode(.v6)]

let package = Package(
    name: "xVolume",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "XVolumeCore", targets: ["XVolumeCore"]),
        .library(name: "XVolumeDaemonKit", targets: ["XVolumeDaemon"]),
        .library(name: "XVolumeFS", targets: ["XVolumeFS"]),
        .library(name: "iSCSIKit", targets: ["iSCSIKit"]),
        .library(name: "NVMeKit", targets: ["NVMeKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        // CRC32C via the hardware instruction (arm64 / SSE4.2), with a
        // slice-by-8 fallback. C because Swift exposes no way to emit the
        // CRC32C instruction, and the digest covers every byte on the wire.
        .target(name: "CCRC32C"),
        // Protocol-agnostic core: transport, block/cache/scheduler, session
        // primitives, support/mount helpers, IPC/XPC models and XVolumeError.
        .target(
            name: "XVolumeCore",
            dependencies: ["CCRC32C"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // iSCSI/SCSI protocol plugin.
        .target(
            name: "iSCSIKit",
            dependencies: ["XVolumeCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // NVMe/TCP protocol plugin (sibling of iSCSIKit; depends only on XVolumeCore).
        .target(
            name: "NVMeKit",
            dependencies: ["XVolumeCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // FSKit-free data path (read-modify-write, chunk cache, XPC client).
        .target(
            name: "XVolumeFS",
            dependencies: ["XVolumeCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Daemon core as a library so it can be unit-tested; `xvold` is a thin
        // XPC/launchd launcher on top.
        .target(
            name: "XVolumeDaemon",
            dependencies: ["XVolumeCore", "iSCSIKit", "NVMeKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Scriptable multi-protocol target used by integration tests and `xvol-sim`.
        .target(
            name: "MockTarget",
            dependencies: ["XVolumeCore", "iSCSIKit", "NVMeKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "xvold",
            dependencies: ["XVolumeCore", "XVolumeDaemon"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "xvolctl",
            dependencies: [
                "XVolumeCore",
                "iSCSIKit",
                "NVMeKit",
                "XVolumeDaemon",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "xvol-sim",
            dependencies: [
                "XVolumeCore",
                "iSCSIKit",
                "NVMeKit",
                "MockTarget",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "xvol-fuzz",
            dependencies: ["XVolumeCore", "iSCSIKit", "NVMeKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "XVolumeCoreTests",
            dependencies: ["XVolumeCore"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "iSCSIKitTests",
            dependencies: ["XVolumeCore", "iSCSIKit"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "NVMeKitTests",
            dependencies: ["XVolumeCore", "NVMeKit"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: [
                "XVolumeCore",
                "iSCSIKit",
                "NVMeKit",
                "XVolumeFS",
                "XVolumeDaemon",
                "MockTarget",
            ],
            swiftSettings: testSwiftSettings
        ),
    ]
)
