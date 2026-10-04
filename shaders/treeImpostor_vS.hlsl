// =============================================================================
// treeImpostor_vS.hlsl — VERTEX stage of the far-forest billboards (socrep).
//
// One DrawInstanced(6, plantCount): every distant plant is a single quad rebuilt
// on the exact basis its atlas slice was captured on, so the billboard silhouette
// lines up with the mesh LOD it replaces.
//
//   capture(a, e):  forward = Ry(a) * Rx(e) * (0,0,1)
//                   right   = Ry(a) * (1,0,0)      (horizontal by construction)
//                   up      = cross(forward, right)
//
// The elevation used for the GEOMETRY is clamped to the captured range together
// with the slice index — an unclamped quad under a top-down camera would lay a
// side-view of the tree flat on the ground.
//
// The draw is DrawInstancedIndirect over the list treeImpostorCull_cS compacted this
// frame (socrep 2026-10-04): SV_InstanceID indexes g_visible, which holds the real
// instance index — plants behind the camera / nearer than the hand-over never reach this
// shader. The fade below still dithers the hand-over band, and the degenerate path stays
// as the exact per-vertex guard (the cull is conservative by one crown radius).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_TreeImpostor.h"

PUSHCONSTANT(push, TreeImpostorPushConstants);

StructuredBuffer<TreeImpostorInstanceGPU> g_instances : register(t10);
StructuredBuffer<TreeImpostorSpeciesGPU>  g_species   : register(t11);
StructuredBuffer<uint>                    g_visible   : register(t14);   // TREE_IMPOSTOR_SLOT_VISIBLE
StructuredBuffer<uint>                    g_meshResident : register(t15); // TREE_IMPOSTOR_SLOT_RESIDENT

struct VSOutput
{
	float4 pos      : SV_POSITION;
	float3 worldPos : TEXCOORD0;
	float2 uv       : TEXCOORD1;
	nointerpolation uint4  slices  : TEXCOORD2;   // (a0r0, a1r0, a0r1, a1r1)
	nointerpolation float4 params  : TEXCOORD3;   // x = azimuth t, y = elevation t, z = fade, w = unused
	nointerpolation float2 yawSC   : TEXCOORD4;   // sin/cos of the plant yaw (rotates the baked normal)
	nointerpolation float3 tint    : TEXCOORD5;   // per-plant albedo multiplier (variation x albedoGain)
	nointerpolation float3 plantColor : TEXCOORD6; // instance colour (ground colour / biome tint), x foliage mask in the PS
};

// Deterministic per-instance hash. Must be stable frame to frame or the far forest
// would shimmer — so it is fed the plant's slot in the static instance buffer, NOT
// SV_InstanceID (that one is the position in this frame's cull list and changes as the
// camera turns).
uint TreeImpostorHash(uint x)
{
	x = x * 747796405u + 2891336453u;
	x ^= x >> 15;
	x *= 2246822519u;
	x ^= x >> 13;
	return x;
}

// Two triangles, y grows DOWNWARD in texture space.
static const float2 kCorners[6] =
{
	float2(0, 0), float2(1, 0), float2(0, 1),
	float2(0, 1), float2(1, 0), float2(1, 1),
};

VSOutput main(uint vid : SV_VertexID, uint iid : SV_InstanceID)
{
	VSOutput o = (VSOutput)0;

	// iid walks the frame's VISIBLE list; `index` is the plant's stable slot in the instance
	// buffer — the per-plant hash below must use it, or the tint would follow the cull order.
	const uint index = g_visible[iid];
	const TreeImpostorInstanceGPU inst = g_instances[index];
	const TreeImpostorSpeciesGPU  sp   = g_species[inst.species];

	const float sy = sin(inst.yaw);
	const float cy = cos(inst.yaw);

	// Local-space bounding-sphere centre -> world (plant yaw + uniform scale).
	const float3 lc = float3(sp.centerX, sp.centerY, sp.centerZ) * inst.scale;
	const float3 centre = float3(inst.posX, inst.posY, inst.posZ) +
		float3(cy * lc.x + sy * lc.z, lc.y, -sy * lc.x + cy * lc.z);

	const float3 toCam = GetCamera().position - centre;
	const float  dist  = length(toCam);
	const float3 dn    = dist > 1e-4f ? toCam / dist : float3(0, 0, 1);

	// Cross-dissolve band: starts where the mesh starts dithering out
	// (ObjectComponent::draw_distance) and ends where the engine culls it
	// (draw_distance + object radius), so there is never a gap with no tree.
	const float radiusWorld = sp.radius * inst.scale;
	const float fadeEnd = sp.fadeStart + max(4.0f, radiusWorld);
	float fade = saturate((dist - sp.fadeStart) / max(1.0f, fadeEnd - sp.fadeStart));
	// No mesh object for this plant (TreesSystem mesh residency): nothing to hand over to —
	// the billboard is the plant, fully, at any distance.
	if (((g_meshResident[index >> 5] >> (index & 31u)) & 1u) == 0)
		fade = 1.0f;
	// Per-species far cull (socrep 2026-10-04): dither-dissolve OUT over the last
	// max(8 m, 2 crown radii) before sp.maxDistance instead of popping.
	// Per-plant cut = min(absolute per-species cut, size cut): the size cut (bushes) is proportional
	// to the plant's bounding-sphere diameter, so a small bush dissolves out sooner than a big one.
	float plantCut = sp.maxDistance > 0.0f ? sp.maxDistance : 3.0e38f;
	if (sp.sizeCull > 0.0f)
		plantCut = min(plantCut, sp.sizeCull * 2.0f * radiusWorld);
	if (plantCut < 1.0e38f)
		fade *= saturate((plantCut - dist) / max(8.0f, 2.0f * radiusWorld));

	const bool culled = (fade <= 0.0f) ||
		(push.maxDistance > 0.0f && dist > push.maxDistance);
	if (culled)
	{
		// Degenerate: every vertex of both triangles lands on the same point.
		o.pos = float4(0, 0, 0, 1);
		return o;
	}

	// --- view direction in the plant's LOCAL frame (undo yaw) ---------------
	const float3 dl = float3(cy * dn.x - sy * dn.z, dn.y, sy * dn.x + cy * dn.z);
	const float elev = asin(clamp(dl.y, -1.0f, 1.0f));
	const float azim = atan2(-dl.x, -dl.z);           // capture forward == -dl

	// --- atlas slice selection ---------------------------------------------
	const uint  azimuths = max(1u, push.azimuths);
	const float aFrac = frac(azim * (1.0f / (2.0f * PI)) + 1.0f) * (float)azimuths;
	const uint  a0 = min((uint)aFrac, azimuths - 1);
	const uint  a1 = (a0 + 1) % azimuths;
	const float ta = frac(aFrac);

	const uint elevations = max(1u, push.elevations);
	float eFrac = 0.0f;
	if (elevations > 1)
	{
		const float span = max(1e-4f, push.elevMaxRad - push.elevMinRad);
		eFrac = saturate((elev - push.elevMinRad) / span) * (float)(elevations - 1);
	}
	const uint  r0 = min((uint)eFrac, elevations - 1);
	const uint  r1 = min(r0 + 1, elevations - 1);
	const float te = frac(eFrac);

	o.slices = uint4(
		sp.sliceBase + r0 * azimuths + a0,
		sp.sliceBase + r0 * azimuths + a1,
		sp.sliceBase + r1 * azimuths + a0,
		sp.sliceBase + r1 * azimuths + a1);
	o.params = float4(ta, te, fade, 0);
	o.yawSC  = float2(sy, cy);

	// --- per-plant tint ------------------------------------------------------
	// A stand of mesh trees is never one colour: species, scale and self-shadowing
	// all differ per plant. Impostors of one species share a single atlas slice, so
	// without this the far forest is one flat sheet of the same green — which is
	// exactly what gives the "stickers" impression. Two knobs of the same hash:
	// overall brightness down from 1, and a warm<->cool swing across the greens.
	const uint  hash = TreeImpostorHash(index);
	const float rBright = (float)(hash & 0xFFFFu) * (1.0f / 65535.0f);
	const float rHue    = (float)((hash >> 16) & 0xFFFFu) * (1.0f / 65535.0f);
	const float3 warmCool = lerp(float3(1.08f, 1.00f, 0.86f), float3(0.90f, 0.99f, 1.06f), rHue);
	o.tint = (1.0f - push.variation * rBright) *
	         lerp(float3(1, 1, 1), warmCool, saturate(push.variation * 3.0f));
	// BIOME TINT — the per-plant multiplier the mesh tree wears in ObjectComponent::color,
	// carried over so the far forest keeps the biome's colour instead of snapping back to
	// the untinted atlas at the impostor switch. Packed RGBA8, byte range 0..2 (see interop).
	// Kept SEPARATE from o.tint: the PS applies it only where the atlas foliage mask says "leaf"
	// (normal.a), so the bark of a recoloured species keeps its own colour as on the mesh tree.
	// With the recolour on this IS the averaged ground colour (TreesSystem::FoliageColorAt).
	// SQRT-encoded bytes (TreeImpostorSystem::AddInstance): square back, then the 0..2 range.
	const float3 tintEnc = float3(
		(float)((inst.tint >>  0) & 0xFFu),
		(float)((inst.tint >>  8) & 0xFFu),
		(float)((inst.tint >> 16) & 0xFFu)) * (1.0f / 255.0f);
	o.plantColor = tintEnc * tintEnc * TREE_IMPOSTOR_TINT_SCALE;
	// FOLIAGE RECOLOR: undo the capture's headroom scale (1 for an ordinary species).
	o.tint *= sp.albedoGain;

	// --- billboard basis == capture basis at the CLAMPED elevation ----------
	const float eClamped = clamp(elev, push.elevMinRad, push.elevMaxRad);
	const float ce = cos(eClamped);
	const float se = sin(eClamped);
	const float3 fLocal = float3(sin(azim) * ce, -se, cos(azim) * ce);
	const float3 fwd = float3(cy * fLocal.x + sy * fLocal.z, fLocal.y, -sy * fLocal.x + cy * fLocal.z);

	float3 right = cross(float3(0, 1, 0), fwd);
	const float rlen = length(right);
	right = rlen > 1e-4f ? right / rlen : float3(1, 0, 0);
	const float3 up = cross(fwd, right);

	const float2 corner = kCorners[vid];
	const float3 world = centre +
		right * ((corner.x * 2.0f - 1.0f) * radiusWorld) +
		up    * ((1.0f - corner.y * 2.0f) * radiusWorld);

	o.worldPos = world;
	o.uv       = corner;
	o.pos      = mul(GetCamera().view_projection, float4(world, 1.0f));
	return o;
}
