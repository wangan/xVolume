//
//  xVolumeUserClientShared.h
//  Shared wire contract between the xvold daemon (user space) and the
//  xVolumeDext DriverKit extension. Included by both the C++ dext and, via a
//  bridging header, the Swift daemon.
//
//  This defines the IOUserClient method selectors and the shared-memory ring
//  layout. Keep it dependency-free (plain C) so both sides can include it.
//

#ifndef xVolumeUserClientShared_h
#define xVolumeUserClientShared_h

#include <stddef.h>
#include <stdint.h>

// External method selectors on the dext's IOUserClient.
//
// Control travels as SCALARS (max 16 per call, so everything below fits inline
// and we never need out-of-line struct descriptors); bulk payload travels
// through the shared data arena mapped once via CopyClientMemoryForType. That
// keeps the DriverKit surface small — scalar methods plus one memory mapping.
enum {
    // in: blockSize, blockCount. Publishes LUN geometry; until this arrives the
    // dext answers TEST UNIT READY / READ CAPACITY with NOT READY.
    kXVolumeUserClientPublishLUN     = 0,
    kXVolumeUserClientUnpublishLUN   = 1, // no args
    // Maps the shared data arena (memory type for CopyClientMemoryForType).
    kXVolumeUserClientSetRingBuffer  = 2,
    // out: see XVolumeFetchScalar order below. Returns taskTag == 0 when idle.
    kXVolumeUserClientFetchTask      = 3,
    // in: taskTag, scsiStatus, dataLength, senseLength
    kXVolumeUserClientCompleteTask   = 4,
    kXVolumeUserClientTeardownNub    = 5, // reboot-free upgrade: drop the nub
    // out: see XVolumeStatsScalar order below. Reads the dext's task counters
    // directly, with no dependence on os_log.
    kXVolumeUserClientGetStats       = 6,
    // out struct: XVolumeFetchBatchOutput (up to kXVolumeBatchMaxItems tasks inline).
    kXVolumeUserClientFetchTaskBatch    = 7,
    // in struct: XVolumeCompleteBatchInput (up to kXVolumeBatchMaxItems completions inline).
    kXVolumeUserClientCompleteTaskBatch = 8,
    // async scalar: arms a one-shot IOUserClient::AsyncCompletion wakeup when a task arrives.
    kXVolumeUserClientArmTaskNotify     = 9,
    kXVolumeUserClientMethodCount
};

// Scalar output order for kXVolumeUserClientGetStats. Mirrors the watchdog's
// stats line, plus the live/zombie slot census it computes on the fly.
enum {
    kXVolumeStatsParked        = 0,
    kXVolumeStatsParkFull      = 1,
    kXVolumeStatsFetched       = 2,
    kXVolumeStatsCompleted     = 3,
    kXVolumeStatsWatchdogFail  = 4,
    kXVolumeStatsAborted       = 5,
    kXVolumeStatsZombieLate    = 6,
    kXVolumeStatsZombieExpired = 7,
    kXVolumeStatsInflight      = 8, // slots currently Parked or Fetched
    kXVolumeStatsZombies       = 9,
    kXVolumeStatsWatchdogTick  = 10, // proves the watchdog thread is still running
    kXVolumeStatsTruncated     = 11, // transfers shortened to one physical segment
    kXVolumeStatsScalarCount   = 12
};

// Scalar output order for kXVolumeUserClientFetchTask.
enum {
    kXVolumeFetchTaskTag        = 0, // 0 => no task pending
    kXVolumeFetchSlotIndex      = 1, // payload lives at slotIndex * kXVolumeSlotPayloadBytes
    kXVolumeFetchTargetID       = 2,
    kXVolumeFetchLUN            = 3,
    kXVolumeFetchDirection      = 4, // 0 none, 1 device→initiator (read), 2 write
    kXVolumeFetchTransferLength = 5,
    kXVolumeFetchCDBLow         = 6, // CDB bytes 0-7, little-endian packed
    kXVolumeFetchCDBHigh        = 7, // CDB bytes 8-15
    kXVolumeFetchCDBLength      = 8,
    kXVolumeFetchScalarCount    = 9
};

// Scalar input order for kXVolumeUserClientCompleteTask. For a read the daemon
// first writes dataLength bytes into the arena at slotIndex*kXVolumeSlotPayloadBytes;
// on error it writes senseLength sense bytes at that same offset instead.
enum {
    kXVolumeCompleteTaskTag     = 0,
    kXVolumeCompleteSCSIStatus  = 1, // SAM status byte (0 = GOOD)
    kXVolumeCompleteDataLength  = 2,
    kXVolumeCompleteSenseLength = 3,
    kXVolumeCompleteScalarCount = 4
};

// Transfer directions used in the fetch scalars.
enum {
    kXVolumeDirectionNone  = 0,
    kXVolumeDirectionRead  = 1,
    kXVolumeDirectionWrite = 2
};

// Maximum tasks fetched or completed in a single inline Mach struct RPC
// (< 4 KiB inline OSData threshold on both input and output).
enum {
    kXVolumeBatchMaxItems = 32
};

// One fetched task returned by kXVolumeUserClientFetchTaskBatch (48 bytes).
typedef struct {
    uint64_t taskTag;
    uint32_t slotIndex;
    uint32_t targetID;
    uint32_t lun;
    uint32_t direction;
    uint32_t transferLength;
    uint32_t cdbLength;
    uint8_t  cdb[16];
} XVolumeFetchBatchItem;

// Inline struct output for kXVolumeUserClientFetchTaskBatch (1544 bytes).
typedef struct {
    uint32_t count;
    uint32_t _reserved;
    XVolumeFetchBatchItem items[kXVolumeBatchMaxItems];
} XVolumeFetchBatchOutput;

// One completed task sent via kXVolumeUserClientCompleteTaskBatch (24 bytes).
typedef struct {
    uint64_t taskTag;
    uint32_t slotIndex;
    uint32_t scsiStatus;
    uint32_t dataLength;
    uint32_t senseLength;
} XVolumeCompleteBatchItem;

// Inline struct input for kXVolumeUserClientCompleteTaskBatch (776 bytes).
typedef struct {
    uint32_t count;
    uint32_t _reserved;
    XVolumeCompleteBatchItem items[kXVolumeBatchMaxItems];
} XVolumeCompleteBatchInput;

#ifdef __cplusplus
static_assert(sizeof(XVolumeFetchBatchItem) == 48, "XVolumeFetchBatchItem ABI size");
static_assert(offsetof(XVolumeFetchBatchItem, taskTag) == 0, "XVolumeFetchBatchItem.taskTag offset");
static_assert(offsetof(XVolumeFetchBatchItem, slotIndex) == 8, "XVolumeFetchBatchItem.slotIndex offset");
static_assert(offsetof(XVolumeFetchBatchItem, targetID) == 12, "XVolumeFetchBatchItem.targetID offset");
static_assert(offsetof(XVolumeFetchBatchItem, lun) == 16, "XVolumeFetchBatchItem.lun offset");
static_assert(offsetof(XVolumeFetchBatchItem, direction) == 20, "XVolumeFetchBatchItem.direction offset");
static_assert(offsetof(XVolumeFetchBatchItem, transferLength) == 24, "XVolumeFetchBatchItem.transferLength offset");
static_assert(offsetof(XVolumeFetchBatchItem, cdbLength) == 28, "XVolumeFetchBatchItem.cdbLength offset");
static_assert(offsetof(XVolumeFetchBatchItem, cdb) == 32, "XVolumeFetchBatchItem.cdb offset");

static_assert(sizeof(XVolumeFetchBatchOutput) == 1544, "XVolumeFetchBatchOutput ABI size");
static_assert(offsetof(XVolumeFetchBatchOutput, count) == 0, "XVolumeFetchBatchOutput.count offset");
static_assert(offsetof(XVolumeFetchBatchOutput, _reserved) == 4, "XVolumeFetchBatchOutput._reserved offset");
static_assert(offsetof(XVolumeFetchBatchOutput, items) == 8, "XVolumeFetchBatchOutput.items offset");

static_assert(sizeof(XVolumeCompleteBatchItem) == 24, "XVolumeCompleteBatchItem ABI size");
static_assert(offsetof(XVolumeCompleteBatchItem, taskTag) == 0, "XVolumeCompleteBatchItem.taskTag offset");
static_assert(offsetof(XVolumeCompleteBatchItem, slotIndex) == 8, "XVolumeCompleteBatchItem.slotIndex offset");
static_assert(offsetof(XVolumeCompleteBatchItem, scsiStatus) == 12, "XVolumeCompleteBatchItem.scsiStatus offset");
static_assert(offsetof(XVolumeCompleteBatchItem, dataLength) == 16, "XVolumeCompleteBatchItem.dataLength offset");
static_assert(offsetof(XVolumeCompleteBatchItem, senseLength) == 20, "XVolumeCompleteBatchItem.senseLength offset");

static_assert(sizeof(XVolumeCompleteBatchInput) == 776, "XVolumeCompleteBatchInput ABI size");
static_assert(offsetof(XVolumeCompleteBatchInput, count) == 0, "XVolumeCompleteBatchInput.count offset");
static_assert(offsetof(XVolumeCompleteBatchInput, _reserved) == 4, "XVolumeCompleteBatchInput._reserved offset");
static_assert(offsetof(XVolumeCompleteBatchInput, items) == 8, "XVolumeCompleteBatchInput.items offset");
#endif

// One entry in the request ring: a SCSI task the kernel handed us that must be
// serviced by the daemon (forwarded to the backing target).
typedef struct {
    uint64_t taskTag;       // dext-assigned, unique while outstanding
    uint64_t lun;
    uint32_t targetID;
    uint32_t direction;     // 0 none, 1 read (device→initiator), 2 write
    uint32_t transferLength;
    uint32_t cdbLength;
    uint8_t  cdb[16];
    uint64_t bufferOffset;  // offset into the shared data region
} XVolumeRequestSlot;

// One entry in the completion ring: the daemon's answer.
typedef struct {
    uint64_t taskTag;
    uint32_t scsiStatus;    // SAM status byte
    uint32_t dataLength;    // bytes placed in the data region (reads)
    uint32_t senseLength;
    uint8_t  sense[96];
} XVolumeCompletionSlot;

// Ring geometry and controller DMA/transfer limits.
enum {
    kXVolumeRequestSlotCount             = 256,
    kXVolumeMaxAdvertisedTaskCount       = 192, // 64-slot headroom below ring capacity
    kXVolumeCompletionSlotCount          = 256,
    kXVolumeDataRegionBytes              = 16u * 1024u * 1024u, // 16 MiB payload arena
    kXVolumeSlotPayloadBytes             = 65536,               // per-slot data window
    kXVolumeSoftwareIOMaxSegmentCount           = 16,
    kXVolumeMaxSegmentByteCount                 = 65536,
    kXVolumeSoftwareIODMAAlignmentBytes         = 1,
    kXVolumeSoftwareIOMinSegmentAlignmentBytes  = 1,
    kXVolumePre27_3SafeMaxSegmentCount          = 2,
    kXVolumePre27_3SafeMaxSegmentByteCount      = 4096,
    kXVolumePre27_3SafeDMAAlignmentBytes        = 1,
    kXVolumePre27_3SafeMinSegmentAlignmentBytes = 4096,
};

// Published via SetProperties on IOUserSCSIParallelInterfaceController so
// userspace safety preflight can distinguish decoupled build 8+ (minAlign = 4096,
// XVolumeDMASpecAlignmentByteCount = 1) from unsafe build 6 (*alignment = 4096).
#define kXVolumeDMASpecAlignmentByteCountPropertyKey "XVolumeDMASpecAlignmentByteCount"

// 64-bit physical address mask for kIOMinimumHBADataAlignmentMaskKey
// ('HBA Data Alignment'), passed directly to
// IOBufferMemoryDescriptor::inTaskWithPhysicalMask(..., alignmentMask).
#define kXVolumeHBADataAlignmentMask 0xfffffffffffff000ULL

// Shared-memory header at the front of the mapped region. The daemon and dext
// coordinate through the head/tail indices with acquire/release semantics.
typedef struct {
    _Atomic uint32_t requestHead;      // dext writes, daemon reads
    _Atomic uint32_t requestTail;      // daemon writes back after consuming
    _Atomic uint32_t completionHead;   // daemon writes
    _Atomic uint32_t completionTail;   // dext reads
    uint32_t abiVersion;
    uint32_t _reserved[11];
} XVolumeRingHeader;

#define kXVolumeUserClientABIVersion 1u

// Trusted DriverKit dext bundle identifier and user-client access entitlement key.
// Paired security model:
// 1. xVolumeDext.entitlements omits com.apple.developer.driverkit.allow-any-userclient-access.
// 2. When the DriverKit backend is signed with an Apple DriverKit provisioning profile, xvold carries
//    com.apple.developer.driverkit.userclient-access = ["io.wangan.xvolume.dext"].
// 3. xVolumeUserClient::Start, CopyClientMemoryForType, and ExternalMethod fail-closed
//    via CopyClientEntitlements() unless the caller holds this exact entitlement.
#ifndef XVOLUME_TEAM_PINNED_USERCLIENT
#define XVOLUME_TEAM_PINNED_USERCLIENT 0
#endif
#if XVOLUME_TEAM_PINNED_USERCLIENT
// Opt in ONLY through team-pinned DriverKit builds, never a Debug default.
// The peer's identity comes from CopyClientEntitlements, not RPC arguments.
#ifndef XVOLUME_USERCLIENT_TEAM_ID
#error "Team-pinned DriverKit UserClient requires an explicit provisioning team"
#endif
#define kXVolumeDextBundleID "io.wangan.xvolume.dext"
#define kXVolumeUserClientTeamID XVOLUME_USERCLIENT_TEAM_ID
#define kXVolumeUserClientAppID XVOLUME_USERCLIENT_TEAM_ID ".io.wangan.xvolume.daemon"
#else
#define kXVolumeDextBundleID "io.wangan.xvolume.dext"
#endif
#define kXVolumeUserClientAccessEntitlementKey "com.apple.developer.driverkit.userclient-access"

// Async notification types delivered daemon→dext are handled via
// IODataQueueDispatchSource; the ring above carries the bulk data.

#endif /* xVolumeUserClientShared_h */
