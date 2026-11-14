#ifndef WI_RSIV_HF
#define WI_RSIV_HF
#include "globals.hlsli"
#include "SH_Lite.hlsli"

// L1-SH irradiance volume sampling (socrep). Shared by RSIV (relightable static irradiance volume)
// and RC3D (world-space Radiance Cascades) — both store per-probe INCIDENT RADIANCE as L1 spherical
// harmonics across 4 Texture3D coefficient volumes. Cosine convolution happens here at sample time
// (SH::CalculateIrradiance), so shading gets diffuse irradiance for the surface normal. Hardware
// trilinear filtering across probes comes for free from the Texture3D sampler.

// Generic L1-SH volume sample. `tex` holds 4 bindless SRV descriptor indices (one per L1 coeff).
inline half3 sample_irradiance_L1_volume(uint3 grid_dimensions, float3 grid_min, float3 cell_size_rcp,
                                         int4 tex, float intensity, float3 P, half3 N)
{
	// World -> normalized texture UVW with half-texel probe centering:
	// probe i sits at world grid_min + i*cell_size, i.e. at texel center (i+0.5)/dim.
	float3 probeSpace = (P - grid_min) * cell_size_rcp;
	float3 uvw = (probeSpace + 0.5f) / (float3)grid_dimensions;

	SH::L1_RGB sh;
	[unroll]
	for (uint i = 0; i < SH::L1_RGB::NumCoefficients; ++i)
	{
		Texture3D<half4> t = bindless_textures3D_half4[descriptor_index(tex[i])];
		sh.C[i] = t.SampleLevel(sampler_linear_clamp, uvw, 0).rgb;
	}

	half3 irradiance = SH::CalculateIrradiance(sh, N);
	return max((half3)0, irradiance) * (half)intensity;
}

// ── RSIV v2 "Probe GI" (socrep 2026-11-03) ──────────────────────────────────────────────────────
// Camera-following, terrain-following 2-level clipmap, toroidal storage (rsiv2_probeUpdateCS.hlsl,
// field meanings in ShaderInterop_RSIV.h). Returns radiance-equivalent indirect diffuse (E / PI —
// the quantity Lighting::indirect.diffuse holds, the same as GetAmbient), blended into `fallback`
// (the caller's sky ambient) at the window edges, above the top layer and while warming up.
#include "ShaderInterop_RSIV.h"

inline bool rsiv_enabled()
{
	return GetScene().rsiv.intensity > 0 && GetScene().rsiv.irradiance_texture.x >= 0;
}

// One level: E/PI and the weight it may claim (edge + top fade). Hardware trilinear, wrap in XZ.
inline half3 rsiv2_sample_level(uint level, float3 P, half3 N, float groundY, out float weight)
{
	const uint  D      = GetScene().rsiv.grid_dimensions.x;
	const uint  L      = GetScene().rsiv.grid_dimensions.y;
	const float ratio  = level == 0 ? 1.0 : (level == 1 ? RSIV2_LEVEL_RATIO : RSIV2_LEVEL_RATIO * RSIV2_LEVEL_RATIO);
	const float cell   = GetScene().rsiv.cell_size.x * ratio;
	const float layerH = GetScene().rsiv.cell_size.y * ratio;

	// Window of this level, in probe-index space (a probe sits on integer coordinates). Same
	// derivation as RadianceVolumeSystem::UpdateWindow: floor((o0 + D/2) / ratio^k) - D/2.
	const float2 o0      = GetScene().rsiv.grid_min.xz / GetScene().rsiv.cell_size.x;
	const float2 center0 = o0 + (float)D * 0.5;
	const float2 origin  = floor(center0 / ratio) - (float)(D / 2);

	// Normal offset: half a cell off the surface, so a wall samples the street, not the interior.
	const float3 Pb = P + (float3)N * (cell * 0.5);
	const float2 pc = Pb.xz / cell;
	const float2 rel = pc - origin;
	const float  edge = min(min(rel.x, rel.y), min((float)D - 1 - rel.x, (float)D - 1 - rel.y));
	const float  ly = (Pb.y - groundY - RSIV2_GROUND_OFFSET) / layerH;
	// Wide smooth fade (15 % of the window): a level hands over to the next one over hundreds of
	// metres instead of along a visible square edge.
	weight = smoothstep(0.0, (float)D * 0.15, edge) * saturate((float)L - 0.5 - ly);
	[branch]
	if (weight <= 0.0)
		return 0;

	const float  yTex = (float)(level * L) + clamp(ly, 0.0, (float)L - 1.0);
	const float3 uvw = float3((pc.x + 0.5) / (float)D, (yTex + 0.5) / (float)(L * RSIV2_LEVELS), (pc.y + 0.5) / (float)D);

	SH::L1_RGB sh;
	[unroll]
	for (uint i = 0; i < SH::L1_RGB::NumCoefficients; ++i)
	{
		Texture3D<half4> t = bindless_textures3D_half4[descriptor_index(GetScene().rsiv.irradiance_texture[i])];
		sh.C[i] = t.SampleLevel(sampler_linear_wrap, uvw, 0).rgb;
	}
	return max((half3)0, SH::CalculateIrradiance(sh, N)) * (half)(1.0 / PI);
}

inline half3 rsiv_sample_irradiance(float3 P, half3 N, half3 fallback)
{
	float groundY;
	[branch]
	if (!cdlod_ground_height(P.xz, groundY))
		return fallback;
	const half intensity  = (half)GetScene().rsiv.intensity;
	const float confidence = saturate(GetScene().rsiv.grid_min.y);

	// Finest level that fully covers P wins; coarser levels (and finally the plain sky ambient)
	// are only sampled inside the fade bands.
	float w0, w1, w2;
	half3 result = rsiv2_sample_level(0, P, N, groundY, w0) * intensity;
	[branch]
	if (w0 < 1.0)
	{
		half3 outer = rsiv2_sample_level(1, P, N, groundY, w1) * intensity;
		[branch]
		if (w1 < 1.0)
		{
			const half3 gi2 = rsiv2_sample_level(2, P, N, groundY, w2) * intensity;
			outer = lerp(lerp(fallback, gi2, (half)w2), outer, (half)w1);
		}
		result = lerp(outer, result, (half)w0);
	}
	return lerp(fallback, result, (half)confidence);
}

// ── RC3D (world-space Radiance Cascades) wrappers ─────────────────────────────────────────────────
inline bool rc3d_enabled()
{
	return GetScene().rc3d.intensity > 0 && GetScene().rc3d.irradiance_texture.x >= 0;
}
inline half3 rc3d_sample_irradiance(float3 P, half3 N)
{
	return sample_irradiance_L1_volume(GetScene().rc3d.grid_dimensions, GetScene().rc3d.grid_min,
		GetScene().rc3d.cell_size_rcp, GetScene().rc3d.irradiance_texture, GetScene().rc3d.intensity, P, N);
}

#endif // WI_RSIV_HF
