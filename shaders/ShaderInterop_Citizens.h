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

// =============================================================================
// GPU citizen SIMULATION (individual backend, SOCREP_CITIZENS_GPU_SIM=1).
// One persistent AgentGPU per citizen lives on the GPU; three compute passes per
// frame advance/evaluate/cull/compact, and rendering is one DrawInstancedIndirect
// per visual type. Scales to millions (paths are shared, so the path buffer stays
// small). See CLAUDE_CITIZENS.md §0.
// =============================================================================

#define CITIZEN_VISUAL_TYPE_COUNT 8   // must match VISUAL_TYPE_COUNT (CitizensGPU.h)

// =============================================================================
// LOD (level of detail) for citizen rendering. Three drawn levels + a cull band:
//   0  full FBX mesh          (camera distance <  lodMeshDist)
//   1  decimated mesh         (            <  lodBillboardDist)
//   2  camera-facing billboard(            <  lodFarDist)
//   -  not drawn at all       (            >= lodFarDist; the sim still runs, so
//                              staffing/arrivals stay exact while nothing renders)
// Distance is FULL 3D to the camera eye, not XZ: a top-down city camera zooming out
// gains height, not ground distance, and an XZ-only test would never cull.
// Draw buckets are (lod, visualType) pairs, LOD-major so the renderer binds the mesh
// PSO once for LOD0+LOD1 and the billboard PSO once for LOD2.
// =============================================================================
#define CITIZEN_LOD_MESH0        0
#define CITIZEN_LOD_MESH1        1
#define CITIZEN_LOD_BILLBOARD    2
#define CITIZEN_LOD_COUNT        3
#define CITIZEN_BUCKET_COUNT     (CITIZEN_LOD_COUNT * CITIZEN_VISUAL_TYPE_COUNT)
#define CITIZEN_BUCKET_INDEX(lod, type) ((lod) * CITIZEN_VISUAL_TYPE_COUNT + (type))

// AgentGPU.flags bits
#define CITIZEN_AGENT_ACTIVE   1u   // participates in the sim (has a path to walk)
#define CITIZEN_AGENT_GOING    2u   // current path heads TO the destination (staffing-present test)
#define CITIZEN_AGENT_LOOP     4u   // test walker: frac() progress, teleports to start on wrap, always visible
#define CITIZEN_AGENT_PINGPONG 8u   // leisure wander: walks out to the far node then TURNS AROUND and walks
                                    // back (reflected progress, heading flips), always visible, never "arrives"
// High bits written by the sim pass and read by the scatter pass (never set by the CPU).
#define CITIZEN_AGENT_VISIBLE  0x10000000u  // passed the LOD cull this frame
#define CITIZEN_AGENT_LOD_MASK 0x60000000u  // 2 bits: selected LOD level (0..CITIZEN_LOD_COUNT-1)
#define CITIZEN_AGENT_LOD_SHIFT 29u

// Persistent per-agent GPU state (64 bytes). CPU writes only on decision changes.
struct AgentGPU
{
    uint  pathNodeOffset;   // into the path-node buffer
    uint  pathNodeCount;    // tessellated node count for this agent's path
    float pathTotalLength;  // meters
    float progress;         // 0..1 along the path (advanced + clamped/wrapped by the sim)
    // -----
    float speed;            // m/s
    float lateralOffset;    // sideways offset from the path centerline
    uint  visualType;       // 0..4 model/category
    uint  flags;            // CITIZEN_AGENT_*
    // -----
    int   workplaceIndex;   // -1 = none; else index into the workplace-present counter buffer
    float posX, posY, posZ; // world position (written by sim; used for LOD + scatter)
    // -----
    float heading;          // yaw radians (written by sim)
    uint  seed;             // stable variation seed
    float pad0, pad1;       // pad to 64 bytes
};

// Indirect draw args per visual type (matches D3D12 DrawInstanced indirect layout).
struct CitizenDrawArgs
{
    uint vertexCountPerInstance;
    uint instanceCount;
    uint startVertexLocation;
    uint startInstanceLocation;
};

// Push constants for the sim pass (max 48 bytes = 12 x 4).
struct CitizensGpuSimPushConstants
{
    uint  agentCount;
    float deltaTime;
    float timeScale;
    float heightOffset;
    float camX, camY, camZ;   // camera eye (LOD distance origin)
    float lodFarDist;         // billboard → not drawn at all (0 = never cull)
    uint  workplaceCount;     // bounds for the staffing counter
    float lodMeshDist;        // full mesh → decimated mesh
    float lodBillboardDist;   // decimated mesh → billboard
};

// Push constants for the scatter pass.
struct CitizensScatterPushConstants
{
    uint agentCount;
    uint pad0, pad1, pad2;
};

// Push constants for the indirect MESH render path (LOD0/LOD1). The VS adds the
// GPU-computed per-bucket base; the PS still reads the per-instance visualType.
struct CitizensGpuRenderPushConstants
{
    int  albedoTextureIndex;  // bindless SRV index, or -1 for palette fallback
    uint bucketIndex;         // VS reads g_typeBase[bucketIndex] for the instance base
};

// Push constants for the indirect BILLBOARD path (LOD2). The quad is procedural, so the
// world size of the impostor has to travel with the draw.
struct CitizensBillboardPushConstants
{
    int   albedoTextureIndex; // must stay at offset 0 (same slot as the mesh path)
    uint  bucketIndex;        // g_typeBase[bucketIndex] = first instance of this (lod,type)
    float halfWidth;          // meters, half the quad width
    float height;             // meters, full quad height (feet at the instance position)
};

#ifndef __cplusplus
// HLSL helpers
inline float3 PathNodePos(PathNodeGPU n) { return float3(n.posX, n.posY, n.posZ); }
#endif
