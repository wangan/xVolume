#ifndef XVOLUME_TASK_DATA_BUFFER_LIFETIME_H
#define XVOLUME_TASK_DATA_BUFFER_LIFETIME_H

#include <stdint.h>
#include "../Shared/xVolumeUserClientShared.h"

#ifdef XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE
static_assert(XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE >= 512 &&
              XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE <= kXVolumeSlotPayloadBytes &&
              (XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE % 512) == 0,
              "XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE must be a multiple of 512 in 512..65536");
#endif

#ifdef XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE
static_assert(XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE >= 1 &&
              XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE <= 16384 &&
              (XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE & (XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE - 1)) == 0,
              "XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE must be a power of two in 1..16384");
#endif

#ifdef XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE
static_assert(XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE >= 1 &&
              XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE <= 16384 &&
              (XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE & (XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE - 1)) == 0,
              "XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE must be a power of two in 1..16384");
#endif

#ifdef XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE
static_assert(XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE >= 1 &&
              XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE <= 256,
              "XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE must be in 1..256");
#endif

struct XVolumeControllerTransferLimits
{
    uint32_t maxSegmentCount;
    uint32_t maxSegmentBytes;
    uint32_t maxTransferBytes;
    uint32_t dmaAlignmentBytes;
    uint32_t minSegmentAlignmentBytes;
    uint64_t hbaDataAlignmentMask;
};

// Selects consistent controller constraints, IODMACommand specification, and
// SBC VPD 0xB0 ceiling based on whether DriverKit 27.3+ Software I/O is active.
inline XVolumeControllerTransferLimits
SelectControllerTransferLimits(bool softwareIOEnabled)
{
    uint32_t maxSegCount = softwareIOEnabled
        ? (uint32_t)kXVolumeSoftwareIOMaxSegmentCount
        : (uint32_t)kXVolumePre27_3SafeMaxSegmentCount;
    uint32_t maxSeg = softwareIOEnabled
        ? (uint32_t)kXVolumeMaxSegmentByteCount
        : (uint32_t)kXVolumePre27_3SafeMaxSegmentByteCount;
    uint32_t dmaAlign = softwareIOEnabled
        ? (uint32_t)kXVolumeSoftwareIODMAAlignmentBytes
        : (uint32_t)kXVolumePre27_3SafeDMAAlignmentBytes;
    uint32_t minSegAlign = softwareIOEnabled
        ? (uint32_t)kXVolumeSoftwareIOMinSegmentAlignmentBytes
        : (uint32_t)kXVolumePre27_3SafeMinSegmentAlignmentBytes;

#ifdef XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE
    maxSegCount = (uint32_t)XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE;
#endif
#ifdef XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE
    maxSeg = (uint32_t)XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE;
#endif
#ifdef XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE
    dmaAlign = (uint32_t)XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE;
#endif
#ifdef XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE
    minSegAlign = (uint32_t)XVOLUME_MIN_SEGMENT_ALIGNMENT_BYTES_OVERRIDE;
#endif

    XVolumeControllerTransferLimits out = {};
    out.maxSegmentCount          = maxSegCount;
    out.maxSegmentBytes          = maxSeg;
    out.maxTransferBytes         = maxSeg; // global per-task cap (IOMaximumByteCountRead/Write & UserGetDMASpecification)
    out.dmaAlignmentBytes        = dmaAlign;
    out.minSegmentAlignmentBytes = minSegAlign;
    out.hbaDataAlignmentMask     = kXVolumeHBADataAlignmentMask;
    return out;
}

inline uint32_t
ComputeVPDBlockLimitsMaxBlocks(uint32_t effectiveMaxTransferBytes, uint32_t blockSize)
{
    const uint32_t bs = blockSize > 0 ? blockSize : 4096u;
    const uint32_t maxBlocks = effectiveMaxTransferBytes / bs;
    return maxBlocks > 0 ? maxBlocks : 1u;
}

// A task's imported descriptor must remain valid through framework completion.
// Clear the slot's owning pointer before the callback (which can re-enter the
// controller), but retire the descriptor only after the callback returns. The
// same rule applies to normal, rejected, inline and watchdog completions.
template <typename Buffer, typename Completion>
inline void CompleteAndReleaseTaskBuffer(Buffer *& buffer, Completion complete)
{
    Buffer * owned = buffer;
    buffer = nullptr;
    complete();
    if (owned != nullptr) owned->release();
}

#endif
