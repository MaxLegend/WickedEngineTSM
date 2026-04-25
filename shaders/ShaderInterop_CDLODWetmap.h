// Replace entire file with:
#ifndef WI_SHADERINTEROP_CDLOD_WETMAP_H
#define WI_SHADERINTEROP_CDLOD_WETMAP_H
#include "ShaderInterop.h"

CBUFFER(CDLODWetmapCB, CBSLOT_RENDERER_MISC)
{
    int     wetmapRW;
    int     waterHeightTexIndex;
    int     hasWater;
    int     terrainHeightmapIndex; // R16_UNORM SRV for ocean depth check

    float2  terrainOrigin;
    float2  terrainWorldSize;

    float2  waterGridOrigin;
    float2  waterGridSize;

    uint2   wetmapResolution;
    float   wetSpeed;
    float   drySpeed;

    float   wetDepthThreshold;
    float   deltaTime;
    int     hasOcean;
    float   oceanLevel;       // world Y of ocean surface

	float   waveAmplitude;    // max wave displacement for shore splash zone
    float   terrainYMin;
    float   terrainYRange;
};
#endif
