#include "globals.hlsli"
#include "ShaderInterop_Renderer.h"

PUSHCONSTANT(push, VirtualTextureTileAllocatePush);

[numthreads(64, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint groupIndex : SV_GroupIndex)
{
	if (DTid.x >= push.threadCount)
		return;

	Buffer<uint> pageBuffer = bindless_buffers_uint[descriptor_index(push.pageBufferRO)];
	RWByteAddressBuffer requestBuffer = bindless_rwbuffers[descriptor_index(push.requestBufferRW)];
	RWByteAddressBuffer allocationBuffer = bindless_rwbuffers[descriptor_index(push.allocationBufferRW)];

	uint page_count = 0;
	// Sized for SVT_MAX_LOD_COUNT, not 10: a virtual image wider than 256 tiles needs more mips
	// (1024 tiles/side = 12 lods incl. the packed level, 4096 = 14). See SVT_MAX_LOD_COUNT for the ceiling.
	uint lod_offsets[SVT_MAX_LOD_COUNT];
	for (uint i = 0; i < push.lodCount; ++i)
	{
		const uint l_width = max(1u, push.width >> i);
		const uint l_height = max(1u, push.height >> i);
		lod_offsets[i] = page_count;
		page_count += l_width * l_height;
	}

	uint lod = 1;
	for (; lod < push.lodCount; ++lod) // this should be small loop to look up which lod we are processing
	{
		if (lod_offsets[lod] > DTid.x)
			break;
	}
	lod--;

	// The LAST lod is the packed-mip level: it is allocated once on the CPU at init time and must
	// never be requested through this path. Was a hard "lod >= 9", i.e. a 10-lod assumption baked
	// into the shader; keyed off lodCount it holds for any virtual image size.
	if (lod + 1 >= push.lodCount)
		return;

	const uint page = pageBuffer[DTid.x];
	const uint requestMinLod = requestBuffer.Load(DTid.x * sizeof(uint));

	const uint l_width = max(1u, push.width >> lod);
	const uint l_index = DTid.x - lod_offsets[lod];
	const uint x = l_index % l_width;
	const uint y = l_index / l_width;

	if (requestMinLod <= lod)
	{
		// Allocation request:
		uint allocationIndex = 0;
		allocationBuffer.InterlockedAdd(0, 1, allocationIndex);
		// Virtual tile coordinate + lod, packed into one uint (see SVT_PackAllocationRequest).
		// Was 8 bits per axis, which capped the virtual image at 256 tiles/side (65536 texels) —
		// the single hardest limit on virtual-texture texel density. 12 bits per axis lifts that
		// to 4096 tiles/side and reuses the low byte, which the old layout left empty.
		allocationBuffer.Store((1 + allocationIndex) * sizeof(uint), SVT_PackAllocationRequest(x, y, lod));
	}
}
