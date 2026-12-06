<p align="center">
  <img src="icon.png" width="128" height="128" alt="xVolume Icon" />
</p>

<h1 align="center">xVolume</h1>

<p align="center">
  <strong>User-space iSCSI &amp; NVMe/TCP Storage Initiator for macOS 26+</strong>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white" alt="macOS 26+" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white" alt="Swift 6" />
  <img src="https://img.shields.io/badge/Protocols-iSCSI%20%7C%20NVMe%2FTCP-0A84FF" alt="iSCSI & NVMe/TCP" />
  <img src="https://img.shields.io/badge/Backends-DriverKit%20%7C%20FSKit-30D158" alt="DriverKit & FSKit" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache--2.0-blue" alt="Apache-2.0 License" /></a>
</p>

`xVolume` is an Apache-2.0 licensed, user-mode multi-protocol storage initiator for macOS 26+ (Apple Silicon) supporting **iSCSI** and **NVMe/TCP**. Because macOS ships no built-in SAN initiator and legacy kernel extensions (KEXTs) are deprecated, `xVolume` implements both protocol stacks in Swift inside a root daemon (`xvold`) and presents remote LUNs and NVMe namespaces as native local block devices through **DriverKit** or **FSKit** — with zero kernel extensions.

> [!WARNING]
> **Data Safety & Network Security Notice**
> - **Data safety**: This project operates directly at the block-storage layer. Bugs in the initiator, APFS, macOS, network links, or storage targets can cause data loss. **Always test thoroughly on scratch LUNs/namespaces and non-critical hardware before entrusting important data to it.**
> - **Transport security**: Both iSCSI (RFC 7143 specifies no TLS binding) and this NVMe/TCP implementation transmit block traffic over cleartext TCP (NVMe/TCP TLS and DH-HMAC-CHAP are not implemented). **Run `xVolume` on a trusted storage LAN/VLAN or inside an encrypted tunnel (WireGuard / IPsec).** See [docs/security-review-2026-11.md](docs/security-review-2026-11.md).

---

## Key Features

- **Multi-Protocol User-Space Engine**: Full **iSCSI** (RFC 3720 / 7143, SendTargets discovery, EqualLogic-style target redirect, one-way CHAP — with mutual CHAP protocol support in `iSCSIKit`/`xvolctl`, disabled by default in the GUI/daemon for target compatibility — and header/data CRC32C) and **NVMe/TCP** (Discovery controller, I/O queue, deterministic platform-derived Host NQN, CRC32C digests) as strictly decoupled sibling modules.
- **Dual Storage Backends (No KEXT)**:
  - **DriverKit Virtual SCSI HBA (`xVolumeDext`)**: Exposes remote iSCSI LUNs and NVMe/TCP namespaces as native local SCSI disks (`/dev/diskN`) over a shared-memory task ring with event-driven completions, APFS barrier-managed write caching (`SYNCHRONIZE CACHE` + `FUA`), automatic 4 KiB bounce-safe mode on macOS 27.0–27.2 (and 64 KiB Software I/O on macOS 27.3+), and safe pre-detach unmounting. Serves a single active Target 0 slot; additional concurrent volumes automatically fall back to FSKit in Auto mode.
  - **FSKit Filesystem Extension (`xVolumeFSExtension`)**: Sandboxed userspace filesystem extension mounted via `hdiutil` (or opt-in DiskImages2 on macOS 27), requiring no Apple DriverKit approval, supporting an optional session-scoped AES-GCM encrypted local disk read cache (`DiskChunkTier`), and serving as the automatic fallback.
- **High-Throughput, Low-Latency Data Path**: Hardware-accelerated ARM64 NEON PMULL+EOR3 / SSE4.2 CRC32C (with fused single-pass copy+CRC32C), workload-aware adaptive read-ahead and 3-tier sequential-aware caching, zero-copy PDU deframing, pipelined `DirectAsyncSendTransport` TCP framing, and configurable write-through (`FUA`) vs barrier-managed write-back durability.
- **Native macOS App (English & 简体中文)**: Menu-bar & windowed SwiftUI app (`xVolume.app`) with target discovery, Keychain-backed CHAP secrets, network interface pinning, login auto-attach, custom Dock icon plug-in, guided setup & self-healing repair, and non-destructive `targets.json` import.
- **Built-In Testing & Resilience Tooling**: Scriptable multi-protocol target simulator (`xvol-sim`) with fault injection (`crash`, redirects, drops), ASan PDU fuzzer (`xvol-fuzz`), and **1,139** automated tests (**1,122** Swift Testing + **17** Python & C++ ASan+UBSan verification tests).

---

## Storage Backends at a Glance

| Capability | DriverKit Virtual SCSI HBA (`io.wangan.xvolume.dext`) | FSKit Extension (`io.wangan.xvolume.fsext`) |
|---|---|---|
| **Kernel Extension (KEXT)** | None (user-space DriverKit) | None (sandboxed FSKit AppEx) |
| **Native `/dev/diskN` Block Device** | Direct virtual SCSI HBA (single Target 0 slot; extra volumes fall back to FSKit) | Mounted via `hdiutil` / opt-in DiskImages2 (multi-volume) |
| **APFS Write Cache & Barriers** | Native `SYNCHRONIZE CACHE` + CDB `FUA` | Managed via write-through (`FUA`) / backing store flush |
| **Data Plane IPC** | Zero-copy shared-memory task ring | XPC (`XVolumeFS` -> `xvold`) |
| **Apple Signing Requirement** | Requires DriverKit entitlement approval (or team-pinned Apple Development profile; see [docs/driverkit.md](docs/driverkit.md)) | Standard Developer ID signing (no special approval) |
| **Role** | Default when embedded & activated | Default in standard Developer ID builds & automatic fallback |

---

## Architecture

```mermaid
flowchart TD
    App["xVolume.app / xvolctl (SwiftUI & CLI)"] -->|XPC| Daemon["xvold (Root LaunchDaemon)"]
    Daemon --> Core["XVolumeCore + CCRC32C (Transport, Cache, Scheduler)"]
    Core --> iSCSI["iSCSIKit (iSCSI / SCSI)"]
    Core --> NVMe["NVMeKit (NVMe/TCP)"]
    iSCSI -->|TCP| NAS["Remote SAN / NAS Target"]
    NVMe -->|TCP| NAS

    Daemon -->|"Shared-Memory Ring (DriverKit)"| Dext["xVolumeDext (Virtual SCSI HBA)"]
    Dext --> Disk1["/dev/diskN (Native APFS)"]

    Daemon -->|"XPC (FSKit Fallback)"| FSExt["xVolumeFSExtension (FSKit AppEx)"]
    FSExt -->|"hdiutil / DiskImages2"| Disk2["/dev/diskN (APFS / ExFAT)"]
```

### Module Layout

- **`CCRC32C`** — Hardware CRC32C (`arm64` / SSE4.2, 4-way unrolled) with slice-by-8 fallback.
- **`XVolumeCore`** — Protocol-agnostic core: network transport, `BlockStorageEngine`, adaptive read-ahead/chunk cache, I/O scheduler, session primitives, mount helpers, IPC/XPC models, and `XVolumeError`.
- **`iSCSIKit` & `NVMeKit`** — Sibling protocol plugins that depend **only** on `XVolumeCore` (`NVMeKit` has zero dependency on `iSCSIKit`, enforced in CI).
- **`XVolumeFS`** — FSKit-free filesystem data path (`LUNStore`, `BackingStore`, `DaemonStore`, `DiskChunkTier` ephemeral AES-GCM read cache, RMW, chunk cache).
- **`XVolumeDaemon` / `xvold`** — Root LaunchDaemon (`io.wangan.xvolume.daemon`) owning network sockets, Keychain secrets (`io.wangan.xvolume.credentials`), target persistence (`/Library/Application Support/io.wangan.xvolume/targets.json`), target import, and the DriverKit bridge (`DextBridge` / `DriverKitSessionManager`).
- **`xVolumeDext`** — C++ DriverKit virtual SCSI HBA (`IOUserSCSIParallelInterfaceController`) with fail-closed `CopyClientEntitlements()` verification.
- **`xVolume.app`** — Native macOS app (`io.wangan.xvolume`) embedding `xVolumeFSExtension.appex`, `xvold`, `xVolume Dock.docktileplugin`, and optionally `io.wangan.xvolume.dext.dext`.
- **CLI & Test Executables** — `xvolctl` (direct iSCSI / NVMe/TCP / DriverKit CLI & target importer), `xvol-sim` (scriptable multi-protocol target simulator), and `xvol-fuzz` (ASan PDU fuzzer).

---

## Performance Highlights

Measured on **macOS 27.2.1 (Apple Silicon)** over a **2.5 GbE LAN** (~290 MiB/s link ceiling) against the **same NAS**, comparing an APFS volume on `xVolume` DriverKit (`0.9.0 / build 58`, 4 KiB bounce-safe mode) vs macOS built-in SMB:

| Workload | xVolume (DriverKit APFS) | macOS SMB (Same NAS) | Speedup |
|---|---:|---:|---:|
| **Sequential Write** (256 MiB, `F_NOCACHE`) | **226.3 MiB/s** (`fsync` 51.2 ms) | 142.1 MiB/s (`fsync` 591 ms) | **1.6×** |
| **Sequential Read** (256 MiB, `F_NOCACHE`, 1 / 4 streams) | **213.8 / 220.4 MiB/s** (`99.93%` hit, `0.095 ms` avg) | — | Near 2.5 GbE line rate |
| **Random 4 KiB Read** (QD=16) | **11,284 IOPS** (p50 1.32 ms, p99 3.06 ms) | — | — |
| **Random 4 KiB Write** (QD=16) | **5,659 IOPS** (p50 2.66 ms, `fsync` 1.19 ms) | 170 IOPS | **~33×** |
| **Small Files Write** (200 × 32 KiB) | **8,198 files/s** | 3.4 files/s | **~2,400×** |
| **Metadata `stat`** (200 files) | **255k–883k files/s** | ~1,100 files/s | **>230×** |
| **SQLite Transactions** (DELETE / WAL) | **1,604–1,921 tx/s** (DELETE) / **24k–145k tx/s** (WAL) | 1.9 tx/s (WAL unsupported) | **~1,000×** |

> Why is block storage dramatically faster for small files, metadata, and SQLite? Because APFS manages file metadata, directory trees, and WAL journals locally in block space instead of issuing a network round-trip on every POSIX syscall.
>
> **Release Microbenchmarks** (protocol & engine overhead ceiling): hardware CRC32C **37.5–83.7 GiB/s** (fused copy+CRC32C **26.5–57.4 GiB/s**), `BlockStorageEngine` 4 KiB cached read **2.16M IOPS**, NVMe/TCP QD=32 4 KiB **515k–709k IOPS**, `xVolumeDext` C++ lock-free SPSC ring **7.6M–10.4M tasks/s**. See [docs/performance.md](docs/performance.md) for detailed FSKit baseline and bottleneck studies.

---

## Quick Start

### 1. Install & Setup

1. Drag `xVolume.app` to `/Applications` (keep only a single copy on disk so LaunchServices resolves the `xvolume` extension unambiguously).
2. On first launch, follow the guided setup to:
   - Register the background service (`xvold` via `SMAppService`).
   - Activate the DriverKit virtual SCSI extension (when embedded; approve under **System Settings -> General -> Login Items & Extensions -> Driver Extensions**), and/or enable the FSKit extension under **System Settings -> General -> Login Items & Extensions -> File System Extensions**.
3. On macOS 26.x releases where the System Settings toggle does not persist enablement, `xVolume` detects the condition and offers a guided, user-consented repair flow (see [docs/fskit-notes.md](docs/fskit-notes.md)).

### 2. Discover & Attach a Target

Open **Discover**, enter your NAS/SAN portal address, optionally configure CHAP credentials or interface pinning, and click **Discover**. Add the desired LUN or NVMe namespace to **Volumes** and click **Attach** (right-click -> **Edit…** to configure write safety policy, encrypted local read cache, or storage engine).

Using the CLI helpers (FSKit attach/detach, supports both iSCSI and NVMe/TCP):

```bash
# iSCSI LUN
sudo scripts/xvol-attach.sh 192.0.2.10 iqn.2026-11.example.storage:lun0 0
sudo scripts/xvol-detach.sh 192.0.2.10 iqn.2026-11.example.storage:lun0 0

# NVMe/TCP namespace
sudo scripts/xvol-attach.sh 192.0.2.10:4420 nqn.2026-11.example.storage:disk0 1
sudo scripts/xvol-detach.sh 192.0.2.10:4420 nqn.2026-11.example.storage:disk0 1
```

### 3. Import Target Configurations

Import targets from a backed-up or exported `targets.json` read-only without overwriting existing entries:

```bash
swift run xvolctl import-targets --source /path/to/targets.json --dry-run
swift run xvolctl import-targets --source /path/to/targets.json
```

Secrets are never stored in JSON files and are saved exclusively in macOS Keychain (`io.wangan.xvolume.credentials`).

---

## Building & Testing

### Requirements

- **macOS 26.0+** (macOS 27 recommended for full DriverKit / DiskImages2 capabilities)
- **Swift 6.0+** / Xcode (Command Line Tools also supported for SwiftPM & unsigned bundle builds)
- **XcodeGen** (`2.46.0` pinned via `scripts/install-build-tools.sh`) if regenerating `apps/xVolume.xcodeproj`

### Build & Test Commands

```bash
# Build SwiftPM targets (FSKit default / with DriverKit UserClient bridge)
swift build
swift build -Xswiftc -DXVOLUME_DRIVERKIT

# Run full Swift Testing suite (1,122 tests across 4 targets:
# XVolumeCoreTests, iSCSIKitTests, NVMeKitTests, IntegrationTests)
swift test --no-parallel

# Run Python & C++ ASan+UBSan dext verification harness (17 tests)
python3 -m unittest discover -s scripts/tests -p 'test_*.py'

# Build unsigned app bundle & verify bundle structure/entitlements
scripts/build-app-unsigned.sh
scripts/verify-app-bundle.sh build/unsigned/xVolume.app

# 60-second ASan fuzzing of iSCSI & NVMe/TCP PDU decoders
scripts/fuzz.sh 60

# Regenerate Xcode project from apps/project.yml (run from a directory named "xVolume")
cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate && open xVolume.xcodeproj
```

### Testing Without a NAS (`xvol-sim`)

`xvol-sim` provides a built-in multi-protocol target simulator with live fault injection:

```bash
# iSCSI simulator on port 3260 + destructive write verification + simulated power loss
swift run xvol-sim --port 3260 --capacity-mib 1024 &
swift run xvolctl iscsi discover 127.0.0.1
swift run xvolctl iscsi verify 127.0.0.1 --target iqn.2026-11.io.wangan.xvolume.sim:lun0 --write
printf 'crash\n' | nc 127.0.0.1 3262
printf 'quit\n'  | nc 127.0.0.1 3262

# NVMe/TCP simulator on port 4420 (after stopping the iSCSI instance or passing --control-port)
swift run xvol-sim --nvme --capacity-mib 1024 &
swift run xvolctl nvme discover 127.0.0.1
swift run xvolctl nvme verify 127.0.0.1 --subsystem nqn.2026-11.io.wangan.xvolume.sim:disk0 --write
printf 'quit\n'  | nc 127.0.0.1 3262
```

---

## Documentation

| Document | Topic |
|---|---|
| [docs/architecture.md](docs/architecture.md) | System architecture, module boundaries, and DriverKit design lessons |
| [docs/driverkit.md](docs/driverkit.md) | DriverKit virtual SCSI HBA (`xVolumeDext`), transfer modes, authorization, and packaging |
| [docs/fskit-notes.md](docs/fskit-notes.md) | FSKit behavior, workarounds, and debugging notes on macOS 26 & 27 |
| [docs/blockstorage-driverkit-notes.md](docs/blockstorage-driverkit-notes.md) | Evaluation of `BlockStorageDeviceDriverKit` vs `SCSIControllerDriverKit` and FSKit |
| [docs/entitlements.md](docs/entitlements.md) | Signing, provisioning profiles, and Apple entitlement requirements |
| [docs/daemon-registration.md](docs/daemon-registration.md) | `SMAppService` LaunchDaemon registration and lifecycle |
| [docs/performance.md](docs/performance.md) | Detailed FSKit baseline benchmarks and I/O bottleneck studies |
| [docs/queue-depth.md](docs/queue-depth.md) | Queue-depth, adaptive read-ahead, and read-around measurements |
| [docs/write-performance-strategies.md](docs/write-performance-strategies.md) | Write durability, barriers, and caching strategies |
| [docs/resilience.md](docs/resilience.md) | Simulator fault-injection matrix and recovery testing |
| [docs/security-review-2026-11.md](docs/security-review-2026-11.md) | Security audit notes, threat model, and remediation status |
| [docs/test-playbook.md](docs/test-playbook.md) | Full test and verification playbook |
| [docs/vm-setup.md](docs/vm-setup.md) | Throwaway Apple Silicon test VM setup for DriverKit / FSKit development |
| [docs/releasing.md](docs/releasing.md) | Signed DMG release, notarization, and Appcast workflow |
| [docs/open-questions.md](docs/open-questions.md) | Open issues and deferred roadmap items |
| [docs/release-notes/0.9.0.md](docs/release-notes/0.9.0.md) | Release notes for `0.9.0` |

Feature design specs under `docs/design/`: [auto-attach-at-login.md](docs/design/auto-attach-at-login.md) · [interface-pinning.md](docs/design/interface-pinning.md) · [local-disk-cache.md](docs/design/local-disk-cache.md) · [setup-repair.md](docs/design/setup-repair.md)

---

## License

Licensed under the **Apache License 2.0** — see [LICENSE](LICENSE) for details.

### Third-Party Dependencies

| Dependency | License |
|---|---|
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache 2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) (`2.10.1`) | MIT |
