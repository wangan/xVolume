#!/usr/bin/env python3
"""Execute real C++ task/completion bodies against instrumented DriverKit shims.

No IOService, device, NAS, mount, certificate or installed driver is touched.
This verifies ownership/response behavior, not Apple's runtime or APFS health.
"""
import pathlib
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[2]
SOURCE = REPO / "apps/xVolumeDext/xVolumeDext.cpp"
USERCLIENT_SOURCE = REPO / "apps/xVolumeDext/xVolumeUserClient.cpp"


def body(source, marker):
    start = source.index(marker)
    start = source.index("{", start)
    depth = 1
    end = start + 1
    # Source strings/comments in these bodies contain no unmatched braces.
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


PRELUDE = r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <time.h>
#include <vector>
#include "TaskDataBufferLifetime.h"
#include "../Shared/xVolumeUserClientShared.h"
using kern_return_t = int;
using DMAOutputSegmentType = uint32_t;
constexpr DMAOutputSegmentType kDMAOutputSegmentHost64 = 1;
constexpr uint64_t kIOTimerClockUptimeRaw = 0x88ull;
constexpr int kIOReturnSuccess=0, kIOReturnUnsupported=1, kIOReturnNoMemory=2, kIOReturnNotFound=3, kIOReturnNoDevice=4, kIOReturnAborted=5;
using IOUserClientAsyncArgumentsArray = uint64_t[16];
constexpr int kScsiUserParallelTaskResponseCurrentVersion1=1;
constexpr int kSCSIServiceResponse_TASK_COMPLETE=0;
constexpr int kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE=1;
constexpr int kSCSIServiceResponse_Request_In_Process=2;
constexpr int kSCSITaskStatus_GOOD=0, kSCSITaskStatus_CHECK_CONDITION=2;
constexpr int kSCSITaskStatus_DeliveryFailure=3, kSCSITaskStatus_DeviceNotPresent=4;
constexpr int kSCSITaskStatus_TASK_SET_FULL=5, kMaxSenseBufferSize=96;
constexpr int kSlotFree=0,kSlotParking=1,kSlotParked=2,kSlotFetched=3,kSlotCompleting=4,kSlotZombie=5,kSlotCompletingReclaimed=6;
constexpr int kWatchdogIntervalMs=2000, kWatchdogLeewayMs=200, kWatchdogTimeoutTicks=17;
constexpr int kParkedRingCapacity=512;
constexpr int kVirtualTargetID=0,kAdvertiseWriteCache=1;
#define XVOLUME_DEXT_RAM_DISK 0
#define XVOLUME_DEXT_PREPUBLISH_MEDIA 0
#define kLUNBlockSize (ivars->lunBlockSize)
#define kLUNBlockCount (ivars->lunBlockCount)
#define kMediumPresent (ivars->lunPublished)
#define Log(...) ((void)0)
#define OSSafeReleaseNULL(obj) do { if (obj) { (obj)->release(); (obj) = nullptr; } } while (0)
struct OSDictionary {
    int releases = 0;
    static OSDictionary* withCapacity(uint32_t) { return new OSDictionary(); }
    void release() { ++releases; delete this; }
};
struct IODispatchQueue {
    bool autoDrain = true;
    std::vector<std::function<void()>> pending;
    template <typename Block>
    void DispatchAsync(Block b) {
        pending.emplace_back(b);
        if (autoDrain) drain();
    }
    void drain() {
        while (!pending.empty()) {
            auto fn = std::move(pending.front());
            pending.erase(pending.begin());
            fn();
        }
    }
};
struct IOTimerDispatchSource {
    int wakeCalls = 0;
    uint64_t lastOptions = 0, lastDeadline = 0, lastLeeway = 0;
    int WakeAtTime(uint64_t options, uint64_t deadline, uint64_t leeway) {
        ++wakeCalls;
        lastOptions = options;
        lastDeadline = deadline;
        lastLeeway = leeway;
        return kIOReturnSuccess;
    }
};
struct IOAddressSegment { uint64_t address=0,length=0; };
struct IOBufferMemoryDescriptor {
    std::vector<uint8_t> bytes;
    bool mappingFails=false, released=false;
    int releases=0;
    explicit IOBufferMemoryDescriptor(size_t n=4096):bytes(n,0x11) {}
    int GetAddressRange(IOAddressSegment* seg) {
        if(mappingFails) return 1;
        seg->address=reinterpret_cast<uint64_t>(bytes.data());seg->length=bytes.size();return 0;
    }
    void release() { assert(!released);released=true;++releases; }
};
struct OSAction { int retains=0,releases=0; void retain(){++retains;} void release(){++releases;} };
struct IOUserClient {
    int retains=0, releases=0;
    struct AsyncEvent { OSAction* action; int status; uint64_t arg0; uint32_t count; };
    std::vector<AsyncEvent> asyncEvents;
    void retain(){++retains;}
    void release(){++releases;}
    void AsyncCompletion(OSAction* action, int status, const IOUserClientAsyncArgumentsArray args, uint32_t count) {
        asyncEvents.push_back({action, status, count > 0 ? args[0] : 0ull, count});
    }
};
struct SCSIUserParallelResponse {
    uint32_t version=0;
    uint64_t fTargetID=0,fControllerTaskIdentifier=0;
    uint32_t fServiceResponse=0,fCompletionStatus=0;
    uint64_t fBytesTransferred=0;
    uint8_t fSenseLength=0,fSenseBuffer[96]={};
};
struct SCSIUserParallelTask {
    uint64_t fTargetID=0,fControllerTaskIdentifier=0,fRequestedTransferCount=0;
    uint8_t fLogicalUnitBytes[8]={},fCommandDescriptorBlock[16]={};
    uint32_t fCommandSize=16;
};
'''

CLASS = r'''
static_assert(sizeof(ParkedTask) == 128, "ParkedTask must be 128 bytes");
struct xVolumeDext_IVars {
    // Group A: read-mostly config
    bool controllerStarted=true;
    bool controllerStopping=false;
    bool softwareIOEnabled=false;
    uint32_t effectiveMaxSegmentBytes=kXVolumePre27_3SafeMaxSegmentByteCount;
    uint32_t effectiveDMAAlignmentBytes=kXVolumePre27_3SafeDMAAlignmentBytes;
    bool targetPublished=false;
    uint64_t activeTargetGeneration=0;
    IODispatchQueue *publishQueue=nullptr;
    IODispatchQueue *watchdogQueue=nullptr;
    IOTimerDispatchSource *watchdogTimer=nullptr;
    IODispatchQueue *notifyQueue=nullptr;
    bool watchdogRun=true;
    uint8_t *arena=nullptr;
    uint64_t dataPlaneOwner=0;
    uint64_t nextOwnerToken=0;
    uint8_t _padReadMostly[128]={};

    // Group B: geometry & seqlock
    uint32_t geometryLock=0;
    uint64_t geometrySeq=0;
    bool lunPublished=true;
    bool everPublished=false;
    uint32_t lunBlockSize=512;
    uint64_t lunBlockCount=209715200;
    uint64_t desiredGeneration=0;
    uint64_t sessionEpoch=0;
    uint8_t _padGeometry[128]={};

    // Group C: slow-edge watchdog & notification state
    uint32_t watchdogTimerArmed=0;
    uint32_t notifyArmed=0;
    uint64_t watchdogTick=0;
    uint32_t watchdogProbePending=0;
    uint32_t notifyLock=0;
    IOUserClient *notifyClient=nullptr;
    OSAction *notifyAction=nullptr;
    uint64_t lastStatsTick=0;
    uint64_t lastLoggedParked=0,lastLoggedCompleted=0,lastLoggedWatchdogFail=0,lastLoggedAborted=0;
    uint64_t lastParkFullLogTick=0;
    uint64_t suppressedParkFullLogs=0;
    uint8_t _padWatchdogNotify[128]={};

    // Group D: producer-hot
    uint64_t nextTaskTag=0;
    uint64_t cParked=0,cParkFull=0,cTruncated=0;
    uint8_t _padProducer[128]={};

    // Group E: consumer-hot
    uint64_t cFetched=0,cCompleted=0;
    uint8_t _padConsumer[128]={};

    // Group F: cold counters
    uint64_t cWatchdogFail=0,cAborted=0,cZombieLate=0,cZombieExpired=0;
    uint8_t _padColdCounters[128]={};

    // Group G1: producer-hot ring tail
    uint64_t parkedTail=0;
    uint64_t cachedParkedHead=0;
    uint32_t producerInRing=0;
    uint8_t _padRingProd[128]={};

    // Group G2: consumer-hot ring head
    uint64_t parkedHead=0;
    uint32_t consumerInRing=0;
    uint8_t _padRingCons[128]={};

    // Group G3: cold ring maintenance
    uint32_t parkedLock=0;
    uint32_t ringMaintenance=0;
    uint8_t _padRingMaint[128]={};
    ParkedRingEntry parkedRing[kParkedRingCapacity]={};
    uint8_t _padRingData[128]={};

    // Group H: 256-bit occupancy mask & alloc cursor
    uint64_t busySlotMask[4]={};
    uint8_t _padBusyMask[128]={};
    uint32_t allocCursor=0;
    uint8_t _padAllocCursor[128]={};

    // Group I: 128-byte-strided task slot table
    ParkedTask tasks[kXVolumeRequestSlotCount]={};
};
struct xVolumeDext {
    xVolumeDext_IVars storage; xVolumeDext_IVars* ivars=&storage;
    IODispatchQueue pubQ;
    IODispatchQueue watchdogQ;
    IOTimerDispatchSource wdTimer;
    IODispatchQueue notifyQ;
    int retains=0, releases=0;
    std::vector<std::string> targetEvents;
    std::function<void()> onCreateTarget;
    std::vector<uint8_t> payload=std::vector<uint8_t>(kXVolumeDataRegionBytes,0xA5);
    IOBufferMemoryDescriptor* nextBuffer=nullptr;
    int copyCalls=0,compat27_2GetCalls=0;
    std::vector<SCSIUserParallelResponse> completions;
    std::function<void()> atCompletion;
    xVolumeDext(){ivars->arena=payload.data();ivars->publishQueue=&pubQ;ivars->watchdogQueue=&watchdogQ;ivars->watchdogTimer=&wdTimer;ivars->notifyQueue=&notifyQ;}
    void retain(){++retains;}
    void release(){++releases;}
    int UserCreateTargetForID(uint64_t id, OSDictionary*) {
        targetEvents.push_back("create:" + std::to_string(id));
        if (onCreateTarget) onCreateTarget();
        return kIOReturnSuccess;
    }
    int UserDestroyTargetForID(uint64_t id) {
        targetEvents.push_back("destroy:" + std::to_string(id));
        return kIOReturnSuccess;
    }
    int UserCopyDataBuffer(uint64_t,uint64_t,IOBufferMemoryDescriptor** out) {
        ++copyCalls;*out=nextBuffer;return nextBuffer ? kIOReturnSuccess : kIOReturnUnsupported;
    }
    int UserGetDataBuffer(uint64_t,uint64_t,IOBufferMemoryDescriptor** out) {
        ++compat27_2GetCalls;*out=nextBuffer;return nextBuffer ? kIOReturnSuccess : kIOReturnUnsupported;
    }
    void ParallelTaskCompletion(OSAction*,SCSIUserParallelResponse r) {
        if(atCompletion)atCompletion();completions.push_back(r);
    }
    int UserDoesHBAPerformDeviceManagement(bool*);
    int UserGetDMASpecification(uint64_t*,uint32_t*,uint8_t*,DMAOutputSegmentType*);
    void SyncVirtualTargetState();
    uint64_t BeginDaemonSessionEpoch();
    bool SetLUNGeometryForEpoch(uint64_t,uint32_t,uint64_t);
    void SetLUNGeometry(uint32_t,uint64_t);
    void UnpublishLUNForEpoch(uint64_t);
    void RetractGeometryForEpoch(uint64_t,bool);
    uint64_t AllocateDataPlaneOwnerToken();
    bool ClaimDataPlaneOwner(uint64_t);
    void ReleaseDataPlaneOwner(uint64_t);
    void ScheduleDaemonDisconnectWorkForOwner(bool,uint64_t);
    void ScheduleDaemonDisconnectWork(bool);
    void DisconnectDaemonSession(bool);
    void CopyStats(uint64_t*,uint32_t);
    void ArmWatchdogIfNeeded();
    void RunWatchdogTick();
    bool HasPendingTasks();
    bool ArmTaskNotification(IOUserClient*,OSAction*);
    void DisarmTaskNotification(IOUserClient*);
    void SignalTaskAvailableIfArmed();
    uint32_t FetchPendingTaskBatch(void*,uint32_t);
    void AbortFetchedTaskBatch(const void*,uint32_t);
    bool FetchPendingTask(uint64_t*,uint32_t*,uint32_t*,uint32_t*,uint32_t*,uint32_t*,uint64_t*,uint64_t*,uint32_t*);
    bool FailParkedSlotWithGen(uint32_t,uint64_t);
    void FailParkedSlot(uint32_t);
    void AbortParkedTasksUpToGeneration(uint64_t,bool,const char*);
    void AbortAllParkedTasks(const char*);
    void CompleteTaskWithSlotHint(uint64_t,uint32_t,uint32_t,uint32_t,uint32_t);
    void CompleteTaskFromDaemonEx(uint64_t,uint32_t,uint32_t,uint32_t);
    void CompleteTaskBatchFromDaemon(const void*,uint32_t);
    int UserProcessParallelTask(SCSIUserParallelTask,uint32_t*,OSAction*);
    bool ParkTaskForDaemon(SCSIUserParallelTask,OSAction*,uint32_t,uint32_t,IOBufferMemoryDescriptor*,uint8_t*,uint64_t);
};
'''

MAIN = r'''
static int cases=0;
static void checked(bool v){++cases;assert(v);}
static void prepare(xVolumeDext& c,IOBufferMemoryDescriptor& b,OSAction& a,uint32_t dir=1) {
    auto& t=c.ivars->tasks[0];t.stateWord=MakeSlotWord(1, kSlotFetched);t.taskTag=10;t.completion=&a;
    t.dataMD=&b;t.dataPtr=b.bytes.data();t.dataLen=b.bytes.size();t.transferLength=4096;t.direction=dir;
    c.atCompletion=[&]{checked(!b.released);checked(SlotState(&t)==kSlotCompleting);};
}
int main(){
    checked(SafeTaskDataBuffersAvailable() == bool(XVOLUME_HAS_COPY_DATA_BUFFER || XVOLUME_HAS_27_2_DATA_BUFFER));

#ifndef XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE
    {
        const auto leg=SelectControllerTransferLimits(false);
        checked(leg.maxSegmentCount==2);
        checked(leg.maxSegmentBytes==4096 && leg.maxTransferBytes==4096);
        checked(leg.dmaAlignmentBytes==1 && leg.minSegmentAlignmentBytes==4096);
        checked(leg.hbaDataAlignmentMask==0xfffffffffffff000ULL);
        const auto sw=SelectControllerTransferLimits(true);
        checked(sw.maxSegmentCount==16);
        checked(sw.maxSegmentBytes==65536 && sw.maxTransferBytes==65536);
        checked(sw.dmaAlignmentBytes==1 && sw.minSegmentAlignmentBytes==1);
        checked(sw.hbaDataAlignmentMask==0xfffffffffffff000ULL);

        // XNU cluster_io invariant check across all 4 KiB sub-page offsets:
        // w20 in {0, 4096, 8192, 12288}, M_page = roundup(maxTransferBytes, 16384).
        // Verify num_pages <= maxSegmentCount so excess_pages <= 0 and XNU cluster_io
        // never executes `subs w26, x26, (excess_pages << 14)` -> 0 + `b.hs`.
        for (const auto& lim : {leg, sw}) {
            const uint32_t mPage = (lim.maxTransferBytes + 16383u) & ~16383u;
            for (uint32_t w20 = 0; w20 < 16384u; w20 += 4096u) {
                for (uint32_t x26 = 4096u; x26 <= mPage; x26 += 4096u) {
                    const uint32_t numPages = (w20 + x26 + 16383u) >> 14;
                    checked(numPages <= lim.maxSegmentCount);
                }
            }
        }
    }
#else
    {
        const auto ov=SelectControllerTransferLimits(false);
        checked(ov.maxSegmentCount==2);
        checked(ov.maxSegmentBytes==XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE);
        checked(ov.maxTransferBytes==XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE);
        checked(ov.dmaAlignmentBytes==XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE);
        checked(ov.minSegmentAlignmentBytes==4096);
        checked(ov.hbaDataAlignmentMask==0xfffffffffffff000ULL);
    }
#endif
    checked(ComputeVPDBlockLimitsMaxBlocks(4096,512)==8);
    checked(ComputeVPDBlockLimitsMaxBlocks(4096,4096)==1);
    checked(ComputeVPDBlockLimitsMaxBlocks(65536,512)==128);
    checked(ComputeVPDBlockLimitsMaxBlocks(65536,4096)==16);
    checked(ComputeVPDBlockLimitsMaxBlocks(512,4096)==1);

    // UserGetDMASpecification tracks latched transfer limits and software-IO fallback.
    {
        xVolumeDext c;uint64_t maxTx=0;uint32_t align=0;uint8_t bits=0;DMAOutputSegmentType seg=0;
        checked(c.UserGetDMASpecification(&maxTx,&align,&bits,&seg)==kIOReturnSuccess);
        checked(maxTx==4096 && align==1 && bits==64 && seg==kDMAOutputSegmentHost64);
        c.ivars->softwareIOEnabled=true;c.ivars->effectiveMaxSegmentBytes=65536;c.ivars->effectiveDMAAlignmentBytes=1;
        checked(c.UserGetDMASpecification(&maxTx,&align,&bits,&seg)==kIOReturnSuccess);
        checked(maxTx==65536 && align==1 && bits==64 && seg==kDMAOutputSegmentHost64);
    }

    // Inline, async, rejected and timeout tasks retain the buffer through the callback.
    for(int scenario=0;scenario<9;++scenario){
        xVolumeDext c;IOBufferMemoryDescriptor b;OSAction a;prepare(c,b,a);
        auto& t=c.ivars->tasks[0];uint32_t count=4096,status=0,sense=0;
        if(scenario==1)count=4095;
        if(scenario==2)count=4097;
        if(scenario==3)t.dataPtr=nullptr;
        if(scenario==4)c.ivars->arena=nullptr;
        if(scenario==5){status=2;sense=18;}
        if(scenario==6){t.direction=kXVolumeDirectionWrite;count=4095;}
        if(scenario==7)t.direction=kXVolumeDirectionWrite;
        if(scenario==8){t.direction=kXVolumeDirectionNone;t.transferLength=0;count=0;}
        c.CompleteTaskFromDaemonEx(10,status,count,sense);
        checked(c.completions.size()==1);checked(b.releases==1);checked(a.releases==1);checked(SlotState(&t)==kSlotFree);
        const auto r=c.completions.back();
        if(scenario==0){checked(r.fCompletionStatus==kSCSITaskStatus_GOOD);checked(b.bytes[0]==0xA5);checked(r.fBytesTransferred==4096);}
        if(scenario>=1 && scenario<=4 || scenario==6){checked(r.fCompletionStatus==kSCSITaskStatus_DeliveryFailure);checked(r.fBytesTransferred==0);checked(b.bytes[0]==0x11);}
        if(scenario==5){checked(r.fCompletionStatus==kSCSITaskStatus_CHECK_CONDITION);checked(r.fBytesTransferred==0);}
        if(scenario>=7)checked(r.fCompletionStatus==kSCSITaskStatus_GOOD);
        c.CompleteTaskFromDaemonEx(10,0,count,0);checked(c.completions.size()==1);checked(b.releases==1);
    }
    for(int state:{kSlotParked,kSlotFetched}){
        xVolumeDext c;IOBufferMemoryDescriptor b;OSAction a;prepare(c,b,a);
        c.ivars->tasks[0].stateWord=MakeSlotWord(1, state);c.FailParkedSlot(0);
        checked(c.completions.size()==1);checked(b.releases==1);checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_DeliveryFailure);
        checked(SlotState(&c.ivars->tasks[0])==(state==kSlotFetched?kSlotZombie:kSlotFree));
        c.atCompletion=nullptr;c.CompleteTaskFromDaemonEx(10,0,4096,0);
        checked(SlotState(&c.ivars->tasks[0])==kSlotFree);checked(c.completions.size()==1);checked(b.releases==1);
    }
    // C-DK-1 regression: late daemon completion arriving WHILE FailParkedSlot is in
    // kSlotCompleting (inside ParallelTaskCompletion) transitions to kSlotCompletingReclaimed
    // so FailParkedSlot recycles directly to kSlotFree with ZERO permanent zombie leak!
    {
        xVolumeDext c;IOBufferMemoryDescriptor b;OSAction a;prepare(c,b,a);
        c.ivars->tasks[0].stateWord=MakeSlotWord(7, kSlotFetched);
        c.atCompletion=[&]{
            checked(!b.released);
            checked(SlotState(&c.ivars->tasks[0])==kSlotCompleting);
            // Daemon posts late completion concurrently while ParallelTaskCompletion is executing!
            c.CompleteTaskWithSlotHint(10, 0, 0, 4096, 0);
            checked(SlotState(&c.ivars->tasks[0])==kSlotCompletingReclaimed);
        };
        c.FailParkedSlot(0);
        checked(c.completions.size()==1);
        checked(SlotState(&c.ivars->tasks[0])==kSlotFree);
        checked(c.ivars->cZombieLate==1);
    }
    // C-DK-2 regression: FailParkedSlotWithGen rejects stale generation (ABA-proof!).
    {
        xVolumeDext c;IOBufferMemoryDescriptor b;OSAction a;prepare(c,b,a);
        c.ivars->tasks[0].stateWord=MakeSlotWord(42, kSlotFetched);
        checked(!c.FailParkedSlotWithGen(0, 41));
        checked(SlotState(&c.ivars->tasks[0])==kSlotFetched);
        checked(c.completions.empty());
        checked(c.FailParkedSlotWithGen(0, 42));
        checked(SlotState(&c.ivars->tasks[0])==kSlotZombie);
        checked(c.completions.size()==1);
    }
    for(int scenario=0;scenario<4;++scenario){
        xVolumeDext c;IOBufferMemoryDescriptor b;OSAction a;c.nextBuffer=&b;
        SCSIUserParallelTask request;request.fControllerTaskIdentifier=42;request.fRequestedTransferCount=4096;
        request.fCommandDescriptorBlock[0]=scenario==3?0x88:0x12;
        request.fCommandDescriptorBlock[13]=8;
        if(scenario==1)b.mappingFails=true;
        if(scenario==2)c.nextBuffer=nullptr;
        if(scenario==3)b.mappingFails=true; // failed READ mapping must not be parked or marked GOOD
        c.atCompletion=[&]{checked(!b.released);};uint32_t response=999;
        c.UserProcessParallelTask(request,&response,&a);
        checked(c.completions.size()==1);checked(response==kSCSIServiceResponse_Request_In_Process);
#if XVOLUME_HAS_COPY_DATA_BUFFER
        checked(c.copyCalls==1);checked(c.compat27_2GetCalls==0);
        checked(c.completions[0].fCompletionStatus==(scenario==0?kSCSITaskStatus_GOOD:kSCSITaskStatus_DeliveryFailure));
        checked(b.releases==(scenario==2?0:1));
#elif XVOLUME_HAS_27_2_DATA_BUFFER
        checked(c.copyCalls==0);checked(c.compat27_2GetCalls==1);
        checked(c.completions[0].fCompletionStatus==(scenario==0?kSCSITaskStatus_GOOD:kSCSITaskStatus_DeliveryFailure));
        checked(b.releases==(scenario==2?0:1));
#else
        checked(c.copyCalls==0);checked(c.compat27_2GetCalls==0);checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_DeliveryFailure);checked(b.releases==0);
#endif
        checked(SlotState(&c.ivars->tasks[0])==kSlotFree);
    }

    // M-4 regression: non-zero LUN with fLogicalUnitBytes[1] == 0 (e.g. LUN 256 -> byte 0 = 0x01)
    // must be rejected as LUN not supported (05/25/00), never aliased to LUN 0!
    {
        xVolumeDext c;IOBufferMemoryDescriptor b(4096);OSAction a;c.nextBuffer=&b;
        SCSIUserParallelTask req;req.fControllerTaskIdentifier=99;req.fRequestedTransferCount=4096;
        req.fLogicalUnitBytes[0]=0x01; // byte 1 is 0!
        req.fCommandDescriptorBlock[0]=0x00; // TUR
        uint32_t response=999;
        c.UserProcessParallelTask(req,&response,&a);
        checked(c.completions.size()==1);
        checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_CHECK_CONDITION);
        checked((c.completions[0].fSenseBuffer[2]&0x0F)==0x05 && c.completions[0].fSenseBuffer[12]==0x25);
    }

    // Lazy data-buffer gate: non-data, invalid-target/LUN, unsupported-VPD/CDB,
    // media-absent, LBA-OOR, missing-arena, and oversized READ(16) NEVER invoke
    // UserCopyDataBuffer / UserGetDataBuffer even when fRequestedTransferCount > 0.
    for(int gateCase=0;gateCase<12;++gateCase){
        xVolumeDext c;IOBufferMemoryDescriptor b(8192);OSAction a;c.nextBuffer=&b;
        SCSIUserParallelTask req;req.fControllerTaskIdentifier=77;req.fRequestedTransferCount=4096;
        if(gateCase==0)req.fTargetID=1;
        if(gateCase==1)req.fLogicalUnitBytes[1]=1;
        if(gateCase==2)req.fCommandDescriptorBlock[0]=0x00; // TUR
        if(gateCase==3)req.fCommandDescriptorBlock[0]=0x1B; // START STOP UNIT
        if(gateCase==4)req.fCommandDescriptorBlock[0]=0x1E; // PREVENT ALLOW MEDIUM REMOVAL
        if(gateCase==5){req.fCommandDescriptorBlock[0]=0x35;req.fRequestedTransferCount=0;} // SYNC CACHE(10)
        if(gateCase==6){req.fCommandDescriptorBlock[0]=0x12;req.fCommandDescriptorBlock[1]=0x01;req.fCommandDescriptorBlock[2]=0xFF;} // unsupported VPD
        if(gateCase==7)req.fCommandDescriptorBlock[0]=0xFF; // unsupported CDB
        if(gateCase==8){req.fCommandDescriptorBlock[0]=0x88;req.fCommandDescriptorBlock[13]=8;c.ivars->lunPublished=false;}
        if(gateCase==9){req.fCommandDescriptorBlock[0]=0x88;PutBE64(&req.fCommandDescriptorBlock[2],c.ivars->lunBlockCount);req.fCommandDescriptorBlock[13]=8;}
        if(gateCase==10){req.fCommandDescriptorBlock[0]=0x88;req.fCommandDescriptorBlock[13]=8;c.ivars->arena=nullptr;}
        if(gateCase==11){req.fCommandDescriptorBlock[0]=0x88;req.fCommandDescriptorBlock[13]=16;req.fRequestedTransferCount=8192;} // 8192 > 4096 pre-27.3 maxTransferBytes
        uint32_t response=999;
        c.UserProcessParallelTask(req,&response,&a);
        checked(response==kSCSIServiceResponse_Request_In_Process);
        checked(c.copyCalls==0 && c.compat27_2GetCalls==0 && b.releases==0);
        if(gateCase==5){
            checked(c.completions.empty());
            checked(SlotState(&c.ivars->tasks[0])==kSlotParked);
            c.FailParkedSlot(0);
            checked(c.completions.size()==1);
        } else {
            checked(c.completions.size()==1);
        }
        if(gateCase==0)checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_DeviceNotPresent);
        if(gateCase>=2 && gateCase<=4)checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_GOOD);
        if(gateCase==1 || gateCase>=6)checked(c.completions[0].fCompletionStatus==kSCSITaskStatus_CHECK_CONDITION);
        if(gateCase==11)checked(c.ivars->cTruncated==1);
    }

#if XVOLUME_HAS_COPY_DATA_BUFFER || XVOLUME_HAS_27_2_DATA_BUFFER
    // VPD 0xB0 Block Limits tracks effectiveMaxSegmentBytes and lunBlockSize.
    for(int mode=0;mode<4;++mode){
        xVolumeDext c;IOBufferMemoryDescriptor b(64);OSAction a;c.nextBuffer=&b;
        c.ivars->softwareIOEnabled=(mode>=2);
        c.ivars->effectiveMaxSegmentBytes=(mode>=2)?65536:4096;
        c.ivars->lunBlockSize=(mode%2==0)?512:4096;
        SCSIUserParallelTask req;req.fControllerTaskIdentifier=88;req.fRequestedTransferCount=64;
        req.fCommandDescriptorBlock[0]=0x12;req.fCommandDescriptorBlock[1]=0x01;req.fCommandDescriptorBlock[2]=0xB0;req.fCommandDescriptorBlock[4]=64;
        uint32_t response=999;
        c.UserProcessParallelTask(req,&response,&a);
        checked(c.completions.size()==1 && c.completions[0].fCompletionStatus==kSCSITaskStatus_GOOD);
        checked(c.completions[0].fBytesTransferred==64 && b.releases==1);
        const uint32_t expected=(mode==0)?8:(mode==1)?1:(mode==2)?128:16;
        checked(GetBE32(&b.bytes[8])==expected && GetBE32(&b.bytes[12])==expected);
    }

    // Build 10 fixed-disk (RMB=0) + MODE SENSE(6)/(10) page 0x08 (WCE=1) + zero-capacity guard.
    {
        xVolumeDext c;bool hbaManaged=false;
        checked(c.UserDoesHBAPerformDeviceManagement(&hbaManaged)==kIOReturnSuccess && hbaManaged);

        // Standard INQUIRY reports direct-access fixed disk (inq[0]==0x00, inq[1]==0x00 RMB=0) and 8-byte T10 Vendor ID "XVOLUME ".
        IOBufferMemoryDescriptor inqBuf(36);OSAction a1;c.nextBuffer=&inqBuf;
        SCSIUserParallelTask inqReq;inqReq.fRequestedTransferCount=36;
        inqReq.fCommandDescriptorBlock[0]=0x12;inqReq.fCommandDescriptorBlock[4]=36;
        uint32_t respCode=999;
        c.UserProcessParallelTask(inqReq,&respCode,&a1);
        checked(c.completions.size()==1 && c.completions.back().fCompletionStatus==kSCSITaskStatus_GOOD);
        checked(inqBuf.bytes[0]==0x00 && (inqBuf.bytes[1]&0x80)==0x00);
        checked(std::memcmp(&inqBuf.bytes[8],"XVOLUME ",8)==0 && std::memcmp(&inqBuf.bytes[16],"xVolume Virtual ",16)==0);

        // VPD 0x80 (Unit Serial Number) and VPD 0x83 (T10 Vendor ID designator) match "XVOLUME ".
        IOBufferMemoryDescriptor vpd80Buf(64);OSAction a80;c.nextBuffer=&vpd80Buf;
        SCSIUserParallelTask vpd80Req;vpd80Req.fRequestedTransferCount=64;
        vpd80Req.fCommandDescriptorBlock[0]=0x12;vpd80Req.fCommandDescriptorBlock[1]=0x01;
        vpd80Req.fCommandDescriptorBlock[2]=0x80;vpd80Req.fCommandDescriptorBlock[4]=64;
        c.UserProcessParallelTask(vpd80Req,&respCode,&a80);
        checked(c.completions.back().fCompletionStatus==kSCSITaskStatus_GOOD && vpd80Buf.bytes[1]==0x80 && vpd80Buf.bytes[3]==17);
        checked(std::memcmp(&vpd80Buf.bytes[4],"XVOLUME-DEXT-LUN0",17)==0);

        IOBufferMemoryDescriptor vpd83Buf(64);OSAction a83;c.nextBuffer=&vpd83Buf;
        SCSIUserParallelTask vpd83Req;vpd83Req.fRequestedTransferCount=64;
        vpd83Req.fCommandDescriptorBlock[0]=0x12;vpd83Req.fCommandDescriptorBlock[1]=0x01;
        vpd83Req.fCommandDescriptorBlock[2]=0x83;vpd83Req.fCommandDescriptorBlock[4]=64;
        c.UserProcessParallelTask(vpd83Req,&respCode,&a83);
        checked(c.completions.back().fCompletionStatus==kSCSITaskStatus_GOOD && vpd83Buf.bytes[1]==0x83 && vpd83Buf.bytes[7]==41);
        checked(std::memcmp(&vpd83Buf.bytes[8],"XVOLUME xVolume Virtual XVOLUME-DEXT-LUN0",41)==0);

        // Two-pass XNU GetWriteCacheState MODE SENSE(6) page 0x08 (DBD=0): alloc=4 then alloc=32.
        IOBufferMemoryDescriptor ms4(4);OSAction a2;c.nextBuffer=&ms4;
        SCSIUserParallelTask msReq4;msReq4.fRequestedTransferCount=4;
        msReq4.fCommandDescriptorBlock[0]=0x1A;msReq4.fCommandDescriptorBlock[2]=0x08;msReq4.fCommandDescriptorBlock[4]=4;
        c.UserProcessParallelTask(msReq4,&respCode,&a2);
        checked(c.completions.back().fCompletionStatus==kSCSITaskStatus_GOOD && c.completions.back().fBytesTransferred==4);
        checked(ms4.bytes[0]==31 && ms4.bytes[2]==0x10 && ms4.bytes[3]==8);

        IOBufferMemoryDescriptor ms32(32);OSAction a3;c.nextBuffer=&ms32;
        SCSIUserParallelTask msReq32;msReq32.fRequestedTransferCount=32;
        msReq32.fCommandDescriptorBlock[0]=0x1A;msReq32.fCommandDescriptorBlock[2]=0x08;msReq32.fCommandDescriptorBlock[4]=32;
        c.UserProcessParallelTask(msReq32,&respCode,&a3);
        checked(c.completions.back().fCompletionStatus==kSCSITaskStatus_GOOD && c.completions.back().fBytesTransferred==32);
        const uint8_t bdl = ms32.bytes[3];
        checked(bdl==8 && (ms32.bytes[4+bdl]&0x3F)==0x08 && ms32.bytes[4+bdl+1]==0x12 && (ms32.bytes[4+bdl+2]&0x04)==0x04);

        // Defensive zero-capacity guard: lunPublished=true with lunBlockCount=0 returns 02/3A/00 without underflow.
        c.ivars->lunBlockCount=0;
        IOBufferMemoryDescriptor rcBuf(32);OSAction a4;c.nextBuffer=&rcBuf;
        SCSIUserParallelTask rc16;rc16.fRequestedTransferCount=32;
        rc16.fCommandDescriptorBlock[0]=0x9E;rc16.fCommandDescriptorBlock[1]=0x10;rc16.fCommandDescriptorBlock[13]=32;
        c.UserProcessParallelTask(rc16,&respCode,&a4);
        checked(c.completions.back().fCompletionStatus==kSCSITaskStatus_CHECK_CONDITION);
        checked((c.completions.back().fSenseBuffer[2]&0x0F)==0x02 && c.completions.back().fSenseBuffer[12]==0x3A);
    }
#endif

    // Build 10 dynamic target lifecycle: attach, idempotent re-publish, rapid microsecond
    // unpublish+republish bounce (must destroy old target cache before creating new), and
    // mid-probe SIGKILL unpublish race.
    {
        xVolumeDext c;
        c.ivars->lunPublished=false;c.ivars->lunBlockSize=0;c.ivars->lunBlockCount=0;
        c.SyncVirtualTargetState();
        checked(c.targetEvents.empty() && !c.ivars->targetPublished);

        c.SetLUNGeometry(512, 209715200);
        checked(c.targetEvents.size()==1 && c.targetEvents[0]=="create:0");
        checked(c.ivars->targetPublished && c.ivars->activeTargetGeneration==1 && c.retains==c.releases);

        // Redundant publish with identical geometry is a strict no-op on target lifetime.
        c.SetLUNGeometry(512, 209715200);
        checked(c.targetEvents.size()==1 && c.ivars->activeTargetGeneration==1 && c.retains==c.releases);

        // Rapid microsecond bounce while publishQueue has not yet drained:
        c.pubQ.autoDrain=false;
        c.SetLUNGeometry(0, 0);
        c.SetLUNGeometry(512, 209715200);
        checked(c.ivars->desiredGeneration==2 && c.targetEvents.size()==1);
        c.pubQ.autoDrain=true;
        c.pubQ.drain();
        checked(c.targetEvents.size()==3 && c.targetEvents[1]=="destroy:0" && c.targetEvents[2]=="create:0");
        checked(c.ivars->targetPublished && c.ivars->activeTargetGeneration==2 && c.retains==c.releases);

        // Mid-create SIGKILL race: SetLUNGeometry(0, 0) arrives while UserCreateTargetForID(0) is running.
        c.SetLUNGeometry(0, 0);
        checked(c.targetEvents.size()==4 && c.targetEvents[3]=="destroy:0" && !c.ivars->targetPublished);
        c.onCreateTarget=[&]{ c.SetLUNGeometry(0, 0); };
        c.SetLUNGeometry(512, 209715200);
        checked(c.targetEvents.size()==6 && c.targetEvents[4]=="create:0" && c.targetEvents[5]=="destroy:0");
        checked(!c.ivars->targetPublished && c.ivars->activeTargetGeneration==0 && c.retains==c.releases);

        // Build 13 DisconnectDaemonSession: clears geometry synchronously under geometryLock
        // and defers AbortAllParkedTasks + SyncVirtualTargetState onto publishQueue so
        // xVolumeUserClient::Stop on Default queue NEVER calls ParallelTaskCompletion synchronously.
        c.onCreateTarget=nullptr;
        c.SetLUNGeometry(4096, 1024);
        checked(c.ivars->targetPublished && c.ivars->lunPublished && c.ivars->lunBlockSize==4096);
        IOBufferMemoryDescriptor dBuf0(4096), dBuf1(4096);
        OSAction dAct0, dAct1;
        SCSIUserParallelTask dReq={}; dReq.fCommandSize=16; dReq.fCommandDescriptorBlock[0]=0x88;
        checked(c.ParkTaskForDaemon(dReq, &dAct0, kXVolumeDirectionRead, 4096, &dBuf0, dBuf0.bytes.data(), 4096));
        checked(c.ParkTaskForDaemon(dReq, &dAct1, kXVolumeDirectionRead, 4096, &dBuf1, dBuf1.bytes.data(), 4096));
        XVolumeFetchBatchItem dFetched[1]={};
        checked(c.FetchPendingTaskBatch(dFetched, 1) == 1);
        c.completions.clear();
        c.pubQ.autoDrain = false;
        c.DisconnectDaemonSession(true);
        // Geometry is retracted immediately, while ParallelTaskCompletion has NOT run synchronously!
        checked(!c.ivars->lunPublished && c.ivars->lunBlockSize==0 && c.ivars->lunBlockCount==0);
        checked(c.completions.empty());
        checked(c.retains == c.releases + 1);
        c.pubQ.autoDrain = true;
        c.pubQ.drain();
        checked(c.completions.size() == 2);
        checked(!c.ivars->targetPublished && c.retains == c.releases);
        for(uint32_t s=0; s<kXVolumeRequestSlotCount; ++s) checked(SlotState(&c.ivars->tasks[s]) == kSlotFree);

        // H-DK-1 regression: UnpublishLUNForEpoch preserves kSlotZombie while shared arena
        // stays mapped and does NOT abort a newer PublishLUN generation's fresh tasks.
        const uint64_t ep = c.BeginDaemonSessionEpoch();
        checked(c.SetLUNGeometryForEpoch(ep, 4096, 1024));
        IOBufferMemoryDescriptor zBuf(4096), freshBuf(4096);
        OSAction zAct, freshAct;
        checked(c.ParkTaskForDaemon(dReq, &zAct, kXVolumeDirectionRead, 4096, &zBuf, zBuf.bytes.data(), 4096));
        XVolumeFetchBatchItem zItem[1]={};
        checked(c.FetchPendingTaskBatch(zItem, 1) == 1);
        c.pubQ.autoDrain = false;
        c.UnpublishLUNForEpoch(ep); // queues generation-bounded abort with reclaimZombies=false
        // Republish a NEW generation and park a fresh task before publishQueue drains!
        checked(c.SetLUNGeometryForEpoch(ep, 4096, 2048));
        checked(c.ParkTaskForDaemon(dReq, &freshAct, kXVolumeDirectionRead, 4096, &freshBuf, freshBuf.bytes.data(), 4096));
        c.pubQ.autoDrain = true;
        c.pubQ.drain();
        // Old fetched task MUST stay quarantined as kSlotZombie (arena still mapped!),
        // while fresh task from new generation MUST remain kSlotParked (untouched)!
        checked(SlotState(&c.ivars->tasks[zItem[0].slotIndex]) == kSlotZombie);
        XVolumeFetchBatchItem freshOut[1]={};
        checked(c.FetchPendingTaskBatch(freshOut, 1) == 1);
        c.CompleteTaskWithSlotHint(freshOut[0].taskTag, freshOut[0].slotIndex, 0, 4096, 0);
        c.CompleteTaskWithSlotHint(zItem[0].taskTag, zItem[0].slotIndex, 0, 4096, 0);
        checked(SlotState(&c.ivars->tasks[zItem[0].slotIndex]) == kSlotFree);
        c.SetLUNGeometry(0, 0);
    }

    // Batch fetch/complete + ABA-safe FIFO ring + 512-entry ring compaction.
    {
        xVolumeDext c;
        std::vector<IOBufferMemoryDescriptor> bufs(45, IOBufferMemoryDescriptor(4096));
        std::vector<OSAction> acts(45);

        // 1. ABA slot recycling preserves strict submission FIFO order:
        //    Park slot 0 (tag 1), fail it before fetch -> kSlotFree, park slot 1 (tag 2),
        //    rewind allocCursor to 0 so slot 0 is reused for tag 3. Fetch MUST yield tag 2 then tag 3.
        SCSIUserParallelTask req={}; req.fCommandSize=16; req.fCommandDescriptorBlock[0]=0x88;
        checked(c.ParkTaskForDaemon(req, &acts[0], kXVolumeDirectionRead, 4096, &bufs[0], bufs[0].bytes.data(), 4096));
        checked(c.ivars->tasks[0].taskTag==1);
        c.FailParkedSlot(0);
        checked(SlotState(&c.ivars->tasks[0])==kSlotFree);
        checked(c.ParkTaskForDaemon(req, &acts[1], kXVolumeDirectionRead, 4096, &bufs[1], bufs[1].bytes.data(), 4096));
        checked(c.ivars->tasks[1].taskTag==2);
        c.ivars->allocCursor=0;
        checked(c.ParkTaskForDaemon(req, &acts[2], kXVolumeDirectionRead, 4096, &bufs[2], bufs[2].bytes.data(), 4096));
        checked(c.ivars->tasks[0].taskTag==3);

        XVolumeFetchBatchItem batch[kXVolumeBatchMaxItems]={};
        uint32_t n=c.FetchPendingTaskBatch(batch, kXVolumeBatchMaxItems);
        checked(n==2);
        checked(batch[0].taskTag==2 && batch[0].slotIndex==1);
        checked(batch[1].taskTag==3 && batch[1].slotIndex==0);

        // Complete batch: item 0 with exact O(1) slotIndex, item 1 with wrong slotIndex hint (fallback scan).
        XVolumeCompleteBatchItem comp[2]={
            {batch[0].taskTag, batch[0].slotIndex, 0, 4096, 0},
            {batch[1].taskTag, 99u, 0, 4096, 0},
        };
        c.CompleteTaskBatchFromDaemon(comp, 2);
        checked(c.ivars->cCompleted==2);
        checked(SlotState(&c.ivars->tasks[0])==kSlotFree && SlotState(&c.ivars->tasks[1])==kSlotFree);

        // 2. Overflow compaction: > 600 aborted parks without fetches must compact cleanly
        //    without overwriting or reordering 40 live parked tasks.
        for(int k=0; k<600; ++k){
            IOBufferMemoryDescriptor tmpBuf(4096); OSAction tmpAct;
            checked(c.ParkTaskForDaemon(req, &tmpAct, kXVolumeDirectionRead, 4096, &tmpBuf, tmpBuf.bytes.data(), 4096));
            uint32_t lastSlot = (c.ivars->allocCursor + kXVolumeRequestSlotCount - 1) & (kXVolumeRequestSlotCount - 1);
            c.FailParkedSlot(lastSlot);
        }
        uint64_t firstLiveTag=0;
        std::vector<IOBufferMemoryDescriptor> liveBufs(40, IOBufferMemoryDescriptor(4096));
        std::vector<OSAction> liveActs(40);
        for(int k=0; k<40; ++k){
            checked(c.ParkTaskForDaemon(req, &liveActs[k], kXVolumeDirectionRead, 4096, &liveBufs[k], liveBufs[k].bytes.data(), 4096));
            if(k==0) firstLiveTag = c.ivars->nextTaskTag;
        }
        XVolumeFetchBatchItem b1[kXVolumeBatchMaxItems]={};
        XVolumeFetchBatchItem b2[kXVolumeBatchMaxItems]={};
        uint32_t n1=c.FetchPendingTaskBatch(b1, kXVolumeBatchMaxItems);
        uint32_t n2=c.FetchPendingTaskBatch(b2, kXVolumeBatchMaxItems);
        checked(n1==32 && n2==8);
        for(uint32_t i=0; i<32; ++i) checked(b1[i].taskTag == firstLiveTag + i);
        for(uint32_t i=0; i<8; ++i) checked(b2[i].taskTag == firstLiveTag + 32 + i);
        XVolumeCompleteBatchItem c1[32]={}, c2[8]={};
        for(uint32_t i=0; i<32; ++i) c1[i]={b1[i].taskTag, b1[i].slotIndex, 0, 4096, 0};
        for(uint32_t i=0; i<8; ++i) c2[i]={b2[i].taskTag, b2[i].slotIndex, 0, 4096, 0};
        c.CompleteTaskBatchFromDaemon(c1, 32);
        c.CompleteTaskBatchFromDaemon(c2, 8);
        checked(c.ivars->cCompleted==42);

        // 3. AbortAllParkedTasks two-pass sweep: reclaims kSlotParked, kSlotFetched, AND kSlotZombie
        //    across all 256 slots and resets parkedHead == parkedTail == 0.
        IOBufferMemoryDescriptor ab0(4096), ab1(4096), ab2(4096);
        OSAction aa0, aa1, aa2;
        checked(c.ParkTaskForDaemon(req, &aa0, kXVolumeDirectionRead, 4096, &ab0, ab0.bytes.data(), 4096));
        checked(c.ParkTaskForDaemon(req, &aa1, kXVolumeDirectionRead, 4096, &ab1, ab1.bytes.data(), 4096));
        checked(c.ParkTaskForDaemon(req, &aa2, kXVolumeDirectionRead, 4096, &ab2, ab2.bytes.data(), 4096));
        XVolumeFetchBatchItem oneFetched[2]={};
        checked(c.FetchPendingTaskBatch(oneFetched, 2) == 2); // 2 in kSlotFetched, 1 still in kSlotParked
        // Quarantine the first fetched slot into kSlotZombie via FailParkedSlot (simulating watchdog tick)
        c.FailParkedSlot(oneFetched[0].slotIndex);
        checked(SlotState(&c.ivars->tasks[oneFetched[0].slotIndex]) == kSlotZombie);
        checked(SlotState(&c.ivars->tasks[oneFetched[1].slotIndex]) == kSlotFetched);

        c.AbortAllParkedTasks("daemon disconnect");
        for(uint32_t s=0; s<kXVolumeRequestSlotCount; ++s){
            checked(SlotState(&c.ivars->tasks[s]) == kSlotFree);
            checked(c.ivars->tasks[s].completion == nullptr);
            checked(c.ivars->tasks[s].dataMD == nullptr);
        }
        checked(ab0.released && ab1.released && ab2.released);
        checked(c.ivars->cAborted == 2 && c.ivars->cZombieExpired == 2);
        checked(c.ivars->parkedHead == 0 && c.ivars->parkedTail == 0);
        checked(!c.HasPendingTasks());

        // HasPendingTasks + AbortFetchedTaskBatch (normal kSlotFetched -> kSlotFree, watchdog race kSlotZombie -> kSlotFree, and ABA tag guard)
        IOBufferMemoryDescriptor fb0(4096), fb1(4096), fb2(4096);
        OSAction fa0, fa1, fa2;
        checked(c.ParkTaskForDaemon(req, &fa0, kXVolumeDirectionRead, 4096, &fb0, fb0.bytes.data(), 4096));
        checked(c.ParkTaskForDaemon(req, &fa1, kXVolumeDirectionRead, 4096, &fb1, fb1.bytes.data(), 4096));
        checked(c.HasPendingTasks());
        XVolumeFetchBatchItem fetchedTwo[2]={};
        checked(c.FetchPendingTaskBatch(fetchedTwo, 2) == 2);
        checked(!c.HasPendingTasks());
        // Simulate watchdog racing on fetchedTwo[1] right before AbortFetchedTaskBatch runs
        c.FailParkedSlot(fetchedTwo[1].slotIndex);
        checked(SlotState(&c.ivars->tasks[fetchedTwo[1].slotIndex]) == kSlotZombie);
        uint64_t abortedBefore = c.ivars->cAborted;
        uint64_t zLateBefore = c.ivars->cZombieLate;
        uint64_t zExpBefore = c.ivars->cZombieExpired;
        c.AbortFetchedTaskBatch(fetchedTwo, 2);
        checked(SlotState(&c.ivars->tasks[fetchedTwo[0].slotIndex]) == kSlotFree);
        checked(SlotState(&c.ivars->tasks[fetchedTwo[1].slotIndex]) == kSlotFree);
        checked(fb0.released && fb1.released && fa0.releases == 1 && fa1.releases == 1);
        checked(c.ivars->cAborted == abortedBefore + 1);
        checked(c.ivars->cZombieLate == zLateBefore);
        checked(c.ivars->cZombieExpired == zExpBefore + 1);
        // ABA guard: a stale XVolumeFetchBatchItem with an old taskTag MUST NOT abort a recycled slot!
        checked(c.ParkTaskForDaemon(req, &fa2, kXVolumeDirectionRead, 4096, &fb2, fb2.bytes.data(), 4096));
        XVolumeFetchBatchItem recycled[1]={};
        checked(c.FetchPendingTaskBatch(recycled, 1) == 1);
        XVolumeFetchBatchItem stale = recycled[0];
        stale.taskTag += 99999;
        c.AbortFetchedTaskBatch(&stale, 1);
        checked(SlotState(&c.ivars->tasks[recycled[0].slotIndex]) == kSlotFetched);
        c.CompleteTaskWithSlotHint(recycled[0].taskTag, recycled[0].slotIndex, 0, 4096, 0);
        checked(SlotState(&c.ivars->tasks[recycled[0].slotIndex]) == kSlotFree);

        // 4. Event-driven AsyncCompletion wakeup (P1-1) + TASK_SET_FULL log rate-limiting (P0-2):
        IOUserClient wakeClient;
        OSAction wakeAct1, wakeAct2, wakeAct3;
        // Arm while empty -> armed=true, retains +1 on client & action.
        checked(c.ArmTaskNotification(&wakeClient, &wakeAct1));
        checked(c.ivars->notifyArmed == 1 && wakeClient.retains == 1 && wakeAct1.retains == 1);
        checked(wakeClient.asyncEvents.empty());
        // First ParkTaskForDaemon fires one-shot AsyncCompletion(kIOReturnSuccess, {1}) and releases refs.
        IOBufferMemoryDescriptor nb0(4096), nb1(4096);
        OSAction na0, na1;
        checked(c.ParkTaskForDaemon(req, &na0, kXVolumeDirectionRead, 4096, &nb0, nb0.bytes.data(), 4096));
        checked(c.ivars->notifyArmed == 0 && wakeClient.asyncEvents.size() == 1);
        checked(wakeClient.asyncEvents[0].status == kIOReturnSuccess && wakeClient.asyncEvents[0].arg0 == 1);
        checked(wakeClient.retains == wakeClient.releases && wakeAct1.retains == wakeAct1.releases);
        // Second ParkTaskForDaemon while disarmed does NOT fire again (zero hot-path overhead).
        checked(c.ParkTaskForDaemon(req, &na1, kXVolumeDirectionRead, 4096, &nb1, nb1.bytes.data(), 4096));
        checked(wakeClient.asyncEvents.size() == 1);
        // Arm while tasks are ALREADY pending -> returns false immediately (Dekker zero lost wakeup)!
        checked(!c.ArmTaskNotification(&wakeClient, &wakeAct2));
        checked(c.ivars->notifyArmed == 0 && wakeAct2.retains == wakeAct2.releases);
        // Drain pending tasks, re-arm, then DisarmTaskNotification aborts cleanly with kIOReturnAborted.
        XVolumeFetchBatchItem drainTwo[2]={};
        checked(c.FetchPendingTaskBatch(drainTwo, 2) == 2);
        c.CompleteTaskWithSlotHint(drainTwo[0].taskTag, drainTwo[0].slotIndex, 0, 4096, 0);
        c.CompleteTaskWithSlotHint(drainTwo[1].taskTag, drainTwo[1].slotIndex, 0, 4096, 0);
        checked(c.ArmTaskNotification(&wakeClient, &wakeAct3));
        c.DisarmTaskNotification(&wakeClient);
        checked(c.ivars->notifyArmed == 0 && wakeClient.asyncEvents.size() == 2);
        checked(wakeClient.asyncEvents[1].status == kIOReturnAborted && wakeClient.asyncEvents[1].arg0 == 0);
        checked(wakeClient.retains == wakeClient.releases && wakeAct3.retains == wakeAct3.releases);

        // TASK_SET_FULL log rate limiter: 1st refusal in tick 0 logs, 2nd & 3rd suppress, next tick logs suppressed=2.
        uint64_t suppressed = 99;
        c.ivars->watchdogTick = 0;
        checked(ShouldLogParkFull(c.ivars, &suppressed) && suppressed == 0);
        checked(!ShouldLogParkFull(c.ivars, &suppressed));
        checked(!ShouldLogParkFull(c.ivars, &suppressed));
        checked(c.ivars->suppressedParkFullLogs == 2);
        c.ivars->watchdogTick = 1;
        checked(ShouldLogParkFull(c.ivars, &suppressed) && suppressed == 2);
        checked(c.ivars->suppressedParkFullLogs == 0);
    }

    // 5. Event-driven watchdog timer (0 idle wakeups/sec), CopyStats idle liveness
    //    probe, and slot-0 cache locality reuse on CompleteTaskWithSlotHint.
    {
        xVolumeDext c;
        SCSIUserParallelTask req={}; req.fCommandSize=16; req.fCommandDescriptorBlock[0]=0x88;

        // Idle start: timer is disarmed, 0 WakeAtTime calls.
        checked(c.ivars->watchdogTimerArmed == 0 && c.wdTimer.wakeCalls == 0);

        // CopyStats while idle dispatches one liveness probe onto watchdogQueue
        // so two consecutive samples observe watchdogTick advancing (xvolctl dext stats).
        uint64_t st1[kXVolumeStatsScalarCount]={}, st2[kXVolumeStatsScalarCount]={};
        c.CopyStats(st1, kXVolumeStatsScalarCount);
        c.CopyStats(st2, kXVolumeStatsScalarCount);
        checked(st2[kXVolumeStatsWatchdogTick] == st1[kXVolumeStatsWatchdogTick] + 1);
        checked(c.wdTimer.wakeCalls == 0 && c.ivars->watchdogTimerArmed == 0);
        checked(c.retains == c.releases);

        // QD=1 repeated park -> fetch -> complete reuses slot 0 every time and
        // arms the watchdog timer only once while active.
        for (int iter = 0; iter < 16; ++iter) {
            IOBufferMemoryDescriptor b(4096); OSAction a;
            checked(c.ParkTaskForDaemon(req, &a, kXVolumeDirectionRead, 4096, &b, b.bytes.data(), 4096));
            XVolumeFetchBatchItem item[1]={};
            checked(c.FetchPendingTaskBatch(item, 1) == 1);
            checked(item[0].slotIndex == 0);
            c.CompleteTaskWithSlotHint(item[0].taskTag, item[0].slotIndex, 0, 4096, 0);
            checked(c.ivars->allocCursor == 0);
        }
        checked(c.ivars->watchdogTimerArmed == 1 && c.wdTimer.wakeCalls == 1);
        checked(c.wdTimer.lastOptions == kIOTimerClockUptimeRaw);
        checked(c.wdTimer.lastLeeway == (uint64_t)kWatchdogLeewayMs * 1000000ull);

        // CopyStats while timer is armed does NOT artificially bump watchdogTick.
        uint64_t stArmed1[kXVolumeStatsScalarCount]={}, stArmed2[kXVolumeStatsScalarCount]={};
        c.CopyStats(stArmed1, kXVolumeStatsScalarCount);
        c.CopyStats(stArmed2, kXVolumeStatsScalarCount);
        checked(stArmed2[kXVolumeStatsWatchdogTick] == stArmed1[kXVolumeStatsWatchdogTick]);

        // Trailing RunWatchdogTick with 0 live slots disarms timer (no new WakeAtTime!).
        c.RunWatchdogTick();
        checked(c.ivars->watchdogTimerArmed == 0);
        checked(c.wdTimer.wakeCalls == 1);

        // Stuck task re-arms timer, keeps re-arming across ticks, and times out at tick 17.
        IOBufferMemoryDescriptor stuckBuf(4096); OSAction stuckAct;
        checked(c.ParkTaskForDaemon(req, &stuckAct, kXVolumeDirectionRead, 4096, &stuckBuf, stuckBuf.bytes.data(), 4096));
        checked(c.ivars->watchdogTimerArmed == 1 && c.wdTimer.wakeCalls == 2);
        for (int t = 0; t < kWatchdogTimeoutTicks - 1; ++t) {
            c.RunWatchdogTick();
            checked(c.ivars->cWatchdogFail == 0);
            checked(c.ivars->watchdogTimerArmed == 1);
        }
        checked(c.wdTimer.wakeCalls == 2 + (kWatchdogTimeoutTicks - 1));
        c.RunWatchdogTick();
        checked(c.ivars->cWatchdogFail == 1);
        // After failing the sole stuck task (remainingLive == 0), timer immediately disarms!
        checked(c.ivars->watchdogTimerArmed == 0);
        checked(c.wdTimer.wakeCalls == 2 + (kWatchdogTimeoutTicks - 1));
        checked(c.retains == c.releases);
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == 0ull);
    }

    // 6. 256-bit busySlotMask[4] wraparound, full saturation, word-boundary bits,
    //    !kMediumPresent rollback, zombie retention/reclaim, sparse word-3 watchdog,
    //    and ring-wraparound FetchPendingTaskBatch memcpy split.
    {
        xVolumeDext c;
        SCSIUserParallelTask req={}; req.fCommandSize=16; req.fCommandDescriptorBlock[0]=0x88;

        // Fill all 256 slots: every bit across all 4 words must be 1, 257th park fails with cParkFull++.
        std::vector<IOBufferMemoryDescriptor> fullBufs(kXVolumeRequestSlotCount, IOBufferMemoryDescriptor(4096));
        std::vector<OSAction> fullActs(kXVolumeRequestSlotCount);
        for (uint32_t i = 0; i < kXVolumeRequestSlotCount; ++i) {
            checked(c.ParkTaskForDaemon(req, &fullActs[i], kXVolumeDirectionRead, 4096,
                                        &fullBufs[i], fullBufs[i].bytes.data(), 4096));
        }
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == ~0ull);
        IOBufferMemoryDescriptor extraBuf(4096); OSAction extraAct;
        uint64_t parkFullBefore = c.ivars->cParkFull;
        checked(!c.ParkTaskForDaemon(req, &extraAct, kXVolumeDirectionRead, 4096,
                                     &extraBuf, extraBuf.bytes.data(), 4096));
        checked(c.ivars->cParkFull == parkFullBefore + 1);

        // Fetch all 256 in 8 batches of 32 and verify FIFO + complete only word-boundary slots.
        std::vector<XVolumeFetchBatchItem> allFetched;
        for (int b = 0; b < 8; ++b) {
            XVolumeFetchBatchItem batch[kXVolumeBatchMaxItems]={};
            uint32_t got = c.FetchPendingTaskBatch(batch, kXVolumeBatchMaxItems);
            checked(got == kXVolumeBatchMaxItems);
            allFetched.insert(allFetched.end(), batch, batch + got);
        }
        checked(!c.HasPendingTasks());

        // Free 8 word-boundary slots across words 0..3: {0, 63, 64, 127, 128, 191, 192, 255}.
        const uint32_t boundaries[] = {0u, 63u, 64u, 127u, 128u, 191u, 192u, 255u};
        for (uint32_t idx : boundaries) {
            c.CompleteTaskWithSlotHint(allFetched[idx].taskTag, idx, 0, 4096, 0);
            checked((c.ivars->busySlotMask[idx >> 6u] & (1ull << (idx & 63u))) == 0ull);
        }

        // Circular wraparound check starting at allocCursor = 129:
        // must claim 191, 192, 255, 0, 63, 64, 127, 128 in exact circular order!
        c.ivars->allocCursor = 129u;
        const uint32_t expectedOrder[] = {191u, 192u, 255u, 0u, 63u, 64u, 127u, 128u};
        std::vector<IOBufferMemoryDescriptor> wrapBufs(8, IOBufferMemoryDescriptor(4096));
        std::vector<OSAction> wrapActs(8);
        for (int k = 0; k < 8; ++k) {
            checked(c.ParkTaskForDaemon(req, &wrapActs[k], kXVolumeDirectionRead, 4096,
                                        &wrapBufs[k], wrapBufs[k].bytes.data(), 4096));
            uint32_t claimed = (c.ivars->allocCursor + kXVolumeRequestSlotCount - 1u) & (kXVolumeRequestSlotCount - 1u);
            checked(claimed == expectedOrder[k]);
        }
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == ~0ull);

        // Drain everything via AbortAllParkedTasks and confirm all 4 bitmask words return to 0.
        c.AbortAllParkedTasks("bitmask full reset");
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == 0ull);

        // !kMediumPresent rollback inside ParkTaskForDaemon must clear busySlotMask bit (zero leak).
        c.SetLUNGeometry(0, 0);
        IOBufferMemoryDescriptor rbBuf(4096); OSAction rbAct;
        checked(!c.ParkTaskForDaemon(req, &rbAct, kXVolumeDirectionRead, 4096,
                                     &rbBuf, rbBuf.bytes.data(), 4096));
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == 0ull);
        checked(rbAct.retains == rbAct.releases);

        // Sparse slot 255 (word 3, bit 63): watchdog timeout -> zombie keeps bit set -> late complete clears bit!
        c.SetLUNGeometry(512, 209715200);
        c.ivars->allocCursor = 255u;
        IOBufferMemoryDescriptor w3Buf(4096); OSAction w3Act;
        checked(c.ParkTaskForDaemon(req, &w3Act, kXVolumeDirectionRead, 4096,
                                    &w3Buf, w3Buf.bytes.data(), 4096));
        checked(c.ivars->busySlotMask[3] == (1ull << 63u));
        XVolumeFetchBatchItem w3Item[1]={};
        checked(c.FetchPendingTaskBatch(w3Item, 1) == 1 && w3Item[0].slotIndex == 255u);
        uint64_t stSparse[kXVolumeStatsScalarCount]={};
        c.CopyStats(stSparse, kXVolumeStatsScalarCount);
        checked(stSparse[kXVolumeStatsInflight] == 1 && stSparse[kXVolumeStatsZombies] == 0);
        for (int t = 0; t < kWatchdogTimeoutTicks; ++t) c.RunWatchdogTick();
        checked(SlotState(&c.ivars->tasks[255]) == kSlotZombie);
        checked(c.ivars->busySlotMask[3] == (1ull << 63u)); // quarantined zombie keeps bit set!
        c.CopyStats(stSparse, kXVolumeStatsScalarCount);
        checked(stSparse[kXVolumeStatsInflight] == 0 && stSparse[kXVolumeStatsZombies] == 1);
        c.CompleteTaskWithSlotHint(w3Item[0].taskTag, 255u, 0, 4096, 0);
        checked(SlotState(&c.ivars->tasks[255]) == kSlotFree);
        checked(c.ivars->busySlotMask[3] == 0ull);

        // FetchPendingTaskBatch ring wraparound across kParkedRingCapacity boundary (500..524 -> wraps 511->0).
        c.ivars->parkedHead = 500ull;
        c.ivars->parkedTail = 500ull;
        std::vector<IOBufferMemoryDescriptor> rwBufs(24, IOBufferMemoryDescriptor(4096));
        std::vector<OSAction> rwActs(24);
        uint64_t firstTag = c.ivars->nextTaskTag + 1ull;
        for (int k = 0; k < 24; ++k) {
            checked(c.ParkTaskForDaemon(req, &rwActs[k], kXVolumeDirectionRead, 4096,
                                        &rwBufs[k], rwBufs[k].bytes.data(), 4096));
        }
        XVolumeFetchBatchItem rwOut[kXVolumeBatchMaxItems]={};
        checked(c.FetchPendingTaskBatch(rwOut, kXVolumeBatchMaxItems) == 24u);
        XVolumeCompleteBatchItem rwComp[24]={};
        for (uint32_t k = 0; k < 24; ++k) {
            checked(rwOut[k].taskTag == firstTag + k);
            rwComp[k] = {rwOut[k].taskTag, rwOut[k].slotIndex, 0, 4096, 0};
        }
        c.CompleteTaskBatchFromDaemon(rwComp, 24u);
        for (int w = 0; w < 4; ++w) checked(c.ivars->busySlotMask[w] == 0ull);
        checked(c.ivars->allocCursor == 0u);
    }

    std::printf("actual completion bodies: %d assertions passed; copy API=%d compat27_2=%d\n",cases,XVOLUME_HAS_COPY_DATA_BUFFER,XVOLUME_HAS_27_2_DATA_BUFFER);
}
'''


class CompletionRegression(unittest.TestCase):
    def test_real_cpp_completion_paths(self):
        source = SOURCE.read_text()
        # The production function bodies are compiled, rather than reimplemented
        # in a behavior model. Only framework objects and OS availability are shims.
        pieces = [PRELUDE]
        pieces.append("static bool SafeTaskDataBuffersAvailable()\n" +
                      body(source, "static bool SafeTaskDataBuffersAvailable").replace(
                          "__builtin_available(driverkit 27.3, *)", "true"))
        for marker, prefix in [
            ("struct ParkedTask", "struct ParkedTask\n"),
            ("struct ParkedRingEntry", "struct ParkedRingEntry\n"),
            ("static inline uint64_t SlotLoad", "static inline uint64_t SlotLoad(ParkedTask* t)\n"),
            ("static inline uint32_t SlotWordState", "static inline uint32_t SlotWordState(uint64_t word)\n"),
            ("static inline uint64_t SlotWordGen", "static inline uint64_t SlotWordGen(uint64_t word)\n"),
            ("static inline uint64_t MakeSlotWord", "static inline uint64_t MakeSlotWord(uint64_t gen,uint32_t state)\n"),
            ("static inline uint32_t SlotState", "static inline uint32_t SlotState(ParkedTask* t)\n"),
            ("static inline bool SlotClaimFreeForParking", "static inline bool SlotClaimFreeForParking(ParkedTask* t,uint64_t* outGen)\n"),
            ("static inline bool SlotCASGen", "static inline bool SlotCASGen(ParkedTask* t,uint64_t gen,uint32_t from,uint32_t to)\n"),
            ("static inline void SlotStoreGen", "static inline void SlotStoreGen(ParkedTask* t,uint64_t gen,uint32_t to)\n"),
            ("static inline void AcquireGeometryLock", "static inline void AcquireGeometryLock(uint32_t* lock)\n"),
            ("static inline void ReleaseGeometryLock", "static inline void ReleaseGeometryLock(uint32_t* lock)\n"),
            ("static inline void CountUp", "static inline void CountUp(uint64_t* counter)\n"),
            ("static inline void PutBE32", "static inline void PutBE32(uint8_t* p,uint32_t v)\n"),
            ("static inline void PutBE64", "static inline void PutBE64(uint8_t* p,uint64_t v)\n"),
            ("static inline uint32_t GetBE32", "static inline uint32_t GetBE32(const uint8_t* p)\n"),
            ("static inline uint64_t GetBE64", "static inline uint64_t GetBE64(const uint8_t* p)\n"),
            ("MakeSense(uint8_t * sense", "static uint8_t MakeSense(uint8_t* sense,uint8_t key,uint8_t asc,uint8_t ascq)\n"),
        ]:
            pieces.append(prefix + body(source, marker) + (";" if marker in ("struct ParkedTask", "struct ParkedRingEntry") else ""))
        pieces.append(CLASS)
        for marker, prefix in [
            ("static inline void BeginGeometryWrite", "static inline void BeginGeometryWrite(xVolumeDext_IVars* ivars)\n"),
            ("static inline void EndGeometryWrite", "static inline void EndGeometryWrite(xVolumeDext_IVars* ivars)\n"),
            ("static inline void ReadGeometrySnapshotEx", "static inline void ReadGeometrySnapshotEx(xVolumeDext_IVars* ivars,uint32_t* outBlockSize,uint64_t* outBlockCount,bool* outPresent,uint64_t* outTargetGen,uint64_t* outSeq)\n"),
            ("static inline void ReadGeometrySnapshot(", "static inline void ReadGeometrySnapshot(xVolumeDext_IVars* ivars,uint32_t* outBlockSize,uint64_t* outBlockCount,bool* outPresent)\n"),
            ("static inline void EnterRingMaintenance", "static inline void EnterRingMaintenance(xVolumeDext_IVars* ivars)\n"),
            ("static inline void LeaveRingMaintenance", "static inline void LeaveRingMaintenance(xVolumeDext_IVars* ivars)\n"),
            ("static inline void ClearBusySlotBit", "static inline void ClearBusySlotBit(xVolumeDext_IVars* ivars,uint32_t index)\n"),
            ("static inline void ReleaseSlotToFree", "static inline void ReleaseSlotToFree(xVolumeDext_IVars* ivars,uint32_t index,uint64_t gen)\n"),
            ("static inline bool TryReclaimSlotToFree", "static inline bool TryReclaimSlotToFree(xVolumeDext_IVars* ivars,uint32_t index,uint64_t gen,uint32_t fromState)\n"),
            ("static inline bool TryClaimFreeSlot", "static inline bool TryClaimFreeSlot(xVolumeDext_IVars* ivars,uint32_t start,uint32_t* outIndex,uint64_t* outGen)\n"),
            ("static inline void PullBackAllocCursor", "static inline void PullBackAllocCursor(xVolumeDext_IVars* ivars,uint32_t freedSlot)\n"),
            ("static inline bool ShouldLogParkFull", "static inline bool ShouldLogParkFull(xVolumeDext_IVars* ivars,uint64_t* outSuppressed)\n"),
        ]:
            pieces.append(prefix + body(source, marker))
        for marker, prefix in [
            ("IMPL(xVolumeDext, UserDoesHBAPerformDeviceManagement)", "int xVolumeDext::UserDoesHBAPerformDeviceManagement(bool* result)\n"),
            ("IMPL(xVolumeDext, UserGetDMASpecification)", "int xVolumeDext::UserGetDMASpecification(uint64_t* maxTransferSize,uint32_t* alignment,uint8_t* numAddressBits,DMAOutputSegmentType* segmentType)\n"),
            ("xVolumeDext::SyncVirtualTargetState", "void xVolumeDext::SyncVirtualTargetState()\n"),
            ("xVolumeDext::BeginDaemonSessionEpoch", "uint64_t xVolumeDext::BeginDaemonSessionEpoch()\n"),
            ("xVolumeDext::SetLUNGeometryForEpoch", "bool xVolumeDext::SetLUNGeometryForEpoch(uint64_t epoch,uint32_t blockSize,uint64_t blockCount)\n"),
            ("xVolumeDext::SetLUNGeometry(", "void xVolumeDext::SetLUNGeometry(uint32_t blockSize,uint64_t blockCount)\n"),
            ("xVolumeDext::UnpublishLUNForEpoch", "void xVolumeDext::UnpublishLUNForEpoch(uint64_t epoch)\n"),
            ("xVolumeDext::RetractGeometryForEpoch", "void xVolumeDext::RetractGeometryForEpoch(uint64_t epoch,bool unpublishLUN)\n"),
            ("xVolumeDext::AllocateDataPlaneOwnerToken", "uint64_t xVolumeDext::AllocateDataPlaneOwnerToken()\n"),
            ("xVolumeDext::ClaimDataPlaneOwner", "bool xVolumeDext::ClaimDataPlaneOwner(uint64_t ownerToken)\n"),
            ("xVolumeDext::ReleaseDataPlaneOwner", "void xVolumeDext::ReleaseDataPlaneOwner(uint64_t ownerToken)\n"),
            ("xVolumeDext::ScheduleDaemonDisconnectWorkForOwner", "void xVolumeDext::ScheduleDaemonDisconnectWorkForOwner(bool unpublishLUN,uint64_t ownerToken)\n"),
            ("xVolumeDext::ScheduleDaemonDisconnectWork(", "void xVolumeDext::ScheduleDaemonDisconnectWork(bool unpublishLUN)\n"),
            ("xVolumeDext::DisconnectDaemonSession", "void xVolumeDext::DisconnectDaemonSession(bool unpublishLUN)\n"),
            ("xVolumeDext::CopyStats", "void xVolumeDext::CopyStats(uint64_t* out,uint32_t count)\n"),
            ("xVolumeDext::ArmWatchdogIfNeeded", "void xVolumeDext::ArmWatchdogIfNeeded()\n"),
            ("xVolumeDext::RunWatchdogTick", "void xVolumeDext::RunWatchdogTick()\n"),
            ("xVolumeDext::HasPendingTasks", "bool xVolumeDext::HasPendingTasks()\n"),
            ("xVolumeDext::ArmTaskNotification", "bool xVolumeDext::ArmTaskNotification(IOUserClient* client,OSAction* action)\n"),
            ("xVolumeDext::DisarmTaskNotification", "void xVolumeDext::DisarmTaskNotification(IOUserClient* client)\n"),
            ("xVolumeDext::SignalTaskAvailableIfArmed", "void xVolumeDext::SignalTaskAvailableIfArmed()\n"),
            ("xVolumeDext::FetchPendingTaskBatch", "uint32_t xVolumeDext::FetchPendingTaskBatch(void* outItems,uint32_t maxItems)\n"),
            ("xVolumeDext::AbortFetchedTaskBatch", "void xVolumeDext::AbortFetchedTaskBatch(const void* rawItems,uint32_t count)\n"),
            ("xVolumeDext::FetchPendingTask(", "bool xVolumeDext::FetchPendingTask(uint64_t* taskTag,uint32_t* slotIndex,uint32_t* targetID,uint32_t* lun,uint32_t* direction,uint32_t* transferLength,uint64_t* cdbLow,uint64_t* cdbHigh,uint32_t* cdbLength)\n"),
            ("xVolumeDext::FailParkedSlotWithGen", "bool xVolumeDext::FailParkedSlotWithGen(uint32_t index,uint64_t expectedGen)\n"),
            ("xVolumeDext::FailParkedSlot(", "void xVolumeDext::FailParkedSlot(uint32_t index)\n"),
            ("xVolumeDext::AbortParkedTasksUpToGeneration", "void xVolumeDext::AbortParkedTasksUpToGeneration(uint64_t maxTargetGen,bool reclaimZombies,const char* reason)\n"),
            ("xVolumeDext::AbortAllParkedTasks", "void xVolumeDext::AbortAllParkedTasks(const char* reason)\n"),
            ("CompleteTaskInternal(", "static void CompleteTaskInternal(xVolumeDext* ctrl,xVolumeDext_IVars* ivars,uint8_t* arenaBase,uint64_t taskTag,uint32_t slotHint,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength,uint32_t* outFreedSlot,bool* outDidComplete,uint64_t* deferredClearMask=nullptr)\n"),
            ("xVolumeDext::CompleteTaskWithSlotHint", "void xVolumeDext::CompleteTaskWithSlotHint(uint64_t taskTag,uint32_t slotHint,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength)\n"),
            ("xVolumeDext::CompleteTaskFromDaemonEx", "void xVolumeDext::CompleteTaskFromDaemonEx(uint64_t taskTag,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength)\n"),
            ("xVolumeDext::CompleteTaskBatchFromDaemon", "void xVolumeDext::CompleteTaskBatchFromDaemon(const void* items,uint32_t count)\n"),
            ("ParkTaskForDaemonImpl(", "static bool ParkTaskForDaemonImpl(xVolumeDext* ctrl,xVolumeDext_IVars* ivars,const SCSIUserParallelTask& parallelRequest,OSAction* completion,uint32_t direction,uint32_t transferLength,IOBufferMemoryDescriptor* dataMD,uint8_t* dataPtr,uint64_t dataLen,uint8_t* preloadedArena=nullptr,uint64_t snapTargetGen=0ull,uint64_t snapGeomSeq=~0ull)\n"),
            ("IMPL(xVolumeDext, UserProcessParallelTask)", "int xVolumeDext::UserProcessParallelTask(SCSIUserParallelTask parallelRequest,uint32_t* response,OSAction* completion)\n"),
            ("xVolumeDext::ParkTaskForDaemon", "bool xVolumeDext::ParkTaskForDaemon(SCSIUserParallelTask parallelRequest,OSAction* completion,uint32_t direction,uint32_t transferLength,IOBufferMemoryDescriptor* dataMD,uint8_t* dataPtr,uint64_t dataLen)\n"),
        ]:
            pieces.append(prefix + body(source, marker).replace("__builtin_available(driverkit 27.3, *)", "true"))
        pieces.append(MAIN)
        with tempfile.TemporaryDirectory(prefix="dext-completion-") as directory:
            path = pathlib.Path(directory)
            cpp = path / "regression.cpp"
            cpp.write_text("\n".join(pieces))
            matrix = [
                (0, 0, []),
                (1, 0, []),
                (0, 1, []),
                (0, 1, ["-DXVOLUME_MAX_SEGMENT_BYTES_OVERRIDE=16384", "-DXVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE=4096"]),
            ]
            for idx, (copy_api, compat_27_2, extra_defs) in enumerate(matrix):
                executable = path / f"regression-{idx}-{copy_api}-{compat_27_2}"
                result = subprocess.run([
                    "/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                    "-fsanitize=address,undefined",
                    f"-DXVOLUME_HAS_COPY_DATA_BUFFER={copy_api}",
                    f"-DXVOLUME_HAS_27_2_DATA_BUFFER={compat_27_2}",
                    *extra_defs,
                    "-I", str(REPO / "apps/xVolumeDext"), str(cpp), "-o", str(executable),
                ], capture_output=True, text=True, timeout=40)
                self.assertEqual(result.returncode, 0, result.stderr)
                result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                print(result.stdout, end="")

    def _assemble_userclient_dext_cpp(self, main_body):
        dext_source = SOURCE.read_text()
        uc_source = USERCLIENT_SOURCE.read_text()
        uc_start = uc_source.index("struct xVolumeUserClient_IVars")
        uc_body = uc_source[uc_start:]

        stress_prelude = r'''
#include <array>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <time.h>
#include <vector>
#include "TaskDataBufferLifetime.h"
#include "../Shared/xVolumeUserClientShared.h"

using kern_return_t = int;
using DMAOutputSegmentType = uint32_t;
constexpr DMAOutputSegmentType kDMAOutputSegmentHost64 = 1;
constexpr uint64_t kIOTimerClockUptimeRaw = 0x88ull;
constexpr int kIOReturnSuccess=0, kIOReturnUnsupported=1, kIOReturnNoMemory=2, kIOReturnNotFound=3, kIOReturnNoDevice=4;
using IOUserClientAsyncArgumentsArray = uint64_t[16];
constexpr int kIOReturnBadArgument=5, kIOReturnNotPermitted=6, kIOReturnAborted=7;
constexpr uint64_t kIOMemoryDirectionInOut=3;
constexpr int kScsiUserParallelTaskResponseCurrentVersion1=1;
constexpr int kSCSIServiceResponse_Request_In_Process=0;
constexpr int kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE=1;
constexpr int kSCSIServiceResponse_TASK_COMPLETE=2;
constexpr int kSCSIServiceResponse_FUNCTION_COMPLETE=4;
constexpr int kSCSITaskStatus_GOOD=0, kSCSITaskStatus_CHECK_CONDITION=2;
constexpr int kSCSITaskStatus_DeliveryFailure=3, kSCSITaskStatus_DeviceNotPresent=4;
constexpr int kSCSITaskStatus_TASK_SET_FULL=5, kMaxSenseBufferSize=96;
constexpr int kSlotFree=0,kSlotParking=1,kSlotParked=2,kSlotFetched=3,kSlotCompleting=4,kSlotZombie=5,kSlotCompletingReclaimed=6;
constexpr int kWatchdogIntervalMs=2000, kWatchdogLeewayMs=200, kWatchdogTimeoutTicks=17;
constexpr int kParkedRingCapacity=512;
constexpr int kVirtualTargetID=0,kAdvertiseWriteCache=1;
#define XVOLUME_DEXT_RAM_DISK 0
#define XVOLUME_DEXT_PREPUBLISH_MEDIA 0
#define kLUNBlockSize (ivars->lunBlockSize)
#define kLUNBlockCount (ivars->lunBlockCount)
#define kMediumPresent (ivars->lunPublished)
#define Log(...) ((void)0)
#define _IOKIT_UIODISPATCHQUEUE_H 1
#define xVolumeDext_h 1
#define XVOLUME_DEXT_EPOCH_BRIDGE 1
#define kIOUserClientQueueNameExternalMethod "IOUserClientQueueExternalMethod"
#define OSDynamicCast(Type, obj) dynamic_cast<Type*>(obj)
#define OSSafeReleaseNULL(obj) do { if (obj) { (obj)->release(); (obj) = nullptr; } } while (0)
#define IONewZero(type, count) static_cast<type*>(std::calloc((count), sizeof(type)))
#define IOSafeDeleteNULL(ptr, type, count) do { if (ptr) { std::free(ptr); (ptr) = nullptr; } } while (0)
#define SUPERDISPATCH 0
#define xVolumeUserClient_Start_Args IOService * provider
#define xVolumeUserClient_Stop_Args IOService * provider
#define xVolumeUserClient_CopyClientMemoryForType_Args uint64_t type, uint64_t * options, IOMemoryDescriptor ** memory
#define xVolumeDext_UserProcessParallelTask_Args SCSIUserParallelTask parallelRequest, uint32_t * response, OSAction * completion
#define xVolumeDext_UserAbortTaskRequest_Args uint64_t theT, uint64_t theL, uint64_t theQ, uint32_t * response
#define xVolumeDext_UserAbortTaskSetRequest_Args uint64_t theT, uint64_t theL, uint32_t * response
#define xVolumeDext_UserClearACARequest_Args uint64_t theT, uint64_t theL, uint32_t * response
#define xVolumeDext_UserClearTaskSetRequest_Args uint64_t theT, uint64_t theL, uint32_t * response
#define xVolumeDext_UserLogicalUnitResetRequest_Args uint64_t theT, uint64_t theL, uint32_t * response
#define xVolumeDext_UserTargetResetRequest_Args uint64_t theT, uint32_t * response
#define IMPL(cls, method) cls::method##_Impl(cls##_##method##_Args)

struct OSObject {
    std::atomic<int> retains{0};
    std::atomic<int> releases{0};
    virtual ~OSObject() = default;
    virtual void retain() { retains.fetch_add(1, std::memory_order_relaxed); }
    virtual void release() { releases.fetch_add(1, std::memory_order_relaxed); }
};
struct OSString : OSObject {
    std::string value;
    explicit OSString(const char* s): value(s ? s : "") {}
    bool isEqualTo(const char* s) const { return s != nullptr && value == s; }
};
struct OSArray : OSObject {
    std::vector<OSObject*> items;
    OSArray(std::initializer_list<OSObject*> init): items(init) {}
    uint32_t getCount() const { return static_cast<uint32_t>(items.size()); }
    OSObject* getObject(uint32_t i) const { return i < items.size() ? items[i] : nullptr; }
};
struct OSDictionary : OSObject {
    bool heapOwned = false;
    std::map<std::string, OSObject*> values;
    OSDictionary() = default;
    OSDictionary(const char* k, OSObject* v) { values[k] = v; }
    static OSDictionary* withCapacity(uint32_t) {
        auto* d = new OSDictionary();
        d->heapOwned = true;
        return d;
    }
    OSObject* getObject(const char* key) const {
        if (!key) return nullptr;
        auto it = values.find(key);
        return it == values.end() ? nullptr : it->second;
    }
    void release() override {
        int r = releases.fetch_add(1, std::memory_order_acq_rel) + 1;
        if (heapOwned && r > retains.load(std::memory_order_acquire)) {
            delete this;
        }
    }
};
struct OSData : OSObject {
    std::vector<uint8_t> bytes;
    static OSData* withCapacity(uint32_t cap) {
        auto* d = new OSData();
        d->bytes.reserve(cap);
        return d;
    }
    static OSData* withBytes(const void* src, size_t len) {
        auto* d = new OSData();
        if (src && len > 0) {
            const auto* p = static_cast<const uint8_t*>(src);
            d->bytes.assign(p, p + len);
        }
        return d;
    }
    size_t getLength() const { return bytes.size(); }
    const void* getBytesNoCopy() const { return bytes.empty() ? nullptr : bytes.data(); }
    bool appendBytes(const void* src, size_t len) {
        if (len == 0) return true;
        if (!src) return false;
        const auto* p = static_cast<const uint8_t*>(src);
        bytes.insert(bytes.end(), p, p + len);
        return true;
    }
    void release() override {
        int r = releases.fetch_add(1, std::memory_order_acq_rel) + 1;
        if (r > retains.load(std::memory_order_acquire)) {
            delete this;
        }
    }
};
struct IODispatchQueue : OSObject {
    static bool failCreate;
    std::string name;
    bool autoDrain = true;
    std::mutex mu;
    std::vector<std::function<void()>> pending;
    explicit IODispatchQueue(const char* n): name(n ? n : "") {}
    static kern_return_t Create(const char* name, uint64_t, uint64_t, IODispatchQueue** out) {
        if (failCreate) { *out = nullptr; return kIOReturnNoMemory; }
        *out = new IODispatchQueue(name);
        return kIOReturnSuccess;
    }
    template <typename Block>
    void DispatchAsync(Block b) {
        bool shouldDrain = false;
        {
            std::lock_guard<std::mutex> lk(mu);
            pending.emplace_back(b);
            shouldDrain = autoDrain;
        }
        if (shouldDrain) drain();
    }
    void drain() {
        while (true) {
            std::function<void()> fn;
            {
                std::lock_guard<std::mutex> lk(mu);
                if (pending.empty()) break;
                fn = std::move(pending.front());
                pending.erase(pending.begin());
            }
            fn();
        }
    }
    void release() override {
        int r = releases.fetch_add(1, std::memory_order_acq_rel) + 1;
        if (r > retains.load(std::memory_order_acquire)) {
            delete this;
        }
    }
};
bool IODispatchQueue::failCreate = false;

struct IOTimerDispatchSource : OSObject {
    std::atomic<uint64_t> wakeCalls{0};
    kern_return_t WakeAtTime(uint64_t, uint64_t, uint64_t) {
        wakeCalls.fetch_add(1, std::memory_order_relaxed);
        return kIOReturnSuccess;
    }
};

struct IOAddressSegment { uint64_t address=0, length=0; };
struct IOMemoryDescriptor : OSObject {};
struct IOBufferMemoryDescriptor : IOMemoryDescriptor {
    std::vector<uint8_t> bytes;
    bool heapOwned = false;
    explicit IOBufferMemoryDescriptor(size_t n = 4096): bytes(n, 0x11) {}
    static kern_return_t Create(uint64_t, uint64_t cap, uint64_t, IOBufferMemoryDescriptor** out) {
        auto* md = new IOBufferMemoryDescriptor(static_cast<size_t>(cap));
        md->heapOwned = true;
        *out = md;
        return kIOReturnSuccess;
    }
    int GetAddressRange(IOAddressSegment* seg) {
        seg->address = reinterpret_cast<uint64_t>(bytes.data());
        seg->length = bytes.size();
        return kIOReturnSuccess;
    }
    void release() override {
        int r = releases.fetch_add(1, std::memory_order_acq_rel) + 1;
        if (heapOwned && r > retains.load(std::memory_order_acquire)) {
            delete this;
        }
    }
};
struct OSAction : OSObject {};
struct SCSIUserParallelResponse {
    uint32_t version=0;
    uint64_t fTargetID=0,fControllerTaskIdentifier=0;
    uint32_t fServiceResponse=0,fCompletionStatus=0;
    uint64_t fBytesTransferred=0;
    uint8_t fSenseLength=0,fSenseBuffer[96]={};
};
struct SCSIUserParallelTask {
    uint64_t fTargetID=0,fControllerTaskIdentifier=0,fRequestedTransferCount=0;
    uint8_t fLogicalUnitBytes[8]={},fCommandDescriptorBlock[16]={};
    uint32_t fCommandSize=16;
};
struct IOService : OSObject {
    bool superStarted = false;
    bool setQueueBeforeSuperStart = false;
    kern_return_t setQueueResult = kIOReturnSuccess;
    std::string boundQueueName;
    IODispatchQueue* boundQueue = nullptr;
    virtual bool init() { return true; }
    virtual void free() {}
    kern_return_t SetDispatchQueue(const char* name, IODispatchQueue* q) {
        if (setQueueResult != kIOReturnSuccess) return setQueueResult;
        boundQueueName = name ? name : "";
        boundQueue = q;
        if (q) q->retain();
        setQueueBeforeSuperStart = !superStarted;
        return kIOReturnSuccess;
    }
    kern_return_t Start(IOService*, int) { superStarted = true; return kIOReturnSuccess; }
    kern_return_t Stop(IOService*, int) { return kIOReturnSuccess; }
};
struct IOUserClientMethodArguments {
    OSAction* completion = nullptr;
    const uint64_t* scalarInput = nullptr;
    uint32_t scalarInputCount = 0;
    OSData* structureInput = nullptr;
    IOMemoryDescriptor* structureInputDescriptor = nullptr;
    uint64_t* scalarOutput = nullptr;
    uint32_t scalarOutputCount = 0;
    OSData* structureOutput = nullptr;
    IOMemoryDescriptor* structureOutputDescriptor = nullptr;
    uint64_t structureOutputMaximumSize = 0;
};
struct IOUserClientMethodDispatch {};
struct IOUserClient : IOService {
    OSDictionary* entitlementResponse = nullptr;
    kern_return_t entitlementStatus = kIOReturnSuccess;
    std::atomic<uint64_t> asyncCompletions{0};
    std::atomic<int> lastAsyncStatus{0};
    kern_return_t CopyClientEntitlements(OSDictionary** out) {
        *out = entitlementResponse;
        return entitlementStatus;
    }
    virtual void AsyncCompletion(OSAction*, kern_return_t status, const IOUserClientAsyncArgumentsArray, uint32_t) {
        lastAsyncStatus.store(status, std::memory_order_relaxed);
        asyncCompletions.fetch_add(1, std::memory_order_acq_rel);
    }
    virtual kern_return_t CopyClientMemoryForType(uint64_t, uint64_t*, IOMemoryDescriptor**, int = 0) {
        return kIOReturnUnsupported;
    }
    virtual kern_return_t ExternalMethod(uint64_t, IOUserClientMethodArguments*, const IOUserClientMethodDispatch*, OSObject*, void*) {
        return kIOReturnUnsupported;
    }
};
'''
        stress_dext_class = r'''
static_assert(sizeof(ParkedTask) == 128, "ParkedTask must be 128 bytes");
struct xVolumeDext_IVars {
    // Group A: read-mostly config
    bool controllerStarted=true;
    bool controllerStopping=false;
    bool softwareIOEnabled=false;
    uint32_t effectiveMaxSegmentBytes=kXVolumePre27_3SafeMaxSegmentByteCount;
    uint32_t effectiveDMAAlignmentBytes=kXVolumePre27_3SafeDMAAlignmentBytes;
    bool targetPublished=false;
    uint64_t activeTargetGeneration=0;
    IODispatchQueue *publishQueue=nullptr;
    IODispatchQueue *watchdogQueue=nullptr;
    IOTimerDispatchSource *watchdogTimer=nullptr;
    IODispatchQueue *notifyQueue=nullptr;
    bool watchdogRun=true;
    IOBufferMemoryDescriptor *arenaMD=nullptr;
    uint8_t *arena=nullptr;
    uint64_t dataPlaneOwner=0;
    uint64_t nextOwnerToken=0;
    uint8_t _padReadMostly[128]={};

    // Group B: geometry & seqlock
    uint32_t geometryLock=0;
    uint64_t geometrySeq=0;
    bool lunPublished=false;
    bool everPublished=false;
    uint32_t lunBlockSize=0;
    uint64_t lunBlockCount=0;
    uint64_t desiredGeneration=0;
    uint64_t sessionEpoch=0;
    uint8_t _padGeometry[128]={};

    // Group C: slow-edge watchdog & notification state
    uint32_t watchdogTimerArmed=0;
    uint32_t notifyArmed=0;
    uint64_t watchdogTick=0;
    uint32_t watchdogProbePending=0;
    uint32_t notifyLock=0;
    IOUserClient *notifyClient=nullptr;
    OSAction *notifyAction=nullptr;
    uint64_t lastStatsTick=0;
    uint64_t lastLoggedParked=0,lastLoggedCompleted=0,lastLoggedWatchdogFail=0,lastLoggedAborted=0;
    uint64_t lastParkFullLogTick=0;
    uint64_t suppressedParkFullLogs=0;
    uint8_t _padWatchdogNotify[128]={};

    // Group D: producer-hot
    uint64_t nextTaskTag=0;
    uint64_t cParked=0,cParkFull=0,cTruncated=0;
    uint8_t _padProducer[128]={};

    // Group E: consumer-hot
    uint64_t cFetched=0,cCompleted=0;
    uint8_t _padConsumer[128]={};

    // Group F: cold counters
    uint64_t cWatchdogFail=0,cAborted=0,cZombieLate=0,cZombieExpired=0;
    uint8_t _padColdCounters[128]={};

    // Group G1: producer-hot ring tail
    uint64_t parkedTail=0;
    uint64_t cachedParkedHead=0;
    uint32_t producerInRing=0;
    uint8_t _padRingProd[128]={};

    // Group G2: consumer-hot ring head
    uint64_t parkedHead=0;
    uint32_t consumerInRing=0;
    uint8_t _padRingCons[128]={};

    // Group G3: cold ring maintenance
    uint32_t parkedLock=0;
    uint32_t ringMaintenance=0;
    uint8_t _padRingMaint[128]={};
    ParkedRingEntry parkedRing[kParkedRingCapacity]={};
    uint8_t _padRingData[128]={};

    // Group H: 256-bit occupancy mask & alloc cursor
    uint64_t busySlotMask[4]={};
    uint8_t _padBusyMask[128]={};
    uint32_t allocCursor=0;
    uint8_t _padAllocCursor[128]={};

    // Group I: 128-byte-strided task slot table
    ParkedTask tasks[kXVolumeRequestSlotCount]={};
};
struct xVolumeDext : IOService {
    xVolumeDext_IVars storage;
    xVolumeDext_IVars* ivars = &storage;
    IODispatchQueue pubQ{"xVolumePublishQueue"};
    IODispatchQueue watchdogQ{"xVolumeWatchdogQueue"};
    IOTimerDispatchSource wdTimer;
    IODispatchQueue notifyQ{"xVolumeNotifyQueue"};
    std::mutex eventMu;
    std::vector<std::string> targetEvents;
    std::atomic<uint64_t> completedCallbacks{0};
    std::atomic<uint64_t> goodCallbacks{0};
    std::atomic<uint64_t> busyCallbacks{0};
    std::atomic<uint64_t> failedCallbacks{0};
    std::function<int(uint64_t, IOBufferMemoryDescriptor**)> bufferProvider;

    xVolumeDext() {
        pubQ.retain(); // stack-owned in test fixture
        watchdogQ.retain();
        notifyQ.retain();
        ivars->publishQueue = &pubQ;
        ivars->watchdogQueue = &watchdogQ;
        ivars->watchdogTimer = &wdTimer;
        ivars->notifyQueue = &notifyQ;
    }
    ~xVolumeDext() override {
        OSSafeReleaseNULL(ivars->arenaMD);
    }
    int UserCreateTargetForID(uint64_t id, OSDictionary*) {
        std::lock_guard<std::mutex> lk(eventMu);
        targetEvents.push_back("create:" + std::to_string(id));
        return kIOReturnSuccess;
    }
    int UserDestroyTargetForID(uint64_t id) {
        std::lock_guard<std::mutex> lk(eventMu);
        targetEvents.push_back("destroy:" + std::to_string(id));
        return kIOReturnSuccess;
    }
    int UserCopyDataBuffer(uint64_t, uint64_t taskID, IOBufferMemoryDescriptor** out) {
        return bufferProvider ? bufferProvider(taskID, out) : kIOReturnUnsupported;
    }
    int UserGetDataBuffer(uint64_t, uint64_t taskID, IOBufferMemoryDescriptor** out) {
        return bufferProvider ? bufferProvider(taskID, out) : kIOReturnUnsupported;
    }
    void ParallelTaskCompletion(OSAction*, SCSIUserParallelResponse r) {
        completedCallbacks.fetch_add(1, std::memory_order_acq_rel);
        if (r.fCompletionStatus == kSCSITaskStatus_GOOD) {
            goodCallbacks.fetch_add(1, std::memory_order_acq_rel);
        } else if (r.fCompletionStatus == kSCSITaskStatus_TASK_SET_FULL) {
            busyCallbacks.fetch_add(1, std::memory_order_acq_rel);
        } else {
            failedCallbacks.fetch_add(1, std::memory_order_acq_rel);
        }
    }
    IOBufferMemoryDescriptor* CopyPayloadArena();
    bool SupportsSafeDataBuffers();
    void SyncVirtualTargetState();
    uint64_t BeginDaemonSessionEpoch();
    bool SetLUNGeometryForEpoch(uint64_t, uint32_t, uint64_t);
    void SetLUNGeometry(uint32_t, uint64_t);
    void UnpublishLUNForEpoch(uint64_t);
    void RetractGeometryForEpoch(uint64_t, bool);
    uint64_t AllocateDataPlaneOwnerToken();
    bool ClaimDataPlaneOwner(uint64_t);
    void ReleaseDataPlaneOwner(uint64_t);
    void ScheduleDaemonDisconnectWorkForOwner(bool, uint64_t);
    void ScheduleDaemonDisconnectWork(bool);
    void DisconnectDaemonSession(bool);
    void CopyStats(uint64_t*, uint32_t);
    void ArmWatchdogIfNeeded();
    void RunWatchdogTick();
    bool HasPendingTasks();
    bool ArmTaskNotification(IOUserClient*, OSAction*);
    void DisarmTaskNotification(IOUserClient*);
    void SignalTaskAvailableIfArmed();
    uint32_t FetchPendingTaskBatch(void*, uint32_t);
    void AbortFetchedTaskBatch(const void*, uint32_t);
    bool FetchPendingTask(uint64_t*, uint32_t*, uint32_t*, uint32_t*, uint32_t*, uint32_t*, uint64_t*, uint64_t*, uint32_t*);
    bool FailParkedSlotWithGen(uint32_t, uint64_t);
    void FailParkedSlot(uint32_t);
    void AbortParkedTasksUpToGeneration(uint64_t, bool, const char*);
    void AbortAllParkedTasks(const char*);
    uint32_t AbortParkedTasksFor(uint64_t, uint64_t);
    void CompleteTaskWithSlotHint(uint64_t, uint32_t, uint32_t, uint32_t, uint32_t);
    void CompleteTaskFromDaemonEx(uint64_t, uint32_t, uint32_t, uint32_t);
    void CompleteTaskBatchFromDaemon(const void*, uint32_t);
    int UserProcessParallelTask_Impl(SCSIUserParallelTask, uint32_t*, OSAction*);
    int UserProcessParallelTask(SCSIUserParallelTask t, uint32_t* r, OSAction* c) {
        return UserProcessParallelTask_Impl(t, r, c);
    }
    int UserAbortTaskRequest_Impl(uint64_t, uint64_t, uint64_t, uint32_t*);
    int UserAbortTaskSetRequest_Impl(uint64_t, uint64_t, uint32_t*);
    int UserClearACARequest_Impl(uint64_t, uint64_t, uint32_t*);
    int UserClearTaskSetRequest_Impl(uint64_t, uint64_t, uint32_t*);
    int UserLogicalUnitResetRequest_Impl(uint64_t, uint64_t, uint32_t*);
    int UserTargetResetRequest_Impl(uint64_t, uint32_t*);
    bool ParkTaskForDaemon(SCSIUserParallelTask, OSAction*, uint32_t, uint32_t, IOBufferMemoryDescriptor*, uint8_t*, uint64_t);
};
struct xVolumeUserClient_IVars;
struct xVolumeUserClient : IOUserClient {
    using super = IOUserClient;
    xVolumeUserClient_IVars* ivars = nullptr;
    bool init() override;
    void free() override;
    kern_return_t Start_Impl(IOService* provider);
    kern_return_t Stop_Impl(IOService* provider);
    kern_return_t CopyClientMemoryForType_Impl(uint64_t type, uint64_t* options, IOMemoryDescriptor** memory);
    kern_return_t ExternalMethod(uint64_t selector, IOUserClientMethodArguments* arguments,
                                 const IOUserClientMethodDispatch* dispatch, OSObject* target, void* reference) override;
};
'''
        pieces = [stress_prelude]
        pieces.append("static bool SafeTaskDataBuffersAvailable()\n" +
                      body(dext_source, "static bool SafeTaskDataBuffersAvailable").replace(
                          "__builtin_available(driverkit 27.3, *)", "true"))
        for marker, prefix in [
            ("struct ParkedTask", "struct ParkedTask\n"),
            ("struct ParkedRingEntry", "struct ParkedRingEntry\n"),
            ("static inline uint64_t SlotLoad", "static inline uint64_t SlotLoad(ParkedTask* t)\n"),
            ("static inline uint32_t SlotWordState", "static inline uint32_t SlotWordState(uint64_t word)\n"),
            ("static inline uint64_t SlotWordGen", "static inline uint64_t SlotWordGen(uint64_t word)\n"),
            ("static inline uint64_t MakeSlotWord", "static inline uint64_t MakeSlotWord(uint64_t gen,uint32_t state)\n"),
            ("static inline uint32_t SlotState", "static inline uint32_t SlotState(ParkedTask* t)\n"),
            ("static inline bool SlotClaimFreeForParking", "static inline bool SlotClaimFreeForParking(ParkedTask* t,uint64_t* outGen)\n"),
            ("static inline bool SlotCASGen", "static inline bool SlotCASGen(ParkedTask* t,uint64_t gen,uint32_t from,uint32_t to)\n"),
            ("static inline void SlotStoreGen", "static inline void SlotStoreGen(ParkedTask* t,uint64_t gen,uint32_t to)\n"),
            ("static inline void AcquireGeometryLock", "static inline void AcquireGeometryLock(uint32_t* lock)\n"),
            ("static inline void ReleaseGeometryLock", "static inline void ReleaseGeometryLock(uint32_t* lock)\n"),
            ("static inline void CountUp", "static inline void CountUp(uint64_t* counter)\n"),
            ("static inline void PutBE32", "static inline void PutBE32(uint8_t* p,uint32_t v)\n"),
            ("static inline void PutBE64", "static inline void PutBE64(uint8_t* p,uint64_t v)\n"),
            ("static inline uint32_t GetBE32", "static inline uint32_t GetBE32(const uint8_t* p)\n"),
            ("static inline uint64_t GetBE64", "static inline uint64_t GetBE64(const uint8_t* p)\n"),
            ("MakeSense(uint8_t * sense", "static uint8_t MakeSense(uint8_t* sense,uint8_t key,uint8_t asc,uint8_t ascq)\n"),
        ]:
            pieces.append(prefix + body(dext_source, marker) + (";" if marker in ("struct ParkedTask", "struct ParkedRingEntry") else ""))
        pieces.append(stress_dext_class)
        for marker, prefix in [
            ("static inline void BeginGeometryWrite", "static inline void BeginGeometryWrite(xVolumeDext_IVars* ivars)\n"),
            ("static inline void EndGeometryWrite", "static inline void EndGeometryWrite(xVolumeDext_IVars* ivars)\n"),
            ("static inline void ReadGeometrySnapshotEx", "static inline void ReadGeometrySnapshotEx(xVolumeDext_IVars* ivars,uint32_t* outBlockSize,uint64_t* outBlockCount,bool* outPresent,uint64_t* outTargetGen,uint64_t* outSeq)\n"),
            ("static inline void ReadGeometrySnapshot(", "static inline void ReadGeometrySnapshot(xVolumeDext_IVars* ivars,uint32_t* outBlockSize,uint64_t* outBlockCount,bool* outPresent)\n"),
            ("static inline void EnterRingMaintenance", "static inline void EnterRingMaintenance(xVolumeDext_IVars* ivars)\n"),
            ("static inline void LeaveRingMaintenance", "static inline void LeaveRingMaintenance(xVolumeDext_IVars* ivars)\n"),
            ("static inline void ClearBusySlotBit", "static inline void ClearBusySlotBit(xVolumeDext_IVars* ivars,uint32_t index)\n"),
            ("static inline void ReleaseSlotToFree", "static inline void ReleaseSlotToFree(xVolumeDext_IVars* ivars,uint32_t index,uint64_t gen)\n"),
            ("static inline bool TryReclaimSlotToFree", "static inline bool TryReclaimSlotToFree(xVolumeDext_IVars* ivars,uint32_t index,uint64_t gen,uint32_t fromState)\n"),
            ("static inline bool TryClaimFreeSlot", "static inline bool TryClaimFreeSlot(xVolumeDext_IVars* ivars,uint32_t start,uint32_t* outIndex,uint64_t* outGen)\n"),
            ("static inline void PullBackAllocCursor", "static inline void PullBackAllocCursor(xVolumeDext_IVars* ivars,uint32_t freedSlot)\n"),
            ("static inline bool ShouldLogParkFull", "static inline bool ShouldLogParkFull(xVolumeDext_IVars* ivars,uint64_t* outSuppressed)\n"),
        ]:
            pieces.append(prefix + body(dext_source, marker))
        for marker, prefix in [
            ("xVolumeDext::CopyPayloadArena", "IOBufferMemoryDescriptor* xVolumeDext::CopyPayloadArena()\n"),
            ("xVolumeDext::SupportsSafeDataBuffers", "bool xVolumeDext::SupportsSafeDataBuffers()\n"),
            ("xVolumeDext::SyncVirtualTargetState", "void xVolumeDext::SyncVirtualTargetState()\n"),
            ("xVolumeDext::BeginDaemonSessionEpoch", "uint64_t xVolumeDext::BeginDaemonSessionEpoch()\n"),
            ("xVolumeDext::SetLUNGeometryForEpoch", "bool xVolumeDext::SetLUNGeometryForEpoch(uint64_t epoch,uint32_t blockSize,uint64_t blockCount)\n"),
            ("xVolumeDext::SetLUNGeometry(", "void xVolumeDext::SetLUNGeometry(uint32_t blockSize,uint64_t blockCount)\n"),
            ("xVolumeDext::UnpublishLUNForEpoch", "void xVolumeDext::UnpublishLUNForEpoch(uint64_t epoch)\n"),
            ("xVolumeDext::RetractGeometryForEpoch", "void xVolumeDext::RetractGeometryForEpoch(uint64_t epoch,bool unpublishLUN)\n"),
            ("xVolumeDext::AllocateDataPlaneOwnerToken", "uint64_t xVolumeDext::AllocateDataPlaneOwnerToken()\n"),
            ("xVolumeDext::ClaimDataPlaneOwner", "bool xVolumeDext::ClaimDataPlaneOwner(uint64_t ownerToken)\n"),
            ("xVolumeDext::ReleaseDataPlaneOwner", "void xVolumeDext::ReleaseDataPlaneOwner(uint64_t ownerToken)\n"),
            ("xVolumeDext::ScheduleDaemonDisconnectWorkForOwner", "void xVolumeDext::ScheduleDaemonDisconnectWorkForOwner(bool unpublishLUN,uint64_t ownerToken)\n"),
            ("xVolumeDext::ScheduleDaemonDisconnectWork(", "void xVolumeDext::ScheduleDaemonDisconnectWork(bool unpublishLUN)\n"),
            ("xVolumeDext::DisconnectDaemonSession", "void xVolumeDext::DisconnectDaemonSession(bool unpublishLUN)\n"),
            ("xVolumeDext::CopyStats", "void xVolumeDext::CopyStats(uint64_t* out,uint32_t count)\n"),
            ("xVolumeDext::ArmWatchdogIfNeeded", "void xVolumeDext::ArmWatchdogIfNeeded()\n"),
            ("xVolumeDext::RunWatchdogTick", "void xVolumeDext::RunWatchdogTick()\n"),
            ("xVolumeDext::HasPendingTasks", "bool xVolumeDext::HasPendingTasks()\n"),
            ("xVolumeDext::ArmTaskNotification", "bool xVolumeDext::ArmTaskNotification(IOUserClient* client,OSAction* action)\n"),
            ("xVolumeDext::DisarmTaskNotification", "void xVolumeDext::DisarmTaskNotification(IOUserClient* client)\n"),
            ("xVolumeDext::SignalTaskAvailableIfArmed", "void xVolumeDext::SignalTaskAvailableIfArmed()\n"),
            ("xVolumeDext::FetchPendingTaskBatch", "uint32_t xVolumeDext::FetchPendingTaskBatch(void* outItems,uint32_t maxItems)\n"),
            ("xVolumeDext::AbortFetchedTaskBatch", "void xVolumeDext::AbortFetchedTaskBatch(const void* rawItems,uint32_t count)\n"),
            ("xVolumeDext::FetchPendingTask(", "bool xVolumeDext::FetchPendingTask(uint64_t* taskTag,uint32_t* slotIndex,uint32_t* targetID,uint32_t* lun,uint32_t* direction,uint32_t* transferLength,uint64_t* cdbLow,uint64_t* cdbHigh,uint32_t* cdbLength)\n"),
            ("xVolumeDext::FailParkedSlotWithGen", "bool xVolumeDext::FailParkedSlotWithGen(uint32_t index,uint64_t expectedGen)\n"),
            ("xVolumeDext::FailParkedSlot(", "void xVolumeDext::FailParkedSlot(uint32_t index)\n"),
            ("xVolumeDext::AbortParkedTasksUpToGeneration", "void xVolumeDext::AbortParkedTasksUpToGeneration(uint64_t maxTargetGen,bool reclaimZombies,const char* reason)\n"),
            ("xVolumeDext::AbortAllParkedTasks", "void xVolumeDext::AbortAllParkedTasks(const char* reason)\n"),
            ("struct ClaimedAbortBatch", "struct ClaimedAbortBatch\n"),
            ("FinishClaimedAbortBatch(", "static void FinishClaimedAbortBatch(xVolumeDext* ctrl, xVolumeDext_IVars* ivars, const ClaimedAbortBatch& batch)\n"),
            ("ClaimAndScheduleParkedAbort(", "static uint32_t ClaimAndScheduleParkedAbort(xVolumeDext* ctrl, xVolumeDext_IVars* ivars, uint64_t targetID, uint64_t lun, uint64_t controllerTaskID)\n"),
            ("xVolumeDext::AbortParkedTasksFor", "uint32_t xVolumeDext::AbortParkedTasksFor(uint64_t targetID, uint64_t lun)\n"),
            ("CompleteTaskInternal(", "static void CompleteTaskInternal(xVolumeDext* ctrl,xVolumeDext_IVars* ivars,uint8_t* arenaBase,uint64_t taskTag,uint32_t slotHint,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength,uint32_t* outFreedSlot,bool* outDidComplete,uint64_t* deferredClearMask=nullptr)\n"),
            ("xVolumeDext::CompleteTaskWithSlotHint", "void xVolumeDext::CompleteTaskWithSlotHint(uint64_t taskTag,uint32_t slotHint,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength)\n"),
            ("xVolumeDext::CompleteTaskFromDaemonEx", "void xVolumeDext::CompleteTaskFromDaemonEx(uint64_t taskTag,uint32_t scsiStatus,uint32_t dataLength,uint32_t senseLength)\n"),
            ("xVolumeDext::CompleteTaskBatchFromDaemon", "void xVolumeDext::CompleteTaskBatchFromDaemon(const void* items,uint32_t count)\n"),
            ("ParkTaskForDaemonImpl(", "static bool ParkTaskForDaemonImpl(xVolumeDext* ctrl,xVolumeDext_IVars* ivars,const SCSIUserParallelTask& parallelRequest,OSAction* completion,uint32_t direction,uint32_t transferLength,IOBufferMemoryDescriptor* dataMD,uint8_t* dataPtr,uint64_t dataLen,uint8_t* preloadedArena=nullptr,uint64_t snapTargetGen=0ull,uint64_t snapGeomSeq=~0ull)\n"),
            ("IMPL(xVolumeDext, UserProcessParallelTask)", "int IMPL(xVolumeDext, UserProcessParallelTask)\n"),
            ("IMPL(xVolumeDext, UserAbortTaskRequest)", "int IMPL(xVolumeDext, UserAbortTaskRequest)\n"),
            ("IMPL(xVolumeDext, UserAbortTaskSetRequest)", "int IMPL(xVolumeDext, UserAbortTaskSetRequest)\n"),
            ("IMPL(xVolumeDext, UserClearACARequest)", "int IMPL(xVolumeDext, UserClearACARequest)\n"),
            ("IMPL(xVolumeDext, UserClearTaskSetRequest)", "int IMPL(xVolumeDext, UserClearTaskSetRequest)\n"),
            ("IMPL(xVolumeDext, UserLogicalUnitResetRequest)", "int IMPL(xVolumeDext, UserLogicalUnitResetRequest)\n"),
            ("IMPL(xVolumeDext, UserTargetResetRequest)", "int IMPL(xVolumeDext, UserTargetResetRequest)\n"),
            ("xVolumeDext::ParkTaskForDaemon", "bool xVolumeDext::ParkTaskForDaemon(SCSIUserParallelTask parallelRequest,OSAction* completion,uint32_t direction,uint32_t transferLength,IOBufferMemoryDescriptor* dataMD,uint8_t* dataPtr,uint64_t dataLen)\n"),
        ]:
            suffix = ";" if marker == "struct ClaimedAbortBatch" else ""
            pieces.append(prefix + body(dext_source, marker).replace("__builtin_available(driverkit 27.3, *)", "true") + suffix)
        pieces.append(uc_body)
        pieces.append(main_body)
        return "\n".join(pieces)

    def test_real_cpp_userclient_queue_and_multithreaded_stress(self):
        stress_main = r'''
int main() {
    std::atomic<int> assertions{0};
    #define check(expr) do { \
        assertions.fetch_add(1, std::memory_order_relaxed); \
        if (!(expr)) { \
            std::fprintf(stderr, "CHECK FAILED (%s:%d): %s\n", __FILE__, __LINE__, #expr); \
            std::abort(); \
        } \
    } while (0)

    #if XVOLUME_TEAM_PINNED_USERCLIENT
    OSString teamStr(kXVolumeUserClientTeamID);
    OSString clientStr(kXVolumeUserClientAppID);
    OSDictionary validEnts;
    validEnts.values["com.apple.developer.team-identifier"] = &teamStr;
    validEnts.values["com.apple.application-identifier"] = &clientStr;
    #else
    OSString exactBundle(kXVolumeDextBundleID);
    OSArray allowedList{&exactBundle};
    OSDictionary validEnts(kXVolumeUserClientAccessEntitlementKey, &allowedList);
    #endif

    // 1. Queue-binding failure paths must fail closed BEFORE super::Start.
    {
        xVolumeDext ctrl;
        IODispatchQueue::failCreate = true;
        xVolumeUserClient ucFailCreate;
        check(ucFailCreate.init());
        ucFailCreate.entitlementResponse = &validEnts;
        check(ucFailCreate.Start_Impl(&ctrl) == kIOReturnNoMemory);
        check(!ucFailCreate.superStarted);
        ucFailCreate.free();
        IODispatchQueue::failCreate = false;

        xVolumeUserClient ucFailBind;
        check(ucFailBind.init());
        ucFailBind.entitlementResponse = &validEnts;
        ucFailBind.setQueueResult = kIOReturnBadArgument;
        check(ucFailBind.Start_Impl(&ctrl) == kIOReturnBadArgument);
        check(!ucFailBind.superStarted);
        ucFailBind.free();
        check(ctrl.retains.load() == ctrl.releases.load());
    }

    // 2. End-to-end xVolumeUserClient queue binding + multi-threaded 50,000-task Default-queue vs
    //    externalMethodQueue stress test (READ16 + WRITE16 + SYNCHRONIZE CACHE 10 + GetStats)
    //    + observer disconnect + async DisconnectDaemonSession on Stop!
    {
        xVolumeDext ctrl;
        xVolumeUserClient daemon;
        check(daemon.init());
        daemon.entitlementResponse = &validEnts;
        check(daemon.Start_Impl(&ctrl) == kIOReturnSuccess);
        check(daemon.superStarted && daemon.setQueueBeforeSuperStart);
        check(daemon.boundQueueName == kIOUserClientQueueNameExternalMethod);
        check(daemon.boundQueue != nullptr && daemon.boundQueue->name == "io.wangan.xvolume.userclient");
        check(ctrl.retains.load() == 1 && ctrl.releases.load() == 0);

        IOMemoryDescriptor* mappedArena = nullptr;
        uint64_t mapOpts = 0;
        check(daemon.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &mapOpts, &mappedArena) == kIOReturnSuccess);
        check(mappedArena != nullptr && ctrl.ivars->arena != nullptr);

        uint64_t pubScalars[2] = {4096, 65536};
        IOUserClientMethodArguments pubArgs{};
        pubArgs.scalarInput = pubScalars;
        pubArgs.scalarInputCount = 2;
        check(daemon.ExternalMethod(kXVolumeUserClientPublishLUN, &pubArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
        check(ctrl.ivars->lunPublished && ctrl.ivars->targetPublished);

        // Pre-allocated emptyBatchData reuse (P1-1) + exact-size OSData::withBytes
        // + stale-ring 0-count race returning emptyBatchData with zero heap alloc.
        {
            IOUserClientMethodArguments e1{}, e2{};
            e1.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            e2.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            check(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &e1, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            check(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &e2, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            check(e1.structureOutput != nullptr && e1.structureOutput == e2.structureOutput);
            check(e1.structureOutput->getLength() == offsetof(XVolumeFetchBatchOutput, items));
            OSData* emptyPtr = e1.structureOutput;
            e1.structureOutput->release();
            e2.structureOutput->release();

            // Single-task batch returns exact 56-byte OSData (not 1,544 B).
            OSAction szAct;
            SCSIUserParallelTask szReq{};
            szReq.fTargetID = kVirtualTargetID;
            szReq.fControllerTaskIdentifier = 9001;
            szReq.fCommandSize = 10;
            szReq.fCommandDescriptorBlock[0] = 0x35;
            uint32_t szResp = 0;
            check(ctrl.UserProcessParallelTask(szReq, &szResp, &szAct) == kIOReturnSuccess);
            IOUserClientMethodArguments fb1{};
            fb1.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            check(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fb1, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            check(fb1.structureOutput != nullptr);
            check(fb1.structureOutput->getLength() == offsetof(XVolumeFetchBatchOutput, items) + sizeof(XVolumeFetchBatchItem));
            const auto* out1 = static_cast<const XVolumeFetchBatchOutput*>(fb1.structureOutput->getBytesNoCopy());
            check(out1 != nullptr && out1->count == 1);
            XVolumeCompleteBatchInput c1{};
            c1.count = 1;
            c1.items[0] = {out1->items[0].taskTag, out1->items[0].slotIndex, 0, 0, 0};
            fb1.structureOutput->release();
            OSData* c1Data = OSData::withBytes(&c1, offsetof(XVolumeCompleteBatchInput, items) + sizeof(XVolumeCompleteBatchItem));
            IOUserClientMethodArguments c1Args{};
            c1Args.structureInput = c1Data;
            check(daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &c1Args, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            c1Data->release();
            // Reset counters/callbacks from the exact-size probe before the 50k stress test.
            ctrl.goodCallbacks.store(0, std::memory_order_relaxed);
            ctrl.ivars->cParked = 0;
            ctrl.ivars->cFetched = 0;
            ctrl.ivars->cCompleted = 0;

            // Stale-ring race: task parked then failed before FetchTaskBatch -> returns emptyBatchData!
            OSAction staleAct;
            szReq.fControllerTaskIdentifier = 9002;
            check(ctrl.UserProcessParallelTask(szReq, &szResp, &staleAct) == kIOReturnSuccess);
            uint32_t staleSlot = (ctrl.ivars->allocCursor + kXVolumeRequestSlotCount - 1u) & (kXVolumeRequestSlotCount - 1u);
            ctrl.FailParkedSlot(staleSlot);
            check(ctrl.HasPendingTasks()); // stale ring entry still present
            IOUserClientMethodArguments fbStale{};
            fbStale.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            check(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fbStale, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            check(fbStale.structureOutput == emptyPtr);
            fbStale.structureOutput->release();
            check(!ctrl.HasPendingTasks());
            ctrl.failedCallbacks.store(0, std::memory_order_relaxed);
            ctrl.ivars->cParked = 0;
            for (int w = 0; w < 4; ++w) check(ctrl.ivars->busySlotMask[w] == 0ull);
        }

        constexpr uint64_t kTotalTasks = 50000;
        std::array<OSAction, 256> taskActions;
        ctrl.bufferProvider = [&](uint64_t taskID, IOBufferMemoryDescriptor** out) -> int {
            IOBufferMemoryDescriptor* md = nullptr;
            kern_return_t kr = IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut, 4096, 8, &md);
            if (kr == kIOReturnSuccess && md != nullptr) {
                std::memset(md->bytes.data(), static_cast<int>((taskID & 0x7F) ^ 0x55), 4096);
            }
            *out = md;
            return kr;
        };

        std::atomic<bool> producerDone{false};
        std::atomic<uint64_t> syncCacheCount{0};

        // Thread 1 (simulating xVolumeDext Default queue): submits 50,000 mixed READ/WRITE/SYNC_CACHE tasks.
        std::thread producer([&]() {
            uint64_t nextControllerID = 1;
            for (uint64_t seq = 0; seq < kTotalTasks; ++seq) {
                while (true) {
                    const uint64_t cid = nextControllerID++;
                    SCSIUserParallelTask req{};
                    req.fTargetID = kVirtualTargetID;
                    req.fControllerTaskIdentifier = cid;
                    req.fCommandSize = 16;
                    if ((seq % 64) == 63) {
                        // Interleave SYNCHRONIZE CACHE(10) barriers every 64 tasks (matching APFS Golden storm!)
                        req.fCommandDescriptorBlock[0] = 0x35;
                        req.fCommandSize = 10;
                        req.fRequestedTransferCount = 0;
                    } else if ((seq & 3) == 0) {
                        // WRITE(16)
                        req.fCommandDescriptorBlock[0] = 0x8A;
                        PutBE64(&req.fCommandDescriptorBlock[2], seq & 4095);
                        PutBE32(&req.fCommandDescriptorBlock[10], 1);
                        req.fRequestedTransferCount = 4096;
                    } else {
                        // READ(16)
                        req.fCommandDescriptorBlock[0] = 0x88;
                        PutBE64(&req.fCommandDescriptorBlock[2], seq & 4095);
                        PutBE32(&req.fCommandDescriptorBlock[10], 1);
                        req.fRequestedTransferCount = 4096;
                    }
                    uint32_t svcResp = 0;
                    uint64_t parkedBefore = __atomic_load_n(&ctrl.ivars->cParked, __ATOMIC_ACQUIRE);
                    check(ctrl.UserProcessParallelTask(req, &svcResp, &taskActions[cid & 255]) == kIOReturnSuccess);
                    check(svcResp == kSCSIServiceResponse_Request_In_Process);
                    uint64_t parkedAfter = __atomic_load_n(&ctrl.ivars->cParked, __ATOMIC_ACQUIRE);
                    if (parkedAfter > parkedBefore) {
                        if (req.fCommandDescriptorBlock[0] == 0x35) {
                            syncCacheCount.fetch_add(1, std::memory_order_relaxed);
                        }
                        break;
                    }
                    // Slot ring full (TASK_SET_FULL): yield so externalMethodQueue drains a batch.
                    std::this_thread::yield();
                }
            }
            producerDone.store(true, std::memory_order_release);
        });

        // Thread 2 (simulating xVolumeUserClient externalMethodQueue): runs FetchTaskBatch + CompleteTaskBatch.
        std::thread consumer([&]() {
            uint64_t totalServiced = 0;
            while (totalServiced < kTotalTasks) {
                IOUserClientMethodArguments fArgs{};
                fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                check(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                assert(fArgs.structureOutput != nullptr);
                const auto* out = static_cast<const XVolumeFetchBatchOutput*>(fArgs.structureOutput->getBytesNoCopy());
                const uint32_t n = out ? out->count : 0;
                if (n == 0) {
                    fArgs.structureOutput->release();
                    if (producerDone.load(std::memory_order_acquire) && !ctrl.HasPendingTasks()) {
                        std::this_thread::yield();
                    } else {
                        std::this_thread::yield();
                    }
                    continue;
                }
                XVolumeCompleteBatchInput cIn{};
                cIn.count = n;
                for (uint32_t i = 0; i < n; ++i) {
                    const auto& item = out->items[i];
                    uint8_t* slotPtr = ctrl.ivars->arena + (static_cast<size_t>(item.slotIndex) * kXVolumeSlotPayloadBytes);
                    if (item.direction == kXVolumeDirectionRead && item.transferLength == 4096) {
                        std::memset(slotPtr, 0xCC, 4096);
                    }
                    cIn.items[i].taskTag = item.taskTag;
                    cIn.items[i].slotIndex = item.slotIndex;
                    cIn.items[i].scsiStatus = 0;
                    cIn.items[i].dataLength = item.transferLength;
                    cIn.items[i].senseLength = 0;
                }
                fArgs.structureOutput->release();

                OSData* inData = OSData::withBytes(&cIn, offsetof(XVolumeCompleteBatchInput, items) + n * sizeof(XVolumeCompleteBatchItem));
                IOUserClientMethodArguments cArgs{};
                cArgs.structureInput = inData;
                check(daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &cArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                inData->release();
                totalServiced += n;
            }
        });

        // Thread 3 (simulating concurrent xvolctl dext stats observer): opens, reads GetStats,
        // verifies single-owner exclusivity rejects a second data-plane client even in production
        // (XVOLUME_TEAM_PINNED_USERCLIENT=0), then closes without affecting live daemon.
        std::thread statsObserver([&]() {
            xVolumeUserClient obs;
            assert(obs.init());
            obs.entitlementResponse = &validEnts;
            assert(obs.Start_Impl(&ctrl) == kIOReturnSuccess);
            // Single-owner exclusivity (C-DK-2): second client MUST NOT map arena or PublishLUN!
            IOMemoryDescriptor* rejectedArena = nullptr;
            uint64_t rOpts = 0;
            assert(obs.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &rOpts, &rejectedArena) == kIOReturnNotPermitted);
            assert(rejectedArena == nullptr);
            uint64_t badPub[2] = {4096, 1024};
            IOUserClientMethodArguments badPubArgs{};
            badPubArgs.scalarInput = badPub;
            badPubArgs.scalarInputCount = 2;
            assert(obs.ExternalMethod(kXVolumeUserClientPublishLUN, &badPubArgs, nullptr, nullptr, nullptr) == kIOReturnNotPermitted);
            for (int k = 0; k < 200; ++k) {
                uint64_t stats[kXVolumeStatsScalarCount] = {};
                IOUserClientMethodArguments sArgs{};
                sArgs.scalarOutput = stats;
                sArgs.scalarOutputCount = kXVolumeStatsScalarCount;
                assert(obs.ExternalMethod(kXVolumeUserClientGetStats, &sArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                std::this_thread::yield();
            }
            // Observer Stop MUST NOT unpublish or abort the live daemon's tasks!
            assert(obs.Stop_Impl(&ctrl) == kIOReturnSuccess);
            if (obs.boundQueue) obs.boundQueue->release();
            obs.free();
        });

        producer.join();
        consumer.join();
        statsObserver.join();

        check(syncCacheCount.load() > 700);
        check(__atomic_load_n(&ctrl.ivars->cParked, __ATOMIC_ACQUIRE) == kTotalTasks);
        check(__atomic_load_n(&ctrl.ivars->cFetched, __ATOMIC_ACQUIRE) == kTotalTasks);
        check(__atomic_load_n(&ctrl.ivars->cCompleted, __ATOMIC_ACQUIRE) == kTotalTasks);
        check(__atomic_load_n(&ctrl.ivars->cTruncated, __ATOMIC_ACQUIRE) == 0);
        check(ctrl.goodCallbacks.load() == kTotalTasks);
        check(ctrl.failedCallbacks.load() == 0);
        check(ctrl.ivars->lunPublished && ctrl.ivars->targetPublished);
        for (int w = 0; w < 4; ++w) check(ctrl.ivars->busySlotMask[w] == 0ull);

        // Now park 2 tasks (1 parked, 1 fetched) and verify daemon.Stop_Impl(&ctrl)
        // defers ParallelTaskCompletion onto publishQueue instead of running on Default queue!
        SCSIUserParallelTask tailReq{};
        tailReq.fTargetID = kVirtualTargetID;
        tailReq.fControllerTaskIdentifier = 1;
        tailReq.fCommandSize = 10;
        tailReq.fCommandDescriptorBlock[0] = 0x35;
        uint32_t tailResp = 0;
        check(ctrl.UserProcessParallelTask(tailReq, &tailResp, &taskActions[0]) == kIOReturnSuccess);
        tailReq.fControllerTaskIdentifier = 2;
        check(ctrl.UserProcessParallelTask(tailReq, &tailResp, &taskActions[1]) == kIOReturnSuccess);
        XVolumeFetchBatchItem oneItem{};
        check(ctrl.FetchPendingTaskBatch(&oneItem, 1) == 1);

        const uint64_t failedBeforeStop = ctrl.failedCallbacks.load();
        ctrl.pubQ.autoDrain = false;
        check(daemon.Stop_Impl(&ctrl) == kIOReturnSuccess);
        // Geometry cleared immediately; zero synchronous ParallelTaskCompletion on Default queue!
        check(!ctrl.ivars->lunPublished && ctrl.ivars->lunBlockSize == 0 && ctrl.ivars->lunBlockCount == 0);
        check(ctrl.failedCallbacks.load() == failedBeforeStop);

        // While C1's disconnect AbortAllParkedTasks is STILL pending on publishQueue,
        // a newly connecting daemon client C2 MUST NOT be allowed to claim data-plane
        // ownership (otherwise C1's lagging AbortAllParkedTasks would abort C2's tasks!).
        xVolumeUserClient c2;
        check(c2.init());
        c2.entitlementResponse = &validEnts;
        check(c2.Start_Impl(&ctrl) == kIOReturnSuccess);
        IOMemoryDescriptor* c2Arena = nullptr;
        uint64_t c2Opts = 0;
        check(c2.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &c2Opts, &c2Arena) == kIOReturnNotPermitted);
        check(c2Arena == nullptr);

        ctrl.pubQ.autoDrain = true;
        ctrl.pubQ.drain();
        check(ctrl.failedCallbacks.load() == failedBeforeStop + 2);
        check(!ctrl.ivars->targetPublished);

        // Once C1's publishQueue disconnect drain finishes, C2 CAN cleanly claim ownership!
        check(c2.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &c2Opts, &c2Arena) == kIOReturnSuccess);
        check(c2Arena != nullptr);
        c2Arena->release();
        check(c2.Stop_Impl(&ctrl) == kIOReturnSuccess);
        if (c2.boundQueue) c2.boundQueue->release();
        c2.free();

        mappedArena->release();
        if (daemon.boundQueue) daemon.boundQueue->release();
        daemon.free();
        check(ctrl.retains.load() == ctrl.releases.load());
    }

    // 3. TMF correctness & Default-queue IOWorkLoop deadlock safety:
    //    - UserClearACARequest returns kSCSIServiceResponse_FUNCTION_COMPLETE (4), never 0 (Request_In_Process).
    //    - UserAbortTaskRequest(theT, theL, theQ) aborts ONLY controllerTaskID == theQ, defers
    //      ParallelTaskCompletion onto publishQueue, and leaves sibling/post-TMF tasks untouched.
    //    - UserLogicalUnitResetRequest / UserAbortTaskSetRequest / UserTargetResetRequest claim pre-TMF
    //      slots synchronously without touching post-TMF tasks, and complete on publishQueue.
    {
        xVolumeDext ctrl;
        IOBufferMemoryDescriptor* tmfArena = ctrl.CopyPayloadArena();
        check(tmfArena != nullptr && ctrl.ivars->arena != nullptr);
        ctrl.SetLUNGeometry(4096, 65536);
        check(ctrl.ivars->lunPublished && ctrl.ivars->targetPublished);

        uint32_t acaResp = 0xFFFFFFFFu;
        check(ctrl.UserClearACARequest_Impl(0, 0, &acaResp) == kIOReturnSuccess);
        check(acaResp == kSCSIServiceResponse_FUNCTION_COMPLETE);
        check(acaResp != kSCSIServiceResponse_Request_In_Process);

        std::array<OSAction, 8> tmfActions;
        SCSIUserParallelTask r1{}, r2{}, r3{};
        r1.fTargetID = 0; r1.fControllerTaskIdentifier = 701; r1.fCommandSize = 10; r1.fCommandDescriptorBlock[0] = 0x35;
        r2.fTargetID = 0; r2.fControllerTaskIdentifier = 702; r2.fCommandSize = 10; r2.fCommandDescriptorBlock[0] = 0x35;
        r3.fTargetID = 0; r3.fControllerTaskIdentifier = 703; r3.fCommandSize = 10; r3.fCommandDescriptorBlock[0] = 0x35;
        uint32_t sResp = 0xFF;
        check(ctrl.UserProcessParallelTask(r1, &sResp, &tmfActions[0]) == kIOReturnSuccess);
        check(ctrl.UserProcessParallelTask(r2, &sResp, &tmfActions[1]) == kIOReturnSuccess);

        ctrl.pubQ.autoDrain = false;
        const uint64_t failedBefore = ctrl.failedCallbacks.load();
        uint32_t abortResp = 0;
        check(ctrl.UserAbortTaskRequest_Impl(0, 0, 701, &abortResp) == kIOReturnSuccess);
        check(abortResp == kSCSIServiceResponse_FUNCTION_COMPLETE);
        // Zero synchronous ParallelTaskCompletion on Default queue!
        check(ctrl.failedCallbacks.load() == failedBefore);

        // Submit post-TMF task r3 BEFORE publishQueue drains: r3 and sibling r2 must survive!
        check(ctrl.UserProcessParallelTask(r3, &sResp, &tmfActions[2]) == kIOReturnSuccess);
        XVolumeFetchBatchOutput fetched{};
        fetched.count = ctrl.FetchPendingTaskBatch(fetched.items, kXVolumeBatchMaxItems);
        // Aborted r1 was already claimed into kSlotCompleting, so only r2 and r3 are fetched!
        check(fetched.count == 2);

        ctrl.pubQ.autoDrain = true;
        ctrl.pubQ.drain();
        check(ctrl.failedCallbacks.load() == failedBefore + 1);

        // Complete r2 GOOD, then trigger UserLogicalUnitResetRequest to abort fetched r3 into kSlotZombie
        // while parking post-reset r4!
        ctrl.CompleteTaskFromDaemonEx(fetched.items[0].taskTag, 0, 0, 0);
        check(ctrl.goodCallbacks.load() == 1);

        ctrl.pubQ.autoDrain = false;
        uint32_t luResetResp = 0;
        check(ctrl.UserLogicalUnitResetRequest_Impl(0, 0, &luResetResp) == kIOReturnSuccess);
        check(luResetResp == kSCSIServiceResponse_FUNCTION_COMPLETE);
        check(ctrl.failedCallbacks.load() == failedBefore + 1); // still deferred on publishQueue!

        SCSIUserParallelTask r4{};
        r4.fTargetID = 0; r4.fControllerTaskIdentifier = 704; r4.fCommandSize = 10; r4.fCommandDescriptorBlock[0] = 0x35;
        check(ctrl.UserProcessParallelTask(r4, &sResp, &tmfActions[3]) == kIOReturnSuccess);

        ctrl.pubQ.autoDrain = true;
        ctrl.pubQ.drain();
        check(ctrl.failedCallbacks.load() == failedBefore + 2); // r3 failed asynchronously

        // Late completion for r3 lifts zombie quarantine; r4 fetches and completes GOOD!
        ctrl.CompleteTaskFromDaemonEx(fetched.items[1].taskTag, 0, 0, 0);
        XVolumeFetchBatchItem postResetItem{};
        check(ctrl.FetchPendingTaskBatch(&postResetItem, 1) == 1);
        ctrl.CompleteTaskFromDaemonEx(postResetItem.taskTag, 0, 0, 0);
        check(ctrl.goodCallbacks.load() == 2);
        uint64_t st[kXVolumeStatsScalarCount] = {};
        ctrl.CopyStats(st, kXVolumeStatsScalarCount);
        check(st[kXVolumeStatsInflight] == 0 && st[kXVolumeStatsZombies] == 0);
        tmfArena->release();
    }

    // 4. Adversarial Race Stress (Reviewer Attack Target #1):
    //    150 rapid connect -> concurrent (PublishLUN / FetchTaskBatch / FetchTask / UnpublishLUN)
    //    vs mid-flight Default-queue Stop_Impl(&ctrl) + UserProcessParallelTask iterations!
    //    Verifies ZERO leaked kSlotFetched / kSlotZombie slots, ZERO phantom published LUNs,
    //    and ZERO poisoned activeDataOwner across rapid SIGINT/SIGKILL teardown races.
    {
        xVolumeDext ctrl;
        std::array<OSAction, 64> raceActions;
        ctrl.bufferProvider = [&](uint64_t, IOBufferMemoryDescriptor** out) -> int {
            return IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut, 4096, 8, out);
        };

        for (int iter = 0; iter < 150; ++iter) {
            xVolumeUserClient daemon;
            check(daemon.init());
            daemon.entitlementResponse = &validEnts;
            check(daemon.Start_Impl(&ctrl) == kIOReturnSuccess);

            IOMemoryDescriptor* arena = nullptr;
            uint64_t opts = 0;
            check(daemon.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts, &arena) == kIOReturnSuccess);
            check(arena != nullptr);

            uint64_t pubIn[2] = {4096, 32768};
            IOUserClientMethodArguments initPub{};
            initPub.scalarInput = pubIn;
            initPub.scalarInputCount = 2;
            check(daemon.ExternalMethod(kXVolumeUserClientPublishLUN, &initPub, nullptr, nullptr, nullptr) == kIOReturnSuccess);

            std::atomic<bool> stopDone{false};
            std::thread defaultProducer([&]() {
                uint64_t cid = 1;
                while (!stopDone.load(std::memory_order_acquire)) {
                    SCSIUserParallelTask req{};
                    req.fTargetID = kVirtualTargetID;
                    req.fControllerTaskIdentifier = cid++;
                    req.fCommandSize = 16;
                    req.fCommandDescriptorBlock[0] = 0x88;
                    PutBE64(&req.fCommandDescriptorBlock[2], cid & 1023);
                    PutBE32(&req.fCommandDescriptorBlock[10], 1);
                    req.fRequestedTransferCount = 4096;
                    uint32_t resp = 0;
                    (void)ctrl.UserProcessParallelTask(req, &resp, &raceActions[cid & 63]);
                }
            });

            std::thread extHammer([&]() {
                for (int step = 0; step < 64 && !stopDone.load(std::memory_order_acquire); ++step) {
                    if ((step & 7) == 0) {
                        IOUserClientMethodArguments pArgs{};
                        pArgs.scalarInput = pubIn;
                        pArgs.scalarInputCount = 2;
                        (void)daemon.ExternalMethod(kXVolumeUserClientPublishLUN, &pArgs, nullptr, nullptr, nullptr);
                    } else if ((step & 15) == 15) {
                        IOUserClientMethodArguments uArgs{};
                        (void)daemon.ExternalMethod(kXVolumeUserClientUnpublishLUN, &uArgs, nullptr, nullptr, nullptr);
                    } else if ((step & 3) == 1) {
                        uint64_t fOut[kXVolumeFetchScalarCount] = {};
                        IOUserClientMethodArguments fArgs{};
                        fArgs.scalarOutput = fOut;
                        fArgs.scalarOutputCount = kXVolumeFetchScalarCount;
                        (void)daemon.ExternalMethod(kXVolumeUserClientFetchTask, &fArgs, nullptr, nullptr, nullptr);
                    } else {
                        IOUserClientMethodArguments fbArgs{};
                        fbArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                        if (daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fbArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess &&
                            fbArgs.structureOutput != nullptr) {
                            fbArgs.structureOutput->release();
                        }
                    }
                }
            });

            // Let producer + externalMethodQueue build up concurrent in-flight RPCs, then fire Stop!
            for (int spin = 0; spin < (iter % 16); ++spin) {
                std::this_thread::yield();
            }
            check(daemon.Stop_Impl(&ctrl) == kIOReturnSuccess);
            stopDone.store(true, std::memory_order_release);

            defaultProducer.join();
            extHammer.join();
            ctrl.pubQ.drain();

            uint64_t stats[kXVolumeStatsScalarCount] = {};
            ctrl.CopyStats(stats, kXVolumeStatsScalarCount);
            check(stats[kXVolumeStatsInflight] == 0);
            check(stats[kXVolumeStatsZombies] == 0);
            for (int w = 0; w < 4; ++w) check(ctrl.ivars->busySlotMask[w] == 0ull);
            check(!ctrl.ivars->lunPublished);
            check(!ctrl.ivars->targetPublished);

            arena->release();
            if (daemon.boundQueue) daemon.boundQueue->release();
            daemon.free();
        }
        check(ctrl.retains.load() == ctrl.releases.load());
    }

    std::printf("multithreaded userclient+dext stress (teamPinned=%d): %d assertions passed\n",
                int(XVOLUME_TEAM_PINNED_USERCLIENT), assertions.load());
    return 0;
}
'''
        cpp_src = self._assemble_userclient_dext_cpp(stress_main)
        with tempfile.TemporaryDirectory(prefix="dext-uc-stress-") as directory:
            path = pathlib.Path(directory)
            cpp = path / "stress.cpp"
            cpp.write_text(cpp_src)
            for idx, extra_defs in enumerate([
                ["-DXVOLUME_TEAM_PINNED_USERCLIENT=0"],
                ["-DXVOLUME_TEAM_PINNED_USERCLIENT=1", '-DXVOLUME_USERCLIENT_TEAM_ID="TESTTEAM01"'],
            ]):
                executable = path / f"stress-bin-{idx}"
                compile_res = subprocess.run([
                    "/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                    "-fsanitize=address,undefined", "-pthread",
                    "-DXVOLUME_HAS_COPY_DATA_BUFFER=0",
                    "-DXVOLUME_HAS_27_2_DATA_BUFFER=1",
                    *extra_defs,
                    "-I", str(REPO / "apps/xVolumeDext"),
                    str(cpp), "-o", str(executable),
                ], capture_output=True, text=True, timeout=40)
                self.assertEqual(compile_res.returncode, 0, compile_res.stderr)
                run_res = subprocess.run([str(executable)], capture_output=True, text=True, timeout=45)
                self.assertEqual(run_res.returncode, 0, run_res.stdout + run_res.stderr)
                print(run_res.stdout, end="")

    def test_hot_path_microbenchmark(self):
        bench_main = r'''
int main() {
    OSString exactBundle(kXVolumeDextBundleID);
    OSArray allowedList{&exactBundle};
    OSDictionary validEnts(kXVolumeUserClientAccessEntitlementKey, &allowedList);

    xVolumeDext ctrl;
    xVolumeUserClient daemon;
    assert(daemon.init());
    daemon.entitlementResponse = &validEnts;
    assert(daemon.Start_Impl(&ctrl) == kIOReturnSuccess);

    IOMemoryDescriptor* mappedArena = nullptr;
    uint64_t mapOpts = 0;
    assert(daemon.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &mapOpts, &mappedArena) == kIOReturnSuccess);

    uint64_t pubScalars[2] = {4096, 65536};
    IOUserClientMethodArguments pubArgs{};
    pubArgs.scalarInput = pubScalars;
    pubArgs.scalarInputCount = 2;
    assert(daemon.ExternalMethod(kXVolumeUserClientPublishLUN, &pubArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);

    std::array<IOBufferMemoryDescriptor, 256> bufPool;
    std::array<OSAction, 256> actPool;
    ctrl.bufferProvider = [&](uint64_t taskID, IOBufferMemoryDescriptor** out) -> int {
        *out = &bufPool[taskID & 255];
        return kIOReturnSuccess;
    };

    SCSIUserParallelTask readReq{};
    readReq.fTargetID = kVirtualTargetID;
    readReq.fCommandSize = 16;
    readReq.fCommandDescriptorBlock[0] = 0x88;
    PutBE32(&readReq.fCommandDescriptorBlock[10], 1);
    readReq.fRequestedTransferCount = 4096;

    // 1. QD=1 end-to-end (UserProcessParallelTask + FetchTaskBatch + CompleteTaskBatch)
    {
        constexpr uint64_t kTasks = 100000;
        OSData cData;
        cData.bytes.resize(offsetof(XVolumeCompleteBatchInput, items) + sizeof(XVolumeCompleteBatchItem));
        auto t0 = std::chrono::steady_clock::now();
        for (uint64_t i = 0; i < kTasks; ++i) {
            readReq.fControllerTaskIdentifier = i + 1;
            uint32_t resp = 0;
            assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[0]) == kIOReturnSuccess);

            IOUserClientMethodArguments fArgs{};
            fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            assert(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            assert(fArgs.structureOutput->getLength() == offsetof(XVolumeFetchBatchOutput, items) + sizeof(XVolumeFetchBatchItem));
            const auto* out = static_cast<const XVolumeFetchBatchOutput*>(fArgs.structureOutput->getBytesNoCopy());
            assert(out->count == 1 && out->items[0].slotIndex == 0);
            XVolumeCompleteBatchInput cIn{};
            cIn.count = 1;
            cIn.items[0] = {out->items[0].taskTag, out->items[0].slotIndex, 0, 4096, 0};
            fArgs.structureOutput->release();

            std::memcpy(cData.bytes.data(), &cIn, cData.bytes.size());
            IOUserClientMethodArguments cArgs{};
            cArgs.structureInput = &cData;
            assert(daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &cArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
        }
        auto t1 = std::chrono::steady_clock::now();
        double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / kTasks;
        std::printf("microbench QD=1 4K read: %.1f ns/task (%.2f M tasks/s)\n", ns, 1000.0 / ns);
        for (int w = 0; w < 4; ++w) assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 2. QD=160 with 127 busy low slots (exercises O(1) busySlotMask vs O(QD) linear scan)
    {
        std::vector<XVolumeFetchBatchItem> pinned;
        for (uint32_t k = 0; k < 128; ++k) {
            readReq.fControllerTaskIdentifier = k + 1;
            uint32_t resp = 0;
            assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[k]) == kIOReturnSuccess);
        }
        for (int b = 0; b < 4; ++b) {
            XVolumeFetchBatchItem tmp[32]{};
            assert(ctrl.FetchPendingTaskBatch(tmp, 32) == 32);
            pinned.insert(pinned.end(), tmp, tmp + 32);
        }
        ctrl.CompleteTaskWithSlotHint(pinned[0].taskTag, pinned[0].slotIndex, 0, 4096, 0);
        pinned.erase(pinned.begin());

        constexpr uint64_t kBatches = 4000; // 128,000 tasks
        auto t0 = std::chrono::steady_clock::now();
        uint64_t cid = 1000;
        for (uint64_t b = 0; b < kBatches; ++b) {
            for (uint32_t k = 0; k < 32; ++k) {
                readReq.fControllerTaskIdentifier = cid++;
                uint32_t resp = 0;
                assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[128 + k]) == kIOReturnSuccess);
            }
            XVolumeFetchBatchItem items[32]{};
            assert(ctrl.FetchPendingTaskBatch(items, 32) == 32);
            XVolumeCompleteBatchItem comp[32]{};
            for (uint32_t k = 0; k < 32; ++k) {
                comp[k] = {items[k].taskTag, items[k].slotIndex, 0, 4096, 0};
            }
            ctrl.CompleteTaskBatchFromDaemon(comp, 32);
        }
        auto t1 = std::chrono::steady_clock::now();
        double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / (kBatches * 32);
        std::printf("microbench QD=160 (127 busy low slots, batch=32): %.1f ns/task (%.2f M tasks/s)\n", ns, 1000.0 / ns);

        for (const auto& p : pinned) {
            ctrl.CompleteTaskWithSlotHint(p.taskTag, p.slotIndex, 0, 4096, 0);
        }
        for (int w = 0; w < 4; ++w) assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 3. 2-thread concurrent Default queue vs externalMethodQueue (100k 4K reads)
    {
        constexpr uint64_t kTotal = 100000;
        std::atomic<uint64_t> inflight{0};
        const uint64_t goodBefore = ctrl.goodCallbacks.load(std::memory_order_acquire);
        auto t0 = std::chrono::steady_clock::now();
        std::thread prod([&]() {
            SCSIUserParallelTask req = readReq;
            for (uint64_t seq = 0; seq < kTotal; ++seq) {
                while (inflight.load(std::memory_order_acquire) >= 192) {
                    std::this_thread::yield();
                }
                req.fControllerTaskIdentifier = seq + 1;
                uint32_t resp = 0;
                uint64_t before = __atomic_load_n(&ctrl.ivars->cParked, __ATOMIC_RELAXED);
                while (true) {
                    ctrl.UserProcessParallelTask(req, &resp, &actPool[seq & 255]);
                    if (__atomic_load_n(&ctrl.ivars->cParked, __ATOMIC_RELAXED) > before) {
                        inflight.fetch_add(1, std::memory_order_release);
                        break;
                    }
                    std::this_thread::yield();
                }
            }
        });
        std::thread cons([&]() {
            uint64_t serviced = 0;
            OSData cData;
            while (serviced < kTotal) {
                IOUserClientMethodArguments fArgs{};
                fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
                assert(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                const auto* out = static_cast<const XVolumeFetchBatchOutput*>(fArgs.structureOutput->getBytesNoCopy());
                const uint32_t n = out ? out->count : 0;
                if (n == 0) {
                    fArgs.structureOutput->release();
                    continue;
                }
                XVolumeCompleteBatchInput cIn{};
                cIn.count = n;
                for (uint32_t i = 0; i < n; ++i) {
                    cIn.items[i] = {out->items[i].taskTag, out->items[i].slotIndex, 0, 4096, 0};
                }
                fArgs.structureOutput->release();
                const size_t sz = offsetof(XVolumeCompleteBatchInput, items) + n * sizeof(XVolumeCompleteBatchItem);
                cData.bytes.resize(sz);
                std::memcpy(cData.bytes.data(), &cIn, sz);
                IOUserClientMethodArguments cArgs{};
                cArgs.structureInput = &cData;
                assert(daemon.ExternalMethod(kXVolumeUserClientCompleteTaskBatch, &cArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
                inflight.fetch_sub(n, std::memory_order_release);
                serviced += n;
            }
        });
        prod.join();
        cons.join();
        auto t1 = std::chrono::steady_clock::now();
        double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / kTotal;
        std::printf("microbench 2-thread Default vs ExtMethod: %.1f ns/task (%.2f M tasks/s)\n", ns, 1000.0 / ns);
        assert(ctrl.goodCallbacks.load(std::memory_order_acquire) == goodBefore + kTotal);
        for (int w = 0; w < 4; ++w) assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 4. Idle CopyStats O(1) bitmask census & lock-free idle FetchTaskBatch
    {
        constexpr uint64_t kCalls = 100000;
        uint64_t st[kXVolumeStatsScalarCount]{};
        auto t0 = std::chrono::steady_clock::now();
        for (uint64_t i = 0; i < kCalls; ++i) {
            ctrl.CopyStats(st, kXVolumeStatsScalarCount);
        }
        auto t1 = std::chrono::steady_clock::now();
        double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / kCalls;
        assert(st[kXVolumeStatsInflight] == 0 && st[kXVolumeStatsZombies] == 0);
        std::printf("microbench idle CopyStats: %.1f ns/call\n", ns);

        auto t2 = std::chrono::steady_clock::now();
        for (uint64_t i = 0; i < kCalls; ++i) {
            IOUserClientMethodArguments fArgs{};
            fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
            assert(daemon.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) == kIOReturnSuccess);
            fArgs.structureOutput->release();
        }
        auto t3 = std::chrono::steady_clock::now();
        double fns = std::chrono::duration<double, std::nano>(t3 - t2).count() / kCalls;
        std::printf("microbench idle FetchTaskBatch: %.1f ns/call\n", fns);
    }

    assert(daemon.Stop_Impl(&ctrl) == kIOReturnSuccess);
    mappedArena->release();
    if (daemon.boundQueue) daemon.boundQueue->release();
    daemon.free();
    assert(ctrl.retains.load() == ctrl.releases.load());
    return 0;
}
'''
        cpp_src = self._assemble_userclient_dext_cpp(bench_main)
        with tempfile.TemporaryDirectory(prefix="dext-uc-bench-") as directory:
            path = pathlib.Path(directory)
            cpp = path / "bench.cpp"
            exe = path / "bench"
            cpp.write_text(cpp_src)
            compile_res = subprocess.run([
                "/usr/bin/clang++", "-std=c++17", "-O2", "-pthread",
                "-DXVOLUME_HAS_COPY_DATA_BUFFER=0",
                "-DXVOLUME_HAS_27_2_DATA_BUFFER=1",
                "-DXVOLUME_TEAM_PINNED_USERCLIENT=0",
                "-I", str(REPO / "apps/xVolumeDext"),
                str(cpp), "-o", str(exe),
            ], capture_output=True, text=True, timeout=40)
            self.assertEqual(compile_res.returncode, 0, compile_res.stderr)
            run_res = subprocess.run([str(exe)], capture_output=True, text=True, timeout=45)
            self.assertEqual(run_res.returncode, 0, run_res.stdout + run_res.stderr)
            print(run_res.stdout, end="")

    def test_real_cpp_r2_batched_mask_ring_maintenance_and_dekker(self) -> None:
        r2_main = r'''
int main() {
    OSString exactBundle(kXVolumeDextBundleID);
    OSArray allowedList{&exactBundle};
    OSDictionary validEnts(kXVolumeUserClientAccessEntitlementKey, &allowedList);

    xVolumeDext ctrl;
    ctrl.ivars->softwareIOEnabled = true;
    ctrl.ivars->effectiveMaxSegmentBytes = 1024u * 1024u;
    ctrl.ivars->effectiveDMAAlignmentBytes = 4u;
    auto* arenaMD = ctrl.CopyPayloadArena();
    assert(arenaMD != nullptr);
    arenaMD->release();

    std::vector<IOBufferMemoryDescriptor> bufPool(256);
    std::vector<OSAction> actPool(256);
    ctrl.bufferProvider = [&](uint64_t tid, IOBufferMemoryDescriptor** out) -> int {
        *out = &bufPool[tid & 255];
        return kIOReturnSuccess;
    };

    const uint64_t epoch1 = ctrl.BeginDaemonSessionEpoch();
    assert(ctrl.SetLUNGeometryForEpoch(epoch1, 4096, 65536));

    SCSIUserParallelTask readReq{};
    readReq.fTargetID = kVirtualTargetID;
    readReq.fCommandSize = 16;
    readReq.fCommandDescriptorBlock[0] = 0x88;
    PutBE32(&readReq.fCommandDescriptorBlock[10], 1);
    readReq.fRequestedTransferCount = 4096;

    // 1. Fill all 256 slots across all 4 busySlotMask words, fetch all 256,
    //    then complete 8 boundary slots spanning words 0..3 ({0,63,64,127,128,191,192,255})
    //    in ONE CompleteTaskBatchFromDaemon call and verify exact bitmask state.
    XVolumeFetchBatchItem allItems[256]{};
    for (uint32_t i = 0; i < 256; ++i) {
        readReq.fControllerTaskIdentifier = i + 1;
        uint32_t resp = 0;
        assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[i]) == kIOReturnSuccess);
    }
    for (int w = 0; w < 4; ++w) {
        assert(ctrl.ivars->busySlotMask[w] == ~0ull);
    }
    uint32_t fetchedTotal = 0;
    while (fetchedTotal < 256) {
        uint32_t n = ctrl.FetchPendingTaskBatch(&allItems[fetchedTotal], 32);
        assert(n > 0);
        fetchedTotal += n;
    }
    assert(fetchedTotal == 256);
    assert(!ctrl.HasPendingTasks());

    XVolumeFetchBatchItem bySlot[256]{};
    for (uint32_t i = 0; i < 256; ++i) {
        assert(allItems[i].slotIndex < 256);
        bySlot[allItems[i].slotIndex] = allItems[i];
    }

    const uint32_t boundarySlots[8] = {0, 63, 64, 127, 128, 191, 192, 255};
    XVolumeCompleteBatchItem boundaryComp[8]{};
    for (uint32_t i = 0; i < 8; ++i) {
        const auto& it = bySlot[boundarySlots[i]];
        boundaryComp[i] = {it.taskTag, it.slotIndex, 0, 4096, 0};
    }
    ctrl.CompleteTaskBatchFromDaemon(boundaryComp, 8);

    const uint64_t expectedWordMask = ~((1ull << 0) | (1ull << 63));
    for (int w = 0; w < 4; ++w) {
        assert(ctrl.ivars->busySlotMask[w] == expectedWordMask);
    }
    // Complete remaining 248 slots in batches of 32.
    XVolumeCompleteBatchItem restComp[32]{};
    uint32_t rc = 0;
    for (uint32_t s = 0; s < 256; ++s) {
        if ((s & 63) == 0 || (s & 63) == 63) continue;
        restComp[rc++] = {bySlot[s].taskTag, bySlot[s].slotIndex, 0, 4096, 0};
        if (rc == 32) {
            ctrl.CompleteTaskBatchFromDaemon(restComp, rc);
            rc = 0;
        }
    }
    if (rc > 0) ctrl.CompleteTaskBatchFromDaemon(restComp, rc);
    for (int w = 0; w < 4; ++w) {
        assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 2. Exercise cold ringMaintenance fallback path in ParkTaskForDaemon and
    //    FetchPendingTaskBatch, plus AbortParkedTasksUpToGeneration(~0ull) reset.
    __atomic_store_n(&ctrl.ivars->ringMaintenance, 1u, __ATOMIC_RELEASE);
    for (uint32_t i = 0; i < 8; ++i) {
        readReq.fControllerTaskIdentifier = 1000 + i;
        uint32_t resp = 0;
        assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[i]) == kIOReturnSuccess);
    }
    assert(ctrl.HasPendingTasks());
    XVolumeFetchBatchItem coldFetched[4]{};
    assert(ctrl.FetchPendingTaskBatch(coldFetched, 4) == 4);
    for (uint32_t i = 0; i < 4; ++i) {
        ctrl.CompleteTaskWithSlotHint(coldFetched[i].taskTag, coldFetched[i].slotIndex, 0, 4096, 0);
    }
    __atomic_store_n(&ctrl.ivars->ringMaintenance, 0u, __ATOMIC_RELEASE);

    // Abort remaining 4 parked tasks via full maintenance barrier.
    ctrl.AbortParkedTasksUpToGeneration(~0ull, false, "r2-test-abort");
    assert(!ctrl.HasPendingTasks());
    assert(__atomic_load_n(&ctrl.ivars->parkedHead, __ATOMIC_ACQUIRE) == 0);
    assert(__atomic_load_n(&ctrl.ivars->parkedTail, __ATOMIC_ACQUIRE) == 0);
    assert(__atomic_load_n(&ctrl.ivars->ringMaintenance, __ATOMIC_ACQUIRE) == 0);
    for (int w = 0; w < 4; ++w) {
        assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 3. Dekker geometrySeq unpublish -> reject -> republish -> accept cycle.
    const uint64_t seqBefore = __atomic_load_n(&ctrl.ivars->geometrySeq, __ATOMIC_ACQUIRE);
    ctrl.UnpublishLUNForEpoch(epoch1);
    assert(__atomic_load_n(&ctrl.ivars->geometrySeq, __ATOMIC_ACQUIRE) > seqBefore);
    {
        readReq.fControllerTaskIdentifier = 2001;
        uint32_t resp = 0;
        assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[0]) == kIOReturnSuccess);
        assert(!ctrl.HasPendingTasks());
    }
    const uint64_t epoch2 = ctrl.BeginDaemonSessionEpoch();
    assert(ctrl.SetLUNGeometryForEpoch(epoch2, 4096, 65536));
    {
        readReq.fControllerTaskIdentifier = 2002;
        uint32_t resp = 0;
        assert(ctrl.UserProcessParallelTask(readReq, &resp, &actPool[0]) == kIOReturnSuccess);
        assert(ctrl.HasPendingTasks());
        XVolumeFetchBatchItem one{};
        assert(ctrl.FetchPendingTaskBatch(&one, 1) == 1);
        ctrl.CompleteTaskWithSlotHint(one.taskTag, one.slotIndex, 0, 4096, 0);
    }
    for (int w = 0; w < 4; ++w) {
        assert(ctrl.ivars->busySlotMask[w] == 0ull);
    }

    // 4. Verify Stop_Impl + fresh UserClient data-plane owner handoff never
    //    resurrects stale owner token after ExternalMethod on stopped client.
    xVolumeUserClient uc1;
    assert(uc1.init());
    uc1.entitlementResponse = &validEnts;
    assert(uc1.Start_Impl(&ctrl) == kIOReturnSuccess);
    IOMemoryDescriptor* m1 = nullptr;
    uint64_t opts1 = 0;
    assert(uc1.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts1, &m1) == kIOReturnSuccess);
    assert(m1 != nullptr);
    assert(uc1.Stop_Impl(&ctrl) == kIOReturnSuccess);
    assert(__atomic_load_n(&ctrl.ivars->dataPlaneOwner, __ATOMIC_ACQUIRE) == 0);
    // Calling ExternalMethod on stopped uc1 must fail closed and keep dataPlaneOwner == 0.
    {
        IOUserClientMethodArguments fArgs{};
        fArgs.structureOutputMaximumSize = sizeof(XVolumeFetchBatchOutput);
        assert(uc1.ExternalMethod(kXVolumeUserClientFetchTaskBatch, &fArgs, nullptr, nullptr, nullptr) != kIOReturnSuccess);
        assert(__atomic_load_n(&ctrl.ivars->dataPlaneOwner, __ATOMIC_ACQUIRE) == 0);
    }
    m1->release();
    if (uc1.boundQueue) uc1.boundQueue->release();
    uc1.free();

    xVolumeUserClient uc2;
    assert(uc2.init());
    uc2.entitlementResponse = &validEnts;
    assert(uc2.Start_Impl(&ctrl) == kIOReturnSuccess);
    IOMemoryDescriptor* m2 = nullptr;
    uint64_t opts2 = 0;
    assert(uc2.CopyClientMemoryForType_Impl(kXVolumeUserClientSetRingBuffer, &opts2, &m2) == kIOReturnSuccess);
    assert(m2 != nullptr);
    assert(uc2.Stop_Impl(&ctrl) == kIOReturnSuccess);
    m2->release();
    if (uc2.boundQueue) uc2.boundQueue->release();
    uc2.free();
    assert(ctrl.retains.load() == ctrl.releases.load());
    return 0;
}
'''
        cpp_src = self._assemble_userclient_dext_cpp(r2_main)
        with tempfile.TemporaryDirectory(prefix="dext-uc-r2-") as directory:
            path = pathlib.Path(directory)
            cpp = path / "r2.cpp"
            exe = path / "r2"
            cpp.write_text(cpp_src)
            compile_res = subprocess.run([
                "/usr/bin/clang++", "-std=c++17", "-O1", "-g", "-pthread",
                "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                "-DXVOLUME_HAS_COPY_DATA_BUFFER=0",
                "-DXVOLUME_HAS_27_2_DATA_BUFFER=1",
                "-DXVOLUME_TEAM_PINNED_USERCLIENT=0",
                "-I", str(REPO / "apps/xVolumeDext"),
                str(cpp), "-o", str(exe),
            ], capture_output=True, text=True, timeout=40)
            self.assertEqual(compile_res.returncode, 0, compile_res.stderr)
            run_res = subprocess.run([str(exe)], capture_output=True, text=True, timeout=45)
            self.assertEqual(run_res.returncode, 0, run_res.stdout + run_res.stderr)


if __name__ == "__main__":
    unittest.main()
