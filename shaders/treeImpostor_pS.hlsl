// =============================================================================
// treeImpostor_pS.hlsl — PIXEL stage of the far-forest billboards (socrep).
//
// Samples the baked atlas (albedo + local-space normal), rotates the normal by the
// plant's yaw and runs the SAME lighting path the custom terrain uses
// (shadingHF: TiledLighting -> ApplyLighting -> ApplyFog), so a distant forest sits
// under the same sun, shadow cascades, ambient and fog as the mesh trees it replaces.
//
// The distance cross-dissolve is the COMPLEMENT of the engine's mesh fade-out:
// objectHF discards a mesh pixel when dither(pixel) < fadeProgress, so an impostor
// pixel is kept exactly there and the two never draw the same texel twice.
// =============================================================================

#include "globals.hlsli"
#include "shadingHF.hlsli"   // TiledLighting, GetFlatTileIndex, ApplyLighting, ApplyFog
#include "ShaderInterop_TreeImpostor.h"
#include "socrepWetnessHF.hlsli"
#include "socrepSnowHF.hlsli"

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

float4 main(PSInput input) : SV_TARGET
{
	// Distance cross-dissolve against the mesh LOD (complement of objectHF's dither).
	const float fade = input.params.z;
	clip(fade - (float)dither(input.pos.xy) - 1e-4f);

	const float4 albedoSample = SampleImpostor(g_impostorAlbedo, input.uv, input.slices, input.params.xy);
	clip(albedoSample.a - push.alphaRef);

	ShaderCamera camera = GetCamera();

	const float3 V = normalize(camera.position - input.worldPos);

	// Baked normal is in prefab-local space -> rotate by the plant yaw.
	const float4 normalSample = SampleImpostor(g_impostorNormal, input.uv, input.slices, input.params.xy);
	float3 nLocal = normalSample.xyz * 2.0f - 1.0f;
	const float nLen = length(nLocal);
	nLocal = nLen > 1e-3f ? nLocal / nLen : float3(0, 1, 0);

	const float sy = input.yawSC.x;
	const float cy = input.yawSC.y;
	float3 N = float3(cy * nLocal.x + sy * nLocal.z, nLocal.y, -sy * nLocal.x + cy * nLocal.z);

	// Two-sided foliage: the capture keeps the FRONTMOST card, whose offline-blended
	// spherical normal already points outward, so this only rescues the odd texel.
	// NOTE (do not "soften" this again): an earlier version bent every normal 35 %
	// toward +Y afterwards. That single line is what made the far forest a flat sheet
	// of bright green — every texel ended up facing the sky, so every texel got peak
	// ambient and near-peak NdotL under a high sun, while the mesh trees next to them
	// kept the per-leaf variation the spherical normals were baked for.
	if (dot(N, V) < 0)
	{
		N = -N;
	}

	// --- crown occlusion ----------------------------------------------------
	// The other half of the "pasted on" look: a mesh tree still gets SSAO and cascade
	// self-shadowing over its crown, an impostor gets neither, so its core is lit as
	// brightly as its silhouette. Two terms straight off the tile UV, which is a square
	// centred on the plant's bounding sphere:
	//   height — the top of the crown sees the open sky, the base (trunk, lower
	//            branches, the underside of the canopy) is shaded by everything above it;
	//   rim    — the outer edge of the canopy is one leaf thick, the middle is not.
	// The 1.8 on the rim is because the canopy only spans about half the tile width:
	// the sphere fit is driven by the plant's HEIGHT, not its girth.
	const float height = saturate(1.0f - input.uv.y);                 // uv.y grows DOWN
	const float rim    = saturate(abs(input.uv.x * 2.0f - 1.0f) * 1.8f);
	const float openness = saturate(height * 0.7f + rim * 0.4f);
	const float crownAO = lerp(push.occlusion, 1.0f, openness);

	Surface surf;
	surf.init();
	surf.P         = input.worldPos;
	surf.N         = N;
	surf.V         = V;
	// FOLIAGE RECOLOR: the per-plant colour (ground colour) paints LEAVES only — normal.a is the
	// baked foliage mask (1 leaf, 0 bark; 1 for every species without the recolour sentinels, so
	// those keep the old "tint everything" behaviour). Same split objectHF makes on the mesh tree.
	const float3 plantColor = lerp(float3(1, 1, 1), input.plantColor, saturate(normalSample.a));
	surf.albedo    = (half3)(albedoSample.rgb * push.brightness * input.tint * plantColor);
	surf.f0        = (half3)0.04f;   // foliage is dielectric
	surf.roughness = (half)0.80f;
	surf.occlusion = (half)crownAO;
	surf.pixel     = uint2(input.pos.xy);
	surf.screenUV  = input.pos.xy * camera.internal_resolution_rcp;

	// Rain darkening, same contract as every other socrep surface.
	surf.albedo *= (half)lerp(1.0f, GetScene().rain_wetness.darken, GetRainWetness(N));

	// GLOBAL SNOW (socrep): impostors stand in for the SAME trees the near field draws through
	// objectHF, so they must whiten on the same curve — otherwise winter would show a hard ring
	// of green crowns at the impostor distance. The billboard normal is already the crown normal,
	// so there is no separate flat normal to blend toward here.
	{
		const float3 snowN = (float3)N;
		float3 snowAlbedo = (float3)surf.albedo;
		float snowRough = (float)surf.roughness;
		float3 outN = snowN;
		ApplyGlobalSnow(GetGlobalSnow(snowN), snowN, snowAlbedo, snowRough, outN);
		surf.albedo = (half3)snowAlbedo;
		surf.roughness = (half)snowRough;
	}

	surf.update();

	Lighting lighting;
	lighting.create(0, 0, GetAmbient(surf.N), 0);
	TiledLighting(surf, lighting, GetFlatTileIndex(surf.pixel));

	// ApplyLighting only lets occlusion take APPLYLIGHTING_AO_DIRECT_AFFECT of the
	// direct term, which is tuned for genuine ambient occlusion. Here the same factor
	// also stands in for self-shadowing inside the canopy, so the sun is attenuated
	// explicitly as well — otherwise a high sun washes the crown AO straight out.
	lighting.direct.diffuse *= (half)crownAO;

	half4 color = half4(surf.albedo, 1.0h);
	ApplyLighting(surf, lighting, color);

	[branch]
	if (push.flags & TREE_IMPOSTOR_FLAG_DEBUG_TINT)
	{
		color.rgb = half3(1.0h, 0.0h, 1.0h);
	}

	const float dist = length(input.worldPos - camera.position);
	ApplyFog(dist, surf.V, color);

	return float4(color);
}
