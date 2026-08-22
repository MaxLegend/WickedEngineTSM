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
    // RAIN (socrep): global rainfall wetness floor [0..1] — the SAME smoothed level that objects
    // and roads read from ShaderScene::rain_wetness. Rain wets the whole terrain, not only the
    // cells the water sim covers, so ground / roads / buildings all darken together.
    float   rainWetness;
};
#endif
