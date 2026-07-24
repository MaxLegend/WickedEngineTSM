#ifndef WI_SHADERINTEROP_RSIV_H
#define WI_SHADERINTEROP_RSIV_H
#include "ShaderInterop.h"

// ShaderInterop for RSIV (Relightable Static Irradiance Volume).
// Shared by the game-side RadianceVolumeSystem (C++) and the rsiv_* compute shaders (HLSL).

// One baked transfer record per probe. Rebuilt ONLY on geometry-dirty (world load / building
// placed-removed / terrain edit). Cheap analytic relight reads it every frame. 32 bytes.
struct RSIVProbeTransfer
{
	float3 bentNormal;		// average unoccluded direction (normalized); ~sky "up" for this probe
	float ao;				// fraction of rays that escaped to the sky [0,1] (openness)

	float3 bounceAlbedo;	// average albedo of nearby hit surfaces (one-bounce colour tint)
	float pad;
};

// Bake pass push constants (per dispatch). Exactly 48 bytes (PushConstants limit).
struct RSIVBakeConstants
{
	float3 grid_min;
	uint ray_count;

	float3 cell_size;
	uint probe_offset;		// first flat probe index processed by this dispatch (amortization window)

	uint3 grid_dimensions;
	uint frame_seed;		// per-bake RNG seed
};

// Relight pass constants (per frame). CBUFFER — sky SH exceeds the push-constant budget.
struct RSIVRelightConstants
{
	uint3 grid_dimensions;
	float intensity;		// master multiplier (mirrored into ShaderScene::RSIV.intensity)

	float3 sun_direction;	// normalized, pointing TOWARDS the sun
	float sun_bounce;		// scales the one-bounce sun term

	float3 sun_color;		// sun radiance (colour * strength)
	float sky_intensity;	// scales the sky ambient term

	float4 sky_sh[4];		// sky radiance as L1 RGB: sky_sh[k].rgb = coefficient k (.a unused)
};

static const uint RSIV_BAKE_GROUPSIZE = 64;
static const uint RSIV_RELIGHT_GROUPSIZE = 64;
static const uint RSIV_BAKE_RAYS_DEFAULT = 128;

// CB slot for the relight constants. Reuses a slot the common root signature already exposes;
// RSIV dispatches are standalone so they rebind it — no conflict with other passes.
#define RSIV_CBSLOT 3

#endif // WI_SHADERINTEROP_RSIV_H
