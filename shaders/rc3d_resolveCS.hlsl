#include "globals.hlsli"
#include "SH_Lite.hlsli"
#include "rc_common.hlsli"
#include "ShaderInterop_RC.h"

// RC3D resolve (socrep) — Compute stage. Projects cascade 0's per-probe DIRECTIONAL radiance into L1
// spherical harmonics and writes the 4 coefficient volumes. Shading samples these exactly like RSIV
// (SH::CalculateIrradiance in rsivHF does the cosine convolution at sample time).

ConstantBuffer<RC3DResolveConstants> rc : register(b3); // RC3D_CBSLOT
StructuredBuffer<float4> rc_cascade0 : register(t0);    // rgb radiance, w transmittance
RWTexture3D<float4> rc_out_c0 : register(u0);
RWTexture3D<float4> rc_out_c1 : register(u1);
RWTexture3D<float4> rc_out_c2 : register(u2);
RWTexture3D<float4> rc_out_c3 : register(u3);

[numthreads(RC3D_RESOLVE_GROUPSIZE, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint probeCount = rc.cascade_dims.x * rc.cascade_dims.y * rc.cascade_dims.z;
	const uint probeFlat = DTid.x;
	if (probeFlat >= probeCount)
		return;

	const uint3 coord = uint3(
		probeFlat % rc.cascade_dims.x,
		(probeFlat / rc.cascade_dims.x) % rc.cascade_dims.y,
		probeFlat / (rc.cascade_dims.x * rc.cascade_dims.y));

	const uint dirCount = rc.dir_side * rc.dir_side;
	const half solidAngle = (half)(4.0 * PI / (float)dirCount);

	SH::L1_RGB sh = SH::L1_RGB::Zero();
	[loop]
	for (uint d = 0; d < dirCount; ++d)
	{
		const uint2 cell = rc_dir_unflatten(d, rc.dir_side);
		const half3 dir = (half3)rc_dir_from_index(cell, rc.dir_side);
		const half3 rad = (half3)rc_cascade0[probeFlat * dirCount + d].rgb;
		sh = SH::Add(sh, SH::Multiply(SH::ProjectOntoL1_RGB(dir, rad), (half3)solidAngle));
	}

	// Store RAW radiance SH; the master intensity is applied at sample time (rsivHF reads
	// GetScene().rc3d.intensity), matching RSIV — do not double-apply it here.
	rc_out_c0[coord] = float4(sh.C[0], 0);
	rc_out_c1[coord] = float4(sh.C[1], 0);
	rc_out_c2[coord] = float4(sh.C[2], 0);
	rc_out_c3[coord] = float4(sh.C[3], 0);
}
