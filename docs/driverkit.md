# xVolume DriverKit Virtual SCSI HBA (`io.wangan.xvolume.dext`)

`xVolume` ships with two storage backends:

- **DriverKit Virtual SCSI HBA (`io.wangan.xvolume.dext`, default when activated)**: Presents remote iSCSI LUNs and NVMe/TCP namespaces as native local SCSI disks through `IOUserSCSIParallelInterfaceController` (`SCSIControllerDriverKit`), enabling native APFS barrier-managed write caching (`SYNCHRONIZE CACHE` + CDB `FUA`) and zero-copy shared-memory task rings between `xVolumeDext` and `xvold`. The virtual HBA exposes a single active Target 0 slot; additional concurrent volumes automatically fall back to FSKit in Auto mode.
- **FSKit Filesystem Extension (`io.wangan.xvolume.fsext`, automatic fallback)**: Sandboxed userspace filesystem extension mounted via `hdiutil` or DiskImages2, requiring no Apple DriverKit approval.

## Architecture & Transfer Modes

1. **macOS / DriverKit 27.3+ (Software I/O)**:
   - Enables `UserSetHBAProperties({kIOPropertySoftwareIOKey: true})` and `UserCopyDataBuffer`.
   - Transfer limits automatically promote to `64 KiB` maximum transfer size, `16` scatter/gather segments, and byte alignment `1`.
2. **macOS 27.0–27.2 (Bounce-Safe 4 KiB Compatibility Mode)**:
   - Automatically selects `kIOMaximumByteCountRead/Write = 4096`, `kIOMaximumSegmentCountRead/Write = 2`, `kIOMinimumSegmentAlignmentByteCountKey = 4096`, `UserGetDMASpecification(alignment = 1)`, and lazy `acquireDataBuffer()` to stay clear of the pre-27.3 kernel DMA/UPL edge cases documented in [feedback-virtual-scsi-wedge.md](feedback-virtual-scsi-wedge.md).
   - Opted in explicitly via `--allow-27-2-databuffer` (`XVOLUME_ALLOW_27_2_DATABUFFER=1` with `XVOLUME_TEAM_PINNED_USERCLIENT=1`).

## Authorization Models

`xVolumeUserClient.cpp` always checks `CopyClientEntitlements()` fail-closed on `Start`, `CopyClientMemoryForType`, and `ExternalMethod`, and enforces a single data-plane owner per dext instance (read-only `kXVolumeUserClientGetStats` remains permitted for monitoring).

| Mode | Build / Signing Flag | Dext Entitlements | Daemon Entitlements |
|---|---|---|---|
| **Production (`userclient-access`)** | `--driverkit-auth production` (default) | `driverkit` + `family.scsicontroller` (forbids `allow-any`) | `driverkit.userclient-access = ["io.wangan.xvolume.dext"]` inside `Contents/Helpers/io.wangan.xvolume.daemon.app` |
| **Team-Pinned (`team-pinned`)** | `--driverkit-auth team-pinned` | `driverkit` + `family.scsicontroller` + `allow-any-userclient-access` + `get-task-allow` (device-bound Apple Development profile only) | Device-bound profile for `<TEAM_ID>.io.wangan.xvolume.daemon`; `xVolumeUserClient` pins exact `team-identifier` + `application-identifier` |

`scripts/verify-app-bundle.sh` enforces strict mutual exclusion between `team-pinned` (`allow-any`) and Developer ID signatures so `allow-any` can never ship in a release build.

## Building & Packaging

### Integrated App Bundle (`xVolume.app`)

```sh
# Unsigned compile and structure check (production auth mode):
scripts/build-app-unsigned.sh --driverkit

# Unsigned compile and structure check (team-pinned mode):
scripts/build-app-unsigned.sh --driverkit-team-pinned --team-id <TEAM_ID> --allow-27-2-databuffer

# Signed local staging and verification (never modifies /Applications):
scripts/stage-and-sign-app.sh \
  --backend driverkit \
  --driverkit-auth team-pinned \
  --allow-27-2-databuffer \
  --team-id <TEAM_ID> \
  --signing-identity <APPLE_DEV_SHA1> \
  --apple-dev-pin-sha1 <APPLE_DEV_SHA1> \
  --profiles-dir "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
  --output-dir build/staged-driverkit

# One-command local build, sign, and deploy to /Applications/xVolume.app:
scripts/deploy-local.sh
```

### Standalone DriverKit CLI Bundle (`xVolume DriverKit.app`)

For isolated DriverKit CLI runs (`xvolctl dext`), `scripts/build-driverkit-standalone.py` packages `xVolumeDextActivator`, `io.wangan.xvolume.dext.dext`, and `Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/MacOS/xvolctl` without modifying `/Applications` or shipping schemes:

```sh
python3 scripts/build-driverkit-standalone.py \
  --out build/driverkit-standalone \
  --team-id <TEAM_ID> \
  --developer-dir /Applications/Xcode.app/Contents/Developer \
  --build-number 58 \
  --allow-27-2-databuffer
```

## Safe Shutdown & Mount Normalization

- **Pre-detach unmount (`DextPreDetachUnmountCoordinator`)**: On detach or signal (`SIGINT`/`SIGTERM`/`SIGHUP`), `xvold` and `xvolctl dext attach` arm Disk Arbitration mount dissent, politely unmount all volumes backed by the controller's BSD whole-disk node, wait for task quiescence, drain the SCSI pump, flush to the target, and only then unpublish Target 0.
- **Mount normalization (`DriverKitVolumeMountNormalizer`)**: Newly mounted APFS/HFS+ volumes on the DriverKit controller are normalized with `noowners` and `noatime` so shared network volumes do not hit host UID mismatches.
- **Safety tests**: Run `swift test --no-parallel --filter "DriverKitControllerTests|DriverKitSessionManagerTests|DextGracefulExitUnmountTests"` and `python3 -m unittest discover -s scripts/tests -p 'test_*.py'`.
