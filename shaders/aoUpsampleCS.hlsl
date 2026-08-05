// Joint (depth-aware) bilateral upsample of the half-resolution AO buffer to full resolution.
//
// Why: SSAO/HBAO write rtAO at HALF the internal resolution. Every consumer then samples it
// once with bilinear filtering at the full-res screen UV, so the AO term has a hard 2x2-pixel
// granularity — on flat surfaces (plaster walls, roads) that reads as a field of small dots
// that stick to the surface, and shadow silhouettes get stair-stepped edges. HBAO additionally
// has NO denoise at all (SSAO at least gets Postprocess_Blur_Bilateral), so single-texel
// outliers survive straight into lighting.
//
// This pass runs one thread per FULL-res pixel and gathers the 2x2 half-res AO neighbourhood
// with bilinear weights multiplied by a gaussian on the view-space depth difference (classic
// joint bilateral upsample). Result: per-pixel AO at full resolution, smooth on flat areas,
// no bleeding across depth discontinuities (wall/sky, wall/terrain silhouettes).
//
// Inputs:
//   t0 = half-res AO (rtAO)
//   t1 = full-res linear depth (rtLinearDepth mip0 view), stored as metres * z_far_rcp
//   t2 = half-res linear depth (rtLinearDepth mip1 view), same encoding
// Output:
//   u0 = full-res AO (rtAO_Full, R8_UNORM)
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"

PUSHCONSTANT(postprocess, PostProcess);

Texture2D<float> input_ao : register(t0);
Texture2D<float> input_lineardepth_full : register(t1);
Texture2D<float> input_lineardepth_half : register(t2);

RWTexture2D<unorm float> output_ao : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint2 pixel = DTid.xy;
	if (pixel.x >= postprocess.resolution.x || pixel.y >= postprocess.resolution.y)
		return;

	const float zfar = GetCamera().z_far;
	const float d0 = input_lineardepth_full[pixel] * zfar; // view-space metres

	uint2 halfres;
	input_ao.GetDimensions(halfres.x, halfres.y);

	// Full-res pixel center mapped into half-res texel space:
	const float2 hpos = (float2(pixel) + 0.5f) * (float2(halfres) / float2(postprocess.resolution.xy)) - 0.5f;
	const int2 base = int2(floor(hpos));
	const float2 f = hpos - float2(base);

	// Depth tolerance in metres: small near the camera (crisp contact edges), growing with
	// distance so far surfaces don't speckle from depth-pyramid quantization.
	const float tol = max(0.25f, d0 * 0.02f);

	float aosum = 0.0f;
	float wsum = 0.0f;
	[unroll]
	for (int y = 0; y <= 1; ++y)
	{
		[unroll]
		for (int x = 0; x <= 1; ++x)
		{
			const int2 hp = clamp(base + int2(x, y), int2(0, 0), int2(halfres) - int2(1, 1));
			const float hd = input_lineardepth_half[hp] * zfar;

			const float bw = (x == 0 ? 1.0f - f.x : f.x) * (y == 0 ? 1.0f - f.y : f.y);
			const float dd = (d0 - hd) / tol;
			const float w = bw * exp(-0.5f * dd * dd);

			aosum += w * input_ao[hp];
			wsum += w;
		}
	}

	// wsum==0 can only happen if every tap was rejected by depth (thin silhouette) — fall back
	// to unoccluded rather than leaking a black dot.
	output_ao[pixel] = wsum > 1e-6f ? saturate(aosum / wsum) : 1.0f;
}
