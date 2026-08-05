#ifndef WI_SHADERINTEROP_RC_H
#define WI_SHADERINTEROP_RC_H
#include "ShaderInterop.h"

// ShaderInterop for world-space Radiance Cascades (socrep). Shared by RadianceCascades3DSystem (C++)
// and the rc3d_* compute shaders (HLSL).

// Cascade radiance storage element: rgb = radiance, w = transmittance over the interval.
// Stored in a StructuredBuffer<float4> per cascade, indexed by probeFlat*dirCount + dirFlat.

// Voxelize+inject pass: builds the marchable field (rgb = injected radiance, a = opacity) from the
// terrain height texture + analytic sun/sky. 16-byte rows.
struct RC3DVoxelConstants
{
	float3 grid_min;         float surface_thickness; // world corner of voxel (0,0,0); surface shell thickness (m)
	float3 voxel_size;       float sky_intensity;
	uint3  voxel_dims;       float sun_bounce;
	float3 sun_direction;    float albedo;            // direction TOWARDS the sun; flat surface albedo
	float3 sun_color;        float pad0;
	float3 sky_color;        float pad1;
	float2 height_uv_scale;  float2 height_uv_bias;   // heightTexUV = worldXZ * scale + bias
};

// Per-cascade build+merge pass. 16-byte rows.
struct RC3DCascadeConstants
{
	uint3  cascade_dims;     uint dir_side;           // probe grid + octahedral side for THIS cascade
	float3 grid_min;         float interval_start;    // shared grid origin; interval t0 for this cascade
	float3 cell_size;        float interval_length;   // this cascade's probe spacing; interval length
	uint3  voxel_dims;       uint cascade_index;
	float3 voxel_size;       float step_size;         // ray-march step (world units)
	uint3  parent_dims;      uint parent_dir_side;    // cascade+1 probe grid + octahedral side
	uint   cascade_count;    float bilinear_fix;      uint2 pad;
	float3 sky_color;        float sky_intensity;     // escaped (top-cascade) rays see this sky
};

// Resolve pass: cascade 0 directions -> L1 SH -> 4 irradiance volume textures. 16-byte rows.
struct RC3DResolveConstants
{
	uint3 cascade_dims;      uint dir_side;
	float intensity;         float3 pad;
};

static const uint RC3D_VOXEL_GROUPSIZE = 4;   // 4x4x4 threads per group (voxelize)
static const uint RC3D_CASCADE_GROUPSIZE = 64;
static const uint RC3D_RESOLVE_GROUPSIZE = 64;
static const uint RC3D_MAX_CASCADES = 5;
static const uint RC3D_BASE_DIR_SIDE = 2;     // cascade 0 octahedral side (dirCount0 = 4)

#define RC3D_CBSLOT 3

#endif // WI_SHADERINTEROP_RC_H
