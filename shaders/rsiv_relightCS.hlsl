#include "globals.hlsli"
#include "SH_Lite.hlsli"
#include "ShaderInterop_RSIV.h"

// RSIV relight (socrep) — Compute stage. Per-frame, per-probe. Cheaply relights the baked
// transfer (bentNormal / openness) from the CURRENT sun + sky. NO rays, NO BVH. Writes the L1 RGB
// INCIDENT-RADIANCE spherical harmonics into 4 coefficient volume textures; the cosine convolution
// that turns radiance into irradiance happens later, at sample time (SH::CalculateIrradiance in rsivHF).
// This is the pass that makes GI follow the time of day at ~zero cost.

ConstantBuffer<RSIVRelightConstants> rsiv_relight : register(b3); // RSIV_CBSLOT
StructuredBuffer<RSIVProbeTransfer> rsiv_transfer : register(t0);
RWTexture3D<float4> rsiv_out_c0 : register(u0);
RWTexture3D<float4> rsiv_out_c1 : register(u1);
RWTexture3D<float4> rsiv_out_c2 : register(u2);
RWTexture3D<float4> rsiv_out_c3 : register(u3);

[numthreads(RSIV_RELIGHT_GROUPSIZE, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint3 dims = rsiv_relight.grid_dimensions;
	const uint probe_count = dims.x * dims.y * dims.z;
	const uint flat = DTid.x;
	if (flat >= probe_count)
		return;

	const uint3 coord = uint3(flat % dims.x, (flat / dims.x) % dims.y, flat / (dims.x * dims.y));

	const RSIVProbeTransfer t = rsiv_transfer[flat];
	const half ao = (half)saturate(t.ao);
	half3 bentN = (half3)t.bentNormal;
	bentN = (dot(bentN, bentN) > 1e-4) ? normalize(bentN) : half3(0, 1, 0);
	const half3 bounceAlbedo = (half3)t.bounceAlbedo;

	// (1) Occluded sky ambient: sky DC colour scaled by openness, arriving from the open direction.
	// The L1 lobe gives a soft floor for perpendicular normals (~0.25x) and no black walls.
	const half3 skyColor = (half3)rsiv_relight.sky_sh[0].rgb * (half)rsiv_relight.sky_intensity;
	SH::L1_RGB radiance = SH::ProjectOntoL1_RGB(bentN, skyColor * ao);

	// (2) One-bounce sun: sunlight reflected off nearby geometry, arriving from the open direction.
	const half3 sunDir = (half3)rsiv_relight.sun_direction;
	const half nDotL = saturate(dot(bentN, sunDir));
	const half3 sunTerm = (half3)rsiv_relight.sun_color * (half)rsiv_relight.sun_bounce * nDotL * ao * bounceAlbedo;
	radiance = SH::Add(radiance, SH::ProjectOntoL1_RGB(bentN, sunTerm));

	// Store the 4 L1 RGB radiance coefficients (one per volume texture; .a unused).
	rsiv_out_c0[coord] = float4(radiance.C[0], 0);
	rsiv_out_c1[coord] = float4(radiance.C[1], 0);
	rsiv_out_c2[coord] = float4(radiance.C[2], 0);
	rsiv_out_c3[coord] = float4(radiance.C[3], 0);
}
