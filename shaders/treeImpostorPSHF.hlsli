#ifndef SOCREP_TREE_IMPOSTOR_PS_HF
#define SOCREP_TREE_IMPOSTOR_PS_HF
// =============================================================================
// treeImpostorPSHF.hlsli — PIXEL-stage pieces shared by the far-forest billboard passes (socrep
// 2026-11-04): the depth pre-pass (treeImpostor_depthPS) and the shading pass (treeImpostor_pS).
//
// Both passes MUST discard exactly the same pixels: the shading pass runs with depth test
// GREATER_EQUAL and no depth write, so it shades only the billboard texel that won the depth
// pre-pass — overlapping billboards no longer run the full lighting once per layer.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_TreeImpostor.h"

PUSHCONSTANT(push, TreeImpostorPushConstants);

Texture2DArray<float4> g_impostorAlbedo : register(t12);
Texture2DArray<float4> g_impostorNormal : register(t13);

struct PSInput
{
	float4 pos      : SV_POSITION;
	float3 worldPos : TEXCOORD0;
	float2 uv       : TEXCOORD1;
	nointerpolation uint4  slices  : TEXCOORD2;
	nointerpolation float4 params  : TEXCOORD3;   // x = azimuth t, y = elevation t, z = fade
	nointerpolation float2 yawSC   : TEXCOORD4;
	nointerpolation float3 tint    : TEXCOORD5;
	nointerpolation float3 plantColor : TEXCOORD6;
};

// Bilinear over (azimuth x elevation) when blending is on, nearest slice otherwise.
// Nearest keeps the silhouette crisp but pops on camera orbit; blending trades that
// for a slight ghost at the halfway angle, which is invisible at impostor distances.
float4 SampleImpostor(Texture2DArray<float4> atlas, float2 uv, uint4 slices, float2 t)
{
	[branch]
	if ((push.flags & TREE_IMPOSTOR_FLAG_BLEND_SLICES) == 0)
	{
		const uint nearest = (t.y < 0.5f)
			? ((t.x < 0.5f) ? slices.x : slices.y)
			: ((t.x < 0.5f) ? slices.z : slices.w);
		return atlas.Sample(sampler_linear_clamp, float3(uv, (float)nearest));
	}

	const float4 s00 = atlas.Sample(sampler_linear_clamp, float3(uv, (float)slices.x));
	const float4 s10 = atlas.Sample(sampler_linear_clamp, float3(uv, (float)slices.y));
	const float4 s01 = atlas.Sample(sampler_linear_clamp, float3(uv, (float)slices.z));
	const float4 s11 = atlas.Sample(sampler_linear_clamp, float3(uv, (float)slices.w));
	return lerp(lerp(s00, s10, t.x), lerp(s01, s11, t.x), t.y);
}

// The coverage test of both passes: distance cross-dissolve against the mesh LOD (complement of
// objectHF's dither) + the alpha cut. Returns the albedo sample for the shading pass.
float4 ImpostorCoverage(PSInput input)
{
	const float fade = input.params.z;
	clip(fade - (float)dither(input.pos.xy) - 1e-4f);

	const float4 albedoSample = SampleImpostor(g_impostorAlbedo, input.uv, input.slices, input.params.xy);
	clip(albedoSample.a - push.alphaRef);
	return albedoSample;
}

#endif // SOCREP_TREE_IMPOSTOR_PS_HF
