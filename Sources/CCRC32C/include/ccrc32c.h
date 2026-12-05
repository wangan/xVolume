#ifndef XVOLUME_CCRC32C_H
#define XVOLUME_CCRC32C_H

#include <stddef.h>
#include <stdint.h>

/// CRC-32C (Castagnoli, reflected, poly 0x82F63B78) over `len` bytes.
///
/// Takes and returns the *running* CRC with no initial or final XOR, so calls
/// chain: start from 0xFFFFFFFF and XOR the result with 0xFFFFFFFF at the end.
/// That is what lets a digest be computed across several buffers without
/// copying them into one.
///
/// Uses the CRC32C instruction on arm64 (with NEON PMULL folding on Apple
/// Silicon / ARMv8 Crypto) and x86-64 (SSE4.2), falling back to a portable
/// slice-by-8 table elsewhere. All paths produce identical values; the RFC 7143
/// golden vectors in CRC32CTests cover this.
uint32_t xvolume_crc32c(uint32_t crc, const void *data, size_t len);

/// Fused copy-and-CRC32C over `len` non-overlapping bytes from `src` to `dst`.
/// Equivalent to `memcpy(dst, src, len); return xvolume_crc32c(crc, src, len);`
/// while reading `src` into registers only once on ARM64 NEON PMULL platforms.
uint32_t xvolume_memcpy_crc32c(uint32_t crc, void * __restrict dst, const void * __restrict src, size_t len);

#endif /* XVOLUME_CCRC32C_H */
