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

// Per-species constants (32 bytes). Local space == the prefab mesh space at scale 1.
struct TreeImpostorSpeciesGPU
{
	float centerX;      // bounding-sphere centre of the merged mesh (local space)
	float centerY;
	float centerZ;
	float radius;       // bounding-sphere radius (local space) == billboard half-size

	float fadeStart;    // metres: impostor starts dithering in here (== ObjectComponent::draw_distance)
	uint  sliceBase;    // first atlas slice of this species
	uint  pad0;
	uint  pad1;
};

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
	// Packed RGBA8 with rgb = tint * 0.5 (a multiplier may exceed 1, so the byte range is
	// 0..2 — see TREE_IMPOSTOR_TINT_SCALE), a unused. 0xFFFFFFFF would mean tint 2; the CPU
	// writes 0x80 per channel (= 1.0) for "no tint".
	uint  tint;
};
// Byte-range scale of TreeImpostorInstanceGPU::tint: byte / 255 * TREE_IMPOSTOR_TINT_SCALE.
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

// Resource slots — kept far away from the engine's common bindings (see
// BindCommonResources) exactly like the citizens renderer does.
#define TREE_IMPOSTOR_SLOT_INSTANCES 10
#define TREE_IMPOSTOR_SLOT_SPECIES   11
#define TREE_IMPOSTOR_SLOT_ALBEDO    12
#define TREE_IMPOSTOR_SLOT_NORMAL    13

#endif // SOCREP_SHADERINTEROP_TREEIMPOSTOR_H
