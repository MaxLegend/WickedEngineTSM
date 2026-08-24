// =============================================================================
// treeImpostorShadow_vS.hlsl — VERTEX stage of the far-forest contact blobs.
//
// One ground-hugging quad per distant plant. It is deliberately NOT a shadow:
// the sun cascades stop long before impostor range, and re-running them out there
// would cost far more than the effect is worth. What the eye actually misses at
// that distance is the CONTACT — without a dark patch under it, a billboard reads
// as a sticker glued onto the terrain. So this draws an oriented ellipse on the
// ground, slid and stretched along the sun's horizontal direction, and the pixel
// shader just multiplies the already-shaded ground down a little.
//
// The plant's own Y IS the terrain height at its position (TreesSystem places and
// reprojects plants onto the heightfield), so the quad needs no terrain lookup —
// it sits at that height plus a small lift and depth-tests against the terrain the
// Z-prepass already wrote. On a slope the uphill half loses the depth test, which
// is exactly what a shadow running into rising ground should do.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_TreeImpostor.h"

PUSHCONSTANT(push, TreeImpostorShadowPushConstants);

StructuredBuffer<TreeImpostorInstanceGPU> g_instances : register(t10);
StructuredBuffer<TreeImpostorSpeciesGPU>  g_species   : register(t11);

struct VSOutput
{
	float4 pos      : SV_POSITION;
	float3 worldPos : TEXCOORD0;
	float2 local    : TEXCOORD1;   // [-1,1] across the ellipse, for the radial falloff
	nointerpolation float strength : TEXCOORD2;
};

static const float2 kCorners[6] =
{
	float2(-1, -1), float2(1, -1), float2(-1, 1),
	float2(-1,  1), float2(1, -1), float2( 1, 1),
};

VSOutput main(uint vid : SV_VertexID, uint iid : SV_InstanceID)
{
	VSOutput o = (VSOutput)0;

	const TreeImpostorInstanceGPU inst = g_instances[iid];
	const TreeImpostorSpeciesGPU  sp   = g_species[inst.species];

	const float3 base = float3(inst.posX, inst.posY, inst.posZ);
	const float crownRadius = sp.radius * inst.scale;
	const float blobRadius  = crownRadius * push.radiusScale;

	const float dist = distance(GetCamera().position, base);

	// Same cross-dissolve band as the billboard, so the blob appears with the tree.
	const float fade = saturate((dist - sp.fadeStart) / max(1.0f, crownRadius));

	const float3 sun = (float3)GetSunDirection();   // points TOWARDS the sun
	// A sun near the horizon would cast a shadow hundreds of metres long, which this
	// approximation cannot represent at all — fade the hint out instead of lying.
	const float sunUp = saturate(sun.y * 5.0f);

	if (fade <= 0.0f || blobRadius <= 0.0f || sunUp <= 0.0f ||
		(push.maxDistance > 0.0f && dist > push.maxDistance))
	{
		o.pos = float4(0, 0, 0, 1);   // degenerate: all six vertices coincide
		return o;
	}

	// Horizontal sun direction -> the direction the shadow runs, and how far.
	const float2 sunFlat = sun.xz;
	const float  sunFlatLen = length(sunFlat);
	const float2 shadowDir = sunFlatLen > 1e-4f ? (-sunFlat / sunFlatLen) : float2(1, 0);
	const float  slide = min(sunFlatLen / max(sun.y, 0.15f), push.stretchMax);

	const float3 axisLong = float3(shadowDir.x, 0, shadowDir.y);
	const float3 axisWide = float3(-shadowDir.y, 0, shadowDir.x);

	const float3 centre = base
		+ axisLong * (blobRadius * slide * 0.5f)
		+ float3(0, crownRadius * push.liftScale, 0);

	const float halfLong = blobRadius * (1.0f + slide * 0.5f);
	const float halfWide = blobRadius;

	const float2 corner = kCorners[vid];
	const float3 world = centre + axisLong * (corner.x * halfLong) + axisWide * (corner.y * halfWide);

	o.worldPos = world;
	o.local    = corner;
	o.strength = fade * sunUp * push.strength;
	o.pos      = mul(GetCamera().view_projection, float4(world, 1.0f));
	return o;
}
