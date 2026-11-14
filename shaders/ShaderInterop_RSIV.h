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

// =================================================================================================
// RSIV v2 — "Probe GI" (socrep 2026-11-03). Replaces the v1 bake above (which needed the software
// BVH: ~6 GB of VRAM on a forest map, see CLAUDE_LIGHTING.md). NO ray tracing hardware, NO BVH:
//   * world = 2.5D: terrain heightfield (ShaderScene::cdlod_ground) + a CPU-rasterized CITY height
//     field (building tops, absolute Y) + an albedo map, both over the terrain rect;
//   * probes = camera-following, TERRAIN-FOLLOWING 2-level clipmap, toroidally addressed: layer k
//     of a column sits at ground + RSIV2_GROUND_OFFSET + k * layerHeight;
//   * a few rows of probes per frame march rays through the height fields, light the hits with the
//     sun (2.5D shadow march) + the previous volume (multi-bounce), misses with the sky probe, and
//     blend the L1 SH of incident radiance into the history.
// The engine's ShaderScene::rsiv struct is UNCHANGED (prebuilt .lib); v2 reads its fields as:
//   grid_dimensions = (columns, layers, columns) per level; the textures are (columns, layers*LEVELS, columns)
//   grid_min.xz     = world XZ (metres) of the level-0 window's min corner (a probe position)
//   grid_min.y      = confidence 0..1 (GI vs fallback blend: warm-up after a reset, A/B compare)
//   cell_size       = (cell0, layerHeight0, cell0); level k = x RSIV2_LEVEL_RATIO^k on all axes
//   intensity       = master multiplier (<= 0 disables sampling, as in v1)
// Level k's window origin (in level-k cells) = floor((o0 + columns/2) / ratio^k) - columns/2, where o0 is
// level 0's origin — the CPU and both shaders derive it the same way. 3 levels (4 / 16 / 64 m by default)
// make the outer window ~6 km: the whole map, so no "GI square" next to plain sky ambient.
static const uint  RSIV2_LEVELS        = 3;
static const float RSIV2_LEVEL_RATIO   = 4.0;
static const uint  RSIV2_RAYS          = 32;     // rays per probe update = threads per group
static const float RSIV2_GROUND_OFFSET = 1.0;    // metres: layer 0 above the terrain
static const float RSIV2_NO_BUILDING   = -100000.0; // city height field value where nothing is built

// Per-frame constants of the update pass (CBUFFER at RSIV_CBSLOT).
struct RSIV2UpdateConstants
{
	int4   level_origin;      // world cell of each window's min corner: (x0, z0, x1, z1)
	float4 level_cell;        // (cell0, layerHeight0, cell1, layerHeight1) metres
	int4   level_origin2;     // (x2, z2, -, -)
	float4 level_cell2;       // (cell2, layerHeight2, -, -)

	uint   columns;
	uint   layers;
	uint   primary_steps;     // march steps per ray
	uint   shadow_steps;      // steps of the sun visibility march at a hit

	float3 key_direction;     // normalized, TOWARDS the key light (sun, or the moon at night)
	float  ray_tmin;

	float3 key_color;         // key light colour * intensity (irradiance on a facing surface)
	float  hysteresis;        // history weight of a normal update (0 = no history)

	float4 march0;            // level 0: (min step, growth per metre travelled, max distance, -)
	float4 march1;            // level 1: same
	float4 march2;            // level 2: same
	float  shadow_max_dist;
	float  flat_ambient_in_sky;   // how much of weather.ambient is added to sky radiance (occludable)
	float  bounce_scale;
	float  sky_scale;

	int    city_height_texture;   // bindless SRV, R32F, building tops (absolute Y)
	int    albedo_texture;        // bindless SRV, RGBA8 linear albedo (buildings over terrain)
	float  multi_bounce;          // 0..1: feed the previous volume back in at hits
	float  pad0;

	float4 ray_rotation[3];   // per-frame random rotation of the ray set (rows of a 3x3)
};

// Per-dispatch push constants: one storage box of one level. 24 bytes.
struct RSIV2UpdatePush
{
	uint  level;
	uint  box_min_x;          // storage (toroidal) coordinates
	uint  box_min_z;
	uint  box_size_x;
	uint  box_size_z;
	uint  reset_history;      // 1 = overwrite (newly scrolled-in / reset probes)
};

#endif // WI_SHADERINTEROP_RSIV_H
