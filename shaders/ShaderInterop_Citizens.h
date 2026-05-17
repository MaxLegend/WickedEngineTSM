#pragma once
#include "ShaderInterop.h"

// GPU instance data (64 bytes, 16-byte aligned)
struct CitizenInstanceGPU
{
    float posX, posY, posZ;
    float progress;            // 0..1 along path
    uint  pathNodeOffset;      // index into path node buffer
    uint  pathNodeCount;       // number of nodes for this path
    float pathTotalLength;     // total path length in meters
    uint  instanceSeed;        // randomization seed
    uint  visualType;          // color/clothing type index
    float speed;               // movement speed (m/s)
    float lateralOffset;       // sideways offset from path center
    float pad0, pad1, pad2, pad3, pad4;  // pad to 64 bytes
};

// GPU path node (16 bytes)
struct PathNodeGPU
{
    float posX, posY, posZ;
    float accumulatedDistance;
};

// Push constants for citizens compute shader (max 48 bytes)
struct CitizensSimPushConstants
{
    uint  instanceCount;
    float deltaTime;
    float timeScale;
    float heightOffset;
};

#ifndef __cplusplus
// HLSL helpers
inline float3 PathNodePos(PathNodeGPU n) { return float3(n.posX, n.posY, n.posZ); }
#endif
