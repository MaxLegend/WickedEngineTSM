#ifndef SHADERINTEROP_SNOW_RENDERING_H
#define SHADERINTEROP_SNOW_RENDERING_H

#include "ShaderInterop.h"

// ============================================================================
// SNOW COVER RENDERING SHADER INTEROP  (socrep)
// ============================================================================
// The snow layer is the terrain's OWN CDLOD patch geometry, re-drawn with every vertex
// lifted by a CONSTANT `depth` straight up. It therefore inherits the terrain's LOD selection,
// morphing and frustum culling for free, and conforms to the relief exactly at any distance.
//
// `coverage` is ONE number for the whole map (socrep::snow::SnowCoverSystem). The only spatial
// variation besides the slope mask is the ROAD-CLEARANCE FIELD (socrep 2026-10-07): a set of
// camera-centred clipmap textures holding, per world XZ, how much snow is really left there
// (in coverage units) — roads laid in winter and roads a snow plough has driven carve a trough
// into the shell. The shell is still drawn at full height; the pixel shader ray-marches the
// trough below it (SnowResolveSurface in snowSurfaceHF.hlsli) and writes the true depth
// (SV_DepthLessEqual), so the walls and the floor of the trough are real surfaces.
//
// Bindings expected by the snow pass (SurfaceTerrain::BindSnowLayerResources):
//   b7 (CBSLOT_CDLOD_TERRAIN)         — the terrain's own CB: world bounds, height range, LODs,
//                                       baked macro sky occlusion (terrainSkyOcc*)
//   b6 (CBSLOT_RENDERER_SNOW_SURFACE) — this CB
//   t0                                — StructuredBuffer<CDLODNodeData> (visible patch list)
//   t1                                — Texture2D<float> terrain heightmap
// ============================================================================

#define SNOW_CLEAR_MAX_LEVELS 4

CBUFFER(SnowSurfaceParams, CBSLOT_RENDERER_SNOW_SURFACE)
{
    float4 snowTint;               // Linear tint multiplied over the snow albedo (a = unused)

    float snowCoverage;            // 0..1 global coverage; <= 0 means the pass is not drawn at all
    float snowDepthMeters;         // Lift of the layer above the terrain at coverage 1 (metres)
    float snowSlopeStart;          // Slope (1 - N.y) at which snow starts thinning out
    float snowSlopeEnd;            // Slope at which bare rock shows through completely

    float textureTiling;           // MACRO scale: world metres per material repeat (= the terrain's)
    float maxBrightness;           // soft luminance SHOULDER (lit HDR luminance), 0 = off
    float specularPower;           // glitter sharpness (sun sparkle)
    float sparkleStrength;         // 0..1 glitter + fresnel rim amount

    int   albedoTextureIndex;      // Bindless SRVs of the snow material (-1 = procedural fallback)
    int   normalTextureIndex;
    int   surfaceMapTextureIndex;
    int   displacementTextureIndex;

    // WATER EXCLUSION — snow must never cover open water. Two independent gates:
    //   * the ocean plane, a single world Y (oceanLevelY, oceanActive selects it), and
    //   * the dynamic water simulation, whose per-cell depth lives in the flow texture's .x.
    float oceanActive;             // 1 if an ocean plane exists
    float oceanLevelY;             // World Y of the sea surface
    int   waterFlowTextureIndex;   // Bindless SRV of the dynamic-water flow texture (-1 = none)
    float waterMinDepth;           // Water depth (m) above which snow is discarded

    float2 waterWorldMin;          // World XZ origin of the water grid (for the flow-texture UV)
    float2 waterWorldSize;         // World XZ size of the water grid

    uint  biomeType;               // Biome index — tints the snow only, never its textures
    // TEXEL-DENSITY CHECKER (socrep::debug::TexelDebug). Same contract as the terrain's
    // `terrainCheckerTexels`: a black/white checker whose cell is a fixed number of TEXELS of the
    // snow material, crossfaded between the two scales exactly like the albedo is. 0 = off.
    float checkerTexels;
    float albedoTexelDim;          // texels per material repeat (the albedo DDS width)
    // NEAR (detail) scale of the multi-scale texturing: metres per repeat. The macro scale alone
    // (= the terrain's 32 m repeat) is what made close snow read as a stretched, blurred photo.
    float detailTiling;

    float detailFadeStart;         // detail-scale mip (log2 texels per pixel) where it starts fading
    float detailFadeEnd;           // ...and where it is gone (macro scale only)
    float albedoScale;             // linear albedo multiplier (snow is ~0.8-0.9 in reality)
    float normalStrength;          // tangent-space normal strength (both scales)

    float antiTileStrength;        // 0..1 dual-frequency dissolve of the detail repeat
    float detailFarDist;           // world-distance leash of the detail scale (m), 0 = off
    float clearMinLift;            // m: snow thinner than this in a trough is not drawn (road shows)
    uint  clearLevelCount;         // 0 = no clearance field yet (no troughs)

    // ROAD-CLEARANCE FIELD clipmap: xy = world XZ of the level's min corner, z = 1 / extent (1/m),
    // w = texel size (m). Level 0 is the finest; the PS takes the finest level that contains the
    // point (4-texel margin) and crossfades into the next one over the level's outer band.
    float4 clearLevel[SNOW_CLEAR_MAX_LEVELS];
    int4   clearLevelTex;          // bindless SRV per level (-1 = not rendered yet → full snow)

    uint  clearMarchSteps;         // max linear steps of the trough march (then 5 bisections)
    float clearMaxMarch;           // m: march length cap along the view ray (grazing views)
    float clearDebug;              // 1 = tint the trough (debug panel), 0 = off
    float cbPad1;
};

// ============================================================================
// ROAD-CLEARANCE FIELD RASTER (snowClearanceVS / snowClearancePS)
// One instance per road PIECE (one side of one centreline step of a road). The quad covers the
// piece rectangle expanded by the reach of its wall; the PS writes
//     F = snow + distance_outside_the_piece * wallK        (coverage units, saturated)
// into an R16_FLOAT target cleared to 1 with a MIN blend, i.e. the snow left at a point is the
// lowest any road claims there. wallK = tan(wall angle) / maxDepth, so the trough wall has the
// SAME slope at any snow depth (the field is in coverage units, the slope in metres per metre).
// ============================================================================
struct SnowRoadPiece               // 32 bytes — StructuredBuffer t0 of the field pass
{
    float2 a;                      // world XZ of the piece start (on the road centreline)
    float2 dir;                    // unit direction a -> b (XZ)
    float  len;                    // metres a -> b
    float  lat0;                   // lateral range (metres, + = right of dir), e.g. [0, +hw]
    float  lat1;
    uint   bin;                    // index into the snow-value buffer (t1)
};

struct SnowClearancePush           // 32 bytes (project limit 48)
{
    float2 levelMin;               // world XZ of the level's min corner
    float  levelInvSize;           // 1 / extent (1/m)
    float  texel;                  // metres per texel (bilinear reach of the quad)
    float  wallK;                  // coverage units per metre outside a road
    float  overlap;                // metres added to each piece end (closes chord gaps on curves)
    uint   pieceCount;
    float  pad;
};

#ifdef __cplusplus
using SnowSurfacePushConstants = SnowSurfaceParams;
#endif

#endif // SHADERINTEROP_SNOW_RENDERING_H
