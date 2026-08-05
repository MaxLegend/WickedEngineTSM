#include "globals.hlsli"
#include "ShaderInterop_SSRC.h"

// Screen-Space Radiance Cascades — gather pass (socrep). Reconstructs world position + normal from
// the linear depth buffer, then for each hemisphere direction marches a screen-space radiance
// interval front-to-back (transmittance accumulation — the RC merge operator's core), sampling the
// lit colour buffer where the ray is occluded by a nearer surface. Writes indirect diffuse to rtSSGI
// (shading multiplies by receiver albedo via texture_ssgi_index). All I/O is bindless (descriptors
// in the CB) so no engine binding is needed beyond BindCommonResources.

ConstantBuffer<SSRCConstants> ssrc : register(b3); // SSRC_CBSLOT

float ssrc_depth(int2 p)
{
	p = clamp(p, int2(0, 0), int2(ssrc.resolution) - 1);
	return bindless_textures[descriptor_index(ssrc.lineardepth_srv)].Load(int3(p, 0)).r;
}
float3 ssrc_world(int2 p, float lin)
{
	return GetCamera().screen_to_world(float4(float2(p) + 0.5, 0.0, lin));
}

[numthreads(SSRC_GROUPSIZE, SSRC_GROUPSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (any(DTid.xy >= ssrc.resolution))
		return;
	const int2 pix = int2(DTid.xy);
	RWTexture2D<float4> outTex = bindless_rwtextures[descriptor_index(ssrc.output_uav)];

	const float lin = ssrc_depth(pix);
	if (lin <= 0.0)
	{
		outTex[pix] = float4(0, 0, 0, 1); // background / sky — not shaded through this slot
		return;
	}

	const float3 P = ssrc_world(pix, lin);
	// Reconstruct a world normal from depth derivatives (avoids gbuffer normal decode).
	const float3 Px = ssrc_world(pix + int2(1, 0), ssrc_depth(pix + int2(1, 0)));
	const float3 Py = ssrc_world(pix + int2(0, 1), ssrc_depth(pix + int2(0, 1)));
	float3 N = cross(Px - P, Py - P);
	if (dot(N, N) < 1e-8) { outTex[pix] = float4(0, 0, 0, 1); return; }
	N = normalize(N);
	if (dot(N, GetCamera().position - P) < 0.0)
		N = -N;

	RNG rng;
	rng.init(DTid.xy, ssrc.frame_index);

	const uint D = max(1u, ssrc.num_dirs);
	const uint S = max(1u, ssrc.num_steps);
	const float dt = ssrc.max_distance / (float)S;

	half3 accum = (half3)0;
	[loop]
	for (uint di = 0; di < D; ++di)
	{
		const float3 dir = mul(hemispherepoint_cos(rng.next_float(), rng.next_float()), get_tangentspace(N));

		half transmittance = (half)1;
		float t = dt * 0.5;
		[loop]
		for (uint s = 0; s < S; ++s)
		{
			const float3 p = P + dir * t;
			float4 clip = mul(GetCamera().view_projection, float4(p, 1));
			if (clip.w <= 0.0) break;
			const float2 suv = clip.xy / clip.w * float2(0.5, -0.5) + 0.5;
			if (any(suv < 0.0) || any(suv > 1.0)) break;

			const int2 sp = int2(suv * float2(ssrc.resolution));
			const float sceneLin = ssrc_depth(sp);
			const float diff = clip.w - sceneLin; // ray depth minus scene depth (both linear view)
			if (diff > 0.02 && diff < ssrc.thickness)
			{
				// The ray passed behind a surface facing the sampled column -> pick up its radiance.
				const half3 c = (half3)bindless_textures[descriptor_index(ssrc.color_srv)].Load(int3(sp, 0)).rgb;
				accum += transmittance * c;
				transmittance = (half)0;
				break;
			}
			t += dt;
		}
	}

	const half3 indirect = accum / (half)D * (half)ssrc.intensity;
	outTex[pix] = float4(max((half3)0, indirect), 1);
}
