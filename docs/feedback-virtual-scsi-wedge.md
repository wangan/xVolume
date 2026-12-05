# Feedback draft: APFS on a DriverKit virtual SCSI controller wedges the block layer

Draft for Feedback Assistant, alongside the existing **FB23814092**
(single-physical-segment limit for software SCSI controllers). Not yet filed —
filing needs the project owner's account.

**Suggested title:** APFS on an `IOUserSCSIParallelInterfaceController` wedges
the whole block device after the first access; raw I/O to the same device hangs

**Area:** Storage / DriverKit (`SCSIControllerDriverKit`)
**Platform:** macOS 26.6, Apple Silicon VM (UTM, Apple Virtualization), SIP off

---

## Summary

A DriverKit virtual SCSI controller serving a RAM buffer from inside the dext —
no hardware, no network, no storage backend of any kind — wedges the entire
block device the moment a *second* access is made to a mounted APFS volume on
it. After that, all I/O to the device blocks forever, including raw `dd` and
flush ioctls that bypass APFS entirely, and the machine degrades until only a
power cycle recovers it.

The controller is provably healthy throughout: it answers IOKit calls in 0 ms
and its own counters show every task it was handed completed exactly once, with
nothing outstanding.

The same driver serves ExFAT indefinitely without trouble, and APFS on an
`hdiutil` RAM disk is fine. It takes APFS **and** this driver together.

## Reproducer

Self-contained; no target, daemon, or network required.

1. Build the dext with `XVOLUME_DEXT_RAM_DISK 1` (serves a 512 MiB RAM buffer
   from the dext's own memory; every SCSI command is answered inline and no task
   is ever queued to anything else).
2. `newfs_apfs -v ramDiskTest /dev/diskN`
3. `mount_apfs /dev/diskNsM /Users/<you>/mnt` — deliberately **outside**
   `/Volumes`, so no system daemon touches the volume and the sequence is
   deterministic.
4. Touch the volume twice, e.g. `ls -a /Users/<you>/mnt` then
   `stat /Users/<you>/mnt`.

`scripts/vm-ramdisk-apfs.sh` in this repo automates exactly that and takes
`FS=apfs|exfat|exfat-part`.

**Observed:** the first access completes; the second blocks forever. So does a
subsequent `dd if=/dev/rdiskN bs=4096 count=1`. The order does not matter —
running `stat` first and `ls` second gives the same result with the roles
swapped, so it is positional, not operation-specific.

**Expected:** both accesses complete, as they do for ExFAT on the same driver
and for APFS on an `hdiutil` RAM disk.

## What distinguishes the failing configuration

| configuration | result |
|---|---|
| APFS on this driver (RAM buffer, 512-byte blocks, no daemon) | **wedges** |
| APFS on this driver (iSCSI-backed, 4096-byte blocks) | **wedges** |
| APFS on an `hdiutil` RAM disk | works |
| ExFAT on this driver, whole disk | works |
| ExFAT on this driver, GPT slice (same media nesting as APFS) | works |

## Evidence that the controller is not the stalled party

Captured during a wedge, with `getattr`, raw `dd` and a flush ioctl all blocked:

- A user-client open, a 16 MiB memory map, and an `ExternalMethod` dispatch to
  the dext each return in **0 ms**. A control against an unrelated service
  (`IOHIDSystem`) confirms IOKit itself is live.
- The dext's counters, read through that `ExternalMethod` rather than via
  logging: `parked=1372 fetched=1372 completed=1372 inflight=0`,
  `wdFail=0 aborted=0`, and a watchdog tick that is still advancing.
- No task-management function was ever issued to the controller
  (`cAborted == 0`), so the stack is not waiting on an abort either.

SCSI opcode histograms from the identical RAM-backed disk:

```
APFS  (wedges)  324 write  94 read  16 TUR  7 flush   total 441
ExFAT (works)   273 write  30 read  18 TUR  1 flush   total 322
```

Largest request is 16 KiB against an advertised single 64 KiB segment, so
nothing is being split or truncated.

## Ruled out by controlled test

Each of these was implemented or configured and re-tested; none changes the
outcome:

- **Barriers/flushes** — with `WCE=0` the daemon logs *zero* flushes and the
  wedge is unchanged.
- **Queue depth / re-entrancy** — `UserReportMaximumTaskCount = 1`, so at most
  one task is outstanding and the family cannot re-enter the controller mid
  completion. Still wedges.
- **UNMAP support** — every working configuration reports
  `DKIOCGETFEATURES` with unmap set while this device reported 0. Implementing
  VPD pages 0xB0/0xB2, `LBPME`, and `UNMAP` moved it to `0x10 [unmap]`
  (verified with `tools/dkflush.c`). Still wedges.
- **Command volume** — ExFAT pushes 303 data commands through the same driver
  without trouble.
- **Nested media** — ExFAT on a GPT slice, one `IOMedia` layer down exactly as
  APFS's container is, works.
- **Power management** — the framework declares no power callbacks.
- Short transfers, byte counts, completion accounting, media re-probe.

## Diagnostic difficulty worth flagging

Once the wedge occurs, every tool that could identify the blocked thread hangs
as well: `spindump`, `log show`, `ps`, `pgrep`, `sample`, and `ioreg -l`.
Controls matter here — `sample` hangs on an unrelated `sleep` process, and
`ioreg -l` hangs on `IOHIDSystem`, so neither hang says anything about storage.
The only channels that survive are a plain IOKit lookup/open/`ExternalMethod`
and output that crosses an ssh connection before the machine degrades.

That is itself part of the report: a driver-visible stall in this path is
currently very hard to diagnose from user space.

## What would help

A way to see which kernel thread holds the block-layer lock during the stall —
or confirmation of what `IOBlockStorageDriver` / `IOSCSIParallelFamily` expects
from a controller that this one is not providing, given that it completes every
task it is handed and continues to service IOKit requests normally.

---

## Addendum (2026-11-11): Exact `macOS 27.2` (`26B123`) `kernelcache` Root Cause & `alloc_io_buf (2)` Panic Chain

Static disassembly of `com.apple.iokit.IOSCSIParallelFamily`, `com.apple.iokit.IOStorageFamily`, and `com.apple.iokit.IOSCSIBlockCommandsDevice` in the `macOS 27.2` (`xnu-13432.41.4~25/RELEASE_ARM64_T8152`) boot `kernelcache` — paired with symbolication of `panic-full-2026-11-11-131302.0002.panic` — establishes the exact four-stage kernel mechanism (summarized from the local bare-metal forensics capture):

1. **`IOMapper` split mismatch (`fMapper == NULL` vs `IOMapper::gSystem != NULL`)**:
   - `IOUserSCSIParallelInterfaceController::InitializeController` (`0xfffffe000b0476f0`) queries `IOMapper::copyMapperForDeviceWithIndex(provider, 0)` on `IOUserResources` (which has no `"iommu-parent"`), storing `fMapper = NULL` on every `SCSIParallelTask` (`IODMACommand`).
   - Meanwhile, `IOBlockStorageDriver::breakUpRequest` -> `IOBreaker::getBreakSize` (`0xfffffe000b0a543c..0xfffffe000b0a5448`) checks the **global** `IOMapper::gSystem` (NON-NULL on Apple Silicon due to the system DART IOMMU) instead of the controller's mapper, coalescing discontiguous `16 KiB` UBC `upl_t` pages into segment `#1` up to `65536 B` without splitting.
2. **`IODMACommand::prepare` skips bounce-buffering**:
   - Because `UserGetDMASpecification` reports `alignment = 1` (`fAlignMask = 0`) and `numAddressBits = 64` with `fMapper = NULL`, `IODMACommand::prepare` (`0xfffffe0007bf8004`) takes the direct fast path without allocating a contiguous bounce buffer.
3. **Silent pre-IORPC failure inside `IOUserSCSIParallelInterfaceController::ProcessParallelTask` (`0xfffffe000b03c96c..0xfffffe000b03c97c`)**:
   - `task->genIOVMSegments(&offset, &seg, &numSegments)` (`numSegments = 1`) returns only the first `16 KiB` physical page (`seg.fLength = 16384 < reqCount`), jumping to `0xfffffe000b03cad4` (`serviceResponse = 1 = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE`) **before** `UserProcessParallelTask` (`0xfffffe000b03ca80`) is ever invoked — explaining why `xVolumeDext` remains 100% idle (`inflight = 0`) while unmounted `fsck_apfs -n` (`<= 16 KiB` contiguous userland buffers) passes `11,453` tasks.
4. **Tight kernel retry storm withholding `buf_biodone` -> global `alloc_io_buf (2)` exhaustion**:
   - `IOBlockStorageServices::AsyncReadWriteComplete` (`0xfffffe000b0055a8..0xfffffe000b005670`) maps `serviceResponse = 1` to `0xe00002ca`, withholds `IOStorage::complete` (`buf_biodone`), and spawns `_kernel_thread_start(IOBlockStorageServicesError, ctx)` to immediately re-submit the identical unsplit `IOMemoryDescriptor`. Concurrent VFS cluster writes (`mds_stores`, `sync`, `logd`) exhaust all `16,384` global `buf_t` headers in `_buf_clone` -> `alloc_io_buf` (`[0, 16604820]` = `&need_iobuf`, `"alloc_io_buf (2)"`), triggering a `watchdogd` panic 120 seconds after `logd` blocks.
   - `kIOPropertySoftwareIOKey` (`"Software IO"`) and `UserCopyDataBuffer` are completely absent from `27.2` (`26B123`) and require `macOS / DriverKit 27.3`.
   - **Production source fix (`build 5`)**: `SelectControllerTransferLimits(softwareIOEnabled)` (`apps/xVolumeDext/TaskDataBufferLifetime.h`, `apps/xVolumeDext/xVolumeDext.cpp`, `apps/Shared/xVolumeUserClientShared.h`) now automatically selects `maxSegmentBytes = 4096`, `dmaAlignmentBytes = 4096` (`fAlignMask = 0xfff`), `kIOMinimumHBADataAlignmentMaskKey = 0xfffffffffffff000ULL`, `SetProperties(kIOMaximumByteCountReadKey/WriteKey = 4096)` (since `UserReportHBAConstraints` ignores byte-count keys), matching `UserGetDMASpecification` and VPD `0xB0` (`ComputeVPDBlockLimitsMaxBlocks`), plus lazy `acquireDataBuffer()` so non-data and rejected commands never invoke `UserGetDataBuffer`/`UserCopyDataBuffer`. When `27.3+` `UserSetHBAProperties({kIOPropertySoftwareIOKey: true})` succeeds, the controller automatically promotes to `65536 B` + `alignment = 1`.

---

## Addendum 2 (2026-11-12): Three Additional XNU / `IOSCSIParallelFamily` Kernel Traps Discovered & Bare-Metal Verified (`build 6..11-r3`)

End-to-end bare-metal testing on `macOS 27.2 (26B123)` uncovered three further XNU / `IOSCSIParallelFamily` interactions that must be reported alongside **FB23814092** / **FB24326124**, all resolved and live-verified across mounted APFS workloads (`0` panics, `0` `wdFail`, `0` `truncated`):

1. **`UserGetDMASpecification(alignment = 4096)` + `UserGetDataBuffer` whole-page bounce zero-clobber (`build 6`)**:
   - When `UserGetDMASpecification` sets `alignment = 4096` (`fAlignMask = 0xfff`), sub-page `512 B` partition/GPT reads allocate a `4096 B` `IODMACommand::fCopyMD` bounce buffer, while `UserGetDataBuffer_Impl` binds the unbounced `task->GetDataBuffer()` descriptor, returning zeroed bounce bytes to `IOMedia`. Fix: keep `UserGetDMASpecification(..., *alignment = 1)` (`fAlignMask = 0`) and enforce `4096 B` alignment at the VFS layer instead.
2. **VFS `_cluster_read_direct` `+0x20` unaligned UPL wiring (`build 7`)**:
   - `_cluster_is_direct_read` (`0xfffffe00075f58c8`) checks only `(user_iov_base & 3) == 0`. With `kIOMinimumSegmentAlignmentByteCountKey = 1` (`mp->mnt_alignmentmask = 0`), `F_NOCACHE` reads into `libmalloc` buffers with a `32 B` header (such as CPython `PyBytesObject` at `page_base + 0x20`) wire discontiguous `16 KiB` userspace pages directly into a UPL; every 4th `4096 B` stage (`[0x3020..0x4020)`) straddles a `16 KiB` page boundary (`seg0 = 4064 B`, `seg1 = 32 B`), gets rejected in-kernel by `ProcessParallelTask`, and leaks global `io_buf` headers. Fix: publish `kIOMinimumSegmentAlignmentByteCountKey = 4096` (`mp->mnt_alignmentmask = 0xfff`), routing misaligned direct I/O cleanly through `16 KiB`-aligned kernel UBC pages while `IOBreaker` leaves `512 B` partition reads unsplit.
3. **XNU `cluster_io` unsigned `b.hs` zero-byte infinite loop when `kIOMaximumSegmentCount{Read,Write} == 1` (`build 8`)**:
   - In XNU `cluster_io` (`0xfffffe00075f1bd8..0x075f21d4`), `max_size` is rounded up to `PAGE_SIZE = 16,384` even when `mnt_maxreadcnt = 4096`. Whenever an APFS file contains a non-`16 KiB`-multiple (`4/8/12 KiB`) extent, `upl_offset` advances to a non-zero sub-page offset `w20 in {0x1000, 0x2000, 0x3000}`. If the next extent has length `>= 16,384` (`x26 = 16,384`), it spans `num_pages = 2` pages. Against `mnt_segreadcnt = 1`, `subs w26, w26, w8` computes `16384 - 16384 = 0` (`C=1, Z=1`), and **`b.hs 0xfffffe00075f2424` (unsigned `>=` instead of `b.hi` `> 0`)** branches with `w26 = 0` to `_alloc_io_buf`, spinning inside the kernel allocating all `10,240` global `io_buf` headers in milliseconds without issuing a single task to DriverKit!
   - **Fix (`build 9..11`)**: Set `kIOMaximumSegmentCountReadKey = kIOMaximumSegmentCountWriteKey = 2` on `< 27.3` (and `16 >= (65536/16384)+1` on `27.3+` Software I/O). Because `IOBreaker::getBreakSize` (`0xfffffe000b0a55bc`) still unconditionally clamps every task to `min(maxBlockCount * blockSize, maxByteCount) = 4096 B`, every `4096 B`-aligned stage fits inside one `16 KiB` page (`numSegments = 1`) while `S >= 2` guarantees `w26 > 0` in `cluster_io`.
4. **Transient `AppleAPFSContainerScheme::probe` `kalloc.1536` page-straddling read (`build 11-r3`)**:
   - During container probe on a `512 B`-sector LUN, `AppleAPFSContainerScheme::probe` occasionally issues a `1536 B` (`3 × 512 B`) read backed by a `kalloc.1536` buffer whose `16,384 mod 1536 != 0` slab allocation straddles a `16 KiB` physical page (`Errors (Read) = 1`, `APFS (None)`). Because `build 11` uses HBA-managed dynamic `TargetForID(0)` / `DestroyTargetForID(0)` over `"AuxiliaryQueue"`, `DriverKitPumpCoordinator` cleanly drains active tasks, calls `DestroyTargetForID(0)`, and republishes `Target 0` when `!settled.sawAPFSContainer`.
