// =============================================================================
// treeImpostorCull_cS.hlsl — COMPUTE stage, far-forest billboard culling (socrep 2026-10-04).
//
// Runs once per frame in the prepass command list, with the MAIN camera bound, before the
// billboard / contact-blob draws of the opaque pass. One thread per placed plant:
//
//   keep  <=>  past the mesh hand-over  (some part of the plant is beyond fadeStart)
//          AND before the per-species cut and the global maxDistance
//          AND its bounding sphere intersects the camera frustum
//
// Survivors are appended (one atomic per wave) to g_visible, and their count goes into the
// InstanceCount of the IndirectDrawArgsInstanced the draws consume. The CPU cleared it to
// {6, 0, 0, 0} right before this dispatch.
//
// The tests are CONSERVATIVE against both vertex shaders, so a culled plant could never have
// produced a pixel:
//   * billboard (treeImpostor_vS) measures from the crown-sphere centre, the contact blob
//     (treeImpostorShadow_vS) from the trunk base — the base lies inside the crown sphere, so
//     every distance test is widened by one crown radius;
//   * the billboard's visible texels lie inside the crown sphere (the atlas tile IS that
//     sphere's orthographic projection); the blob reaches further, which the CPU folds into
//     push.radiusScale.
// The VS keep their own fade / degenerate path: they still dither the hand-over band.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_TreeImpostor.h"

PUSHCONSTANT(push, TreeImpostorCullPushConstants);

StructuredBuffer<TreeImpostorInstanceGPU> g_instances : register(t10);   // TREE_IMPOSTOR_SLOT_INSTANCES
StructuredBuffer<TreeImpostorSpeciesGPU>  g_species   : register(t11);   // TREE_IMPOSTOR_SLOT_SPECIES
StructuredBuffer<uint>                    g_meshResident : register(t15); // TREE_IMPOSTOR_SLOT_RESIDENT

RWStructuredBuffer<uint> g_visible : register(u0);   // TREE_IMPOSTOR_UAV_VISIBLE
RWByteAddressBuffer      g_args    : register(u1);   // TREE_IMPOSTOR_UAV_ARGS

[numthreads(TREE_IMPOSTOR_CULL_THREADS, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	const uint index = DTid.x;
	bool visible = false;

	[branch]
	if (index < push.instanceCount)
	{
		const TreeImpostorInstanceGPU inst = g_instances[index];
		const TreeImpostorSpeciesGPU  sp   = g_species[inst.species];

		// Crown-sphere centre in world space — the same expression as treeImpostor_vS.
		const float sy = sin(inst.yaw);
		const float cy = cos(inst.yaw);
		const float3 lc = float3(sp.centerX, sp.centerY, sp.centerZ) * inst.scale;
		const float3 centre = float3(inst.posX, inst.posY, inst.posZ) +
			float3(cy * lc.x + sy * lc.z, lc.y, -sy * lc.x + cy * lc.z);
		const float radiusWorld = sp.radius * inst.scale;

		const float dist = distance(GetCamera().position, centre);

		// Distance band. Nearer than fadeStart the mesh tree is drawn by the engine and the
		// billboard fade is 0 — the bulk of the work the old full-buffer draw wasted. A plant
		// with NO mesh object (residency: far, or not activated yet) is a billboard at any range.
		const bool meshResident = ((g_meshResident[index >> 5] >> (index & 31u)) & 1u) != 0;
		const bool pastMesh   = !meshResident || dist + radiusWorld > sp.fadeStart;
		// Per-plant cut = min(absolute per-species cut, size cut). The size cut (bushes) scales with the
		// plant's own bounding-sphere diameter, so a small bush leaves the render sooner than a big one.
		float plantCut = sp.maxDistance > 0.0f ? sp.maxDistance : 3.0e38f;
		if (sp.sizeCull > 0.0f)
			plantCut = min(plantCut, sp.sizeCull * 2.0f * radiusWorld);
		const bool beforeCut  = dist - radiusWorld < plantCut;
		const bool beforeFar  = push.maxDistance <= 0.0f || dist - radiusWorld < push.maxDistance;

		ShaderSphere sphere;
		sphere.center = centre;
		sphere.radius = radiusWorld * push.radiusScale;

		visible = pastMesh && beforeCut && beforeFar && GetCamera().frustum.intersects(sphere);
	}

	// Compacting append, one atomic per wave (the engine's impostor_prepareCS pattern).
	const uint waveAppendCount = WaveActiveCountBits(visible);
	uint waveOffset = 0;
	if (WaveIsFirstLane() && waveAppendCount > 0)
	{
		g_args.InterlockedAdd(4, waveAppendCount, waveOffset);   // IndirectDrawArgsInstanced::InstanceCount
	}
	waveOffset = WaveReadLaneFirst(waveOffset);

	[branch]
	if (visible)
	{
		g_visible[waveOffset + WavePrefixCountBits(visible)] = index;
	}
}
