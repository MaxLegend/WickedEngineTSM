// =============================================================================
// treeImpostorShadow_pS.hlsl — PIXEL stage of the far-forest contact blobs.
//
// Pure procedural falloff, no texture: a "very low resolution dark patch" costs
// exactly one length() here, and a sampled one would cost a fetch plus VRAM.
//
// Output is a MULTIPLIER, not a colour. The PSO blends with
// (src=ZERO, dst=SRC_COLOR), so the framebuffer becomes dst * rgb — the ground
// keeps its own hue and only loses energy, which is what a shadow does.
// =============================================================================

#include "globals.hlsli"
#include "fogHF.hlsli"
#include "ShaderInterop_TreeImpostor.h"

struct PSInput
{
	float4 pos      : SV_POSITION;
	float3 worldPos : TEXCOORD0;
	float2 local    : TEXCOORD1;
	nointerpolation float strength : TEXCOORD2;
};

float4 main(PSInput input) : SV_TARGET
{
	// Flat core, soft rim — a linear cone reads as a hard dot at these sizes.
	const float r = length(input.local);
	float k = input.strength * (1.0f - smoothstep(0.25f, 1.0f, r));

	// Fog/haze owns the far distance: inside it a real shadow is barely darker than
	// its surroundings, so an unattenuated multiply would punch a black hole through
	// the atmosphere every other surface in the frame respects. GetFog (not
	// GetFogAmount) is what socrep's horizon haze overrides, so read the alpha of that.
	const float3 toSurface = input.worldPos - GetCamera().position;
	const float  dist = length(toSurface);
	k *= 1.0f - (float)GetFog(dist, GetCamera().position, toSurface / max(dist, 1e-4f)).a;

	clip(k - 0.002f);

	const float m = saturate(1.0f - k);
	return float4(m, m, m, 1.0f);
}
