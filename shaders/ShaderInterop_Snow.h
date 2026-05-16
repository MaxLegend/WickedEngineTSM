#pragma once
#include "ShaderInterop.h"

// Snow cell data structure (GPU buffer)
struct SnowCell
{
    float snowHeight;     // Height of snow column above terrain
    float terrainHeight;   // Terrain elevation at this point
    float velocityX;       // Flow velocity X component
    float velocityZ;       // Flow velocity Z component
};

// Push constants for snow simulation compute shader
struct SnowSimulationPushConstants
{
    uint gridWidth;        // Grid width in cells
    uint gridHeight;       // Grid height in cells
    float cellSize;        // World space size per cell
    float deltaTime;       // Time step for simulation

    float gravity;         // Gravity constant (unused for static snow)
    float damping;         // Flow damping factor (unused for static snow)
    float minSnowDepth;    // Minimum depth to simulate
    uint frameCount;       // Frame counter for time-based effects

    float temperature;     // Current temperature (Celsius)
    float snowfallRate;    // Snow accumulation rate when snowing (m/s)
    float meltRate;        // Snow melt rate when temp > 0 (m/s)
    uint isSnowing;        // 1 if snow is falling, 0 otherwise
};
// Push constants for snow modification compute shader
struct SnowModificationPushConstants
{
    uint gridWidth;
    uint gridHeight;
    float cellSize;
    float padding0;

    float3 worldPosition;      // Center of modification
    float amount;              // Amount to add/remove

    float radius;              // Radius of effect
    float3 gridOrigin;         // Grid origin in world space
};
// Push constants for per-cell snow melt → water transfer shader
// Must stay ≤ 48 bytes
struct SnowMeltToWaterPushConstants
{
    uint  snowGridWidth;
    uint  snowGridHeight;
    float snowCellSize;
    float meltRate;

    float deltaTime;
    uint  waterGridWidth;
    uint  waterGridHeight;
    float waterCellSize;

    float snowOriginX;
    float snowOriginZ;
    float waterOriginX;
    float waterOriginZ;
};

#ifndef __cplusplus
// HLSL-only helper functions

// Get snow cell index from 2D coordinates
uint GetSnowCellIndex(uint x, uint z, uint gridWidth)
{
    return x + z * gridWidth;
}

// Check if coordinates are valid
bool IsValidSnowCoord(uint x, uint z, uint gridWidth, uint gridHeight)
{
    return x < gridWidth && z < gridHeight;
}

#endif // !__cplusplus
