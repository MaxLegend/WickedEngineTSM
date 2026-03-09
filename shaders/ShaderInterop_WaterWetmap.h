#pragma once
#include "ShaderInterop.h"

// Push constants for water wetmap update (max 48 bytes)
struct WaterWetmapPushConstants
{
    uint instanceID;            // Terrain mesh instance ID
    int  wetmapDescriptor;      // RW wetmap buffer descriptor
    int  waterHeightTexIndex;   // Water height texture (bindless index)
    float wetDepthThreshold;    // Depth at which terrain is fully wet (e.g. 0.3)

    float gridOriginX;          // Water grid world origin X
    float gridOriginZ;          // Water grid world origin Z
    float gridWorldSizeX;       // Grid total world size X (gridWidth * cellSize)
    float gridWorldSizeZ;       // Grid total world size Z (gridHeight * cellSize)

    float drySpeed;             // How fast terrain dries (e.g. 0.5/sec)
    float wetSpeed;             // How fast terrain wets (e.g. 5.0/sec)
    float padding0;
    float padding1;
    // Total: 48 bytes exactly
};
