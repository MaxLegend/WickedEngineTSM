#ifndef WI_SHADERINTEROP_SOCVT_H
#define WI_SHADERINTEROP_SOCVT_H
#include "ShaderInterop.h"

// =============================================================================
// COMPACT VT TILE REQUESTS (socrep 2026-09-26) — socvtTileRequestsCS.
//
// SurfaceTerrain's virtual texture used two passes to turn the feedback map into the allocation
// list the CPU reads back: virtualTextureTileRequestsCS reduced feedback into a per-page request
// buffer (one entry per page of the WHOLE pyramid, 5.6 M pages at 2048 tiles/side), then
// virtualTextureTileAllocateCS scanned every one of those pages to append the few hundred that
// were requested — 0.29 ms of GPU per VT cycle (RenderDoc, slopes orbit) spent reading 22 MB to
// find ~200 entries.
//
// This single pass appends a page to the allocation list AT THE MOMENT its request crosses the
// allocation threshold, which makes the scan unnecessary:
//   - lod 0 / lod 1: each page is owned by exactly one thread → append when request <= lod;
//   - lod >= 2: the per-page InterlockedMin returns the ORIGINAL value, and the value only ever
//     decreases, so exactly one atomic moves it from "> lod" to "<= lod" — that thread appends.
// Same set as the scan (the allocator's condition was `requestMinLod <= lod`, packed level
// excluded), different order. The engine's own two shaders are left untouched (wiTerrain).
//
// Push constants (28 bytes, limit 48).
// =============================================================================

struct SocVTTileRequestsPush
{
	uint lodCount;
	uint width;               // feedback map (= lod-0 page grid) width
	uint height;
	int  feedbackTextureRW;
	int  requestBufferRW;     // per-page InterlockedMin scratch; only lods >= 2 are used now
	int  allocationBufferRW;  // [0] = counter, [1..] = SVT_PackAllocationRequest entries
	uint allocationCapacity;  // entries after the counter; appends past it are dropped
};

#endif // WI_SHADERINTEROP_SOCVT_H
