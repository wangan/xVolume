<p align="center">
  <img src="icon.png" width="128" height="128" alt="xVolume 图标" />
</p>

<h1 align="center">xVolume</h1>

<p align="center">
  <strong>面向 macOS 26+ 的用户态 iSCSI 与 NVMe/TCP 存储发起端</strong>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white" alt="macOS 26+" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white" alt="Swift 6" />
  <img src="https://img.shields.io/badge/Protocols-iSCSI%20%7C%20NVMe%2FTCP-0A84FF" alt="iSCSI 与 NVMe/TCP" />
  <img src="https://img.shields.io/badge/Backends-DriverKit%20%7C%20FSKit-30D158" alt="DriverKit 与 FSKit" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache--2.0-blue" alt="Apache-2.0 协议" /></a>
</p>

`xVolume` 是一款基于 Apache-2.0 协议开源的 macOS 26+（Apple Silicon）用户态多协议存储发起端，同时支持 **iSCSI** 与 **NVMe/TCP**。由于 macOS 未内置 SAN 存储发起端且传统内核扩展（KEXT）已被弃用，`xVolume` 将完整协议栈以 Swift 实现在后台守护进程（`xvold`）中，并通过 **DriverKit** 或 **FSKit** 将远程 LUN 与 NVMe 命名空间映射为本地块设备——全程零内核扩展。

> [!WARNING]
> **数据安全与网络安全提示**
> - **数据安全**：本项目直接处理块级数据存储。发起端、APFS、macOS、网络链路或存储目标端中的任何缺陷均可能导致数据丢失。**在用于重要数据之前，请务必先在测试用 LUN / 命名空间与非关键硬件上充分验证。**
> - **传输安全**：iSCSI（RFC 7143 未定义 TLS 绑定）与当前 NVMe/TCP 实现均使用明文 TCP 传输块数据（尚未实现 NVMe/TCP TLS 与 DH-HMAC-CHAP）。**请在受信任的存储局域网 / VLAN 内使用，或通过 WireGuard / IPsec 等加密隧道承载。** 详见 [docs/security-review-2026-11.md](docs/security-review-2026-11.md)。

---

## 核心特性

- **双协议用户态引擎**：完整支持 **iSCSI**（RFC 3720 / 7143、SendTargets 发现、EqualLogic 风格重定向、单向 CHAP——协议层 `iSCSIKit` 与 `xvolctl` 亦支持双向 CHAP，因目标端兼容性在 GUI/守护进程中默认关闭——以及 Header/Data CRC32C 校验）和 **NVMe/TCP**（Discovery 控制器、I/O 队列、基于平台 UUID 派生的确定性 Host NQN、CRC32C 摘要），两者作为严格解耦的平行协议模块运行。
- **双存储后端（零 KEXT）**：
  - **DriverKit 虚拟 SCSI HBA（`xVolumeDext`）**：通过零拷贝共享内存任务环与事件驱动完成通知，将远程 iSCSI LUN 与 NVMe/TCP 命名空间直接呈现为原生本地 SCSI 磁盘（`/dev/diskN`），完整支持 APFS 屏障写缓存（`SYNCHRONIZE CACHE` + `FUA`）、macOS 27.0–27.2 4 KiB 兼容模式（27.3+ 自动升级至 64 KiB Software I/O）及卸载前安全退出机制。虚拟 HBA 提供单个活跃 Target 0 槽位，Auto 模式下同时挂载的其余卷将自动回退至 FSKit。
  - **FSKit 文件系统扩展（`xVolumeFSExtension`）**：运行在沙盒中的用户态文件系统扩展，经由 `hdiutil`（或在 macOS 27 上可选 DiskImages2）挂载，无需 Apple DriverKit 特殊权限审批，支持可选的会话级 AES-GCM 加密本地磁盘读缓存（`DiskChunkTier`），并作为自动回退后端。
- **高吞吐低延迟 I/O 引擎**：硬件加速 ARM64 NEON PMULL+EOR3 / SSE4.2 CRC32C（支持单遍融合 copy+CRC32C）、面向工作负载的自适应预读与三层顺序感知缓存、零拷贝 PDU 拆帧、流水线 `DirectAsyncSendTransport` TCP 发送，以及可配置的直写（`FUA`）与屏障写回（Write-Back）持久化模式。
- **原生 macOS 应用（支持英文与简体中文）**：菜单栏与窗口双形态 SwiftUI 应用（`xVolume.app`），提供目标发现、系统钥匙串（Keychain）CHAP 密钥托管、网卡绑定（Interface Pinning）、登录自动挂载、自定义 Dock 图标插件、引导式安装/自修复以及无损 `targets.json` 导入。
- **完备的测试与容错工具链**：内置可编程多协议模拟器（`xvol-sim`，支持模拟断电 `crash`、重定向与丢包）、ASan 协议模糊测试器（`xvol-fuzz`），以及 **1,139** 项自动化测试（**1,122** 项 Swift Testing + **17** 项 Python / C++ ASan+UBSan 测试）。

---

## 存储后端对比

| 能力维度 | DriverKit 虚拟 SCSI HBA（`io.wangan.xvolume.dext`） | FSKit 文件系统扩展（`io.wangan.xvolume.fsext`） |
|---|---|---|
| **内核扩展（KEXT）** | 无（用户态 DriverKit） | 无（沙盒 FSKit AppEx） |
| **原生 `/dev/diskN` 块设备** | 直接呈现为虚拟 SCSI HBA 磁盘（单 Target 0 槽位，其余并发卷自动回退至 FSKit） | 经由 `hdiutil` / 可选 DiskImages2 挂载（支持多卷并发） |
| **APFS 写缓存与屏障** | 原生支持 `SYNCHRONIZE CACHE` + CDB `FUA` | 经由直写（`FUA`）与后端存储刷盘控制 |
| **数据面通信** | 零拷贝共享内存任务环 | XPC（`XVolumeFS` -> `xvold`） |
| **Apple 签名权限要求** | 需 Apple DriverKit 权限审批（或团队绑定 Apple Development Profile，见 [docs/driverkit.md](docs/driverkit.md)） | 标准 Developer ID 签名即可，无需额外审批 |
| **定位** | 打包并激活后的默认首选后端 | 标准发行版默认后端及自动回退后端 |

---

## 系统架构

```mermaid
flowchart TD
    App["xVolume.app / xvolctl (SwiftUI 与 CLI)"] -->|XPC| Daemon["xvold (Root LaunchDaemon)"]
    Daemon --> Core["XVolumeCore + CCRC32C (传输 / 缓存 / 调度)"]
    Core --> iSCSI["iSCSIKit (iSCSI / SCSI)"]
    Core --> NVMe["NVMeKit (NVMe/TCP)"]
    iSCSI -->|TCP| NAS["远程 SAN / NAS 存储目标"]
    NVMe -->|TCP| NAS

    Daemon -->|"共享内存任务环 (DriverKit)"| Dext["xVolumeDext (虚拟 SCSI HBA)"]
    Dext --> Disk1["/dev/diskN (原生 APFS)"]

    Daemon -->|"XPC (FSKit 回退)"| FSExt["xVolumeFSExtension (FSKit AppEx)"]
    FSExt -->|"hdiutil / DiskImages2"| Disk2["/dev/diskN (APFS / ExFAT)"]
```

### 模块划分

- **`CCRC32C`** — 硬件 CRC32C 指令实现（`arm64` / SSE4.2 4 路展开），带 slice-by-8 软件回退。
- **`XVolumeCore`** — 协议无关核心层：网络传输、`BlockStorageEngine`、自适应预读与分块缓存、I/O 调度、会话原语、挂载辅助、IPC/XPC 数据模型及 `XVolumeError`。
- **`iSCSIKit` 与 `NVMeKit`** — 平行协议插件，均**仅**依赖 `XVolumeCore`（`NVMeKit` 对 `iSCSIKit` 零依赖，并在 CI 中强制校验）。
- **`XVolumeFS`** — 脱离 FSKit 的文件系统数据通路（`LUNStore`、`BackingStore`、`DaemonStore`、`DiskChunkTier` 临时 AES-GCM 读缓存、读改写、分块缓存）。
- **`XVolumeDaemon` / `xvold`** — Root LaunchDaemon（`io.wangan.xvolume.daemon`），负责网络连接、钥匙串密钥（`io.wangan.xvolume.credentials`）、目标持久化（`/Library/Application Support/io.wangan.xvolume/targets.json`）、配置导入及 DriverKit 桥接（`DextBridge` / `DriverKitSessionManager`）。
- **`xVolumeDext`** — C++ DriverKit 虚拟 SCSI HBA（`IOUserSCSIParallelInterfaceController`），内置默认拒绝（fail-closed）的 `CopyClientEntitlements()` 客户端权限校验。
- **`xVolume.app`** — 原生 macOS 应用（`io.wangan.xvolume`），内嵌 `xVolumeFSExtension.appex`、`xvold`、`xVolume Dock.docktileplugin`，并支持按需打包 `io.wangan.xvolume.dext.dext`。
- **命令行与测试工具** — `xvolctl`（iSCSI / NVMe/TCP / DriverKit 控制与配置导入 CLI）、`xvol-sim`（可编程多协议模拟器）与 `xvol-fuzz`（ASan PDU 模糊测试器）。

---

## 实测性能表现

测试环境：**macOS 27.2.1（Apple Silicon）**，**2.5 GbE 局域网**（链路理论上限约 290 MiB/s），连接**同一台 NAS**，对比 `xVolume` DriverKit（`0.9.0 / build 58`，4 KiB 兼容模式 + APFS 卷）与 macOS 原生 SMB 挂载：

| 测试场景 | xVolume（DriverKit APFS） | macOS SMB（同台 NAS） | 性能提升 |
|---|---:|---:|---:|
| **顺序写入**（256 MiB，`F_NOCACHE`） | **226.3 MiB/s**（`fsync` 51.2 ms） | 142.1 MiB/s（`fsync` 591 ms） | **1.6×** |
| **顺序读取**（256 MiB，`F_NOCACHE`，单流 / 4 流） | **213.8 / 220.4 MiB/s**（命中 `99.93%`，均延 `0.095 ms`） | — | 接近 2.5 GbE 跑满 |
| **4 KiB 随机读**（QD=16） | **11,284 IOPS**（p50 1.32 ms，p99 3.06 ms） | — | — |
| **4 KiB 随机写**（QD=16） | **5,659 IOPS**（p50 2.66 ms，`fsync` 1.19 ms） | 170 IOPS | **约 33×** |
| **小文件创建与写入**（200 × 32 KiB） | **8,198 files/s** | 3.4 files/s | **约 2,400×** |
| **元数据 `stat`**（200 文件） | **255k–883k files/s** | 约 1,100 files/s | **>230×** |
| **SQLite 事务**（DELETE / WAL） | **1,604–1,921 tx/s**（DELETE）/ **24k–145k tx/s**（WAL） | 1.9 tx/s（不支持 WAL） | **约 1,000×** |

> 为什么小文件、元数据与 SQLite 性能差距如此悬殊？因为块级存储由本地 APFS 直接管理目录树、元数据与 WAL 日志，无需像 SMB 那样每次 POSIX 系统调用都产生网络往返。
>
> **Release 微基准上限**：硬件 CRC32C **37.5–83.7 GiB/s**（融合 copy+CRC32C **26.5–57.4 GiB/s**）、`BlockStorageEngine` 4 KiB 缓存读 **2.16M IOPS**、NVMe/TCP QD=32 4 KiB **515k–709k IOPS**、`xVolumeDext` C++ 无锁 SPSC 任务环 **7.6M–10.4M tasks/s**。FSKit 历史基线与瓶颈分析详见 [docs/performance.md](docs/performance.md)。

---

## 快速开始

### 1. 安装与初始化

1. 将 `xVolume.app` 拖入 `/Applications`（请在磁盘上仅保留一份副本，以确保 LaunchServices 唯一解析 `xvolume` 扩展）。
2. 首次启动后，按引导界面完成以下步骤：
   - 注册后台守护服务（通过 `SMAppService` 注册 `xvold`）。
   - 若内嵌了 DriverKit 扩展，点击启用虚拟 SCSI 驱动（并在 **系统设置 -> 通用 -> 登录项与扩展 -> 驱动程序扩展** 中允许）；同时可在 **系统设置 -> 通用 -> 登录项与扩展 -> 文件系统扩展** 中启用 FSKit 扩展。
3. 在部分 macOS 26.x 版本中，若系统设置开关无法持久化启用状态，`xVolume` 会自动识别并提供经用户确认的安全修复流程（详见 [docs/fskit-notes.md](docs/fskit-notes.md)）。

### 2. 发现并挂载存储目标

打开 **发现设备**，输入 NAS / SAN 主机地址，按需配置 CHAP 认证或绑定指定网卡后点击 **发现**。将发现的 LUN 或 NVMe 命名空间加入 **存储卷** 列表，点击 **挂载** 即可挂载（右键存储卷 -> **编辑…** 可配置落盘策略、本地加密读缓存与存储引擎）。

命令行挂载/卸载（FSKit 辅助脚本，同时支持 iSCSI 与 NVMe/TCP）：

```bash
# iSCSI LUN
sudo scripts/xvol-attach.sh 192.0.2.10 iqn.2026-11.example.storage:lun0 0
sudo scripts/xvol-detach.sh 192.0.2.10 iqn.2026-11.example.storage:lun0 0

# NVMe/TCP 命名空间
sudo scripts/xvol-attach.sh 192.0.2.10:4420 nqn.2026-11.example.storage:disk0 1
sudo scripts/xvol-detach.sh 192.0.2.10:4420 nqn.2026-11.example.storage:disk0 1
```

### 3. 导入目标配置

可从备份或导出的 `targets.json` 中只读导入目标配置，不会覆盖已存在的 `xVolume` 条目：

```bash
swift run xvolctl import-targets --source /path/to/targets.json --dry-run
swift run xvolctl import-targets --source /path/to/targets.json
```

JSON 配置文件绝不保存明文密钥，所有 CHAP 密钥均托管在 macOS 系统钥匙串（`io.wangan.xvolume.credentials`）中。

---

## 构建与测试

### 环境要求

- **macOS 26.0+**（推荐 macOS 27 以获得完整 DriverKit 与 DiskImages2 特性）
- **Swift 6.0+** / Xcode（纯 SwiftPM 与未签名 App 构建亦支持 Command Line Tools）
- 如需重新生成 `apps/xVolume.xcodeproj`，需安装 **XcodeGen**（锁定版本 `2.46.0`，可通过 `scripts/install-build-tools.sh` 安装）

### 常用开发与验证命令

```bash
# 编译 SwiftPM 目标（默认 FSKit / 启用 DriverKit UserClient 桥接）
swift build
swift build -Xswiftc -DXVOLUME_DRIVERKIT

# 运行全量 Swift Testing 测试套件（共 1,122 项测试，覆盖 4 个测试目标：
# XVolumeCoreTests、iSCSIKitTests、NVMeKitTests、IntegrationTests）
swift test --no-parallel

# 运行 Python 与 C++ ASan+UBSan dext 验证测试（17 项）
python3 -m unittest discover -s scripts/tests -p 'test_*.py'

# 构建未签名 App 包并校验包结构与权限声明
scripts/build-app-unsigned.sh
scripts/verify-app-bundle.sh build/unsigned/xVolume.app

# 对 iSCSI 与 NVMe/TCP PDU 解码器执行 60 秒 ASan 模糊测试
scripts/fuzz.sh 60

# 从 apps/project.yml 重新生成 Xcode 工程（需在名为 "xVolume" 的目录中执行）
cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate && open xVolume.xcodeproj
```

### 无 NAS 本地模拟测试（`xvol-sim`）

仓库内置多协议目标模拟器 `xvol-sim`，可直接进行端到端读写与故障注入测试：

```bash
# 启动 iSCSI 模拟器（3260 端口）+ 破坏性读写校验 + 模拟目标端掉电
swift run xvol-sim --port 3260 --capacity-mib 1024 &
swift run xvolctl iscsi discover 127.0.0.1
swift run xvolctl iscsi verify 127.0.0.1 --target iqn.2026-11.io.wangan.xvolume.sim:lun0 --write
printf 'crash\n' | nc 127.0.0.1 3262
printf 'quit\n'  | nc 127.0.0.1 3262

# 启动 NVMe/TCP 模拟器（4420 端口，需先停止前一个实例或指定 --control-port）
swift run xvol-sim --nvme --capacity-mib 1024 &
swift run xvolctl nvme discover 127.0.0.1
swift run xvolctl nvme verify 127.0.0.1 --subsystem nqn.2026-11.io.wangan.xvolume.sim:disk0 --write
printf 'quit\n'  | nc 127.0.0.1 3262
```

---

## 技术文档索引

仓库内深度设计文档与测试记录（英文）：

| 文档 | 内容说明 |
|---|---|
| [docs/architecture.md](docs/architecture.md) | 系统架构、模块边界与 DriverKit 实践经验 |
| [docs/driverkit.md](docs/driverkit.md) | DriverKit 虚拟 SCSI HBA（`xVolumeDext`）、传输模式、鉴权与打包说明 |
| [docs/fskit-notes.md](docs/fskit-notes.md) | macOS 26 / 27 下的 FSKit 行为与排障笔记 |
| [docs/blockstorage-driverkit-notes.md](docs/blockstorage-driverkit-notes.md) | `BlockStorageDeviceDriverKit` 与 `SCSIControllerDriverKit` / FSKit 方案评估 |
| [docs/entitlements.md](docs/entitlements.md) | 签名、描述文件与 Apple 权限申请说明 |
| [docs/daemon-registration.md](docs/daemon-registration.md) | `SMAppService` LaunchDaemon 注册与生命周期 |
| [docs/performance.md](docs/performance.md) | 详细 FSKit 性能基线与 I/O 瓶颈研究 |
| [docs/queue-depth.md](docs/queue-depth.md) | 队列深度、自适应预读与 Read-Around 测量分析 |
| [docs/write-performance-strategies.md](docs/write-performance-strategies.md) | 写持久化、屏障与缓存策略分析 |
| [docs/resilience.md](docs/resilience.md) | 模拟器故障注入矩阵与恢复测试 |
| [docs/security-review-2026-11.md](docs/security-review-2026-11.md) | 安全评审记录、威胁模型与修复状态 |
| [docs/test-playbook.md](docs/test-playbook.md) | 完整测试与发布验证手册 |
| [docs/vm-setup.md](docs/vm-setup.md) | 面向 DriverKit / FSKit 开发的 Apple Silicon 测试虚拟机配置 |
| [docs/releasing.md](docs/releasing.md) | 签名 DMG、公证与 Appcast 发布流程 |
| [docs/open-questions.md](docs/open-questions.md) | 待决问题与后续路线图 |
| [docs/release-notes/0.9.0.md](docs/release-notes/0.9.0.md) | `0.9.0` 版本发布说明 |

功能设计规格（`docs/design/`）：[auto-attach-at-login.md](docs/design/auto-attach-at-login.md) · [interface-pinning.md](docs/design/interface-pinning.md) · [local-disk-cache.md](docs/design/local-disk-cache.md) · [setup-repair.md](docs/design/setup-repair.md)

---

## 开源协议

本项目基于 **Apache License 2.0** 协议发布，详情请参阅 [LICENSE](LICENSE)。

### 第三方依赖

| 依赖库 | 开源协议 |
|---|---|
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache 2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) (`2.10.1`) | MIT |
