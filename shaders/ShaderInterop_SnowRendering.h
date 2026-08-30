#ifndef SHADERINTEROP_SNOW_RENDERING_H
#define SHADERINTEROP_SNOW_RENDERING_H

#include "ShaderInterop.h"

// ============================================================================
// SNOW COVER RENDERING SHADER INTEROP  (socrep)
// ============================================================================
// The snow layer is the terrain's OWN CDLOD patch geometry, re-drawn with every vertex
// lifted by a CONSTANT `depth` along the surface normal. It therefore inherits the terrain's
// LOD selection, morphing and frustum culling for free, and conforms to the relief exactly at
// any distance — which a fixed-resolution snow grid never did.
//
// This replaces the old per-cell accumulation model wholesale. There is no snow height texture,
// no flow texture, no simulation grid and no melt->water coupling: `coverage` is ONE number for
// the whole map (socrep::snow::SnowCoverSystem), so the shader needs nothing but the vertex it
// is already drawing.
//
// Bindings expected by the snow pass (SurfaceTerrain::BindSnowLayerResources):
//   b7 (CBSLOT_CDLOD_TERRAIN)         — the terrain's own CB: world bounds, height range, LODs
//   b6 (CBSLOT_RENDERER_SNOW_SURFACE) — this CB
//   t0                                — StructuredBuffer<CDLODNodeData> (visible patch list)
//   t1                                — Texture2D<float> terrain heightmap
// ============================================================================

CBUFFER(SnowSurfaceParams, CBSLOT_RENDERER_SNOW_SURFACE)
{
    float4 snowTint;               // Linear tint multiplied over the snow albedo (a = unused)

    float snowCoverage;            // 0..1 global coverage; <= 0 means the pass is not drawn at all
    float snowDepthMeters;         // Constant lift of the layer above the terrain (metres)
    float snowSlopeStart;          // Slope (1 - N.y) at which snow starts thinning out
    float snowSlopeEnd;            // Slope at which bare rock shows through completely

    float textureTiling;           // World metres per material-texture repeat
    float maxBrightness;           // Luminance clamp so lit snow is not blindingly white
    float specularPower;           // Blinn-Phong exponent for the sun glint
    float sparkleStrength;         // 0..1 fresnel rim / sparkle amount

    int   albedoTextureIndex;      // Bindless SRVs of the snow material (-1 = procedural fallback)
    int   normalTextureIndex;
    int   surfaceMapTextureIndex;
    int   displacementTextureIndex;

    // WATER EXCLUSION — snow must never cover open water. Two independent gates:
    //   * the ocean plane, a single world Y (oceanLevelY, oceanActive selects it), and
    //   * the dynamic water simulation, whose per-cell depth lives in the flow texture's .x.
    // These are the only two places the simplified model still reads a texture per pixel, and
    // both are pure VISIBILITY tests — nothing is accumulated or written back.
    float oceanActive;             // 1 if an ocean plane exists
    float oceanLevelY;             // World Y of the sea surface
    int   waterFlowTextureIndex;   // Bindless SRV of the dynamic-water flow texture (-1 = none)
    float waterMinDepth;           // Water depth (m) above which snow is discarded

    float2 waterWorldMin;          // World XZ origin of the water grid (for the flow-texture UV)
    float2 waterWorldSize;         // World XZ size of the water grid

    uint  biomeType;               // Biome index — tints the snow only, never its textures

    // TEXEL-DENSITY CHECKER (socrep::debug::TexelDebug). Same contract as the terrain's
    // `terrainCheckerTexels`: replace the albedo with a black/white checker whose cell is a fixed
    // number of TEXELS, so the on-screen cell size IS the texel density and snow can be compared
    // against terrain, roads and meshes directly. 0 = off.
    float checkerTexels;           // cell size in texels of the snow albedo DDS; 0 = off
    float albedoTexelDim;          // texels per material repeat (the albedo DDS width)
    float cbPad0;
};

#ifdef __cplusplus
using SnowSurfacePushConstants = SnowSurfaceParams;
#endif

#endif // SHADERINTEROP_SNOW_RENDERING_H
