// =============================================================================
// treeImpostor_capturePS.hlsl — PIXEL stage of the impostor bake.
//
// Runs once per (species, elevation, azimuth) while the merged vegetation mesh is
// rasterised through the engine's objectVS_common into a pair of MSAA targets.
// Derived from the engine's captureImpostorPS, trimmed to two targets: the socrep
// impostor shading is a cheap foliage lambert, so the surface (AO/rough/metal)
// target the engine bakes would cost a third of the atlas memory for nothing.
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
};

TreeImpostorCaptureOutput main(PixelInput input)
{
	ShaderMaterial material = GetMaterial();

	float4 uvsets = input.GetUVSets();

	float4 color;
	[branch]
	if (material.textures[BASECOLORMAP].IsValid())
	{
		color = material.textures[BASECOLORMAP].Sample(sampler_linear_wrap, uvsets);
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

	const float3 N = normalize(input.nor);

	TreeImpostorCaptureOutput output;
	output.albedo = float4(color.rgb, 1);
	output.normal = float4(N * 0.5f + 0.5f, foliageMask);
	return output;
}
