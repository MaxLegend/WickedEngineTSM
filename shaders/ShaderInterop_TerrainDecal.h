#pragma once
#include "ShaderInterop.h"

// ============================================================================
// TERRAIN DECAL OVERLAY SYSTEM
// Noise-masked texture layers blended in terrainCDLOD_PS from worldPos.xz FBM.
// Add a layer: add one entry to config.layers in GameState::TerrainDecalInit.
// To support >8 layers: bump TERRAIN_DECAL_MAX_LAYERS.
// ============================================================================

#define TERRAIN_DECAL_MAX_LAYERS 8

// Per-layer data — packed in TerrainDecalCB array
struct TerrainDecalLayer
{
    int   albedoDesc;         // bindless SRV (Texture2D, RGBA)
    int   normalDesc;         // bindless SRV (-1 = no normal)
    float tileScale;          // tile size RELATIVE to the terrain material tile (1.0 = same density as ground)
    float opacity;            // max blend [0..1]

    float noiseFrequency;     // 1/featureSize — e.g. 0.004 = features ~250 world units wide
    float noiseSeedOffset;    // unique per-layer seed offset
    float noiseThreshold;     // FBM cutoff: lower = more coverage (0.35 ≈ 70% terrain)
    float noiseEdgeSoftness;  // smoothstep half-width (0.15 = soft edge, 0.02 = sharp)
};

// Dedicated CB — does NOT touch CDLODTerrainCB
CBUFFER(TerrainDecalCB, CBSLOT_TERRAIN_DECAL)
{
    uint  layerCount;    // 0 = system inactive
    uint  noiseSeed;     // global seed
    uint  noiseOctaves;  // FBM octaves (3 = fast, 4 = organic, 6 = detailed)
    float _pad0;

    TerrainDecalLayer layers[TERRAIN_DECAL_MAX_LAYERS];
};
// Total CB size: 16 + 8*32 = 272 bytes

// ============================================================================
// Shader-only: FBM noise functions. Moved to terrainFBM.hlsli so the VT bake CS can share
// the exact same noise without also declaring TerrainDecalCB (slot 9) it never binds.
// Included here so every existing consumer of this header keeps compiling unchanged.
// ============================================================================
#ifndef __cplusplus
#include "terrainFBM.hlsli"
#endif // !__cplusplus