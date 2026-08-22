#ifndef SOCREP_WETNESS_HF
#define SOCREP_WETNESS_HF
#include "globals.hlsli"

// ============================================================================================
// RAIN WETNESS (socrep) — global "it is raining, everything is wet" shading.
// Pipeline stage: PIXEL SHADER / COMPUTE SHADING (objectHF's shared entry, surfaceHF's load(),
// roadSDF_renderPS). The CDLOD terrain does NOT go through here: it already owns a wetmap
// texture, and the same `amount` is pushed into terrainCDLOD_WetmapUpdateCS as a floor so the
// ground, the roads and the buildings all reach the same wetness at the same time.
//
// Why this exists: wetness in this game was written ONLY by the water simulation and the ocean
// (waterWetmapUpdateCS / terrainCDLOD_WetmapUpdateCS), so rain fell on a bone-dry city — nothing
// but riverbanks and the shoreline ever looked wet. The engine's own per-vertex wetmap
// (RefreshWetmaps + WeatherComponent::rain_amount) is not an option here: rain_amount > 0 also
// spawns the engine's built-in 1M-particle rain emitter, and the game runs its own
// WeatherParticleSystem instead.
//
// Cost: one dot + a few ALU per pixel, behind an `amount <= 0` early-out (free when it is dry).
// Parameters travel in ShaderScene::rain_wetness (wi::renderer::SetRainWetnessParams).
// ============================================================================================

// Wetness at a surface with world-space normal N.
// Horizontal surfaces (roofs, roads, pavement) pool water and go fully wet; vertical surfaces
// (walls) only ever hold a thin film, controlled by up_bias. Downward-facing surfaces (soffits,
// undersides of overhangs) stay dry, which reads as cheap "sheltered" shading for free.
inline float GetRainWetness(float3 N)
{
	const float amount = GetScene().rain_wetness.amount;
	[branch]
	if (amount <= 0.0f)
		return 0.0f;

	// N.y in [-1..1]: 1 = up. sqrt-ish ramp so a slightly tilted roof is still fully wet,
	// while a wall falls off to (1 - up_bias) and a ceiling reaches 0.
	const float up = saturate(N.y);
	const float facing = lerp(1.0f - GetScene().rain_wetness.up_bias, 1.0f, sqrt(up));
	return saturate(amount * facing);
}

// The standard wet-surface look, matching what objectHF already does for the engine wetmap and
// what terrainCDLOD_PS does for the terrain wetmap:
//   * albedo darkens (water film absorbs the diffuse bounce),
//   * roughness collapses (the film is a smooth mirror) -> sun glint + reflections,
//   * the normal flattens toward the geometric normal (the film fills in the micro-detail).
// `flat_normal` is the un-bumped surface normal to blend toward.
inline void ApplyRainWetness(float wet, float3 flat_normal,
	inout float3 albedo, inout float roughness, inout float3 N)
{
	[branch]
	if (wet <= 0.0f)
		return;

	const float darken = GetScene().rain_wetness.darken;
	const float gloss = GetScene().rain_wetness.gloss;

	albedo *= lerp(1.0f, darken, wet);
	roughness = clamp(lerp(roughness, roughness * (1.0f - gloss), wet), 0.02f, 1.0f);
	N = normalize(lerp(N, flat_normal, wet * 0.6f));
}

#endif // SOCREP_WETNESS_HF
