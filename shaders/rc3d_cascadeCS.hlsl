#include "globals.hlsli"
#include "rc_common.hlsli"
#include "ShaderInterop_RC.h"

// RC3D cascade build+merge (socrep) — Compute stage. One thread per (probe, direction) of THIS
// cascade. Marches the voxel field over this cascade's radiance interval, then merges with the
// interpolated parent cascade (angular children averaged) per the merge operator M (paper eq. 11).
// Dispatched from the top cascade down to cascade 0; cascade 0 holds the near-complete radiance.

ConstantBuffer<RC3DCascadeConstants> rc : register(b3); // RC3D_CBSLOT
Texture3D<float4> rc_voxels : register(t0);             // rgb = radiance, a = opacity
StructuredBuffer<float4> rc_parent : register(t1);      // cascade+1 (rgb radiance, w transmittance)
RWStructuredBuffer<float4> rc_out : register(u0);       // this cascade

// Sample the voxel field at a world position (trilinear), returning rgb=radiance, a=opacity.
float4 sample_voxel(float3 worldPos)
{
	float3 uvw = (worldPos - rc.grid_min) / (float3(rc.voxel_dims) * rc.voxel_size);
	if (any(uvw < 0.0) || any(uvw > 1.0))
		return float4(0, 0, 0, 0); // outside the field -> empty
	return rc_voxels.SampleLevel(sampler_linear_clamp, uvw, 0);
}

// March one radiance interval [t0, t0+len] from `origin` along `dir`.
RCInterval march_interval(float3 origin, float3 dir, float t0, float len)
{
	RCInterval it = rc_interval_clear();
	const float step = max(rc.step_size, 0.01);
	const uint maxSteps = (uint)min(len / step + 1.0, 256.0);
	float t = t0;
	[loop]
	for (uint s = 0; s < maxSteps; ++s)
	{
		const float4 v = sample_voxel(origin + dir * t);
		// Front-to-back: emit radiance scaled by remaining transmittance, then attenuate.
		it.radiance += it.transmittance * (half3)v.rgb;
		it.transmittance *= (half)saturate(1.0 - v.a);
		if (it.transmittance < (half)0.003)
			break;
		t += step;
		if (t > t0 + len)
			break;
	}
	return it;
}

// Fetch a parent-cascade interval (rgb radiance, w transmittance) at probe coord + angular child.
RCInterval fetch_parent(uint3 pcoord, uint2 pcell)
{
	pcoord = min(pcoord, rc.parent_dims - 1);
	const uint dirCountP = rc.parent_dir_side * rc.parent_dir_side;
	const uint probeFlat = (pcoord.z * rc.parent_dims.y + pcoord.y) * rc.parent_dims.x + pcoord.x;
	const uint idx = probeFlat * dirCountP + rc_dir_flatten(min(pcell, rc.parent_dir_side - 1), rc.parent_dir_side);
	const float4 p = rc_parent[idx];
	RCInterval it; it.radiance = (half3)p.rgb; it.transmittance = (half)p.w;
	return it;
}

[numthreads(RC3D_CASCADE_GROUPSIZE, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint dirCount = rc.dir_side * rc.dir_side;
	const uint probeCount = rc.cascade_dims.x * rc.cascade_dims.y * rc.cascade_dims.z;
	const uint total = probeCount * dirCount;
	const uint tid = DTid.x;
	if (tid >= total)
		return;

	const uint probeFlat = tid / dirCount;
	const uint dirFlat = tid % dirCount;

	const uint3 pcoord = uint3(
		probeFlat % rc.cascade_dims.x,
		(probeFlat / rc.cascade_dims.x) % rc.cascade_dims.y,
		probeFlat / (rc.cascade_dims.x * rc.cascade_dims.y));
	const uint2 dcell = rc_dir_unflatten(dirFlat, rc.dir_side);

	const float3 probeWorld = rc.grid_min + (float3(pcoord) + 0.5) * rc.cell_size;
	const float3 dir = rc_dir_from_index(dcell, rc.dir_side);

	// Near interval (this cascade).
	RCInterval near_it = march_interval(probeWorld, dir, rc.interval_start, rc.interval_length);

	// Far interval: parent cascade, or the sky for the top cascade.
	RCInterval far_it;
	const bool isTop = (rc.cascade_index + 1 >= rc.cascade_count);
	if (isTop)
	{
		far_it.radiance = (half3)(rc.sky_color * rc.sky_intensity);
		far_it.transmittance = (half)1;
	}
	else
	{
		// Nearest parent probe (v1; trilinear is a future refinement), 4 angular children averaged.
		// The parent grid halves per axis, so the parent probe covering this child is pcoord/2.
		const uint3 pcoordP = pcoord >> 1;
		RCInterval acc; acc.radiance = (half3)0; acc.transmittance = (half)0;
		[unroll]
		for (uint ci = 0; ci < 4; ++ci)
		{
			const uint2 childCell = uint2(dcell.x * 2 + (ci & 1), dcell.y * 2 + (ci >> 1));
			RCInterval pit = fetch_parent(pcoordP, childCell);
			acc.radiance += pit.radiance;
			acc.transmittance += pit.transmittance;
		}
		far_it.radiance = acc.radiance * (half)0.25;
		far_it.transmittance = acc.transmittance * (half)0.25;
	}

	const RCInterval merged = rc_merge(near_it, far_it);
	rc_out[tid] = float4(merged.radiance, merged.transmittance);
}
