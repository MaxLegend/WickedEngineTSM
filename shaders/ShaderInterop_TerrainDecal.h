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
// Shader-only: FBM noise functions (included in terrainCDLOD_PS.hlsl)
// ============================================================================
#ifndef __cplusplus

// --- Gradient vector hash: returns a UNIT float2 ---
// Normalizing is critical: raw hashed vectors have lengths in [0, sqrt(2)], so spots
// inherited an uneven, blotchy amplitude (some cells barely contributed). Unit-length
// gradients give every cell equal weight → smooth, evenly distributed decal patches.
float2 TerrainDecal_GradVec(float2 p)
{
    // SMALL hash constants (Dave Hoskins style). The previous large constants (443/397/491)
    // made frac(p * C) quantize once the cell coordinate p grew large (far from origin): the
    // product overflowed float32's fractional mantissa → blocky "hard-cut" noise that crawled
    // with the camera at the map edges. With constants < 1, frac() stays precise at ANY p, and
    // the only remaining magnitude (the dot/offset term below) is coordinate-INDEPENDENT.
    float3 p3 = frac(float3(p.xyx) * float3(0.1031f, 0.1030f, 0.0973f));
    p3 += dot(p3, p3.zyx + 31.32f);
    // Use the hash as an angle → exactly unit length, no division/degenerate cases.
    float a = frac((p3.x + p3.y) * p3.z) * 6.2831853f; // [0, 2π)
    return float2(cos(a), sin(a));
}

// --- Gradient noise: range [-0.7, +0.7], no grid-alignment artifacts ---
float TerrainDecal_GradNoise(float2 p, float s)
{
    p += s * 0.017f;
    float2 i = floor(p);
    float2 f = frac(p);
    // Quintic smoothstep — C2 continuity, no derivative kinks at cell boundaries
    float2 u = f * f * f * (10.0f + f * (f * 6.0f - 15.0f));

    float n00 = dot(TerrainDecal_GradVec(i),               f              );
    float n10 = dot(TerrainDecal_GradVec(i + float2(1,0)), f - float2(1,0));
    float n01 = dot(TerrainDecal_GradVec(i + float2(0,1)), f - float2(0,1));
    float n11 = dot(TerrainDecal_GradVec(i + float2(1,1)), f - float2(1,1));
    return lerp(lerp(n00, n10, u.x), lerp(n01, n11, u.x), u.y);
}

// --- FBM: remaps gradient noise to [0,1] ---
// Gradient FBM output ≈ Gaussian around 0.5, most values in [0.15, 0.85]
// threshold=0.55 → ~40% terrain covered; 0.45 → ~60%; 0.40 → ~70%
float TerrainDecal_FBM(float2 p, float s, uint oct)
{
    float v = 0.0f, a = 0.5f, freq = 1.0f;
    for (uint i = 0; i < oct; i++)
    {
        v += a * TerrainDecal_GradNoise(p * freq, s + float(i) * 17.31f);
        freq *= 2.0f;
        a    *= 0.5f;
    }
    // Remap: gradient FBM range ≈ [-0.875, +0.875] for 4 octaves → [0, 1]
    return saturate(v * 0.5714f + 0.5f); // 0.5714 ≈ 1/1.75
}

#endif // !__cplusplus
