#pragma once
#include "ShaderInterop.h"

// ============================================================================
// TERRAIN DECAL / MICRO-DETAIL OVERLAY
//
// Noise-masked layers blended in terrainCDLOD_PS on top of the virtual texture. Originally a
// single "moss patch" texture stamp; now the terrain's whole mid-scale variation layer.
//
// WHY IT EXISTS AT ALL — the missing scale band:
//   The terrain gets its look from three sources and they left a hole in the middle.
//     ~0.1 m   material DDS texels
//     ~64 m    one material tile repeat
//     600/1400 m  macro tint (TerrainMacroTint)
//   Nothing produced variation between roughly 5 m and 50 m, which is exactly the band the eye
//   reads as "terrain" — patches of bare soil, scrub clumps, rock breaking through a ridge,
//   erosion streaks down a slope. Without it the ground reads as one evenly painted sheet no
//   matter how sharp the textures are. The blendmap cannot fill it either: it is stored at mesh
//   resolution (2048 across a 16 km map = 8 m per texel), so every material transition it can
//   express is an 8 m blob.
//
// COST MODEL — this runs per pixel in the terrain's hot pixel shader, so the layers do NOT each
// evaluate their own noise. THREE shared FBM fields are computed once per pixel (macro / mid /
// fine) and every layer picks one, applies its own threshold, and is then narrowed by GATES
// (slope, height, curvature). The gates are what make layers look unrelated, not separate noise:
// rock on steep convex ground and scrub on gentle mid-altitude ground share a field yet never
// coincide. A layer may still request its own FBM (TERRAIN_DECAL_FIELD_OWN) when it genuinely
// needs a different frequency — pay for it deliberately.
//
// A layer with albedoDesc < 0 costs NO texture fetch: it only tints, perturbs the normal from
// the noise gradient, and biases roughness/AO. Those are the cheap layers and most of them are.
// ============================================================================

#define TERRAIN_DECAL_MAX_LAYERS 8

// --- TerrainDecalLayer::flags ---
#define TERRAIN_DECAL_FLAG_INVERT     (1u << 0) // use (1 - mask): carve holes instead of spots
#define TERRAIN_DECAL_FLAG_FLOW       (1u << 1) // stretch the mask along the downhill direction
                                                // (erosion streaks); costs one extra FBM
// Which shared noise field feeds the mask (bits 4-5).
#define TERRAIN_DECAL_FIELD_SHIFT     4u
#define TERRAIN_DECAL_FIELD_MASK      3u
#define TERRAIN_DECAL_FIELD_MACRO     0u  // ~80 m blobs  — broad soil/colour regions
#define TERRAIN_DECAL_FIELD_MID       1u  // ~18 m patches — the main "missing band"
#define TERRAIN_DECAL_FIELD_FINE      2u  // ~6 m  speckle — close-up breakup
#define TERRAIN_DECAL_FIELD_OWN       3u  // own FBM at noiseFrequency (extra cost)

struct TerrainDecalLayer
{
    int   albedoDesc;         // bindless SRV; < 0 = tint-only layer (no texture fetch)
    int   normalDesc;         // bindless SRV; < 0 = no normal map
    float tileScale;          // texture tile size RELATIVE to the terrain material tile (1 = same)
    float opacity;            // max blend [0..1]

    float noiseFrequency;     // only used by TERRAIN_DECAL_FIELD_OWN (1/featureSize)
    float noiseSeedOffset;    // per-layer seed offset
    float noiseThreshold;     // FBM cutoff: lower = more coverage
    float noiseEdgeSoftness;  // smoothstep half-width at the threshold

    uint  flags;              // TERRAIN_DECAL_FLAG_* | field << TERRAIN_DECAL_FIELD_SHIFT
    float slopeMin;           // gate on 1 - N.y  (0 = flat, 1 = vertical)
    float slopeMax;
    float slopeSoftness;      // <= 0 disables the slope gate entirely

    float heightMin;          // gate on world Y, metres
    float heightMax;
    float heightSoftness;     // <= 0 disables the height gate entirely
    float curvatureGate;      // 0 = off; > 0 keeps CONVEX ground (ridges), < 0 keeps CONCAVE
                              // (gullies). |value| is the strength of the selection.

    float3 tintColor;         // MULTIPLIED into albedo (keeps the underlying texture detail)
    float tintStrength;       // 0 = no tint

    float roughnessDelta;     // added to surface roughness, scaled by the mask
    float aoDelta;            // added to baked AO, scaled by the mask
    float normalStrength;     // perturb the normal by the noise field's gradient
    float distFadeEnd;        // world metres at which this layer is gone; 0 = never fades
};

// Dedicated CB — does NOT touch CDLODTerrainCB
CBUFFER(TerrainDecalCB, CBSLOT_TERRAIN_DECAL)
{
    uint  layerCount;         // 0 = system inactive
    uint  noiseSeed;          // global seed
    uint  noiseOctaves;       // FBM octaves for the shared fields (3 = fast, 4 = organic)
    float decalWarpAmount;    // world metres of low-frequency domain warp applied to ALL fields
                              // (0 = off). Breaks the isotropic "round blobs" look of plain FBM.

    float decalWarpFrequency; // 1/metres of that warp field
    float decalFreqMacro;     // 1/metres of the shared macro field (~0.0125 => 80 m)
    float decalFreqMid;       // ~0.055 => 18 m
    float decalFreqFine;      // ~0.16  => 6 m

    TerrainDecalLayer layers[TERRAIN_DECAL_MAX_LAYERS];
};
// Total CB size: 32 + 8*96 = 800 bytes

// ============================================================================
// Shader-only: FBM noise functions. Moved to terrainFBM.hlsli so the VT bake CS can share
// the exact same noise without also declaring TerrainDecalCB (slot 9) it never binds.
// Included here so every existing consumer of this header keeps compiling unchanged.
// ============================================================================
#ifndef __cplusplus
#include "terrainFBM.hlsli"
#endif // !__cplusplus
