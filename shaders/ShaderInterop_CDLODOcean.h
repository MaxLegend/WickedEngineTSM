#ifndef WI_SHADERINTEROP_CDLOD_OCEAN_H
#define WI_SHADERINTEROP_CDLOD_OCEAN_H
#include "ShaderInterop.h"
#include "ShaderInterop_CDLODTerrain.h" // CDLODNodeData, CDLOD_GRID_DIM, CDLOD_LOD_COUNT

// Dedicated CB slot for ocean CDLOD — reuses slot 8 (was CBSLOT_RENDERER_OCEAN_SURFACE)
CBUFFER(CDLODOceanCB, CBSLOT_RENDERER_OCEAN_SURFACE)
{
    // --- CDLOD selection ---
    float4 oceanLodRanges0;         // LOD ranges 0-3
    float4 oceanLodRanges1;         // LOD ranges 4-7

    float2 oceanWorldMin;           // XZ min corner of ocean coverage
    float  oceanWorldSizeX;
    float  oceanWorldSizeZ;

    float  oceanLevelY;             // Y position of ocean surface (e.g. 0.0)
    int    oceanNodeCount;          // number of selected CDLOD nodes
    int    oceanWaveTexIndex;       // bindless SRV: wave height+normal texture
    int    oceanTerrainHeightmapIndex; // bindless SRV: terrain heightmap for depth

    // --- Terrain depth params (for water depth calculation) ---
    float  terrainOriginX;
    float  terrainOriginZ;
    float  terrainInvSizeX;
    float  terrainInvSizeZ;
    float  terrainYMin;
    float  terrainYRange;
    float  _terrainPad0;
    float  _terrainPad1;

    // --- Visual params ---
    float4 oceanWaterColor;
    float4 oceanDeepWaterColor;
    float3 oceanExtinctionColor;
    float  oceanMaxVisibleDepth;

    float  oceanTime;
    float  oceanWaveAmplitude;
    float  oceanFresnelPower;
    float  oceanReflectionStrength;

    float  oceanRefractionStrength;
    float  oceanFoamThreshold;
    float  oceanFoamIntensity;
    float  oceanSpecularPower;

    int    oceanFlowTexIndex;
    float  oceanWaveSpeed;
    float  oceanWaveFrequency;
    float  _oceanPad;

    // --- Freeze (ice). Temperature field (°C) bound at t1; same one the dynamic water uses ---
    float  oceanFreezeOriginX;     // temperature-field world origin (XZ)
    float  oceanFreezeOriginZ;
    float  oceanFreezeSizeX;       // temperature-field world size (XZ)
    float  oceanFreezeSizeZ;

    int    oceanTempFieldValid;    // 1 if a temperature field is bound at t1
    int    oceanFreezeFieldDim;    // temperature-field resolution (square)
    float  oceanFreezePoint;       // °C at/below which the sea is fully frozen (e.g. -20)
    float  oceanFreezeBand;        // °C transition band
};

#ifdef __cplusplus
struct CDLODOceanCB_Data
{
    XMFLOAT4 oceanLodRanges0;
    XMFLOAT4 oceanLodRanges1;

    XMFLOAT2 oceanWorldMin;
    float     oceanWorldSizeX;
    float     oceanWorldSizeZ;

    float     oceanLevelY;
    int32_t   oceanNodeCount;
    int32_t   oceanWaveTexIndex;
    int32_t   oceanTerrainHeightmapIndex;

    float     terrainOriginX;
    float     terrainOriginZ;
    float     terrainInvSizeX;
    float     terrainInvSizeZ;
    float     terrainYMin;
    float     terrainYRange;
    float     _terrainPad0;
    float     _terrainPad1;

    XMFLOAT4 oceanWaterColor;
    XMFLOAT4 oceanDeepWaterColor;
    XMFLOAT3 oceanExtinctionColor;
    float     oceanMaxVisibleDepth;

    float     oceanTime;
    float     oceanWaveAmplitude;
    float     oceanFresnelPower;
    float     oceanReflectionStrength;

    float     oceanRefractionStrength;
    float     oceanFoamThreshold;
    float     oceanFoamIntensity;
    float     oceanSpecularPower;

    int32_t   oceanFlowTexIndex;
    float     oceanWaveSpeed;
    float     oceanWaveFrequency;
    float     _oceanPad;

    float     oceanFreezeOriginX;
    float     oceanFreezeOriginZ;
    float     oceanFreezeSizeX;
    float     oceanFreezeSizeZ;

    int32_t   oceanTempFieldValid;
    int32_t   oceanFreezeFieldDim;
    float     oceanFreezePoint;
    float     oceanFreezeBand;
};
static_assert(sizeof(CDLODOceanCB_Data) == 224, "CDLODOceanCB_Data size mismatch with HLSL");
#endif

#endif // WI_SHADERINTEROP_CDLOD_OCEAN_H