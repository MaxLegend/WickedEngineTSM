#pragma once
#include "ShaderInterop.h"

// ============================================================================
// ORE OVERLAY SYSTEM
// Slope-masked, deposit-footprint-masked ore texture layers.
// Rendered in terrainCDLOD_PS.hlsl after the terrain decal pass.
//
// Deposit mask: R8_UNORM Texture2D in terrain UV space [0,1]^2.
//   White pixels = deposit present, black = no deposit.
//   Baked on CPU by MineralOreRenderer::BakeMaskTexture.
//
// Slope gate: samples blendmap layer 1 (MATERIAL_SLOPE weight).
//   Ore is only visible where slope weight > slopeBias.
//
// To add a new ore type: push a new MineralOreLayerConfig and call
//   BakeMaskTexture for that layer with deposits of the matching mineralTypeID.
// ============================================================================

#define ORE_MAX_LAYERS 12

// Per-layer data packed in OreSystemCB
struct OreOverlayLayer
{
    // Row 0
    int   albedoDesc;        // bindless SRV — ore albedo RGBA
    int   normalDesc;        // bindless SRV — ore normal RG (-1 = none)
    int   surfaceDesc;       // bindless SRV — surface map R8G8B8: R=AO G=rough B=metal (-1 = none)
    int   maskTexIndex;      // bindless SRV — deposit footprint R8_UNORM
    // Row 1
    float worldTileSize;     // texture repeats every N world units
    float opacity;           // max blend strength [0..1]
    float slopeBias;
    float slopeSoftness;
    // Row 2
    int   displacementDesc;  // bindless SRV — height map R8: used for parallax offset (-1 = none)
    float displacementScale; // parallax strength in world units (e.g. 0.05)
    float _pad0;
    float _pad1;
};
// OreOverlayLayer size = 48 bytes
// Total CB: 16 + 12*48 = 592 bytes

CBUFFER(OreSystemCB, CBSLOT_ORE_OVERLAY)
{
    uint  oreLayerCount; // 0 = system inactive
    uint  _opad0;
    uint  _opad1;
    uint  _opad2;

    OreOverlayLayer oreLayers[ORE_MAX_LAYERS];
};
// Total CB size: 16 + 12*48 = 592 bytes

// ============================================================================
// Shader-side helpers  (compiled only by HLSL, not C++)
// Included after globals.hlsli — bindless tables are already in scope.
// ============================================================================
#ifndef __cplusplus

// Returns blendmap slope weight (layer 1 = MATERIAL_SLOPE) at terrain UV.
// Falls back to 0 when blendmap is unavailable.
float OreOverlay_SlopeWeight(float2 terrainUV, int blendmapDesc)
{
    [branch]
    if (blendmapDesc >= 0)
    {
        Texture2DArray bmap = bindless_textures2DArray[descriptor_index(blendmapDesc)];
        return bmap.SampleLevel(sampler_linear_clamp, float3(terrainUV, 1), 0).r;
    }
    return 0.0f;
}

#endif // !__cplusplus
