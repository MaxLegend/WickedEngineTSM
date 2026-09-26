#include "globals.hlsli"
#include "ShaderInterop_Renderer.h"
#include "ShaderInterop_SocVT.h"

// COMPUTE stage — SurfaceTerrain virtual texture, feedback reduction + allocation append in one
// pass (replaces virtualTextureTileRequestsCS + virtualTextureTileAllocateCS for SurfaceTerrain).
// See ShaderInterop_SocVT.h for why the full-pyramid allocation scan is no longer needed.

PUSHCONSTANT(push, SocVTTileRequestsPush);

// Wave-aggregated append: one counter atomic per wave instead of one per appending lane.
// Must be reached in wave-uniform control flow by every lane that may append (inactive lanes —
// out-of-range threads that returned early — simply do not participate).
void AppendAllocation(RWByteAddressBuffer allocationBuffer, bool want, uint packed)
{
	const uint count = WaveActiveCountBits(want);
	if (count == 0)
		return;
	uint base = 0;
	if (WaveIsFirstLane())
		allocationBuffer.InterlockedAdd(0, count, base);
	base = WaveReadLaneFirst(base);
	if (want)
	{
		const uint index = base + WavePrefixCountBits(want);
		if (index < push.allocationCapacity)
			allocationBuffer.Store((1 + index) * sizeof(uint), packed);
	}
}

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (DTid.x >= push.width / 2 || DTid.y >= push.height / 2)
		return;

	RWTexture2D<uint> feedbackTexture = bindless_rwtextures_uint[descriptor_index(push.feedbackTextureRW)]; // read only, kept in UAV state intentionally
	RWByteAddressBuffer requestBuffer = bindless_rwbuffers[descriptor_index(push.requestBufferRW)];
	RWByteAddressBuffer allocationBuffer = bindless_rwbuffers[descriptor_index(push.allocationBufferRW)];

	uint page_count = 0;
	uint lod_offsets[SVT_MAX_LOD_COUNT];
	for (uint i = 0; i < push.lodCount; ++i)
	{
		lod_offsets[i] = page_count;
		page_count += max(1u, push.width >> i) * max(1u, push.height >> i);
	}

	// The LAST lod is the packed-mip level: allocated once on the CPU at init, never requested.
	const uint lastAllocLod = push.lodCount >= 2 ? push.lodCount - 2 : 0;

	const uint4 page_requests = uint4(
		feedbackTexture[DTid.xy * 2 + uint2(0, 0)],
		feedbackTexture[DTid.xy * 2 + uint2(1, 0)],
		feedbackTexture[DTid.xy * 2 + uint2(0, 1)],
		feedbackTexture[DTid.xy * 2 + uint2(1, 1)]
	);
	const uint x = DTid.x * 2;
	const uint y = DTid.y * 2;

	// LOD 0: one page per feedback texel, owned by this thread (no request-buffer traffic at all —
	// the old per-page Store existed only for the scan to read back).
	if (push.lodCount >= 2)
	{
		AppendAllocation(allocationBuffer, page_requests.x == 0, SVT_PackAllocationRequest(x + 0, y + 0, 0));
		AppendAllocation(allocationBuffer, page_requests.y == 0, SVT_PackAllocationRequest(x + 1, y + 0, 0));
		AppendAllocation(allocationBuffer, page_requests.z == 0, SVT_PackAllocationRequest(x + 0, y + 1, 0));
		AppendAllocation(allocationBuffer, page_requests.w == 0, SVT_PackAllocationRequest(x + 1, y + 1, 0));
	}

	const uint page_request = min(page_requests.x, min(page_requests.y, min(page_requests.z, page_requests.w)));

	// LOD 1: one page per thread (the 2x2 feedback block), owned by this thread.
	if (lastAllocLod >= 1)
		AppendAllocation(allocationBuffer, page_request <= 1, SVT_PackAllocationRequest(DTid.x, DTid.y, 1));

	// LOD 2 .. lastAllocLod: shared pages → per-page InterlockedMin in the request buffer. A request
	// >= lodCount means "nothing requested" and can never matter for min(); a wave whose lanes all
	// target one parent page reduces in-wave and issues a single atomic.
	const bool has_request = page_request < push.lodCount;
	if (!WaveActiveAnyTrue(has_request))
		return;

	for (uint lod = 2; lod <= lastAllocLod; ++lod)
	{
		const uint l_x = x >> lod;
		const uint l_y = y >> lod;
		const uint l_width = max(1u, push.width >> lod);
		const uint l_index = lod_offsets[lod] + l_x + l_y * l_width;

		uint request = 0xFFFFFFFFu;    // value this lane pushed into the atomic (none = never crosses)
		uint original = 0xFFFFFFFFu;
		if (WaveActiveAllEqual(l_index))
		{
			const uint wave_request = WaveActiveMin(page_request); // "none" lanes are >= lodCount
			if (WaveIsFirstLane() && wave_request < push.lodCount)
			{
				request = wave_request;
				requestBuffer.InterlockedMin(l_index * sizeof(uint), wave_request, original);
			}
		}
		else if (has_request)
		{
			request = page_request;
			requestBuffer.InterlockedMin(l_index * sizeof(uint), page_request, original);
		}

		// Exactly one atomic takes the page from "> lod" (not allocatable) to "<= lod".
		const bool crossed = request <= lod && original > lod;
		AppendAllocation(allocationBuffer, crossed, SVT_PackAllocationRequest(l_x, l_y, lod));
	}
}
