#ifndef SHADERINTEROP_ROADSDF_H
#define SHADERINTEROP_ROADSDF_H

#include "ShaderInterop.h"

// =============================================================================
// Constants
// =============================================================================

static const uint ROAD_SDF_GROUPSIZE = 8;
static const uint ROAD_SDF_TILE_SIZE = 256;
static const uint ROAD_SDF_MAX_SEGMENTS = 4096;

// Road type constants
static const uint ROAD_TYPE_ASPHALT = 0;
static const uint ROAD_TYPE_DIRT = 1;
static const uint ROAD_TYPE_COBBLESTONE = 2;
static const uint ROAD_TYPE_RAILWAY = 3;
static const uint ROAD_TYPE_FOOTPATH = 4;

// Road flags
static const uint ROAD_FLAG_ONE_WAY = (1u << 0);
static const uint ROAD_FLAG_HAS_SIDEWALK = (1u << 1);
static const uint ROAD_FLAG_HAS_MARKING = (1u << 2);

// =============================================================================
// GPU Structures
// =============================================================================

// Road segment data (64 bytes, 16-byte aligned)
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
};

// =============================================================================
// Push Constants (48 bytes max!)
// =============================================================================

struct RoadSDFPushConstants
{
    // 16 bytes
    uint resolution;
    float resolution_rcp;
    float2 worldOrigin;

    // 16 bytes
    float2 worldScale;
    uint segmentCount;
    float sminK;

    // 16 bytes
    float edgeSharpness;
    float3 padding;
};
// Total: 48 bytes

// =============================================================================
// Constant Buffer (for extended parameters if needed)
// =============================================================================

#ifdef __cplusplus
struct alignas(16) RoadSDFCB
#else
CBUFFER(RoadSDFCB, CBSLOT_ROADSDF)
#endif
{
    float4 roadSDF_chunkBounds;
    float4 roadSDF_debugColor;
    float2 roadSDF_resolution;
    float2 roadSDF_worldSize;
    float roadSDF_roadThickness;
    float roadSDF_textureScale;
    float roadSDF_sidewalkWidth;
    float roadSDF_curbHeight;
    float4 roadSDF_asphaltColor;
    float4 roadSDF_dirtColor;
    float4 roadSDF_markingColor;
    float roadSDF_wearAmount;
    float3 roadSDF_padding;
};

#endif // SHADERINTEROP_ROADSDF_H
