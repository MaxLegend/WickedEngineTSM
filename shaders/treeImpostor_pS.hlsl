// =============================================================================
// treeImpostor_pS.hlsl — PIXEL stage of the far-forest billboards (socrep).
//
// Samples the baked PBR atlases, rotates the local-space normal by the
// plant's yaw and runs the SAME lighting path the custom terrain uses
// (shadingHF: TiledLighting -> ApplyLighting -> ApplyFog), so a distant forest sits
// under the same sun, shadow cascades, ambient and fog as the mesh trees it replaces.
//
// The distance cross-dissolve is the COMPLEMENT of the engine's mesh fade-out:
// objectHF discards a mesh pixel when dither(pixel) < fadeProgress, so an impostor
// pixel is kept exactly there and the two never draw the same texel twice.
// =============================================================================

#include "treeImpostorPSHF.hlsli"   // PSInput, atlases, SampleImpostor, ImpostorCoverage (shared with the depth pre-pass)
#include "shadingHF.hlsli"   // TiledLighting, GetFlatTileIndex, ApplyLighting, ApplyFog
#include "socrepWetnessHF.hlsli"
#include "socrepSnowHF.hlsli"

Texture2DArray<float4> g_impostorSurface : register(t8);
Texture2DArray<float4> g_impostorSSS : register(t9);

float4 main(PSInput input) : SV_TARGET
{
	// Same coverage test as treeImpostor_depthPS (dither cross-dissolve + alpha cut). With the
	// depth pre-pass on, the depth test (GREATER_EQUAL, no write) already limits this pass to the
	// frontmost texel; the clip still matters where a transparent texel lies in front of farther
	// depth (terrain behind the crown's gaps) — it would pass GREATER_EQUAL there.
	const float4 albedoSample = ImpostorCoverage(input);

	ShaderCamera camera = GetCamera();

	const float3 V = normalize(camera.position - input.worldPos);

	// Baked normal is in prefab-local space -> rotate by the plant yaw.
	const float4 normalSample = SampleImpostor(g_impostorNormal, input.uv, input.slices, input.params.xy);
	const float4 pbrSample = SampleImpostor(g_impostorSurface, input.uv, input.slices, input.params.xy);
	const half4 foliageScatter = (half4)SampleImpostor(g_impostorSSS, input.uv, input.slices, input.params.xy);
	const bool thinFoliage = foliageScatter.a > 0.0h;
	float3 nLocal = normalSample.xyz * 2.0f - 1.0f;
	const float nLen = length(nLocal);
	nLocal = nLen > 1e-3f ? nLocal / nLen : float3(0, 1, 0);

	const float sy = input.yawSC.x;
	const float cy = input.yawSC.y;
	float3 N = float3(cy * nLocal.x + sy * nLocal.z, nLocal.y, -sy * nLocal.x + cy * nLocal.z);

	// Preserve the outward crown normal on two-sided leaf cards, as objectHF does.
	if (!thinFoliage && dot(N, V) < 0)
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
	const half3 baseColor = (half3)(albedoSample.rgb * push.brightness * input.tint * plantColor);
	const half metalness = (half)pbrSample.b;
	const half reflectance = (half)pbrSample.a;
	surf.albedo    = baseColor * (1.0h - max(reflectance, metalness));
	surf.f0        = lerp(reflectance.xxx, baseColor, metalness);
	surf.roughness = (half)pbrSample.g;
	surf.occlusion = (half)(crownAO * pbrSample.r);
	surf.sss       = foliageScatter;
	surf.thin_foliage = thinFoliage;
	const half4 sssScale = 1.0h + surf.sss;
	surf.sss_inv   = rcp(sssScale * sssScale);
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
	const half3 ambient = GetAmbient(surf.N);
	lighting.create(0, 0, lerp(ambient, ambient * surf.sss.rgb, saturate(surf.sss.a)), 0);
	TiledLighting(surf, lighting, GetFlatTileIndex(surf.pixel));
	if (camera.texture_ssgi_index >= 0)
	{
		surf.ssgi = bindless_textures_half4[descriptor_index(camera.texture_ssgi_index)]
			.SampleLevel(sampler_linear_clamp, surf.screenUV, 0).rgb;
	}

	// ApplyLighting only lets occlusion take APPLYLIGHTING_AO_DIRECT_AFFECT of the
	// direct term, which is tuned for genuine ambient occlusion. Here the same factor
	// also stands in for self-shadowing inside the canopy, so the sun is attenuated
	// explicitly as well — otherwise a high sun washes the crown AO straight out.
	lighting.direct.diffuse *= (half)crownAO;

	half4 color = half4(surf.albedo, 1.0h);
	ApplyLighting(surf, lighting, color);

	// NOTE (2026-11-08): the aerial perspective of the far forest is NOT here — it is the full-screen
	// socaerial_cS pass (AerialPerspective), so the ground between the trees gets the same air.
	[branch]
	if (push.flags & TREE_IMPOSTOR_FLAG_DEBUG_TINT)
	{
		color.rgb = half3(1.0h, 0.0h, 1.0h);
	}

	const float dist = length(input.worldPos - camera.position);
	ApplyFog(dist, surf.V, color);

	return float4(color);
}
