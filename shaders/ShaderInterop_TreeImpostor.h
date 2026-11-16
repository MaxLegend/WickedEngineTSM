#ifndef SOCREP_SHADERINTEROP_TREEIMPOSTOR_H
#define SOCREP_SHADERINTEROP_TREEIMPOSTOR_H
#include "ShaderInterop.h"

// =============================================================================
// Tree impostors (socrep) — camera-facing billboards for vegetation that sits
// BEYOND the last mesh LOD / draw_distance of its species.
//
// The atlas is a Texture2DArray baked at runtime from the LOWEST-poly LOD of the
// merged species mesh (TreeImpostorSystem::Bake). Slice layout per species:
//
//     sliceBase + row * azimuths + azimuth
//
// where `row` walks the elevation list (camera pitched DOWN onto the plant) and
// `azimuth` walks a full 360 deg turn around +Y. Capture basis for (a, e):
//     forward = Ry(a) * Rx(e) * (0,0,1)
//     right   = Ry(a) * (1,0,0)          (always horizontal)
//     up      = cross(forward, right)
// The vertex shader rebuilds exactly that basis from the real view direction, so
// the billboard geometry matches the captured silhouette 1:1.
// =============================================================================

// Per-species constants (48 bytes). Local space == the prefab mesh space at scale 1.
struct TreeImpostorSpeciesGPU
{
	float centerX;      // bounding-sphere centre of the merged mesh (local space)
	float centerY;
	float centerZ;
	float radius;       // bounding-sphere radius (local space) == billboard half-size

	float fadeStart;    // metres: impostor starts dithering in here (== ObjectComponent::draw_distance)
	uint  sliceBase;    // first atlas slice of this species
	// FOLIAGE RECOLOR (socrep 2026-10-04): albedo gain that undoes the capture's headroom scale.
	// 1 for an ordinary species; TREE_IMPOSTOR_RECOLOR_GAIN when its materials carry the
	// MATERIAL_USERDATA_FOLIAGE_* sentinels (the capture then stores rgb / that gain).
	float albedoGain;
	// PER-SPECIES HARD CULL (socrep 2026-10-04, former pad1): metres past which this species'
	// billboard (and contact blob) dissolves out for good — e.g. bushes at 150 m while trees run
	// to the horizon. 0 = only the global push.maxDistance applies.
	float maxDistance;

	// SIZE-DEPENDENT CULL (socrep 2026-10-04): metres of cull distance per metre of the plant's
	// bounding-sphere DIAMETER (2 * radius * instance scale). The billboard (and contact blob) of one
	// plant dissolves out at   sizeCull * 2 * radius * scale   — the smaller the plant, the sooner it
	// goes (bushes; trees keep 0). Combined with maxDistance by min(). 0 = no size cut.
	float sizeCull;
	float pad0;
	float pad1;
	float pad2;
};

// The recoloured leaf texel has mean brightness 1 and peaks well above it; the capture target is
// UNORM, so the capture stores it scaled down by this and the runtime scales it back up.
#define TREE_IMPOSTOR_RECOLOR_GAIN 2.0f

// Per placed plant (28 bytes). One of these per tree in the world, so it stays lean.
struct TreeImpostorInstanceGPU
{
	float posX;         // trunk base, world space
	float posY;
	float posZ;
	float scale;
	float yaw;          // radians, around +Y
	uint  species;      // index into the species buffer
	// BIOME TINT (socrep): the same per-plant albedo multiplier the mesh tree carries in its
	// ObjectComponent::color, so a stand keeps its colour when it switches to billboards.
	// Packed RGBA8, SQRT-encoded since 2026-10-04: byte = sqrt(tint / TREE_IMPOSTOR_TINT_SCALE) * 255
	// (a multiplier may exceed 1, so the range is 0..2), a unused. With the foliage recolour this
	// is the averaged GROUND colour (0.01..0.3), where a linear byte lost ~15 % of a dark channel.
	// "No tint" (1.0) = byte 180 per channel.
	uint  tint;
};
// Range of TreeImpostorInstanceGPU::tint: (byte / 255)^2 * TREE_IMPOSTOR_TINT_SCALE.
#define TREE_IMPOSTOR_TINT_SCALE 2.0f

// Push constants for the billboard draw (48 byte budget — this is 40).
struct TreeImpostorPushConstants
{
	uint  azimuths;      // captured yaw steps per elevation row
	uint  elevations;    // captured elevation rows
	float elevMinRad;    // elevation of row 0
	float elevMaxRad;    // elevation of the last row

	float maxDistance;   // hard cull distance (metres), 0 = no limit
	float alphaRef;      // alpha-test threshold against the atlas alpha
	float brightness;    // albedo multiplier, lets the far forest be tuned against the mesh trees
	uint  flags;         // TREE_IMPOSTOR_FLAG_*

	float occlusion;     // how dark the crown core / underside gets (1 = no crown AO at all)
	float variation;     // per-plant tint spread; 0 = every impostor of a species is identical
};

#define TREE_IMPOSTOR_FLAG_BLEND_SLICES (1u << 0)   // bilinear blend over azimuth x elevation
#define TREE_IMPOSTOR_FLAG_DEBUG_TINT   (1u << 1)   // paint impostors magenta (diagnostics)

// Push constants for the fake ground-shadow blob (48 byte budget — this is 32).
// The blob is NOT a shadow: it is a ground-hugging darkening disc that gives the
// billboard a contact point. Real cascades never reach impostor distances, and
// without a contact the far forest reads as stickers pasted onto the terrain.
struct TreeImpostorShadowPushConstants
{
	float strength;      // peak darkening at the blob centre (0..1, multiplicative)
	float radiusScale;   // blob radius as a fraction of the species crown radius
	float liftScale;     // how far the quad floats over the plant's ground point, in radii
	float stretchMax;    // cap on the slide/stretch a low sun may apply, in radii

	float maxDistance;   // hard cull, metres (0 = no limit)
	float pad0;
	float pad1;
	float pad2;
};

// GPU CULL (socrep 2026-10-04) — treeImpostorCull_cS, prepass command list, once per frame.
// Before it the billboard draw was DrawInstanced(6, plantCount): every plant of the map ran the VS
// every frame, the ones behind the camera included (the rasteriser threw them away only AFTER the
// vertex work). The cull pass keeps a plant iff its distance band (past the mesh hand-over, before
// the per-species and global cuts) AND its bounding sphere vs the main camera frustum pass, writes
// the survivors' indices compacted into TREE_IMPOSTOR_SLOT_VISIBLE and counts them into an
// IndirectDrawArgsInstanced; both draws (contact blob + billboard) are DrawInstancedIndirect over
// that list, so SV_InstanceID indexes the VISIBLE list, not the instance buffer.
// 48-byte push budget — this is 16.
struct TreeImpostorCullPushConstants
{
	uint  instanceCount;   // records in the instance buffer
	float maxDistance;     // global hard cull (metres), 0 = none — == TreeImpostorPushConstants::maxDistance
	float radiusScale;     // cull-sphere radius in CROWN radii (> 1 while the contact blob reaches past the crown)
	uint  pad0;
};
#define TREE_IMPOSTOR_CULL_THREADS 64

// Resource slots — kept far away from the engine's common bindings (see
// BindCommonResources) exactly like the citizens renderer does.
#define TREE_IMPOSTOR_SLOT_SURFACE   8
#define TREE_IMPOSTOR_SLOT_SSS       9
#define TREE_IMPOSTOR_SLOT_INSTANCES 10
#define TREE_IMPOSTOR_SLOT_SPECIES   11
#define TREE_IMPOSTOR_SLOT_ALBEDO    12
#define TREE_IMPOSTOR_SLOT_NORMAL    13
#define TREE_IMPOSTOR_SLOT_VISIBLE   14   // StructuredBuffer<uint>: compacted indices into the instance buffer
// MESH RESIDENCY (socrep 2026-10-04): one bit per instance, 1 = the plant currently owns its ECS
// mesh object (TreesSystem::UpdateResidency keeps objects only near the camera). A plant WITHOUT
// a mesh is drawn as a full billboard at any distance — the hand-over band applies only to
// plants whose mesh exists, so a plant still waiting for its object never leaves a hole.
#define TREE_IMPOSTOR_SLOT_RESIDENT  15   // StructuredBuffer<uint>, bit (index & 31) of word (index >> 5)
// Cull pass UAVs.
#define TREE_IMPOSTOR_UAV_VISIBLE    0    // RWStructuredBuffer<uint>
#define TREE_IMPOSTOR_UAV_ARGS       1    // RWByteAddressBuffer: IndirectDrawArgsInstanced, InstanceCount at byte 4

#endif // SOCREP_SHADERINTEROP_TREEIMPOSTOR_H
