// =============================================================================
// rsiv2_probeUpdateCS.hlsl — PIPELINE STAGE: COMPUTE (async-prepare list, before opaque shading).
//
// RSIV v2 "Probe GI" update (socrep 2026-11-03). One thread GROUP = one probe, one THREAD = one ray.
// No ray tracing hardware and no BVH: rays are marched through a 2.5D world —
//     surface(xz) = max(terrain height, city height)
// where terrain comes from ShaderScene::cdlod_ground and the city height field (building tops,
// rasterized on the CPU from the real meshes) + albedo map are game textures (see the CB).
//
// Per ray:  miss -> sky radiance from the global sky probe (+ an occludable share of the flat
//           ambient);  hit -> Lambert radiance of the hit surface: albedo/PI * (key light * N.L *
//           2.5D shadow march + irradiance of the PREVIOUS volume at the hit = multi-bounce).
// The group projects its 32 radiance samples onto L1 SH (incident radiance, same layout as v1 —
// the cosine convolution happens at sample time in rsivHF) and blends them into the history.
//
// Probes INSIDE a building are relocated to the nearest exterior point (roof or one of the four
// sides) before tracing, so trilinear sampling next to a wall never pulls in a black interior.
// Storage is toroidal per level: texel (x, level*layers + layer, z) holds world column (x, z) mod
// columns. See ShaderInterop_RSIV.h for the field meanings.
// =============================================================================
#include "globals.hlsli"
#include "SH_Lite.hlsli"
#include "ShaderInterop_RSIV.h"

ConstantBuffer<RSIV2UpdateConstants> gi : register(b3);   // RSIV_CBSLOT
PUSHCONSTANT(push, RSIV2UpdatePush);

RWTexture3D<float4> sh_c0 : register(u0);
RWTexture3D<float4> sh_c1 : register(u1);
RWTexture3D<float4> sh_c2 : register(u2);
RWTexture3D<float4> sh_c3 : register(u3);

groupshared float3 gs_origin;
groupshared float3 gs_sh[4][RSIV2_RAYS];

// ── World queries ───────────────────────────────────────────────────────────────────────────────
float TerrainY(float2 xz)
{
	float h;
	return cdlod_ground_height(xz, h) ? h : 0.0;
}
float2 WorldUV(float2 xz)
{
	return (xz - GetScene().cdlod_ground.world_min) / GetScene().cdlod_ground.world_size;
}
float CityY(float2 xz)
{
	[branch]
	if (gi.city_height_texture < 0)
		return RSIV2_NO_BUILDING;
	const float2 uv = WorldUV(xz);
	if (any(uv < 0) || any(uv > 1))
		return RSIV2_NO_BUILDING;
	return bindless_textures_float[descriptor_index(gi.city_height_texture)].SampleLevel(sampler_point_clamp, uv, 0);
}
float SurfaceY(float2 xz)
{
	return max(TerrainY(xz), CityY(xz));
}
float3 Albedo(float2 xz)
{
	[branch]
	if (gi.albedo_texture < 0)
		return 0.25;
	return bindless_textures[descriptor_index(gi.albedo_texture)].SampleLevel(sampler_linear_clamp, saturate(WorldUV(xz)), 0).rgb;
}
float3 TerrainNormal(float2 xz)
{
	const float e = 1.5;
	const float hx = TerrainY(xz + float2(e, 0)) - TerrainY(xz - float2(e, 0));
	const float hz = TerrainY(xz + float2(0, e)) - TerrainY(xz - float2(0, e));
	return normalize(float3(-hx, 2.0 * e, -hz));
}

// Sky radiance (radiance-equivalent, the same quantity GetAmbient returns) arriving from `dir`.
float3 SkyRadiance(float3 dir)
{
	float3 sky = 0;
	[branch]
	if (GetScene().globalprobe >= 0)
	{
		TextureCube<half4> cube = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
		uint2 dim; uint mips;
		cube.GetDimensions(0, dim.x, dim.y, mips);
		sky = cube.SampleLevel(sampler_linear_clamp, dir, max(1u, mips) - 1).rgb;
	}
	return (sky + GetAmbientColor() * gi.flat_ambient_in_sky) * gi.sky_scale;
}

// ── Volume addressing (toroidal) ───────────────────────────────────────────────────────────────
int PosMod(int a, int m) { int r = a % m; return r < 0 ? r + m : r; }

float LevelCell(uint level)   { return level == 0 ? gi.level_cell.x : (level == 1 ? gi.level_cell.z : gi.level_cell2.x); }
float LevelLayerH(uint level) { return level == 0 ? gi.level_cell.y : (level == 1 ? gi.level_cell.w : gi.level_cell2.y); }
int2  LevelOrigin(uint level) { return level == 0 ? gi.level_origin.xy : (level == 1 ? gi.level_origin.zw : gi.level_origin2.xy); }
float4 LevelMarch(uint level) { return level == 0 ? gi.march0 : (level == 1 ? gi.march1 : gi.march2); }

// Irradiance (TRUE E, not /PI) of the previous volume at world point P for normal N, nearest probe,
// level 0 if P is inside its window else level 1. Returns false outside both.
bool PreviousIrradiance(float3 P, float3 N, out float3 E)
{
	E = 0;
	const int D = (int)gi.columns;
	const int L = (int)gi.layers;
	[unroll]
	for (uint level = 0; level < RSIV2_LEVELS; ++level)
	{
		const float cell   = LevelCell(level);
		const float layerH = LevelLayerH(level);
		const int2  origin = LevelOrigin(level);
		const int2  wc     = (int2)round(P.xz / cell);
		const int2  rel    = wc - origin;
		const float ly     = (P.y - TerrainY(P.xz) - RSIV2_GROUND_OFFSET) / layerH;
		if (any(rel < 0) || any(rel >= D) || ly > (float)L - 0.5)
			continue;
		const int layer = clamp((int)round(ly), 0, L - 1);
		const uint3 s = uint3(PosMod(wc.x, D), level * L + layer, PosMod(wc.y, D));
		SH::L1_RGB sh;
		sh.C[0] = (half3)sh_c0[s].rgb;
		sh.C[1] = (half3)sh_c1[s].rgb;
		sh.C[2] = (half3)sh_c2[s].rgb;
		sh.C[3] = (half3)sh_c3[s].rgb;
		E = max(0, (float3)SH::CalculateIrradiance(sh, (half3)N));
		return true;
	}
	return false;
}

// Key light visibility from P (2.5D shadow march).
float KeyVisibility(float3 P)
{
	const float3 L = gi.key_direction;
	if (L.y <= 0.0)
		return 0.0;
	float t = 0.5;
	[loop]
	for (uint i = 0; i < gi.shadow_steps; ++i)
	{
		t += max(0.75, t * 0.2);
		if (t > gi.shadow_max_dist)
			break;
		const float3 p = P + L * t;
		if (p.y < SurfaceY(p.xz))
			return 0.0;
	}
	return 1.0;
}

// Relocate a probe that sits inside a building to the nearest exterior point.
float3 RelocateProbe(float3 P, float cell)
{
	const float top = CityY(P.xz);
	if (P.y >= top - 0.05)
		return P;
	float  best = top + 0.75 - P.y;              // straight up, onto the roof
	float3 bestP = float3(P.x, top + 0.75, P.z);
	static const float2 kDirs[4] = { float2(1, 0), float2(-1, 0), float2(0, 1), float2(0, -1) };
	const float stepLen = 1.5;
	const uint  steps   = (uint)clamp(cell * 3.0 / stepLen, 2.0, 16.0);
	[unroll]
	for (uint d = 0; d < 4; ++d)
	{
		[loop]
		for (uint k = 1; k <= steps; ++k)
		{
			const float dist = k * stepLen;
			if (dist >= best)
				break;
			const float2 xz = P.xz + kDirs[d] * dist;
			if (CityY(xz) < P.y)
			{
				best  = dist + 0.75;
				bestP = float3(P.x + kDirs[d].x * best, P.y, P.z + kDirs[d].y * best);
				break;
			}
		}
	}
	return bestP;
}

// Spherical Fibonacci direction i of n (uniform on the sphere).
float3 FibonacciDir(uint i, uint n)
{
	const float golden = 2.39996323;   // pi * (3 - sqrt 5)
	const float z = 1.0 - (2.0 * i + 1.0) / (float)n;
	const float r = sqrt(saturate(1.0 - z * z));
	const float phi = golden * i;
	return float3(r * cos(phi), z, r * sin(phi));
}

[numthreads(RSIV2_RAYS, 1, 1)]
void main(uint3 Gid : SV_GroupID, uint3 GTid : SV_GroupThreadID)
{
	const uint level = push.level;
	const int  D = (int)gi.columns;
	const int  L = (int)gi.layers;

	// Group -> probe inside the storage box.
	const uint g     = Gid.x;
	const uint bx    = g % push.box_size_x;
	const uint t1    = g / push.box_size_x;
	const uint layer = t1 % (uint)L;
	const uint bz    = t1 / (uint)L;
	if (bz >= push.box_size_z)
		return;   // uniform per group: the whole group leaves together

	const float cell   = LevelCell(level);
	const float layerH = LevelLayerH(level);
	const int2  origin = LevelOrigin(level);
	const int2  s2     = int2((push.box_min_x + bx) % (uint)D, (push.box_min_z + bz) % (uint)D);
	const int2  wc     = origin + int2(PosMod(s2.x - origin.x, D), PosMod(s2.y - origin.y, D));
	const uint3 s      = uint3(s2.x, level * (uint)L + layer, s2.y);

	if (GTid.x == 0)
	{
		const float2 xz = (float2)wc * cell;
		float3 P = float3(xz.x, TerrainY(xz) + RSIV2_GROUND_OFFSET + layer * layerH, xz.y);
		gs_origin = RelocateProbe(P, cell);
	}
	GroupMemoryBarrierWithGroupSync();
	const float3 O = gs_origin;

	// Ray direction: fixed Fibonacci set, randomly rotated every frame (temporal supersampling).
	const float3 f = FibonacciDir(GTid.x, RSIV2_RAYS);
	const float3 dir = normalize(float3(dot(gi.ray_rotation[0].xyz, f), dot(gi.ray_rotation[1].xyz, f), dot(gi.ray_rotation[2].xyz, f)));

	const float4 march = LevelMarch(level);
	float  t = gi.ray_tmin;
	float  stepLen = march.x;
	float3 prevP = O;
	bool   hit = false;
	[loop]
	for (uint i = 0; i < gi.primary_steps; ++i)
	{
		stepLen = max(march.x, t * march.y);
		t += stepLen;
		if (t > march.z)
			break;
		const float3 p = O + dir * t;
		if (p.y < SurfaceY(p.xz))
		{
			hit = true;
			break;
		}
		prevP = p;
	}

	float3 radiance;
	[branch]
	if (hit)
	{
		// Refine: one bisection between the last free point and the first blocked one.
		float3 a = prevP, b = O + dir * t;
		[unroll]
		for (uint k = 0; k < 3; ++k)
		{
			const float3 m = 0.5 * (a + b);
			if (m.y < SurfaceY(m.xz)) b = m; else a = m;
		}
		const float3 H = a;
		const float  terrainY = TerrainY(b.xz);
		const float  cityY    = CityY(b.xz);
		float3 N;
		if (cityY > terrainY)
		{
			// Roof if we came down onto it from above its top, otherwise a wall facing the ray.
			const bool roof = a.y >= cityY - 0.25;
			const float2 h = -dir.xz;
			N = roof ? float3(0, 1, 0)
			         : (dot(h, h) > 1e-6 ? float3(normalize(h).x, 0, normalize(h).y) : float3(0, 1, 0));
		}
		else
		{
			N = TerrainNormal(b.xz);
		}

		const float3 albedo = Albedo(H.xz);
		const float  NdotL  = saturate(dot(N, gi.key_direction));
		float3 E = 0;
		[branch]
		if (NdotL > 0.0)
			E += gi.key_color * NdotL * KeyVisibility(H + N * 0.3);

		float3 Eind;
		if (gi.multi_bounce > 0.0 && PreviousIrradiance(H + N * 0.5, N, Eind))
			E += Eind * gi.multi_bounce;
		else
			E += PI * SkyRadiance(N) * 0.5;   // no history: half the sky dome is a fair guess at a hit

		radiance = albedo / PI * E * gi.bounce_scale;
	}
	else
	{
		radiance = SkyRadiance(dir);
	}
	radiance = clamp(radiance, 0.0, 64.0);   // a stray sun-disc texel must not poison the SH

	// Project onto L1 SH and reduce across the group.
	const SH::L1_RGB shRay = SH::ProjectOntoL1_RGB((half3)dir, (half3)radiance);
	[unroll]
	for (uint c = 0; c < 4; ++c)
		gs_sh[c][GTid.x] = (float3)shRay.C[c];
	GroupMemoryBarrierWithGroupSync();
	[unroll]
	for (uint stride = RSIV2_RAYS / 2; stride > 0; stride >>= 1)
	{
		if (GTid.x < stride)
		{
			[unroll]
			for (uint c = 0; c < 4; ++c)
				gs_sh[c][GTid.x] += gs_sh[c][GTid.x + stride];
		}
		GroupMemoryBarrierWithGroupSync();
	}

	if (GTid.x == 0)
	{
		const float mcWeight = 4.0 * PI / (float)RSIV2_RAYS;   // Monte-Carlo estimate over the sphere
		const float h = push.reset_history != 0 ? 0.0 : gi.hysteresis;
		const float3 n0 = gs_sh[0][0] * mcWeight, n1 = gs_sh[1][0] * mcWeight,
		             n2 = gs_sh[2][0] * mcWeight, n3 = gs_sh[3][0] * mcWeight;
		sh_c0[s] = float4(lerp(n0, sh_c0[s].rgb, h), 1);
		sh_c1[s] = float4(lerp(n1, sh_c1[s].rgb, h), 1);
		sh_c2[s] = float4(lerp(n2, sh_c2[s].rgb, h), 1);
		sh_c3[s] = float4(lerp(n3, sh_c3[s].rgb, h), 1);
	}
}
