// =============================================================================
// treeImpostor_capturePS.hlsl — PIXEL stage of the impostor bake.
//
// Runs once per (species, elevation, azimuth) while the merged vegetation mesh is
// rasterised through objectVS_common into four PBR MSAA targets.
//
// Alpha is written as CONSTANT 1 after the alpha-test clip: the MSAA resolve then
// turns per-sample coverage into a proper antialiased cutout mask, which is what
// the runtime alpha-test (and the coverage-preserving mip chain) consume.
//
// The normal is stored in the PREFAB's LOCAL space (the capture camera only orbits,
// it never transforms the mesh), so the runtime shader just rotates it by the
// plant's yaw. Two-sided foliage is resolved at runtime, not here.
// =============================================================================

#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_TreeImpostor.h"   // TREE_IMPOSTOR_RECOLOR_GAIN

struct TreeImpostorCaptureOutput
{
	float4 albedo : SV_Target0;   // rgb = base colour, a = coverage
	float4 normal : SV_Target1;   // rgb = local-space normal * 0.5 + 0.5, a = FOLIAGE MASK (1 leaf, 0 bark)
	float4 surface : SV_Target2;  // AO, roughness, metalness, reflectance
	float4 sss : SV_Target3;      // weighted scatter RGB, scatter amount
};

TreeImpostorCaptureOutput main(PixelInput input)
{
	ShaderMaterial material = GetMaterial();

	float4 uvsets = input.GetUVSets();

	float4 color;
	[branch]
	if (material.textures[BASECOLORMAP].IsValid())
	{
		color = material.textures[BASECOLORMAP].Sample(sampler_objectshader, uvsets);
	}
	else
	{
		color = 1;
	}
	// FOLIAGE RECOLOR (socrep 2026-10-04): the same leaf transform objectHF applies, so the atlas
	// holds desaturated, brightness-normalised leaves that the per-plant tint (the ground colour)
	// paints at runtime. Everything of a recoloured species is stored / TREE_IMPOSTOR_RECOLOR_GAIN
	// (bark included, so the runtime gain restores it); the instance colour is not applied to bark.
	// foliageMask -> normal.a: 1 = the runtime paints this texel with the per-plant colour, 0 = bark
	// keeps its own (objectHF's FOLIAGE_TRUNK branch ignores the instance colour the same way).
	float foliageMask = 1.0f;
	[branch]
	if (material.userdata.x == MATERIAL_USERDATA_FOLIAGE_RECOLOR)
	{
		const float leafLuma = dot(color.rgb, float3(0.2126f, 0.7152f, 0.0722f));
		color.rgb = lerp(color.rgb, leafLuma.xxx, asfloat(material.userdata.z)) *
		            asfloat(material.userdata.y) * (1.0f / TREE_IMPOSTOR_RECOLOR_GAIN);
		color *= input.color;
	}
	else if (material.userdata.x == MATERIAL_USERDATA_FOLIAGE_TRUNK)
	{
		color.rgb *= (1.0f / TREE_IMPOSTOR_RECOLOR_GAIN);
		color.a *= input.color.a;
		foliageMask = 0.0f;
	}
	else
	{
		color *= input.color;
	}
	clip(color.a - material.GetAlphaTest());

	float3 N = normalize(input.nor);
	[branch]
	if (GetMesh().vb_tan >= 0 && material.textures[NORMALMAP].IsValid())
	{
		float3 bump = float3(material.textures[NORMALMAP].Sample(sampler_objectshader, uvsets).rg * 2.0 - 1.0, 1.0);
		bump.xy *= material.GetNormalMapStrength();
		const float tangentSign = input.tan.w < 0 ? -1 : 1;
		const float3 bitangent = cross(input.tan.xyz, input.nor) * tangentSign;
		N = normalize(mul(bump, float3x3(input.tan.xyz, bitangent, input.nor)));
	}

	float4 pbr = 1;
	[branch]
	if (material.textures[SURFACEMAP].IsValid())
		pbr = material.textures[SURFACEMAP].Sample(sampler_objectshader, uvsets);
	pbr.r = material.IsOcclusionEnabled_Primary() ? pbr.r : 1;
	[branch]
	if (material.IsOcclusionEnabled_Secondary() && material.textures[OCCLUSIONMAP].IsValid())
		pbr.r *= material.textures[OCCLUSIONMAP].Sample(sampler_objectshader, uvsets).r;
	pbr.gba *= float3(material.GetRoughness(), material.GetMetalness(), material.GetReflectance());

	TreeImpostorCaptureOutput output;
	output.albedo = float4(color.rgb, 1);
	output.normal = float4(N * 0.5f + 0.5f, foliageMask);
	output.surface = pbr;
	output.sss = material.GetSSS();
	return output;
}
