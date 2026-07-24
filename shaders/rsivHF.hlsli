#ifndef WI_RSIV_HF
#define WI_RSIV_HF
#include "globals.hlsli"
#include "SH_Lite.hlsli"

// RSIV — Relightable Static Irradiance Volume sampling (socrep).
// The volume stores per-probe INCIDENT RADIANCE as L1 spherical harmonics across 4 Texture3D
// coefficient volumes. Cosine convolution happens here at sample time (SH::CalculateIrradiance),
// so shading gets diffuse irradiance for the surface normal. Hardware trilinear filtering across
// probes comes for free from the Texture3D sampler.

// True when the volume is present and enabled this frame.
inline bool rsiv_enabled()
{
	return GetScene().rsiv.intensity > 0 && GetScene().rsiv.irradiance_texture.x >= 0;
}

// Sample indirect diffuse irradiance at world position P for surface normal N.
inline half3 rsiv_sample_irradiance(float3 P, half3 N)
{
	// World -> normalized texture UVW with half-texel probe centering:
	// probe i sits at world grid_min + i*cell_size, i.e. at texel center (i+0.5)/dim.
	float3 probeSpace = (P - GetScene().rsiv.grid_min) * GetScene().rsiv.cell_size_rcp;
	float3 uvw = (probeSpace + 0.5f) / (float3)GetScene().rsiv.grid_dimensions;

	// Reconstruct the L1 RGB radiance SH from the 4 coefficient volumes.
	SH::L1_RGB sh;
	[unroll]
	for (uint i = 0; i < SH::L1_RGB::NumCoefficients; ++i)
	{
		Texture3D<half4> tex = bindless_textures3D_half4[descriptor_index(GetScene().rsiv.irradiance_texture[i])];
		sh.C[i] = tex.SampleLevel(sampler_linear_clamp, uvw, 0).rgb;
	}

	// Cosine-convolve + evaluate for the normal -> diffuse irradiance.
	half3 irradiance = SH::CalculateIrradiance(sh, N);
	return max((half3)0, irradiance) * (half)GetScene().rsiv.intensity;
}

#endif // WI_RSIV_HF
