#pragma once
#include "ShaderInterop.h"

// One catenary wire span between two consecutive pole attachment points.
// 32 bytes, 16-byte aligned — no padding needed.
struct WireGpuSpan
{
    float3 from;    // world attach point on start pole
    float  sag;     // parabolic catenary sag in metres (droop downward)
    float3 to;      // world attach point on end pole
    float  radius;  // cross-section half-width in metres
};

// Shared constant: number of catenary sub-divisions.
// Must match InfrastructureTool::WIRE_SEGS in C++.
#ifdef __cplusplus
static constexpr int WIRE_GPU_SEGS   = 10;
static constexpr int VERTS_PER_WIRE  = WIRE_GPU_SEGS * 12; // 2 strips × segs × 6 verts/quad
#else
static const int WIRE_GPU_SEGS  = 10;
static const int VERTS_PER_WIRE = WIRE_GPU_SEGS * 12;
#endif
