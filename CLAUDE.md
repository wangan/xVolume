# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`xVolume` is a user-space iSCSI and NVMe/TCP storage initiator for macOS 26/27 on Apple Silicon.
macOS ships no built-in initiator and legacy kernel extensions are deprecated, so the protocol engines live in a Swift root daemon (`xvold`) and turn remote LUNs/namespaces into local block devices via one of two backends:

- **FSKit + `hdiutil` (`xVolumeFSExtension.appex`)** (`FSShortName = xvolume`, `FSSupportedSchemes = [iscsi, nvme]`) is the default backend in standard Developer ID builds (no Apple DriverKit approval required) and the automatic fallback. DiskImages2 is an opt-in alternative on macOS 27.
- **DriverKit virtual SCSI HBA (`xVolumeDext`)** is the default backend when embedded and activated (built with `-DXVOLUME_DRIVERKIT`, or `-DXVOLUME_DRIVERKIT_STANDALONE` for the standalone `xVolume DriverKit.app`). DriverKit extensions cannot open sockets directly, which is why the network engines remain in `xvold`.

## Commands

### Swift package — protocol core, daemon, CLIs

```sh
swift build
swift build -Xswiftc -DXVOLUME_DRIVERKIT
swift build -Xswiftc -DXVOLUME_DRIVERKIT -Xswiftc -DXVOLUME_DRIVERKIT_STANDALONE
swift test --no-parallel                  # 4 targets: XVolumeCoreTests, iSCSIKitTests, NVMeKitTests, IntegrationTests
swift test --filter XVolumeCoreTests      # one target
swift test --filter iSCSIKitTests
swift test --filter NVMeKitTests
swift test --filter IntegrationTests
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --no-parallel --skip-build --filter "ArchitectureBenchmarkTests|BlockStorageEngineTests|FSKitAsyncDataPathTests"
```

Tests use swift-testing (`@Test` / `#expect`) in Swift 6 language mode.
**Run `--no-parallel` in CI and when checking timing-sensitive tests**, because saturating runner cores delays continuations and causes deadline/flush-timer flakes.

Verify `NVMeKit` remains strictly decoupled from `iSCSIKit`:

```sh
swift package dump-package | python3 -c "import json, sys; d = json.load(sys.stdin); t = [x for x in d['targets'] if x['name'] == 'NVMeKit'][0]; deps = [x.get('byName', [None])[0] for x in t['dependencies']]; assert deps == ['XVolumeCore'], deps"
```

Coverage badges:

```sh
swift test --no-parallel --enable-code-coverage 2>&1 | tee /tmp/test.log
scripts/coverage-badges.sh /tmp/test.log /tmp/badges
```

### The app, the FSKit extension, the dext (XcodeGen)

```sh
cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate && open xVolume.xcodeproj
```

`apps/project.yml` is the source of truth; `apps/xVolume.xcodeproj/project.pbxproj` is **generated and committed**, and CI regenerates it with `SWIFT_DETERMINISTIC_HASHING=1` and pinned `xcodegen` 2.46.0 (`scripts/install-build-tools.sh`) and fails on any diff.

**Regenerate from a checkout directory named `xVolume`.** XcodeGen names the parent `..` folder reference after the checkout basename.

Three schemes:
- **`xVolume`**: ships `xVolume.app` (`io.wangan.xvolume`) + embedded `xVolumeFSExtension.appex` (`io.wangan.xvolume.fsext`) + `xvold` (`io.wangan.xvolume.daemon`) + `xVolume Dock.docktileplugin` (`io.wangan.xvolume.docktile`).
- **`xVolumeDext`**: builds `io.wangan.xvolume.dext.dext` (`xVolumeBootstrap`, `xVolumeDext`, `xVolumeUserClient`, `xVolumeVirtualHBA`).
- **`xVolumeDaemonBundle`**: builds the standalone TN3125 app-like daemon bundle (`io.wangan.xvolume.daemon.app`).

Unsigned bundle build & verification (also supports CommandLineTools-only hosts):

```sh
scripts/build-app-unsigned.sh
scripts/verify-app-bundle.sh build/unsigned/xVolume.app
python3 -m unittest discover -s scripts/tests -p 'test_*.py'
```

### Exercising the protocol without a NAS

```sh
swift run xvol-sim --port 3260 --capacity-mib 1024 &
swift run xvolctl iscsi discover 127.0.0.1
swift run xvolctl iscsi verify 127.0.0.1 --target iqn.2026-11.io.wangan.xvolume.sim:lun0 --write  # DESTRUCTIVE
printf 'crash\n' | nc 127.0.0.1 3262      # target power loss with a dirty cache
scripts/fuzz.sh 60                        # ASan fuzz of PDU decoders via xvol-fuzz

# EqualLogic-style redirect group address:
swift run xvol-sim --port 3271 --control-port 0 &
swift run xvol-sim --port 3270 --control-port 0 --redirect-to 127.0.0.1:3271,1 &
swift run xvolctl iscsi verify 127.0.0.1 --port 3270 --target iqn.2026-11.io.wangan.xvolume.sim:lun0 --debug

# NVMe/TCP on 4420:
swift run xvol-sim --nvme --capacity-mib 1024 &
swift run xvolctl nvme discover 127.0.0.1
swift run xvolctl nvme verify 127.0.0.1 --subsystem nqn.2026-11.io.wangan.xvolume.sim:disk0 --write  # DESTRUCTIVE

# Target configuration import:
swift run xvolctl import-targets --source /path/to/targets.json --dry-run
```

CLI attach/detach helpers:

```sh
sudo scripts/xvol-attach.sh 127.0.0.1 iqn.2026-11.io.wangan.xvolume.sim:lun0 0
sudo scripts/xvol-detach.sh 127.0.0.1 iqn.2026-11.io.wangan.xvolume.sim:lun0 0
```

### Releasing

Bump both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `apps/project.yml`, regenerate `apps/xVolume.xcodeproj` (`cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate`), then run `scripts/release.sh` (or dispatch `.github/workflows/release.yml` with `XVOLUME_TEAM_ID`). Output DMG name is `build/xVolume-<version>.dmg`. Never commit a locally edited `appcast.xml` unless `--publish` succeeded.

## Architecture & Module Topology

```
xvolctl / xVolume.app / xVolumeFSExtension ──XPC──► xvold (LaunchDaemon: io.wangan.xvolume.daemon)
                                                      │ XVolumeCore (transport, block/cache/scheduler, IPC)
                                                      ├─ iSCSIKit  (depends only on XVolumeCore)
                                                      └─ NVMeKit   (depends only on XVolumeCore)
LUN ──► FSKit file (xvolume:// / iscsi:// / nvme://) ──hdiutil / DiskImages2──► /dev/diskN  (default)
LUN ──► shared-memory ring ──► xVolumeDext virtual SCSI HBA                                 (XVOLUME_DRIVERKIT)
```

- **`Sources/CCRC32C`**: Hardware CRC32C instruction (arm64 / SSE4.2) with slice-by-8 fallback.
- **`Sources/XVolumeCore`**: Protocol-agnostic transport, `BlockStorageEngine`, cache/scheduler, `SessionPrimitives`, `MountpointTag`, `XPCModels` (`TargetRecord`, `VolumeProtocolKind`, `VolumeRole`, `TargetPortal`), `XPCProtocol` (`XVolumeDaemonProtocol`, `xVolumeDaemonServiceName = "io.wangan.xvolume.daemon"`), and `XVolumeError` (`io.wangan.xvolume.ErrorDomain`, `XVolumeErrorConvertible`).
- **`Sources/iSCSIKit`** & **`Sources/NVMeKit`**: Sibling protocol plugins; both depend ONLY on `XVolumeCore`. `NVMeKit` must never depend on `iSCSIKit`.
  - `HostNQN.swift` derives `"io.wangan.xvolume.hostnqn|<platformUUID>"`.
  - `IQN.swift` derives `"iqn.2026-11.io.wangan.xvolume:<sanitized-hostname>"` (from `Host.current().localizedName ?? "mac"`, capped at RFC 3721's 223-char limit).
- **`Sources/XVolumeFS`**: FSKit-free data path (`LUNStore`, `BackingStore`, `DaemonStore`, `DiskChunkTier`, `VolumeIOOptions`).
- **`Sources/XVolumeDaemon`**: Daemon library (`DaemonCore`, `HostIdentity`, `TargetStore` at `/Library/Application Support/io.wangan.xvolume/targets.json`, `KeychainStore` service `io.wangan.xvolume.credentials`, `ClientAuthorization`, `DextBridge`, `DriverKitSessionManager`, `TargetConfigImporter`); `xvold` is the thin launcher.
- **`Sources/MockTarget`**: Scriptable multi-protocol target used by `IntegrationTests` and `xvol-sim`.
- **Executables**: `xvold`, `xvolctl`, `xvol-sim`, `xvol-fuzz`.
- **`MountpointTag` is `sha256(portal|target|lun)`** and is a compatibility contract.
- **Attach engine preference**: `defaults write io.wangan.xvolume XVolumeImageAttachEngine diskimages2` opts into DiskImages2 on macOS 27.
- **DriverKit integration**: `-DXVOLUME_DRIVERKIT` enables `xvolctl dext` and `DextBridge`; `-DXVOLUME_DRIVERKIT_STANDALONE` enables standalone DriverKit CLI guardrails and `scripts/build-driverkit-standalone.py` (`xVolume DriverKit.app`).

## Invariants CI enforces

- Single `io.wangan.xvolume.daemon.plist` under `apps/` (`apps/xVolumeApp/LaunchDaemons/io.wangan.xvolume.daemon.plist`).
- Daemon plist `Label` matches its filename minus `.plist` (`io.wangan.xvolume.daemon`) and uses `BundleProgram`.
- Every `.plist` in the repo passes `plutil -lint`.
- `apps/xVolume.xcodeproj/project.pbxproj` matches `apps/project.yml` under `SWIFT_DETERMINISTIC_HASHING=1`.
- `NVMeKit` target dependencies equal `['XVolumeCore']`.
- All 3 `swift build` configurations, `swift test --no-parallel`, `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`, `build-app-unsigned.sh`, `verify-app-bundle.sh`, and `scripts/tests/test_*.py` pass.

## Logs

Subsystems: `io.wangan.xvolume`, `io.wangan.xvolume.app`, `io.wangan.xvolume.fsext`:

```sh
/usr/bin/log stream --info --debug --predicate 'subsystem BEGINSWITH "io.wangan.xvolume"'
```
