#pragma once
#include "ShaderInterop.h"

// Push constants for ocean shoreline wetmap update (max 48 bytes)
struct OceanWetmapPushConstants
{
    uint  instanceID;        // Terrain mesh instance index in scene.objects
    int   wetmapDescriptor;  // Bindless UAV index of terrain wetmap buffer
    float oceanLevel;        // World Y of ocean surface (0.0)
    float shoreHeight;       // Height above ocean still receiving wetness (e.g. 0.8m)

    float wetSpeed;          // Wetting rate per second (e.g. 8.0 — fast near ocean)
    float drySpeed;          // Drying rate per second (e.g. 0.15 — slow drying on shore)
    float waveAmplitude;
    float padding1;
    // Total: 32 bytes
};
