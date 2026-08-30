#ifndef SOCREP_SNOW_HF
#define SOCREP_SNOW_HF
#include "globals.hlsli"

// ============================================================================================
// GLOBAL SNOW (socrep) — UNIFORM snow cover on scene objects.
// Pipeline stage: PIXEL SHADER / COMPUTE SHADING (objectHF's shared entry, surfaceHF's load(),
// treeImpostor_pS). The GROUND is NOT covered here: it gets a real lifted mesh built from the
// terrain's own CDLOD patches (socrep::snow::SnowRenderer + snowSurfaceVS/PS), so ground snow
// has genuine thickness and hides roads/pavement geometrically.
//
// Why this exists: the old snow system was a 1024x1024 per-cell accumulation grid (SnowSystemGPU:
// ping-pong buffers, a per-cell temperature field computed on CPU worker threads, four compute
// passes and a melt->water coupling). All of that produced ONE thing the player could see —
// "there is snow here" — and it could only ever cover the ground plane, never a roof or a canopy.
// The simplified model drops the field entirely: `amount` is a single number for the whole map,
// so a shader needs nothing but its own surface normal to know how snowed-in it is.
//
// Cost: one dot + a few ALU per pixel, behind an `amount <= 0` early-out (free outside winter).
// Parameters travel in ShaderScene::global_snow (wi::renderer::SetGlobalSnowParams).
// ============================================================================================

// Snow coverage at a surface with world-space normal N.
// Up-facing surfaces (roofs, window sills, tree canopies, the tops of props) collect the full
// cover; vertical walls keep only (1 - up_bias) of it as a dusting; downward-facing surfaces
// (soffits, undersides) stay bare, which reads as "sheltered" for free.
inline float GetGlobalSnow(float3 N)
{
	const float amount = GetScene().global_snow.amount;
	[branch]
	if (amount <= 0.0f)
		return 0.0f;

	// N.y in [-1..1]: 1 = up. The squared ramp is deliberately SHARPER than the rain one:
	// water films creep down a wall, snow does not — it needs a near-horizontal ledge to sit on.
	const float up = saturate(N.y);
	const float facing = lerp(1.0f - GetScene().global_snow.up_bias, 1.0f, up * up);
	return saturate(amount * facing);
}

// The standard snowed-surface look:
//   * albedo goes to the snow colour (an opaque layer, so this is a lerp, not a multiply),
//   * roughness moves to the snow roughness (fresh snow is diffuse, not glossy),
//   * the normal flattens toward the geometric normal (snow fills in the micro-relief),
//   * a small specular sparkle is returned for the caller to add to its own specular term.
// `flat_normal` is the un-bumped surface normal to blend toward.
inline void ApplyGlobalSnow(float snow, float3 flat_normal,
	inout float3 albedo, inout float roughness, inout float3 N)
{
	[branch]
	if (snow <= 0.0f)
		return;

	albedo = lerp(albedo, GetScene().global_snow.color, snow);
	roughness = clamp(lerp(roughness, GetScene().global_snow.roughness, snow), 0.02f, 1.0f);
	// Snow buries micro-detail long before it buries the shape, hence the 0.85 (rain uses 0.6).
	N = normalize(lerp(N, flat_normal, snow * 0.85f));
}

#endif // SOCREP_SNOW_HF
