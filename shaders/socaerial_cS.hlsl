// =============================================================================
// socaerial_cS.hlsl — PIPELINE STAGE: COMPUTE (post-process, Stage::BeforeTonemap).
//
// AERIAL PERSPECTIVE of the WHOLE frame (socrep 2026-11-08, socrep::gfx::AerialPerspective).
// The air between the camera and every opaque/water pixel — terrain, water, roads, buildings,
// mesh trees and billboards alike — from the depth buffer, so they all fade on ONE curve.
// (First version was billboards-only: the forest turned blue-grey while the ground between the
// trees stayed crisp, which no real atmosphere does.)
//
// Per colour channel c (Beer-Lambert through an exponential-height atmosphere):
//     tau_c = extinction_c * distance * meanDensity(cameraY, pointY)
//     T_c   = max(exp(-tau_c), 1 - maxAmount)
//     out   = desaturate(scene, desaturation * (1 - mean T)) * T + airlight * (1 - T)
// Blue is extinguished most, so far land goes blue-grey first and keeps its red last. Airlight =
// the horizon-lifted sky-view LUT tap the horizon haze uses (socrepHazeHF), i.e. the sky actually
// behind the pixel at this time of day (dark at night, warm at dusk), in the same HDR units the
// surface shaders wrote. Runs on scene-referred linear HDR, after TAA, before bloom / exposure /
// tone curve. Sky pixels (reversed-Z depth 0) are left alone: the sky already IS the airlight.
//
// Bindings = wi::renderer::Postprocess_Custom: input SRV t0, output UAV u0, PostProcess push
// constants, and t1 = the POST-SCENE depth snapshot (rtPostprocessDepth, copied from
// depthBuffer_Main AFTER transparents). The camera depth (texture_depth_index = depthBuffer_Copy)
// is a Z-prepass resolve: it contains the prepass objects + the terrain patch, but NOT the main
// colour pass — so a far-forest billboard crown against the sky read as sky (depth 0) and the
// pass skipped it, leaving exactly the crowns on the horizon without haze (2026-11-10 fix).
// Raw reversed-Z, 0 = sky, same convention the camera depth used. Parameters (AerialPerspective.cpp
// packs them, all 8 slots used):
//   params0.xyz = extinction RGB (1/m)      params0.w = 1 / scale height (1/m), 0 = uniform
//   params1.x   = floor Y (m)               params1.y = airlight gain
//   params1.z   = desaturation              params1.w = maxAmount (cap on 1 - T); NEGATIVE = debug
//                                                       view (pixel = 1 - T per channel)
// =============================================================================
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"
#include "socrepHazeHF.hlsli"   // SocrepHazeSkyColor

PUSHCONSTANT(postprocess, PostProcess);

Texture2D<float4>   input  : register(t0);
Texture2D<float4>   scene_depth : register(t1);   // post-scene depth snapshot (black = none)
RWTexture2D<float4> output : register(u0);

#define ap_extinction   postprocess.params0.xyz
#define ap_invScaleH    postprocess.params0.w
#define ap_floorY       postprocess.params1.x
#define ap_gain         postprocess.params1.y
#define ap_desaturation postprocess.params1.z
#define ap_maxAmountRaw postprocess.params1.w

// Mean relative density along the ray between two heights of rho(y) = exp(-(y - floorY) / H):
// (exp(-a) - exp(-b)) / (b - a), a, b = heights / H. Level rays (a ~ b) take the midpoint value.
float MeanDensity(float y0, float y1)
{
	[branch]
	if (ap_invScaleH <= 0.0f)
		return 1.0f;
	const float a = max(y0 - ap_floorY, 0.0f) * ap_invScaleH;
	const float b = max(y1 - ap_floorY, 0.0f) * ap_invScaleH;
	const float d = b - a;
	return (abs(d) < 1e-3f) ? exp(-0.5f * (a + b)) : (exp(-a) - exp(-b)) / d;
}

[numthreads(POSTPROCESS_BLOCKSIZE, POSTPROCESS_BLOCKSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (DTid.x >= postprocess.resolution.x || DTid.y >= postprocess.resolution.y)
		return;

	float4 c = input[DTid.xy];

	const float2 uv = (DTid.xy + 0.5f) * postprocess.resolution_rcp;
	const float depth = scene_depth.SampleLevel(sampler_point_clamp, uv, 0).r;
	[branch]
	if (depth <= 0.0f)   // reversed-Z far plane = sky (also the black "no snapshot" fallback)
	{
		output[DTid.xy] = c;
		return;
	}

	const float3 cameraPos = GetCamera().position;
	const float3 P = reconstruct_position(uv, depth);
	const float3 toP = P - cameraPos;
	const float distance = length(toP);

	const bool debugView = ap_maxAmountRaw < 0.0f;
	const float maxAmount = abs(ap_maxAmountRaw);
	const float3 tau = ap_extinction * (distance * MeanDensity(cameraPos.y, P.y));
	const float3 T = max(exp(-tau), (float3)(1.0f - maxAmount));

	// Near field: the air does nothing visible — skip the sky tap (most of a city view).
	[branch]
	if (!debugView && T.b > 0.998f)
	{
		output[DTid.xy] = c;
		return;
	}
	[branch]
	if (debugView)
	{
		output[DTid.xy] = float4(1.0f - T, c.a);
		return;
	}

	const float meanLoss = 1.0f - (T.r + T.g + T.b) * (1.0f / 3.0f);
	float3 rgb = max(c.rgb, 0.0f);
	const float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
	rgb = lerp(rgb, (float3)luma, saturate(ap_desaturation * meanLoss));

	const float3 airlight = (float3)SocrepHazeSkyColor(toP / max(distance, 1e-4f), GetScene().horizon_haze.color) * ap_gain;
	c.rgb = rgb * T + airlight * (1.0f - T);
	output[DTid.xy] = c;
}
