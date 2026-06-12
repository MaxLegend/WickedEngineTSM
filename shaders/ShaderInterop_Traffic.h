#pragma once
#include "ShaderInterop.h"

// =============================================================================
// ShaderInterop_Traffic.h
// Shared C++/HLSL structs for the vehicle traffic compute pipeline.
// =============================================================================

// 64 bytes (1 cache line) per vehicle.
struct VehicleInstanceGPU
{
    float posX, posY, posZ;     // current world position
    float heading;              // yaw radians around +Y

    float speed;                // current speed (m/s)
    float targetSpeed;          // desired speed (m/s)
    float distanceOnEdge;       // arc-length along current edge (m)
    float edgeLength;           // length of current edge (cached for shader)

    uint  edgeIndex;            // index into g_edges; 0xFFFFFFFF = inactive
    float acceleration;         // m/s^2 (from VehicleType)
    float braking;              // m/s^2
    uint  flags;                // bit 0 = alive, bit 1 = on TURN, bit 2 = must_stop

    float leadDistance;         // gap to leader (m); FLT_MAX if none (stage 6+)
    float leadSpeed;            // leader speed (m/s); 0 if none (stage 6+)
    float pad0;
    float pad1;
};

// 64 bytes per lane edge — cubic bezier control points + length.
struct LaneEdgeGPU
{
    float p0X, p0Y, p0Z; float length;
    float p1X, p1Y, p1Z; float pad0;
    float p2X, p2Y, p2Z; float pad1;
    float p3X, p3Y, p3Z; float pad2;
};

// Push constants (<= 48 bytes).
struct VehicleSimPushConstants
{
    uint  instanceCount;
    float deltaTime;
    float timeScale;
    uint  edgeCount;
};

#ifndef __cplusplus

// ---- HLSL helpers ----
inline float3 EdgeP0(LaneEdgeGPU e) { return float3(e.p0X, e.p0Y, e.p0Z); }
inline float3 EdgeP1(LaneEdgeGPU e) { return float3(e.p1X, e.p1Y, e.p1Z); }
inline float3 EdgeP2(LaneEdgeGPU e) { return float3(e.p2X, e.p2Y, e.p2Z); }
inline float3 EdgeP3(LaneEdgeGPU e) { return float3(e.p3X, e.p3Y, e.p3Z); }

inline float3 BezEval3(LaneEdgeGPU e, float t)
{
    float u = 1.0f - t;
    float b0 = u*u*u;
    float b1 = 3.0f*u*u*t;
    float b2 = 3.0f*u*t*t;
    float b3 = t*t*t;
    return EdgeP0(e)*b0 + EdgeP1(e)*b1 + EdgeP2(e)*b2 + EdgeP3(e)*b3;
}

inline float3 BezDeriv3(LaneEdgeGPU e, float t)
{
    float u = 1.0f - t;
    return (EdgeP1(e) - EdgeP0(e)) * (3.0f*u*u)
         + (EdgeP2(e) - EdgeP1(e)) * (6.0f*u*t)
         + (EdgeP3(e) - EdgeP2(e)) * (3.0f*t*t);
}

#endif
