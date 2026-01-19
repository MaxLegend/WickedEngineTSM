// [ShaderInterop_TerrainEditor.h]
#ifndef WI_SHADERINTEROP_TERRAIN_EDITOR_H
#define WI_SHADERINTEROP_TERRAIN_EDITOR_H

#include "ShaderInterop.h"

// Use float2/uint/float3 for HLSL and XMFLOAT2/3/uint32_t for C++
// These defines are usually handled by ShaderInterop.h, but let's be explicit
struct TerrainEditParams
{
    uint gridWidth;
    uint gridHeight;
    float cellSize;
    float brushRadius;

    float2 brushCenterWorld;
    float brushPower;
    float brushSoftness;

    uint toolType;        // 0: Raise, 1: Lower, 2: Flatten
    float targetHeight;   // For Flatten tool
    float deltaTime;
    float bottomLevel;

    float topLevel;
    float2 chunkOriginWorld;
    float padding0;
};

struct TerrainSmoothParams
{
    uint gridWidth;
    uint gridHeight;
    float cellSize;
    float brushRadius;

    float2 brushCenterWorld;
    float brushPower;
    float brushSoftness;

    float deltaTime;
    float2 chunkOriginWorld;
    float bottomLevel;

    float topLevel;
    float3 padding0;
};

#ifndef CBSLOT_TERRAIN_EDITOR
#define CBSLOT_TERRAIN_EDITOR 12
#endif

// We use structures as the types for constant buffers
CBUFFER(TerrainEditCB, CBSLOT_TERRAIN_EDITOR)
{
    TerrainEditParams editParams;
};

CBUFFER(TerrainSmoothCB, CBSLOT_TERRAIN_EDITOR)
{
    TerrainSmoothParams smoothParams;
};

#endif // WI_SHADERINTEROP_TERRAIN_EDITOR_H