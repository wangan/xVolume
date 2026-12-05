//
//  xVolumeDext.cpp
//  Implementation of the virtual xVolume SCSI HBA dext.
//
//  Implements the DriverKit SCSI controller contract (SCSIControllerDriverKit)
//  paired with the shared-arena xVolumeUserClient bridge to userspace (xvold /
//  DextBridge). Transfer limits adapt to runtime Software I/O availability
//  (64 KiB on macOS/DriverKit 27.3+; 4 KiB bounce-safe mode on < 27.3) — see
//  docs/architecture.md and docs/driverkit.md.
//

#include <os/log.h>
#include <time.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOTimerDispatchSource.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOKitKeys.h>
#include <DriverKit/IOReturn.h>
#include <DriverKit/IOUserClient.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/OSAction.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSNumber.h>
#include <Availability.h>
#include <SCSIControllerDriverKit/IOUserSCSIParallelInterfaceController.h>

#include "xVolumeDext.h"
#include "xVolumeUserClientShared.h"
#include "TaskDataBufferLifetime.h"

// macOS/DriverKit 27.3 introduces the supported software-controller path and
// UserCopyDataBuffer (+1 ownership). UserGetDataBuffer has an Apple-confirmed
// leak (FB24326124) and is deliberately NOT a fallback in shipping or default
// DriverKit builds. Older SDKs can build the control/authorization path,
// and only an explicit team-pinned DriverKit build opting into
// XVOLUME_ALLOW_27_2_DATABUFFER=1 enables UserGetDataBuffer
// for controlled macOS 27.0–27.2 operation with post-completion release ordering.
#if defined(__DRIVERKIT_27_3) && __DRIVERKIT_VERSION_MAX_ALLOWED >= __DRIVERKIT_27_3
#define XVOLUME_HAS_COPY_DATA_BUFFER 1
#include <DriverKit/OSBoolean.h>
#include <IOKit/storage/IOStorageControllerCharacteristics.h>
#else
#define XVOLUME_HAS_COPY_DATA_BUFFER 0
#endif

#if defined(XVOLUME_TEAM_PINNED_USERCLIENT) && XVOLUME_TEAM_PINNED_USERCLIENT && \
    defined(XVOLUME_ALLOW_27_2_DATABUFFER) && XVOLUME_ALLOW_27_2_DATABUFFER
#define XVOLUME_HAS_27_2_DATA_BUFFER 1
#else
#define XVOLUME_HAS_27_2_DATA_BUFFER 0
#endif

static bool SafeTaskDataBuffersAvailable()
{
#if XVOLUME_HAS_COPY_DATA_BUFFER
    if (__builtin_available(driverkit 27.3, *)) return true;
#endif
#if XVOLUME_HAS_27_2_DATA_BUFFER
    return true;
#endif
    return false;
}

#define Log(fmt, ...) os_log(OS_LOG_DEFAULT, "xVolumeDext: " fmt, ##__VA_ARGS__)

// Per-command os_log tracing is off by default: emitting 14,000+ os_log lines/s
// under 4 KiB workloads saturates logd and adds double-digit µs per command.
#ifndef XVOLUME_DEXT_TRACE_TASKS
#define XVOLUME_DEXT_TRACE_TASKS 0
#endif

// ---------------------------------------------------------------------------
// Bring-up scaffolding. With this set, the HBA presents ONE target backed by an
// in-dext RAM buffer instead of a real virtual LUN. Its only purpose is to prove
// the kernel-side SCSI contract (target publication → probe → task submission →
// completion → /dev/disk) independently of the daemon. Set to 0 once
// UserProcessParallelTask is bridged to xvold over the shared ring.
// ---------------------------------------------------------------------------
// 0 = real path: READ/WRITE/SYNC CACHE are forwarded to xvold over the shared
// arena. 1 = bring-up mode backed by an in-dext RAM buffer.
// Set to 1 for the RAM-disk isolation check (scripts/vm-ramdisk-apfs.sh):
// serve a RAM buffer from inside the dext, removing the daemon, the network,
// the remote target and the 4Kn block size in one step. If APFS wedges on that
// too, the bug is in our SCSI emulation and the reproducer becomes tiny.
#if defined(XVOLUME_DEXT_SCRATCH_DISK) && !defined(XVOLUME_DEXT_RAM_DISK)
#define XVOLUME_DEXT_RAM_DISK XVOLUME_DEXT_SCRATCH_DISK
#endif
#ifndef XVOLUME_DEXT_RAM_DISK
#define XVOLUME_DEXT_RAM_DISK 0
#endif

// DIAGNOSTIC BUILD, not a shipping mode. Present the LUN as a FIXED disk
// (RMB=0) that is ready from the moment the controller starts, with geometry
// hardcoded to a 40 GiB 4Kn test disk. The point is to find out whether it is
// the REMOVABLE modeling that suppresses the caching page: the block driver
// runs its device init exactly once, and if a removable device is assumed to
// have no write cache, the whole barrier/flush path never gets built. Reads
// before the daemon attaches fail fast rather than parking, so an unattached
// boot does not stall on the 16s task watchdog.
#if defined(XVOLUME_DEXT_FIXED_DISK_PROBE) && !defined(XVOLUME_DEXT_PREPUBLISH_MEDIA)
#define XVOLUME_DEXT_PREPUBLISH_MEDIA XVOLUME_DEXT_FIXED_DISK_PROBE
#endif
#ifndef XVOLUME_DEXT_PREPUBLISH_MEDIA
#define XVOLUME_DEXT_PREPUBLISH_MEDIA 0
#endif
#if XVOLUME_DEXT_PREPUBLISH_MEDIA
enum : uint64_t { kPrepublishBlockCount = 10485760 };
enum : uint32_t { kPrepublishBlockSize  = 4096 };
#endif

// Whether MODE SENSE page 08h reports a write cache (WCE=1). This decides
// whether the kernel has any reason to emit SYNCHRONIZE CACHE at all: with
// WCE=0 the block driver treats every flush as trivially satisfied and the
// device sees nothing. Under investigation — see docs/architecture.md.
// Whether MODE SENSE page 08h reports a write cache (WCE=1). This decides
// whether the kernel emits SYNCHRONIZE CACHE at all: with WCE=0 the block
// driver treats every flush as trivially satisfied and the device never sees
// one — which is exactly the data-unsafe state described in "The flush gap".
// Keep this at 1.
//
// It was set to 0 once as a controlled A/B, to test whether the post-mount
// wedge lived in the barrier machinery. Result: with WCE=0 the daemon logged
// ZERO flushes, confirming the path was genuinely off, and the wedge happened
// anyway (first access completed, second blocked). Barriers are exonerated —
// and since the wedge predates the fixed-disk change, the flush gap and the
// wedge were always two separate bugs that happened to be found together.
#define kAdvertiseWriteCache 1

enum {
    kRAMDiskBlockSize = 512,
    kRAMDiskBlocks    = 1048576,              // 512 MiB — 64 MiB is thin for APFS
};
#define kRAMDiskBytes ((uint64_t)kRAMDiskBlockSize * kRAMDiskBlocks)

// The single target we publish. Must be <= UserReportHighestSupportedDeviceID
// and must not collide with the initiator's own ID.
enum { kVirtualTargetID = 0, kInitiatorID = 7, kHighestTargetID = 7 };

// Reported LUN geometry: fixed in RAM-disk mode, daemon-supplied otherwise.
#if XVOLUME_DEXT_RAM_DISK
#define kLUNBlockSize  ((uint32_t)kRAMDiskBlockSize)
#define kLUNBlockCount ((uint64_t)kRAMDiskBlocks)
#define kMediumPresent true
#elif XVOLUME_DEXT_PREPUBLISH_MEDIA
// Ready before the daemon exists, on hardcoded geometry, so the block driver's
// once-per-device init sees a present medium.
#define kLUNBlockSize  (ivars->lunPublished ? ivars->lunBlockSize  : kPrepublishBlockSize)
#define kLUNBlockCount (ivars->lunPublished ? ivars->lunBlockCount : kPrepublishBlockCount)
// Present only until the daemon has attached for the FIRST time — that window
// is the entire point of this flag, because the block driver runs its
// once-per-device init there and a device it believes has no medium never gets
// a flush path. Afterwards presence follows the daemon, so its exit still
// drops the media and the kernel's cache with it. Hardwiring this to `true`
// looks equivalent and is not: presence then never changes, the unpublish edge
// disappears, and a dead daemon leaves a disk that serves stale cached pages
// and fails every read.
#define kMediumPresent (ivars->everPublished ? ivars->lunPublished : true)
#else
#define kLUNBlockSize  (ivars->lunBlockSize)
#define kLUNBlockCount (ivars->lunBlockCount)
#define kMediumPresent (ivars->lunPublished)
#endif

// Lifecycle of one slot in the parked-task table. Four contexts touch the
// table concurrently — the controller queue (park), the user client queue
// (fetch/complete), the watchdog thread (timeout), and the stop/TMF paths
// (abort) — so every transition is an atomic CAS on `state` and whoever wins
// the CAS owns the slot until it stores the next state.
//
//   Free ──park──▶ Parking ──fields written──▶ Parked ──fetch──▶ Fetched
//     ▲                                          │                  │
//     │                              (completer or watchdog CAS) Completing
//     │                                          │                  │
//     ├──────────────◀── completion fired ───────┴──────────────────┤
//     │                                                             │
//     └──◀── late daemon completion / expiry / disconnect ── Zombie ┘
//
// Zombie: the watchdog failed a task the daemon had already fetched. The
// kernel got its completion, but the daemon still holds the slot index and may
// yet write into the slot's arena window — so the slot is quarantined (not
// reusable) until the daemon's late completion arrives, the daemon
// disconnects, or the quarantine expires.
enum : uint32_t {
    kSlotFree                = 0,
    kSlotParking             = 1,
    kSlotParked              = 2,
    kSlotFetched             = 3,
    kSlotCompleting          = 4,
    kSlotZombie              = 5,
    kSlotCompletingReclaimed = 6,
};

// One outstanding SCSI task handed to the daemon. The task's data buffer is
// only obtainable inside UserProcessParallelTask, so we retain the descriptor
// here and copy into it when the daemon answers.
//
// `stateWord` packs `(uint64_t generation << 4) | (state & 0xF)` into a single
// 64-bit atomic word. Every `kSlotFree -> kSlotParking` transition increments
// `generation`, making slot-reuse ABA mathematically impossible across
// watchdog, TMF, fetch, and completion paths.
struct ParkedTask
{
    uint64_t   stateWord;        // (gen << 4) | kSlot*, mutated only via __atomic
    uint64_t   taskTag;
    OSAction * completion;
    IOBufferMemoryDescriptor * dataMD;
    uint8_t *  dataPtr;
    uint64_t   dataLen;
    uint64_t   targetID;
    uint64_t   controllerTaskID; // first 64 B hold all hot completion fields
    uint32_t   direction;
    uint32_t   transferLength;
    uint32_t   cdbLength;
    uint32_t   _pad0;
    uint8_t    cdb[16];
    uint64_t   targetGen;        // desiredGeneration when parked (for UnpublishLUN isolation)
    uint64_t   parkTick;         // watchdog tick when this slot was filled
    uint64_t   zombieTick;       // watchdog tick when this slot was quarantined
    uint64_t   _pad1;            // pad to exact 128 B (1 Apple Silicon cache line)
};
static_assert(sizeof(ParkedTask) == 128, "ParkedTask must be 128 bytes to avoid adjacent-slot false sharing");

// Slot state helpers. Plain __atomic builtins: DriverKit C++ has no <atomic>.
static inline uint64_t SlotLoad(ParkedTask * t)
{
    return __atomic_load_n(&t->stateWord, __ATOMIC_ACQUIRE);
}

static inline uint32_t SlotWordState(uint64_t word)
{
    return (uint32_t)(word & 0xFull);
}

static inline uint64_t SlotWordGen(uint64_t word)
{
    return word >> 4u;
}

static inline uint64_t MakeSlotWord(uint64_t gen, uint32_t state)
{
    return (gen << 4u) | ((uint64_t)state & 0xFull);
}

static inline uint32_t SlotState(ParkedTask * t)
{
    return SlotWordState(SlotLoad(t));
}

static inline bool SlotClaimFreeForParking(ParkedTask * t, uint64_t * outGen)
{
    uint64_t expected = SlotLoad(t);
    if (SlotWordState(expected) != kSlotFree) return false;
    uint64_t nextGen = SlotWordGen(expected) + 1ull;
    if (nextGen == 0) nextGen = 1ull;
    uint64_t desired = MakeSlotWord(nextGen, kSlotParking);
    if (!__atomic_compare_exchange_n(&t->stateWord, &expected, desired, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        return false;
    }
    *outGen = nextGen;
    return true;
}

static inline bool SlotCASGen(ParkedTask * t, uint64_t gen, uint32_t from, uint32_t to)
{
    uint64_t expected = MakeSlotWord(gen, from);
    return __atomic_compare_exchange_n(&t->stateWord, &expected, MakeSlotWord(gen, to),
                                       false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

static inline void SlotStoreGen(ParkedTask * t, uint64_t gen, uint32_t to)
{
    __atomic_store_n(&t->stateWord, MakeSlotWord(gen, to), __ATOMIC_RELEASE);
}

static inline void AcquireGeometryLock(uint32_t * lock)
{
    for (;;) {
        if (__atomic_exchange_n(lock, 1u, __ATOMIC_ACQUIRE) == 0u) {
            return;
        }
        while (__atomic_load_n(lock, __ATOMIC_RELAXED) != 0u) {
#if defined(__aarch64__)
            __asm__ __volatile__("yield" ::: "memory");
#endif
        }
    }
}

static inline void ReleaseGeometryLock(uint32_t * lock)
{
    __atomic_store_n(lock, 0u, __ATOMIC_RELEASE);
}

// Watchdog cadence. Tasks are failed once they have been parked for roughly
// kWatchdogTimeoutTicks * kWatchdogIntervalMs. Ticks avoid needing a clock.
// Kept strictly above the 4-layer timeout hierarchy:
//   FabricSession (25s) < DextBridge (28s) < XNU IOSCSIBlockCommandsDevice (30s)
//   < xVolumeDext watchdog (17 * 2000ms = 34s, effective window 32s..34s).
enum {
    kWatchdogIntervalMs   = 2000,
    kWatchdogLeewayMs     = 200, // timer coalescing leeway for power efficiency
    kWatchdogTimeoutTicks = 17,  // ~34 seconds (strictly > 30s XNU SCSI timeout)
    kParkedRingCapacity   = 512, // 2x slot count for bounded FIFO compaction
};

struct ParkedRingEntry
{
    uint64_t taskTag;
    uint32_t slotIndex;
    uint32_t _pad;
};

// Cache-line layout: Apple Silicon uses 128-byte L1D lines. Explicit 128-byte
// padding separates read-mostly config, geometry/seqlock, slow-edge wake/watchdog
// state, Default-queue producer counters, externalMethodQueue consumer counters,
// ring control, and the free-slot bitmask without over-aligning IONewZero.
struct xVolumeDext_IVars
{
    // --- Group A: read-mostly configuration & object pointers ---
    bool controllerStarted;
    bool controllerStopping;
    bool softwareIOEnabled;
    uint32_t effectiveMaxSegmentBytes;
    uint32_t effectiveDMAAlignmentBytes;
    uint64_t highestTargetID; // one virtual target (0) for now
    bool targetPublished;
    uint64_t activeTargetGeneration;
    IOBufferMemoryDescriptor * ramDiskMD;
    uint8_t * ramDisk;
    // IOUserSCSIParallelInterfaceController.iig tags UserCreateTargetForID with
    // QUEUENAME(AuxiliaryQueue) (the sole QUEUENAME entry in IIG's generated
    // OSClassDescription queueNames table; virtual HBAs have no PCI interrupt
    // source, so SetDispatchQueue("InterruptQueue") is rejected by IOUserServer
    // with kIOReturnBadArgument 0xe00002c2). Per IOService.iig, an unbound
    // AuxiliaryQueue falls back to Default queue and deadlocks during synchronous
    // target probe callbacks on Default queue.
    IODispatchQueue * auxiliaryQueue;
    // Dedicated serial queue driving SyncVirtualTargetState() so neither Default
    // nor AuxiliaryQueue is occupied across UserCreateTargetForID / UserDestroyTargetForID.
    IODispatchQueue * publishQueue;
    IOBufferMemoryDescriptor * arenaMD; // shared payload arena (mapped by daemon)
    uint8_t * arena;
    bool watchdogStarted;
    bool watchdogRun;
    // Dedicated serial queue for the watchdog timer (and off-Default-queue
    // ParallelTaskCompletion on timeout).
    IODispatchQueue * watchdogQueue;
    IOTimerDispatchSource * watchdogTimer;
    OSAction * watchdogTimerAction;
    // Dedicated serial queue for delivering one-shot AsyncCompletion task
    // arrival notifications to the idle daemon without blocking Default queue.
    IODispatchQueue * notifyQueue;
    uint64_t dataPlaneOwner;
    uint64_t nextOwnerToken;
    uint8_t _padReadMostly[128];

    // --- Group B: geometry & seqlock (mutated only on publish/unpublish/stop) ---
    uint32_t geometryLock;
    uint64_t geometrySeq;     // even = stable snapshot, odd = writer active
    bool lunPublished;
    // Latches on the first successful publish. Only XVOLUME_DEXT_PREPUBLISH_MEDIA
    // reads it, to end the "pretend a medium is there" window (see kMediumPresent).
    bool everPublished;
    uint32_t lunBlockSize;
    uint64_t lunBlockCount;
    uint64_t desiredGeneration;
    uint64_t sessionEpoch;
    uint8_t _padGeometry[128];

    // --- Group C: slow-edge watchdog & async notification state ---
    // Read on every ParkTaskForDaemon; mutated ONLY on idle<->active edges or 2s ticks.
    uint32_t watchdogTimerArmed;
    uint32_t notifyArmed;
    // Read from the park path while the watchdog increments it; always
    // accessed with __atomic (relaxed is fine — it only ages slots).
    uint64_t watchdogTick;
    uint32_t watchdogProbePending;
    uint32_t notifyLock;
    IOUserClient * notifyClient;
    OSAction * notifyAction;
    // Accessed exclusively on watchdogQueue for periodic stats heartbeat suppression.
    uint64_t lastStatsTick;
    uint64_t lastLoggedParked;
    uint64_t lastLoggedCompleted;
    uint64_t lastLoggedWatchdogFail;
    uint64_t lastLoggedAborted;
    // Rate-limiting state for TASK_SET_FULL logs (at most once per watchdog tick).
    uint64_t lastParkFullLogTick;
    uint64_t suppressedParkFullLogs;
    uint8_t _padWatchdogNotify[128];

    // --- Group D: producer-hot state (Default queue only) ---
    uint64_t nextTaskTag;
    uint32_t nextTaskID;      // monotonic id handed out by UserMapHBAData
    uint64_t cParked;         // tasks handed to the daemon path
    uint64_t cParkFull;       // parks refused (no free slot -> TASK_SET_FULL)
    // Transfers shortened because the request spanned more than one physical
    // segment (FB23814092). Leading suspect for the wedge — see the log site.
    uint64_t cTruncated;
    uint8_t _padProducer[128];

    // --- Group E: consumer-hot state (externalMethodQueue only) ---
    uint64_t cFetched;        // tasks the daemon picked up
    uint64_t cCompleted;      // clean daemon completions
    uint8_t _padConsumer[128];

    // --- Group F: cold diagnostic counters (timeout/abort/zombie only) ---
    uint64_t cWatchdogFail;   // tasks the watchdog had to fail
    uint64_t cAborted;        // tasks failed by TMF/stop/disconnect paths
    uint64_t cZombieLate;     // zombie slots freed by a late daemon completion
    uint64_t cZombieExpired;  // zombie slots freed by quarantine expiry
    uint8_t _padColdCounters[128];

    // --- Group G1: producer-hot ring tail (Default queue) ---
    uint64_t parkedTail;
    uint64_t cachedParkedHead; // producer-private shadow of parkedHead
    uint32_t producerInRing;   // Dekker active flag vs ringMaintenance
    uint8_t _padRingProd[128];

    // --- Group G2: consumer-hot ring head (externalMethodQueue) ---
    uint64_t parkedHead;
    uint32_t consumerInRing;   // Dekker active flag vs ringMaintenance
    uint8_t _padRingCons[128];

    // --- Group G3: cold ring maintenance (compaction & disconnect reset only) ---
    uint32_t parkedLock;
    uint32_t ringMaintenance;
    uint8_t _padRingMaint[128];
    ParkedRingEntry parkedRing[kParkedRingCapacity];
    uint8_t _padRingData[128];

    // --- Group H: 256-bit atomic occupancy mask (0=free, 1=busy) & alloc cursor ---
    uint64_t busySlotMask[4];
    uint8_t _padBusyMask[128];
    uint32_t allocCursor;
    uint8_t _padAllocCursor[128];

    // --- Group I: 128-byte-strided task slot table ---
    ParkedTask tasks[kXVolumeRequestSlotCount];
};

static inline void CountUp(uint64_t * counter)
{
    __atomic_fetch_add(counter, 1, __ATOMIC_RELAXED);
}

// Seqlock helpers for lock-free geometry snapshots in UserProcessParallelTask.
// Writers hold geometryLock and pair BeginGeometryWrite / EndGeometryWrite
// around relaxed atomic stores to lunPublished/lunBlockSize/lunBlockCount.
static inline void BeginGeometryWrite(xVolumeDext_IVars * ivars)
{
    uint64_t seq = __atomic_load_n(&ivars->geometrySeq, __ATOMIC_RELAXED);
    __atomic_store_n(&ivars->geometrySeq, seq + 1ull, __ATOMIC_RELAXED);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
}

static inline void EndGeometryWrite(xVolumeDext_IVars * ivars)
{
    uint64_t seq = __atomic_load_n(&ivars->geometrySeq, __ATOMIC_RELAXED);
    __atomic_store_n(&ivars->geometrySeq, seq + 1ull, __ATOMIC_RELEASE);
    // Dekker SEQ_CST fence paired with ParkTaskForDaemonImpl's kSlotParked ->
    // SEQ_CST -> geometrySeq check so no park can race past Unpublish/Stop.
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
}

static inline void ReadGeometrySnapshotEx(xVolumeDext_IVars * ivars,
                                          uint32_t * outBlockSize,
                                          uint64_t * outBlockCount,
                                          bool * outPresent,
                                          uint64_t * outTargetGen,
                                          uint64_t * outSeq)
{
#if XVOLUME_DEXT_RAM_DISK
    (void)ivars;
    *outBlockSize  = kLUNBlockSize;
    *outBlockCount = kLUNBlockCount;
    *outPresent    = true;
    *outTargetGen  = 0ull;
    *outSeq        = 0ull;
#else
    for (;;) {
        uint64_t s1 = __atomic_load_n(&ivars->geometrySeq, __ATOMIC_ACQUIRE);
        if (__builtin_expect((s1 & 1ull) != 0ull, 0)) {
#if defined(__aarch64__)
            __asm__ __volatile__("yield" ::: "memory");
#endif
            continue;
        }
        const bool pub       = __atomic_load_n(&ivars->lunPublished, __ATOMIC_RELAXED);
        const uint32_t bs    = __atomic_load_n(&ivars->lunBlockSize, __ATOMIC_RELAXED);
        const uint64_t bc    = __atomic_load_n(&ivars->lunBlockCount, __ATOMIC_RELAXED);
        const uint64_t gen   = __atomic_load_n(&ivars->desiredGeneration, __ATOMIC_RELAXED);
#if XVOLUME_DEXT_PREPUBLISH_MEDIA
        const bool ever      = __atomic_load_n(&ivars->everPublished, __ATOMIC_RELAXED);
#endif
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        uint64_t s2 = __atomic_load_n(&ivars->geometrySeq, __ATOMIC_RELAXED);
        if (__builtin_expect(s1 == s2, 1)) {
#if XVOLUME_DEXT_PREPUBLISH_MEDIA
            const uint32_t effBS = pub ? bs : kPrepublishBlockSize;
            const uint64_t effBC = pub ? bc : kPrepublishBlockCount;
            *outBlockSize  = effBS;
            *outBlockCount = effBC;
            *outPresent    = (ever ? pub : true) && (effBS != 0) && (effBC != 0);
#else
            *outBlockSize  = bs;
            *outBlockCount = bc;
            *outPresent    = pub && (bs != 0) && (bc != 0);
#endif
            *outTargetGen  = gen;
            *outSeq        = s1;
            return;
        }
    }
#endif
}

static inline void ReadGeometrySnapshot(xVolumeDext_IVars * ivars,
                                        uint32_t * outBlockSize,
                                        uint64_t * outBlockCount,
                                        bool * outPresent)
{
    uint64_t targetGen = 0;
    uint64_t seq = 0;
    ReadGeometrySnapshotEx(ivars, outBlockSize, outBlockCount, outPresent, &targetGen, &seq);
}

// Cold maintenance barrier for parkedRing compaction (tail - head >= 512) and
// AbortAllParkedTasks reset. Serializes maintenance under parkedLock and waits
// for any active lock-free SPSC producer/consumer to exit the ring.
static inline void EnterRingMaintenance(xVolumeDext_IVars * ivars)
{
    AcquireGeometryLock(&ivars->parkedLock);
    __atomic_fetch_add(&ivars->ringMaintenance, 1u, __ATOMIC_ACQ_REL);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    while (__atomic_load_n(&ivars->producerInRing, __ATOMIC_ACQUIRE) != 0u ||
           __atomic_load_n(&ivars->consumerInRing, __ATOMIC_ACQUIRE) != 0u) {
#if defined(__aarch64__)
        __asm__ __volatile__("yield" ::: "memory");
#endif
    }
}

static inline void LeaveRingMaintenance(xVolumeDext_IVars * ivars)
{
    __atomic_fetch_sub(&ivars->ringMaintenance, 1u, __ATOMIC_RELEASE);
    ReleaseGeometryLock(&ivars->parkedLock);
}

// 256-bit occupancy mask helpers. Bit `index` is set (0 -> 1, ACQ_REL) by
// TryClaimFreeSlot before entering kSlotParking and cleared (1 -> 0, RELEASE)
// strictly AFTER transitioning stateWord back to kSlotFree.
static inline void ClearBusySlotBit(xVolumeDext_IVars * ivars, uint32_t index)
{
    const uint32_t w = index >> 6u;
    const uint64_t bit = 1ull << (index & 63u);
    __atomic_fetch_and(&ivars->busySlotMask[w], ~bit, __ATOMIC_RELEASE);
}

static inline void ReleaseSlotToFree(xVolumeDext_IVars * ivars, uint32_t index, uint64_t gen)
{
    SlotStoreGen(&ivars->tasks[index], gen, kSlotFree);
    ClearBusySlotBit(ivars, index);
}

static inline bool TryReclaimSlotToFree(xVolumeDext_IVars * ivars,
                                        uint32_t index,
                                        uint64_t gen,
                                        uint32_t fromState)
{
    if (!SlotCASGen(&ivars->tasks[index], gen, fromState, kSlotFree)) {
        return false;
    }
    ClearBusySlotBit(ivars, index);
    return true;
}

static inline bool TryClaimFreeSlot(xVolumeDext_IVars * ivars,
                                    uint32_t start,
                                    uint32_t * outIndex,
                                    uint64_t * outGen)
{
    const uint32_t startWord  = (start >> 6u) & 3u;
    const uint32_t startBit   = start & 63u;
    const uint32_t sliceCount = (startBit == 0u) ? 4u : 5u;

    for (uint32_t s = 0; s < sliceCount; s++) {
        const uint32_t w = (startWord + s) & 3u;
        uint64_t allowedMask = ~0ull;
        if (s == 0u && startBit != 0u) {
            allowedMask = ~0ull << startBit;
        } else if (s == 4u) {
            allowedMask = (1ull << startBit) - 1ull;
        }

        uint64_t busy = __atomic_load_n(&ivars->busySlotMask[w], __ATOMIC_ACQUIRE);
        for (;;) {
            uint64_t freeBits = (~busy) & allowedMask;
            if (freeBits == 0ull) break;
            const uint32_t bit = (uint32_t)__builtin_ctzll(freeBits);
            const uint64_t bitMask = 1ull << bit;
            // Atomic fetch_or (ARM64 LSE ldsetal) never fails due to concurrent
            // bit clears in the same 64-bit word from CompleteTaskBatchFromDaemon.
            const uint64_t prev = __atomic_fetch_or(&ivars->busySlotMask[w], bitMask, __ATOMIC_ACQ_REL);
            if (__builtin_expect((prev & bitMask) != 0ull, 0)) {
                busy = prev;
                continue;
            }
            const uint32_t idx = (w << 6u) | bit;
            ParkedTask * t = &ivars->tasks[idx];
            // Exclusive owner of bit `idx` (0 -> 1 ACQ_REL synchronizes with prior
            // ReleaseSlotToFree RELEASE). If the slot is cleanly kSlotFree, no
            // concurrent writer exists for stateWord, avoiding a second atomic CAS.
            const uint64_t word = SlotLoad(t);
            if (__builtin_expect(SlotWordState(word) == kSlotFree, 1)) {
                uint64_t nextGen = SlotWordGen(word) + 1ull;
                if (nextGen == 0ull) nextGen = 1ull;
                SlotStoreGen(t, nextGen, kSlotParking);
                *outIndex = idx;
                *outGen = nextGen;
                return true;
            }
            busy = prev | bitMask;
        }
    }
    return false;
}

static inline void PullBackAllocCursor(xVolumeDext_IVars * ivars, uint32_t freedSlot)
{
    uint32_t cur = __atomic_load_n(&ivars->allocCursor, __ATOMIC_RELAXED);
    while (freedSlot < cur) {
        if (__atomic_compare_exchange_n(&ivars->allocCursor, &cur, freedSlot,
                                        true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
            break;
        }
    }
}

static inline bool ShouldLogParkFull(xVolumeDext_IVars * ivars, uint64_t * outSuppressed)
{
    const uint64_t stamp = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED) + 1ull;
    uint64_t expected = __atomic_load_n(&ivars->lastParkFullLogTick, __ATOMIC_RELAXED);
    if (expected == stamp) {
        __atomic_fetch_add(&ivars->suppressedParkFullLogs, 1ull, __ATOMIC_RELAXED);
        return false;
    }
    if (!__atomic_compare_exchange_n(&ivars->lastParkFullLogTick, &expected, stamp,
                                     false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
        __atomic_fetch_add(&ivars->suppressedParkFullLogs, 1ull, __ATOMIC_RELAXED);
        return false;
    }
    *outSuppressed = __atomic_exchange_n(&ivars->suppressedParkFullLogs, 0ull, __ATOMIC_RELAXED);
    return true;
}

// Helper: set an OSNumber into the constraints dictionary.
static bool
SetConstraint(OSDictionary * dict, const char * key, uint64_t value, uint32_t bits = 64)
{
    OSNumber * num = OSNumber::withNumber(value, bits);
    if (num == nullptr) return false;
    bool ok = dict->setObject(key, num);
    OSSafeReleaseNULL(num);
    return ok;
}

bool xVolumeDext::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(xVolumeDext_IVars, 1);
    if (ivars == nullptr) return false;
    ivars->highestTargetID = kHighestTargetID;
    const XVolumeControllerTransferLimits defaults = SelectControllerTransferLimits(false);
    ivars->softwareIOEnabled          = false;
    ivars->effectiveMaxSegmentBytes   = defaults.maxSegmentBytes;
    ivars->effectiveDMAAlignmentBytes = defaults.dmaAlignmentBytes;
    return true;
}

void xVolumeDext::free()
{
    if (ivars != nullptr) {
        OSSafeReleaseNULL(ivars->ramDiskMD);
        OSSafeReleaseNULL(ivars->arenaMD);
        OSSafeReleaseNULL(ivars->auxiliaryQueue);
        OSSafeReleaseNULL(ivars->publishQueue);
        OSSafeReleaseNULL(ivars->watchdogTimerAction);
        OSSafeReleaseNULL(ivars->watchdogTimer);
        OSSafeReleaseNULL(ivars->watchdogQueue);
        OSSafeReleaseNULL(ivars->notifyQueue);
        OSSafeReleaseNULL(ivars->notifyAction);
        OSSafeReleaseNULL(ivars->notifyClient);
        ivars->ramDisk = nullptr;
        ivars->arena = nullptr;
    }
    IOSafeDeleteNULL(ivars, xVolumeDext_IVars, 1);
    super::free();
}

kern_return_t
IMPL(xVolumeDext, Start)
{
    __atomic_store_n(&ivars->controllerStopping, false, __ATOMIC_RELEASE);

    // Bind AuxiliaryQueue BEFORE super::Start() so DriverKit never routes
    // QUEUENAME(AuxiliaryQueue) RPCs (UserCreateTargetForID) onto Default queue
    // (IOService.iig:173-174). Do NOT pass "InterruptQueue" to SetDispatchQueue:
    // IOUserSCSIParallelInterfaceController.iig defines no QUEUENAME(InterruptQueue)
    // methods, so IIG omits it from OSClassDescription.queueNames and IOUserServer
    // rejects SetDispatchQueue("InterruptQueue") with kIOReturnBadArgument.
    if (ivars->auxiliaryQueue == nullptr) {
        kern_return_t qret = IODispatchQueue::Create(
            "AuxiliaryQueue", 0, 0, &ivars->auxiliaryQueue);
        if (qret != kIOReturnSuccess || ivars->auxiliaryQueue == nullptr) {
            Log("Start: AuxiliaryQueue Create failed: 0x%x", qret);
            return qret == kIOReturnSuccess ? kIOReturnNoMemory : qret;
        }
    }
    kern_return_t sqRet = SetDispatchQueue("AuxiliaryQueue", ivars->auxiliaryQueue);
    if (sqRet != kIOReturnSuccess) {
        Log("Start: SetDispatchQueue(AuxiliaryQueue) failed: 0x%x", sqRet);
        return sqRet;
    }

    if (ivars->publishQueue == nullptr) {
        kern_return_t qret = IODispatchQueue::Create(
            "xVolumePublishQueue", 0, 0, &ivars->publishQueue);
        if (qret != kIOReturnSuccess || ivars->publishQueue == nullptr) {
            Log("Start: publishQueue Create failed: 0x%x", qret);
            return qret == kIOReturnSuccess ? kIOReturnNoMemory : qret;
        }
    }

    if (ivars->notifyQueue == nullptr) {
        kern_return_t qret = IODispatchQueue::Create(
            "xVolumeNotifyQueue", 0, 0, &ivars->notifyQueue);
        if (qret != kIOReturnSuccess || ivars->notifyQueue == nullptr) {
            Log("Start: notifyQueue Create failed: 0x%x", qret);
            return qret == kIOReturnSuccess ? kIOReturnNoMemory : qret;
        }
    }

    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        Log("super Start failed: 0x%x", ret);
        return ret;
    }
    Log("Start: virtual xVolume HBA coming up (AuxiliaryQueue bound)");
    // RegisterService publishes us when matched on IOUserResources (no
    // hardware provider), letting the daemon open the user client.
    ret = RegisterService();
    if (ret != kIOReturnSuccess) {
        Log("RegisterService failed: 0x%x", ret);
        __atomic_store_n(&ivars->controllerStopping, true, __ATOMIC_RELEASE);
        __atomic_store_n(&ivars->watchdogRun, false, __ATOMIC_RELEASE);
        if (ivars->publishQueue != nullptr) {
            ivars->publishQueue->DispatchSync(^{});
        }
        if (ivars->watchdogQueue != nullptr) {
            IOTimerDispatchSource * timerToCancel = nullptr;
            OSAction * actionToRelease = nullptr;
            IOTimerDispatchSource ** timerPtr = &timerToCancel;
            OSAction ** actionPtr = &actionToRelease;
            ivars->watchdogQueue->DispatchSync(^{
                *timerPtr = ivars->watchdogTimer;
                *actionPtr = ivars->watchdogTimerAction;
                ivars->watchdogTimer = nullptr;
                ivars->watchdogTimerAction = nullptr;
                __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
            });
            if (timerToCancel != nullptr) {
                IOTimerDispatchSource * cancelTimer = timerToCancel;
                OSAction * cancelAction = actionToRelease;
                this->retain();
                kern_return_t cret = cancelTimer->Cancel(^{
                    if (cancelAction != nullptr) cancelAction->release();
                    cancelTimer->release();
                    this->release();
                });
                if (cret != kIOReturnSuccess) {
                    if (cancelAction != nullptr) cancelAction->release();
                    cancelTimer->release();
                    this->release();
                }
            } else if (actionToRelease != nullptr) {
                actionToRelease->release();
            }
            ivars->watchdogQueue->DispatchSync(^{});
        }
        DisarmTaskNotification(nullptr);
        if (ivars->notifyQueue != nullptr) {
            ivars->notifyQueue->DispatchSync(^{});
        }
        ivars->watchdogStarted = false;
    }
    return ret;
}

kern_return_t
IMPL(xVolumeDext, Stop)
{
    Log("Stop");
    if (ivars != nullptr) {
        AcquireGeometryLock(&ivars->geometryLock);
        BeginGeometryWrite(ivars);
        __atomic_store_n(&ivars->lunPublished,  false, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunBlockSize,  0u,    __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunBlockCount, 0ull,  __ATOMIC_RELAXED);
        EndGeometryWrite(ivars);
        ivars->sessionEpoch += 1;
        ReleaseGeometryLock(&ivars->geometryLock);

        __atomic_store_n(&ivars->controllerStopping, true, __ATOMIC_RELEASE);
        __atomic_store_n(&ivars->watchdogRun, false, __ATOMIC_RELEASE);

        // Drain publishQueue (and fail remaining parked slots OFF the Default
        // queue so we avoid ABBA lock inversion with XNU's IOWorkLoop gate),
        // then cancel the watchdog timer and drain watchdogQueue before super::Stop().
        if (ivars->publishQueue != nullptr) {
            ivars->publishQueue->DispatchSync(^{
                AbortAllParkedTasks("controller stopping");
            });
        } else {
            AbortAllParkedTasks("controller stopping");
        }
        if (ivars->watchdogQueue != nullptr) {
            IOTimerDispatchSource * timerToCancel = nullptr;
            OSAction * actionToRelease = nullptr;
            IOTimerDispatchSource ** timerPtr = &timerToCancel;
            OSAction ** actionPtr = &actionToRelease;
            ivars->watchdogQueue->DispatchSync(^{
                *timerPtr = ivars->watchdogTimer;
                *actionPtr = ivars->watchdogTimerAction;
                ivars->watchdogTimer = nullptr;
                ivars->watchdogTimerAction = nullptr;
                __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
            });
            if (timerToCancel != nullptr) {
                IOTimerDispatchSource * cancelTimer = timerToCancel;
                OSAction * cancelAction = actionToRelease;
                this->retain();
                kern_return_t cret = cancelTimer->Cancel(^{
                    if (cancelAction != nullptr) cancelAction->release();
                    cancelTimer->release();
                    this->release();
                });
                if (cret != kIOReturnSuccess) {
                    if (cancelAction != nullptr) cancelAction->release();
                    cancelTimer->release();
                    this->release();
                }
            } else if (actionToRelease != nullptr) {
                actionToRelease->release();
            }
            ivars->watchdogQueue->DispatchSync(^{});
        }
        DisarmTaskNotification(nullptr);
        if (ivars->notifyQueue != nullptr) {
            ivars->notifyQueue->DispatchSync(^{});
        }
        ivars->watchdogStarted = false;
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t
IMPL(xVolumeDext, NewUserClient)
{
    (void)type;
    // Instantiates the class named by the personality's UserClientProperties
    // dict (IOUserClass = xVolumeUserClient) with this controller as provider.
    IOService * client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess || client == nullptr) {
        Log("NewUserClient: Create failed 0x%x", ret);
        return ret == kIOReturnSuccess ? kIOReturnError : ret;
    }
    IOUserClient * uc = OSDynamicCast(IOUserClient, client);
    if (uc == nullptr) {
        Log("NewUserClient: created object is not an IOUserClient");
        client->release();
        return kIOReturnError;
    }
    *userClient = uc;
    Log("NewUserClient: handed out xVolumeUserClient");
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserInitializeController)
{
    Log("UserInitializeController");
    __atomic_store_n(&ivars->controllerStarted, false, __ATOMIC_RELEASE);
    ivars->nextTaskID = 1;
    ivars->softwareIOEnabled = false;

#if XVOLUME_HAS_COPY_DATA_BUFFER
    if (__builtin_available(driverkit 27.3, *)) {
        // Must be set BEFORE controller initialization finishes. Software I/O
        // avoids DMA preparation against a CPU-backed virtual controller.
        OSDictionary * properties = OSDictionary::withCapacity(1);
        if (properties == nullptr) return kIOReturnNoMemory;
        bool set = properties->setObject(kIOPropertySoftwareIOKey, kOSBooleanTrue);
        kern_return_t result = set ? UserSetHBAProperties(properties) : kIOReturnNoMemory;
        OSSafeReleaseNULL(properties);
        if (result != kIOReturnSuccess) return result;
        ivars->softwareIOEnabled = true;
    }
#endif
    if (!SafeTaskDataBuffersAvailable()) {
        Log("data path disabled: requires DriverKit 27.3 SDK/runtime and UserCopyDataBuffer");
    }

    const XVolumeControllerTransferLimits limits =
        SelectControllerTransferLimits(ivars->softwareIOEnabled);
    ivars->effectiveMaxSegmentBytes   = limits.maxSegmentBytes;
    ivars->effectiveDMAAlignmentBytes = limits.dmaAlignmentBytes;

    // Per IOUserSCSIParallelInterfaceController.h, UserReportHBAConstraints does
    // NOT honor kIOMaximumByteCountReadKey / kIOMaximumByteCountWriteKey; those
    // global transfer caps are read from the controller's IORegistryEntry table
    // by IOSCSIParallelInterfaceDevice::IsProtocolServiceSupported via SetProperties.
    // We also publish kXVolumeDMASpecAlignmentByteCountPropertyKey so userspace
    // preflight can verify that IODMACommand alignment is decoupled (1 B) from
    // VFS segment alignment (4096 B).
    OSDictionary * byteLimits = OSDictionary::withCapacity(3);
    if (byteLimits == nullptr) {
        return kIOReturnNoMemory;
    }
    bool byteLimitsOk = true;
    byteLimitsOk &= SetConstraint(byteLimits, kIOMaximumByteCountReadKey, limits.maxTransferBytes, 64);
    byteLimitsOk &= SetConstraint(byteLimits, kIOMaximumByteCountWriteKey, limits.maxTransferBytes, 64);
    byteLimitsOk &= SetConstraint(byteLimits, kXVolumeDMASpecAlignmentByteCountPropertyKey, limits.dmaAlignmentBytes, 32);
    if (!byteLimitsOk) {
        OSSafeReleaseNULL(byteLimits);
        return kIOReturnNoMemory;
    }
    kern_return_t propRet = SetProperties(byteLimits);
    OSSafeReleaseNULL(byteLimits);
    if (propRet != kIOReturnSuccess) {
        Log("UserInitializeController: SetProperties byte limits returned 0x%x", propRet);
        return propRet;
    }

    // The framework REQUIRES that we report HBA constraints before this method
    // returns — UserReportHBAConstraints() is a method we CALL (not a callback
    // we override), and all seven keys below are mandatory. Omitting the call
    // makes Start() fail; omitting a key panics the system.
    OSDictionary * constraints = OSDictionary::withCapacity(8);
    if (constraints == nullptr) {
        Log("UserInitializeController: could not allocate constraints dict");
        return kIOReturnNoMemory;
    }

    // When Software I/O is inactive (< 27.3), three controller surfaces MUST
    // be coordinated:
    // - kIOMinimumSegmentAlignmentByteCountKey = 4096 sets VFS mp->mnt_alignmentmask
    //   ([mp + 0x918] = 0xfff) via DKIOCGETMINSEGMENTALIGNMENTBYTECOUNT so XNU
    //   _cluster_read_direct / _cluster_write_direct never wire +0x20-misaligned
    //   malloc/PyBytesObject buffers into 16 KiB-page-crossing UPLs. Meanwhile
    //   IOBreaker only splits on minSegmentAlignment when segLen > PAGE_SIZE
    //   (16384), so 512 B partition reads pass straight through.
    // - kIOMaximumSegmentCount{Read,Write}Key = 2 (with global SetProperties
    //   kIOMaximumByteCount{Read,Write}Key = 4096 and VPD 0xB0 = 8 blocks) sets
    //   VFS mp->mnt_seg{read,write}cnt = 2 so XNU cluster_io never hits its
    //   unsigned `b.hs` 0-byte infinite alloc_io_buf loop when a 16 KiB-rounded
    //   span starts at a 4/8/12 KiB sub-page APFS extent offset (num_pages = 2),
    //   while IOBreaker::getBreakSize still caps every SCSI task to <= 4096 B.
    // - UserGetDMASpecification(*maxTransferSize = 4096, *alignment = 1) keeps
    //   IODMACommand fAlignMask = 0 so IODMACommand::complete() never clobbers
    //   512 B reads via zeroed fCopyMD.
    bool ok = true;
    ok &= SetConstraint(constraints, kIOMaximumSegmentCountReadKey, limits.maxSegmentCount, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentCountWriteKey, limits.maxSegmentCount, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentByteCountReadKey, limits.maxSegmentBytes, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentByteCountWriteKey, limits.maxSegmentBytes, 32);
    ok &= SetConstraint(constraints, kIOMinimumSegmentAlignmentByteCountKey, limits.minSegmentAlignmentBytes, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentAddressableBitCountKey, 64, 32);
    ok &= SetConstraint(constraints, kIOMinimumHBADataAlignmentMaskKey, limits.hbaDataAlignmentMask, 64);
    if (!ok) {
        Log("UserInitializeController: failed to populate constraints");
        OSSafeReleaseNULL(constraints);
        return kIOReturnNoMemory;
    }

    kern_return_t ret = UserReportHBAConstraints(constraints);
    OSSafeReleaseNULL(constraints);
    if (ret != kIOReturnSuccess) {
        Log("UserReportHBAConstraints failed: 0x%x", ret);
        return ret;
    }
    Log("UserInitializeController: constraints reported (softwareIO=%d maxSegCount=%u maxSeg=%u minSegAlign=%u dmaAlign=%u hbaMask=0x%llx)",
        ivars->softwareIOEnabled ? 1 : 0,
        limits.maxSegmentCount,
        limits.maxSegmentBytes,
        limits.minSegmentAlignmentBytes,
        limits.dmaAlignmentBytes,
        limits.hbaDataAlignmentMask);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserDoesHBASupportMultiPathing)
{
    *result = false; // single connection/session for now (no MC/S)
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserDoesHBASupportSCSIParallelFeature)
{
    // Pure SPI features (sync/wide/DT negotiation) are meaningless for an
    // virtual transport: nothing to negotiate on a virtual bus.
    (void)theValue;
    *result = false;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserGetDMASpecification)
{
    // Passed directly to IODMACommand::initWithSpecification as both
    // maxSegmentSize and maxTransferSize, matching SetProperties
    // (kIOMaximumByteCount{Read,Write}Key) and SBC VPD 0xB0. In pre-27.3
    // non-Software-IO mode (< 27.3), maxTransferSize = 4096 caps every DMA
    // prepare and IOBreaker stage to <= 4 KiB (even with maxSegmentCount = 2),
    // while alignment = 1 keeps fAlignMask = 0 so IODMACommand::complete()
    // never clobbers unaligned 512 B partition reads.
    const XVolumeControllerTransferLimits fallback =
        SelectControllerTransferLimits(ivars->softwareIOEnabled);
    *maxTransferSize = ivars->effectiveMaxSegmentBytes > 0
        ? ivars->effectiveMaxSegmentBytes
        : fallback.maxSegmentBytes;
    *alignment       = ivars->effectiveDMAAlignmentBytes > 0
        ? ivars->effectiveDMAAlignmentBytes
        : fallback.dmaAlignmentBytes;
    *numAddressBits  = 64;  // full 64-bit addressing
    *segmentType     = kDMAOutputSegmentHost64;
    Log("UserGetDMASpecification -> maxTransfer=%llu align=%u bits=%u",
        *maxTransferSize, *alignment, *numAddressBits);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserMapBundledParallelTaskCommandAndResponseBuffers)
{
    // Opt out of the bundled/shared-buffer path: returning failure here is the
    // documented way to tell the framework to keep using UserProcessParallelTask
    // and UserCompleteParallelTask. Our own shared ring to xvold lives behind
    // the user client instead.
    // NB: DriverKit's trimmed IOReturn.h has no kIOReturnFailure; kIOReturnError
    // is the general-error code the framework treats as "not mapped".
    Log("UserMapBundledParallelTaskCommandAndResponseBuffers: declining bundled mode");
    return kIOReturnError;
}

void
IMPL(xVolumeDext, UserProcessBundledParallelTasks)
{
    // Unreachable while we decline bundled mode above, but the base declares it
    // pure-virtual so it must exist.
    Log("UserProcessBundledParallelTasks: unexpected (bundled mode declined)");
}

kern_return_t
IMPL(xVolumeDext, UserMapHBAData)
{
    // Called for every SCSIParallelTask created in the kernel. We keep no
    // per-task DMA state (the daemon owns the buffers); just hand out a
    // unique non-zero id (0 is reserved as the wildcard sentinel in TMF abort).
    uint32_t id = __atomic_fetch_add(&ivars->nextTaskID, 1u, __ATOMIC_RELAXED);
    if (id == 0) {
        id = __atomic_fetch_add(&ivars->nextTaskID, 1u, __ATOMIC_RELAXED);
    }
    *uniqueTaskID = id;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserStartController)
{
    Log("UserStartController");
    __atomic_store_n(&ivars->controllerStarted, true, __ATOMIC_RELEASE);

    // Prepare the event-driven watchdog timer before any task can be parked.
    // The timer stays disarmed (0 idle wakeups/sec) until ParkTaskForDaemon
    // transitions from idle to active, and disarms itself once all slots drain.
    if (!ivars->watchdogStarted) {
        if (ivars->watchdogQueue == nullptr) {
            kern_return_t qret = IODispatchQueue::Create(
                "xVolumeWatchdogQueue", 0, 0, &ivars->watchdogQueue);
            if (qret != kIOReturnSuccess) {
                Log("watchdog queue Create failed: 0x%x", qret);
            }
        }
        if (ivars->publishQueue == nullptr) {
            kern_return_t qret = IODispatchQueue::Create(
                "xVolumePublishQueue", 0, 0, &ivars->publishQueue);
            if (qret != kIOReturnSuccess) {
                Log("publish queue Create failed: 0x%x", qret);
            }
        }
        if (ivars->watchdogQueue != nullptr) {
            kern_return_t tret = IOTimerDispatchSource::Create(
                ivars->watchdogQueue, &ivars->watchdogTimer);
            if (tret == kIOReturnSuccess && ivars->watchdogTimer != nullptr) {
                kern_return_t aret = CreateActionWatchdogTimerOccurred(
                    0, &ivars->watchdogTimerAction);
                if (aret == kIOReturnSuccess && ivars->watchdogTimerAction != nullptr) {
                    kern_return_t hret = ivars->watchdogTimer->SetHandler(ivars->watchdogTimerAction);
                    kern_return_t eret = (hret == kIOReturnSuccess)
                        ? ivars->watchdogTimer->SetEnable(true)
                        : hret;
                    if (eret == kIOReturnSuccess) {
                        ivars->watchdogStarted = true;
                        __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
                        __atomic_store_n(&ivars->watchdogProbePending, 0u, __ATOMIC_RELEASE);
                        __atomic_store_n(&ivars->watchdogRun, true, __ATOMIC_RELEASE);
                        Log("watchdog: event-driven timer ready (interval %ums, timeout ~%us)",
                            (unsigned)kWatchdogIntervalMs,
                            (unsigned)(kWatchdogIntervalMs * kWatchdogTimeoutTicks / 1000));
                        if (HasPendingTasks()) {
                            ArmWatchdogIfNeeded();
                        }
                    } else {
                        Log("watchdog timer SetHandler/SetEnable failed: 0x%x / 0x%x", hret, eret);
                        OSSafeReleaseNULL(ivars->watchdogTimerAction);
                        OSSafeReleaseNULL(ivars->watchdogTimer);
                    }
                } else {
                    Log("watchdog CreateActionWatchdogTimerOccurred failed: 0x%x", aret);
                    OSSafeReleaseNULL(ivars->watchdogTimer);
                }
            } else {
                Log("watchdog IOTimerDispatchSource::Create failed: 0x%x", tret);
            }
            if (!ivars->watchdogStarted) {
                ivars->watchdogStarted = true;
                __atomic_store_n(&ivars->watchdogRun, true, __ATOMIC_RELEASE);
                this->retain();
                ivars->watchdogQueue->DispatchAsync(^{
                    WatchdogLoop();
                    this->release();
                });
            }
        }
    }

#if !XVOLUME_DEXT_RAM_DISK && !XVOLUME_DEXT_PREPUBLISH_MEDIA
    if (ivars->publishQueue != nullptr) {
        bool want = false;
        AcquireGeometryLock(&ivars->geometryLock);
        want = ivars->lunPublished && ivars->lunBlockSize != 0 && ivars->lunBlockCount != 0;
        ReleaseGeometryLock(&ivars->geometryLock);
        if (want) {
            this->retain();
            ivars->publishQueue->DispatchAsync(^{
                SyncVirtualTargetState();
                this->release();
            });
        }
    }
#endif

#if XVOLUME_DEXT_RAM_DISK
    // Back the bring-up target with a RAM buffer.
    if (ivars->ramDisk == nullptr) {
        kern_return_t ret = IOBufferMemoryDescriptor::Create(
            kIOMemoryDirectionInOut, kRAMDiskBytes, 8, &ivars->ramDiskMD);
        if (ret != kIOReturnSuccess || ivars->ramDiskMD == nullptr) {
            Log("ramdisk buffer Create failed: 0x%x", ret);
            return ret == kIOReturnSuccess ? kIOReturnNoMemory : ret;
        }
        IOAddressSegment seg = {};
        ret = ivars->ramDiskMD->GetAddressRange(&seg);
        if (ret != kIOReturnSuccess) {
            Log("ramdisk GetAddressRange failed: 0x%x", ret);
            return ret;
        }
        ivars->ramDisk = reinterpret_cast<uint8_t *>(seg.address);
        Log("ramdisk ready: %llu bytes (%u-byte blocks)",
            kRAMDiskBytes, (unsigned)kRAMDiskBlockSize);
    }

    // In RAM-disk mode UserDoesHBAPerformDeviceManagement() returns false, so
    // the family scans the bus and discovers target 0 by INQUIRY.
#endif
    return kIOReturnSuccess;
}

// Declared in the .iig so it stays in the vtable; delegates to SyncVirtualTargetState().
void
xVolumeDext::PublishVirtualTarget()
{
    SyncVirtualTargetState();
}

void
xVolumeDext::SyncVirtualTargetState()
{
#if XVOLUME_DEXT_RAM_DISK || XVOLUME_DEXT_PREPUBLISH_MEDIA
    return;
#else
    while (true) {
        if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
            return;
        }

        bool wantPublish = false;
        uint64_t wantGen = 0;
        AcquireGeometryLock(&ivars->geometryLock);
        wantPublish = ivars->lunPublished && ivars->lunBlockSize != 0 && ivars->lunBlockCount != 0;
        wantGen = ivars->desiredGeneration;
        ReleaseGeometryLock(&ivars->geometryLock);

        const bool needDestroy = ivars->targetPublished &&
            (!wantPublish || ivars->activeTargetGeneration != wantGen);
        if (needDestroy) {
            Log("SyncVirtualTargetState: destroying virtual target %u (activeGen=%llu want=%d wantGen=%llu)",
                kVirtualTargetID, ivars->activeTargetGeneration, wantPublish ? 1 : 0, wantGen);
            kern_return_t dret = UserDestroyTargetForID(kVirtualTargetID);
            Log("SyncVirtualTargetState: UserDestroyTargetForID(%u) -> 0x%x", kVirtualTargetID, dret);
            if (dret == kIOReturnSuccess || dret == kIOReturnNotFound || dret == kIOReturnNoDevice) {
                ivars->targetPublished = false;
                ivars->activeTargetGeneration = 0;
            } else {
                return;
            }
            continue;
        }

        if (!wantPublish || ivars->targetPublished) {
            return;
        }

        if (!__atomic_load_n(&ivars->controllerStarted, __ATOMIC_ACQUIRE) ||
            __atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
            return;
        }

        OSDictionary * targetDict = OSDictionary::withCapacity(1);
        if (targetDict == nullptr) {
            Log("SyncVirtualTargetState: no memory for target dict");
            return;
        }
        Log("SyncVirtualTargetState: creating virtual target %u (gen=%llu)",
            kVirtualTargetID, wantGen);
        kern_return_t cret = UserCreateTargetForID(kVirtualTargetID, targetDict);
        OSSafeReleaseNULL(targetDict);
        if (cret != kIOReturnSuccess) {
            Log("SyncVirtualTargetState: UserCreateTargetForID(%u) failed: 0x%x",
                kVirtualTargetID, cret);
            return;
        }
        ivars->targetPublished = true;
        ivars->activeTargetGeneration = wantGen;
        Log("SyncVirtualTargetState: published virtual target %u (gen=%llu)",
            kVirtualTargetID, wantGen);
        // Re-check desired state immediately in case SetLUNGeometry(0, 0) or a
        // newer session generation arrived while UserCreateTargetForID ran.
    }
#endif
}

kern_return_t
IMPL(xVolumeDext, UserInitializeTargetForID)
{
    Log("UserInitializeTargetForID %llu", targetID);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserReportInitiatorIdentifier)
{
    *id = kInitiatorID; // our initiator ID on the virtual bus
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserReportHighestSupportedDeviceID)
{
    // MUST be the real max target ID or targets > 0 never probe.
    *id = ivars->highestTargetID;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserReportMaximumTaskCount)
{
    // Advertise 192 (< 256 ring slots) so 64 slots remain as headroom for
    // kSlotCompleting transitions, TMF/SYNCHRONIZE CACHE barriers, and late
    // completion races, preventing TASK_SET_FULL storms under bursty 4 KiB I/O.
    *count = kXVolumeMaxAdvertisedTaskCount;
    Log("UserReportMaximumTaskCount -> %u", *count);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserReportHBAHighestLogicalUnitNumber)
{
    *value = 0; // single LUN per target for now
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserDoesHBAPerformDeviceManagement)
{
    // In normal daemon-backed mode, WE manage target lifecycle dynamically via
    // UserCreateTargetForID / UserDestroyTargetForID on publishQueue (with
    // AuxiliaryQueue bound in Start so Default queue never self-deadlocks).
    // That lets Target 0 report RMB=0 (fixed disk) and receive
    // IOSCSIBlockCommandsDevice's WriteCacheState=true + SYNCHRONIZE CACHE
    // barrier plumbing at creation time without hitting the 45s boot-time
    // ClearNotReadyStatus timeout while no daemon is attached.
#if XVOLUME_DEXT_RAM_DISK || XVOLUME_DEXT_PREPUBLISH_MEDIA
    *result = false;
#else
    *result = true;
#endif
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserDoesHBAPerformAutoSense)
{
    *result = true; // daemon returns sense inline in the completion slot
    return kIOReturnSuccess;
}

// --- SCSI helpers, used by both the daemon path and the scaffolding. ---

static inline void PutBE32(uint8_t * p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);  p[3] = (uint8_t)v;
}

static inline void PutBE64(uint8_t * p, uint64_t v)
{
    PutBE32(p, (uint32_t)(v >> 32));
    PutBE32(p + 4, (uint32_t)v);
}

static inline uint32_t GetBE32(const uint8_t * p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline uint64_t GetBE64(const uint8_t * p)
{
    return ((uint64_t)GetBE32(p) << 32) | (uint64_t)GetBE32(p + 4);
}

// Fills fixed-format sense data (SPC): response code 0x70.
static uint8_t
MakeSense(uint8_t * sense, uint8_t key, uint8_t asc, uint8_t ascq)
{
    for (int i = 0; i < 18; i++) sense[i] = 0;
    sense[0] = 0x70;      // current error, fixed format
    sense[2] = key;
    sense[7] = 10;        // additional sense length
    sense[12] = asc;
    sense[13] = ascq;
    return 18;
}

// --- Daemon bridge (LOCALONLY; called by xVolumeUserClient in-process). ------

IOBufferMemoryDescriptor *
xVolumeDext::CopyPayloadArena()
{
    AcquireGeometryLock(&ivars->geometryLock);
    if (ivars->arenaMD != nullptr) {
        IOBufferMemoryDescriptor * md = ivars->arenaMD;
        md->retain();
        ReleaseGeometryLock(&ivars->geometryLock);
        return md;
    }
    ReleaseGeometryLock(&ivars->geometryLock);

    // Allocate and map outside geometryLock so we never hold a spinlock across
    // blocking kernel Mach IPC / memory allocation.
    IOBufferMemoryDescriptor * freshMD = nullptr;
    kern_return_t ret = IOBufferMemoryDescriptor::Create(
        kIOMemoryDirectionInOut, kXVolumeDataRegionBytes, 8, &freshMD);
    if (ret != kIOReturnSuccess || freshMD == nullptr) {
        Log("arena Create failed: 0x%x", ret);
        return nullptr;
    }
    IOAddressSegment seg = {};
    kern_return_t rangeRet = freshMD->GetAddressRange(&seg);
    if (rangeRet != kIOReturnSuccess || seg.address == 0 || seg.length < kXVolumeDataRegionBytes) {
        Log("arena GetAddressRange failed: 0x%x (addr=0x%llx len=%llu)",
            rangeRet, seg.address, seg.length);
        OSSafeReleaseNULL(freshMD);
        return nullptr;
    }

    IOBufferMemoryDescriptor * result = nullptr;
    IOBufferMemoryDescriptor * discard = nullptr;
    AcquireGeometryLock(&ivars->geometryLock);
    if (ivars->arenaMD == nullptr) {
        ivars->arenaMD = freshMD;
        __atomic_store_n(&ivars->arena,
                         reinterpret_cast<uint8_t *>(seg.address),
                         __ATOMIC_RELEASE);
        result = ivars->arenaMD;
        result->retain(); // one ref for caller, one ref owned by ivars->arenaMD
        Log("payload arena ready: %u bytes", (unsigned)kXVolumeDataRegionBytes);
    } else {
        result = ivars->arenaMD;
        result->retain();
        discard = freshMD;
    }
    ReleaseGeometryLock(&ivars->geometryLock);
    OSSafeReleaseNULL(discard);
    return result;
}

bool
xVolumeDext::SupportsSafeDataBuffers()
{
    return SafeTaskDataBuffersAvailable();
}

uint64_t
xVolumeDext::BeginDaemonSessionEpoch()
{
    AcquireGeometryLock(&ivars->geometryLock);
    ivars->sessionEpoch += 1;
    if (ivars->sessionEpoch == 0) ivars->sessionEpoch = 1;
    const uint64_t epoch = ivars->sessionEpoch;
    ReleaseGeometryLock(&ivars->geometryLock);
    return epoch;
}

bool
xVolumeDext::SetLUNGeometryForEpoch(uint64_t epoch, uint32_t blockSize, uint64_t blockCount)
{
    const bool wantPublish = (blockSize != 0 && blockCount != 0);
    bool changed = false;
    uint32_t newSize = 0;
    uint64_t newCount = 0;
    bool newPresent = false;
    uint64_t gen = 0;

    AcquireGeometryLock(&ivars->geometryLock);
    if (epoch != 0 && ivars->sessionEpoch != epoch) {
        ReleaseGeometryLock(&ivars->geometryLock);
        return false;
    }
    const uint32_t oldSize    = kLUNBlockSize;
    const uint64_t oldCount   = kLUNBlockCount;
    const bool     oldPresent = kMediumPresent;

    BeginGeometryWrite(ivars);
    if (!wantPublish) {
        // Retract presence atomically with geometry clear so concurrent tasks
        // never observe lunPublished == true alongside zeroed capacity.
        __atomic_store_n(&ivars->lunPublished,  false, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunBlockSize,  0u,    __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunBlockCount, 0ull,  __ATOMIC_RELAXED);
    } else {
        if (!ivars->lunPublished || ivars->lunBlockSize != blockSize || ivars->lunBlockCount != blockCount) {
            __atomic_store_n(&ivars->desiredGeneration, ivars->desiredGeneration + 1ull, __ATOMIC_RELAXED);
        }
        __atomic_store_n(&ivars->lunBlockSize,  blockSize,  __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunBlockCount, blockCount, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->lunPublished,  true,       __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->everPublished, true,       __ATOMIC_RELAXED);
    }
    EndGeometryWrite(ivars);
    gen        = ivars->desiredGeneration;
    newSize    = kLUNBlockSize;
    newCount   = kLUNBlockCount;
    newPresent = kMediumPresent;
    changed    = (newPresent != oldPresent) ||
                 (newPresent && (newSize != oldSize || newCount != oldCount));
    ReleaseGeometryLock(&ivars->geometryLock);

    Log("LUN geometry: %u x %llu (ready=%d gen=%llu) effective %u x %llu present=%d changed=%d",
        blockSize, blockCount, wantPublish ? 1 : 0, gen,
        newSize, newCount, newPresent ? 1 : 0, changed ? 1 : 0);

    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->publishQueue == nullptr) {
        return true;
    }

#if XVOLUME_DEXT_PREPUBLISH_MEDIA
    if (changed) {
        this->retain();
        ivars->publishQueue->DispatchAsync(^{
            kern_return_t r = UserCallMediaParametersHaveChanged();
            Log("media parameters changed -> 0x%x", r);
            this->release();
        });
    }
#elif !XVOLUME_DEXT_RAM_DISK
    // Always kick SyncVirtualTargetState() on publishQueue: it is idempotent
    // when already converged, and even a microsecond-scale unpublish -> republish
    // bounce advances desiredGeneration so publishQueue destroys the stale target
    // (purging XNU's buffer cache) before creating the replacement target.
    this->retain();
    ivars->publishQueue->DispatchAsync(^{
        SyncVirtualTargetState();
        this->release();
    });
#endif
    return true;
}

void
xVolumeDext::SetLUNGeometry(uint32_t blockSize, uint64_t blockCount)
{
    (void)SetLUNGeometryForEpoch(0, blockSize, blockCount);
}

void
xVolumeDext::UnpublishLUNForEpoch(uint64_t epoch)
{
    uint64_t unpubGen = 0;
    AcquireGeometryLock(&ivars->geometryLock);
    if (epoch != 0 && ivars->sessionEpoch != epoch) {
        ReleaseGeometryLock(&ivars->geometryLock);
        return;
    }
    unpubGen = ivars->desiredGeneration;
    BeginGeometryWrite(ivars);
    __atomic_store_n(&ivars->lunPublished,  false, __ATOMIC_RELAXED);
    __atomic_store_n(&ivars->lunBlockSize,  0u,    __ATOMIC_RELAXED);
    __atomic_store_n(&ivars->lunBlockCount, 0ull,  __ATOMIC_RELAXED);
    EndGeometryWrite(ivars);
    ReleaseGeometryLock(&ivars->geometryLock);

    // While the daemon user client remains open and its shared arena remains
    // mapped, UnpublishLUN MUST NOT free kSlotZombie slots (reclaimZombies=false)
    // and MUST only abort tasks from generations <= unpubGen so a rapid
    // republish cannot have its fresh tasks aborted by a stale work item.
    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->publishQueue == nullptr) {
        AbortParkedTasksUpToGeneration(unpubGen, false, "LUN unpublished");
        return;
    }

    this->retain();
    ivars->publishQueue->DispatchAsync(^{
        AbortParkedTasksUpToGeneration(unpubGen, false, "LUN unpublished");
#if XVOLUME_DEXT_PREPUBLISH_MEDIA
        kern_return_t r = UserCallMediaParametersHaveChanged();
        Log("media parameters changed -> 0x%x", r);
#elif !XVOLUME_DEXT_RAM_DISK
        SyncVirtualTargetState();
#endif
        this->release();
    });
}

void
xVolumeDext::RetractGeometryForEpoch(uint64_t epoch, bool unpublishLUN)
{
    AcquireGeometryLock(&ivars->geometryLock);
    if (epoch == 0 || ivars->sessionEpoch == epoch) {
        ivars->sessionEpoch += 1;
        if (ivars->sessionEpoch == 0) ivars->sessionEpoch = 1;
        if (unpublishLUN) {
            BeginGeometryWrite(ivars);
            __atomic_store_n(&ivars->lunPublished,  false, __ATOMIC_RELAXED);
            __atomic_store_n(&ivars->lunBlockSize,  0u,    __ATOMIC_RELAXED);
            __atomic_store_n(&ivars->lunBlockCount, 0ull,  __ATOMIC_RELAXED);
            EndGeometryWrite(ivars);
        }
    }
    ReleaseGeometryLock(&ivars->geometryLock);
}

uint64_t
xVolumeDext::AllocateDataPlaneOwnerToken()
{
    if (ivars == nullptr) return 0;
    uint64_t tok = __atomic_add_fetch(&ivars->nextOwnerToken, 1ull, __ATOMIC_RELAXED);
    if (tok == 0) {
        tok = __atomic_add_fetch(&ivars->nextOwnerToken, 1ull, __ATOMIC_RELAXED);
    }
    return tok;
}

bool
xVolumeDext::ClaimDataPlaneOwner(uint64_t ownerToken)
{
    if (ivars == nullptr || ownerToken == 0) return false;
    if (__builtin_expect(__atomic_load_n(&ivars->dataPlaneOwner, __ATOMIC_ACQUIRE) == ownerToken, 1)) {
        return true;
    }
    uint64_t expected = 0;
    return __atomic_compare_exchange_n(&ivars->dataPlaneOwner,
                                       &expected, ownerToken, false,
                                       __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ||
           expected == ownerToken;
}

void
xVolumeDext::ReleaseDataPlaneOwner(uint64_t ownerToken)
{
    if (ivars == nullptr || ownerToken == 0) return;
    uint64_t expected = ownerToken;
    __atomic_compare_exchange_n(&ivars->dataPlaneOwner,
                                &expected, 0ull, false,
                                __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

void
xVolumeDext::ScheduleDaemonDisconnectWorkForOwner(bool unpublishLUN, uint64_t ownerToken)
{
    if (ivars == nullptr) return;
    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->publishQueue == nullptr) {
        AbortAllParkedTasks("daemon disconnected");
        if (ownerToken != 0) {
            ReleaseDataPlaneOwner(ownerToken);
        }
        return;
    }

    // Release `ownerToken` ONLY AFTER publishQueue completes AbortAllParkedTasks
    // and SyncVirtualTargetState so a newly connecting client C2 cannot claim
    // ownership and have its fresh tasks aborted by C1's disconnect sweep.
    this->retain();
    ivars->publishQueue->DispatchAsync(^{
        AbortAllParkedTasks("daemon disconnected");
#if XVOLUME_DEXT_PREPUBLISH_MEDIA
        if (unpublishLUN) {
            kern_return_t r = UserCallMediaParametersHaveChanged();
            Log("media parameters changed -> 0x%x", r);
        }
#elif !XVOLUME_DEXT_RAM_DISK
        if (unpublishLUN) {
            SyncVirtualTargetState();
        }
#endif
        if (ownerToken != 0) {
            ReleaseDataPlaneOwner(ownerToken);
        }
        this->release();
    });
}

void
xVolumeDext::ScheduleDaemonDisconnectWork(bool unpublishLUN)
{
    ScheduleDaemonDisconnectWorkForOwner(unpublishLUN, 0);
}

void
xVolumeDext::DisconnectDaemonSession(bool unpublishLUN)
{
    // Retract published geometry immediately under geometryLock and drain
    // parked/fetched/zombie slots on publishQueue (off Default queue).
    RetractGeometryForEpoch(0, unpublishLUN);
    ScheduleDaemonDisconnectWork(unpublishLUN);
}

void
xVolumeDext::CopyStats(uint64_t * out, uint32_t count)
{
    if (out == nullptr || count < kXVolumeStatsScalarCount) return;

    // Census only occupied slots via the 256-bit occupancy mask (O(active),
    // 4 uint64_t loads when idle instead of scanning 32 KiB of task slots).
    uint32_t live = 0, zombies = 0;
    for (uint32_t w = 0; w < 4u; w++) {
        uint64_t mask = __atomic_load_n(&ivars->busySlotMask[w], __ATOMIC_ACQUIRE);
        while (mask != 0ull) {
            const uint32_t bit = (uint32_t)__builtin_ctzll(mask);
            mask &= (mask - 1ull);
            const uint32_t s = SlotState(&ivars->tasks[(w << 6u) | bit]);
            if (s == kSlotParked || s == kSlotFetched) live++;
            else if (s == kSlotZombie) zombies++;
        }
    }

    out[kXVolumeStatsParked]        = __atomic_load_n(&ivars->cParked, __ATOMIC_RELAXED);
    out[kXVolumeStatsParkFull]      = __atomic_load_n(&ivars->cParkFull, __ATOMIC_RELAXED);
    out[kXVolumeStatsFetched]       = __atomic_load_n(&ivars->cFetched, __ATOMIC_RELAXED);
    out[kXVolumeStatsCompleted]     = __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED);
    out[kXVolumeStatsWatchdogFail]  = __atomic_load_n(&ivars->cWatchdogFail, __ATOMIC_RELAXED);
    out[kXVolumeStatsAborted]       = __atomic_load_n(&ivars->cAborted, __ATOMIC_RELAXED);
    out[kXVolumeStatsZombieLate]    = __atomic_load_n(&ivars->cZombieLate, __ATOMIC_RELAXED);
    out[kXVolumeStatsZombieExpired] = __atomic_load_n(&ivars->cZombieExpired, __ATOMIC_RELAXED);
    out[kXVolumeStatsInflight]      = live;
    out[kXVolumeStatsZombies]       = zombies;
    // The watchdog bumps watchdogTick every 2s while tasks are in flight. When
    // completely idle (0 wakeups/sec), schedule one coalesced async probe onto
    // watchdogQueue so two consecutive CopyStats samples (e.g. `xvolctl dext stats`)
    // still genuinely verify watchdogQueue responsiveness without waking while idle.
    out[kXVolumeStatsWatchdogTick]  = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
    out[kXVolumeStatsTruncated]     = __atomic_load_n(&ivars->cTruncated, __ATOMIC_RELAXED);

    if (live == 0 &&
        ivars->watchdogQueue != nullptr &&
        __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) &&
        !__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) &&
        __atomic_load_n(&ivars->watchdogTimerArmed, __ATOMIC_ACQUIRE) == 0u) {
        uint32_t expected = 0u;
        if (__atomic_compare_exchange_n(&ivars->watchdogProbePending, &expected, 1u,
                                        false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            this->retain();
            ivars->watchdogQueue->DispatchAsync(^{
                if (ivars != nullptr) {
                    if (__atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) &&
                        !__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) &&
                        __atomic_load_n(&ivars->watchdogTimerArmed, __ATOMIC_ACQUIRE) == 0u) {
                        __atomic_add_fetch(&ivars->watchdogTick, 1, __ATOMIC_RELAXED);
                    }
                    __atomic_store_n(&ivars->watchdogProbePending, 0u, __ATOMIC_RELEASE);
                }
                this->release();
            });
        }
    }
}

bool
xVolumeDext::HasPendingTasks()
{
    const uint64_t head = __atomic_load_n(&ivars->parkedHead, __ATOMIC_ACQUIRE);
    const uint64_t tail = __atomic_load_n(&ivars->parkedTail, __ATOMIC_ACQUIRE);
    return head < tail;
}

bool
xVolumeDext::ArmTaskNotification(IOUserClient * client, OSAction * action)
{
    if (ivars == nullptr || client == nullptr || action == nullptr) {
        return false;
    }
    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
        return false;
    }
    if (HasPendingTasks()) {
        return false;
    }

    IOUserClient * prevClient = nullptr;
    OSAction * prevAction = nullptr;
    client->retain();
    action->retain();

    AcquireGeometryLock(&ivars->notifyLock);
    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
        ReleaseGeometryLock(&ivars->notifyLock);
        action->release();
        client->release();
        return false;
    }
    prevClient = ivars->notifyClient;
    prevAction = ivars->notifyAction;
    ivars->notifyClient = client;
    ivars->notifyAction = action;
    __atomic_store_n(&ivars->notifyArmed, 1u, __ATOMIC_RELEASE);
    // Dekker SEQ_CST fence paired with SignalTaskAvailableIfArmed() so neither
    // side can miss the other's store (zero lost wakeups).
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (HasPendingTasks()) {
        __atomic_store_n(&ivars->notifyArmed, 0u, __ATOMIC_RELEASE);
        ivars->notifyClient = nullptr;
        ivars->notifyAction = nullptr;
        ReleaseGeometryLock(&ivars->notifyLock);
        action->release();
        client->release();
        if (prevClient != nullptr && prevAction != nullptr) {
            const IOUserClientAsyncArgumentsArray abortArgs = { 0 };
            prevClient->AsyncCompletion(prevAction, kIOReturnAborted, abortArgs, 1);
        }
        OSSafeReleaseNULL(prevAction);
        OSSafeReleaseNULL(prevClient);
        return false;
    }
    ReleaseGeometryLock(&ivars->notifyLock);
    if (prevClient != nullptr && prevAction != nullptr) {
        const IOUserClientAsyncArgumentsArray abortArgs = { 0 };
        prevClient->AsyncCompletion(prevAction, kIOReturnAborted, abortArgs, 1);
    }
    OSSafeReleaseNULL(prevAction);
    OSSafeReleaseNULL(prevClient);
    return true;
}

void
xVolumeDext::DisarmTaskNotification(IOUserClient * client)
{
    if (ivars == nullptr) return;
    IOUserClient * oldClient = nullptr;
    OSAction * oldAction = nullptr;
    AcquireGeometryLock(&ivars->notifyLock);
    if (ivars->notifyAction != nullptr &&
        (client == nullptr || ivars->notifyClient == client)) {
        __atomic_store_n(&ivars->notifyArmed, 0u, __ATOMIC_RELEASE);
        oldClient = ivars->notifyClient;
        oldAction = ivars->notifyAction;
        ivars->notifyClient = nullptr;
        ivars->notifyAction = nullptr;
    }
    ReleaseGeometryLock(&ivars->notifyLock);
    if (oldClient != nullptr && oldAction != nullptr) {
        if (!__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) &&
            ivars->notifyQueue != nullptr) {
            ivars->notifyQueue->DispatchAsync(^{
                const IOUserClientAsyncArgumentsArray abortArgs = { 0 };
                oldClient->AsyncCompletion(oldAction, kIOReturnAborted, abortArgs, 1);
                oldAction->release();
                oldClient->release();
            });
            return;
        }
        const IOUserClientAsyncArgumentsArray abortArgs = { 0 };
        oldClient->AsyncCompletion(oldAction, kIOReturnAborted, abortArgs, 1);
    }
    OSSafeReleaseNULL(oldAction);
    OSSafeReleaseNULL(oldClient);
}

void
xVolumeDext::SignalTaskAvailableIfArmed()
{
    if (ivars == nullptr) return;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (__atomic_load_n(&ivars->notifyArmed, __ATOMIC_ACQUIRE) == 0u) {
        return;
    }
    IOUserClient * client = nullptr;
    OSAction * action = nullptr;
    AcquireGeometryLock(&ivars->notifyLock);
    if (__atomic_load_n(&ivars->notifyArmed, __ATOMIC_RELAXED) != 0u) {
        __atomic_store_n(&ivars->notifyArmed, 0u, __ATOMIC_RELEASE);
        client = ivars->notifyClient;
        action = ivars->notifyAction;
        ivars->notifyClient = nullptr;
        ivars->notifyAction = nullptr;
    }
    ReleaseGeometryLock(&ivars->notifyLock);
    if (client == nullptr || action == nullptr) {
        OSSafeReleaseNULL(action);
        OSSafeReleaseNULL(client);
        return;
    }
    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->notifyQueue == nullptr) {
        const IOUserClientAsyncArgumentsArray wakeArgs = { 1 };
        client->AsyncCompletion(action, kIOReturnSuccess, wakeArgs, 1);
        action->release();
        client->release();
        return;
    }
    ivars->notifyQueue->DispatchAsync(^{
        const IOUserClientAsyncArgumentsArray wakeArgs = { 1 };
        client->AsyncCompletion(action, kIOReturnSuccess, wakeArgs, 1);
        action->release();
        client->release();
    });
}

uint32_t
xVolumeDext::FetchPendingTaskBatch(void * outItems, uint32_t maxItems)
{
    if (outItems == nullptr || maxItems == 0) return 0;
    if (maxItems > kXVolumeBatchMaxItems) maxItems = kXVolumeBatchMaxItems;

    if (__atomic_load_n(&ivars->parkedHead, __ATOMIC_ACQUIRE) >=
        __atomic_load_n(&ivars->parkedTail, __ATOMIC_ACQUIRE)) {
        return 0;
    }

    XVolumeFetchBatchItem * out = static_cast<XVolumeFetchBatchItem *>(outItems);
    uint32_t fetchedCount = 0;

    // Pop in strict FIFO submission order from parkedRing. Fast path uses the
    // lock-free SPSC consumer protocol (zero parkedLock spinlock RMWs and zero
    // intermediate 512-byte stack copy), falling back to parkedLock only during
    // rare compaction or disconnect reset (ringMaintenance != 0).
    while (fetchedCount < maxItems) {
        const uint32_t want = maxItems - fetchedCount;

        __atomic_store_n(&ivars->consumerInRing, 1u, __ATOMIC_RELAXED);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        if (__builtin_expect(__atomic_load_n(&ivars->ringMaintenance, __ATOMIC_ACQUIRE) == 0u, 1)) {
            const uint64_t head = __atomic_load_n(&ivars->parkedHead, __ATOMIC_RELAXED);
            const uint64_t tail = __atomic_load_n(&ivars->parkedTail, __ATOMIC_ACQUIRE);
            uint64_t avail64 = (head < tail) ? (tail - head) : 0ull;
            if (avail64 > want) avail64 = want;
            const uint32_t poppedCount = (uint32_t)avail64;
            if (poppedCount > 0u) {
                for (uint32_t k = 0; k < poppedCount; k++) {
                    const ParkedRingEntry e = ivars->parkedRing[(head + k) & (kParkedRingCapacity - 1)];
                    if (k + 1u < poppedCount) {
                        const uint32_t nextSlot =
                            ivars->parkedRing[(head + k + 1u) & (kParkedRingCapacity - 1)].slotIndex;
                        if (nextSlot < kXVolumeRequestSlotCount) {
                            __builtin_prefetch(&ivars->tasks[nextSlot], 1, 1);
                        }
                    }
                    if (e.slotIndex >= kXVolumeRequestSlotCount) continue;
                    ParkedTask * t = &ivars->tasks[e.slotIndex];
                    const uint64_t w = SlotLoad(t);
                    // SlotLoad already performed __ATOMIC_ACQUIRE, synchronizing with
                    // ParkTaskForDaemon's __ATOMIC_RELEASE store of kSlotParked.
                    if (SlotWordState(w) != kSlotParked ||
                        __atomic_load_n(&t->taskTag, __ATOMIC_RELAXED) != e.taskTag) continue;
                    if (!SlotCASGen(t, SlotWordGen(w), kSlotParked, kSlotFetched)) continue;

                    XVolumeFetchBatchItem & item = out[fetchedCount];
                    item.taskTag        = e.taskTag;
                    item.slotIndex      = e.slotIndex;
                    item.targetID       = (uint32_t)t->targetID;
                    item.lun            = 0;
                    item.direction      = t->direction;
                    item.transferLength = t->transferLength;
                    item.cdbLength      = t->cdbLength;
                    memcpy(item.cdb, t->cdb, 16);
                    fetchedCount++;
                }
                __atomic_store_n(&ivars->parkedHead, head + poppedCount, __ATOMIC_RELEASE);
            }
            __atomic_store_n(&ivars->consumerInRing, 0u, __ATOMIC_RELEASE);
            if (poppedCount < want) break;
            continue;
        }
        __atomic_store_n(&ivars->consumerInRing, 0u, __ATOMIC_RELEASE);

        // Cold fallback while ringMaintenance != 0: serialize under parkedLock.
        // Use __ATOMIC_ACQUIRE on parkedTail because LeaveRingMaintenance may
        // drop ringMaintenance -> 0 and release parkedLock before we acquire it,
        // allowing ParkTaskForDaemonImpl to publish new entries via its lock-free
        // fast path (__ATOMIC_RELEASE on parkedTail) concurrently with us.
        ParkedRingEntry popped[kXVolumeBatchMaxItems];
        uint32_t poppedCount = 0;
        AcquireGeometryLock(&ivars->parkedLock);
        const uint64_t head = __atomic_load_n(&ivars->parkedHead, __ATOMIC_ACQUIRE);
        const uint64_t tail = __atomic_load_n(&ivars->parkedTail, __ATOMIC_ACQUIRE);
        uint64_t avail = (head < tail) ? (tail - head) : 0ull;
        if (avail > want) avail = want;
        poppedCount = (uint32_t)avail;
        if (poppedCount > 0) {
            const uint32_t startIdx = (uint32_t)(head & (kParkedRingCapacity - 1));
            const uint32_t firstChunk = kParkedRingCapacity - startIdx;
            if (poppedCount <= firstChunk) {
                memcpy(popped, &ivars->parkedRing[startIdx],
                       (size_t)poppedCount * sizeof(ParkedRingEntry));
            } else {
                memcpy(popped, &ivars->parkedRing[startIdx],
                       (size_t)firstChunk * sizeof(ParkedRingEntry));
                memcpy(&popped[firstChunk], &ivars->parkedRing[0],
                       (size_t)(poppedCount - firstChunk) * sizeof(ParkedRingEntry));
            }
            __atomic_store_n(&ivars->parkedHead, head + poppedCount, __ATOMIC_RELEASE);
        }
        ReleaseGeometryLock(&ivars->parkedLock);

        if (poppedCount == 0) break;

        for (uint32_t k = 0; k < poppedCount; k++) {
            const ParkedRingEntry & e = popped[k];
            if (e.slotIndex >= kXVolumeRequestSlotCount) continue;
            ParkedTask * t = &ivars->tasks[e.slotIndex];
            const uint64_t w = SlotLoad(t);
            if (SlotWordState(w) != kSlotParked ||
                __atomic_load_n(&t->taskTag, __ATOMIC_RELAXED) != e.taskTag) continue;
            if (!SlotCASGen(t, SlotWordGen(w), kSlotParked, kSlotFetched)) continue;

            XVolumeFetchBatchItem & item = out[fetchedCount];
            item.taskTag        = e.taskTag;
            item.slotIndex      = e.slotIndex;
            item.targetID       = (uint32_t)t->targetID;
            item.lun            = 0;
            item.direction      = t->direction;
            item.transferLength = t->transferLength;
            item.cdbLength      = t->cdbLength;
            memcpy(item.cdb, t->cdb, 16);
            fetchedCount++;
        }

        if (poppedCount < want) break;
    }

    if (fetchedCount > 0) {
        // Single-writer relaxed update on externalMethodQueue (zero atomic RMW).
        const uint64_t prev = __atomic_load_n(&ivars->cFetched, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->cFetched, prev + fetchedCount, __ATOMIC_RELAXED);
    }
    return fetchedCount;
}

void
xVolumeDext::AbortFetchedTaskBatch(const void * rawItems, uint32_t count)
{
    if (rawItems == nullptr || count == 0) return;
    const XVolumeFetchBatchItem * items = static_cast<const XVolumeFetchBatchItem *>(rawItems);
    for (uint32_t k = 0; k < count; k++) {
        const uint32_t slotIndex = items[k].slotIndex;
        const uint64_t taskTag   = items[k].taskTag;
        if (slotIndex >= kXVolumeRequestSlotCount) continue;
        ParkedTask * t = &ivars->tasks[slotIndex];
        uint64_t w = SlotLoad(t);
        uint32_t s = SlotWordState(w);
        uint64_t g = SlotWordGen(w);
        if (s == kSlotFree || s == kSlotParking) continue;
        if (__atomic_load_n(&t->taskTag, __ATOMIC_ACQUIRE) != taskTag) continue;
        if (SlotWordGen(SlotLoad(t)) != g) continue;

        if (s == kSlotFetched && SlotCASGen(t, g, kSlotFetched, kSlotCompleting)) {
            SCSIUserParallelResponse resp = {};
            resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
            resp.fTargetID = t->targetID;
            resp.fControllerTaskIdentifier = t->controllerTaskID;
            resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
            resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
            resp.fBytesTransferred = 0;

            OSAction * completion = t->completion;
            t->completion = nullptr;
            t->dataPtr = nullptr;
            t->dataLen = 0;

            CompleteAndReleaseTaskBuffer(t->dataMD, [&] {
                if (completion != nullptr) {
                    ParallelTaskCompletion(completion, resp);
                    completion->release();
                }
            });

            CountUp(&ivars->cAborted);
            // Userspace never received the batch output, so no daemon thread can
            // touch this slot's arena window or post a late completion for taskTag.
            ReleaseSlotToFree(ivars, slotIndex, g);
        } else {
            // Lost race to watchdog/TMF/abort on the same generation: reclaim
            // either kSlotCompleting (-> kSlotCompletingReclaimed) or kSlotZombie (-> kSlotFree).
            for (;;) {
                uint64_t w2 = SlotLoad(t);
                if (SlotWordGen(w2) != g) break;
                uint32_t s2 = SlotWordState(w2);
                if (s2 == kSlotCompleting) {
                    if (SlotCASGen(t, g, kSlotCompleting, kSlotCompletingReclaimed)) {
                        CountUp(&ivars->cZombieExpired);
                        break;
                    }
                    continue;
                }
                if (s2 == kSlotZombie) {
                    if (TryReclaimSlotToFree(ivars, slotIndex, g, kSlotZombie)) {
                        CountUp(&ivars->cZombieExpired);
                    }
                    break;
                }
                break;
            }
        }
    }
}

bool
xVolumeDext::FetchPendingTask(uint64_t * taskTag, uint32_t * slotIndex,
                            uint32_t * targetID, uint32_t * lun,
                            uint32_t * direction, uint32_t * transferLength,
                            uint64_t * cdbLow, uint64_t * cdbHigh,
                            uint32_t * cdbLength)
{
    XVolumeFetchBatchItem item = {};
    if (FetchPendingTaskBatch(&item, 1) == 0) {
        return false;
    }
    *taskTag        = item.taskTag;
    *slotIndex      = item.slotIndex;
    *targetID       = item.targetID;
    *lun            = item.lun;
    *direction      = item.direction;
    *transferLength = item.transferLength;
    uint64_t lo = 0, hi = 0;
    for (int b = 0; b < 8; b++) {
        lo |= (uint64_t)item.cdb[b] << (8 * b);
        hi |= (uint64_t)item.cdb[b + 8] << (8 * b);
    }
    *cdbLow    = lo;
    *cdbHigh   = hi;
    *cdbLength = item.cdbLength;
    return true;
}

// Completes one parked slot with a delivery failure, pinned to `expectedGen`
// so slot-reuse ABA can never kill a freshly parked task. Returns true iff
// this call actually claimed and completed the slot.
bool
xVolumeDext::FailParkedSlotWithGen(uint32_t index, uint64_t expectedGen)
{
    ParkedTask * t = &ivars->tasks[index];
    uint64_t w = SlotLoad(t);
    if (SlotWordGen(w) != expectedGen) return false;
    uint32_t s = SlotWordState(w);
    // Only Parked and Fetched slots are ours to fail. Parking slots are
    // half-written (the completion pointer isn't there yet) — the park path
    // will finish and the slot ages from its NEW parkTick. Completing slots
    // already have an owner; Zombie slots were already answered.
    bool wasFetched = false;
    if (s == kSlotParked && SlotCASGen(t, expectedGen, kSlotParked, kSlotCompleting)) {
        wasFetched = false;
    } else if (s == kSlotFetched && SlotCASGen(t, expectedGen, kSlotFetched, kSlotCompleting)) {
        wasFetched = true;
    } else {
        return false;
    }

    SCSIUserParallelResponse resp = {};
    resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
    resp.fTargetID = t->targetID;
    resp.fControllerTaskIdentifier = t->controllerTaskID;
    // Delivery failure (rather than CHECK CONDITION) tells the stack the
    // command never reached the device, so it can retry or fail the I/O
    // promptly instead of interpreting stale sense data.
    resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
    resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
    resp.fBytesTransferred = 0;

    OSAction * completion = t->completion;
    t->completion = nullptr;
    t->dataPtr = nullptr; t->dataLen = 0;

    CompleteAndReleaseTaskBuffer(t->dataMD, [&] {
        if (completion != nullptr) {
            ParallelTaskCompletion(completion, resp);
            completion->release();
        }
    });

    if (wasFetched) {
        // The daemon still holds this slot index and may yet write into its
        // arena window before posting a late completion. Quarantine the slot
        // via CAS (kSlotCompleting -> kSlotZombie). If the daemon's late
        // completion ALREADY arrived while we were in kSlotCompleting, it
        // moved the word to kSlotCompletingReclaimed; recycle directly to
        // kSlotFree so the slot can never leak permanently as a zombie!
        t->zombieTick = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
        if (!SlotCASGen(t, expectedGen, kSlotCompleting, kSlotZombie)) {
            (void)TryReclaimSlotToFree(ivars, index, expectedGen, kSlotCompletingReclaimed);
        }
    } else {
        ReleaseSlotToFree(ivars, index, expectedGen);
    }
    return true;
}

void
xVolumeDext::FailParkedSlot(uint32_t index)
{
    ParkedTask * t = &ivars->tasks[index];
    uint64_t w = SlotLoad(t);
    (void)FailParkedSlotWithGen(index, SlotWordGen(w));
}

void
xVolumeDext::ArmWatchdogIfNeeded()
{
    if (ivars == nullptr) return;
    if (!__atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) ||
        __atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->watchdogQueue == nullptr) {
        return;
    }
    // Dekker SEQ_CST fence paired with RunWatchdogTick()'s disarm-then-rescan.
    // Caller already published kSlotParked (release) before invoking us.
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (__atomic_load_n(&ivars->watchdogTimerArmed, __ATOMIC_ACQUIRE) != 0u) {
        return;
    }
    uint32_t expected = 0u;
    if (!__atomic_compare_exchange_n(&ivars->watchdogTimerArmed, &expected, 1u,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        return;
    }
    this->retain();
    ivars->watchdogQueue->DispatchAsync(^{
        if (ivars != nullptr &&
            __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) &&
            !__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) &&
            ivars->watchdogTimer != nullptr) {
            const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            const uint64_t intervalNs = (uint64_t)kWatchdogIntervalMs * 1000000ull;
            const uint64_t leewayNs = (uint64_t)kWatchdogLeewayMs * 1000000ull;
            ivars->watchdogTimer->WakeAtTime(kIOTimerClockUptimeRaw, now + intervalNs, leewayNs);
        } else if (ivars != nullptr) {
            __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
        }
        this->release();
    });
}

void
xVolumeDext::RunWatchdogTick()
{
    if (ivars == nullptr ||
        !__atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) ||
        __atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
        if (ivars != nullptr) {
            __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
        }
        return;
    }

    const uint64_t tick =
        __atomic_add_fetch(&ivars->watchdogTick, 1, __ATOMIC_RELAXED);

    uint32_t timedOut = 0, live = 0, parking = 0, zombies = 0;
    for (uint32_t wIdx = 0; wIdx < 4u; wIdx++) {
        uint64_t mask = __atomic_load_n(&ivars->busySlotMask[wIdx], __ATOMIC_ACQUIRE);
        while (mask != 0ull) {
            const uint32_t bit = (uint32_t)__builtin_ctzll(mask);
            mask &= (mask - 1ull);
            const uint32_t i = (wIdx << 6u) | bit;
            ParkedTask * t = &ivars->tasks[i];
            uint64_t w = SlotLoad(t);
            uint32_t s = SlotWordState(w);
            uint64_t g = SlotWordGen(w);
            if (s == kSlotParked || s == kSlotFetched) {
                live++;
                // parkTick is written before SlotStoreGen(..., kSlotParked) and
                // we acquired stateWord above; passing `g` into FailParkedSlotWithGen
                // guarantees slot-reuse ABA can never kill a newly parked task.
                const uint64_t parkTick = __atomic_load_n(&t->parkTick, __ATOMIC_RELAXED);
                if (tick - parkTick >= kWatchdogTimeoutTicks) {
                    if (FailParkedSlotWithGen(i, g)) {
                        CountUp(&ivars->cWatchdogFail);
                        timedOut++;
                    }
                }
            } else if (s == kSlotParking) {
                parking++;
            } else if (s == kSlotZombie) {
                // Keep kSlotZombie quarantined while the daemon connection is
                // still alive; reclamation happens only on matching late
                // completion (CompleteTaskFromDaemonEx -> cZombieLate) or
                // daemon disconnect / controller stop (AbortAllParkedTasks ->
                // cZombieExpired).
                zombies++;
            }
        }
    }

    if (timedOut != 0) {
        Log("watchdog: failed %u task(s) the daemon never answered", timedOut);
    }

    const uint32_t remainingLive = (live >= timedOut) ? (live - timedOut) : 0u;
    const uint64_t cParked = __atomic_load_n(&ivars->cParked, __ATOMIC_RELAXED);
    const uint64_t cCompleted = __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED);
    const uint64_t cWatchdogFail = __atomic_load_n(&ivars->cWatchdogFail, __ATOMIC_RELAXED);
    const uint64_t cAborted = __atomic_load_n(&ivars->cAborted, __ATOMIC_RELAXED);
    const bool due = (tick - ivars->lastStatsTick) >= 15;
    const bool changed = (cParked != ivars->lastLoggedParked) ||
                         (cCompleted != ivars->lastLoggedCompleted) ||
                         (cWatchdogFail != ivars->lastLoggedWatchdogFail) ||
                         (cAborted != ivars->lastLoggedAborted);
    if (timedOut != 0 || (due && (changed || remainingLive != 0 || zombies != 0))) {
        ivars->lastStatsTick = tick;
        ivars->lastLoggedParked = cParked;
        ivars->lastLoggedCompleted = cCompleted;
        ivars->lastLoggedWatchdogFail = cWatchdogFail;
        ivars->lastLoggedAborted = cAborted;
        Log("stats: parked=%llu full=%llu fetched=%llu completed=%llu "
            "wdFail=%llu aborted=%llu zLate=%llu zExpired=%llu "
            "inflight=%u zombies=%u",
            cParked,
            __atomic_load_n(&ivars->cParkFull, __ATOMIC_RELAXED),
            __atomic_load_n(&ivars->cFetched, __ATOMIC_RELAXED),
            cCompleted,
            cWatchdogFail,
            cAborted,
            __atomic_load_n(&ivars->cZombieLate, __ATOMIC_RELAXED),
            __atomic_load_n(&ivars->cZombieExpired, __ATOMIC_RELAXED),
            remainingLive, zombies);
    }

    // Re-arm the timer only while tasks remain active; otherwise disarm for
    // 0 wakeups/sec at idle using a Dekker SEQ_CST fence + re-scan so no
    // concurrent ParkTaskForDaemon can slip past unguarded.
    bool shouldKeepArmed = (remainingLive > 0 || parking > 0);
    if (!shouldKeepArmed) {
        __atomic_store_n(&ivars->watchdogTimerArmed, 0u, __ATOMIC_RELEASE);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        bool sawNewWork = false;
        for (uint32_t wIdx = 0; wIdx < 4u && !sawNewWork; wIdx++) {
            uint64_t mask = __atomic_load_n(&ivars->busySlotMask[wIdx], __ATOMIC_ACQUIRE);
            while (mask != 0ull) {
                const uint32_t bit = (uint32_t)__builtin_ctzll(mask);
                mask &= (mask - 1ull);
                const uint32_t s = SlotState(&ivars->tasks[(wIdx << 6u) | bit]);
                if (s == kSlotParking || s == kSlotParked || s == kSlotFetched) {
                    sawNewWork = true;
                    break;
                }
            }
        }
        if (sawNewWork) {
            uint32_t expected = 0u;
            shouldKeepArmed = __atomic_compare_exchange_n(
                &ivars->watchdogTimerArmed, &expected, 1u,
                false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        }
    }

    if (shouldKeepArmed &&
        ivars->watchdogTimer != nullptr &&
        __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) &&
        !__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE)) {
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        const uint64_t intervalNs = (uint64_t)kWatchdogIntervalMs * 1000000ull;
        const uint64_t leewayNs = (uint64_t)kWatchdogLeewayMs * 1000000ull;
        ivars->watchdogTimer->WakeAtTime(kIOTimerClockUptimeRaw, now + intervalNs, leewayNs);
    }
}

void
IMPL(xVolumeDext, WatchdogTimerOccurred)
{
    (void)action;
    (void)time;
    RunWatchdogTick();
}

void
xVolumeDext::WatchdogLoop()
{
    Log("watchdog: running fallback loop (interval %ums, timeout ~%us)",
        (unsigned)kWatchdogIntervalMs,
        (unsigned)(kWatchdogIntervalMs * kWatchdogTimeoutTicks / 1000));
    while (ivars != nullptr && __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE)) {
        // Sleep in 100ms slices so Stop() drains watchdogQueue promptly (<= 100ms).
        for (uint32_t step = 0; step < (kWatchdogIntervalMs / 100u); step++) {
            if (ivars == nullptr || !__atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE)) break;
            IOSleep(100);
        }
        if (ivars == nullptr || !__atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE)) break;
        RunWatchdogTick();
    }
    Log("watchdog: stopped");
}

void
xVolumeDext::AbortParkedTasksUpToGeneration(uint64_t maxTargetGen,
                                          bool reclaimZombies,
                                          const char * reason)
{
    uint32_t n = 0, reclaimed = 0;
    auto sweepAllSlots = [&]() {
        for (uint32_t i = 0; i < kXVolumeRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            uint64_t w = SlotLoad(t);
            uint32_t s = SlotWordState(w);
            uint64_t g = SlotWordGen(w);
            if (s == kSlotParked || s == kSlotFetched) {
                const uint64_t slotTargetGen = __atomic_load_n(&t->targetGen, __ATOMIC_RELAXED);
                if (maxTargetGen == ~0ull || slotTargetGen <= maxTargetGen) {
                    if (FailParkedSlotWithGen(i, g)) {
                        CountUp(&ivars->cAborted);
                        n++;
                    }
                }
            }
            if (reclaimZombies) {
                // Only runs when the daemon disconnects (or the controller stops):
                // nothing can write a quarantined slot's arena window any more.
                // Reclaim kSlotZombie directly, AND mark any concurrently-aborting
                // watchdog kSlotCompleting slot as kSlotCompletingReclaimed so
                // it transitions directly to kSlotFree on completion.
                w = SlotLoad(t);
                s = SlotWordState(w);
                g = SlotWordGen(w);
                if (s == kSlotZombie && TryReclaimSlotToFree(ivars, i, g, kSlotZombie)) {
                    CountUp(&ivars->cZombieExpired);
                    reclaimed++;
                } else if (s == kSlotCompleting &&
                           SlotCASGen(t, g, kSlotCompleting, kSlotCompletingReclaimed)) {
                    CountUp(&ivars->cZombieExpired);
                    reclaimed++;
                }
            }
        }
    };

    sweepAllSlots();
    if (maxTargetGen == ~0ull) {
        EnterRingMaintenance(ivars);
        // Zero tail before head so concurrent HasPendingTasks() never observes
        // head == 0 < oldTail (spurious true).
        __atomic_store_n(&ivars->parkedTail, 0ull, __ATOMIC_RELEASE);
        __atomic_store_n(&ivars->parkedHead, 0ull, __ATOMIC_RELEASE);
        ivars->cachedParkedHead = 0ull;
        LeaveRingMaintenance(ivars);
    }
    // Second sweep catches any slot that raced from kSlotParking -> kSlotParked
    // (or was popped into kSlotFetched) during the first pass.
    sweepAllSlots();

    if (n != 0 || reclaimed != 0) {
        Log("aborted %u parked task(s), reclaimed %u zombie slot(s): %s",
            n, reclaimed, reason);
    }
}

void
xVolumeDext::AbortAllParkedTasks(const char * reason)
{
    AbortParkedTasksUpToGeneration(~0ull, true, reason);
}

struct ClaimedAbortBatch
{
    uint32_t count;
    uint32_t indices[kXVolumeRequestSlotCount];
    uint64_t slotGens[kXVolumeRequestSlotCount];
    uint8_t  wasFetched[kXVolumeRequestSlotCount];
};

static void
FinishClaimedAbortBatch(xVolumeDext * ctrl,
                        xVolumeDext_IVars * ivars,
                        const ClaimedAbortBatch & batch)
{
    for (uint32_t k = 0; k < batch.count; k++) {
        const uint32_t index = batch.indices[k];
        const uint64_t slotGen = batch.slotGens[k];
        ParkedTask * t = &ivars->tasks[index];

        SCSIUserParallelResponse resp = {};
        resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
        resp.fTargetID = t->targetID;
        resp.fControllerTaskIdentifier = t->controllerTaskID;
        resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
        resp.fBytesTransferred = 0;

        OSAction * completion = t->completion;
        t->completion = nullptr;
        t->dataPtr = nullptr;
        t->dataLen = 0;

        CompleteAndReleaseTaskBuffer(t->dataMD, [&] {
            if (completion != nullptr) {
                ctrl->ParallelTaskCompletion(completion, resp);
                completion->release();
            }
        });

        if (batch.wasFetched[k] != 0) {
            t->zombieTick = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
            if (!SlotCASGen(t, slotGen, kSlotCompleting, kSlotZombie)) {
                (void)TryReclaimSlotToFree(ivars, index, slotGen, kSlotCompletingReclaimed);
            }
        } else {
            ReleaseSlotToFree(ivars, index, slotGen);
        }
    }
}

// Claims matching Parked/Fetched slots into kSlotCompleting synchronously on
// the caller's queue using 64-bit generation-pinned CAS (eliminating ABA on
// slot reuse), then dispatches ParallelTaskCompletion onto publishQueue so TMF
// handlers running on Default queue never deadlock ABBA with XNU's IOWorkLoop.
static uint32_t
ClaimAndScheduleParkedAbort(xVolumeDext * ctrl,
                            xVolumeDext_IVars * ivars,
                            uint64_t targetID,
                            uint64_t lun,
                            uint64_t controllerTaskID)
{
    (void)lun; // single LUN per target for now
    ClaimedAbortBatch batch = {};
    for (uint32_t wIdx = 0; wIdx < 4u; wIdx++) {
        uint64_t mask = __atomic_load_n(&ivars->busySlotMask[wIdx], __ATOMIC_ACQUIRE);
        while (mask != 0ull) {
            const uint32_t bit = (uint32_t)__builtin_ctzll(mask);
            mask &= (mask - 1ull);
            const uint32_t i = (wIdx << 6u) | bit;
            ParkedTask * t = &ivars->tasks[i];
            uint64_t w = SlotLoad(t);
            uint32_t s = SlotWordState(w);
            uint64_t g = SlotWordGen(w);
            if (s != kSlotParked && s != kSlotFetched) continue;
            const uint64_t slotTargetID = __atomic_load_n(&t->targetID, __ATOMIC_RELAXED);
            if (slotTargetID != targetID) continue;
            if (controllerTaskID != 0 &&
                __atomic_load_n(&t->controllerTaskID, __ATOMIC_RELAXED) != controllerTaskID) continue;

            bool wasFetched = false;
            if (s == kSlotParked && SlotCASGen(t, g, kSlotParked, kSlotCompleting)) {
                wasFetched = false;
            } else if (s == kSlotFetched && SlotCASGen(t, g, kSlotFetched, kSlotCompleting)) {
                wasFetched = true;
            } else {
                continue;
            }
            batch.indices[batch.count] = i;
            batch.slotGens[batch.count] = g;
            batch.wasFetched[batch.count] = wasFetched ? 1 : 0;
            batch.count++;
            CountUp(&ivars->cAborted);
        }
    }

    if (batch.count == 0) {
        return 0;
    }

    if (__atomic_load_n(&ivars->controllerStopping, __ATOMIC_ACQUIRE) ||
        ivars->publishQueue == nullptr) {
        FinishClaimedAbortBatch(ctrl, ivars, batch);
        return batch.count;
    }

    ctrl->retain();
    ivars->publishQueue->DispatchAsync(^{
        FinishClaimedAbortBatch(ctrl, ivars, batch);
        ctrl->release();
    });
    return batch.count;
}

uint32_t
xVolumeDext::AbortParkedTasksFor(uint64_t targetID, uint64_t lun)
{
    return ClaimAndScheduleParkedAbort(this, ivars, targetID, lun, 0);
}

static void
CompleteTaskInternal(xVolumeDext * ctrl,
                     xVolumeDext_IVars * ivars,
                     uint8_t * arenaBase,
                     uint64_t taskTag,
                     uint32_t slotHint,
                     uint32_t scsiStatus,
                     uint32_t dataLength,
                     uint32_t senseLength,
                     uint32_t * outFreedSlot,
                     bool * outDidComplete,
                     uint64_t * deferredClearMask = nullptr)
{
    auto reclaimAbortedSlot = [&](ParkedTask * t, uint32_t idx, uint64_t g) {
        for (;;) {
            uint64_t w2 = SlotLoad(t);
            if (SlotWordGen(w2) != g) break;
            uint32_t s2 = SlotWordState(w2);
            if (s2 == kSlotCompleting) {
                if (SlotCASGen(t, g, kSlotCompleting, kSlotCompletingReclaimed)) {
                    CountUp(&ivars->cZombieLate);
                    break;
                }
                continue;
            }
            if (s2 == kSlotZombie) {
                if (TryReclaimSlotToFree(ivars, idx, g, kSlotZombie)) {
                    CountUp(&ivars->cZombieLate);
                    *outFreedSlot = idx;
                }
                break;
            }
            break;
        }
    };

    auto tryCompleteAt = [&](uint32_t i) -> bool {
        ParkedTask * t = &ivars->tasks[i];
        for (;;) {
            uint64_t w = SlotLoad(t);
            uint32_t s = SlotWordState(w);
            uint64_t g = SlotWordGen(w);
            // taskTag is stable for any state past Parking within generation `g`.
            if (s == kSlotFree || s == kSlotParking) return false;
            // SlotLoad above already performed __ATOMIC_ACQUIRE, synchronizing with
            // ParkTaskForDaemon's __ATOMIC_RELEASE store of kSlotParked after taskTag.
            if (__atomic_load_n(&t->taskTag, __ATOMIC_RELAXED) != taskTag) return false;

            if (__builtin_expect(s == kSlotFetched, 1)) {
                // Fast path: generation-pinned CAS proves generation `g` did not
                // change while reading taskTag, avoiding two extra acquire loads.
                uint64_t expected = MakeSlotWord(g, kSlotFetched);
                if (!__atomic_compare_exchange_n(&t->stateWord, &expected,
                                                 MakeSlotWord(g, kSlotCompleting),
                                                 false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
                    if (SlotWordGen(expected) != g) {
                        // Slot recycled to a newer generation mid-check; re-inspect.
                        continue;
                    }
                    reclaimAbortedSlot(t, i, g);
                    return true;
                }
            } else if (s == kSlotZombie || s == kSlotCompleting || s == kSlotCompletingReclaimed) {
                if (SlotWordGen(SlotLoad(t)) != g) continue;
                // Watchdog/TMF/abort already claimed or finished this task; hand
                // off late reclamation (kSlotCompleting -> kSlotCompletingReclaimed
                // or kSlotZombie -> kSlotFree) so the slot can never leak as zombie.
                reclaimAbortedSlot(t, i, g);
                return true;
            } else {
                return false;
            }

            SCSIUserParallelResponse resp = {};
            resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
            resp.fTargetID = t->targetID;
            resp.fControllerTaskIdentifier = t->controllerTaskID;
            resp.fServiceResponse  = kSCSIServiceResponse_TASK_COMPLETE;
            resp.fCompletionStatus = (scsiStatus == 0) ? kSCSITaskStatus_GOOD
                                                       : kSCSITaskStatus_CHECK_CONDITION;

            const uint8_t * slot = arenaBase
                ? arenaBase + ((uint64_t)i * kXVolumeSlotPayloadBytes) : nullptr;

            // A block READ/WRITE is all-or-error. Never return GOOD after a short
            // backend read, an invalid payload count or a missing destination.
            // Such a response can leave APFS consuming incomplete metadata.
            bool invalidGood = scsiStatus == 0 &&
                (dataLength != t->transferLength ||
                 dataLength > t->dataLen || dataLength > kXVolumeSlotPayloadBytes ||
                 (dataLength > 0 && (slot == nullptr || t->dataPtr == nullptr)));
            if (invalidGood) {
                resp.fServiceResponse = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
                resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
            }

            if (invalidGood) {
                resp.fBytesTransferred = 0;
            } else if (scsiStatus != 0 && senseLength > 0 && slot != nullptr) {
                uint32_t n = senseLength > kMaxSenseBufferSize ? kMaxSenseBufferSize : senseLength;
                if (n > 255) n = 255; // fSenseLength is a uint8_t
                memcpy(resp.fSenseBuffer, slot, n);
                resp.fSenseLength = (uint8_t)n;
            } else if (scsiStatus == 0 && t->direction == kXVolumeDirectionRead && dataLength > 0 &&
                       slot != nullptr && t->dataPtr != nullptr) {
                uint64_t n = dataLength;
                if (n > t->dataLen) n = t->dataLen;
                if (n > kXVolumeSlotPayloadBytes) n = kXVolumeSlotPayloadBytes;
                memcpy(t->dataPtr, slot, (size_t)n);
                resp.fBytesTransferred = n;
            } else if (scsiStatus == 0) {
                resp.fBytesTransferred = dataLength;
            }

            OSAction * completion = t->completion;
            t->completion = nullptr;
            t->dataPtr = nullptr; t->dataLen = 0;
            *outDidComplete = true;

            CompleteAndReleaseTaskBuffer(t->dataMD, [&] {
                if (completion != nullptr) {
                    ctrl->ParallelTaskCompletion(completion, resp);
                    completion->release();
                }
            });
            if (deferredClearMask != nullptr) {
                SlotStoreGen(&ivars->tasks[i], g, kSlotFree);
                deferredClearMask[i >> 6u] |= (1ull << (i & 63u));
            } else {
                ReleaseSlotToFree(ivars, i, g);
            }
            *outFreedSlot = i;
            return true;
        }
    };

    if (slotHint < kXVolumeRequestSlotCount && tryCompleteAt(slotHint)) {
        return;
    }
    // Fallback when slotHint is absent (~0u) or stale: scan occupied bits first
    // (O(active)), then scan unmasked slots for whitebox tests that bypass parking.
    uint64_t scanned[4] = {};
    for (uint32_t wIdx = 0; wIdx < 4u; wIdx++) {
        uint64_t mask = __atomic_load_n(&ivars->busySlotMask[wIdx], __ATOMIC_ACQUIRE);
        scanned[wIdx] = mask;
        while (mask != 0ull) {
            const uint32_t bit = (uint32_t)__builtin_ctzll(mask);
            mask &= (mask - 1ull);
            const uint32_t i = (wIdx << 6u) | bit;
            if (i == slotHint) continue;
            if (tryCompleteAt(i)) return;
        }
    }
    for (uint32_t wIdx = 0; wIdx < 4u; wIdx++) {
        uint64_t rem = ~scanned[wIdx];
        while (rem != 0ull) {
            const uint32_t bit = (uint32_t)__builtin_ctzll(rem);
            rem &= (rem - 1ull);
            const uint32_t i = (wIdx << 6u) | bit;
            if (i == slotHint) continue;
            if (tryCompleteAt(i)) return;
        }
    }
    Log("CompleteTaskFromDaemon: unknown tag %llu", taskTag);
}

void
xVolumeDext::CompleteTaskWithSlotHint(uint64_t taskTag, uint32_t slotHint,
                                    uint32_t scsiStatus, uint32_t dataLength,
                                    uint32_t senseLength)
{
    uint8_t * arenaBase = __atomic_load_n(&ivars->arena, __ATOMIC_ACQUIRE);
    uint32_t freedSlot = kXVolumeRequestSlotCount;
    bool didComplete = false;
    CompleteTaskInternal(this, ivars, arenaBase, taskTag, slotHint,
                         scsiStatus, dataLength, senseLength,
                         &freedSlot, &didComplete);
    if (didComplete) {
        const uint64_t prev = __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->cCompleted, prev + 1ull, __ATOMIC_RELAXED);
    }
    if (freedSlot < kXVolumeRequestSlotCount) {
        // Pull allocCursor down toward the lowest freed slot so low-QD workloads
        // keep reusing slots 0..QD-1 (shrinking shared-arena working set and TLB
        // pressure from 16 MiB to QD * 64 KiB). ABA-safe via 60-bit slot generation.
        PullBackAllocCursor(ivars, freedSlot);
    }
}

void
xVolumeDext::CompleteTaskFromDaemonEx(uint64_t taskTag, uint32_t scsiStatus,
                                    uint32_t dataLength, uint32_t senseLength)
{
    CompleteTaskWithSlotHint(taskTag, ~0u, scsiStatus, dataLength, senseLength);
}

void
xVolumeDext::CompleteTaskBatchFromDaemon(const void * items, uint32_t count)
{
    if (items == nullptr || count == 0) return;
    if (count > kXVolumeBatchMaxItems) count = kXVolumeBatchMaxItems;
    const XVolumeCompleteBatchItem * batch = static_cast<const XVolumeCompleteBatchItem *>(items);
    uint8_t * arenaBase = __atomic_load_n(&ivars->arena, __ATOMIC_ACQUIRE);
    uint32_t batchCompleted = 0;
    uint32_t minFreedSlot = kXVolumeRequestSlotCount;
    uint64_t clearMask[4] = {};
    for (uint32_t k = 0; k < count; k++) {
        if (k + 1u < count) {
            const uint32_t nextSlot = batch[k + 1u].slotIndex;
            if (nextSlot < kXVolumeRequestSlotCount) {
                __builtin_prefetch(&ivars->tasks[nextSlot], 1, 1);
                if (arenaBase != nullptr && batch[k + 1u].dataLength > 0u) {
                    __builtin_prefetch(arenaBase + ((uint64_t)nextSlot * kXVolumeSlotPayloadBytes), 0, 1);
                }
            }
        }
        uint32_t freedSlot = kXVolumeRequestSlotCount;
        bool didComplete = false;
        CompleteTaskInternal(this, ivars, arenaBase,
                             batch[k].taskTag,
                             batch[k].slotIndex,
                             batch[k].scsiStatus,
                             batch[k].dataLength,
                             batch[k].senseLength,
                             &freedSlot,
                             &didComplete,
                             clearMask);
        if (didComplete) batchCompleted++;
        if (freedSlot < minFreedSlot) minFreedSlot = freedSlot;
    }
    // Coalesce up to 32 per-slot busySlotMask bit clears into at most 4 word
    // atomic RMWs, slashing cross-core contention with TryClaimFreeSlot.
    for (uint32_t w = 0; w < 4u; w++) {
        if (clearMask[w] != 0ull) {
            __atomic_fetch_and(&ivars->busySlotMask[w], ~clearMask[w], __ATOMIC_RELEASE);
        }
    }
    if (batchCompleted > 0) {
        const uint64_t prev = __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED);
        __atomic_store_n(&ivars->cCompleted, prev + batchCompleted, __ATOMIC_RELAXED);
    }
    if (minFreedSlot < kXVolumeRequestSlotCount) {
        PullBackAllocCursor(ivars, minFreedSlot);
    }
}

// Parks a task for the daemon. Takes `parallelRequest` by const reference to
// avoid copying the ~120-byte DriverKit struct on every I/O. Uses wait-free LSE
// fetch_or on busySlotMask[4] for O(1) slot allocation, lock-free Seqlock +
// Dekker geometry verification (zero geometryLock RMWs), and a lock-free SPSC
// ring fast path (zero parkedLock RMWs) in steady-state I/O.
static bool
ParkTaskForDaemonImpl(xVolumeDext * ctrl,
                      xVolumeDext_IVars * ivars,
                      const SCSIUserParallelTask & parallelRequest,
                      OSAction * completion,
                      uint32_t direction,
                      uint32_t transferLength,
                      IOBufferMemoryDescriptor * dataMD,
                      uint8_t * dataPtr,
                      uint64_t dataLen,
                      uint8_t * preloadedArena = nullptr,
                      uint64_t snapTargetGen = 0ull,
                      uint64_t snapGeomSeq = ~0ull)
{
    uint8_t * arenaBase = preloadedArena != nullptr
        ? preloadedArena
        : __atomic_load_n(&ivars->arena, __ATOMIC_ACQUIRE);
    if (__builtin_expect(arenaBase == nullptr, 0)) {
        Log("ParkTaskForDaemon: no arena (daemon never connected)");
        return false;
    }

#if !XVOLUME_DEXT_RAM_DISK
    if (__builtin_expect(snapGeomSeq == ~0ull, 0)) {
        uint32_t bs = 0;
        uint64_t bc = 0;
        bool present = false;
        ReadGeometrySnapshotEx(ivars, &bs, &bc, &present, &snapTargetGen, &snapGeomSeq);
        if (__builtin_expect(!present, 0)) {
            return false;
        }
    }
#endif

    const uint32_t start = __atomic_load_n(&ivars->allocCursor, __ATOMIC_RELAXED) &
                           (kXVolumeRequestSlotCount - 1);
    uint32_t i = 0;
    uint64_t slotGen = 0;
    if (__builtin_expect(!TryClaimFreeSlot(ivars, start, &i, &slotGen), 0)) {
        CountUp(&ivars->cParkFull);
        return false;
    }
    __atomic_store_n(&ivars->allocCursor, (i + 1u) & (kXVolumeRequestSlotCount - 1), __ATOMIC_RELAXED);

    ParkedTask * t = &ivars->tasks[i];
    uint8_t * slot = arenaBase + ((uint64_t)i * kXVolumeSlotPayloadBytes);
    if (direction == kXVolumeDirectionWrite && dataPtr != nullptr && transferLength > 0) {
        uint64_t n = transferLength;
        if (n > dataLen) n = dataLen;
        if (n > kXVolumeSlotPayloadBytes) n = kXVolumeSlotPayloadBytes;
        memcpy(slot, dataPtr, (size_t)n);
    }

    __atomic_store_n(&t->parkTick,
                     __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED),
                     __ATOMIC_RELAXED);
    t->completion       = completion;
    if (completion != nullptr) completion->retain();
    t->dataMD           = dataMD;   // ownership transfers to the slot
    t->dataPtr          = dataPtr;
    t->dataLen          = dataLen;
    t->direction        = direction;
    __atomic_store_n(&t->targetID, parallelRequest.fTargetID, __ATOMIC_RELAXED);
    __atomic_store_n(&t->controllerTaskID, parallelRequest.fControllerTaskIdentifier, __ATOMIC_RELAXED);
    t->transferLength   = transferLength;
    t->cdbLength        = parallelRequest.fCommandSize;
    memcpy(t->cdb, parallelRequest.fCommandDescriptorBlock, 16);
    __atomic_store_n(&t->targetGen, snapTargetGen, __ATOMIC_RELAXED);

    const uint64_t assignedTag = __atomic_load_n(&ivars->nextTaskTag, __ATOMIC_RELAXED) + 1ull;
    __atomic_store_n(&ivars->nextTaskTag, assignedTag, __ATOMIC_RELAXED);
    __atomic_store_n(&t->taskTag, assignedTag, __ATOMIC_RELEASE);
    SlotStoreGen(t, slotGen, kSlotParked); // release: fields visible before state

    // Dekker fence #1 (SEQ_CST): simultaneously orders
    //  (1) producerInRing=1 before reading ringMaintenance
    //  (2) busySlotMask + kSlotParked before reading geometrySeq (Dekker vs Unpublish/Stop)
    //  (3) busySlotMask + kSlotParked before reading watchdogTimerArmed
    // Checking geometrySeq BEFORE pushing to parkedRing guarantees no concurrent
    // FetchPendingTaskBatch can pop this slot into kSlotFetched if we lost an
    // UnpublishLUN or Stop race.
    __atomic_store_n(&ivars->producerInRing, 1u, __ATOMIC_RELAXED);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);

#if !XVOLUME_DEXT_RAM_DISK
    while (__builtin_expect(__atomic_load_n(&ivars->geometrySeq, __ATOMIC_ACQUIRE) != snapGeomSeq, 0)) {
        __atomic_store_n(&ivars->producerInRing, 0u, __ATOMIC_RELEASE);
        AcquireGeometryLock(&ivars->geometryLock);
        const bool stillPresent = kMediumPresent;
        const uint64_t curGen = __atomic_load_n(&ivars->desiredGeneration, __ATOMIC_RELAXED);
        const uint64_t curSeq = __atomic_load_n(&ivars->geometrySeq, __ATOMIC_RELAXED);
        ReleaseGeometryLock(&ivars->geometryLock);
        if (!stillPresent || curGen != snapTargetGen) {
            if (SlotCASGen(t, slotGen, kSlotParked, kSlotParking)) {
                t->completion = nullptr;
                if (completion != nullptr) completion->release();
                t->dataMD  = nullptr;
                t->dataPtr = nullptr;
                t->dataLen = 0;
                ReleaseSlotToFree(ivars, i, slotGen);
                return false;
            }
            // Abort/watchdog already claimed kSlotParked -> kSlotCompleting and
            // owns completion delivery + dataMD release.
            return true;
        }
        // Benign idempotent SetLUNGeometry with unchanged generation; re-arm
        // producerInRing and re-verify geometrySeq.
        snapGeomSeq = curSeq;
        __atomic_store_n(&ivars->producerInRing, 1u, __ATOMIC_RELAXED);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
    }
#endif

    bool pushedFast = false;
    if (__builtin_expect(__atomic_load_n(&ivars->ringMaintenance, __ATOMIC_ACQUIRE) == 0u, 1)) {
        const uint64_t tail = __atomic_load_n(&ivars->parkedTail, __ATOMIC_RELAXED);
        uint64_t headSnap = ivars->cachedParkedHead;
        if (__builtin_expect((tail - headSnap) >= kParkedRingCapacity, 0)) {
            headSnap = __atomic_load_n(&ivars->parkedHead, __ATOMIC_ACQUIRE);
            ivars->cachedParkedHead = headSnap;
        }
        if (__builtin_expect((tail - headSnap) < kParkedRingCapacity, 1)) {
            ParkedRingEntry ringEntry = { assignedTag, i, 0 };
            ivars->parkedRing[tail & (kParkedRingCapacity - 1)] = ringEntry;
            __atomic_store_n(&ivars->parkedTail, tail + 1ull, __ATOMIC_RELEASE);
            pushedFast = true;
        }
    }
    __atomic_store_n(&ivars->producerInRing, 0u, __ATOMIC_RELEASE);

    if (__builtin_expect(!pushedFast, 0)) {
        EnterRingMaintenance(ivars);
        if (SlotLoad(t) == MakeSlotWord(slotGen, kSlotParked)) {
            uint64_t head = __atomic_load_n(&ivars->parkedHead, __ATOMIC_ACQUIRE);
            uint64_t tail = __atomic_load_n(&ivars->parkedTail, __ATOMIC_ACQUIRE);
            if ((tail - head) >= kParkedRingCapacity) {
                // Compact stale (aborted / watchdog-failed) entries in place before
                // appending. At most 255 other slots can currently be in kSlotParked,
                // so compaction strictly frees >= 257 entries without dropping FIFO order.
                uint64_t writePos = head;
                for (uint64_t pos = head; pos < tail; pos++) {
                    ParkedRingEntry existing = ivars->parkedRing[pos & (kParkedRingCapacity - 1)];
                    if (existing.slotIndex < kXVolumeRequestSlotCount) {
                        ParkedTask * et = &ivars->tasks[existing.slotIndex];
                        if (SlotState(et) == kSlotParked &&
                            __atomic_load_n(&et->taskTag, __ATOMIC_RELAXED) == existing.taskTag) {
                            ivars->parkedRing[writePos & (kParkedRingCapacity - 1)] = existing;
                            writePos++;
                        }
                    }
                }
                tail = writePos;
                __atomic_store_n(&ivars->parkedTail, tail, __ATOMIC_RELEASE);
            }
            ivars->cachedParkedHead = head;
            ParkedRingEntry ringEntry = { assignedTag, i, 0 };
            ivars->parkedRing[tail & (kParkedRingCapacity - 1)] = ringEntry;
            __atomic_store_n(&ivars->parkedTail, tail + 1ull, __ATOMIC_RELEASE);
        }
        LeaveRingMaintenance(ivars);
    }

    // Single-writer relaxed update on Default queue (zero atomic RMW).
    const uint64_t prevParked = __atomic_load_n(&ivars->cParked, __ATOMIC_RELAXED);
    __atomic_store_n(&ivars->cParked, prevParked + 1ull, __ATOMIC_RELAXED);

    // Dekker fence #2 (SEQ_CST): orders parkedTail store before notifyArmed load
    // (paired with ArmTaskNotification) and covers watchdogTimerArmed on slow path.
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (__builtin_expect(__atomic_load_n(&ivars->watchdogTimerArmed, __ATOMIC_ACQUIRE) == 0u, 0)) {
        ctrl->ArmWatchdogIfNeeded();
    }
    if (__builtin_expect(__atomic_load_n(&ivars->notifyArmed, __ATOMIC_ACQUIRE) != 0u, 0)) {
        ctrl->SignalTaskAvailableIfArmed();
    }
    return true;
}

kern_return_t
IMPL(xVolumeDext, UserProcessParallelTask)
{
    const uint8_t * cdb = parallelRequest.fCommandDescriptorBlock;
    const uint8_t   op  = cdb[0];

    // fBufferIOVMAddr is a DMA address, never a CPU pointer. Acquire the task's
    // data descriptor lazily — ONLY after target, LUN, opcode, media-presence,
    // LBA range, and controller transfer-limit checks pass, and never for
    // zero-payload commands (bus-scan non-targets, TUR, START STOP UNIT,
    // PREVENT ALLOW MEDIUM REMOVAL, SYNCHRONIZE CACHE, or rejected requests).
    // On < 27.3, every UserGetDataBuffer call allocates a kernel descriptor and
    // Mach send right (FB24326124), so avoiding unnecessary descriptor creation
    // minimizes kernel surface and avoids failing non-data commands when data
    // buffers are unavailable.
    IOBufferMemoryDescriptor * dataMD = nullptr;
    uint8_t * buf   = nullptr;
    uint64_t  avail = parallelRequest.fRequestedTransferCount;
    bool segmentTruncated = false;
    const uint32_t maxTransferBytes = ivars->effectiveMaxSegmentBytes > 0
        ? ivars->effectiveMaxSegmentBytes
        : SelectControllerTransferLimits(ivars->softwareIOEnabled).maxTransferBytes;

    auto acquireDataBuffer = [&]() -> bool {
        if (avail == 0 || buf != nullptr) {
            return true;
        }
        kern_return_t bret = kIOReturnUnsupported;
#if XVOLUME_HAS_COPY_DATA_BUFFER
        if (__builtin_available(driverkit 27.3, *)) {
            bret = UserCopyDataBuffer(parallelRequest.fTargetID,
                                     parallelRequest.fControllerTaskIdentifier, &dataMD);
        }
#endif
#if XVOLUME_HAS_27_2_DATA_BUFFER
        if (bret == kIOReturnUnsupported) {
            bret = UserGetDataBuffer(parallelRequest.fTargetID,
                                    parallelRequest.fControllerTaskIdentifier, &dataMD);
        }
#endif
        if (bret == kIOReturnSuccess && dataMD != nullptr) {
            IOAddressSegment seg = {};
            if (dataMD->GetAddressRange(&seg) == kIOReturnSuccess && seg.address != 0) {
                buf = reinterpret_cast<uint8_t *>(seg.address);
                if (seg.length < avail) {
                    // We can only move ONE physical segment (FB23814092). Never
                    // silently complete a shortened read/write: flag the segment
                    // mismatch so READ/WRITE returns an explicit CHECK CONDITION.
                    segmentTruncated = true;
                    CountUp(&ivars->cTruncated);
                    Log("TRUNCATED transfer: op=0x%02x requested=%llu segment=%llu "
                        "(short by %llu)",
                        op, avail, seg.length, avail - seg.length);
                    avail = seg.length;
                }
                return true;
            }
        } else {
            Log("task data buffer unavailable: 0x%x", bret);
        }
        return false;
    };

#if XVOLUME_DEXT_TRACE_TASKS
    Log("task: target=%llu op=0x%02x reqLen=%llu",
        parallelRequest.fTargetID, op, avail);
#endif
    // Only LUN 0 exists on this target: check all 8 bytes of the SAM-5 LUN
    // representation in a single 64-bit load so non-zero LUNs (e.g. LUN 256 ->
    // 0x01 0x00 ...) are never aliased to LUN 0.
    uint64_t lunWord = 0;
    memcpy(&lunWord, parallelRequest.fLogicalUnitBytes, sizeof(lunWord));
    const bool lunZero = (lunWord == 0ull);

    // Lock-free seqlock geometry snapshot so concurrent SetLUNGeometry(0, 0) or
    // capacity updates can never produce a torn (blockSize, blockCount) pair or
    // underflow `lunBC - 1`, with zero spinlock RMWs on the 55k+/sec I/O path.
    uint32_t lunBS = 0;
    uint64_t lunBC = 0;
    bool lunPresent = false;
    uint64_t lunTargetGen = 0;
    uint64_t lunGeomSeq = 0;
    ReadGeometrySnapshotEx(ivars, &lunBS, &lunBC, &lunPresent, &lunTargetGen, &lunGeomSeq);

#if !XVOLUME_DEXT_RAM_DISK
    // Fast deferred path for READ(10/16), WRITE(10/16), and SYNCHRONIZE CACHE(10/16):
    // skips zero-initializing the 392-byte SCSIUserParallelResponse struct and avoids
    // copying SCSIUserParallelTask by value on the 99.99% normal data-plane path.
    if (__builtin_expect(parallelRequest.fTargetID == kVirtualTargetID && lunZero && lunPresent, 1)) {
        if (__builtin_expect(op == 0x28 || op == 0x88 || op == 0x2A || op == 0x8A, 1)) {
            const bool isWrite = (op == 0x2A || op == 0x8A);
            const bool is16    = (op == 0x88 || op == 0x8A);
            const uint64_t lba    = is16 ? GetBE64(&cdb[2]) : (uint64_t)GetBE32(&cdb[2]);
            const uint32_t blocks = is16 ? GetBE32(&cdb[10])
                                         : (uint32_t)((cdb[7] << 8) | cdb[8]);
            const uint64_t length = (uint64_t)blocks * lunBS;
            uint8_t * const arenaBase = __atomic_load_n(&ivars->arena, __ATOMIC_ACQUIRE);
            if (__builtin_expect(lba < lunBC && blocks <= (lunBC - lba) &&
                                 arenaBase != nullptr &&
                                 length <= avail && length <= maxTransferBytes &&
                                 length <= kXVolumeSlotPayloadBytes, 1)) {
                const bool bufOk = (length == 0) || acquireDataBuffer();
                if (__builtin_expect(bufOk && !segmentTruncated && length <= avail &&
                                     !(isWrite && length > 0 && buf == nullptr), 1)) {
                    if (__builtin_expect(ParkTaskForDaemonImpl(
                            this, ivars, parallelRequest, completion,
                            isWrite ? kXVolumeDirectionWrite : kXVolumeDirectionRead,
                            (uint32_t)length, dataMD, buf, length > 0 ? avail : 0,
                            arenaBase, lunTargetGen, lunGeomSeq), 1)) {
                        *response = kSCSIServiceResponse_Request_In_Process;
                        return kIOReturnSuccess;
                    }
                }
                SCSIUserParallelResponse resp = {};
                resp.version                   = kScsiUserParallelTaskResponseCurrentVersion1;
                resp.fTargetID                 = parallelRequest.fTargetID;
                resp.fControllerTaskIdentifier = parallelRequest.fControllerTaskIdentifier;
                resp.fServiceResponse          = kSCSIServiceResponse_TASK_COMPLETE;
                resp.fCompletionStatus         = kSCSITaskStatus_GOOD;
                if (!bufOk) {
                    resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
                    resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
                } else if (segmentTruncated || length > avail) {
                    resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                    resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
                } else if (isWrite && length > 0 && buf == nullptr) {
                    Log("WRITE with unmappable buffer: lba=%llu blocks=%u", lba, blocks);
                    resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                    resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x04, 0x08, 0x00);
                } else {
                    uint32_t curBS = 0; uint64_t curBC = 0; bool stillPresent = false;
                    ReadGeometrySnapshot(ivars, &curBS, &curBC, &stillPresent);
                    if (!stillPresent) {
                        resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                        resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
                    } else {
                        uint64_t suppressed = 0;
                        if (ShouldLogParkFull(ivars, &suppressed)) {
                            Log("park refused: op=0x%02x lba=%llu blocks=%u (TASK_SET_FULL, suppressed=%llu)",
                                op, lba, blocks, suppressed);
                        }
                        resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
                    }
                }
                if (resp.fCompletionStatus != kSCSITaskStatus_GOOD &&
                    resp.fCompletionStatus != kSCSITaskStatus_TASK_SET_FULL) {
                    Log("inline non-GOOD: op=0x%02x status=%u response=%u len=%llu sense=%02x/%02x/%02x",
                        op, resp.fCompletionStatus, resp.fServiceResponse,
                        parallelRequest.fRequestedTransferCount,
                        resp.fSenseLength > 2 ? (resp.fSenseBuffer[2] & 0x0F) : 0xFF,
                        resp.fSenseLength > 12 ? resp.fSenseBuffer[12] : 0xFF,
                        resp.fSenseLength > 13 ? resp.fSenseBuffer[13] : 0xFF);
                }
                CompleteAndReleaseTaskBuffer(dataMD, [&] { ParallelTaskCompletion(completion, resp); });
                *response = kSCSIServiceResponse_Request_In_Process;
                return kIOReturnSuccess;
            }
        } else if (op == 0x35 || op == 0x91) {
            if (__builtin_expect(ParkTaskForDaemonImpl(
                    this, ivars, parallelRequest, completion,
                    kXVolumeDirectionNone, 0, nullptr, nullptr, 0,
                    nullptr, lunTargetGen, lunGeomSeq), 1)) {
                *response = kSCSIServiceResponse_Request_In_Process;
                return kIOReturnSuccess;
            }
            SCSIUserParallelResponse resp = {};
            resp.version                   = kScsiUserParallelTaskResponseCurrentVersion1;
            resp.fTargetID                 = parallelRequest.fTargetID;
            resp.fControllerTaskIdentifier = parallelRequest.fControllerTaskIdentifier;
            resp.fServiceResponse          = kSCSIServiceResponse_TASK_COMPLETE;
            uint32_t curBS = 0; uint64_t curBC = 0; bool stillPresent = false;
            ReadGeometrySnapshot(ivars, &curBS, &curBC, &stillPresent);
            if (!stillPresent) {
                resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
                Log("inline non-GOOD: op=0x%02x status=%u response=%u len=%llu sense=%02x/%02x/%02x",
                    op, resp.fCompletionStatus, resp.fServiceResponse,
                    parallelRequest.fRequestedTransferCount,
                    resp.fSenseBuffer[2] & 0x0F, resp.fSenseBuffer[12], resp.fSenseBuffer[13]);
            } else {
                uint64_t suppressed = 0;
                if (ShouldLogParkFull(ivars, &suppressed)) {
                    Log("park refused: op=0x%02x (TASK_SET_FULL, suppressed=%llu)",
                        op, suppressed);
                }
                resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
            }
            CompleteAndReleaseTaskBuffer(dataMD, [&] { ParallelTaskCompletion(completion, resp); });
            *response = kSCSIServiceResponse_Request_In_Process;
            return kIOReturnSuccess;
        }
    }
#endif

    SCSIUserParallelResponse resp = {};
    // MANDATORY: if this version does not match, the kernel returns WITHOUT
    // completing the I/O — the task just hangs, with no error reported.
    resp.version                   = kScsiUserParallelTaskResponseCurrentVersion1;
    resp.fTargetID                 = parallelRequest.fTargetID;
    resp.fControllerTaskIdentifier = parallelRequest.fControllerTaskIdentifier;
    resp.fServiceResponse          = kSCSIServiceResponse_TASK_COMPLETE;
    resp.fCompletionStatus         = kSCSITaskStatus_GOOD;
    resp.fBytesTransferred         = 0;
    resp.fSenseLength              = 0;
    bool deferred = false; // true => daemon owns the completion now

    auto acquireDataBufferForInline = [&]() -> bool {
        if (acquireDataBuffer()) return true;
        // Applies to inline probe commands and both READ and WRITE: never report
        // GOOD if the payload buffer could not be mapped.
        resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
        return false;
    };

    const uint32_t reportBS = (lunBS != 0) ? lunBS : 512u;

    if (parallelRequest.fTargetID != kVirtualTargetID) {
        // The family scans every ID up to UserReportHighestSupportedDeviceID;
        // everything except our one virtual target must report "not present"
        // or the scan stalls waiting on us.
        resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        resp.fCompletionStatus = kSCSITaskStatus_DeviceNotPresent;
    } else if (!lunZero) {
        resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
        resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x25, 0x00); // LUN not supported
    } else switch (op) {
    case 0x1B: // START STOP UNIT
        break;

    case 0x1E: // PREVENT ALLOW MEDIUM REMOVAL — sent to removable devices;
        break; // nothing to lock on a virtual drive, succeed as a no-op

    case 0xA0: { // REPORT LUNS — one LUN, number 0
        if (!acquireDataBufferForInline()) break;
        uint8_t rl[16] = {};
        rl[3] = 8; // LUN list length: one 8-byte entry
        uint64_t n = avail < sizeof(rl) ? avail : sizeof(rl);
        if (buf && n) memcpy(buf, rl, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x00: // TEST UNIT READY
#if !XVOLUME_DEXT_RAM_DISK
        if (!lunPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
        }
#endif
        break;

    case 0x35: // SYNCHRONIZE CACHE (10)
    case 0x91: // SYNCHRONIZE CACHE (16)
#if XVOLUME_DEXT_RAM_DISK
        break; // RAM buffer is always coherent
#else
        if (!lunPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
        deferred = ParkTaskForDaemon(parallelRequest, completion,
                                     kXVolumeDirectionNone, 0, nullptr, nullptr, 0);
        if (!deferred) {
            AcquireGeometryLock(&ivars->geometryLock);
            const bool stillPresent = kMediumPresent;
            ReleaseGeometryLock(&ivars->geometryLock);
            if (!stillPresent) {
                resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            } else {
                uint64_t suppressed = 0;
                if (ShouldLogParkFull(ivars, &suppressed)) {
                    Log("park refused: op=0x%02x (TASK_SET_FULL, suppressed=%llu)",
                        op, suppressed);
                }
                resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
            }
        }
        break;
#endif

    // NOTE: advertising UNMAP does NOT fix the post-mount wedge — tested.
    // Every configuration where APFS works reports unmap support (hdiutil RAM
    // disk 0x10, internal disk 0x12) while this device reported 0, an exact
    // correlation across every run. Implementing it properly — VPD pages 0xB0
    // and 0xB2, LBPME in READ CAPACITY(16), and UNMAP (0x42) — moved
    // DKIOCGETFEATURES to 0x10 [unmap], confirmed with tools/dkflush.c, and
    // APFS still wedged on the second access. Reverted: it was diagnostic, and
    // claiming a capability we only no-op is not worth carrying. If unmap is
    // wanted later, forward it to the target rather than discarding it.
    case 0x12: { // INQUIRY
        uint8_t inq[64] = {};
        if (cdb[1] & 0x01) { // EVPD
            const uint8_t pageCode = cdb[2];
            if (pageCode == 0x00) {
                if (!acquireDataBufferForInline()) break;
                // Supported VPD Pages: 0x00, 0x80 (Serial), 0x83 (Device ID), 0xB0 (Block Limits)
                inq[0] = 0x00;
                inq[1] = 0x00;
                inq[3] = 0x04;
                inq[4] = 0x00;
                inq[5] = 0x80;
                inq[6] = 0x83;
                inq[7] = 0xB0;
                uint64_t n = avail < 8 ? avail : 8;
                if (buf && n) memcpy(buf, inq, (size_t)n);
                resp.fBytesTransferred = n;
            } else if (pageCode == 0x80) {
                if (!acquireDataBufferForInline()) break;
                // Unit Serial Number VPD page
                const char serial[] = "XVOLUME-DEXT-LUN0";
                const uint8_t serialLen = (uint8_t)(sizeof(serial) - 1);
                inq[0] = 0x00;
                inq[1] = 0x80;
                inq[2] = 0x00;
                inq[3] = serialLen;
                memcpy(&inq[4], serial, serialLen);
                uint64_t total = 4 + (uint64_t)serialLen;
                uint64_t n = avail < total ? avail : total;
                if (buf && n) memcpy(buf, inq, (size_t)n);
                resp.fBytesTransferred = n;
            } else if (pageCode == 0x83) {
                if (!acquireDataBufferForInline()) break;
                // Device Identification VPD page (T10 Vendor ID designator)
                const char designator[] = "XVOLUME xVolume Virtual XVOLUME-DEXT-LUN0";
                const uint8_t desigLen = (uint8_t)(sizeof(designator) - 1);
                inq[0] = 0x00;
                inq[1] = 0x83;
                inq[2] = 0x00;
                inq[3] = (uint8_t)(4 + desigLen);
                inq[4] = 0x02; // Code set: ASCII
                inq[5] = 0x01; // Association: LUN, Designator type: T10 vendor ID
                inq[6] = 0x00;
                inq[7] = desigLen;
                memcpy(&inq[8], designator, desigLen);
                uint64_t total = 8 + (uint64_t)desigLen;
                uint64_t n = avail < total ? avail : total;
                if (buf && n) memcpy(buf, inq, (size_t)n);
                resp.fBytesTransferred = n;
            } else if (pageCode == 0xB0) {
                if (!acquireDataBufferForInline()) break;
                // Block Limits VPD page (SBC-3): advertise maximum and optimal
                // transfer length matching the controller's effective single-segment
                // transfer cap (4 KiB when Software I/O is inactive; 64 KiB on 27.3+).
                uint32_t maxBlocks = ComputeVPDBlockLimitsMaxBlocks(maxTransferBytes, reportBS);
                inq[0] = 0x00;
                inq[1] = 0xB0;
                inq[2] = 0x00;
                inq[3] = 0x3C; // page length 60 bytes (total 64 bytes)
                inq[6] = 0x00;
                inq[7] = 0x01; // optimal transfer length granularity = 1 block
                PutBE32(&inq[8], maxBlocks);  // maximum transfer length
                PutBE32(&inq[12], maxBlocks); // optimal transfer length
                uint64_t n = avail < 64 ? avail : 64;
                if (buf && n) memcpy(buf, inq, (size_t)n);
                resp.fBytesTransferred = n;
            } else {
                resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            }
            break;
        }
        if (!acquireDataBufferForInline()) break;
        inq[0] = 0x00;  // direct-access block device
        // FIXED DISK (RMB=0) in normal HBA-managed mode: Target 0 is created via
        // UserCreateTargetForID only AFTER the daemon publishes geometry, so it
        // is immediately ready at probe time (never hitting Type00's 45s boot
        // ClearNotReadyStatus timeout) and runs DetermineDeviceCharacteristics ->
        // GetWriteCacheState (MODE SENSE page 0x08, WCE=1) -> WriteCacheState=true,
        // enabling real SYNCHRONIZE CACHE barriers from APFS / IOBlockStorageDriver.
#if XVOLUME_DEXT_RAM_DISK
        inq[1] = 0x80;  // RMB: removable medium for bus-scanned RAM-disk mode
#else
        inq[1] = 0x00;  // fixed disk (RMB=0)
#endif
        inq[2] = 0x05;  // SPC-3
        inq[3] = 0x02;  // response data format
        inq[4] = 31;    // additional length
        memcpy(&inq[8],  "XVOLUME ", 8);
        memcpy(&inq[16], "xVolume Virtual ", 16);
        memcpy(&inq[32], "0001", 4);
        uint64_t n = avail < sizeof(inq) ? avail : sizeof(inq);
        if (buf && n) memcpy(buf, inq, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x25: { // READ CAPACITY (10)
#if !XVOLUME_DEXT_RAM_DISK
        if (!lunPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
#endif
        if (!acquireDataBufferForInline()) break;
        uint8_t cap[8] = {};
        uint64_t lastLBA = lunBC - 1;
        PutBE32(&cap[0], lastLBA > 0xFFFFFFFFull ? 0xFFFFFFFFu : (uint32_t)lastLBA);
        PutBE32(&cap[4], lunBS);
        uint64_t n = avail < sizeof(cap) ? avail : sizeof(cap);
        if (buf && n) memcpy(buf, cap, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x9E: { // SERVICE ACTION IN (16) — READ CAPACITY (16) is action 0x10
        if ((cdb[1] & 0x1F) != 0x10) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x20, 0x00);
            break;
        }
#if !XVOLUME_DEXT_RAM_DISK
        if (!lunPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
#endif
        if (!acquireDataBufferForInline()) break;
        uint8_t cap[32] = {};
        PutBE64(&cap[0], lunBC - 1);
        PutBE32(&cap[8], lunBS);
        uint64_t n = avail < sizeof(cap) ? avail : sizeof(cap);
        if (buf && n) memcpy(buf, cap, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x28:   // READ (10)
    case 0x88:   // READ (16)
    case 0x2A:   // WRITE (10)
    case 0x8A: { // WRITE (16)
        const bool isWrite = (op == 0x2A || op == 0x8A);
        const bool is16    = (op == 0x88 || op == 0x8A);
        uint64_t lba    = is16 ? GetBE64(&cdb[2]) : (uint64_t)GetBE32(&cdb[2]);
        uint32_t blocks = is16 ? GetBE32(&cdb[10])
                               : (uint32_t)((cdb[7] << 8) | cdb[8]);
#if XVOLUME_DEXT_RAM_DISK
        uint64_t offset = lba * lunBS;
        uint64_t length = (uint64_t)blocks * lunBS;

        if (lba >= lunBC || blocks > (lunBC - lba) || offset + length > kRAMDiskBytes) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x21, 0x00); // LBA out of range
            break;
        }
        if (length > avail || length > maxTransferBytes || length > kXVolumeSlotPayloadBytes) {
            // Never silently truncate a multi-segment or oversized read/write:
            // report ILLEGAL REQUEST before acquiring a task data descriptor.
            CountUp(&ivars->cTruncated);
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            break;
        }
        if (length > 0 && !acquireDataBufferForInline()) break;
        if (segmentTruncated || length > avail) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            break;
        }
        if (buf && length && ivars->ramDisk) {
            if (isWrite) memcpy(ivars->ramDisk + offset, buf, (size_t)length);
            else         memcpy(buf, ivars->ramDisk + offset, (size_t)length);
        }
        resp.fBytesTransferred = length;
#else
        if (!lunPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
        if (lba >= lunBC || blocks > (lunBC - lba)) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x21, 0x00);
            break;
        }
        if (__atomic_load_n(&ivars->arena, __ATOMIC_ACQUIRE) == nullptr) {
            // Nobody to service this. Parking it would cost the caller a full
            // watchdog interval per request; a hardware error is immediate and
            // honest. (Only reachable in the fixed-disk diagnostic build, where
            // the device claims to be ready before the daemon connects.)
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x04, 0x08, 0x00); // LU comm failure
            break;
        }
        uint64_t length = (uint64_t)blocks * lunBS;
        if (length > avail || length > maxTransferBytes || length > kXVolumeSlotPayloadBytes) {
            // Reject transfers exceeding the controller's effective single-segment
            // cap or requested count before acquiring a task data descriptor.
            CountUp(&ivars->cTruncated);
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            break;
        }
        if (length > 0 && !acquireDataBufferForInline()) break;
        if (segmentTruncated || length > avail) {
            // Reject multi-segment or short-buffer transfers instead of silently
            // clamping `length = avail` (which corrupts reads/writes and wedges
            // the block storage stack).
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            break;
        }
        if (isWrite && length > 0 && buf == nullptr) {
            Log("WRITE with unmappable buffer: lba=%llu blocks=%u", lba, blocks);
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x04, 0x08, 0x00);
            break;
        }
        deferred = ParkTaskForDaemon(
            parallelRequest, completion,
            isWrite ? kXVolumeDirectionWrite : kXVolumeDirectionRead,
            (uint32_t)length, dataMD, buf, length > 0 ? avail : 0);
        if (!deferred) {
            AcquireGeometryLock(&ivars->geometryLock);
            const bool stillPresent = kMediumPresent;
            ReleaseGeometryLock(&ivars->geometryLock);
            if (!stillPresent) {
                resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            } else {
                // No free slot: tell the initiator to retry rather than fail the I/O.
                uint64_t suppressed = 0;
                if (ShouldLogParkFull(ivars, &suppressed)) {
                    Log("park refused: op=0x%02x lba=%llu blocks=%u (TASK_SET_FULL, suppressed=%llu)",
                        op, lba, blocks, suppressed);
                }
                resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
            }
        }
#endif
        break;
    }

    case 0x1A:   // MODE SENSE (6)
    case 0x5A: { // MODE SENSE (10)
        if (!acquireDataBufferForInline()) break;
        // What the block driver actually does with this, measured on macOS 26:
        // on every media arrival it sends exactly ONE MODE SENSE(6), page 0x3F,
        // DBD=0, allocation length 4 — the mode parameter HEADER only — and
        // never asks again, whatever mode data length we report back. So the
        // header is the only thing it reads, and everything downstream (write
        // cache state, FUA, the Barrier storage feature, whether a flush ioctl
        // becomes a real SYNCHRONIZE CACHE) is decided from those 4 bytes. The
        // caching page below is still built correctly for anyone who asks for
        // it, but it is not what gates the flush path.
        const uint8_t page = cdb[2] & 0x3F;
        const bool six = (op == 0x1A);
        const bool dbd = (cdb[1] & 0x08) != 0;
        uint8_t mode[48] = {};
        uint64_t n = six ? 4 : 8;   // header

        // Device-specific parameter byte: DPOFUA (bit 4) says READ/WRITE may
        // carry DPO/FUA. Honest here — the daemon flushes the LUN when a task
        // arrives with FUA set. WP (bit 7) stays clear: the LUN is writable.
        mode[six ? 2 : 3] = 0x10;   // DPOFUA

        // Block descriptor (8 bytes) unless DBD asked it away. Real SCSI
        // disks ALWAYS return this, and the family's caching-page parser
        // expects the page at header+8 — a descriptor-free layout (legal per
        // SPC, but unusual) put the page 8 bytes early, so the WCE bit was
        // read from garbage and the flush machinery ran on an inconsistent
        // cache state (flush ioctl a no-op, post-flush write EIO'd in-kernel).
        if (!dbd) {
            uint8_t * bd = &mode[n];
            uint64_t blocks = lunBC;
            uint32_t nb = blocks > 0xFFFFFF ? 0xFFFFFF : (uint32_t)blocks;
            bd[0] = 0x00;                       // density
            bd[1] = (uint8_t)(nb >> 16); bd[2] = (uint8_t)(nb >> 8); bd[3] = (uint8_t)nb;
            bd[5] = (uint8_t)(reportBS >> 16);
            bd[6] = (uint8_t)(reportBS >> 8);
            bd[7] = (uint8_t)reportBS;
            mode[six ? 3 : 7] = 8;              // block descriptor length
            n += 8;
        }

        if (page == 0x08 || page == 0x3F) {
            uint8_t * pg = &mode[n];
            pg[0] = 0x08;  // caching page
            pg[1] = 0x12;  // page length (18 bytes follow)
            // WCE (bit 2). Under test — see docs/architecture.md → "OPEN: APFS
            // hangs". With WCE=0 the kernel elides flushes entirely: a raw
            // DKIOCSYNCHRONIZECACHE on /dev/rdiskN returns success in ~25µs and
            // no SYNCHRONIZE CACHE ever reaches the driver (tools/dkflush.c),
            // and DKIOCGETFEATURES reports 0 — no barrier support at all.
            pg[2] = kAdvertiseWriteCache ? 0x04 : 0x00;
            n += 20;
        }
        // Unknown pages: header-only response (benign), not CHECK CONDITION —
        // Type00 probes several optional pages and treats hard errors badly.

        if (six) mode[0] = (uint8_t)(n - 1);
        else { mode[0] = (uint8_t)((n - 2) >> 8); mode[1] = (uint8_t)(n - 2); }
        // The block driver asks for the caching page exactly once, on media
        // arrival, and whatever it concludes there is what "WriteCacheState"
        // and the whole barrier/flush path key off for the life of the medium.
        // Log the request and what we returned; a too-small allocation length
        // silently truncating the page away looks identical to WCE=0.
        Log("MODE SENSE(%d) page=0x%02x dbd=%d alloc=%llu built=%llu",
            six ? 6 : 10, page, dbd ? 1 : 0, avail, n);
        if (n > avail) n = avail;
        if (buf && n) memcpy(buf, mode, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x03: { // REQUEST SENSE — no deferred errors to report
        if (!acquireDataBufferForInline()) break;
        uint8_t sense[18];
        uint8_t len = MakeSense(sense, 0x00, 0x00, 0x00);
        uint64_t n = avail < len ? avail : len;
        if (buf && n) memcpy(buf, sense, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    default:
        Log("unsupported CDB op 0x%02x", op);
        resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
        resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x20, 0x00); // invalid opcode
        break;
    }
    if (deferred) {
        // The daemon owns this task now: it holds the retained data buffer and
        // the completion, and will finish it via CompleteTaskFromDaemonEx().
        *response = kSCSIServiceResponse_Request_In_Process;
        return kIOReturnSuccess;
    }

    // Every inline non-GOOD answer is loggable evidence: when the storage
    // stack reports an I/O error with a healthy daemon underneath, this line
    // is what distinguishes "the dext failed it" from "the kernel never sent
    // it".
    if (resp.fCompletionStatus != kSCSITaskStatus_GOOD &&
        resp.fCompletionStatus != kSCSITaskStatus_TASK_SET_FULL &&
        parallelRequest.fTargetID == kVirtualTargetID) {
        // Sense included: "which CHECK CONDITION" is the whole diagnosis.
        // 05/21/00 = LBA out of range, 02/3A/00 = no medium, 04/08/00 = no
        // daemon behind us. They look identical from the storage stack.
        Log("inline non-GOOD: op=0x%02x status=%u response=%u len=%llu sense=%02x/%02x/%02x",
            op, resp.fCompletionStatus, resp.fServiceResponse,
            parallelRequest.fRequestedTransferCount,
            resp.fSenseLength > 2 ? (resp.fSenseBuffer[2] & 0x0F) : 0xFF,
            resp.fSenseLength > 12 ? resp.fSenseBuffer[12] : 0xFF,
            resp.fSenseLength > 13 ? resp.fSenseBuffer[13] : 0xFF);
    }

    // Completion is delivered through the OSAction; tell the framework the
    // request itself was accepted.
    CompleteAndReleaseTaskBuffer(dataMD, [&] { ParallelTaskCompletion(completion, resp); });
    *response = kSCSIServiceResponse_Request_In_Process;
    return kIOReturnSuccess;
}

// Declared in the .iig so it stays in the vtable; delegates to ParkTaskForDaemonImpl().
bool
xVolumeDext::ParkTaskForDaemon(SCSIUserParallelTask parallelRequest,
                             OSAction * completion,
                             uint32_t direction,
                             uint32_t transferLength,
                             IOBufferMemoryDescriptor * dataMD,
                             uint8_t * dataPtr,
                             uint64_t dataLen)
{
    return ParkTaskForDaemonImpl(this, ivars, parallelRequest, completion,
                                 direction, transferLength, dataMD, dataPtr, dataLen);
}

kern_return_t
IMPL(xVolumeDext, UserAbortTaskRequest)
{
    // Cancel only the targeted controllerTaskID (when theQ != 0) and dispatch
    // ParallelTaskCompletion onto publishQueue so Default queue never deadlocks
    // with XNU's IOWorkLoop gate.
    uint32_t n = ClaimAndScheduleParkedAbort(this, ivars, theT, theL, theQ);
    Log("UserAbortTaskRequest t=%llu l=%llu q=%llu -> aborted %u", theT, theL, theQ, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserAbortTaskSetRequest)
{
    { uint32_t n = AbortParkedTasksFor(theT, theL);
      Log("UserAbortTaskSetRequest t=%llu l=%llu -> aborted %u", theT, theL, n); }
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE; // TODO: forward ABORT TASK SET to daemon
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserClearACARequest)
{
    Log("UserClearACARequest t=%llu l=%llu", theT, theL);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserClearTaskSetRequest)
{
    { uint32_t n = AbortParkedTasksFor(theT, theL);
      Log("UserClearTaskSetRequest t=%llu l=%llu -> aborted %u", theT, theL, n); }
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE; // TODO: forward CLEAR TASK SET to daemon
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserLogicalUnitResetRequest)
{
    uint32_t n = AbortParkedTasksFor(theT, theL);
    Log("UserLogicalUnitResetRequest t=%llu l=%llu -> aborted %u", theT, theL, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeDext, UserTargetResetRequest)
{
    uint32_t n = AbortParkedTasksFor(theT, ~0ull);
    Log("UserTargetResetRequest t=%llu -> aborted %u", theT, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

void
xVolumeDext::CompleteTaskFromDaemon(uint64_t taskTag, uint32_t scsiStatus, uint32_t dataLength)
{
    CompleteTaskFromDaemonEx(taskTag, scsiStatus, dataLength, 0);
}
