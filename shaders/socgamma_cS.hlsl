// =============================================================================
// socgamma_cS.hlsl — PIPELINE STAGE: COMPUTE (post-process).
//
// Display gamma for SocialistRepublic. Registered by socrep::gfx::DisplayGamma
// into RenderPath3D::custom_post_processes at Stage::AfterTonemap, i.e. on the
// finished DISPLAY-SPACE image (after tonemapCS applied exposure / tone curve /
// sRGB encode / contrast / brightness / saturation). A plain power curve on the
// encoded value is exactly what a monitor "gamma" slider means: gamma > 1
// lifts the mid-tones, gamma < 1 sinks them, black and white stay put.
//
// Why a custom pass: tonemapCS' push constants are full (48 bytes) and the
// engine is linked as a prebuilt .lib, so adding a gamma term to the engine's
// tonemap would need an engine rebuild. This pass costs one read + one write
// per pixel and is NOT registered at all while gamma == 1.0 (see DisplayGamma).
//
// Bindings match wi::renderer::Postprocess_Custom: input SRV at t0, output UAV
// at u0, PostProcess push constants (resolution / resolution_rcp / params0).
// =============================================================================
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"

PUSHCONSTANT(postprocess, PostProcess);

Texture2D<float4>   input  : register(t0);
RWTexture2D<float4> output : register(u0);

// params0.x = 1 / gamma (precomputed on the CPU so the shader does one pow)
#define gamma_inv postprocess.params0.x

[numthreads(POSTPROCESS_BLOCKSIZE, POSTPROCESS_BLOCKSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (DTid.x >= postprocess.resolution.x || DTid.y >= postprocess.resolution.y)
		return;

	float4 c = input[DTid.xy];
	c.rgb = pow(saturate(c.rgb), gamma_inv);
	output[DTid.xy] = c;
}
