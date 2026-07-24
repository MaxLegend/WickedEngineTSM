#include "globals.hlsli"
#include "raytracingHF.hlsli"
#include "ShaderInterop_RSIV.h"

// RSIV bake (socrep) — Compute stage. Traces the STATIC scene ONCE (on geometry-dirty) against the
// software BVH (scene.BVH, exposed via GetScene().BVH_*), producing the per-probe transfer that the
// relight pass reuses for hundreds of frames:
//   - ao         : fraction of sphere directions that reach the sky (openness / contact darkening)
//   - bentNormal : average unoccluded direction (dominant "open sky" direction)
//   - bounceAlbedo: v1 placeholder constant (TODO: sample the hit surface material base colour)
// This runs only when geometry changes, so there is NO per-frame BVH work — the whole point of RSIV.
// Amortized: each dispatch handles [probe_offset, probe_offset + dispatch_threads) probes.

PUSHCONSTANT(push, RSIVBakeConstants);
RWStructuredBuffer<RSIVProbeTransfer> rsiv_transfer_out : register(u0);

[numthreads(RSIV_BAKE_GROUPSIZE, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint3 dims = push.grid_dimensions;
	const uint probe_count = dims.x * dims.y * dims.z;
	const uint flat = push.probe_offset + DTid.x;
	if (flat >= probe_count)
		return;

	const uint3 coord = uint3(flat % dims.x, (flat / dims.x) % dims.y, flat / (dims.x * dims.y));
	const float3 probePos = push.grid_min + (float3)coord * push.cell_size;

	RNG rng;
	rng.init(uint2(flat & 0xFFFF, flat >> 16), push.frame_seed);

	float3 bentAccum = 0;
	uint skyHits = 0;
	const uint N = max(1u, push.ray_count);

	[loop]
	for (uint i = 0; i < N; ++i)
	{
		// Uniform direction on the FULL sphere (a volume probe floats in air, it has no normal).
		const float2 u = rng.next_float2();
		const float z = 1.0 - 2.0 * u.x;
		const float r = sqrt(saturate(1.0 - z * z));
		const float phi = 2.0 * PI * u.y;
		const float3 dir = float3(r * cos(phi), r * sin(phi), z);

		RayDesc ray;
		ray.Origin = probePos;
		ray.Direction = dir;
		ray.TMin = 0.1;			// small bias so probes sitting on/near a surface don't self-hit
		ray.TMax = FLT_MAX;

		const RayHit hit = TraceRay_Closest(ray, 0xFF, rng);
		if (hit.distance >= FLT_MAX - 1) // miss -> this direction reaches the sky
		{
			bentAccum += dir;
			++skyHits;
		}
	}

	RSIVProbeTransfer outp;
	outp.ao = (float)skyHits / (float)N;
	outp.bentNormal = (skyHits > 0) ? normalize(bentAccum) : float3(0, 1, 0);
	outp.bounceAlbedo = float3(0.35, 0.32, 0.28); // v1 placeholder (TODO: hit-surface material colour)
	outp.pad = 0;
	rsiv_transfer_out[flat] = outp;
}
