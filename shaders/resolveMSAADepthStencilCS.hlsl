#include "globals.hlsli"
// Resolve MSAA depth buffer to a non MSAA texture
// MODIFY (socrep perf): SINGLE_SAMPLE permutation = plain copy of a non-MSAA depth buffer, used by
// the planar reflection when it runs without MSAA (RenderPath3D::reflectionSampleCount = 1).

#ifdef SINGLE_SAMPLE
Texture2D<float> input : register(t0);
#else
Texture2DMS<float> input : register(t0);
#endif // SINGLE_SAMPLE

RWTexture2D<float> output : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 dispatchThreadId : SV_DispatchThreadID)
{
	uint2 dim;
#ifdef SINGLE_SAMPLE
	input.GetDimensions(dim.x, dim.y);
	if (dispatchThreadId.x >= dim.x || dispatchThreadId.y >= dim.y)
	{
		return;
	}
	output[dispatchThreadId.xy] = input[dispatchThreadId.xy];
#else
	uint sampleCount;
	input.GetDimensions(dim.x, dim.y, sampleCount);
	if (dispatchThreadId.x > dim.x || dispatchThreadId.y > dim.y)
	{
		return;
	}

	float result = 0;
	for (uint i = 0; i < sampleCount; ++i)
	{
		result = max(result, input.Load(dispatchThreadId.xy, i).r);
	}

	output[dispatchThreadId.xy] = result;
#endif // SINGLE_SAMPLE
}
