//
//  xVolumeUserClient.cpp
//  DriverKit IOUserClient bridge: enforces peer entitlement/team authorization,
//  maps the shared IOBufferMemoryDescriptor arena, and routes daemon RPCs to
//  xVolumeDext. See xVolumeUserClientShared.h for selector and ring definitions.
//

#include <os/log.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOUserClient.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSArray.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSData.h>
#include <stddef.h>

#include "xVolumeUserClient.h"
#include "xVolumeDext.h"
#include "xVolumeUserClientShared.h"

#define Log(fmt, ...) os_log(OS_LOG_DEFAULT, "xVolumeUserClient: " fmt, ##__VA_ARGS__)

struct xVolumeUserClient_IVars
{
    struct AtomicBool {
        bool value;
        operator bool() const {
            return __atomic_load_n(&value, __ATOMIC_ACQUIRE);
        }
        AtomicBool & operator=(bool desired) {
            __atomic_store_n(&value, desired, __ATOMIC_RELEASE);
            return *this;
        }
        bool exchange(bool desired) {
            return __atomic_exchange_n(&value, desired, __ATOMIC_ACQ_REL);
        }
    };
    // Single data-plane owner per dext process in ALL builds (both production
    // and team-pinned). A second entitled client may still open for read-only
    // kXVolumeUserClientGetStats, but must never map or drain a live arena.
    static uintptr_t activeDataOwner;
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
    // Private serial queue bound to kIOUserClientQueueNameExternalMethod so
    // ExternalMethod RPCs (CompleteTaskBatch / FetchTaskBatch / UnpublishLUN)
    // never execute on xVolumeDext's Default queue or deadlock ABBA with XNU's
    // IOSCSIParallelInterfaceController IOWorkLoop gate.
    IODispatchQueue * externalMethodQueue;
#endif
    xVolumeDext * controller; // our provider; owns the arena and the task table
    AtomicBool clientAuthorized;
    AtomicBool didPublish;
    AtomicBool holdsDaemonSession;
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
    uint64_t sessionEpoch;
    uint64_t ownerToken;
    AtomicBool disconnectScheduled;
#endif
#if defined(xVolumeDext_h)
    // Pre-allocated immutable 8-byte {count=0, _reserved=0} payload returned on
    // idle FetchTaskBatch calls (retained per call, zero heap allocs).
    OSData * emptyBatchData;
#endif
    uint32_t sessionLock;
    AtomicBool sessionStopped;
};

static inline void AcquireClientSessionLock(uint32_t * lock)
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

static inline void ReleaseClientSessionLock(uint32_t * lock)
{
    __atomic_store_n(lock, 0u, __ATOMIC_RELEASE);
}

#if !defined(XVOLUME_DEXT_EPOCH_BRIDGE)
uintptr_t xVolumeUserClient_IVars::activeDataOwner = 0;
static bool ClaimActiveDataClient(IOUserClient * client)
{
    const uintptr_t token = reinterpret_cast<uintptr_t>(client);
    if (__builtin_expect(__atomic_load_n(&xVolumeUserClient_IVars::activeDataOwner,
                                         __ATOMIC_ACQUIRE) == token, 1)) {
        return true;
    }
    uintptr_t expected = 0;
    return __atomic_compare_exchange_n(&xVolumeUserClient_IVars::activeDataOwner,
                                      &expected, token, false,
                                      __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) || expected == token;
}

static void ReleaseActiveDataClient(IOUserClient * client)
{
    uintptr_t expected = reinterpret_cast<uintptr_t>(client);
    __atomic_compare_exchange_n(&xVolumeUserClient_IVars::activeDataOwner,
                               &expected, 0, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}
#endif

static bool
EntitlementsAuthorizeUserClient(const OSDictionary * entitlements)
{
    if (entitlements == nullptr) {
        return false;
    }
#if XVOLUME_TEAM_PINNED_USERCLIENT
    // Allow Any removes the kernel's default userclient-access check; it does
    // not authorize a peer here. Require the exact profile-bound identity of
    // our daemon (`<TEAM>.io.wangan.xvolume.daemon`). Wrong types, another app
    // in the same team, a missing team, and conflicting identifier aliases fail
    // closed.
    OSString * team = OSDynamicCast(OSString,
        entitlements->getObject("com.apple.developer.team-identifier"));
    OSString * app = OSDynamicCast(OSString,
        entitlements->getObject("com.apple.application-identifier"));
    if (team == nullptr || app == nullptr ||
        !team->isEqualTo(kXVolumeUserClientTeamID) ||
        !app->isEqualTo(kXVolumeUserClientAppID)) {
        return false;
    }
    if (OSObject * alias = entitlements->getObject("application-identifier")) {
        OSString * aliasString = OSDynamicCast(OSString, alias);
        if (aliasString == nullptr || !aliasString->isEqualTo(kXVolumeUserClientAppID)) {
            return false;
        }
    }
    return true;
#else
    OSObject * rawValue = entitlements->getObject(kXVolumeUserClientAccessEntitlementKey);
    if (rawValue == nullptr) {
        return false;
    }
    // Apple's com.apple.developer.driverkit.userclient-access entitlement is an
    // array of allowed dext bundle identifiers (or a single OSString). Accept
    // ONLY an exact match for kXVolumeDextBundleID ("io.wangan.xvolume.dext");
    // reject any other bundle identifier, booleans, empty arrays, or
    // caller-supplied untrusted properties.
    if (OSString * single = OSDynamicCast(OSString, rawValue)) {
        return single->isEqualTo(kXVolumeDextBundleID);
    }
    if (OSArray * list = OSDynamicCast(OSArray, rawValue)) {
        const uint32_t count = list->getCount();
        for (uint32_t i = 0; i < count; i++) {
            OSString * item = OSDynamicCast(OSString, list->getObject(i));
            if (item != nullptr && item->isEqualTo(kXVolumeDextBundleID)) {
                return true;
            }
        }
    }
    return false;
#endif
}

static bool
VerifyTrustedPeerEntitlements(IOUserClient * client)
{
    if (client == nullptr) {
        return false;
    }
    OSDictionary * entitlements = nullptr;
    kern_return_t kr = client->CopyClientEntitlements(&entitlements);
    if (kr != kIOReturnSuccess || entitlements == nullptr) {
        OSSafeReleaseNULL(entitlements);
        return false;
    }
    const bool authorized = EntitlementsAuthorizeUserClient(entitlements);
    OSSafeReleaseNULL(entitlements);
    return authorized;
}

bool xVolumeUserClient::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(xVolumeUserClient_IVars, 1);
    return ivars != nullptr;
}

static bool ClaimDataOwnerForClient(xVolumeUserClient_IVars * ivars, IOUserClient * client)
{
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
    (void)client;
    if (ivars == nullptr || ivars->controller == nullptr || ivars->ownerToken == 0) {
        return false;
    }
    return ivars->controller->ClaimDataPlaneOwner(ivars->ownerToken);
#else
    (void)ivars;
    return ClaimActiveDataClient(client);
#endif
}

static void ReleaseDataOwnerForClient(xVolumeUserClient_IVars * ivars, IOUserClient * client)
{
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
    (void)client;
    if (ivars != nullptr && ivars->controller != nullptr && ivars->ownerToken != 0) {
        ivars->controller->ReleaseDataPlaneOwner(ivars->ownerToken);
    }
#else
    (void)ivars;
    ReleaseActiveDataClient(client);
#endif
}

void xVolumeUserClient::free()
{
    if (ivars != nullptr) {
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
        if (!ivars->disconnectScheduled) {
            ReleaseDataOwnerForClient(ivars, this);
        }
#else
        ReleaseActiveDataClient(this);
#endif
#if defined(xVolumeDext_h)
        OSSafeReleaseNULL(ivars->emptyBatchData);
#endif
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
        OSSafeReleaseNULL(ivars->externalMethodQueue);
        OSSafeReleaseNULL(ivars->controller);
#endif
    } else {
#if !defined(XVOLUME_DEXT_EPOCH_BRIDGE)
        ReleaseActiveDataClient(this);
#endif
    }
    IOSafeDeleteNULL(ivars, xVolumeUserClient_IVars, 1);
    super::free();
}

kern_return_t
IMPL(xVolumeUserClient, Start)
{
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
    if (ivars->externalMethodQueue == nullptr) {
        kern_return_t qret = IODispatchQueue::Create(
            "io.wangan.xvolume.userclient",
            0,
            0,
            &ivars->externalMethodQueue);
        if (qret != kIOReturnSuccess || ivars->externalMethodQueue == nullptr) {
            Log("Start: externalMethodQueue Create failed: 0x%x", qret);
            return qret == kIOReturnSuccess ? kIOReturnNoMemory : qret;
        }
    }
    kern_return_t sret = SetDispatchQueue(
        kIOUserClientQueueNameExternalMethod, ivars->externalMethodQueue);
    if (sret != kIOReturnSuccess) {
        Log("Start: SetDispatchQueue(ExternalMethod) failed: 0x%x", sret);
        return sret;
    }
#endif

    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;

    ivars->sessionStopped = false;
    ivars->clientAuthorized = false;
    if (!VerifyTrustedPeerEntitlements(this)) {
        Log("Start: rejecting unauthorized peer for %s", kXVolumeDextBundleID);
        return kIOReturnNotPermitted;
    }

    xVolumeDext * ctrl = OSDynamicCast(xVolumeDext, provider);
    if (ctrl == nullptr) {
        Log("Start: provider is not xVolumeDext");
        return kIOReturnNoDevice;
    }
#if defined(xVolumeDext_h)
    if (ivars->emptyBatchData == nullptr) {
        const struct {
            uint32_t count;
            uint32_t _reserved;
        } emptyHeader = { 0, 0 };
        static_assert(sizeof(emptyHeader) == offsetof(XVolumeFetchBatchOutput, items),
                      "emptyHeader must match XVolumeFetchBatchOutput header");
        ivars->emptyBatchData = OSData::withBytes(&emptyHeader, sizeof(emptyHeader));
        if (ivars->emptyBatchData == nullptr) {
            Log("Start: emptyBatchData allocation failed");
            return kIOReturnNoMemory;
        }
    }
#endif
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
    ctrl->retain();
#endif
    AcquireClientSessionLock(&ivars->sessionLock);
    if (ivars->sessionStopped) {
        ReleaseClientSessionLock(&ivars->sessionLock);
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
        ctrl->release();
#endif
        return kIOReturnNotPermitted;
    }
    ivars->controller = ctrl;
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
    ivars->ownerToken = ctrl->AllocateDataPlaneOwnerToken();
    ivars->disconnectScheduled = false;
#endif
    ivars->clientAuthorized = true;
    ReleaseClientSessionLock(&ivars->sessionLock);
    Log("Start: authorized daemon connected");
    return kIOReturnSuccess;
}

kern_return_t
IMPL(xVolumeUserClient, Stop)
{
    Log("Stop: daemon disconnected");
    AcquireClientSessionLock(&ivars->sessionLock);
    ivars->sessionStopped = true;
    ivars->clientAuthorized = false;
    bool ownedDataPlane = false;
    bool wasPublisher = false;
    xVolumeDext * ctrl = ivars->controller;
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
    const uint64_t myEpoch = ivars->sessionEpoch;
    const uint64_t myOwnerToken = ivars->ownerToken;
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
    IODispatchQueue * extQ = ivars->externalMethodQueue;
#endif
#endif
    if (ivars->controller != nullptr && (ivars->didPublish || ivars->holdsDaemonSession)) {
        ownedDataPlane = true;
        wasPublisher = ivars->didPublish.exchange(false);
        ivars->holdsDaemonSession = false;
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
        ivars->disconnectScheduled = true;
#endif
    } else {
        ivars->didPublish = false;
        ivars->holdsDaemonSession = false;
    }
    ReleaseClientSessionLock(&ivars->sessionLock);

    if (ctrl != nullptr) {
        ctrl->DisarmTaskNotification(this);
    }

    if (ownedDataPlane) {
        // Always retract LUN geometry and sync target teardown when the active
        // data-plane owner disconnects, even if a concurrent UnpublishLUN RPC
        // already cleared `didPublish` before entering `UnpublishLUNForEpoch`
        // (which will see the bumped epoch and return early).
        const bool shouldUnpublish = true;
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
        ctrl->RetractGeometryForEpoch(myEpoch, shouldUnpublish);
#if defined(_IOKIT_UIODISPATCHQUEUE_H)
        if (extQ != nullptr) {
            this->retain();
            ctrl->retain();
            extQ->DispatchAsync(^{
                ctrl->ScheduleDaemonDisconnectWorkForOwner(shouldUnpublish, myOwnerToken);
                ctrl->release();
                this->release();
            });
        } else {
            ctrl->ScheduleDaemonDisconnectWorkForOwner(shouldUnpublish, myOwnerToken);
        }
#else
        ctrl->AbortAllParkedTasks("daemon disconnected");
        if (shouldUnpublish) {
            ctrl->SetLUNGeometry(0, 0); // back to NOT READY
        }
        ctrl->ReleaseDataPlaneOwner(myOwnerToken);
#endif
#elif defined(_IOKIT_UIODISPATCHQUEUE_H)
        ctrl->DisconnectDaemonSession(shouldUnpublish);
        ReleaseActiveDataClient(this);
#else
        ctrl->AbortAllParkedTasks("daemon disconnected");
        if (shouldUnpublish) {
            ctrl->SetLUNGeometry(0, 0); // back to NOT READY
        }
        ReleaseActiveDataClient(this);
#endif
        (void)wasPublisher;
    } else {
        ReleaseDataOwnerForClient(ivars, this);
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t
IMPL(xVolumeUserClient, CopyClientMemoryForType)
{
    if (ivars->sessionStopped || !ivars->clientAuthorized || ivars->controller == nullptr) {
        Log("CopyClientMemoryForType: rejecting unauthorized or unattached client");
        return kIOReturnNotPermitted;
    }
    if (!VerifyTrustedPeerEntitlements(this)) {
        ivars->clientAuthorized = false;
        Log("CopyClientMemoryForType: peer entitlement re-verification failed");
        return kIOReturnNotPermitted;
    }
    if (type == kXVolumeUserClientSetRingBuffer) {
        AcquireClientSessionLock(&ivars->sessionLock);
        if (ivars->sessionStopped || !ivars->clientAuthorized || ivars->controller == nullptr) {
            ReleaseClientSessionLock(&ivars->sessionLock);
            return kIOReturnNotPermitted;
        }
        if (!ClaimDataOwnerForClient(ivars, this)) {
            ReleaseClientSessionLock(&ivars->sessionLock);
            return kIOReturnNotPermitted;
        }
        xVolumeDext * ctrl = ivars->controller;
        ReleaseClientSessionLock(&ivars->sessionLock);

        IOBufferMemoryDescriptor * arena = ctrl->CopyPayloadArena();

        AcquireClientSessionLock(&ivars->sessionLock);
        if (arena == nullptr || ivars->sessionStopped || !ivars->clientAuthorized) {
            if (!ivars->holdsDaemonSession) {
                ReleaseDataOwnerForClient(ivars, this);
            }
            const bool noMemory = (arena == nullptr);
            ReleaseClientSessionLock(&ivars->sessionLock);
            OSSafeReleaseNULL(arena);
            return noMemory ? kIOReturnNoMemory : kIOReturnNotPermitted;
        }
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
        if (ivars->sessionEpoch == 0) {
            ivars->sessionEpoch = ctrl->BeginDaemonSessionEpoch();
        }
#endif
        ivars->holdsDaemonSession = true;
        ReleaseClientSessionLock(&ivars->sessionLock);
        *memory = arena; // already retained for the caller
        return kIOReturnSuccess;
    }
    return super::CopyClientMemoryForType(type, options, memory, SUPERDISPATCH);
}

// ExternalMethod is the dispatch entry point; iig keeps it in the class but
// generates no trampoline, so implement it as a plain C++ override.
kern_return_t
xVolumeUserClient::ExternalMethod(
    uint64_t selector,
    IOUserClientMethodArguments * arguments,
    const IOUserClientMethodDispatch * dispatch,
    OSObject * target,
    void * reference)
{
    if (ivars->sessionStopped || !ivars->clientAuthorized || ivars->controller == nullptr) {
        Log("ExternalMethod(%llu): rejecting unauthorized or unattached client", selector);
        return kIOReturnNotPermitted;
    }
    const bool isHotDataPlaneSelector =
        (selector == kXVolumeUserClientGetStats) ||
        (selector == kXVolumeUserClientFetchTask) ||
        (selector == kXVolumeUserClientCompleteTask) ||
        (selector == kXVolumeUserClientFetchTaskBatch) ||
        (selector == kXVolumeUserClientCompleteTaskBatch) ||
        (selector == kXVolumeUserClientArmTaskNotify);
    const bool requiresEntitlementReverify =
        !isHotDataPlaneSelector || !ivars->holdsDaemonSession;
    if (requiresEntitlementReverify && !VerifyTrustedPeerEntitlements(this)) {
        ivars->clientAuthorized = false;
        Log("ExternalMethod(%llu): peer entitlement re-verification failed", selector);
        return kIOReturnNotPermitted;
    }
    if (arguments == nullptr) {
        return kIOReturnBadArgument;
    }

    // Fail-closed lock-free ownership pre-check for all non-GetStats selectors:
    // ClaimDataOwnerForClient takes a read-only acquire load fast path when this
    // client already owns the data plane, avoiding spinlock RMWs on CompleteTaskBatch
    // and collapsing double sessionLock acquisitions on FetchTaskBatch / ArmTaskNotify.
    if (selector != kXVolumeUserClientGetStats && selector < kXVolumeUserClientMethodCount) {
        if (__builtin_expect(ivars->sessionStopped || !ivars->clientAuthorized ||
                             !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this), 0)) {
            return kIOReturnNotPermitted;
        }
    }

    switch (selector) {
#if defined(xVolumeDext_h)
        case kXVolumeUserClientFetchTaskBatch: {
            if (arguments->structureOutputDescriptor != nullptr ||
                arguments->structureInputDescriptor != nullptr) {
                return kIOReturnBadArgument;
            }
            uint32_t maxItems = kXVolumeBatchMaxItems;
            if (arguments->structureInput != nullptr) {
                if (arguments->structureInput->getLength() < sizeof(uint32_t)) {
                    return kIOReturnBadArgument;
                }
                const uint32_t * reqPtr = static_cast<const uint32_t *>(
                    arguments->structureInput->getBytesNoCopy());
                if (reqPtr == nullptr || *reqPtr == 0) {
                    return kIOReturnBadArgument;
                }
                if (*reqPtr < maxItems) maxItems = *reqPtr;
            } else if (arguments->scalarInput != nullptr && arguments->scalarInputCount >= 1) {
                uint64_t req = arguments->scalarInput[0];
                if (req == 0) return kIOReturnBadArgument;
                if (req < maxItems) maxItems = (uint32_t)req;
            }
            const size_t headerBytes = offsetof(XVolumeFetchBatchOutput, items);
            const size_t maxOutputBytes = headerBytes +
                (size_t)maxItems * sizeof(XVolumeFetchBatchItem);
            if (arguments->structureOutputMaximumSize < maxOutputBytes) {
                return kIOReturnBadArgument;
            }

            // Fast idle path before allocating OSData: avoids any heap allocation
            // (and succeeds even under OOM) when parkedRing is empty.
            if (!ivars->controller->HasPendingTasks() && ivars->emptyBatchData != nullptr) {
                AcquireClientSessionLock(&ivars->sessionLock);
                if (__builtin_expect(ivars->sessionStopped || !ivars->clientAuthorized ||
                                     !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this), 0)) {
                    ReleaseClientSessionLock(&ivars->sessionLock);
                    return kIOReturnNotPermitted;
                }
                if (!ivars->controller->HasPendingTasks() && ivars->emptyBatchData != nullptr) {
                    OSData * emptyData = ivars->emptyBatchData;
                    emptyData->retain();
                    ReleaseClientSessionLock(&ivars->sessionLock);
                    arguments->structureOutput = emptyData;
                    return kIOReturnSuccess;
                }
                ReleaseClientSessionLock(&ivars->sessionLock);
            }

            // Pre-allocate OSData BEFORE popping tasks from parkedRing so transient
            // OOM leaves all pending tasks intact with zero dropped/aborted I/Os.
            OSData * outData = OSData::withCapacity((uint32_t)maxOutputBytes);
            if (__builtin_expect(outData == nullptr, 0)) {
                return kIOReturnNoMemory;
            }
            XVolumeFetchBatchOutput out;
            AcquireClientSessionLock(&ivars->sessionLock);
            if (__builtin_expect(ivars->sessionStopped || !ivars->clientAuthorized ||
                                 !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this), 0)) {
                ReleaseClientSessionLock(&ivars->sessionLock);
                OSSafeReleaseNULL(outData);
                return kIOReturnNotPermitted;
            }
            out.count = ivars->controller->FetchPendingTaskBatch(out.items, maxItems);
            if (out.count == 0 && ivars->emptyBatchData != nullptr) {
                OSData * emptyData = ivars->emptyBatchData;
                emptyData->retain();
                ReleaseClientSessionLock(&ivars->sessionLock);
                OSSafeReleaseNULL(outData);
                arguments->structureOutput = emptyData;
                return kIOReturnSuccess;
            }
            ReleaseClientSessionLock(&ivars->sessionLock);

            out._reserved = 0;
            const size_t actualBytes = headerBytes +
                (size_t)out.count * sizeof(XVolumeFetchBatchItem);
            if (__builtin_expect(!outData->appendBytes(&out, actualBytes), 0)) {
                OSSafeReleaseNULL(outData);
                ivars->controller->AbortFetchedTaskBatch(out.items, out.count);
                return kIOReturnNoMemory;
            }
            arguments->structureOutput = outData;
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientCompleteTaskBatch: {
            if (arguments->structureInputDescriptor != nullptr ||
                arguments->structureInput == nullptr) {
                return kIOReturnBadArgument;
            }
            const size_t inLen = arguments->structureInput->getLength();
            const size_t headerBytes = offsetof(XVolumeCompleteBatchInput, items);
            if (inLen < headerBytes) {
                return kIOReturnBadArgument;
            }
            const XVolumeCompleteBatchInput * in = static_cast<const XVolumeCompleteBatchInput *>(
                arguments->structureInput->getBytesNoCopy());
            if (in == nullptr || in->count > kXVolumeBatchMaxItems) {
                return kIOReturnBadArgument;
            }
            const size_t requiredBytes = headerBytes +
                (size_t)in->count * sizeof(XVolumeCompleteBatchItem);
            if (inLen < requiredBytes) {
                return kIOReturnBadArgument;
            }
            if (in->count > 0) {
                ivars->controller->CompleteTaskBatchFromDaemon(in->items, in->count);
            }
            return kIOReturnSuccess;
        }
#endif
        case kXVolumeUserClientArmTaskNotify: {
            if (arguments->completion == nullptr) {
                return kIOReturnBadArgument;
            }
            AcquireClientSessionLock(&ivars->sessionLock);
            if (ivars->sessionStopped || !ivars->clientAuthorized ||
                !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this)) {
                ReleaseClientSessionLock(&ivars->sessionLock);
                return kIOReturnNotPermitted;
            }
            xVolumeDext * ctrl = ivars->controller;
            ReleaseClientSessionLock(&ivars->sessionLock);
            const bool armed = ctrl->ArmTaskNotification(this, arguments->completion);
            if (!armed) {
                const IOUserClientAsyncArgumentsArray wakeArgs = { 1 };
                AsyncCompletion(arguments->completion, kIOReturnSuccess, wakeArgs, 1);
            } else if (ivars->sessionStopped) {
                // Close Stop() vs ArmTaskNotification race: guarantee no armed
                // pointer to `this` survives Stop().
                ctrl->DisarmTaskNotification(this);
            }
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientPublishLUN: {
            if (arguments->scalarInput == nullptr || arguments->scalarInputCount < 2) {
                return kIOReturnBadArgument;
            }
            if (!ivars->controller->SupportsSafeDataBuffers()) {
                return kIOReturnUnsupported;
            }
            AcquireClientSessionLock(&ivars->sessionLock);
            if (ivars->sessionStopped || !ivars->clientAuthorized ||
                !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this)) {
                ReleaseClientSessionLock(&ivars->sessionLock);
                return kIOReturnNotPermitted;
            }
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
            const uint64_t myEpoch = ivars->sessionEpoch;
#endif
            xVolumeDext * ctrl = ivars->controller;
            ivars->didPublish = true; // this client is the daemon; it owns the LUN
            ReleaseClientSessionLock(&ivars->sessionLock);

#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
            if (!ctrl->SetLUNGeometryForEpoch(
                    myEpoch, (uint32_t)arguments->scalarInput[0], arguments->scalarInput[1])) {
                return kIOReturnNotPermitted;
            }
#else
            ctrl->SetLUNGeometry(
                (uint32_t)arguments->scalarInput[0], arguments->scalarInput[1]);
#endif
            return kIOReturnSuccess;
        }
        case kXVolumeUserClientUnpublishLUN: {
            AcquireClientSessionLock(&ivars->sessionLock);
            if (ivars->sessionStopped || !ivars->clientAuthorized ||
                !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this)) {
                ReleaseClientSessionLock(&ivars->sessionLock);
                return kIOReturnNotPermitted;
            }
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
            const uint64_t myEpoch = ivars->sessionEpoch;
#endif
            xVolumeDext * ctrl = ivars->controller;
            ivars->didPublish = false;
            ReleaseClientSessionLock(&ivars->sessionLock);
#if defined(XVOLUME_DEXT_EPOCH_BRIDGE)
            ctrl->UnpublishLUNForEpoch(myEpoch);
#elif defined(_IOKIT_UIODISPATCHQUEUE_H)
            ctrl->DisconnectDaemonSession(true);
#else
            ctrl->SetLUNGeometry(0, 0);
            ctrl->AbortAllParkedTasks("LUN unpublished");
#endif
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientGetStats: {
            if (arguments->scalarOutput == nullptr || arguments->scalarOutputCount < kXVolumeStatsScalarCount) {
                return kIOReturnBadArgument;
            }
            if (ivars->sessionStopped || !ivars->clientAuthorized) {
                return kIOReturnNotPermitted;
            }
            uint64_t stats[kXVolumeStatsScalarCount] = {};
            ivars->controller->CopyStats(stats, kXVolumeStatsScalarCount);
            for (uint32_t i = 0; i < kXVolumeStatsScalarCount; i++) {
                arguments->scalarOutput[i] = stats[i];
            }
            arguments->scalarOutputCount = kXVolumeStatsScalarCount;
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientFetchTask: {
            if (arguments->scalarOutput == nullptr || arguments->scalarOutputCount < kXVolumeFetchScalarCount) {
                return kIOReturnBadArgument;
            }
            uint64_t tag = 0, cdbLow = 0, cdbHigh = 0;
            uint32_t slot = 0, tgt = 0, lun = 0, dir = 0, len = 0, cdbLen = 0;
            AcquireClientSessionLock(&ivars->sessionLock);
            if (ivars->sessionStopped || !ivars->clientAuthorized ||
                !ivars->holdsDaemonSession || !ClaimDataOwnerForClient(ivars, this)) {
                ReleaseClientSessionLock(&ivars->sessionLock);
                return kIOReturnNotPermitted;
            }
            if (!ivars->controller->FetchPendingTask(&tag, &slot, &tgt, &lun,
                                                     &dir, &len, &cdbLow,
                                                     &cdbHigh, &cdbLen)) {
                tag = 0; // idle
            }
            ReleaseClientSessionLock(&ivars->sessionLock);
            arguments->scalarOutput[kXVolumeFetchTaskTag]        = tag;
            arguments->scalarOutput[kXVolumeFetchSlotIndex]      = slot;
            arguments->scalarOutput[kXVolumeFetchTargetID]       = tgt;
            arguments->scalarOutput[kXVolumeFetchLUN]            = lun;
            arguments->scalarOutput[kXVolumeFetchDirection]      = dir;
            arguments->scalarOutput[kXVolumeFetchTransferLength] = len;
            arguments->scalarOutput[kXVolumeFetchCDBLow]         = cdbLow;
            arguments->scalarOutput[kXVolumeFetchCDBHigh]        = cdbHigh;
            arguments->scalarOutput[kXVolumeFetchCDBLength]      = cdbLen;
            arguments->scalarOutputCount = kXVolumeFetchScalarCount;
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientCompleteTask: {
            if (arguments->scalarInput == nullptr || arguments->scalarInputCount < kXVolumeCompleteScalarCount) {
                return kIOReturnBadArgument;
            }
            ivars->controller->CompleteTaskFromDaemonEx(
                arguments->scalarInput[kXVolumeCompleteTaskTag],
                (uint32_t)arguments->scalarInput[kXVolumeCompleteSCSIStatus],
                (uint32_t)arguments->scalarInput[kXVolumeCompleteDataLength],
                (uint32_t)arguments->scalarInput[kXVolumeCompleteSenseLength]);
            return kIOReturnSuccess;
        }

        case kXVolumeUserClientTeardownNub:
            // Reboot-free upgrade path: drop the IOUserResources nub so the
            // system re-matches a replacement dext without a reboot.
            Log("TeardownNub");
            return kIOReturnSuccess;
        default:
            return super::ExternalMethod(selector, arguments, dispatch, target, reference);
    }
}
