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
    uint  visualType;          // model/clothing type index
    float speed;               // movement speed (m/s)
    float lateralOffset;       // sideways offset from path center
    float heading;             // yaw (radians) — facing direction, written by compute
    float pad1, pad2, pad3, pad4;  // pad to 64 bytes
};

// GPU path node (16 bytes)
struct PathNodeGPU
{
    float posX, posY, posZ;
    float accumulatedDistance;
};

// De-indexed vertex used by the citizen render path (FBX-derived mesh, 32 bytes)
struct CitizenVertex
{
    float px, py, pz;   // position (model space)
    float nx, ny, nz;   // normal
    float u, v;         // uv
};

// Push constants for citizens compute shader (max 48 bytes)
struct CitizensSimPushConstants
{
    uint  instanceCount;
    float deltaTime;
    float timeScale;
    float heightOffset;
};

// Push constants for citizens render path (max 48 bytes)
struct CitizensRenderPushConstants
{
    int albedoTextureIndex;   // bindless SRV index, or -1 for palette fallback
    int instanceOffset;       // added to SV_InstanceID (per-type draw base; API-portable)
};

#ifndef __cplusplus
// HLSL helpers
inline float3 PathNodePos(PathNodeGPU n) { return float3(n.posX, n.posY, n.posZ); }
#endif
