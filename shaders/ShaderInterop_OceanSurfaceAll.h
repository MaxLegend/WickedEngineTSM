#ifndef SHADERINTEROP_OCEAN_SURFACE_ALL_H
#define SHADERINTEROP_OCEAN_SURFACE_ALL_H

#include "ShaderInterop.h"

// Combined ocean surface + terrain cbuffer at dedicated slot 8.
// Using slot 8 to avoid conflict with WaterRenderer (slot 5) and SnowRenderer (slot 6).
// C++ sizeof must match HLSL layout exactly — all rows are 16 bytes.
CBUFFER(OceanSurfaceParams, CBSLOT_RENDERER_OCEAN_SURFACE)
{
    // --- Visual / wave params ---
    float4 oceanWaterColor;         // row 0
    float4 oceanDeepWaterColor;     // row 1

    float3 oceanGridOrigin;         // row 2
    float  oceanCellSize;

    uint   oceanGridWidth;          // row 3
    uint   oceanGridHeight;
    float  oceanTime;
    float  oceanWaveSpeed;

    float  oceanWaveAmplitude;      // row 4
    float  oceanWaveFrequency;
    float  oceanFresnelPower;
    float  oceanReflectionStrength;

    float  oceanRefractionStrength; // row 5
    float  oceanFoamThreshold;
    float  oceanFoamIntensity;
    float  oceanSpecularPower;

    float3 oceanExtinctionColor;    // row 6
    float  oceanMaxVisibleDepth;

    int    oceanWaveTexIndex;       // row 7
    int    oceanFlowTexIndex;
    int    oceanTerrainDepthIndex;
    float  oceanPad0;

    uint   oceanBiomeType;          // row 8
    float  oceanPad1;
    float  oceanPad2;
    float  oceanPad3;

    // --- Terrain depth params ---
    float  terrainOriginX;          // row 9
    float  terrainOriginZ;
    float  terrainInvSizeX;
    float  terrainInvSizeZ;

    float  terrainYMin;             // row 10
    float  terrainYRange;
    uint   waveTextureSize;
    int    terrainHeightmapIndex;
};

// C++ convenience alias — allows filling fields with familiar names
#ifdef __cplusplus
struct OceanSurfaceAllParams
{
    XMFLOAT4 waterColor;
    XMFLOAT4 deepWaterColor;
    XMFLOAT3 gridOrigin;
    float     cellSize;
    uint32_t  gridWidth;
    uint32_t  gridHeight;
    float     time;
    float     waveSpeed;
    float     waveAmplitude;
    float     waveFrequency;
    float     fresnelPower;
    float     reflectionStrength;
    float     refractionStrength;
    float     foamThreshold;
    float     foamIntensity;
    float     specularPower;
    XMFLOAT3  extinctionColor;
    float     maxVisibleDepth;
    int32_t   waveTexIndex;
    int32_t   flowTexIndex;
    int32_t   terrainDepthIndex;
    float     pad0;
    uint32_t  biomeType;
    float     pad1, pad2, pad3;
    // terrain
    float     terrainOriginX;
    float     terrainOriginZ;
    float     terrainInvSizeX;
    float     terrainInvSizeZ;
    float     terrainYMin;
    float     terrainYRange;
    uint32_t  waveTextureSize;
    int32_t   terrainHeightmapIndex;
};
static_assert(sizeof(OceanSurfaceAllParams) == 176, "OceanSurfaceAllParams size mismatch");
#endif

#endif // SHADERINTEROP_OCEAN_SURFACE_ALL_H
