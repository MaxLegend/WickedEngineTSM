// Copies depthBuffer_Main (the real hardware depth buffer, which the custom CDLOD terrain's
// own Z-prepass callback writes correctly) into a plain SHADER_RESOURCE/UNORDERED_ACCESS
// texture. depthBuffer_Main itself has no cross-queue reader — it is only ever touched by
// graphics-queue passes — so this snapshot is what lets the (compute-queue) visibility/AO
// pipeline see the terrain's depth without adding a new cross-queue dependency on the shared
// depth-stencil resource itself.
//
// Pipeline stage: Compute Shader. Dispatched on the GRAPHICS queue, inside the Z-prepass
// command list, immediately after the terrain Z-prepass render pass ends (still same-queue,
// so the DEPTHSTENCIL -> SHADER_RESOURCE -> DEPTHSTENCIL round-trip on depthBuffer_Main never
// needs to be synchronized against any other queue).
#include "globals.hlsli"

Texture2D<float> input_depth : register(t0);
RWTexture2D<float> output_snapshot : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	uint2 dim;
	input_depth.GetDimensions(dim.x, dim.y);
	if (DTid.x >= dim.x || DTid.y >= dim.y)
		return;

	output_snapshot[DTid.xy] = input_depth.Load(int3(DTid.xy, 0));
}
