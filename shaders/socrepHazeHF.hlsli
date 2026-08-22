#ifndef SOCREP_HAZE_HF
#define SOCREP_HAZE_HF
#include "globals.hlsli"
#include "skyAtmosphere.hlsli"

// ============================================================================================
// HORIZON HAZE (socrep) — custom aerial perspective. REPLACES the engine's distance fog.
// Pipeline stage: PIXEL SHADER (entered from fogHF's GetFog, so every surface shader that already
// fogs — terrain / ocean / water / snow / roads / objects / impostors / hair — picks it up).
//
// Why not the stock fog:
//   1) Look: GetFogAmount is a linear-in-distance optical depth whose colour is ShaderWeather.horizon.
//      In this game that field is NEVER written on the GPU side: the game writes scene.weather, but
//      Scene::Update overwrites it from weathers[0] BEFORE packing the scene CB, and weathers[0]
//      (created by SurfaceTerrain::Initialize) keeps the component default horizon = (0,0,0).
//      The engine fog therefore resolved to BLACK and distant terrain went dark instead of hazy.
//   2) Cost/control: the height-fog integral (exp/rcp/clamp chain) is paid on every fogged pixel
//      even when height fog is off.
//
// This version:
//   * parameters travel in ShaderScene::horizon_haze, published by the game every frame
//     (wi::renderer::SetHorizonHazeParams) — no WeatherComponent field involved at all;
//   * colour = the ACTUAL sky near the horizon in the view azimuth: one bilinear tap of the same
//     sky-view LUT the sky pass samples, so a ridge dissolves into the sky behind it at any time of
//     day, with no CPU round-trip and nothing to keep in sync;
//   * ~8 ALU + 1 tap, behind an early-out that makes the whole near field free.
// ============================================================================================

// Sky colour for the haze along V (camera -> shaded point). Mirrors skyHF's LUT path (and its
// sky_exposure scale), with ONE deliberate difference: the direction is lifted to the horizon.
//
// Why the lift: SkyViewLutParamsToUv splits the LUT into an above-horizon and a below-horizon half
// and `intersectGround` picks between them. Sampling with the true (downward) view direction
// therefore FLIPS to the much darker below-horizon half the moment a pixel sits under the horizon
// line — which drew a razor-sharp horizontal seam across the frame, bright haze above it and a dark
// band (the far ocean, the far plains) below. Aerial perspective over ground should be the airlight
// of the horizon sky anyway, so clamping V.y to a small positive value gives BOTH the correct
// colour and a continuous one — and lets `intersectGround` be a compile-time false, which drops the
// RaySphereIntersectNearest solve entirely.
//
// Only the LUT branch of AccurateAtmosphericScattering is reproduced here: pulling in its raymarch
// fallback would bloat every fogging shader for a case the game never hits (the camera is always
// inside the atmosphere).
half3 SocrepHazeSkyColor(float3 V, float3 fallback)
{
	[branch]
	if ((GetFrame().options & OPTION_BIT_REALISTIC_SKY) && GetFrame().texture_skyviewlut_index >= 0)
	{
		AtmosphereParameters atmosphere = GetWeather().atmosphere;
		float3 P = GetCameraPlanetPos(atmosphere, GetCamera().position);
		float viewHeight = length(P);

		[branch]
		if (viewHeight < atmosphere.topRadius)
		{
			// Horizon-lifted direction: max() keeps everything above the horizon untouched and folds
			// everything below into a continuous near-horizon band.
			float3 Vs = float3(V.x, max(V.y, 0.02f), V.z);
			// Straight down (or straight up) leaves no azimuth at all, and cross(up, Vs) below would
			// degenerate to zero -> NaN UV -> a black pixel. Any azimuth is correct in that case.
			Vs = (dot(Vs.xz, Vs.xz) > 1e-8f) ? normalize(Vs) : normalize(float3(1.0f, 0.02f, 0.0f));

			const float3 up = P / viewHeight;
			const float viewZenithCosAngle = dot(Vs, up);
			const float3 side = normalize(cross(up, Vs));
			const float3 fwd  = normalize(cross(side, up));
			const float3 L = GetSunDirection();
			const float2 lightOnPlane = normalize(float2(dot(L, fwd), dot(L, side)));

			float2 uv;
			SkyViewLutParamsToUv(atmosphere, false /*intersectGround*/, viewZenithCosAngle,
			                     lightOnPlane.x, viewHeight, uv);

			return (half3)(texture_skyviewlut.SampleLevel(sampler_linear_clamp, uv, 0).rgb
			               * GetWeather().sky_exposure);
		}
	}
	return (half3)fallback;
}

//	distance	: camera -> shaded point, in metres
//	V			: ray direction, camera -> shaded point (normalized)
//	returns		: rgb = haze colour, a = coverage [0..1] (non-premultiplied, lerp with it)
half4 GetHorizonHaze(float distance, float3 V)
{
	// Squared ramp: nothing before `start`, then an accelerating rise. `norm` (CPU-side
	// 1 / (1 - 2^-density)) makes the curve hit EXACTLY 1 at the ramp end instead of approaching it
	// asymptotically — an asymptote leaves a few percent of every ridge showing through as a ghost,
	// which is precisely what the draw-distance cutoff needs hidden.
	// NOTE: intentionally NO altitude term. A vertical falloff thins the haze on exactly the tall
	// geometry the cutoff has to hide (a 2 km peak kept ~55 % of its contrast), so peaks floated as
	// ghosts above an otherwise closed horizon.
	const float d = max(distance - GetScene().horizon_haze.start, 0.0f)
	              * GetScene().horizon_haze.inv_range;
	float a = (1.0f - exp2(-GetScene().horizon_haze.density * d * d)) * GetScene().horizon_haze.norm;
	a = saturate(a) * GetScene().horizon_haze.max_opacity;

	// Early-out BEFORE the sky tap: the near field (most pixels in a city camera) pays nothing.
	[branch]
	if (a < 0.0015f)
		return half4(0, 0, 0, 0);

	return half4(SocrepHazeSkyColor(V, GetScene().horizon_haze.color), (half)a);
}

#endif // SOCREP_HAZE_HF
