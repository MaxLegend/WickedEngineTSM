#include "globals.hlsli"
#include "ShaderInterop_RC.h"

// RC3D voxelize+inject (socrep) — Compute stage. Builds the marchable radiance/opacity field the
// radiance cascades trace against. Opacity comes from the terrain height texture (solid below the
// surface); radiance is injected analytically into the thin surface shell from the current sun+sky
// (so world GI follows the time of day). Buildings are not voxelized in v1 (they still RECEIVE GI).
// Output voxel: rgb = injected radiance, a = opacity (1 solid, 0 empty).

ConstantBuffer<RC3DVoxelConstants> rc : register(b3); // RC3D_CBSLOT
Texture2D<float> rc_height : register(t0);            // terrain height (world Y), covers the grid XZ
RWTexture3D<float4> rc_voxels : register(u0);

[numthreads(RC3D_VOXEL_GROUPSIZE, RC3D_VOXEL_GROUPSIZE, RC3D_VOXEL_GROUPSIZE)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (any(DTid >= rc.voxel_dims))
		return;

	const float3 worldPos = rc.grid_min + (float3(DTid) + 0.5) * rc.voxel_size;

	// Terrain height at this column.
	const float2 huv = worldPos.xz * rc.height_uv_scale + rc.height_uv_bias;
	const float h = rc_height.SampleLevel(sampler_linear_clamp, huv, 0);

	const float halfShell = rc.surface_thickness * 0.5;
	float4 voxel = float4(0, 0, 0, 0);

	if (worldPos.y < h - halfShell)
	{
		// Underground: opaque occluder, no radiance.
		voxel = float4(0, 0, 0, 1);
	}
	else if (worldPos.y <= h + halfShell)
	{
		// Surface shell: opaque + emits the lit surface colour (one-bounce source).
		const float3 up = float3(0, 1, 0); // v1: flat surface normal (TODO: height-gradient normal)
		const float3 sun = rc.sun_color * saturate(dot(up, rc.sun_direction)) * rc.sun_bounce;
		const float3 sky = rc.sky_color * rc.sky_intensity;
		const float3 lit = rc.albedo * (sun + sky);
		voxel = float4(lit, 1);
	}
	// else: open air -> fully transparent, no radiance.

	rc_voxels[DTid] = voxel;
}
