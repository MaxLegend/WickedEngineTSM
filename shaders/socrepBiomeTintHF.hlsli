#ifndef SOCREP_BIOME_TINT_HF
#define SOCREP_BIOME_TINT_HF
#include "globals.hlsli"

// ============================================================================================
// BIOME TINT (socrep) — per-pixel colour grading by the biome a world position lies in.
// Pipeline stage: PIXEL SHADER (waterSurfacePS, oceanCDLOD_PS; any future consumer).
//
// The BiomeSystem is a CPU object (latitude bands along Z, deformed by a sine stack), so the
// shaders never evaluate it: SurfaceTerrain bakes its four biome WEIGHTS into one small RGBA8
// map laid out over the terrain's world XZ bounds (R=equatorial, G=tropical, B=temperate,
// A=polar, sum == 1 at every texel — SurfaceTerrain::BakeBiomeWeightMap). Every consumer owns
// its own PALETTE of four colours (a multiplier per biome, desert variants already resolved on
// the CPU) so one weight map serves water, sea and whatever comes next, and a palette can be
// live-tuned without touching the bake.
//
// Cost: one bilinear tap + 4 MADs, behind a `strength <= 0` / `index < 0` early-out.
// ============================================================================================

// Weighted mix of the four palette colours at `uv` (terrain UV, 0..1 over the map), faded
// toward "no tint" (1,1,1) by `strength`. Returns 1 when no map is bound.
inline float3 EvalBiomeTint(int mapIndex, float2 uv,
	float4 tint0, float4 tint1, float4 tint2, float4 tint3, float strength)
{
	[branch]
	if (mapIndex < 0 || strength <= 0.0f)
		return float3(1, 1, 1);

	const float4 w = bindless_textures[descriptor_index(mapIndex)]
		.SampleLevel(sampler_linear_clamp, saturate(uv), 0);
	// The bake normalises the weights; bilinear filtering of a convex combination stays
	// convex, so no renormalisation is needed here.
	const float3 tint = w.r * tint0.rgb + w.g * tint1.rgb + w.b * tint2.rgb + w.a * tint3.rgb;
	return lerp(float3(1, 1, 1), tint, saturate(strength));
}

#endif // SOCREP_BIOME_TINT_HF
