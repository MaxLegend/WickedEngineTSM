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

// ── RSIV wrappers ───────────────────────────────────────────────────────────────────────────────
inline bool rsiv_enabled()
{
	return GetScene().rsiv.intensity > 0 && GetScene().rsiv.irradiance_texture.x >= 0;
}
inline half3 rsiv_sample_irradiance(float3 P, half3 N)
{
	return sample_irradiance_L1_volume(GetScene().rsiv.grid_dimensions, GetScene().rsiv.grid_min,
		GetScene().rsiv.cell_size_rcp, GetScene().rsiv.irradiance_texture, GetScene().rsiv.intensity, P, N);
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
